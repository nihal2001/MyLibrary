import Foundation

var failures = 0
func check(_ condition: Bool, _ what: String, line: Int = #line) {
    print(condition ? "  ok   \(what)" : "  FAIL \(what) (line \(line))")
    if !condition { failures += 1 }
}
func labels(_ text: String) -> [String] { ProblemList.parse(text).map(\.title) }

print("Problem lists")
check(labels("1-5") == ["1", "2", "3", "4", "5"], "range")
check(labels("1–9 odd, 12") == ["1", "3", "5", "7", "9", "12"], "odd range")
check(labels("2 - 6 (even)") == ["2", "4", "6"], "even in brackets")
check(labels("3.1-3.4") == ["3.1", "3.2", "3.3", "3.4"], "section numbering")
check(labels("3.9–11") == ["3.9", "3.10", "3.11"], "short section range")
check(labels("31a, Review 2, 31a") == ["31a", "Review 2"], "labels, no duplicates")
check(labels("9-3") == ["9-3"], "a backwards range is a label")
check(labels(" , ;\n") == [], "nothing")
check(labels("1-99999999999999999999") == ["1-99999999999999999999"], "overflow is a label")
check(labels("1-400, 1001-1400").count == ProblemList.maxCount, "limit")
for text in ["1-5", "1-9 odd, 12", "3.1-3.4, 7, 8, 31a", "12-1, 12-2, 12-3", "p1-p5"] {
    check(labels(ProblemList.text(for: ProblemList.parse(text))) == labels(text), "round trip: \(text)")
}

print("Goals")
var goal = ReadingGoal(kind: .problems)
goal.items = ProblemList.parse("1-4")
goal.touch(at: 1000)
let stored = ReadingGoal.encode([goal]).flatMap(ReadingGoal.decode)
check(stored == [goal], "storage round trip")
check(ReadingGoal.decode(Data("junk".utf8)) == nil, "junk isn't read as no goals")
var pages = ReadingGoal(kind: .pages)
pages.firstPage = 5; pages.lastPage = 7
check(pages.itemIDs == ["5", "6", "7"], "pages")
pages.lastPage = 4
check(pages.itemIDs.isEmpty && !pages.isComplete, "backwards pages are nothing, not done")

print("Merging two devices")
func both(_ a: [ReadingGoal], _ b: [ReadingGoal], now: Int = 10_000) -> [ReadingGoal] {
    let one = ReadingGoal.merge(a, b, now: now), two = ReadingGoal.merge(b, a, now: now)
    check(one == two, "  same either way round")
    check(ReadingGoal.merge(one, a, now: now) == one && ReadingGoal.merge(one, one, now: now) == one, "  settles")
    return one
}
var phone = goal, pad = goal
phone.set(["1", "2"], done: true, at: 2000)
pad.set(["3"], done: true, at: 2500)
check(both([phone], [pad])[0].doneCount == 3, "ticks from both survive")
pad.name = "Homework"; pad.touch(at: 3000)
phone.set(["4"], done: true, at: 4000)
var merged = both([phone], [pad])[0]
check(merged.name == "Homework" && merged.isComplete, "rename and ticks both survive")
var unticked = merged
unticked.set(["1"], done: false, at: 100)
check(!both([merged], [unticked])[0].isDone("1"), "unticking wins, even with a slow clock")
var other = ReadingGoal(kind: .study)
other.items = [.init(id: "a", title: "A")]; other.touch(at: 1500)
check(both([phone], [other]).count == 2, "goals added on each are both kept")
var deleted = goal
deleted.delete(at: 5000)
check(both([phone], [deleted]).allSatisfy(\.isDeleted), "deleting wins over older edits and ticks")
var revived = goal
revived.name = "Again"; revived.touch(at: 6000)
check(!both([revived], [deleted])[0].isDeleted, "a later edit brings it back")
check(both([deleted], [], now: 5001 + ReadingGoal.deletionMemory).isEmpty, "old deletions are forgotten")
var left = goal, right = goal
left.name = "L"; left.touch(at: 7000)
right.name = "R"; right.touch(at: 7000)
_ = both([left], [right])

