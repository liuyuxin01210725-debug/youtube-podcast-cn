from tests.test_studio_original_zh import make_job, bind, z
import pytest
import studio_publish_icloud as pub
import shengjian_audio_preflight as pf


@pytest.mark.parametrize("reuse",[True,False])
def test_publish(tmp_path,monkeypatch,reuse):
    j,_ = make_job(tmp_path,monkeypatch,reuse)
    assert bind(j)==0
    b = j.parents[1]/"ready/demo"
    library = j.parents[1]/"library"
    for args in ([],["--library-root",str(library)],["--library",str(library),"--no-device"],
                 ["--refresh-title","--library-root",str(library),"--no-device"]):
        assert pub.main(["--job-dir",str(b),*args])==1
        assert not (b/"private-listen.json").exists()
    def publish():
        return pub.publish_job(b,library,no_device=True)
    row = publish()
    assert row["audio_kind"]=="original_zh" and row["media_revision"]["files"].keys()>=z.ASSETS
    assert publish()["media_revision"]==row["media_revision"]
    before = (library/"library.json").read_bytes()
    (b/z.TR).write_bytes(b"{}")
    with pytest.raises(pub.PublishError):
        publish()
    assert (library/"library.json").read_bytes()==before


@pytest.mark.parametrize("level",[None,float("nan"),float("inf")])
def test_missing_level(tmp_path,monkeypatch,level):
    j,_ = make_job(tmp_path,monkeypatch)
    monkeypatch.setattr(pf,"detect_levels",lambda *a,**kw:dict(raw_ok=True,peak_dbfs=level,integrated_lufs=-18))
    assert bind(j)==1 and not (j.parents[1]/"ready/demo").exists()


def test_bad_index(tmp_path,monkeypatch):
    j,_ = make_job(tmp_path,monkeypatch)
    path = j/z.AUDIO
    path.write_bytes(path.read_bytes().replace(b"Info",b"junk").replace(b"Xing",b"junk"))
    with pytest.raises(ValueError):
        z.scan_mp3(path)


@pytest.mark.parametrize("end,start",[(100.01,50),(100.08,50),(100,49.999)])
def test_bounds(end,start):
    data = dict(timeline=z.TIMELINE,audio_sha256="a"*64,segments=[
        dict(id="seg-00001",zh="开始",t_start=0,t_end=50),dict(id="seg-00002",zh="结束",t_start=start,t_end=end)])
    with pytest.raises((ValueError,z.sc.SidecarError)):
        z.transcript(data,"a"*64,100)


@pytest.mark.parametrize("lang",["zh","zh-CN","fr","unknown",RuntimeError("detector")])
def test_english_gate_still_stops(tmp_path,monkeypatch,lang):
    import studio_engine as engine
    from unittest.mock import Mock
    studio = engine.StudioEngine(tmp_path)
    monkeypatch.setattr(studio, "detect_audio_language", Mock(side_effect=[lang]))
    forbidden = Mock(side_effect=AssertionError("unexpected production"))
    for method in ("diarize_with_progress","transcribe","render"):
        monkeypatch.setattr(studio,method,forbidden)
    monkeypatch.setattr(engine,"create_translation_client",forbidden)
    with pytest.raises(engine.StudioError) as exc:
        studio.prepare({"source":{"kind":"local"}},wav=tmp_path/"test.wav")
    assert exc.value.code==("source_language_chinese" if str(lang).startswith("zh") else "source_language_unverified")
    forbidden.assert_not_called()


