import CoreGraphics
import Foundation
import SwiftData

/// Something the reader added to a page: handwriting, or a typed note shown as a pin.
///
/// PDF pages are fixed, so a mark there is a page index and a place on that page.
/// EPUB and text pages move whenever the text size, margins, or screen change, so
/// a mark there is tied to a character in the chapter and keeps its distance from it.
///
/// Every property has a default so stores from before marks existed still open.
@Model
final class PageMark {
    enum Kind: String { case ink, note }

    /// What the horizontal offset is measured from in a reflowable book.
    enum Alignment: String { case character = "char", left, right }

    var id: UUID = UUID()
    var createdAt: Date = Date.now
    var updatedAt: Date = Date.now
    var kindRaw: String = Kind.ink.rawValue

    /// A note's text.
    var text: String = ""
    /// A `PKDrawing`. Reflowable ink starts at the origin; PDF ink is in page coordinates.
    @Attribute(.externalStorage) var inkData: Data?

    var pageIndex: Int = 0
    var spineIndex: Int = 0
    /// Roughly where the mark was in the chapter; orders the notes list, and
    /// places the mark if its anchor can't be found.
    var spineFraction: Double = 0

    /// `t:<character offset>` or `i:<image number>` within the chapter.
    var anchor: String = ""
    var alignmentRaw: String = Alignment.character.rawValue
    var offsetX: Double = 0
    var offsetY: Double = 0
    /// Body text size when the mark was made, or the width of the picture it is on,
    /// so it can grow with either.
    var fontSize: Double = 0
    /// Identifies the exact layout the mark was made in.
    var layoutKey: String = ""

    /// Where the mark was on the page when it was made. For PDF ink the size is
    /// that of the whole page.
    var x: Double = 0
    var y: Double = 0
    var width: Double = 0
    var height: Double = 0

    var chapterTitle: String = ""
    var snippet: String = ""

    var book: Book?

    init(kind: Kind) {
        self.kindRaw = kind.rawValue
    }

    var kind: Kind { Kind(rawValue: kindRaw) ?? .ink }

    var isBlankNote: Bool { kind == .note && text.nilIfBlank == nil }
}
