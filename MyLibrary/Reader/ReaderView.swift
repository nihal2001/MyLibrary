import SwiftData
import SwiftUI
import WebKit

/// Picks the right renderer for a book and owns the shared reader chrome.
struct ReaderView: View {
    @Bindable var book: Book

    var body: some View {
        Group {
            switch book.format {
            case .pdf: PDFReaderView(book: book)
            case .epub, .text: ReflowableReaderView(book: book)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(false)
        // Typing a note must not squeeze the page and reflow the book behind it.
        .ignoresSafeArea(.keyboard)
        .onAppear { book.lastOpenedAt = .now }
    }
}

// MARK: - Reflowable reader (EPUB, text)

struct ReflowableReaderView: View {
    @Bindable var book: Book
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @State private var model = ReflowableReaderModel()
    @State private var settings = ReaderSettings.shared
    @State private var showsTOC = false
    @State private var showsBookmarks = false
    @State private var showsSettings = false
    @State private var showsPrint = false
    @State private var showsMarks = false
    @State private var showsGoals = false
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false
    /// Space kept clear for the top and bottom bars, so showing them never
    /// covers text and hiding them never reflows the page.
    @State private var chromeInsets = EdgeInsets()

    var body: some View {
        ZStack {
            settings.theme.background
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { model.showsChrome.toggle() } }

            WebViewContainer(view: model.canvas)
                .padding(.top, chromeInsets.top)
                .padding(.bottom, chromeInsets.bottom)

            if model.markup.isPlacingNote {
                NotePlacementLayer { point in Task { await model.markup.placeNote(at: point) } }
                    .padding(.top, chromeInsets.top)
                    .padding(.bottom, chromeInsets.bottom)
            }

            if model.isLoading {
                ProgressView()
                    .controlSize(.large)
                    .tint(settings.theme.foreground)
            }

            if let message = model.loadError {
                ReaderErrorView(message: message) { dismiss() }
            }

            ReaderChrome(book: book,
                         model: model,
                         settings: settings,
                         scrubValue: $scrubValue,
                         isScrubbing: $isScrubbing,
                         chromeInsets: $chromeInsets,
                         onClose: { dismiss() },
                         onContents: { showsTOC = true },
                         onBookmarks: { showsBookmarks = true },
                         onSettings: { showsSettings = true },
                         onPrint: { showsPrint = true },
                         onMarks: { showsMarks = true },
                         onGoals: { showsGoals = true },
                         onToggleBookmark: toggleBookmark)
        }
        .task { model.open(book: book) }
        .onChange(of: settings.styleSignature) { model.applySettingsIfNeeded() }
        .onChange(of: settings.sentenceFocus) { _, enabled in model.setSentenceFocus(enabled) }
        .onChange(of: settings.drawsWithFinger) { model.markup.applyDrawingPolicy() }
        .onChange(of: model.overallProgress) { _, value in
            if !isScrubbing { scrubValue = value }
        }
        .onReceive(NotificationCenter.default.publisher(for: PositionSync.didApplyRemotePosition)) { note in
            if note.object as? UUID == book.id { model.followSyncedPosition() }
        }
        .sheet(isPresented: $showsTOC) {
            TableOfContentsView(entries: model.source?.toc ?? [],
                                currentIndex: model.documentIndex,
                                currentEntryIndex: model.tocIndex) { entry in
                model.go(to: entry)
            }
        }
        .sheet(isPresented: $showsBookmarks) {
            BookmarkListView(book: book) { bookmark in
                model.go(to: bookmark)
            }
        }
        .sheet(isPresented: $showsSettings) {
            ReaderSettingsView(settings: settings)
                .presentationDetents([.height(420), .large])
        }
        .sheet(isPresented: $showsPrint) {
            BookPrintView(book: book, source: model.source, currentIndex: model.documentIndex)
        }
        .sheet(isPresented: $showsMarks) {
            MarkListView(book: book, onSelect: { model.go(to: $0) }, onChange: { model.markup.marksDidChange() })
        }
        .sheet(isPresented: $showsGoals, onDismiss: { model.goalsDidChange() }) {
            GoalListView(book: book, currentChapterID: model.currentChapterID) { place in
                if case .chapter(let id) = place { model.go(toChapter: id) }
            }
        }
        .sheet(item: Bindable(model.markup).editingNote, onDismiss: { model.markup.noteEditorClosed() }) { note in
            NoteEditorView(note: note)
        }
        .persistentSystemOverlays(model.showsChrome ? .visible : .hidden)
        .preferredColorScheme(settings.theme.isDark ? .dark : .light)
    }

    private func toggleBookmark() {
        if let existing = model.matchingBookmark(in: book) {
            context.delete(existing)
            return
        }
        Task {
            let bookmark = await model.makeBookmark()
            bookmark.book = book
            context.insert(bookmark)
        }
    }
}

/// Hosts the reader's web view and page-curl layer, which are owned by the model
/// so they survive SwiftUI view updates.
struct WebViewContainer: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct ReaderErrorView: View {
    let message: String
    let onClose: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Can't Open Book", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Back to Library", action: onClose)
                .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Chrome

private struct ReaderChrome: View {
    @Bindable var book: Book
    let model: ReflowableReaderModel
    let settings: ReaderSettings
    @Binding var scrubValue: Double
    @Binding var isScrubbing: Bool
    @Binding var chromeInsets: EdgeInsets
    let onClose: () -> Void
    let onContents: () -> Void
    let onBookmarks: () -> Void
    let onSettings: () -> Void
    let onPrint: () -> Void
    let onMarks: () -> Void
    let onGoals: () -> Void
    let onToggleBookmark: () -> Void

