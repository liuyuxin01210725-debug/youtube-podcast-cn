import array
from pathlib import Path
import sys
import uuid

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"scripts"))
import studio_original_zh as z

TEXT = ["我们先沿河走到了第一座桥", "随后在车站核对了末班时间"]
H = z.digest("\n".join(TEXT).encode())


def packet():
    return dict(schema_version=1, work_id="demo", schema_id="general", mode="deep",
                transcript_hash=H, summary_line="沿河步行后在车站确认返程安排",
                review_meta=dict(provider="offline-reviewed", reviewed_at="2026-12-19T12:00:00+08:00", note="逐项核过引文"),
                claims=[dict(id=str(i), text=text, span=text, status="confirmed", t_start=999)
                        for i,text in enumerate(TEXT)])


def tr():
    return z.transcript(dict(audio_sha256="a"*64, timeline=z.TIMELINE, segments=z.normalize([
        dict(zh=TEXT[0],start=2,end=5), dict(zh=TEXT[1],start=9,end=13)],13)), "a"*64,13)


@pytest.mark.parametrize("bad", ["hash","placeholder","empty","mode","failed","duplicate","missing","short","extra","one","confidence","date"])
def test_bad_review(bad):
    p = packet()
    if bad=="hash":
        p["transcript_hash"] = H[:16]+"0"*48
    elif bad=="placeholder":
        p["summary_line"] += "mock"
    elif bad=="empty":
        p["claims"] = []
    elif bad=="mode":
        p["mode"] = "manual"
    elif bad=="failed":
        p["status"] = "failed"
    elif bad=="duplicate":
        p["claims"][1]["id"] = "0"
    elif bad in ("missing","short"):
        p["quotes"] = [dict(p["claims"][0], id="bad", span="没有这一句在正文中" if bad=="missing" else "我们")]
    elif bad=="extra":
        p["error"] = False
    elif bad=="one":
        p["claims"].pop()
    elif bad=="confidence":
        p["claims"][0]["confidence"] = True
    else:
        p["review_meta"]["reviewed_at"] = "2026-01-01"
    with pytest.raises(ValueError):
        z.review(p,"demo",tr(),13,"b"*64)


def test_standard_and_short():
    p = packet()
    p["transcript_hash"] = H[:16]
    p["review_meta"]["transcript_body_sha256"] = H
    standard,index = z.review(p,"demo",tr(),13,"b"*64)
    assert standard["transcript_hash"]==H and index["viewpoints"][0]["t_start"]==2
    assert z.review(standard,"demo",tr(),13,"c"*64)[1]==index


def test_valleys_and_skips():
    tone = array.array("h",[5000])*16000
    quiet = array.array("h",[0])*16000
    with pytest.raises(ValueError):
        z.find_silence_valley_chunks(quiet)
    chunks = z.find_silence_valley_chunks(tone*3+quiet+tone*4+quiet+tone*2,2,4,5,50,.6)
    assert chunks[0]["reason"]=="valley" and 3<chunks[0]["end"]/16000<4
    assert all(a["end"]==b["start"] for a,b in zip(chunks,chunks[1:]))
    assert chunks[-1]["end"]==11*16000
    assert z.find_silence_valley_chunks(tone*7,2,3,4)[0]["reason"]=="fallback_min_energy"
    assert len(z.find_silence_valley_chunks(tone*4,2,3,4))==1
    assert len(z.find_silence_valley_chunks(tone+quiet+tone+quiet+tone,silence_skip_sec=.6)[0]["active"])==3


def test_prompt_and_echo():
    m = dict(show="臺灣新聞",guests=["嘉宾"],title="我们先沿河走到了第一座桥")
    p = z.build_initial_prompt(m,"广告\nhttps://example.com\n"+"测试"*100,str,300)
    assert p["tokens"]<=149 and p["clipped"] and "广告" not in p["prompt"]
    kept,diag = z.filter_echo_segments([dict(text=v,start=0,end=1) for v in
                                         [z.PREFIX,z.PREFIX+TEXT[0],TEXT[0],TEXT[0]]],z.PREFIX+TEXT[0])
    assert len(kept)==3 and diag[-1]["repeat"] and diag[-1]["suspected"]
    with pytest.raises(ValueError):
        z.build_initial_prompt(m,"",str,8)


def test_words_and_rounding():
    words = [dict(word="句"*62+"。",start=i*2,end=i*2+1) for i in range(2)]
    kept,_ = z.filter_echo_segments([dict(text="".join(w["word"] for w in words),words=words,start=0,end=3)],"")
    assert [w["start"] for w in kept]==[0,2]
    with pytest.raises(ValueError):
        z.normalize([dict(zh="句",start=.0001,end=.0002)],1)


