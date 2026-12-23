import Foundation

/// A book's contents as goals see them: the same entries, with the same IDs, on
/// every device and whether or not the book is open.
struct ChapterOutline: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        var id = ""
        var title: String
        var level: Int
        /// Reflowable books: the document it is in, and where in there.
        var spineIndex: Int?
        var fragment: String?
        /// PDFs: the page it starts on, and whether it starts at the top.
        var page: Int?
        var startsPage = true
    }

    private(set) var entries: [Entry]

    init(_ entries: [Entry]) {
        // Contents entries have no identity of their own, so they are known by
        // the place they point to.
        var used: [String: Int] = [:]
        self.entries = entries.map { entry in
            var entry = entry
            var id = entry.page.map { "p\($0)" } ?? "\(entry.spineIndex ?? -1)"
            if let fragment = entry.fragment { id += "#" + fragment }
            used[id, default: 0] += 1
            if let count = used[id], count > 1 { id += "~\(count)" }
            entry.id = id
            return entry
        }
    }

    func index(of id: String?) -> Int? {
        id.flatMap { id in entries.firstIndex { $0.id == id } }
    }

    /// The entry after the last one inside this one.
    func end(of index: Int) -> Int {
        entries[(index + 1)...].firstIndex { $0.level <= entries[index].level } ?? entries.count
    }

    /// The fewest entries that make up everything between two of them: whole
    /// chapters where they fit, and single sections where they don't.
    func covering(from first: Int, through last: Int) -> [Entry] {
        guard entries.indices.contains(first), entries.indices.contains(last), first <= last else { return [] }
        let limit = end(of: last)
        var result: [Entry] = []
        var index = first
        while index < limit {
            let end = end(of: index)
            if end <= limit {
                result.append(entries[index])
                index = end
            } else {
                index += 1
            }
        }
        return result
    }

    // MARK: - Position

    /// The last entry that has started by the beginning of a document; -1 before the first.
    func cursor(atStartOfDocument document: Int) -> Int {
        entries.lastIndex { entry in
            guard let spine = entry.spineIndex else { return false }
            return spine < document || (spine == document && entry.fragment == nil)
        } ?? -1
    }

    /// The first entry that starts where a document does.
    func firstEntry(startingDocument document: Int) -> Int? {
        entries.firstIndex { $0.spineIndex == document && $0.fragment == nil }
    }

    /// The first entry that starts on a page.
    func firstEntry(startingOnPage page: Int) -> Int? {
        entries.firstIndex { $0.page == page }
    }

    /// The last entry that has started by the end of a page.
    func cursor(onPage page: Int) -> Int {
        entries.lastIndex { $0.page.map { $0 <= page } ?? false } ?? -1
    }

    /// The first entry not yet reached once a page has been read to its end.
    func cursor(afterPage page: Int) -> Int {
        let next = entries.lastIndex { $0.page == page + 1 && $0.startsPage } ?? -1
        return max(next, cursor(onPage: page))
    }
}

/// Notices when the reader gets to the end of a chapter by reading, as opposed
/// to jumping past it from the contents, the scrubber, or a link.
struct ChapterTracker {
    let outline: ChapterOutline
    /// How far reading has got since the last jump, as an index into the outline.
    private var reached: Int?

    init(outline: ChapterOutline) { self.outline = outline }

    /// The reader arrived somewhere without reading up to it. `cursor` is the entry
    /// they are in, and `start` the first one that starts on the page, if any does.
    mutating func land(on cursor: Int, starting start: Int?) { reached = start ?? cursor }

    /// The reader turned to a page. `end` is the entry reached once that page is
    /// read. Returns the chapters and sections this finished.
    mutating func advance(from cursor: Int, starting start: Int?, to end: Int) -> [String] {
        guard var reached else {
            land(on: cursor, starting: start)
            return []
        }
        // Paging back into the end of a chapter isn't a start on reading it, but
        // going back to where it begins is.
        reached = min(reached, start ?? cursor + 1)
        self.reached = reached
        guard end > reached else { return [] }
        self.reached = end
        return outline.entries.indices
            .filter { index in
                let finish = outline.end(of: index)
                return finish > reached && finish <= end
            }
            .map { outline.entries[$0].id }
    }
}

/// Works out which PDF pages were read from the pages that stayed on screen.
struct PageTracker {
    /// Turning up to this many pages quickly still counts as reading them.
    static let longestStep = 4

    private var last: ClosedRange<Int>?

    /// Returns the pages read, and whether the reader jumped here. Jumps that aren't
    /// already known to be are recognized by their length.
    mutating func settle(on pages: ClosedRange<Int>, jumped: Bool = false) -> (pages: ClosedRange<Int>, jumped: Bool) {
        defer { last = pages }
        guard let last, !jumped else { return (pages, true) }
        if pages.lowerBound > last.upperBound + Self.longestStep || pages.upperBound < last.lowerBound - Self.longestStep {
            return (pages, true)
        }
        // Pages turned past on the way forward were read too.
        return (min(pages.lowerBound, last.upperBound + 1)...pages.upperBound, false)
    }
}
