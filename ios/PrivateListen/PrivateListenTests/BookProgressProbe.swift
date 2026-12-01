import Foundation
@main struct BookProgressProbe {
    static func main() {
        let r = BookPlaybackReference(bookID: "book-a", packageRevision: "r1", chapterID: "c1", audioRevision: "audio1")
        var mark = BookMark(reference: r, bookTitle: "A", chapterTitle: "One")
        mark = BookProgressPolicy.record(mark, seconds: 3.5, duration: 20, playedDelta: 0.5, ended: false, at: 12)
        precondition(mark.seconds == 3.5 && mark.lastActuallyListenedAt == 12 && !mark.finished)
        let paused = BookProgressPolicy.record(mark, seconds: 4, duration: 20, playedDelta: 0, ended: false, at: 20)
        precondition(paused.lastActuallyListenedAt == 12)
        let skipped = BookProgressPolicy.record(mark, seconds: 20, duration: 20, playedDelta: 0, ended: true, at: 21)
        precondition(!skipped.finished)
        precondition(BookProgressPolicy.actualAdvance(previous: 4, current: 18, playing: true, rate: 1) == 0)
        precondition(BookProgressPolicy.actualAdvance(previous: nil, current: 18, playing: true, rate: 1) == 0)
        precondition(BookProgressPolicy.actualAdvance(previous: 3, current: 3.5, playing: false, rate: 1) == 0)
        precondition(BookProgressPolicy.actualAdvance(previous: 3, current: 3.5, playing: true, rate: 1) == 0.5)
        precondition(BookProgressPolicy.merging([.init(start: 1,end: 3),.init(start: 2,end: 4)]).count == 1)
        precondition(BookProgressPolicy.bookWins(bookTouch: 30, podcastTouch: 29))
        precondition(!BookProgressPolicy.bookWins(bookTouch: 30, podcastTouch: 31))
        precondition(!BookProgressPolicy.bookWins(bookTouch: nil, podcastTouch: 31))
        let changed = BookPlaybackReference(bookID: "book-a", packageRevision: "r2", chapterID: "c1", audioRevision: "audio2")
        precondition(r.key != changed.key)
        var heard = BookMark(reference: r, bookTitle: "A", chapterTitle: "One")
        for i in 1...40 { heard = BookProgressPolicy.record(heard, seconds: Double(i)/2, duration: 20, playedDelta: 0.5, ended: i == 40, at: Double(i)) }
        precondition(heard.finished)
        var fast = BookMark(reference: r, bookTitle: "A", chapterTitle: "One")
        var previous: Double? = nil
        for second in 1...9 {
            let clock = Double(second)
            let delta = BookProgressPolicy.actualAdvance(previous: previous, current: clock, playing: true, rate: 2)
            fast = BookProgressPolicy.record(fast, seconds: clock, duration: 10, playedDelta: delta, ended: false, at: clock)
            previous = clock
        }
        let tail = BookProgressPolicy.actualAdvance(previous: previous, current: 10, playing: true, rate: 2)
        fast = BookProgressPolicy.record(fast, seconds: 10, duration: 10, playedDelta: tail, ended: true, at: 10)
        precondition(fast.finished, "2x natural EOF must retain the final played fragment")

        // 1. Missing package -> continueMark nil; bookWins(nil, 10) false
        let m1 = BookProgressPolicy.record(BookMark(reference: r, bookTitle: "A", chapterTitle: "One"), seconds: 5, duration: 20, playedDelta: 1, ended: false, at: 50)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1], dismissed: [], selected: [:], editions: [], isAudioOpenable: { _ in true }) == nil)
        precondition(!BookProgressPolicy.bookWins(bookTouch: nil, podcastTouch: 10))

        // 2. Selected newer rev while older rev mark is newer -> older filtered; nil if no valid newer mark, else newer mark
        let r2 = BookPlaybackReference(bookID: "book-a", packageRevision: "r2", chapterID: "c1", audioRevision: "audio2")
        let snap1 = BookContinueEditionSnapshot(bookID: "book-a", packageRevision: "r1", chapterAudioRevisions: ["c1": "audio1"])
        let snap2 = BookContinueEditionSnapshot(bookID: "book-a", packageRevision: "r2", chapterAudioRevisions: ["c1": "audio2"])
        let m1Newer = BookProgressPolicy.record(BookMark(reference: r, bookTitle: "A", chapterTitle: "One"), seconds: 5, duration: 20, playedDelta: 1, ended: false, at: 100)
        let m2Older = BookProgressPolicy.record(BookMark(reference: r2, bookTitle: "A", chapterTitle: "One"), seconds: 4, duration: 20, playedDelta: 1, ended: false, at: 80)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer], dismissed: [], selected: ["book-a": "r2"], editions: [snap1, snap2], isAudioOpenable: { _ in true }) == nil)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer, r2.key: m2Older], dismissed: [], selected: ["book-a": "r2"], editions: [snap1, snap2], isAudioOpenable: { _ in true })?.reference == r2)

        // 3. Selected rev missing -> strict no fallback to older rev
        precondition(BookProgressPolicy.effectiveSelectedRevision(bookID: "book-a", selected: ["book-a": "r3"], availableRevisions: ["r1", "r2"]) == nil)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer], dismissed: [], selected: ["book-a": "r3"], editions: [snap1, snap2], isAudioOpenable: { _ in true }) == nil)

        // 4. selected omits bookID -> matches selectedEditions ascending id order regardless of input array order
        precondition(BookProgressPolicy.effectiveSelectedRevision(bookID: "book-a", selected: [:], availableRevisions: ["r2", "r1"]) == "r1")
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer], dismissed: [], selected: [:], editions: [snap2, snap1], isAudioOpenable: { _ in true })?.reference == r)

        // 5. Missing chapter / no audio / audioRevision mismatch -> filtered
        let rMissingChap = BookPlaybackReference(bookID: "book-a", packageRevision: "r1", chapterID: "c99", audioRevision: "audio1")
        let mMissingChap = BookProgressPolicy.record(BookMark(reference: rMissingChap, bookTitle: "A", chapterTitle: "Missing"), seconds: 2, duration: 20, playedDelta: 1, ended: false, at: 90)
        let rBadAudioRev = BookPlaybackReference(bookID: "book-a", packageRevision: "r1", chapterID: "c1", audioRevision: "wrong-audio")
        let mBadAudioRev = BookProgressPolicy.record(BookMark(reference: rBadAudioRev, bookTitle: "A", chapterTitle: "Bad"), seconds: 2, duration: 20, playedDelta: 1, ended: false, at: 90)
        let snapNoAudio = BookContinueEditionSnapshot(bookID: "book-a", packageRevision: "r1", chapterAudioRevisions: [:])
        precondition(BookProgressPolicy.continueMark(marks: [rMissingChap.key: mMissingChap, rBadAudioRev.key: mBadAudioRev], dismissed: [], selected: ["book-a": "r1"], editions: [snap1], isAudioOpenable: { _ in true }) == nil)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer], dismissed: [], selected: ["book-a": "r1"], editions: [snapNoAudio], isAudioOpenable: { _ in true }) == nil)

        // 6. isAudioOpenable == false filters; pure in-memory rejections must NOT invoke isAudioOpenable
        var openableCalls = 0
        let filteredOut = BookProgressPolicy.continueMark(
            marks: [rMissingChap.key: mMissingChap, rBadAudioRev.key: mBadAudioRev],
            dismissed: [],
            selected: ["book-a": "r1"],
            editions: [snap1]
        ) { _ in
            openableCalls += 1
            return true
        }
        precondition(filteredOut == nil && openableCalls == 0, "in-memory rejected candidates must not call isAudioOpenable")
        precondition(BookProgressPolicy.continueMark(marks: [r.key: m1Newer], dismissed: [], selected: ["book-a": "r1"], editions: [snap1], isAudioOpenable: { _ in false }) == nil)

        // 7. Newest mark invalid (unopenable), second newest valid -> second newest wins if newer than podcast
        let rBookB = BookPlaybackReference(bookID: "book-b", packageRevision: "rb1", chapterID: "c1", audioRevision: "ab1")
        let snapB = BookContinueEditionSnapshot(bookID: "book-b", packageRevision: "rb1", chapterAudioRevisions: ["c1": "ab1"])
        let mBValid = BookProgressPolicy.record(BookMark(reference: rBookB, bookTitle: "B", chapterTitle: "One"), seconds: 5, duration: 20, playedDelta: 1, ended: false, at: 70)
        let winner = BookProgressPolicy.continueMark(
            marks: [r.key: m1Newer, rBookB.key: mBValid],
            dismissed: [],
            selected: ["book-a": "r1", "book-b": "rb1"],
            editions: [snap1, snapB],
            isAudioOpenable: { $0 == rBookB }
        )
        precondition(winner?.reference == rBookB)
        precondition(BookProgressPolicy.bookWins(bookTouch: winner?.lastActuallyListenedAt, podcastTouch: 60))

        // 8. dismissed / finished / non-finite timestamps; inputs are not mutated
        var mFinished = m1Newer
        mFinished.finished = true
        var mNaN = m1Newer
        mNaN.lastActuallyListenedAt = .nan
        let inputMarks = [r.key: m1Newer, rBookB.key: mBValid]
        let inputDismissed: Set<String> = [r.key]
        let inputSelected = ["book-a": "r1", "book-b": "rb1"]
        let afterDismiss = BookProgressPolicy.continueMark(marks: inputMarks, dismissed: inputDismissed, selected: inputSelected, editions: [snap1, snapB], isAudioOpenable: { _ in true })
        precondition(afterDismiss?.reference == rBookB)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: mFinished], dismissed: [], selected: ["book-a": "r1"], editions: [snap1], isAudioOpenable: { _ in true }) == nil)
        precondition(BookProgressPolicy.continueMark(marks: [r.key: mNaN], dismissed: [], selected: ["book-a": "r1"], editions: [snap1], isAudioOpenable: { _ in true }) == nil)
        precondition(inputMarks.count == 2 && inputDismissed == [r.key] && inputSelected.count == 2)

        // 9. Deterministic tie-breaker on equal timestamps (reference.key descending)
        let mBTie = BookProgressPolicy.record(BookMark(reference: rBookB, bookTitle: "B", chapterTitle: "One"), seconds: 5, duration: 20, playedDelta: 1, ended: false, at: 100)
        let tieWinner1 = BookProgressPolicy.continueMark(marks: [r.key: m1Newer, rBookB.key: mBTie], dismissed: [], selected: ["book-a": "r1", "book-b": "rb1"], editions: [snap1, snapB], isAudioOpenable: { _ in true })
        let tieWinner2 = BookProgressPolicy.continueMark(marks: [rBookB.key: mBTie, r.key: m1Newer], dismissed: [], selected: ["book-a": "r1", "book-b": "rb1"], editions: [snapB, snap1], isAudioOpenable: { _ in true })
        precondition(tieWinner1?.reference == rBookB && tieWinner2?.reference == rBookB)

        // 10. Carbon 1.2: selected[bookID] == nil, rev1 has empty chapterAudioRevisions, rev2 has valid chapter & mark -> effective is rev1, continueMark is nil
        let snap1Empty = BookContinueEditionSnapshot(bookID: "book-a", packageRevision: "r1", chapterAudioRevisions: [:])
        precondition(BookProgressPolicy.effectiveSelectedRevision(bookID: "book-a", selected: [:], availableRevisions: ["r2", "r1"]) == "r1")
        precondition(BookProgressPolicy.continueMark(marks: [r2.key: m2Older], dismissed: [], selected: [:], editions: [snap2, snap1Empty], isAudioOpenable: { _ in true }) == nil)

        print("BookProgressProbe PASS: short listen, one Continue winner, no seek/note touch, distinct revisions, coverage-based EOF, stale continue filtering")
    }
}