def tone(src, hot=False, frequency=440):
    # A short floating-point overload without making the whole fixture too loud.
    level = r"(0.12+1.4*between(t\,4\,4.1))" if hot else "0.12"
    z.tool("ffmpeg","-v","error","-f","lavfi","-i",
           f"aevalsrc={level}*sin(2*PI*{frequency}*t):d=13","-b:a","96k",src)


def audio_args(j,src):
    return ["--job-dir",str(j),"--source-audio",str(src),"--episode-id","demo",
            "--source-url","https://example.com/demo","--title","沿河走到车站","--show","步行记录"]


def make_job(root,monkeypatch,reuse=False,hot=False):
    root = root.resolve()
    z.write(root/".p0-lite-isolated",dict(root=str(root),run_id=uuid.uuid4().hex))
    for name in ("ready","jobs","library"):
        (root/name).mkdir()
    j = root/"jobs/demo"
    src = root/"tone.mp3"
    tone(src,hot)
    calls = []
    def infer(data,prompt):
        calls.append(prompt)
        return [dict(text=TEXT[0],start=2,end=5),dict(text=TEXT[1],start=9,end=13)]
    monkeypatch.setattr(z,"engine",lambda:(str,448,infer,{},lambda:0))
    z.write(root/"review.json",packet())
    args = ["run",*audio_args(j,src)]
    assert z.main(args+(["--reuse-mp3"] if reuse else []))==2
    return j,calls


def bind(j):
    return z.main(["package","--job-dir",str(j),"--extract-input",str(j.parents[1]/"review.json")])


def test_cache_and_revocation(tmp_path,monkeypatch):
    j,calls = make_job(tmp_path,monkeypatch)
    args = ["asr","--job-dir",str(j)]
    assert z.main(args)==0 and len(calls)==1
    next(j.glob("chunks/*/*.json")).write_bytes(b"bad")
    assert z.main(args)==0 and len(calls)==2
    assert bind(j)==0
    b = j.parents[1]/"ready/demo"
    assert z.main(args+["--sample-only"])==0 and b.exists() and len(calls)==3
    assert z.main(["package","--job-dir",str(j)])==2 and not b.exists()
    assert z.main(args+["--smooth-ms","70"])==0 and len(calls)==4 and z.sha(j/z.TR)


def test_secondary_window_and_equal_platforms():
    tone = array.array("h",[5000])*16000
    quiet = array.array("h",[0])*16000
    chunks = z.find_silence_valley_chunks(tone*4+quiet+tone*5,2,3,6)
    assert chunks[0]["reason"] == "valley"
    assert 4 < chunks[0]["end"]/16000 < 5
    chunks = z.find_silence_valley_chunks(tone*2+quiet+tone+quiet+tone*6,1,6,7)
    assert 4 < chunks[0]["end"]/16000 < 5
    assert chunks[-1]["end"] == 11*16000


def test_ambiguous_span_diagnostic(tmp_path):
    lines = [*TEXT, TEXT[0]]
    tr3 = z.transcript(dict(timeline=z.TIMELINE,audio_sha256="a"*64,
        segments=z.normalize([dict(zh=t,start=i*4,end=i*4+4) for i,t in enumerate(lines)],12)),"a"*64,12)
    p = packet()
    p["transcript_hash"] = tr3["transcript_hash_sha256"]
    path = tmp_path.resolve()/"matches.json"
    with pytest.raises(ValueError,match="逐条"):
        z.review(p,"demo",tr3,12,"b"*64,path)
    assert [r["count"] for r in z.load(path)["matches"]] == [2,1]


def test_asr_resume_rechecks_model_prompt_and_source(tmp_path,monkeypatch):
    j,calls = make_job(tmp_path,monkeypatch)
    before = (j/z.TR).read_bytes()
    args = ["asr","--job-dir",str(j)]
    monkeypatch.setattr(z,"CONVERTER","next")
    assert z.main(args)==0 and len(calls)==2
    assert (j/z.TR).read_bytes()==before
    z.write(j/"notes.txt","两个专名".encode())
    assert z.main(args)==1 and len(calls)==2
    assert not (j/"asr-manifest.json").exists()
    z.write(j/"notes.txt",b"")
    monkeypatch.setattr(z,"PREFIX","请记录这段访谈。")
    assert z.main(args)==0 and len(calls)==3 and calls[-1]!=calls[-2]
    assert (j/z.TR).read_bytes()==before
    (j.parents[1]/"tone.mp3").write_bytes(b"changed")
    assert bind(j)==1 and not (j.parents[1]/"ready/demo").exists()


def test_failure_after_rename_revokes_everything(tmp_path,monkeypatch):
    j,_ = make_job(tmp_path,monkeypatch)
    assert bind(j)==0
    real = z.write
    def fail_ready(path,obj):
        if path.name=="current.json" and obj["status"]=="ready":
            raise OSError("late write")
        real(path,obj)
    monkeypatch.setattr(z,"write",fail_ready)
    assert bind(j)==1
    assert z.load(j/"current.json")["status"]=="building"
    assert not (j.parents[1]/"ready/demo").exists()
    assert not list(j.parents[1].glob(".stage-*"))