// Random edits on three devices, exchanged in any order, must agree.
var generator = SystemRandomNumberGenerator()
var agreed = true
for _ in 0..<300 {
    var devices = [[goal], [goal], [goal]]
    for step in 0..<12 {
        let device = Int.random(in: 0..<3, using: &generator), time = 1000 + step / 3
        switch Int.random(in: 0..<5, using: &generator) {
        case 0: devices[device][0].name = "n\(step)"; devices[device][0].touch(at: time)
        case 1: devices[device][0].delete(at: time)
        default: if !devices[device][0].isDeleted {
            devices[device][0].set([String(Int.random(in: 1...4, using: &generator))], done: .random(using: &generator), at: time)
        }
        }
    }
    let m = { ReadingGoal.merge($0, $1, now: 10_000) }
    let a = m(m(devices[0], devices[1]), devices[2]), b = m(devices[2], m(devices[1], devices[0])), c = m(m(devices[2], devices[0]), devices[1])
    // Ticks under a deletion are dropped, so settle once more as devices do.
    let final = [a, b, c].map { m(m(m($0, a), b), c) }
    if final[0] != final[1] || final[1] != final[2] { agreed = false }
}
check(agreed, "three devices agree after random edits")

print("Chapters")
typealias Entry = ChapterOutline.Entry
let outline = ChapterOutline([
    Entry(title: "1", level: 0, spineIndex: 0), Entry(title: "1.1", level: 1, spineIndex: 0, fragment: "a"),
    Entry(title: "1.2", level: 1, spineIndex: 1), Entry(title: "2", level: 0, spineIndex: 2),
    Entry(title: "2.1", level: 1, spineIndex: 2), Entry(title: "2.2", level: 1, spineIndex: 3)])
func titles(_ entries: [Entry]) -> [String] { entries.map(\.title) }
check(Set(outline.entries.map(\.id)).count == 6, "IDs are unique")
check(titles(outline.covering(from: 0, through: 3)) == ["1", "2"], "whole chapters")
check(titles(outline.covering(from: 0, through: 4)) == ["1", "2.1"], "part of the last chapter")
check(titles(outline.covering(from: 1, through: 5)) == ["1.1", "1.2", "2"], "from partway")
check(titles(outline.covering(from: 3, through: 1)) == [], "backwards")
check(outline.cursor(atStartOfDocument: 2) == 4 && outline.cursor(atStartOfDocument: 9) == 5, "cursor")

func names(_ ids: [String]) -> [String] { ids.map { outline.entries[outline.index(of: $0)!].title } }
var tracker = ChapterTracker(outline: outline)
tracker.land(on: 0, starting: 0)
check(tracker.advance(from: 0, starting: nil, to: 0) == [], "still reading")
check(names(tracker.advance(from: 1, starting: nil, to: 2)) == ["1.1"], "section finished")
check(names(tracker.advance(from: 4, starting: 3, to: 4)) == ["1", "1.2"], "chapter and its last section finished")
check(tracker.advance(from: 2, starting: nil, to: 4) == [] && tracker.advance(from: 4, starting: 3, to: 4) == [],
      "paging back and forward adds nothing")
tracker.land(on: 5, starting: 5)
check(names(tracker.advance(from: 5, starting: nil, to: 6)) == ["2", "2.2"], "end of the book; what was jumped over isn't finished")
tracker.land(on: 5, starting: 5)
check(tracker.advance(from: 4, starting: nil, to: 4) == [] && tracker.advance(from: 5, starting: 5, to: 5) == [],
      "jump, a page back, and on: not finished")
_ = tracker.advance(from: 2, starting: 2, to: 2)
check(names(tracker.advance(from: 4, starting: 3, to: 4)).contains("1.2"), "back to the start of a section, then through it")
tracker.land(on: 4, starting: 3)
check(tracker.advance(from: 4, starting: nil, to: 4) == [], "landing where two entries start")
check(names(tracker.advance(from: 5, starting: 5, to: 5)) == ["2.1"], "the first of them can still finish")

print("PDF pages")
var pageTracker = PageTracker()
check(pageTracker.settle(on: 9...9) == (9...9, true), "opening")
check(pageTracker.settle(on: 10...10) == (10...10, false), "next page")
check(pageTracker.settle(on: 13...13) == (11...13, false), "pages turned past quickly")
check(pageTracker.settle(on: 12...12) == (12...12, false), "a page back")
check(pageTracker.settle(on: 14...14, jumped: true) == (14...14, true), "a short jump, known to be one")
check(pageTracker.settle(on: 80...81) == (80...81, true), "jump forward")
check(pageTracker.settle(on: 2...2) == (2...2, true), "jump back")

print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
