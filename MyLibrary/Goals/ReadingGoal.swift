import Foundation

/// One goal for a book: chapters to read, pages to read, chapters to study, or
/// problems to work through. Every goal is a checklist, and is done once each
/// of its items is.
///
/// Goals are plain values rather than model objects because the same goal is
/// edited on several devices, possibly offline, and has to merge without losing
/// anything: what the goal *is* carries one timestamp, and every tick has its own.
struct ReadingGoal: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case read, pages, study, problems
    }

    struct Item: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var title: String
    }

    var id = UUID()
    var kind: Kind
    /// The reader's own name for the goal; empty to describe it automatically.
    var name = ""
    /// Chapters or problems. A page range is described by its ends instead.
    var items: [Item] = []
    var firstPage: Int?
    var lastPage: Int?
    /// Where a set of problems is in the book.
    var chapterID: String?
    var chapterTitle: String?
    /// A calendar day, `yyyy-MM-dd`, so it is the same day in every time zone.
    var due: String?

    var createdAt = 0
    /// When anything above last changed, or the goal was deleted.
    var updatedAt = 0
    /// Deleted goals are kept for a while so other devices learn of it.
    var isDeleted = false

    /// When each item was last ticked, or unticked (negative).
    private(set) var ticks: [String: Int] = [:]

    init(kind: Kind) { self.kind = kind }

    // MARK: - Progress

    /// The most pages one goal can cover.
    static let maxPages = 2000

    var itemIDs: [String] {
        guard kind == .pages else { return items.map(\.id) }
        guard let firstPage, let lastPage, firstPage <= lastPage, lastPage - firstPage < Self.maxPages else { return [] }
        return (firstPage...lastPage).map(String.init)
    }

    func isDone(_ itemID: String) -> Bool { (ticks[itemID] ?? 0) > 0 }

    /// Whether it has ever been ticked, even if it no longer is.
    func wasMarked(_ itemID: String) -> Bool { ticks[itemID] != nil }

    var totalCount: Int { itemIDs.count }
    var doneCount: Int { itemIDs.count(where: isDone) }
    var isComplete: Bool {
        let ids = itemIDs
        return !ids.isEmpty && ids.allSatisfy(isDone)
    }

    /// Ticks or unticks items, leaving alone those already in that state.
    mutating func set(_ itemIDs: some Sequence<String>, done: Bool, at now: Int = Self.now()) {
        for id in itemIDs where isDone(id) != done {
            // Later than the change it replaces, even one from a fast clock.
            let time = max(now, abs(ticks[id] ?? 0) + 1)
            ticks[id] = done ? time : -time
        }
    }

    /// Stamps a change to the goal itself.
    mutating func touch(at now: Int = Self.now()) {
        updatedAt = max(now, updatedAt + 1)
        if createdAt == 0 { createdAt = updatedAt }
    }

    /// Leaves only what is needed to tell other devices.
    mutating func delete(at now: Int = Self.now()) {
        var stub = ReadingGoal(kind: kind)
        stub.id = id
        stub.createdAt = createdAt
        stub.updatedAt = updatedAt
        stub.isDeleted = true
        stub.touch(at: now)
        self = stub
    }

    /// Milliseconds since the reference date: whole numbers survive storage exactly.
    static func now() -> Int { Int(Date.now.timeIntervalSinceReferenceDate * 1000) }

    // MARK: - Description

    var title: String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        switch kind {
        case .read: return "Read " + itemSpan
        case .study: return "Study " + itemSpan
        case .pages:
            guard let firstPage, let lastPage else { return "Read pages" }
            return firstPage == lastPage ? "Read page \(firstPage)" : "Read pages \(firstPage)–\(lastPage)"
        case .problems:
            if let chapterTitle, !chapterTitle.isEmpty { return "Problems: \(chapterTitle)" }
            return items.count == 1 ? "Problem \(items[0].title)" : "Problems \(itemSpan)"
        }
    }

    private var itemSpan: String {
        guard let first = items.first, let last = items.last else { return "" }
        switch items.count {
        case 1: return first.title
        case 2: return "\(first.title) and \(last.title)"
        default: return "\(first.title) – \(last.title)"
        }
    }

    // MARK: - Merging

    /// How long a deleted goal is remembered: 180 days.
    static let deletionMemory = 180 * 24 * 60 * 60 * 1000

    /// Combines two devices' goals for one book. The result is the same whichever
    /// way round they are given and however often they are merged, so devices
    /// that have seen the same changes always agree.
    static func merge(_ lhs: [ReadingGoal], _ rhs: [ReadingGoal], now: Int = Self.now()) -> [ReadingGoal] {
        var merged: [UUID: ReadingGoal] = [:]
        for goal in lhs + rhs {
            merged[goal.id] = merged[goal.id].map { combine($0, goal) } ?? goal
        }
        return merged.values
            .filter { !($0.isDeleted && $0.updatedAt < now - deletionMemory) }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    private static func combine(_ lhs: ReadingGoal, _ rhs: ReadingGoal) -> ReadingGoal {
        var goal = lhs.updatedAt == rhs.updatedAt
            ? (lhs.tieBreaker >= rhs.tieBreaker ? lhs : rhs)
            : (lhs.updatedAt > rhs.updatedAt ? lhs : rhs)
        guard !goal.isDeleted else {
            goal.ticks = [:]
            return goal
        }
        goal.ticks = lhs.ticks.merging(rhs.ticks) { a, b in
            // At the very same moment, done wins.
            abs(a) == abs(b) ? max(a, b) : (abs(a) > abs(b) ? a : b)
        }
        return goal
    }

    private var tieBreaker: String {
        var copy = self
        copy.ticks = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = (try? encoder.encode(copy)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return (isDeleted ? "1" : "0") + json
    }

    // MARK: - Storage

    private struct Payload: Codable {
        var version = 1
        var goals: [ReadingGoal]
    }

    /// The form goals are kept in, both in the library and in iCloud.
    static func encode(_ goals: [ReadingGoal]) -> Data? {
        guard let json = try? JSONEncoder().encode(Payload(goals: goals)) else { return nil }
        return try? (json as NSData).compressed(using: .zlib) as Data
    }

    /// `nil` when the data can't be read, such as when a newer version wrote it.
    static func decode(_ data: Data) -> [ReadingGoal]? {
        guard let json = try? (data as NSData).decompressed(using: .zlib) as Data,
              let payload = try? JSONDecoder().decode(Payload.self, from: json),
              payload.version == 1 else { return nil }
        return payload.goals
    }
}

// MARK: - Problem lists

enum ProblemList {
    static let maxCount = 500

    /// Reads a list the way assignments write them: `1-20 odd, 25, 31a, 3.1–3.15`.
    static func parse(_ text: String) -> [ReadingGoal.Item] {
        var labels: [String] = []
        var seen: Set<String> = []
        for part in text.components(separatedBy: CharacterSet(charactersIn: ",;\n")) {
            let label = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            for entry in range(label) ?? [label] where labels.count < maxCount && seen.insert(entry).inserted {
                labels.append(entry)
            }
        }
        return labels.map { ReadingGoal.Item(id: $0, title: $0) }
    }

    /// Writes items back as a list that parses to the same items.
    static func text(for items: [ReadingGoal.Item]) -> String {
        var parts: [String] = []
        var index = 0
        while index < items.count {
            var end = index
            if let (prefix, first) = numbered(items[index].title) {
                while end + 1 < items.count, items[end + 1].title == prefix + String(first + end + 1 - index) { end += 1 }
            }
            let span = "\(items[index].title)–\(items[end].title)"
            // Labels such as 12-1 can't be the ends of a range.
            if end - index >= 2, range(span) == items[index...end].map(\.title) {
                parts.append(span)
            } else {
                parts += items[index...end].map(\.title)
            }
            index = end + 1
        }
        return parts.joined(separator: ", ")
    }

    private static func range(_ label: String) -> [String]? {
        let pattern = #/(.*?)(\d+)\s*(?:-|–|—|to)\s*(.*?)(\d+)(?:\s*\(?(odd|even)s?\)?)?/#.ignoresCase()
        guard let match = label.wholeMatch(of: pattern),
              let first = Int(match.2), let last = Int(match.4),
              first <= last, last - first < maxCount,
              // The end may leave out what comes before the number: 3.1–15.
              match.3.isEmpty || match.3 == match.1 else { return nil }
        let parity = match.5.map { $0.lowercased() == "odd" ? 1 : 0 }
        return (first...last)
            .filter { parity == nil || $0 % 2 == parity }
            .map { "\(match.1)\($0)" }
    }

    private static func numbered(_ label: String) -> (prefix: String, number: Int)? {
        guard let match = label.wholeMatch(of: #/(.*?)(\d+)/#), let number = Int(match.2),
              String(number) == match.2 else { return nil }
        return (String(match.1), number)
    }
}
