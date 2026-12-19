"""Isolated, offline production of one Mandarin original. No automatic publishing."""
from __future__ import annotations

import argparse
import contextlib
import datetime
import fcntl
import hashlib
import importlib.metadata
import json
import math
import mmap
import os
from pathlib import Path
import re
import resource
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata
import uuid

import studio_sidecars as sc
from studio_urls import is_public_https

WHISPER_ZH_MODEL = "mlx-community/whisper-large-v3-turbo"
WHISPER_ZH_REVISION = "a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb"
PREFIX = "请用简体中文和中文标点记录这段访谈。"
RATE = 16000
TIMELINE = "output.mp3.seconds"
TR, EXT, LIVE, POINT = SIDES = ("transcript_zh.json", "extract.json", "extract.live.json", "point-listen.json")
AUDIO, SRC, PREP, META = "output.mp3", "source-identity.json", "audio-prepare-receipt.json", "metadata.json"
DOC, RENDER, PACKAGE = "document.json", "render-identity.json", "PACKAGE-RECEIPT.json"
ASSETS = {AUDIO, SRC, DOC, RENDER, *SIDES, "episode.json"}
HEX = re.compile("[0-9a-f]{64}")
CJK = re.compile("[一-鿿]")
OUTPUT = Path(__file__).resolve().parents[2] / "sample-193-out"


def check(condition, field):
    if not condition:
        raise ValueError(field)


def number(x):
    check(type(x) in (float, int) and math.isfinite(x), "非有限数值")
    return x


def string(x):
    check(isinstance(x, str) and x.strip(), "需要非空文本")
    return x.strip()


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def canonical(path):
    p = Path(path).absolute()
    check(p == p.resolve() and ".." not in p.parts, f"路径含链接或别名 {path}")
    return p


def regular(path, *, single_link=False):
    p = canonical(path)
    check(p.is_file(), f"缺少普通文件 {p}")
    if single_link:
        check(p.stat().st_nlink == 1, f"动态输出含硬链接 {p}")
    return p


