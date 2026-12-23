import PencilKit
import SwiftData
import SwiftUI

/// Replaces the reader's top bar while drawing on the page.
struct MarkupBar: View {
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onTurn: (Bool) -> Void
    let onAddNote: () -> Void
    let onDone: () -> Void
    @Bindable private var settings = ReaderSettings.shared

    var body: some View {
        HStack(spacing: 18) {
            Button(action: onUndo) { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(!canUndo)
            Button(action: onRedo) { Label("Redo", systemImage: "arrow.uturn.forward") }
                .disabled(!canRedo)
            Spacer(minLength: 0)
            Button { onTurn(false) } label: { Label("Previous Page", systemImage: "chevron.left") }
            Button { onTurn(true) } label: { Label("Next Page", systemImage: "chevron.right") }
            Spacer(minLength: 0)
            // Only iPads take a Pencil; on iPhone the finger is all there is.
            if UIDevice.current.userInterfaceIdiom == .pad {
                Toggle(isOn: $settings.drawsWithFinger) {
                    Label("Draw with Finger", systemImage: "hand.draw")
                }
                .toggleStyle(.button)
            }
            Button(action: onAddNote) { Label("Add Note", systemImage: "note.text.badge.plus") }
            Button("Done", action: onDone).fontWeight(.semibold).labelStyle(.titleOnly)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(.bar)
    }
}

/// Covers the page and waits for a tap that says where a note goes.
struct NotePlacementLayer: View {
    let onPlace: (CGPoint) -> Void

    var body: some View {
        Color.black.opacity(0.06)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local, perform: onPlace)
            .accessibilityLabel("Page")
            .accessibilityHint("Tap where the note should go")
    }
}

struct NotePlacementBar: View {
    let onCancel: () -> Void

    var body: some View {
        HStack {
            Label("Tap where the note should go", systemImage: "hand.tap")
                .font(.footnote.weight(.medium))
            Spacer()
            Button("Cancel", action: onCancel)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(.bar)
    }
}

/// Reads and edits one typed note. Text is saved as it is typed.
struct NoteEditorView: View {
    @Bindable var note: PageMark
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            TextEditor(text: $note.text)
                .focused($isFocused)
                .padding(.horizontal, 12)
                .navigationTitle("Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        // Blank notes are removed when the editor closes.
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            note.text = ""
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .presentationDetents([.medium, .large])
        .onAppear { isFocused = note.text.isEmpty }
        .onChange(of: note.text) { note.updatedAt = .now }
        .onDisappear { try? note.modelContext?.save() }
    }
}

/// Every note and page of handwriting in a book, in reading order.
struct MarkListView: View {
    @Bindable var book: Book
    let onSelect: (PageMark) -> Void
    /// Called after marks were deleted here.
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// A note, or all the handwriting on one page.
    private struct Entry: Identifiable {
        var marks: [PageMark]
        var id: UUID { marks[0].id }
        var first: PageMark { marks[0] }
    }

    private var entries: [Entry] {
        let sorted = book.marks.filter { !$0.isBlankNote }.sorted {
            ($0.spineIndex, $0.spineFraction, $0.pageIndex, $0.y) < ($1.spineIndex, $1.spineFraction, $1.pageIndex, $1.y)
        }
        var entries: [Entry] = []
        var pages: [String: Int] = [:]
        for mark in sorted {
            guard mark.kind == .ink else { entries.append(Entry(marks: [mark])); continue }
            let page = "\(mark.spineIndex)|\(mark.spineFraction)|\(mark.pageIndex)|\(mark.layoutKey)"
            if let index = pages[page] {
                entries[index].marks.append(mark)
            } else {
                pages[page] = entries.count
                entries.append(Entry(marks: [mark]))
            }
        }
        return entries
    }

    var body: some View {
        NavigationStack {
            Group {
                let entries = entries
                if entries.isEmpty {
                    ContentUnavailableView("No Notes",
                                           systemImage: "pencil.and.scribble",
                                           description: Text("Tap the pencil while reading to write on the page or add a note."))
                } else {
                    List {
                        ForEach(entries) { entry in
                            Button {
                                onSelect(entry.first)
                                dismiss()
                            } label: {
                                row(for: entry)
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete { offsets in delete(offsets.map { entries[$0] }) }
                    }
                }
            }
            .navigationTitle("Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(for entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.first.chapterTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Image(systemName: entry.first.kind == .note ? "note.text" : "scribble")
                    .foregroundStyle(.secondary)
            }
            if entry.first.kind == .note {
                Text(entry.first.text).font(.callout).lineLimit(4)
            } else {
                InkThumbnail(marks: entry.marks)
            }
            if !entry.first.snippet.isEmpty {
                Text(entry.first.snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(entry.first.updatedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func delete(_ entries: [Entry]) {
        entries.flatMap(\.marks).forEach { MarkStore.delete($0) }
        MarkStore.save(book)
        onChange()
    }
}

/// A page's handwriting, cropped to the ink.
private struct InkThumbnail: View {
    let marks: [PageMark]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: 260, maxHeight: 90, alignment: .leading)
        .accessibilityLabel("Handwriting")
        .task(id: colorScheme) { image = render() }
    }

    private func render() -> UIImage? {
        var drawing = PKDrawing()
        for mark in marks {
            guard let part = Ink.drawing(from: mark.inkData) else { continue }
            // Reflowable marks each start at their own origin; PDF ink has x and y of zero.
            drawing.append(part.transformed(using: CGAffineTransform(translationX: mark.x, y: mark.y)))
        }
        let bounds = drawing.bounds
        guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
        let scale = min(1, 260 / bounds.width, 90 / bounds.height) * displayScale
        return Ink.image(of: drawing, in: bounds, scale: scale, style: colorScheme == .dark ? .dark : .light)
    }
}
