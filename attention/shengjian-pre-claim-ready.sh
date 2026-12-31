#!/usr/bin/env bash
# 声间装机 / 宣称可听前的源码与二进制探针。
# 先校验远端构建源及对应的 CURRENT 包；普通源码检查显式用 --source-only。
# 这里锁会反复回潮的字符串：继续播放、听后感、mock 不得冒充 ready。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

fail() {
  echo "FAIL $*" >&2
  exit 1
}

if [[ $# -eq 0 ]]; then
  record=${SHENGJIAN_BUILD_RECORD-dist/CURRENT-iphoneos.sha.txt}
  python3 scripts/shengjian_remote_tip.py --build-record "$record" -- "${SHENGJIAN_REMOTE_TIP:-}"
  echo "ok  CURRENT-iphoneos 构建源、远端分支及对应包的二进制探针"
elif [[ $# -ne 1 || "$1" != --source-only ]]; then
  fail "未知检查模式"
fi

python3 - "$root" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
app = root / "ios/PrivateListen/PrivateListen"

def fail(msg):
    print(f"FAIL {msg}", file=sys.stderr)
    sys.exit(1)

def read(name):
    path = app / name
    if not path.is_file():
        fail(f"缺少 {path.relative_to(root)}（播放页/资料库源码不在 App 目录里）")
    return path.read_text()

continue_src = read("ContinueListening.swift")
if "static let displayLimit = 1" not in continue_src:
    fail("继续播放必须只留 1 张卡")
if "static let minimumPlayedSeconds = 0.0" not in continue_src:
    fail("短播门槛 minimumPlayedSeconds 丢了")
if "seconds > minimumPlayedSeconds" not in continue_src:
    fail("继续播放资格没有走短播门槛")
if "mark.seconds >= 5" in continue_src:
    fail("ContinueListening 又把 >= 5 秒写回继续播放资格")
if "func acceptsProgressSample" not in continue_src or "clipSuppressListenMark" not in continue_src:
    fail("听这段闸不在 ContinueListening")
if "playheadToPersist" not in continue_src or "afterLeavingPlayer" not in continue_src:
    fail("短播回库旅程没有留在 ContinueListening")

player = read("PlayerView.swift")
note = player.find("ListenNoteSection(")
extract = player.find("ExtractDetailSection(")
if note < 0 or extract < 0 or not note < extract:
    fail("播放页听后感必须在提炼区块之前")
appear = player.split(".onAppear", 1)[1].split(".onDisappear", 1)[0]
if "acknowledgeContinue" not in appear:
    fail("打开播放页要 acknowledgeContinue（取消左滑隐藏，不是把刚打开的集藏掉）")
if "dismissContinue" in appear:
    fail("打开播放页不能 dismissContinue")
if "ListenNoteSection(" not in player or "ExtractDetailSection(" not in player:
    fail("播放页缺少听后感或提炼区块")
if "openEpisode()" not in appear or "autoplay: !library.isFinished(episode)" not in player:
    fail("打开已听完的播放页必须保留完成状态，等待主动播放")
disappear = player.split(".onDisappear", 1)[1].split("private func openEpisode", 1)[0]
if "player.checkpoint()" not in disappear:
    fail("离开播放页必须保存本集实际停点")

model = read("PlayerModel.swift")
if "playheadToPersist" not in model:
    fail("离开播放器没有把真实播放头写入 ListenMark")
if "guard !clipSuppressListenMark, positionTrusted else { return false }" not in model:
    fail("听这段仍必须拦住 checkpoint")
if "PlayerPlaybackPolicy.shouldRestartFromBeginning" not in model:
    fail("播放到终点再点播放必须走重头开播策略")
if "PlayerPlaybackPolicy.sanitizedSeekLanding(" not in model or "podcastProgress.noteTrustedOrigin(landed, fromSeek: true)" not in model:
    fail("seek 落地后不能再让旧终点时钟盖掉 0")
if model.count("PlayerPlaybackPolicy.didLandSeek(") < 2:
    fail("续听与主动定位都必须验证实际落点")
if "self?.handleTimeUpdate()" not in model:
    fail("播放周期回调必须使用当前 AVPlayer 时钟")
if "PlayerPlaybackPolicy.playbackStartAnchor(" not in model or "podcastProgress.beginPlayback(at: startAnchor)" not in model or \
        "podcastProgress.observeTimeUpdate(seconds: seconds, isPlaying: isPlaying || player.rate > 0)" not in model:
    fail("播客必须等真实播放时钟推进才回写进度")
if not all(term in model for term in (
        "podcastProgress.shouldFinishNearEnd(playhead: playhead, duration: duration)",
        "onProgress(currentID, current, duration, finishedNearEnd)", "onProgress?(currentID, current, duration, true)")):
    fail("本轮点段进入已听后，后续进度不能被当成复听")
library_view = read("LibraryView.swift")
if "library.remember(episode: episode, seconds: seconds, duration: duration, finished: finished, persistMode:" not in " ".join(library_view.split()):
    fail("播放的完成状态没有传给资料库")
if "player.resetPodcastProgress(for: episode)" not in player:
    fail("手动标已听必须阻止播放器还写回已清除的复听游标")

policy = read("PlayerPlaybackPolicy.swift")
if "shouldRestartFromBeginning" not in policy or "progressAfterSeek" not in policy:
    fail("PlayerPlaybackPolicy 缺终点重播 / seek 持久化规则")

store = read("LibraryStore.swift")
if "entry.seconds >= 5" not in store:
    fail("在听芯片的 5 秒门槛被挪走了")
if "continueTouched[mediaKey]" not in store:
    fail("ListenMark 写入没有更新 continueTouched")
if "replaySeconds: entry.replaySeconds" not in store:
    fail("资料库必须把复听游标传给继续播放筛选")

section = read("ContinueListeningSection.swift")
if "继续播放" not in section:
    fail("继续播放标题丢了")

note_src = read("ListenNoteSection.swift")
if "听后感" not in note_src:
    fail("听后感文案丢了")
if "ListenNoteEditor(" not in note_src:
    fail("听后感必须用可滚动的 ListenNoteEditor（不能只剩夹在 ScrollView 里的 TextEditor）")
if "revealEndToken" not in note_src:
    fail("长听后感重开要能露出文末（revealEndToken）")
if "listenNotes.saveDraft(episodeId: loadedEpisodeId" not in note_src:
    fail("听后感草稿必须按加载的集写回本地存储")
leave = note_src.split("func leave(store: ListenNoteStore)", 1)[-1].split("func saveQuote", 1)[0]
if ("player.leaveDraft(for: episode.id, store: listenNotes)" not in disappear
        or "draft.leave(store: store)" not in model
        or "commitTask?.cancel()" not in leave
        or "guard let id = loadedEpisodeId, editedDraft, !store.isReadOnly" not in leave
        or "store.saveDraft(episodeId: id, text: draftText, tags: tags)" not in leave):
    fail("离开听后感时必须立即保存，不能只等待防抖任务")
read("ListenNoteStore.swift")
if "ListenNoteEditorPolicy.shouldMoveCaretToEndOnFocus" not in read("ListenNoteEditor.swift"):
    fail("听后感首焦规则未接入编辑器")
editor_policy = read("ListenNoteEditorPolicy.swift")
if "shouldRevealEndOnLoad" not in editor_policy or "shouldMoveCaretToEndOnFocus" not in editor_policy:
    fail("ListenNoteEditorPolicy 缺重开露文末 / 首焦到文末规则")

mock = read("MockExtractor.swift")
if "enum ExtractorGate" not in mock or "struct MockExtractor" not in mock:
    fail("ExtractorGate / MockExtractor 结构变了，探针对不上")
import re
gate = mock.split("enum ExtractorGate", 1)[1].split("struct MockExtractor", 1)[0]
gate_code = re.sub(r"///[^\n]*", "", gate)
gate_code = re.sub(r"//[^\n]*", "", gate_code)
if "case mock" in gate_code or "MockExtractor" in gate_code:
    fail("ExtractorGate 不能把缺 key 转到 Mock")
if "missingApiKey" not in gate_code:
    fail("ExtractorGate 缺 missingApiKey")

display = read("ExtractDisplay.swift")
for token in ("mock_not_official", "readyDeepForDisk", "isPlaceholderDeep"):
    if token not in display:
        fail(f"ExtractDisplay 缺 {token}")
chunk = display.split("static func readyDeepForDisk", 1)[1].split("static func", 1)[0]
if "ExtractorGate.route" not in chunk or "return nil" not in chunk:
    fail("无 Live key 时 readyDeepForDisk 必须返回 nil")
if "isPlaceholderDeep(packet)" not in chunk:
    fail("占位 mock 不能通过 readyDeepForDisk")

print("ok  源码探针：继续播放短播 / 听后感在提炼前 / mock 不冒充 ready")
PY
