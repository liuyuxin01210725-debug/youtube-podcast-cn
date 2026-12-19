"""Build a private-data-free test library and provision only fresh simulators.

Run new-sim from the process that owns the test. Its exit releases the device,
even without shell traps. Set P0_LITE_KEEP_SIMULATORS=1 for a cross-run handoff.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
from collections import Counter
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid

if __package__:
    from . import p0_lite_watch
else:
    import p0_lite_watch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"scripts"))
import studio_original_zh as z
import studio_original_pending as pending
import studio_publish_icloud as pub
from article_listen_pipeline import package_job

SEG = "point-listen-isolated"
STAMP = "2026-12-19T00:00:00Z"
BUNDLE = "com.liuyuxin.privatelisten"


def hashes(base):
    return {p.relative_to(base).as_posix():z.sha(p) for p in base.rglob("*") if p.is_file()}


def baseline(r):
    z.valid_root(r)
    r.mkdir()
    z.write(r/".p0-lite-isolated",dict(root=str(r),run_id=uuid.uuid4().hex))
    for name in ("input","jobs","ready","library","evidence"):
        (r/name).mkdir()
    lib = r/"library"
    episodes = lib/"episodes"
    seg = episodes/SEG
    shutil.copytree(ROOT/"fixtures/point-listen/episodes"/SEG,seg)
    base = z.load(seg/"episode.json")
    rows = [dict(base,extension={"keep":True})]
    for ident,title,show in [("p0-empty","静听练习","本机验证"),("p0-dual","双语对照","晚点聊 LateTalk"),
                             ("p0-second","同节目另一集","晚点聊 LateTalk"),
                             ("p0-a","无分类甲",""),("p0-b","无分类乙","未分类"),
                             ("kin-mini","长文 · 亲缘关系","长文"),(pending.EPISODE_ID,"合成试听稿","有个鲸喜MOSTPRISE")]:
        folder = episodes/ident
        folder.mkdir()
        row = dict(base,id=ident,title=title,show=show)
        audio = folder/z.AUDIO
        if ident=="kin-mini":
            with tempfile.TemporaryDirectory(dir=r) as tmp:
                src = Path(tmp)/ident
                shutil.copytree(ROOT/"fixtures/article-listen/kin-mini",src)
                package_job(src,out_dir=folder)
                shutil.copy2(src/"audio"/z.AUDIO,audio)
                row.update(duration_sec=z.probe(audio)[0],content_type="article_listen")
        else:
            shutil.copy2(seg/z.AUDIO,audio)
        if ident=="p0-dual":
            tr = z.load(seg/z.TR)
            tr["segments"][2]["en"] = "Jump to another sentence in the same episode."
            z.write(folder/z.TR,tr)
            for name in pub.RENDER_FILES:
                z.write(folder/name,dict(synthetic=True,audio_sha256=z.sha(audio)))
            row.update(audio_kind="tts")
        if ident==pending.EPISODE_ID:
            row.update(language="zh",audio_kind="original_audio",transcript_status="asr_unreviewed",status="pending_review",
                       transcript="transcript.pending.json",manifest="manifest.json",pending_units=1)
            units = [dict(id=0,start=0,end=1,text="合成测试音",status="pending_review")]
            z.write(folder/"raw.json",dict(segments=units))
            shutil.copy2(audio,folder/"source.mp3")
            z.write(folder/row["transcript"],dict(schema_version=1,episode_id=ident,language="zh",kind="original_audio_asr",
                    status="asr_unreviewed",timeline=z.TIMELINE,source_audio_sha256=z.sha(audio),playback_audio_sha256=z.sha(audio),
                    raw_asr_sha256=z.sha(folder/"raw.json"),segments=units))
        z.write(folder/"episode.json",row)
        if ident==pending.EPISODE_ID:
            z.write(folder/"manifest.json",dict(schema_version=1,episode_id=ident,status="pending_review",sha256=hashes(folder),
                asr=dict(status="asr_unreviewed",language="zh",segment_count=1,listening_verified=False,completeness_verified=False),
                media=dict(playback=dict(codec="mp3",decoded_duration_s=90)),
                derivation=dict(input="source.mp3",output=z.AUDIO,input_sha256=z.sha(audio),output_sha256=z.sha(audio))))
        if ident=="p0-dual":
            files = pub._revision_files(folder)
            rev = z.digest(pending.json_bytes(files))
            path = "objects/"+rev
            (lib/"objects").mkdir()
            folder.rename(lib/path)
            row.update(media_revision=dict(files=files,sha256=rev,path=path,previous_path="",resume_policy="reset_unmapped"))
        rows.append(row)
    old = dict(schema=pub.LIBRARY_SCHEMA,generation=1,updated_at=STAMP,episodes=rows,extension=["keep"])
    z.write(lib/"library.json",old)
    z.write(r/"evidence/before.json",old)
    z.write(r/"evidence/baseline.json",dict(count=len(rows),files=hashes(lib)))
    for row in rows:
        folder = pub._current_episode_dir(lib,row["id"],row)
        z.check(z.probe(folder/z.AUDIO)[0]>0 and z.load(folder/"episode.json")["id"]==row["id"],row["id"])
    print(len(rows))


def verify(r):
    lib = r/"library"
    old = z.load(r/"evidence/before.json")
    new = z.load(lib/"library.json")
    diff = [k for k,h in z.load(r/"evidence/baseline.json")["files"].items()
            if k!="library.json" and (not (lib/k).exists() or z.sha(lib/k)!=h)]
    z.write(r/"evidence/after.json",new)
    row = new["episodes"][0]
    z.check(not diff and new["episodes"][1:]==old["episodes"] and row["id"]=="latetalk-193"
            and row["audio_kind"]=="original_zh" and new["schema"]==pub.LIBRARY_SCHEMA and
            new["generation"]==old["generation"]+1 and new["parent"]==z.sha(r/"evidence/before.json")
            and new["extension"]==old["extension"],f"合并差异 {diff}")
    pub._verify_original_baseline(lib,{v["id"]:v for v in new["episodes"]},r/"ready/latetalk-193")
    lines = z.load(lib/row["media_revision"]["path"]/z.TR)["segments"]
    points = z.load(lib/row["media_revision"]["path"]/z.POINT)["viewpoints"]
    def terms(later):
        counts = Counter()
        for line in lines:
            if (line["t_start"] >= 3600) == later:
                counts.update(set(re.findall(r"(?=([一-鿿]{3}))", line["zh"])))
        return counts
    early, late = terms(False), terms(True)
    candidates = sorted(early.keys() & late.keys(),key=lambda w:(early[w]+late[w],w))
    word = next((w for w in candidates if not any(
        w in p["viewpoint_text"] or w in p["span"] for p in points)),None)
    z.check(word, "没有独立于导读的跨小时实稿搜索词")
    hits = [l for l in lines if word in l["zh"]]
    result = dict(word=word,first=hits[0],last=hits[-1],count=len(hits),point=points[0],old_files_changed=diff)
    z.write(r/"evidence/merge.json",result)
    print(z.encode(result).decode())


def device(udid):
    data = json.loads(z.tool("xcrun","simctl","list","devices","available","-j"))
    return next((runtime,d) for runtime,devices in data["devices"].items() for d in devices
                if runtime.endswith("iOS-27-2") and d["udid"]==udid)


def copy_seed_library(r, dest):
    z.valid_root(r)
    source = z.canonical(r/"library")
    z.check(source.parent == r and source.is_dir(), "种子库路径")
    z.check(not z.canonical(dest).exists(), "容器已有数据")

    def fail(error):
        raise error

    def entries():
        for folder, dirs, files, fd in os.fwalk(source, follow_symlinks=False, onerror=fail):
            relative = Path(folder).relative_to(source)
            for name in dirs + files:
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                directory = stat.S_ISDIR(info.st_mode)
                z.check(directory or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1),
                        f"种子库含链接或特殊文件 {relative/name}")
                yield relative/name, fd, (directory, info.st_dev, info.st_ino)

    # Validate the entire tree first. Re-open files relative to the walked directory
    # without following links, including if a file changes between the two passes.
    pending = {path: stamp for path, _, stamp in entries()}
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp)/"library"
        stage.mkdir()
        expected = {}
        for path, fd, stamp in entries():
            z.check(pending.pop(path, None) == stamp, "种子库已变化")
            target = stage/path
            if stamp[0]:
                target.mkdir()
                continue
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(path.name, flags, dir_fd=fd), "rb") as src:
                info = os.fstat(src.fileno())
                z.check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
                        (info.st_dev, info.st_ino) == stamp[1:], "种子文件已变化")
                with target.open("xb") as out:
                    shutil.copyfileobj(src, out)
                src.seek(0)
                expected[path.as_posix()] = hashlib.file_digest(src, "sha256").hexdigest()
        z.check(not pending and hashes(stage) == expected, "种子摘要")
        stage.rename(dest)


def seed(r,udid,data):
    z.check(str(uuid.UUID(udid)).upper()==udid,"UDID")
    proof = z.load(r/"evidence"/(udid+".json"))
    _,sim = device(udid)
    z.check(sim["state"]=="Shutdown" and sim["name"]==proof["name"] and proof["run_id"]==z.root_id(r),"模拟器归属")
    base = Path(sim["dataPath"])/"Containers/Data/Application"
    z.check(z.canonical(data)==data and data.parent==base,"容器路径")
    info = plistlib.loads(z.regular(data/".com.apple.mobile_container_manager.metadata.plist").read_bytes())
    z.check(info["MCMMetadataIdentifier"]==BUNDLE,"应用身份")
    prefs = z.canonical(data/"Library/Preferences"/(BUNDLE+".plist"))
    values = plistlib.loads(prefs.read_bytes()) if prefs.exists() else {}
    z.check(not any("bookmark" in k.lower() or "oss" in k.lower() and "progress" not in k.lower() for k in values),"非离线容器")
    dest = z.canonical(data/"Documents/中文播客私人库")
    notes = z.canonical(data/"Documents/listen_notes.json")
    z.check(not dest.exists() and not notes.exists(),"容器已有数据")
    copy_seed_library(r, dest)
    values.update({"PrivateListen.progress":z.encode({SEG:dict(seconds=12,finished=False)}),
                   "PrivateListen.continueTouched":z.encode({SEG:time.time()}),"PrivateListen.continueDismissed":[]})
    z.write(prefs,plistlib.dumps(values))
    z.write(notes,dict(schema="shengjian.listen_notes.v1",schema_version=1,updated_at=STAMP,prompt_dismissed={},
            notes={"p0-dual":dict(episode_id="p0-dual",headline="旧听记",body="旧听记",tags=["对照"],updated_at=STAMP)}))



def cleanup_sims(root, session):
    """Only reap devices registered by this runner, never its reference phone."""
    z.check(str(uuid.UUID(session)).upper() == session, "模拟器会话编号")
    run_id = z.root_id(root)
    inventory = json.loads(z.tool("xcrun", "simctl", "list", "devices", "-j"))
    failed = []
    for group in inventory["devices"].values():
        for sim in group:
            name = sim["name"]
            if not re.fullmatch(r"Shengjian P0 Lite [0-9a-f]{12}", name):
                continue
            udid = sim["udid"]
            if str(uuid.UUID(udid)).upper() != udid:
                continue
            proof = root / "evidence" / (udid + ".json")
            if not proof.exists():
                continue
            try:
                record = z.load(proof)
                if record.get("session") != session:
                    continue
                z.check(record == dict(name=name, run_id=run_id, session=session), "模拟器归属")
                if p0_lite_watch.in_use(udid):
                    print("Deferring cleanup to exit observer", udid, file=sys.stderr)
                    continue
                if sim["state"] != "Shutdown":
                    z.tool("xcrun", "simctl", "shutdown", udid)
                z.tool("xcrun", "simctl", "delete", udid)
                print("Removed P0 Lite simulator", udid, file=sys.stderr)
            except (OSError, ValueError, subprocess.CalledProcessError) as exc:
                print("P0 Lite cleanup failed", udid, exc, file=sys.stderr)
                failed.append(udid)
    z.check(not failed, f"未清理的模拟器 {failed}")


if __name__=="__main__":
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("command",choices=["init","verify-merge","new-sim","seed-sim","cleanup-sims"])
    parser.add_argument("--root",type=Path,required=True)
    parser.add_argument("--reference")
    parser.add_argument("--udid")
    parser.add_argument("--data",type=Path)
    a = parser.parse_args()
    if a.command=="init":
        baseline(a.root)
    else:
        run_id = z.root_id(a.root)
        if a.command=="verify-merge":
            verify(a.root)
        elif a.command=="cleanup-sims":
            cleanup_sims(a.root, os.environ["P0_LITE_SESSION"])
        elif a.command=="new-sim":
            session = os.environ.get("P0_LITE_SESSION")
            if session:
                z.check(str(uuid.UUID(session)).upper() == session, "模拟器会话编号")
            # A bare new-sim call is managed too. No shell import or EXIT trap
            # is needed. Existing traps can still perform synchronous cleanup.
            keep = os.environ.get("P0_LITE_KEEP_SIMULATORS") == "1"
            if not keep:
                owner_pid = p0_lite_watch.owner(os.getppid())
            runtime,ref = device(a.reference)
            name = "Shengjian P0 Lite "+uuid.uuid4().hex[:12]
            udid = z.tool("xcrun","simctl","create",name,ref["deviceTypeIdentifier"],runtime).decode().strip()
            z.check(str(uuid.UUID(udid)).upper() == udid and udid != a.reference, "新模拟器编号")
            record = dict(name=name, run_id=run_id)
            if session:
                record["session"] = session
            try:
                z.write(a.root/"evidence"/(udid+".json"), record)
                if not keep:
                    p0_lite_watch.start(owner_pid, udid, name,
                                        a.root/"evidence"/(udid+".cleanup.log"))
            except BaseException:
                if device(udid)[1]["name"] == name:
                    z.tool("xcrun", "simctl", "delete", udid)
                raise
            print(udid)
        else:
            seed(a.root,a.udid,a.data)