def sha(path):
    with regular(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def load(path):
    def pairs(rows):
        check(len(rows) == len(dict(rows)), f"JSON 重复键 {path}")
        return dict(rows)
    data = json.loads(regular(path).read_text(encoding="utf8"), object_pairs_hook=pairs)
    check(isinstance(data, dict), f"JSON 根 {path}")
    encode(data)
    return data


def sync(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, obj):
    canonical(path.parent).mkdir(exist_ok=True, parents=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(obj if isinstance(obj, bytes) else encode(obj))
            f.flush()
            os.fsync(f.fileno())
            tmp.replace(path)
            sync(path.parent)
        finally:
            tmp.unlink(missing_ok=True)


def valid_root(r):
    check(canonical(r) == r and (r == OUTPUT or OUTPUT in r.parents or Path(tempfile.gettempdir()).resolve() in r.parents
          or Path("/private/tmp") in r.parents), "非隔离输出目录")
    check(not any(s in str(r) for s in ("Mobile Documents", "CloudStorage", "中文播客私人库", "shengjian-ui-g1-")), "禁止路径")


def root_id(r):
    valid_root(r)
    m = load(r / ".p0-lite-isolated")
    check(m["root"] == str(r) and uuid.UUID(m["run_id"]).hex == m["run_id"], "隔离许可")
    return m["run_id"]


@contextlib.contextmanager
def locked(j):
    from studio_original_pending import EPISODE_ID
    check(canonical(j) == j and j.parent.name == "jobs" and re.fullmatch("[A-Za-z0-9_-]{1,80}", j.name)
          and j.name != EPISODE_ID, "job-dir/ID")
    r = j.parents[1]
    run_id = root_id(r)
    j.mkdir(exist_ok=True)
    with canonical(r / f".{j.name}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield run_id


def tool(*args):
    return subprocess.run(args, stdout=subprocess.PIPE, check=True).stdout


def probe(path):
    result = json.loads(tool("ffprobe", "-v", "error", "-protocol_whitelist", "file",
                             "-show_format", "-show_streams", "-of", "json", regular(path)))
    streams = [s for s in result["streams"] if s["codec_type"] == "audio"]
    check(len(streams) == 1 and streams[0]["channels"] in (1, 2), "音轨/声道")
    duration = number(float(result["format"]["duration"]))
    check(duration > 0, "时长")
    return duration, streams[0], len(result["streams"])


def scan_mp3(path):
    """Walk every MPEG Layer III frame, excluding ID3 and the seek header."""
    with regular(path).open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        end = len(data)
        if data[-128:-125] == b"TAG":
            end -= 128
        start = 0
        if data[:3] == b"ID3":
            for b in data[6:10]:
                check(b < 128, "ID3 size")
                start = start * 128 + b
            start += 10
        pos, count, bitrate = start, -1, None
        while pos < end:
            h = int.from_bytes(data[pos:pos+4], "big")
            version, layer, idx, sr = h >> 19 & 3, h >> 17 & 3, h >> 12 & 15, h >> 10 & 3
            check(h >> 21 == 2047 and version != 1 and layer == 1 and 0 < idx < 15 and sr < 3, "MP3 帧头")
            v1 = version == 3
            hz = (44100, 48000, 32000)[sr] // (1 if v1 else 2 if version == 2 else 4)
            kb = ((0,32,40,48,56,64,80,96,112,128,160,192,224,256,320) if v1 else
                  (0,8,16,24,32,40,48,56,64,80,96,112,128,144,160))[idx]
            size = (144000 if v1 else 72000) * kb // hz + (h >> 9 & 1)
            mono = h >> 6 & 3 == 3
            if count == -1:
                fmt = hz, mono
                offset = pos + 4 + ((17 if mono else 32) if v1 else (9 if mono else 17))
                kind, flags, frames, length = struct.unpack_from(">4sIII", data, offset)
                toc = data[offset+16:offset+116]
                check(kind in (b"Xing", b"Info") and flags & 7 == 7 and offset+116 <= pos+size
                      and length == end-start and bytes(sorted(toc)) == toc and toc[0] == 0 and toc[-1] > 0,
                      "Xing/Info 索引或 TOC")
            else:
                bitrate = bitrate or kb * 1000
                check(bitrate == kb * 1000 and fmt == (hz, mono), "非恒定码率或格式")
            pos += size
            count += 1
        check(pos == end and count > 0 and frames == count, "帧数/字节数")
        return dict(frame_count=count, bitrate_bps=bitrate, index_kind=kind.decode())


def peak_dbfs(path):
    # Same full-track astats peak as preflight. Decode only once for metrics().
    result = subprocess.run([
        "ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-xerror", "-i", str(path),
        "-map", "0:a:0", "-af", "astats=measure_perchannel=Peak_level:measure_overall=Peak_level",
        "-f", "null", "-"
    ], stderr=subprocess.PIPE, check=True)
    peaks = re.findall(rb"\[Parsed_astats_\d+ @ [^\]]+\] Peak level dB:\s*(\S+)", result.stderr)
    check(peaks, "未测得峰值")
    return max((number(float(v)) for v in peaks if v != b"-inf"), default=None)


def metrics(path):
    d, s, n = probe(path)
    check(n == 1 and s["codec_name"] == "mp3", "成片必须单流 MP3")
    return dict(audio_sha256=sha(path), audio_bytes=path.stat().st_size, audio_duration_sec=d,
                output_peak_dbfs=peak_dbfs(path), channels=s["channels"],
                sample_rate=int(s["sample_rate"]), **scan_mp3(path))


def limiter_for(mode, peak):
    if mode == "transcode_mp3" and peak is not None and peak >= -1.0:
        # Disable automatic makeup gain and compensate lookahead on the ASR timeline.
        return "alimiter=limit=-3.5dB:level=false:latency=true"
    return None


def encoder_args(src, bitrate, dest, limiter=None):
    filters = "aresample=async=1:min_comp=0:min_hard_comp=0:first_pts=0"
    if limiter:
        filters += "," + limiter
    return ["-v", "error", "-xerror", "-i", str(src), "-map", "0:a:0", "-map_metadata", "-1",
            "-map_chapters", "-1", "-af", filters,
            "-c:a", "libmp3lame", "-b:a", bitrate, "-write_xing", "1", "-f", "mp3", str(dest)]


def metadata(ident, source, guests):
    title, show = source["title"], source["show"]
    check(string(title) == title and CJK.search(title) and not re.search(r"https?://", title, re.I)
          and string(show) == show and is_public_https(source["source_url"]), "标题/节目/来源")
    check(isinstance(guests, list) and list(dict.fromkeys(map(string, guests))) == guests, "guests")
    return dict(episode_id=ident, display_title=title, title=title, source_title=title, show=show,
                channel=show, guests=guests, source_url=source["source_url"], language="zh",
                audio_kind="original_zh", transcript_status="machine_transcribed")


def prepare_delivery_mp3(j, a):
    from studio_publish_icloud import episode_title
    check(a.episode_id == j.name, "episode-id")
    src = regular(a.source_audio)
    d, stream, _ = probe(src)
    source = dict(schema_version=1, kind="original_zh_audio", language="zh", show=string(a.show),
                  title=string(a.title), source_url=a.source_url, source_duration_sec=d,
                  source_sha256=sha(src), source_bytes=src.stat().st_size)
    guests = list(dict.fromkeys(x.strip() for x in a.guests.split(",") if x.strip()))
    meta = metadata(j.name, source, guests)
    notes = regular(a.show_notes).read_bytes() if a.show_notes else b""
    notes.decode()
    write(j / "notes.txt", notes)
    write(j / META, meta)
    check(episode_title(j, j.name) == meta["title"], "episode_title")
    names = [AUDIO, SRC, META, PREP, "notes.txt"]
    if a.cover:
        from studio_artwork import _sniff, _ext_for
        data = regular(a.cover).read_bytes()
        kind = _sniff(data)
        check(kind, "封面格式")
        name = "cover." + _ext_for(kind).lstrip(".")
        check(name in ("cover.jpg", "cover.png", "cover.webp"), "封面")
        write(j / name, data)
        tool("ffmpeg", "-v", "error", "-xerror", "-i", j/name, "-map", "0:v:0", "-f", "null", "-")
        names.append(name)
    with tempfile.TemporaryDirectory(dir=j) as tmp:
        out = Path(tmp) / AUDIO
        bitrate = a.bitrate or "96k"
        mode = "remux_copy" if a.reuse_mp3 else "transcode_mp3"
        peak = peak_dbfs(src)
        limiter = limiter_for(mode, peak)
        args = [] if a.reuse_mp3 else encoder_args(src, bitrate, out, limiter)
        if args:
            tool("ffmpeg", *args)
        else:
            shutil.copyfile(src, out)
        m = metrics(out)
        if limiter:
            check(m["output_peak_dbfs"] is not None and m["output_peak_dbfs"] <= -0.5, "限幅后峰值超限或缺测")
            check(abs(d-m["audio_duration_sec"]) <= .1, "限幅成片时长偏移")
        check(stream["channels"] == m["channels"] and abs(d-m["audio_duration_sec"]) <= max(1, .002*m["audio_duration_sec"]), "成片内容")
        check(sha(src) == source["source_sha256"] and (m["bitrate_bps"] == int(bitrate[:-1])*1000 if args
              else m["audio_sha256"] == source["source_sha256"]), "码率或来源不符，请去掉 --reuse-mp3")
        out.replace(j / AUDIO)
    write(j / SRC, source)
    write(j / PREP, dict(schema_version=1, source_identity_sha256=sha(j/SRC), source_sha256=source["source_sha256"],
          source_bytes=source["source_bytes"], delivery_mode=mode, source_peak_dbfs=peak,
          limiter_applied=limiter is not None, limiter_filter=limiter,
          transcode_codec="libmp3lame" if args else None, transcode_bitrate=bitrate if args else None,
          ffmpeg_version=tool("ffmpeg", "-version").decode().splitlines()[0], encoder_args=args, **m))
    write(j / "prepared.json", dict(source=str(src), files={n: sha(j/n) for n in names}))


def prepared(j):
    p = load(j/"prepared.json")
    required = {AUDIO, SRC, META, PREP, "notes.txt"}
    names = set(p["files"])
    check(required <= names and len(names-required) <= 1 and
          names-required <= {"cover.jpg","cover.png","cover.webp"}, "准备清单")
    for n, h in p["files"].items():
        check(Path(n).name == n and sha(j/n) == h, n)
    s, src = load(j/SRC), regular(p["source"])
    check(sha(src) == s["source_sha256"] and src.stat().st_size == s["source_bytes"]
          and probe(src)[0] == s["source_duration_sec"], "源文件已变化")
    prep = load(j/PREP)
    check(prep["source_sha256"] == s["source_sha256"] and prep["source_identity_sha256"] == sha(j/SRC)
          and prep["audio_sha256"] == p["files"][AUDIO] and prep["audio_duration_sec"] == probe(j/AUDIO)[0],
          "音频准备绑定")
    if prep["delivery_mode"] == "transcode_mp3":
        check(prep["encoder_args"][4] == str(src) and prep["source_peak_dbfs"] == peak_dbfs(src), "源峰值或路径")
    return p


def runs(values, threshold):
    first = None
    for i,x in enumerate(values):
        if x < threshold:
            if first is None:
                first = i
        elif first is not None:
            yield first,i
            first = None
    if first is not None:
        yield first,len(values)


def find_silence_valley_chunks(pcm, min_chunk_sec=240, max_chunk_sec=300, hard_max_sec=330,
                               smooth_ms=50, silence_skip_sec=4.0):
    check(all(type(x) is int for x in (min_chunk_sec,max_chunk_sec,hard_max_sec,smooth_ms))
          and 0 < min_chunk_sec <= max_chunk_sec <= hard_max_sec <= 330
          and smooth_ms>0 and smooth_ms%20==10 and number(silence_skip_sec)>.5, "分片参数")
    n = len(pcm)
    lo, goal, hard = [x*RATE for x in (min_chunk_sec,max_chunk_sec,hard_max_sec)]
    # Iterate native integers even for a supplied NumPy int16 array.
    if getattr(pcm, "dtype", None) is not None:
        pcm = memoryview(pcm).cast("B").cast("h")
    raw, centers = [], []
    for a in range(0,n,160):
        frame = pcm[a:a+400]
        power = sum(x*x for x in frame)/len(frame)/32768**2
        raw.append(10*math.log10(max(1e-12,power)))
        centers.append(a+len(frame)//2)
    check(raw and max(raw)>-120, "全静音")
    k = smooth_ms//20
    energy = []
    for i in range(len(raw)):
        window = raw[max(0,i-k):i+k+1]
        energy.append(sum(window)/len(window))
    skips = [[a*160+4000,min(n,b*160)-4000] for a,b in runs(energy,-48)
             if min(n,b*160)-a*160 > silence_skip_sec*RATE]
    s, chunks = 0,[]
    while s < n:
        cut, why = n,"tail"
        if n-s > goal:
            indices = [i for i in range(max(0,(s+lo)//160-2), min(len(raw),(s+hard)//160+1))
                       if s+lo <= centers[i] <= s+hard and centers[i] < n]
            if indices:
                w = [energy[i] for i in indices]
                threshold = min(-30,max(-42,sorted(w)[int(.15*(len(w)-1))]+6))
                valleys = []
                for a,b in runs(w,threshold):
                    if b-a >= 15:
                        l = w.index(min(w[a:b]),a,b)
                        r = l
                        while r+1 < b and w[r+1]==w[l]:
                            r += 1
                        valleys.append(indices[(l+r)//2])
                def rank(i):
                    return (bool(valleys) and centers[i]>s+goal,energy[i],abs(centers[i]-s-goal),centers[i])
                cut = centers[min(valleys or indices,key=rank)]
                why = "valley" if valleys else "fallback_min_energy"
        if n-cut < 45*RATE and n-s <= hard:
            cut,why = n,"tail"
        check(0 < cut-s <= hard,"分片覆盖")
        skip = [[max(a,s),min(b,cut)] for a,b in skips if a<cut and b>s]
        active = [[a,b] for a,b in zip([s]+[y for x,y in skip],[x for x,y in skip]+[cut]) if b>a]
        chunks.append(dict(start=s,end=cut,active=active,skipped=skip,silent=not active,reason=why))
        s = cut
    return chunks


try:
    import opencc
    simplified = opencc.OpenCC("t2s").convert
    CONVERTER = "opencc-t2s-" + getattr(opencc,"__version__","unknown")
except (ImportError,OSError):
    CONVERTER = "limited-t2s-v1"
    def simplified(text):
        return text.translate(str.maketrans("臺灣這個國為會說聽對話與時們學習問題點開發來過還從裡後實經濟業產長選擇變動關於廣東節目錄體萬億應該麼樣認識機網絡連結資訊樂書車門見買賣頭區間嗎讓無",
                                            "台湾这个国为会说听对话与时们学习问题点开发来过还从里后实经济业产长选择变动关于广东节目录体万亿应该么样认识机网络连接资讯乐书车门见买卖头区间吗让无"))


def clean(text):
    lines = []
    for line in simplified(text).splitlines():
        if re.search("商务|优惠|赞助|社群|订阅|推广|制作|剪辑|监制|后期|广告|出品|联系合作",line):
            continue
        line = re.sub(r"https?://\S+|www\.\S+|\S*@[\w.-]+|(?:\d+:){1,2}\d+|[#*_\x60~>\[\]()！]|[\U0001F000-\U0001FAFF\u2600-\u27ff\ufe0f]", " ",line)
        lines.append(" ".join(line.split()))
    return " ".join(filter(None,lines))


def build_initial_prompt(meta,notes,tokenizer,n_text_ctx):
    show,title = clean(meta["show"]),clean(meta["title"])
    guests = list(filter(None,map(clean,meta["guests"])))
    topics = list(filter(None,re.split("[。！？；]",clean(notes))))
    budget = min(223,n_text_ctx//2-1)
    clipped = False
    while True:
        fields = [("节目",show),("嘉宾","、".join(guests)),("标题",title),("话题","。".join(topics))]
        prompt = PREFIX + "；".join(k+"："+v for k,v in fields if v)
        count = len(tokenizer.encode(" "+prompt.strip()))
        if len(prompt)<=200 and count<=budget:
            return dict(prompt=prompt,tokens=count,clipped=clipped,sha256=digest(prompt.encode()))
        clipped = True
        if topics:
            topics.pop()
        elif title:
            title = title[:-1].rstrip()
        elif guests:
            guests.pop()
        elif show:
            show = show[:-1].rstrip()
        else:
            raise ValueError("提示 token 预算不足")


def norm(text):
    return "".join(c.lower() if c.isascii() else c for c in text
                   if not c.isspace() and unicodedata.category(c)[0] not in "PS")


def grams(text):
    return {text[i:i+4] for i in range(len(text)-3)}


def filter_echo_segments(segments,prompt,skipped=()):
    p = norm(prompt)
    keep,log,history = [],[],[]
    for i,seg in enumerate(segments):
        raw = seg["text"].strip()
        text = re.sub(r"(^|[。！？；\s])"+re.escape(PREFIX), r"\1",raw).strip()
        t = norm(text)
        history.append(t)
        g = grams(t)
        ratio = len(g & grams(p))/max(1,len(g))
        suspect = (len(t)>=6 and t in p) or (len(g)>=3 and ratio >= (.35 if i<2 or i>=len(segments)-2 else .5))
        repeat = i>=2 and history[-3:]==[t]*3
        near = any(abs(seg["start"]-b/RATE)<=.5 or abs(seg["end"]-a/RATE)<=.5 for a,b in skipped)
        zh = re.sub(r"[\r\n]+"," ",simplified(text))
        log.append(dict(raw=raw,start=seg["start"],end=seg["end"],overlap=ratio,suspected=suspect,
                        repeat=repeat,review=repeat or near or seg.get("avg_logprob",0)<-1,
                        converted=sum(a!=b for a,b in zip(text,zh)),action="drop" if not zh else
                        "strip_instruction" if text!=raw else "keep"))
        if not zh:
            continue
        words = seg.get("words") or []
        if len(zh)>120 and words and "".join(w["word"] for w in words).strip()==text and all(
                seg["start"]<=w["start"]<w["end"]<=seg["end"] and
                (not k or words[k-1]["end"]<=w["start"]) for k,w in enumerate(words)):
            first = 0
            for k,w in enumerate(words):
                if k+1==len(words) or re.search("[。！？!?]$",w["word"]) or words[k+1]["start"]-w["end"]>=1.2:
                    part = simplified("".join(x["word"] for x in words[first:k+1]).strip())
                    if part:
                        keep.append(dict(zh=re.sub(r"[\r\n]+"," ",part),start=words[first]["start"],end=w["end"]))
                    first = k+1
        else:
            log[-1]["long_unsplit"] = len(zh)>120
            keep.append(dict(zh=zh,start=seg["start"],end=seg["end"]))
    return keep,log


def normalize(rows,d):
    result = []
    for row in rows:
        a,b = number(row["start"]),number(row["end"])
        check(0<=a<b<=d,"越界")
        if result and result[-1]["t_end"]>a:
            prev = result[-1]
            check(prev["t_start"]<a and b>prev["t_end"] and prev["t_end"]-a<=.1200000001,"倒序/嵌套/重叠")
            prev["t_end"] = a = (a+prev["t_end"])/2
        result.append(dict(id=f"seg-{len(result)+1:05d}",zh=row["zh"],t_start=a,t_end=b))
    for row in result:
        for key in ("t_start","t_end"):
            row[key] = min(math.floor(d*1000),math.floor(row[key]*1000+.5))/1000
        check(row["t_start"]<row["t_end"],"毫秒舍入塌缩")
    return result


def transcript(data,audio,d):
    check(set(data)=={"timeline","audio_sha256","segments"} and data["timeline"]==TIMELINE,TR)
    summary = sc.validate_transcript_zh(encode(data),expected_audio_sha256=audio)
    sc.require_first_publish_seekable_transcript(summary,expected_audio_sha256=audio,duration_sec=d)
    end,body = 0,[]
    for i,row in enumerate(data["segments"],1):
        check(set(row)=={"id","zh","t_start","t_end"} and row["id"]==f"seg-{i:05d}","行 ID")
        check(end<=number(row["t_start"])<number(row["t_end"])<=d,"句轴")
        end = row["t_end"]
        body.append(string(row["zh"]))
        check(row["zh"]==body[-1] and "\n" not in body[-1] and "\r" not in body[-1],"行文本")
    text = "\n".join(body)
    check(end>=max(.85*d,d-180) and CJK.search(text) and digest(text.encode())==summary["transcript_hash_sha256"],"末句/正文")
    return summary


OPTIONS = dict(language="zh",task="transcribe",word_timestamps=True,condition_on_previous_text=False,temperature=0)


def engine():
    import mlx.core as mx
    import numpy as np
    from huggingface_hub import snapshot_download
    from mlx_whisper.transcribe import ModelHolder, transcribe
    from mlx_whisper.tokenizer import get_tokenizer
    check(mx.metal.is_available(),"Metal 不可用")
    path = snapshot_download(WHISPER_ZH_MODEL,revision=WHISPER_ZH_REVISION,local_files_only=True)
    weights = {p.name:sha(p.resolve()) for p in Path(path).iterdir() if p.suffix in (".npz",".safetensors")}
    check(weights,"缺权重")
    weights["config"] = sha((Path(path)/"config.json").resolve())
    model = ModelHolder.get_model(path,mx.float16)
    tokenizer = get_tokenizer(True,num_languages=model.num_languages,language="zh",task="transcribe")
    def infer(data,prompt):
        try:
            out = transcribe(np.frombuffer(data,dtype="<i2").astype(np.float32)/32768,
                             path_or_hf_repo=path,initial_prompt=prompt,**OPTIONS)
            check(ModelHolder.model is model,"模型被替换")
            # MLX timestamp metadata can include NumPy scalars.
            return json.loads(json.dumps(out["segments"], default=lambda x: x.tolist(), allow_nan=False))
        finally:
            if hasattr(mx,"clear_cache"):
                mx.clear_cache()
    versions = {p:importlib.metadata.version(p) for p in ("mlx-whisper","mlx","numpy","huggingface-hub")}
    return tokenizer,model.dims.n_text_ctx,infer,dict(weights=weights,versions=versions),mx.get_peak_memory


def cached(path,key,i,part):
    item = load(path)
    check(item["complete"] is True and item["key"]==key and item["index"]==i and
          item["sha256"]==digest(encode(item["payload"])) and item["part"]==part
          and [v["interval"] for v in item["payload"]]==part["active"],"缓存损坏")
    return item


def asr(j,a):
    started = time.monotonic()
    prepared(j)
    sample = getattr(a,"sample_only",False)
    dest = j/"sample" if sample else j
    params = {k:getattr(a,k) for k in ("min_chunk_sec","max_chunk_sec","hard_max_sec","smooth_ms","silence_skip_sec")}
    m = load(j/PREP)
    d = m["audio_duration_sec"]
    decode = ["-ac","1","-ar","16000","-f","s16le"]
    with tempfile.TemporaryDirectory(dir=j) as tmp:
        path = Path(tmp)/"audio.pcm"
        tool("ffmpeg","-v","error","-xerror","-i",j/AUDIO,*decode,path)
        with path.open("rb") as file, mmap.mmap(file.fileno(),0,access=mmap.ACCESS_READ) as pcm:
            n = len(pcm)//2
            with memoryview(pcm).cast("h") as samples:
                parts = find_silence_valley_chunks(samples,**params)
            tok,ctx,infer,model,peak = engine()
            prompt = build_initial_prompt(load(j/META),(j/"notes.txt").read_text(),tok,ctx)
            spec = dict(id=j.name,sample=sample,source=m["source_sha256"],audio=m["audio_sha256"],
                        pcm=digest(pcm),samples=n,name=WHISPER_ZH_MODEL,revision=WHISPER_ZH_REVISION,
                        model=model,decode=decode,ffmpeg=m["ffmpeg_version"],options=OPTIONS,prompt=prompt,
                        params=params,parts=parts,converter=CONVERTER,filter_version=1)
            f = digest(encode(spec))
            indices = sorted({0,len(parts)-1,next(i for i,p in enumerate(parts) if p["end"]>n//2)}) if sample else range(len(parts))
            keys,items = [],[]
            for i in indices:
                part = parts[i]
                key = digest(encode([f,i,part,digest(pcm[2*part["start"]:2*part["end"]])]))
                keys.append(key)
                target = canonical(dest/"chunks"/f/f"chunk-{i:04d}.json")
                if a.resume:
                    try:
                        cached(target,key,i,part)
                        continue
                    except (OSError,ValueError,KeyError,TypeError):
                        pass
                start = time.monotonic()
                payload = [dict(interval=[x,y],segments=infer(pcm[x*2:y*2],prompt["prompt"])) for x,y in part["active"]]
                elapsed = time.monotonic()-start
                write(target,dict(key=key,index=i,part=part,payload=payload,sha256=digest(encode(payload)),complete=True,
                                  seconds=elapsed,rtf=elapsed*RATE/(part["end"]-part["start"]),
                                  rss=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss))
            for i,key in zip(indices,keys):
                items.append(cached(dest/"chunks"/f/f"chunk-{i:04d}.json",key,i,parts[i]))
    if not sample:
        write(j/"asr-raw.json",dict(chunks=[v["payload"] for v in items]))
    rows,log,empty,gaps = [],[],[],[0]
    for item in items:
        for area in item["payload"]:
            x,y = area["interval"]
            segs = area["segments"]
            if not segs:
                empty.append(dict(interval=[x,y],reason="无识别结果"))
            for seg in segs:
                for w in [seg,*seg.get("words",[])]:
                    w["start"] = number(w["start"])+x/RATE
                    w["end"] = number(w["end"])+x/RATE
                    check(x/RATE<=w["start"]<=w["end"]<=min(y/RATE,d)+.120000001,"越活跃区")
                    w["end"] = min(w["end"],y/RATE,d)
            kept,diag = filter_echo_segments(segs,prompt["prompt"],item["part"]["skipped"])
            gaps.extend(b-a for a,b in zip([x/RATE]+[v["end"] for v in kept],
                                           [v["start"] for v in kept]+[y/RATE]))
            rows.extend(kept)
            log.extend(diag)
    seconds = sum((parts[i]["end"]-parts[i]["start"])/RATE for i in indices)
    elapsed = time.monotonic()-started
    chars = sum(len(v["raw"]) for v in log)
    diag = dict(fingerprint=f,review=log,empty=empty,seconds=seconds,model_loads=1,
                elapsed=elapsed,rtf=elapsed/seconds,estimated_seconds=d*elapsed/seconds,
                chunk_rtf=[v["rtf"] for v in items],max_rtf=max(v["rtf"] for v in items),
                rss=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,metal_peak=peak(),
                traditional_ratio=sum(v["converted"] for v in log)/max(1,chars),
                silence_ratio=sum(b-a for p in parts for a,b in p["skipped"])/n,
                fallback=[p["end"] for p in parts if p["reason"]=="fallback_min_energy"],
                repeats=sum(v["repeat"] for v in log),longest_gap=max(gaps),
                names="未抽听",coverage_unknown=["音乐","广告","低音量"])
    diag["converter"] = CONVERTER
    diag["conversion_limited"] = CONVERTER.startswith("limited-")
    diag["sampled_intervals"] = [[parts[i]["start"],parts[i]["end"]] for i in indices]
    write(dest/("asr-sample-report.json" if sample else "asr-diagnostics.json"),diag)
    if sample:
        return
    check(not empty,"活跃区为空，需复核")
    tr = dict(timeline=TIMELINE,audio_sha256=m["audio_sha256"],segments=normalize(rows,d))
    transcript(tr,m["audio_sha256"],d)
    write(j/TR,tr)
    write(j/"asr-manifest.json",dict(spec=spec,fingerprint=f,keys=keys,prepared=sha(j/"prepared.json"),transcript=sha(j/TR)))


BUCKETS = dict(claims="claim",methods="method",quotes="quote",open_questions="open",entities="entity")


def date(value):
    check(datetime.datetime.fromisoformat(string(value)).utcoffset() is not None,"时间缺时区")


def compact(text):
    return "".join(string(text).split())


def review(packet,ident,tr,d,raw_sha,diagnostics=None):
    h = tr["transcript_hash_sha256"]
    meta = packet["review_meta"]
    check(not sc.is_placeholder_deep_packet(packet) and packet["work_id"]==ident
          and packet["schema_id"]=="general" and packet["mode"]=="deep"
          and packet.get("status","ready")=="ready" and packet["claims"],"审校包身份")
    check(set(packet)<=set(BUCKETS)|set("schema_version work_id schema_id mode transcript_hash summary_line review_meta packet_id created_at status".split()),"未知字段")
    summary = string(packet["summary_line"])
    check(10<=len(summary)<=120 and CJK.search(summary) and not re.search(
        r"mock|fixture|placeholder|占位|示例摘要|待补|降级|提炼失败",summary+str(packet.get("packet_id","")),re.I),"摘要/包 ID")
    check(set(meta)<={"provider","reviewed_at","note","transcript_body_sha256"} and
          meta["provider"]=="offline-reviewed" and string(meta["note"]),"审校记录")
    date(meta["reviewed_at"])
    check(meta.get("transcript_body_sha256",h)==h and (packet["transcript_hash"]==h or
          packet["transcript_hash"]==h[:16] and meta.get("transcript_body_sha256")==h),"正文指纹")
    standard = "packet_id" in packet or "created_at" in packet
    if not standard or "schema_version" in packet:
        check(type(packet["schema_version"]) is int and packet["schema_version"]==1,"schema_version")
    if standard:
        check(string(packet["packet_id"]) and packet["status"]=="ready" and set(BUCKETS)<=packet.keys(),"标准包")
        date(packet["created_at"])
    else:
        packet.update(packet_id=ident+"-original-zh-"+raw_sha[:16],created_at=meta["reviewed_at"],status="ready")
        for k in BUCKETS:
            packet.setdefault(k,[])
    packet["transcript_hash"] = h
    expected,seen,report = [],set(),[]
    lines = tr["data"]["segments"]
    texts = [compact(r["zh"]) for r in lines]
    for bucket,kind in BUCKETS.items():
        check(isinstance(packet[bucket],list),bucket)
        for item in packet[bucket]:
            key = string(item["id"])
            extra = {"method":{"title","steps","span"},"entity":{"type","name_src","name_zh"}}.get(kind,{"text","span"})
            check(set(item)<=extra|{"id","status","confidence","low_confidence","t_start","t_end"} and
                  key==item["id"] and key not in seen and item["status"]=="confirmed" and
                  item.get("low_confidence",False) is False and 0<=number(item.get("confidence",1))<=1,key)
            seen.add(key)
            for time_key in ("t_start","t_end"):
                if time_key in item:
                    number(item.pop(time_key))
            if kind=="entity":
                string(item["type"])
                string(item["name_src"])
                check(isinstance(item.get("name_zh",""),str),key)
                continue
            if kind=="method":
                text = string(item["title"])
                check(isinstance(item["steps"],list) and all(isinstance(x,str) for x in item["steps"]),key)
                step = next((x.strip() for x in item["steps"] if x.strip()),"")
                if step and step!=text:
                    text += "："+step
            else:
                text = string(item["text"])
            span = string(item["span"])
            needle = compact(span)
            hits = [r for r,t in zip(lines,texts) if needle in t]
            durations = [r["t_end"]-r["t_start"] for r in hits]
            reason = ("文本太短" if min(len(needle),len(compact(text)))<8 else "匹配不唯一" if len(hits)!=1
                      else "时长" if durations[0]<1 or hits[0]["t_end"]>d else "")
            report.append(dict(kind=kind,id=key,count=len(hits),lines=[r["id"] for r in hits],durations=durations,reason=reason))
            if not reason:
                expected.append(dict(id=kind+"-"+key,source_kind=kind,source_point_id=key,viewpoint_text=text,
                                     span=span,index_include=True,t_start=hits[0]["t_start"],t_end=hits[0]["t_end"]))
    if diagnostics:
        write(diagnostics,dict(matches=report))
    check(not any(r["reason"] for r in report) and len({math.floor(v["t_start"]*1e6+.5) for v in expected})>=2,"逐条点段预查失败")
    check(not sc.is_placeholder_deep_packet(packet) and sc.validate_extract_packet(encode(packet),episode_id=ident)["is_deep_ready"],"导读未就绪")
    args = dict(episode_id=ident,audio_sha256=tr["audio_sha256"],duration_sec=d,transcript_summary=tr)
    point = sc.build_point_listen_from_bound_segments(**args,packet=packet)
    check(point and encode(point["viewpoints"])==encode(expected),"点段重建不符")
    result = sc.validate_point_listen(encode(point),**args,extract_packets=[packet])
    check(result["qualified_count"]>=2,"不同落点不足")
    sc.assert_sidecar_transcript_alignment(h[:16],[packet],result["index"],require_point_listen=True)
    return packet,point


def document(tr):
    return dict(schema_version=1,content_type="podcast_original_zh",audio_kind="original_zh",language="zh",
                timeline_basis=TIMELINE,transcript_status="machine_transcribed",transcript_body_sha256=tr["transcript_hash_sha256"],
                segments=[dict(row,order=i,is_ad=False) for i,row in enumerate(tr["data"]["segments"])])


def render(prep,prep_sha,f,tr,doc_sha,sides):
    rows = tr["data"]["segments"]
    check(HEX.fullmatch(f),"ASR 指纹")
    keys = "delivery_mode transcode_codec transcode_bitrate source_identity_sha256 audio_sha256 audio_bytes audio_duration_sec sample_rate channels"
    return dict(schema_version=1,render_mode="original_zh",audio_kind="original_zh",asr_model=WHISPER_ZH_MODEL,
                asr_revision=WHISPER_ZH_REVISION,asr_language="zh",asr_fingerprint=f,document_sha256=doc_sha,
                prepare_receipt_sha256=prep_sha,transcript_body_sha256=tr["transcript_hash_sha256"],
                segment_count=len(rows),first_t_start=rows[0]["t_start"],last_t_end=rows[-1]["t_end"],
                sidecar_sha256=sides,**{k:prep[k] for k in keys.split()})


def validate_anchors(folder,ident,audio,d):
    tr = transcript(load(folder/TR),audio,d)
    packet,point = review(load(folder/EXT),ident,tr,d,sha(folder/EXT))
    check(encode(packet)==regular(folder/EXT).read_bytes()==regular(folder/LIVE).read_bytes() and
          encode(point)==regular(folder/POINT).read_bytes(),"导读或点段不一致")
    return tr


def validate_audio_receipt(folder,s,p,duration=None):
    actual = metrics(folder/AUDIO)
    d = actual["audio_duration_sec"]
    check(abs(number(p["audio_duration_sec"])-d)<=.25 and (duration is None or abs(number(duration)-d)<=.25)
          and 0<number(s["source_duration_sec"]) and abs(s["source_duration_sec"]-d)<=max(1,.002*d),"时长")
    actual["audio_duration_sec"] = p["audio_duration_sec"]
    peak = p["source_peak_dbfs"]
    check(peak is None or type(peak) is float and math.isfinite(peak), "源峰值")
    limiter = limiter_for(p["delivery_mode"], peak)
    if limiter:
        check(actual["output_peak_dbfs"] is not None and actual["output_peak_dbfs"] <= -0.5
              and abs(s["source_duration_sec"]-d) <= .1, "限幅峰值或时长")
    args = p["encoder_args"]
    bitrate = p["transcode_bitrate"]
    if p["delivery_mode"]=="remux_copy":
        check(peak == actual["output_peak_dbfs"] and args==[] and bitrate is None and p["transcode_codec"] is None and
              actual["audio_sha256"]==s["source_sha256"] and actual["audio_bytes"]==s["source_bytes"],"复用")
    else:
        check(p["delivery_mode"]=="transcode_mp3" and p["transcode_codec"]=="libmp3lame" and
              bitrate in ("96k","128k") and actual["bitrate_bps"]==int(bitrate[:-1])*1000 and
              isinstance(args,list) and len(args)>4 and
              args==encoder_args(string(args[4]),bitrate,string(args[-1]),limiter),"编码记录")
    expected = dict(schema_version=1,source_identity_sha256=sha(folder/SRC),source_sha256=s["source_sha256"],
                    source_bytes=s["source_bytes"],delivery_mode=p["delivery_mode"],transcode_codec=p["transcode_codec"],
                    source_peak_dbfs=peak,limiter_applied=limiter is not None,limiter_filter=limiter,
                    transcode_bitrate=bitrate,encoder_args=args,ffmpeg_version=string(p["ffmpeg_version"]),**actual)
    check(encode(expected)==encode(p),PREP)
    return d


def validate_render(folder,anchor,job,duration):
    from studio_publish_icloud import _detect_audio_max_volume_db,episode_title
    p,s,m,r = load(job/PREP),load(folder/SRC),load(job/META),load(folder/RENDER)
    check(set(s)==set("schema_version kind source_url show title language source_sha256 source_bytes source_duration_sec".split())
          and type(s["schema_version"]) is int and s["schema_version"]==1 and s["kind"]=="original_zh_audio"
          and s["language"]=="zh" and HEX.fullmatch(s["source_sha256"]) and type(s["source_bytes"]) is int and s["source_bytes"]>0,SRC)
    check(m==metadata(job.name,s,m["guests"]) and episode_title(job,job.name)==s["title"],META)
    d = validate_audio_receipt(folder,s,p,duration)
    check(_detect_audio_max_volume_db(folder/AUDIO,timeout=max(120,math.ceil(d/20))) > -55,"静音")
    tr = validate_anchors(anchor,job.name,p["audio_sha256"],d)
    check(encode(document(tr))==encode(load(folder/DOC)),DOC)
    expected = render(p,sha(job/PREP),r["asr_fingerprint"],tr,sha(folder/DOC),{n:sha(anchor/n) for n in SIDES})
    check(encode(expected)==encode(r),RENDER)
    return dict(mode="original_zh",audio_sha256=p["audio_sha256"],receipt_sha256=sha(folder/RENDER),
                duration_sec=d,segments=r["segment_count"])


def clear(report,b):
    from shengjian_audio_preflight import refuse_if_blocked_or_review
    refuse_if_blocked_or_review(report)
    findings = [v for v in report["findings"] if v["code"]=="segment_integrity"]
    check(len(findings)==1 and findings[0]["severity"]=="CLEAR" and findings[0]["mode"]=="original_zh"
          and findings[0]["receipt_sha256"]==sha(b/RENDER) and report["source_info"]["source_sha256"]==sha(b/AUDIO),"预检未绑定")


def files(b):
    return {p.name:sha(p) for p in b.iterdir() if p.name not in (PACKAGE,"preflight","private-listen.json")}


def permit(b,library):
    r = b.parents[1]
    check(canonical(b)==r/"ready"/b.name and b.parent.name=="ready" and
          library==canonical(library)==r/"library" and library.is_dir(),"隔离库路径")
    c = load(r/"jobs"/b.name/"current.json")
    receipt = load(b/PACKAGE)
    required = (ASSETS - {"episode.json"}) | {PREP, META, "package-preflight.json"}
    names = set(receipt["files"])
    check(required <= names and len(names-required) <= 1 and
          names-required <= {"cover.jpg","cover.png","cover.webp"} and
          HEX.fullmatch(receipt["review_sha256"]), "交付文件清单")
    check(c["status"]=="ready" and c["sha256"]==sha(b/PACKAGE) and c["attempt_id"]==receipt["attempt_id"]
          and receipt["run_id"]==root_id(r) and receipt["id"]==b.name and receipt["files"]==files(b)
          and receipt["asr_fingerprint"]==load(b/RENDER)["asr_fingerprint"]
          and receipt["clear_sha256"]==sha(b/"package-preflight.json"),"发布许可失效")
    clear(load(b/"package-preflight.json"),b)
    preflight = canonical(b/"preflight")
    if preflight.exists():
        check(preflight.is_dir(), "预检目录异常")
        for entry in preflight.iterdir():
            regular(entry, single_link=True)
    status = canonical(b/"private-listen.json")
    if status.exists():
        regular(status, single_link=True)
    return c


def checked_manifest(j, prep):
    m = load(j/"asr-manifest.json")
    f, spec = m["fingerprint"], m["spec"]
    check(f == digest(encode(spec)) and spec["sample"] is False and spec["source"] == prep["source_sha256"]
          and HEX.fullmatch(spec["audio"]) and HEX.fullmatch(m["prepared"]) and m["transcript"] == sha(j/TR),
          "全量清单")
    parts = m["spec"]["parts"]
    check(parts and len(parts)==len(m["keys"])==len(set(m["keys"])),"缺片或重复片")
    previous = 0
    for i,part in enumerate(parts):
        check(part["start"] == previous < part["end"], "分片断轴")
        previous = part["end"]
        cached(j/"chunks"/f/f"chunk-{i:04d}.json",m["keys"][i],i,part)
    check(previous == m["spec"]["samples"] and m["spec"]["id"] == j.name and
          m["spec"]["name"] == WHISPER_ZH_MODEL and m["spec"]["revision"] == WHISPER_ZH_REVISION,
          "分片覆盖或模型不符")
    return m


def rebind_record(m, prep):
    old, new = m["spec"]["audio"], prep["audio_sha256"]
    check(prep["limiter_applied"] is True and old != new and
          abs(m["spec"]["samples"]/RATE - prep["audio_duration_sec"]) <= .1, "限幅重绑定条件")
    return dict(from_audio_sha256=old, to_audio_sha256=new, source_sha256=prep["source_sha256"],
                limiter_applied=True)


def rebind_transcript(j):
    prepared(j)
    prep = load(j/PREP)
    check(prep["limiter_applied"] is True, "仅限幅成片允许重绑定")
    d = validate_audio_receipt(j, load(j/SRC), prep)
    m = checked_manifest(j, prep)
    check("audio_rebind" not in m, "已有重绑定记录")
    record = rebind_record(m, prep)
    data = load(j/TR)
    transcript(data, record["from_audio_sha256"], d)
    data["audio_sha256"] = record["to_audio_sha256"]
    transcript(data, prep["audio_sha256"], d)
    # The manifest commits the pair. A partial write must never permit packaging.
    original = regular(j/TR).read_bytes()
    check(digest(original) == m["transcript"], "转写变化")
    write(j/TR, data)
    try:
        write(j/"asr-manifest.json", dict(m, prepared=sha(j/"prepared.json"),
              transcript=sha(j/TR), audio_rebind=record))
    except BaseException:
        write(j/TR, original)
        raise


def package(j,b,review_path,run_id,attempt):
    from shengjian_audio_preflight import run_preflight
    p = prepared(j)
    prep = load(j/PREP)
    m = checked_manifest(j, prep)
    f = m["fingerprint"]
    check(m["prepared"] == sha(j/"prepared.json"), "准备清单已变化")
    if "audio_rebind" in m:
        check(encode(m["audio_rebind"]) == encode(rebind_record(m, prep)), "重绑定记录")
    else:
        check(m["spec"]["audio"] == p["files"][AUDIO], "转写音频")
    d = prep["audio_duration_sec"]
    tr = transcript(load(j/TR),p["files"][AUDIO],d)
    raw_sha = sha(review_path)
    packet,point = review(load(review_path),j.name,tr,d,raw_sha,j/f"matches-{attempt}.json")
    check(sha(review_path)==raw_sha,"审校原件变化")
    with tempfile.TemporaryDirectory(dir=b.parents[1],prefix=".stage-") as tmp:
        stage = Path(tmp)/j.name
        stage.mkdir()
        for n,h in p["files"].items():
            if n!="notes.txt":
                shutil.copy2(j/n,stage/n)
                check(sha(stage/n)==h,n)
        for n,data in ((TR,tr["data"]),(DOC,document(tr)),(EXT,packet),(LIVE,packet),(POINT,point)):
            write(stage/n,data)
        write(stage/RENDER,render(prep,sha(stage/PREP),f,tr,sha(stage/DOC),{n:sha(stage/n) for n in SIDES}))
        report = run_preflight(stage/AUDIO,output_dir=stage/"preflight",studio_job=stage)
        write(j/f"preflight-{attempt}.json",report)
        clear(report,stage)
        write(stage/"package-preflight.json",report)
        write(stage/PACKAGE,dict(run_id=run_id,attempt_id=attempt,id=j.name,asr_fingerprint=f,
              review_sha256=raw_sha,clear_sha256=sha(stage/"package-preflight.json"),files=files(stage)))
        for path in stage.iterdir():
            sync(path)
        sync(stage)
        stage.rename(b)
        sync(b.parent)
        write(j/"current.json",dict(status="ready",attempt_id=attempt,sha256=sha(b/PACKAGE)))


def parser():
    root = argparse.ArgumentParser(allow_abbrev=False)
    sub = root.add_subparsers(dest="command",required=True)
    for name in ("prepare-audio","asr","rebind-transcript","package","run"):
        p = sub.add_parser(name,allow_abbrev=False)
        p.add_argument("--job-dir",type=Path,required=True)
        if name in ("prepare-audio","run"):
            for field in ("episode-id","source-url","title","show","source-audio"):
                p.add_argument("--"+field,required=True)
            mode = p.add_mutually_exclusive_group()
            mode.add_argument("--reuse-mp3",action="store_true")
            mode.add_argument("--bitrate",choices=["96k","128k"])
            p.add_argument("--guests",default="")
            p.add_argument("--show-notes")
            p.add_argument("--cover")
        if name in ("asr","run"):
            for key,default in zip(("min-chunk-sec","max-chunk-sec","hard-max-sec","smooth-ms","silence-skip-sec"),(240,300,330,50,4.0)):
                p.add_argument("--"+key,type=type(default),default=default)
            p.add_argument("--resume",action=argparse.BooleanOptionalAction,default=True)
            if name=="asr":
                p.add_argument("--sample-only",action="store_true")
        if name in ("package","run"):
            p.add_argument("--extract-input",required=name=="package")
    return root


def execute(argv,j):
    with locked(j) as run_id:
        r = j.parents[1]
        b = r/"ready"/j.name
        sample = argv[0]=="asr" and "--sample-only" in argv
        attempt = uuid.uuid4().hex
        if not sample:
            write(j/"current.json",dict(status="building",attempt_id=attempt))
            canonical(b)
            for old in [b,*r.glob(".stage-*/"+j.name)]:
                if canonical(old).is_dir():
                    gone = r/(".retired-"+uuid.uuid4().hex)
                    old.rename(gone)
                    shutil.rmtree(gone)
                    if old != b and not any(old.parent.iterdir()):
                        old.parent.rmdir()
            # A fresh preparation invalidates the old prepared hash. Keep the ASR
            # evidence for explicit rebind; only a new ASR run replaces it.
            if argv[0] in ("run","asr"):
                (j/"asr-manifest.json").unlink(missing_ok=True)
            if argv[0] in ("prepare-audio","run"):
                (j/"prepared.json").unlink(missing_ok=True)
        try:
            a = parser().parse_args(argv)
            check(a.job_dir==j,"job-dir")
            if a.command in ("prepare-audio","run"):
                prepare_delivery_mp3(j,a)
            if a.command in ("asr","run"):
                asr(j,a)
            if a.command=="rebind-transcript":
                rebind_transcript(j)
            if a.command in ("package","run"):
                if not a.extract_input:
                    return 2,"NEEDS_REVIEW",j/TR
                package(j,b,a.extract_input,run_id,attempt)
                return 0,"READY",b
            return 0,"OK",j/"sample" if sample else j
        except BaseException as exc:
            if not sample and b.is_dir():
                shutil.rmtree(b)
            write(j/f"error-{attempt}.json",dict(error=str(exc)))
            raise


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    j = None
    started = time.monotonic()
    try:
        early = argparse.ArgumentParser(add_help=False,allow_abbrev=False)
        early.add_argument("--job-dir",type=Path,required=True)
        if "-h" in argv or "--help" in argv:
            parser().parse_args(argv)
        j = early.parse_known_args(argv)[0].job_dir
        code,status,path = execute(argv,j)
    except SystemExit as exc:
        if not exc.code:
            return 0
        code,status,path = 2,"USAGE",None
    except Exception as exc:
        print(str(exc) or type(exc).__name__,file=sys.stderr)
        code,status,path = 1,"ERROR",None
    print(encode(dict(stage=argv[0] if argv else None,id=j.name if j else None,status=status,
                      path=str(path) if path else None,seconds=time.monotonic()-started)).decode())
    return code


if __name__=="__main__":
    sys.exit(main())