def test_raw_times_survive_separate_active_intervals(tmp_path,monkeypatch):
    j,_ = make_job(tmp_path,monkeypatch)
    monkeypatch.setattr(z,"find_silence_valley_chunks",lambda samples,**kw:[
        dict(start=0,end=len(samples),reason="tail",skipped=[[32000,80000],[112000,160000]],
             active=[[0,32000],[80000,112000],[160000,len(samples)]])])
    def infer(data,prompt):
        return [dict(start=0,end=2,text="走向河岸",words=[dict(start=0,end=1,word="河岸")])]
    monkeypatch.setattr(z,"engine",lambda:(str,448,infer,{},lambda:0))
    assert z.main(["asr","--job-dir",str(j)])==0
    assert [l["t_start"] for l in z.load(j/z.TR)["segments"]]==[0,5,10]
    assert [r["segments"][0]["words"][0]["start"] for r in z.load(j/"asr-raw.json")["chunks"][0]]==[0,0,0]


@pytest.mark.parametrize("reuse", [False, True])
def test_quiet_audio_never_limited(tmp_path, monkeypatch, reuse):
    j, _ = make_job(tmp_path, monkeypatch, reuse)
    prep = z.load(j/z.PREP)
    assert prep["source_peak_dbfs"] < -1
    assert prep["limiter_applied"] is False and prep["limiter_filter"] is None
    assert "alimiter" not in " ".join(prep["encoder_args"])
    assert z.main(["rebind-transcript", "--job-dir", str(j)]) == 1


@pytest.mark.parametrize("rate", ["96k", "128k"])
def test_limited_rebind_and_preflight(tmp_path, monkeypatch, rate):
    import shengjian_audio_preflight as pf
    j, calls = make_job(tmp_path, monkeypatch, reuse=True, hot=True)
    root = j.parents[1]
    old = z.load(j/"asr-manifest.json")
    old_tr = z.load(j/z.TR)
    chunks = {path: z.sha(path) for path in j.glob("chunks/*/*.json")}
    copy = z.load(j/z.PREP)
    assert copy["limiter_applied"] is False and copy["encoder_args"] == []
    assert copy["source_peak_dbfs"] == copy["output_peak_dbfs"] > 0
    assert z.main(["prepare-audio", *audio_args(j, root/"tone.mp3"), "--bitrate", rate]) == 0
    prep = z.load(j/z.PREP)
    assert prep["limiter_applied"] is True and prep["source_peak_dbfs"] > 0
    assert prep["limiter_filter"] in prep["encoder_args"][prep["encoder_args"].index("-af")+1]
    assert prep["output_peak_dbfs"] <= -0.5
    assert abs(prep["audio_duration_sec"] - copy["audio_duration_sec"]) < .03
    assert bind(j) == 1
    assert z.main(["rebind-transcript", "--job-dir", str(j)]) == 0
    m = z.load(j/"asr-manifest.json")
    assert m == dict(old, prepared=z.sha(j/"prepared.json"), transcript=z.sha(j/z.TR),
                     audio_rebind=dict(from_audio_sha256=old["spec"]["audio"],
                                       to_audio_sha256=z.sha(j/z.AUDIO),
                                       source_sha256=old["spec"]["source"], limiter_applied=True))
    assert z.load(j/z.TR) == dict(old_tr, audio_sha256=z.sha(j/z.AUDIO))
    assert chunks and chunks == {path: z.sha(path) for path in j.glob("chunks/*/*.json")}
    assert bind(j) == 0 and len(calls) == 1
    b = root/"ready/demo"
    report = pf.run_preflight(b/z.AUDIO, output_dir=root/"check", studio_job=b)
    # CLEAR is the only automatic success. Audio quality still needs human review.
    assert report["verdict"] == "CLEAR" and report["ear_required"] is True
    z.clear(report, b)
    assert report["source_info"]["levels"]["peak_dbfs"] == prep["output_peak_dbfs"]
    assert z.validate_render(b, b, b, 13)["segments"] == 2
    for changes in (dict(limiter_applied=1), dict(limiter_filter=None), dict(source_peak_dbfs=-2.0),
                    dict(output_peak_dbfs=-10.0), dict(encoder_args=z.encoder_args(root/"tone.mp3", rate, b/z.AUDIO))):
        z.write(b/z.PREP, dict(prep, **changes))
        z.write(b/z.RENDER, dict(z.load(b/z.RENDER), prepare_receipt_sha256=z.sha(b/z.PREP)))
        with pytest.raises(ValueError):
            z.validate_render(b, b, b, 13)
    z.write(j/"asr-manifest.json", dict(m, audio_rebind=dict(m["audio_rebind"], limiter_applied=1)))
    assert bind(j) == 1 and not b.exists()
    z.write(j/"asr-manifest.json", m)
    next(iter(chunks)).write_bytes(b"{}")
    assert bind(j) == 1 and not b.exists()