    private var isBookmarked: Bool { model.matchingBookmark(in: book) != nil }
    private var markup: ReflowableMarkup { model.markup }

    var body: some View {
        VStack(spacing: 0) {
            if markup.isPlacingNote {
                NotePlacementBar { markup.cancelPlacingNote() }
            } else if markup.isDrawing {
                markupBar
            } else if model.showsChrome {
                topBar
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                        if height > 0 { chromeInsets.top = height }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            if model.showsChrome && !markup.isPlacingNote && !markup.isDrawing {
                bottomBar
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                        if height > 0 { chromeInsets.bottom = height }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !markup.isDrawing {
                footer
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.showsChrome)
    }

    private var markupBar: some View {
        MarkupBar(canUndo: markup.canUndo,
                  canRedo: markup.canRedo,
                  onUndo: { markup.undoStroke() },
                  onRedo: { markup.redoStroke() },
                  onTurn: { markup.turnPage(forward: $0) },
                  onAddNote: { Task { await markup.beginPlacingNote() } },
                  onDone: { Task { await markup.endDrawing() } })
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            Button(action: onClose) {
                Label("Library", systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
            }
            VStack(spacing: 2) {
                Text(book.title).font(.footnote.weight(.semibold)).lineLimit(1)
                if !model.chapterTitle.isEmpty {
                    Text(model.chapterTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)

            Button { Task { await markup.beginDrawing() } } label: {
                Label("Write on Page", systemImage: "pencil.tip.crop.circle").labelStyle(.iconOnly)
            }
            .disabled(model.isLoading)
            Button(action: onToggleBookmark) {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
            }
            Menu {
                Button { onContents() } label: { Label("Contents", systemImage: "list.bullet") }
                Button { onBookmarks() } label: { Label("Bookmarks", systemImage: "bookmark") }
                Button { onMarks() } label: { Label("Notes", systemImage: "note.text") }
                Button { onGoals() } label: { Label("Goals", systemImage: "checklist") }
                Button { Task { await markup.beginPlacingNote() } } label: {
                    Label("Add Note", systemImage: "note.text.badge.plus")
                }
                .disabled(model.isLoading)
                Toggle(isOn: Bindable(settings).sentenceFocus) {
                    Label("Sentence Focus", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                Button { onSettings() } label: { Label("Themes & Settings", systemImage: "textformat.size") }
                Divider()
                Button { onPrint() } label: { Label("Print…", systemImage: "printer") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            Slider(value: $scrubValue, in: 0...1) { editing in
                isScrubbing = editing
                if !editing { model.seek(toOverall: scrubValue) }
            }
            HStack {
                Text(model.positionDescription)
                Spacer()
                Text("\(Int((model.overallProgress * 100).rounded()))% read")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.bar)
    }

    /// A quiet progress line while the chrome is hidden.
    private var footer: some View {
        HStack {
            Text(model.positionDescription)
            Spacer()
            Text("\(Int((model.overallProgress * 100).rounded()))%")
        }
        .font(.caption2)
        .foregroundStyle(settings.theme.foreground.opacity(0.45))
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }
}
