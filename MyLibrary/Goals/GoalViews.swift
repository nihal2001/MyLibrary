import SwiftUI

/// Somewhere in the book a goal can take the reader.
enum GoalPlace {
    case chapter(String)
    /// Counted from 1.
    case page(Int)
}

/// A book's goals as a checklist, from inside the reader or the library.
struct GoalListView: View {
    @Bindable var book: Book
    var currentChapterID: String?
    var currentPage: Int?
    /// Goes to a place in the book; without it, places aren't offered.
    var onOpen: ((GoalPlace) -> Void)?
    @Environment(\.dismiss) private var dismiss

    /// The book's contents, once read from the file.
    @State private var contents: GoalContents?
    @State private var editing: ReadingGoal?
    @State private var expanded: Set<UUID> = []
    /// A goal whose separate check marks are about to be replaced all at once.
    @State private var confirming: ReadingGoal?

    var body: some View {
        let goals = book.goals
        // Read here, not only inside the editor's sheet, so that an editor opened
        // before the contents have loaded is updated once they have.
        let contents = contents
        NavigationStack {
            Group {
                if goals.isEmpty {
                    ContentUnavailableView {
                        Label("No Goals", systemImage: "checklist")
                    } description: {
                        Text("Set chapters or pages to read, chapters to study, or problems to do, and check them off as you go.")
                    } actions: {
                        Button("Add Goal", action: add).buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        section("To Do", goals.filter { !$0.isComplete }.sorted(by: Self.dueFirst))
                        section("Done", goals.filter(\.isComplete))
                    }
                }
            }
            .navigationTitle("Goals")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: add) { Label("Add Goal", systemImage: "plus") }
                }
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        .confirmationDialog(confirming?.title ?? "",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible,
                            presenting: confirming) { goal in
            Button(goal.isComplete ? "Mark All Not Done" : "Mark All Done") {
                set(goal.itemIDs, of: goal, done: !goal.isComplete)
            }
        } message: { goal in
            Text("\(goal.doneCount) of \(goal.totalCount) are checked off now.")
        }
        .sheet(item: $editing) { goal in
            GoalEditorView(goal: goal,
                           book: book,
                           contents: contents,
                           currentChapterID: currentChapterID,
                           currentPage: currentPage)
        }
        .task {
            let (url, format) = (book.fileURL, book.format)
            self.contents = await Task.detached(priority: .userInitiated) { GoalContents.load(url: url, format: format) }.value
        }
    }

    private func add() { editing = ReadingGoal(kind: .read) }

    /// Goals with a date come first, soonest first; the rest stay in the order they were made.
    private static func dueFirst(_ lhs: ReadingGoal, _ rhs: ReadingGoal) -> Bool {
        (lhs.due ?? "9", lhs.createdAt) < (rhs.due ?? "9", rhs.createdAt)
    }

    @ViewBuilder
    private func section(_ title: String, _ goals: [ReadingGoal]) -> some View {
        if !goals.isEmpty {
            Section(title) {
                ForEach(goals) { goal in
                    GoalRow(goal: goal,
                            isExpanded: expanded.contains(goal.id),
                            onToggle: { toggle(goal) },
                            onExpand: { toggleExpanded(goal) })
                        .contextMenu { actions(for: goal) }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { GoalStore.delete(goal.id, in: book) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button { editing = goal } label: { Label("Edit", systemImage: "pencil") }
                        }
                    if expanded.contains(goal.id) { items(of: goal) }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(for goal: ReadingGoal) -> some View {
        if let onOpen, let place = place(of: goal) {
            Button {
                onOpen(place)
                dismiss()
            } label: {
                Label("Go There", systemImage: "arrow.right")
            }
        }
        Button { editing = goal } label: { Label("Edit", systemImage: "pencil") }
        Button(role: .destructive) { GoalStore.delete(goal.id, in: book) } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func items(of goal: ReadingGoal) -> some View {
        switch goal.kind {
        case .read, .study:
            ForEach(goal.items) { item in
                HStack(spacing: 12) {
                    Button { set([item.id], of: goal, done: !goal.isDone(item.id)) } label: {
                        HStack(spacing: 12) {
                            CheckMark(isDone: goal.isDone(item.id))
                            Text(item.title)
                                .foregroundStyle(goal.isDone(item.id) ? .secondary : .primary)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityValue(goal.isDone(item.id) ? "Done" : "Not done")
                    if let onOpen, contents?.outline.index(of: item.id) != nil {
                        Button {
                            onOpen(.chapter(item.id))
                            dismiss()
                        } label: {
                            Label("Go to \(item.title)", systemImage: "arrow.right.circle").labelStyle(.iconOnly)
                        }
                        .foregroundStyle(.tint)
                    }
                }
                .buttonStyle(.plain)
                .font(.subheadline)
                .padding(.leading, 34)
            }
        case .pages, .problems:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 8)], spacing: 8) {
                ForEach(goal.kind == .pages ? goal.itemIDs.map { .init(id: $0, title: $0) } : goal.items) { item in
                    let isDone = goal.isDone(item.id)
                    Button { set([item.id], of: goal, done: !isDone) } label: {
                        Text(item.title)
                            .font(.subheadline.monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(isDone ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                            .background(isDone ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary),
                                        in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(goal.kind == .pages ? "Page" : "Problem") \(item.title)")
                    .accessibilityValue(isDone ? "Done" : "Not done")
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// Where to pick the goal up: its first unfinished part.
    private func place(of goal: ReadingGoal) -> GoalPlace? {
        let next = goal.itemIDs.first { !goal.isDone($0) } ?? goal.itemIDs.first
        switch goal.kind {
        case .pages:
            return contents?.pageCount == nil ? nil : next.flatMap(Int.init).map { .page($0) }
        case .read, .study, .problems:
            let id = goal.kind == .problems ? goal.chapterID : next
            return id.flatMap { contents?.outline.index(of: $0) == nil ? nil : .chapter($0) }
        }
    }

    private func set(_ itemIDs: [String], of goal: ReadingGoal, done: Bool) {
        withAnimation { GoalStore.set(itemIDs, of: goal.id, done: done, in: book) }
    }

    /// Checks a whole goal off, asking first if that would lose track of which
    /// parts were done.
    private func toggle(_ goal: ReadingGoal) {
        if goal.totalCount > 1, goal.doneCount > 0 {
            confirming = goal
        } else {
            set(goal.itemIDs, of: goal, done: !goal.isComplete)
        }
    }

    private func toggleExpanded(_ goal: ReadingGoal) {
        withAnimation {
            if expanded.remove(goal.id) == nil { expanded.insert(goal.id) }
        }
    }
}

private struct CheckMark: View {
    let isDone: Bool

    var body: some View {
        Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isDone ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
    }
}

private struct GoalRow: View {
    let goal: ReadingGoal
    let isExpanded: Bool
    let onToggle: () -> Void
    let onExpand: () -> Void

    var body: some View {
        let (done, total) = (goal.doneCount, goal.totalCount)
        HStack(spacing: 12) {
            Button(action: onToggle) { CheckMark(isDone: goal.isComplete).frame(minWidth: 32, minHeight: 44) }
                .accessibilityLabel(goal.isComplete ? "Mark \(goal.title) not done" : "Mark \(goal.title) done")
            Button(action: total > 1 ? onExpand : onToggle) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(goal.title).font(.body.weight(.medium)).lineLimit(3)
                        HStack(spacing: 8) {
                            if total > 1 {
                                Text("\(done) of \(total) \(goal.unit)")
                            } else if goal.kind == .problems, goal.chapterTitle != nil, let problem = goal.items.first {
                                Text("Problem \(problem.title)")
                            }
                            if let due = goal.due, let day = GoalDay.date(from: due) {
                                let isLate = !goal.isComplete && due < GoalDay.string(from: .now)
                                HStack(spacing: 3) {
                                    Image(systemName: isLate ? "exclamationmark.circle" : "calendar")
                                    Text(day.formatted(.dateTime.month(.abbreviated).day()))
                                }
                                .foregroundStyle(isLate ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(isLate ? "Overdue since" : "Due") \(day.formatted(date: .long, time: .omitted))")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if total > 1, done < total { ProgressView(value: Double(done), total: Double(total)) }
                    }
                    Spacer(minLength: 0)
                    if total > 1 {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint(total > 1 ? (isExpanded ? "Hides the checklist" : "Shows the checklist") : "")
        }
        .buttonStyle(.plain)
    }
}

private extension ReadingGoal {
    var unit: String {
        switch kind {
        case .read, .study: return "chapters"
        case .pages: return "pages"
        case .problems: return "problems"
        }
    }
}

/// Calendar days as stored in a goal.
enum GoalDay {
    private static let calendar = Calendar(identifier: .gregorian)

    static func string(from date: Date) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    static func date(from string: String) -> Date? {
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