def test_modes_and_integrity(tmp_path,monkeypatch):
    j,_ = make_job(tmp_path,monkeypatch)
    assert bind(j)==0
    b = j.parents[1]/"ready/demo"
    doc,source,render = (z.load(b/n) for n in pub.RENDER_FILES)
    mode = pub._classify_render_mode
    plain = j.parents[1]/"plain"
    plain.mkdir()
    assert mode({}, {}, {}, plain)=="podcast"
    assert mode(dict(content_type="article_listen",source_kind="text_snapshot",timeline_basis="rendered_audio_measured"),
                dict(kind="text_snapshot"),dict(render_mode="text_local_tts",backend="macos-say-local"),plain)=="text_local_tts"
    assert mode(doc,source,render,b)=="original_zh"
    for bad in (dict(render,backend="edge"),dict(render,voice="x"),dict(render,timeline=[]),{},dict(render,asr_revision="x")):
        with pytest.raises(pub.PublishError):
            mode(doc,source,bad,b)
    for mutate in (dict(doc,source_kind="text_snapshot"),dict(doc,content_type="article_listen")):
        with pytest.raises(pub.PublishError):
            mode(mutate,source,render,b)
    (b/z.RENDER).unlink()
    result = pub.segment_integrity(b/z.AUDIO,b,ffprobe="ffprobe",stream={},source_hash=z.sha(b/z.AUDIO))
    assert result["severity"]=="BLOCK"


def test_no_default_or_device(tmp_path,monkeypatch):
    j,_ = make_job(tmp_path,monkeypatch)
    def forbidden(*args,**kwargs):
        raise AssertionError("default library or state touched")
    monkeypatch.setattr(pub,"default_library_root",forbidden)
    monkeypatch.setattr(pub,"record_status",forbidden)
    assert pub.main(["--job-dir",str(j)])==1
    with pytest.raises(pub.PublishError):
        pub.publish_job(j)
    assert bind(j)==0
    b = j.parents[1]/"ready/demo"
    alias = j.parents[1]/"alias"
    alias.symlink_to(b)
    with pytest.raises(pub.PublishError):
        pub.publish_job(alias,j.parents[1]/"library",no_device=True)
    z.write(j/"current.json",dict(status="building"))
    with pytest.raises(pub.PublishError):
        pub.publish_job(b,j.parents[1]/"library",no_device=True)


@pytest.mark.parametrize("failure",["review","preflight","preserve","rollback","external"])
def test_commit_guards(tmp_path,monkeypatch,failure):
    j,_ = make_job(tmp_path,monkeypatch)
    r = j.parents[1]
    b,library = r/"ready/demo",r/"library"
    if failure=="review":
        monkeypatch.setattr(pf,"detect_levels",lambda *a,**kw:dict(raw_ok=True,peak_dbfs=0,integrated_lufs=-18))
        assert bind(j)==1 and not b.exists()
        return
    assert bind(j)==0
    listing = library/"library.json"
    z.write(listing,dict(schema=pub.LIBRARY_SCHEMA,generation=1,episodes=[]))
    before = listing.read_bytes()
    if failure=="preflight":
        real = pub._require_audio_preflight
        def swap(*args):
            report = real(*args)
            (b/z.AUDIO).write_bytes(b"wrong")
            return report
        monkeypatch.setattr(pub,"_require_audio_preflight",swap)
    elif failure=="preserve":
        real = pub._stage_cover
        def swap(job,stage,*args,**kwargs):
            real(job,stage,*args,**kwargs)
            z.write(stage/z.LIVE,dict(z.load(stage/z.LIVE),summary_line="私自恢复的早期导读与本次不一致"))
        monkeypatch.setattr(pub,"_stage_cover",swap)
    else:
        real = pub.atomic_write_guarded_catalog
        def swap(*args,**kw):
            if failure=="external":
                listing.write_bytes(before+b" ")
                return real(*args,**kw)
            real(*args,**kw)
            raise OSError("simulated late failure")
        monkeypatch.setattr(pub,"atomic_write_guarded_catalog",swap)
    with pytest.raises(pub.PublishError):
        pub.publish_job(b,library,no_device=True)
    assert listing.read_bytes()==before+(b" " if failure=="external" else b"")
    if failure in ("rollback","external"):
        assert not list((library/"objects").glob("*"))


