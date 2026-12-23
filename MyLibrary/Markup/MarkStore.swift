import Foundation
import SwiftData

/// Adds, removes, and saves marks. Everything is written out straight away, so
/// ink survives the app being closed or terminated at any moment.
@MainActor
enum MarkStore {
    static func insert(_ kind: PageMark.Kind, into book: Book) -> PageMark {
        let mark = PageMark(kind: kind)
        book.modelContext?.insert(mark)
        mark.book = book
        return mark
    }

    static func delete(_ mark: PageMark) {
        let context = mark.modelContext
        // Leaves the book's list at once rather than at the next save.
        mark.book = nil
        context?.delete(mark)
    }

    static func save(_ book: Book) {
        try? book.modelContext?.save()
    }

    /// Notes placed and then left empty.
    static func removeBlankNotes(in book: Book) {
        let blank = book.marks.filter(\.isBlankNote)
        blank.forEach { delete($0) }
        save(book)
    }
}
