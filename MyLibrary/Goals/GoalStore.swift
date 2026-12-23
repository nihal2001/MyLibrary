import Foundation
import PDFKit
import SwiftData

/// Changes goals and keeps them in step across the user's devices, through the
/// same iCloud key-value storage as reading positions and matched to a book the
/// same way, by its contents.
///
/// Each book's goals are one entry. Unlike a position, where the newest wins,
/// goals from both sides are merged, so nothing added or ticked offline is lost.
@MainActor
enum GoalStore {
    private static let keyPrefix = "goals."
    /// iCloud allows 1024 keys, shared with `PositionSync`.
    private static let maxEntries = 240

    private static var store: NSUbiquitousKeyValueStore { .default }

    // MARK: - Changes

    static func save(_ goal: ReadingGoal, in book: Book) {
        var goal = goal
        update(book) { goals in
            if let index = goals.firstIndex(where: { $0.id == goal.id }) {
                if goals[index].isDeleted {
                    // Deleted elsewhere meanwhile; saving brings it back as it was here.
                    goal.updatedAt = goals[index].updatedAt
                } else {
                    // Ticks may have synced in while the goal was being edited.
                    goal = goals[index].replacingDetails(with: goal)
                }
                goal.touch()
                goals[index] = goal
            } else {
                goal.touch()
                goals.append(goal)
            }
        }
    }

    static func delete(_ goalID: UUID, in book: Book) {
        update(book) { goals in
            guard let index = goals.firstIndex(where: { $0.id == goalID }) else { return }
            goals[index].delete()
        }
    }

    static func set(_ itemIDs: [String], of goalID: UUID, done: Bool, in book: Book) {
        update(book) { goals in
            guard let index = goals.firstIndex(where: { $0.id == goalID && !$0.isDeleted }) else { return }
            goals[index].set(itemIDs, done: done)
        }
    }

    /// Chapters the reader just finished. Only reading goals tick themselves:
    /// having read a chapter isn't having studied it. `again` is for what was
    /// already credited, and leaves alone anything the reader has unticked since.
    static func didRead(chapters: [String], in book: Book, again: Bool = false) {
        guard !chapters.isEmpty else { return }
        tick(.read, chapters, in: book, again: again)
    }

    /// Pages of a PDF the reader just read, counted from 1.
    static func didRead(pages: ClosedRange<Int>, in book: Book, again: Bool = false) {
        tick(.pages, pages.map(String.init), in: book, again: again)
    }

    private static func tick(_ kind: ReadingGoal.Kind, _ itemIDs: [String], in book: Book, again: Bool) {
        guard book.goalsData != nil else { return }
        update(book) { goals in
            for index in goals.indices where goals[index].kind == kind && !goals[index].isDeleted {
                let own = Set(goals[index].itemIDs)
                let goal = goals[index]
                goals[index].set(itemIDs.filter { own.contains($0) && !(again && goal.wasMarked($0)) }, done: true)
            }
        }
    }

    private static func update(_ book: Book, _ change: (inout [ReadingGoal]) -> Void) {
        let before = book.allGoals
        var goals = before
        change(&goals)
        guard goals != before else { return }
        book.allGoals = goals
        try? book.modelContext?.save()

        if let hash = book.contentHash, let context = book.modelContext {
            // The same file may have been imported twice.
            let copies = try? context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.contentHash == hash }))
            sync(copies ?? [book], hash: hash)
        }
    }

    // MARK: - Sync

    /// Reconciles every book with iCloud. `PositionSync` calls this whenever it
    /// does the same for positions.
    static func merge(_ books: [Book]) {
        for (hash, copies) in Dictionary(grouping: books, by: \.contentHash) {
            if let hash { sync(copies, hash: hash) }
        }
        prune()
    }

    private static func sync(_ copies: [Book], hash: String) {
        let key = keyPrefix + hash.prefix(40)
        var remote: [ReadingGoal] = []
        if let data = store.data(forKey: key) {
            // Never overwrite what a newer version of the app wrote.
            guard let goals = ReadingGoal.decode(data) else { return }
            remote = goals
        }

        let merged = copies.reduce(remote) { ReadingGoal.merge($0, $1.allGoals) }
        for book in copies where book.allGoals != merged {
            book.allGoals = merged
            try? book.modelContext?.save()
        }
        guard merged != remote else { return }
        if merged.isEmpty {
            store.removeObject(forKey: key)
        } else if let data = ReadingGoal.encode(merged) {
            store.set(data, forKey: key)
        }
    }

    /// The goals changed longest ago make room; they stay on the devices that have them.
    private static func prune() {
        let keys = store.dictionaryRepresentation.keys.filter { $0.hasPrefix(keyPrefix) }
        guard keys.count > maxEntries else { return }
        let dated = keys.map { key in
            (key, store.data(forKey: key).flatMap(ReadingGoal.decode)?.map(\.lastChange).max() ?? .max)
        }
        for (key, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(keys.count - maxEntries) {
            store.removeObject(forKey: key)
        }
    }
}

extension ReadingGoal {
    /// This goal's ticks with another's details.
    func replacingDetails(with goal: ReadingGoal) -> ReadingGoal {
        var result = self
        result.name = goal.name
        result.items = goal.items
        result.firstPage = goal.firstPage
        result.lastPage = goal.lastPage
        result.chapterID = goal.chapterID
        result.chapterTitle = goal.chapterTitle
        result.due = goal.due
        return result
    }

    var lastChange: Int { max(updatedAt, ticks.values.map(abs).max() ?? 0) }
}

extension Book {
    /// Every goal, including deleted ones still to be passed on.
    var allGoals: [ReadingGoal] {
        get { goalsData.flatMap(ReadingGoal.decode) ?? [] }
        set { goalsData = newValue.isEmpty ? nil : ReadingGoal.encode(newValue) }
    }

    var goals: [ReadingGoal] { allGoals.filter { !$0.isDeleted } }
}

// MARK: - Contents

extension ChapterOutline {
    init(_ toc: [TOCEntry]) {
        self.init(toc.map {
            Entry(title: $0.title, level: $0.level, spineIndex: $0.spineIndex, fragment: $0.fragment)
        })
    }

    init(_ outline: [PDFOutlineEntry]) {
        self.init(outline.map {
            Entry(title: $0.title, level: $0.level, page: $0.page, startsPage: $0.startsPage)
        })
    }
}

/// What a goal can be set on, read from the file without opening the reader.
struct GoalContents: Sendable {
    var outline = ChapterOutline([ChapterOutline.Entry]())
    /// PDFs only; reflowable books have no fixed pages.
    var pageCount: Int?

    /// Call off the main thread.
    static func load(url: URL, format: BookFormat) -> GoalContents {
        switch format {
        case .epub:
            guard let archive = ZipArchive(url: url), let document = EPUBDocument(archive: archive) else { break }
            return GoalContents(outline: ChapterOutline(document.toc))
        case .pdf:
            guard let document = PDFDocument(url: url) else { break }
            return GoalContents(outline: ChapterOutline(PDFOutlineEntry.entries(in: document)),
                                pageCount: document.pageCount)
        case .text:
            break
        }
        return GoalContents()
    }
}