def test_cross_kind_and_damaged_baseline(tmp_path,monkeypatch):
    import shutil
    j,_ = make_job(tmp_path,monkeypatch)
    assert bind(j)==0
    r = j.parents[1]
    b,lib = r/"ready/demo",r/"library"
    listing = lib/"library.json"
    row = pub.publish_job(b,lib,no_device=True)
    before = listing.read_bytes()
    legacy = r/"legacy/demo"
    legacy.mkdir(parents=True)
    shutil.copy2(b/z.AUDIO,legacy/z.AUDIO)
    monkeypatch.setattr(pub,"_require_audio_preflight",lambda *args:{})
    with pytest.raises(pub.PublishError,match="跨类型"):
        pub.publish_job(legacy,lib,no_device=True)
    monkeypatch.undo()
    assert before==listing.read_bytes()
    index = z.load(listing)
    index["episodes"][0]["audio_kind"]="tts"
    z.write(listing,index)
    with pytest.raises(pub.PublishError):
        pub.publish_job(b,lib,no_device=True)
    listing.write_bytes(before)
    (lib/row["media_revision"]["path"]/z.TR).write_bytes(b"bad")
    with pytest.raises(pub.PublishError):
        pub.publish_job(b,lib,no_device=True)
    assert before==listing.read_bytes()


@pytest.mark.parametrize("attack",["manifest","extras","linked","mixed"])
def test_reject_old_manifest_and_extra_assets(tmp_path,monkeypatch,attack):
    j,_ = make_job(tmp_path,monkeypatch)
    assert bind(j)==0
    r = j.parents[1]
    b,lib = r/"ready/demo",r/"library"
    if attack=="manifest":
        folder=lib/"episodes/other"
        folder.mkdir(parents=True)
        row = dict(id="other",manifest="manifest.json",file=z.AUDIO)
        z.write(folder/"episode.json",row)
        z.write(folder/z.AUDIO,b"changed")
        z.write(folder/row["manifest"],dict(episode_id="other",sha256={
            z.AUDIO:"0"*64,"episode.json":z.sha(folder/"episode.json")}))
        z.write(lib/"library.json",dict(schema=pub.LIBRARY_SCHEMA,generation=1,episodes=[row]))
    elif attack=="extras":
        z.write(b/"episode.json",dict(id="demo"))
    elif attack=="linked":
        (b/z.META).unlink()
        (b/z.META).symlink_to(j/z.META)
    else:
        assert pub.main(["--job-dir",str(b),"--library-root",str(lib),"--library",str(lib),"--no-device"])==1
        assert not (b/"private-listen.json").exists()
        return
    with pytest.raises(pub.PublishError):
        pub.publish_job(b,lib,no_device=True)
    assert not (b/"private-listen.json").exists()


@pytest.mark.parametrize("name", ["preflight-report.json", "inspect-45s.mp3"])
def test_preflight_hardlink_refused_and_writes_replace_inode(tmp_path, monkeypatch, name):
    root = tmp_path/"isolated"
    root.mkdir()
    j, _ = make_job(root, monkeypatch)
    assert bind(j) == 0
    b = j.parents[1]/"ready/demo"
    out = b/"preflight"
    target = out/name
    external = tmp_path/"outside"
    external.write_bytes(b"must remain intact")
    target.unlink()
    target.hardlink_to(external)
    with pytest.raises(pub.PublishError, match="硬链接"):
        pub.publish_job(b, j.parents[1]/"library", no_device=True)
    assert target.samefile(external)
    assert external.read_bytes() == b"must remain intact"
    assert not (root/"library/library.json").exists()

    # Exercise the writer independently of the earlier permit check.
    report = pf.run_preflight(b/z.AUDIO, output_dir=out, studio_job=b)
    assert report["verdict"] == "CLEAR"
    assert report["report_path"] == str(out/"preflight-report.json")
    assert report["preview"]["path"] == str(out/"inspect-45s.mp3")
    assert not target.samefile(external) and target.stat().st_nlink == 1
    assert external.read_bytes() == b"must remain intact"
    assert not list(out.glob(".preflight-*"))
