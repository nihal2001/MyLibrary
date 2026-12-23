# My Library

A universal iOS/iPadOS ebook reader in the spirit of Apple Books: a library of
your own files, a paginated reader that remembers where you stopped, and
bookmarks you can jump back to, with handwriting and notes on the page.

Built with SwiftUI and SwiftData, using **only system frameworks** — no third
party packages, no bundled fonts, no bundled images.

## Features

**Library**
- Grid and list views, adaptive from iPhone to full-width iPad
- Shelves: All Books, Reading Now (started but unfinished), Finished
- Search by title or author; sort by recent, title, author, or date added
- Cover art extracted from the file, with a generated cover when there is none
- Import from Files/iCloud Drive, "Open in" from other apps, AirDrop, and
  Finder/iTunes file sharing
- Per-book actions: mark finished, reset progress, share the original file, print, delete

**Formats**
| Format | Support |
| --- | --- |
| EPUB 2 / EPUB 3 | Reflowable text, images, embedded CSS, EPUB 3 `nav` and EPUB 2 NCX contents |
| PDF | PDFKit rendering, outline, scroll or swipe to turn pages, facing pages in landscape on iPad |
| Text | `.txt` and `.md`, wrapped into the same reflowable reader |

**Reader**
- Sentence Focus: the page dims and one sentence stays lit, advancing a sentence
  at a time instead of a page (see below)
- Paged (column-based, swipe or tap to turn) or continuous scrolling
- Four themes (Light, Sepia, Gray, Dark), five system typefaces, adjustable
  text size, line spacing, margins, and justification
- Table of contents, tap zones (left/right to turn, center for chrome), and a
  scrubber across the whole book
- Page curl you drag with your finger, as in Apple Books (paged layout; two-page
  spreads curl from the middle on iPad)