@pytest.mark.parametrize("bad", ["source", "chunk", "audio", "bounds", "manifest"])
def test_rebind_fails_closed(tmp_path, monkeypatch, bad):
    j, calls = make_job(tmp_path, monkeypatch, reuse=True, hot=True)
    src = j.parents[1]/"tone.mp3"
    if bad == "source":
        src = src.with_name("other.mp3")
        tone(src, True, 660)
    assert z.main(["prepare-audio", *audio_args(j, src)]) == 0
    manifest = j/"asr-manifest.json"
    m = z.load(manifest)
    if bad == "chunk":
        path = next(j.glob("chunks/*/*.json"))
        item = z.load(path)
        item["payload"][0]["segments"][0]["text"] = "篡改"
        z.write(path, item)
    elif bad in ("audio", "bounds"):
        data = z.load(j/z.TR)
        if bad == "audio":
            data["audio_sha256"] = z.sha(j/z.AUDIO)
        else:
            data["segments"][-1]["t_end"] = 13.01
        z.write(j/z.TR, data)
        z.write(manifest, dict(m, transcript=z.sha(j/z.TR)))
    elif bad == "manifest":
        z.write(manifest, dict(m, fingerprint="0"*64))
    before = z.sha(j/z.TR), z.sha(manifest)
    assert z.main(["rebind-transcript", "--job-dir", str(j)]) == 1
    assert (z.sha(j/z.TR), z.sha(manifest)) == before
    assert bind(j) == 1 and not (j.parents[1]/"ready/demo").exists() and len(calls) == 1


@pytest.mark.parametrize("kind", ["root", "directory", "file", "escape", "fifo", "socket", "device", "hardlink"])
def test_seed_rejects_unsafe_tree_before_first_copy(tmp_path, monkeypatch, kind):
    import os
    import stat
    from tests import p0_lite_fixtures as fixtures

    root = tmp_path.resolve()/"isolated"
    lib = root/"library"
    nested = lib/"nested"
    nested.mkdir(parents=True)
    (lib/"first").write_bytes(b"safe")
    outside = tmp_path/"outside"
    outside.mkdir()
    secret = outside/"private"
    secret.write_bytes(b"outside")
    target = nested/"unsafe"
    if kind == "root":
        lib.rename(root/"old")
        lib.symlink_to(outside)
    elif kind == "directory":
        target.symlink_to(outside)
    elif kind == "file":
        target.symlink_to(lib/"first")
    elif kind == "escape":
        target.symlink_to("../../../outside/private")
    elif kind == "hardlink":
        target.hardlink_to(secret)
    elif kind == "fifo":
        os.mkfifo(target)
    else:
        # The sandbox forbids bind/mknod. Inject only the directory entry type.
        target.touch()
        real_stat = os.stat
        def special_stat(path, *args, **kwargs):
            info = real_stat(path, *args, **kwargs)
            if path == target.name and kwargs.get("dir_fd") is not None:
                mode = stat.S_IFSOCK if kind == "socket" else stat.S_IFCHR
                return os.stat_result((mode, *info[1:]))
            return info
        monkeypatch.setattr(os, "stat", special_stat)
    docs = tmp_path.resolve()/"documents"
    docs.mkdir()
    def forbidden(*args, **kwargs):
        pytest.fail("copy started before source validation finished")
    monkeypatch.setattr(fixtures.shutil, "copyfileobj", forbidden)
    monkeypatch.setattr(fixtures.shutil, "copytree", forbidden)
    with pytest.raises(ValueError):
        fixtures.copy_seed_library(root, docs/"library")
    assert not list(docs.iterdir())
    assert secret.read_bytes() == b"outside"


def test_seed_stages_until_digest_matches(tmp_path, monkeypatch):
    from tests import p0_lite_fixtures as fixtures

    root = tmp_path.resolve()/"isolated"
    lib = root/"library"
    (lib/"nested").mkdir(parents=True)
    (lib/"nested"/"sample").write_bytes(b"safe")
    docs = tmp_path.resolve()/"documents"
    docs.mkdir()
    with monkeypatch.context() as patch:
        patch.setattr(fixtures, "hashes", lambda path: {})
        with pytest.raises(ValueError, match="种子摘要"):
            fixtures.copy_seed_library(root, docs/"library")
        assert not list(docs.iterdir())
    fixtures.copy_seed_library(root, docs/"library")
    assert fixtures.hashes(docs/"library") == fixtures.hashes(lib)