- iPad: two pages side by side in landscape (on by default, "Two Pages in
  Landscape" in settings); a narrow Split View window falls back to one page
- Keep-screen-awake toggle

**Position and bookmarks**
- Every position change is written to the book record, so quitting or being
  terminated in the background loses nothing
- Reflowable position is stored as *(spine document, fraction through it)*, which
  survives font size, margin, and orientation changes — unlike a raw page number
- PDFs store the page index
- Bookmarks capture the chapter, a text snippet from the page, and the location;
  tap one to jump straight back
- Positions sync between your devices over iCloud (see below)

**Goals**
- A checklist of goals for each book: chapters to read, pages to read, chapters
  to study, or problems to do
- Problem sets are entered the way they're assigned (`1–20 odd, 25, 31a`) and
  checked off one at a time
- Reading goals check themselves off as you read (see below)
- Optional due dates, and goals that sync between your devices

**Handwriting and notes**
- Write, draw, and highlight on the page with Apple Pencil or a finger, using the
  system tool palette: pens, highlighter, eraser, lasso, ruler, and undo
- Typed notes pinned anywhere on a page; tap a pin to read or edit it
- Works in every format, and everything is saved after each stroke
- A Notes list with every note and page of handwriting; tap one to go there
- Ink in EPUB and text books stays with its words when the text size, margins,
  layout, or orientation change (see below)

**Printing**
- Print any book from the reader's **⋯** menu or the book's menu in the library
- PDFs go straight to the system print panel, as they are already paginated
- EPUB and text books open a print setup sheet with a live preview of the
  printed pages (see below)

## Printing

EPUB and text books have no pages of their own, so the print sheet lays them
out for paper. Choose:

- **Pages**: the whole book, the current chapter, or a range of chapters
- **Paper**: US Letter, A4, A5, trade paperback (6 × 9 in), or pocket
  (4.25 × 6.87 in), and the margin on every side
- **Text**: the book's own typeface or one of the reader's five, the size in
  points, line spacing, justification, and hyphenation
- **Layout**: start each chapter on a new page, include or drop images, black
  text on white (drops the book's colors and backgrounds to save ink), the book
  title at the top of each page, and page numbers

The options are remembered between books. The preview shows one chapter (the
one you're reading, when it's being printed) and updates as you change things.
**Print** sends the job to the system print panel for printer, copies, and
double-sided printing; **Save as PDF** hands the same pages to the share sheet.

How it works: the chosen spine documents are merged into one page in an
offscreen `WKWebView`, with every relative image, stylesheet, and font
reference made absolute against the chapter it came from. A print stylesheet
goes on top, and WebKit's print formatter paginates the result into a PDF at the
chosen paper size, with a `UIPrintPageRenderer` drawing the running title and
page numbers. The preview is that same PDF, so what you see is what prints.

## Handwriting and notes

Tap the pencil in the reader's top bar to write on the page, and **Done** to go
back to reading. While writing, the arrows in the bar turn pages. On iPad the
hand button switches finger drawing off, so only the Pencil writes and fingers
are free to swipe or scroll; with it on, use two fingers for that. **Add Note**,
there or in the **⋯** menu, places a typed note where you tap next.

How it works:

- Drawing is PencilKit. In a PDF each page has an overlay that PDFKit scales with
  it, so ink is stored in page coordinates.
- EPUB and text pages have no fixed layout, so ink is saved in groups of nearby
  strokes, and each group is tied to the character nearest its center (or to a
  picture). Ink on a word follows that word; ink in a margin keeps to its margin
  beside the same line. It scales with the text. After each stroke only the groups
  that changed are saved again; the rest of the page's ink is left alone.
- Characters are counted through the chapter's text, which Sentence Focus rewraps
  but never changes, so anchors hold with it on or off.
- While reading, ink is drawn inside the web page in a layer of its own, so page
  turns, scrolling, and page curl snapshots include it without extra work.

A group of strokes moves as one piece. A highlight across several words keeps its
shape after the text reflows, so it can end up covering different words at its
far end; going back to the original layout puts it back exactly.

Ink and notes stay on the device they were made on, aren't written into the book
file, and aren't printed. Deleting a book deletes them.

## Goals

Open **Goals** from the reader's **⋯** menu, or by holding a book in the library.

| Goal | Made of | Checked off |
| --- | --- | --- |
| Read | A chapter, or a run of them | As you reach the end of each, or by hand |
| Pages | A page range | In PDFs as you read each page, or by hand |
| Study | A chapter, or a run of them | By hand: reading isn't knowing |
| Problems | A list, optionally for a chapter | By hand, one problem at a time |

Chapters come from the book's contents. When there are none, type them in and
check them off yourself. Page goals in PDFs use the page numbers the reader
shows. EPUB and text pages change with the text size, so page goals there are for
following a printed copy, and are checked off by hand.

Only reading counts. A chapter is finished by turning past its end, not by
jumping over it from the contents or the scrubber, and a PDF page has to stay on
screen for a moment.

## Position sync

Reading position, progress, and finished state sync through iCloud key-value
storage, so a book picked up on the iPad opens where the iPhone left it. Book
files are not synced: import the same file on each device, and the copies are
matched by a SHA-256 of their contents. The most recent change wins, and a
reader that is open on the book follows along when a newer position arrives.

It needs the iCloud capability, which is already declared in
`Config/MyLibrary.entitlements`: sign the app with your team and use the same
bundle identifier on every device. Without an iCloud account the app works as
before and positions stay local.

Goals travel the same way, with one difference: they are merged rather than
replaced. Each check mark carries its own time, so problems done on two offline
devices are all still done once both reconnect. Deleted goals are remembered for
180 days so that they don't come back from a device that was away.

## Sentence Focus

Apple Books' Line Focus dims the page and lights one line at a time. This is the
same effect with a sentence as the unit, which reads far better than a line — a
line break is a typesetting accident, a sentence is a unit of meaning.

Turn it on from the reader's **⋯** menu or in Themes & Settings. While it's on,
tapping the right or left side of the page (or swiping) moves by one sentence
rather than one page, and the page turns by itself when the next sentence falls
onto it. Sentence Focus and the page curl want the same gestures, so the curl
stands down while focus is on and comes back when it is switched off. Everything else still works: the scrubber, contents, themes, and
rotation all keep the lit sentence in view. Bookmarking captures the focused
sentence as its preview text.

How it works:

- Every text node in the chapter is rewritten into `<span>`s tagged with a
  sentence index. A sentence that runs through `<em>` or `<a>` produces several
  spans sharing one index, so it still lights up as a single unit.
- Sentence boundaries come from `Intl.Segmenter`, the same Unicode segmentation
  WebKit uses natively — no dictionary is bundled.
- Unicode sentence breaking has no notion of abbreviations, so it splits
  "Mr. Bennet" in two and cuts `"Stop!" she cried.` after the quote. Both read
  badly one sentence at a time, so those breaks are merged back using the text
  around them: a lowercase letter after the break, or a known abbreviation or
  initial before it, means the sentence is still going.
- Dimming is done with `color`, not `opacity`, so a page with thousands of spans
  doesn't get thousands of stacking contexts.
- The rules live in the stylesheet permanently and only bite once the engine adds
  a root class, so the mode toggles instantly with no reload. Wrapping happens
  once, on first use, and is kept afterwards.

Measured on the largest chapter of a real Gutenberg EPUB (184 KB, 1,800
sentences): segmentation 29 ms, span construction 23 ms. DOM insertion is a few
milliseconds in WebKit. Typical chapters are a fraction of that size.

Sentence Focus applies to EPUB and text books. PDFs are fixed-layout, so there
is no reflowable text to segment.

## Size

Apple Books is around 31 MB. This app is small for the same reason: everything
it needs is already on the device.

- No third-party dependencies (no Readium, no FolioReader, no ZIP library)
- EPUB unzipping is ~250 lines over Apple's `Compression` framework
  (`COMPRESSION_ZLIB` is raw DEFLATE, exactly what ZIP stores)
- PDF rendering is PDFKit; EPUB rendering is WKWebView; both ship with iOS
- All icons are SF Symbols; all reader fonts are system fonts
- Release builds use `-Osize`, whole-module optimization, LTO, dead-code
  stripping, and a stripped binary

The expected download is a **few megabytes**, dominated by the Swift/SwiftUI
runtime rather than app code. Book files themselves live in Application Support
and don't count against the app download.

Storage is deliberately frugal at runtime too: cover art is downscaled to 480px
JPEG in external storage, and EPUBs are unpacked into **Caches**, so iOS can
reclaim that space at any time — the reader just unpacks again on the next open.
Settings → Clear Unpacked Cache does it manually.

## Building

Requires Xcode 16 or later (the project uses file-system synchronized groups)
and an iOS 17 or later device or simulator.

```sh
open MyLibrary.xcodeproj
```

Then set your development team on the `MyLibrary` target (Signing &
Capabilities) and run. The bundle identifier defaults to
`com.example.MyLibrary`; change it to your own.

Command line:

```sh
xcodebuild -project MyLibrary.xcodeproj -scheme MyLibrary \
  -destination 'platform=iOS Simulator,name=iPhone 16' build
```

The project file is checked in and ready to open. `project.yml` is an optional
[XcodeGen](https://github.com/yonaskolb/XcodeGen) spec for regenerating it from
scratch (`xcodegen generate`).

Because files are added through a synchronized group, new Swift files under
`MyLibrary/` are picked up automatically — there is no pbxproj to edit.

Tests for the goal logic run on the Mac, without Xcode: `Tests/Goals/run.sh`.

## Layout

```
MyLibrary/
  MyLibraryApp.swift        App entry point and SwiftData container
  Models/Book.swift         Book and Bookmark records
  Models/PageMark.swift     Handwriting and note records
  Storage/
    BookStorage.swift       On-disk locations for originals and unpacked copies
    ImportService.swift     Copy in, read metadata, build cover thumbnails
    PositionSync.swift      Reading positions across devices via iCloud key-value storage
  Formats/
    ZipArchive.swift        Minimal ZIP reader (central directory + DEFLATE)
    XMLTree.swift           Small read-only DOM over XMLParser
    EPUBDocument.swift      OPF metadata, spine, cover, EPUB 3 nav / EPUB 2 NCX
  Library/
    LibraryView.swift       Sidebar, shelves, search, sort, import
    BookViews.swift         Covers, grid, list, per-book menu, settings
  Reader/
    ReadingSource.swift     Unpacking and preparing a book for reading
    ReaderSettings.swift    Themes, fonts, layout preferences
    ReaderEngine.swift      The pagination and sentence-focus JavaScript
    ReflowableReaderModel.swift  WKWebView driver: position, chapters, taps
    ReaderView.swift        Reader shell and chrome
    PDFReaderView.swift     PDFKit reader and outline
    ReaderSheets.swift      Contents, bookmarks, and settings sheets
  Markup/
    InkCanvas.swift         PencilKit canvas, tool palette, stroke grouping
    ReflowableMarkup.swift  Ink and notes for EPUB and text, anchored to the text
    PDFMarkup.swift         Ink and notes for PDFs, in page coordinates
    MarkupViews.swift       Drawing bar, note editor, and notes list
    MarkStore.swift         Saving and deleting
  Goals/
    ReadingGoal.swift       A goal, its check marks, merging, and problem lists
    ChapterOutline.swift    Contents as goals see them; noticing finished chapters
    GoalStore.swift         Saving, automatic check marks, and iCloud sync
    GoalViews.swift         The checklist
    GoalEditorView.swift    Creating and editing a goal
  Printing/
    PrintOptions.swift      Paper sizes and the print layout options
    BookPrinter.swift       Lays EPUB and text out as a PDF; hands files to the print panel
    BookPrintView.swift     Print setup sheet with live preview
Config/Info.plist           Document types, orientations, file sharing
Config/MyLibrary.entitlements  iCloud key-value storage
Tests/ReaderEngine/         Node tests for the reader JavaScript (optional)
```

## How the EPUB reader works

1. `ZipArchive` reads the EPUB's central directory and inflates entries on demand.
2. `EPUBDocument` parses `META-INF/container.xml` → the OPF package → metadata,
   manifest, spine, cover, and table of contents.
3. On open, the archive is unpacked once into Caches so relative links to CSS,
   fonts, and images resolve normally.
4. Each spine document is loaded into a `WKWebView`. Injected CSS lays the body
   out in viewport-wide CSS columns; `ReaderEngine`'s script measures the column
   count and turns pages with a `translateX` transform.
5. The script reports the current page and fraction back to Swift, which stores
   it on the `Book` record and reports taps for page turns and chrome toggling.

## Tests

The reader's JavaScript lives in a Swift string literal, where no XCTest target
can reach it, so it is tested separately under `Tests/ReaderEngine` — the tests
extract the script from the Swift source and run it in jsdom. See the README
there. The EPUB container and package parsing were likewise verified against
generated EPUB 2/3 fixtures and a real 24 MB EPUB.

## Not included

Scoped deliberately to the basics that were asked for. Natural next steps:
text-selection highlights, full-text search inside a book, collections, iCloud sync
of the book files, bookmarks, and notes themselves, DRM-free audiobook support, per-book typography
overrides, and a paragraph option alongside Sentence Focus.
