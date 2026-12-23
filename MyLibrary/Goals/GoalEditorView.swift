import SwiftUI

/// Creates a goal, or changes one.
struct GoalEditorView: View {
    let goal: ReadingGoal
    let book: Book
    /// Still `nil` while the file is being read.
    let contents: GoalContents?
    let currentChapterID: String?
    let currentPage: Int?
    @Environment(\.dismiss) private var dismiss

    @State private var kind: ReadingGoal.Kind = .read
    @State private var name = ""
    /// Chapters are typed by hand when the book has no contents to pick from.
    @State private var typesChapters = false
    @State private var typedChapters = ""
    @State private var firstChapter: String?
    @State private var lastChapter: String?
    @State private var firstPage: Int?
    @State private var lastPage: Int?
    @State private var problems = ""
    @State private var problemChapter: String?
    @State private var typedProblemChapter = ""
    @State private var hasDue = false
    @State private var due = Date.now
    @State private var isReady = false

    private var outline: ChapterOutline { contents?.outline ?? ChapterOutline([ChapterOutline.Entry]()) }
    private var hasOutline: Bool { !outline.entries.isEmpty }
    private var isNew: Bool { goal.updatedAt == 0 }

    var body: some View {
        NavigationStack {
            Group {
                if isReady {
                    form
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(isNew ? "New Goal" : "Edit Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") {
                        if let result { GoalStore.save(result, in: book) }
                        dismiss()
                    }
                    .disabled(!isReady || result == nil)
                }
            }
        }
        .onChange(of: contents != nil, initial: true) { _, loaded in
            if loaded, !isReady { fill() }
        }
    }

    private var form: some View {
        Form {
            // What an existing goal's check marks mean depends on its kind.
            if isNew {
                Section {
                    Picker("Goal", selection: $kind) {
                        Text("Read").tag(ReadingGoal.Kind.read)
                        Text("Pages").tag(ReadingGoal.Kind.pages)
                        Text("Study").tag(ReadingGoal.Kind.study)
                        Text("Problems").tag(ReadingGoal.Kind.problems)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }

            switch kind {
            case .read, .study: chapterSection
            case .pages: pageSection
            case .problems: problemSection
            }

            Section {
                TextField("Name (optional)", text: $name)
                Toggle("Due Date", isOn: $hasDue.animation())
                if hasDue { DatePicker("Due", selection: $due, displayedComponents: .date) }
            }
        }
    }

    // MARK: - Chapters

    private var chapterSection: some View {
        Section {
            if hasOutline {
                Toggle("Choose from Contents", isOn: Binding(get: { !typesChapters }, set: { typesChapters = !$0 }))
            }
            if typesChapters {
                TextField("Chapters, one per line", text: $typedChapters, axis: .vertical).lineLimit(2...8)
            } else {
                chapterPicker("From", selection: Binding(get: { firstChapter }, set: { setFirst($0) }), from: 0)
                chapterPicker("Through", selection: $lastChapter, from: outline.index(of: firstChapter) ?? 0)
            }
        } header: {
            Text(kind == .read ? "Chapters to Read" : "Chapters to Study")
        } footer: {
            if kind == .study {
                Text("Check each chapter off yourself once you know it.")
            } else if typesChapters {
                Text("Check each chapter off yourself as you finish it.")
            } else {
                Text("Chapters check themselves off as you read to the end of them. You can also check them off yourself.")
            }
        }
    }

    private func chapterPicker(_ title: String, selection: Binding<String?>, from start: Int, optional: Bool = false) -> some View {
        Picker(title, selection: selection) {
            if optional { Text("None").tag(String?.none) }
            ForEach(outline.entries[min(start, outline.entries.count)...]) { entry in
                Text(entry.title)
                    .padding(.leading, CGFloat(entry.level) * 14)
                    .tag(Optional(entry.id))
            }
        }
        .pickerStyle(.navigationLink)
    }

    private func setFirst(_ id: String?) {
        // A goal for one chapter stays one when a different chapter is picked.
        let wasSingle = firstChapter == lastChapter
        firstChapter = id
        if wasSingle || (outline.index(of: lastChapter) ?? 0) < (outline.index(of: id) ?? 0) { lastChapter = id }
    }

    // MARK: - Pages

    private var pageSection: some View {
        Section {
            pageField("From Page", value: $firstPage)
            pageField("To Page", value: $lastPage)
        } header: {
            Text("Pages to Read")
        } footer: {
            if let problem = pageProblem {
                Text(problem).foregroundStyle(.red)
            } else if let count = contents?.pageCount {
                Text("Use the page numbers the reader shows, 1 to \(count), which may differ from those printed on the page. Pages check themselves off as you read them.")
            } else {
                Text("Page numbers in this format change with the text size, so use those of the printed book and check them off yourself.")
            }
        }
    }

    /// Why the pages entered can't be a goal.
    private var pageProblem: String? {
        if let count = contents?.pageCount, max(firstPage ?? 1, lastPage ?? 1) > count {
            return "This book has \(count) pages."
        }
        if firstPage.map({ $0 < 1 }) ?? false { return "Pages are counted from 1." }
        guard let firstPage, let lastPage else { return nil }
        if lastPage < firstPage { return "The last page comes before the first." }
        if lastPage - firstPage >= ReadingGoal.maxPages {
            return "A goal can cover up to \(ReadingGoal.maxPages) pages. Split this into more than one."
        }
        return nil
    }

    private func pageField(_ title: String, value: Binding<Int?>) -> some View {
        LabeledContent(title) {
            TextField("Page", value: value, format: .number.grouping(.never))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Problems

    private var problemSection: some View {
        Section {
            if hasOutline {
                chapterPicker("Chapter", selection: $problemChapter, from: 0, optional: true)
            }
            if !hasOutline || (problemChapter == nil && !typedProblemChapter.isEmpty) {
                TextField("Chapter (optional)", text: $typedProblemChapter)
            }
            TextField("Problems, such as 1–20 odd, 25, 31a", text: $problems, axis: .vertical)
                .lineLimit(1...6)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } header: {
            Text("Problems to Do")
        } footer: {
            let count = ProblemList.parse(problems).count
            if count >= ProblemList.maxCount {
                Text("A goal can have up to \(ProblemList.maxCount) problems.")
            } else if count > 0 {
                Text("^[\(count) problem](inflect: true) to check off.")
            } else {
                Text("Separate problems with commas. Ranges work too, with “odd” or “even” after them if you like.")
            }
        }
    }

    // MARK: - Values

    private func fill() {
        kind = goal.kind
        name = goal.name
        if let day = goal.due.flatMap(GoalDay.date(from:)) {
            hasDue = true
            due = day
        }

        let current = currentChapterID ?? outline.entries.first?.id
        firstChapter = current
        lastChapter = current
        problemChapter = isNew ? currentChapterID : nil
        firstPage = goal.firstPage ?? currentPage
        lastPage = goal.lastPage
        typesChapters = !hasOutline

        switch goal.kind {
        case .read, .study:
            guard let first = goal.items.first, let last = goal.items.last else { break }
            typedChapters = goal.items.map(\.title).joined(separator: "\n")
            if let from = outline.index(of: first.id), let through = outline.index(of: last.id),
               outline.covering(from: from, through: through).map(\.id) == goal.items.map(\.id) {
                firstChapter = first.id
                lastChapter = last.id
            } else {
                typesChapters = true
            }
        case .problems:
            problems = ProblemList.text(for: goal.items)
            if outline.index(of: goal.chapterID) != nil {
                problemChapter = goal.chapterID
            } else {
                typedProblemChapter = goal.chapterTitle ?? ""
            }
        case .pages:
            break
        }
        isReady = true
    }

    /// The goal as entered, or `nil` while something is missing.
    private var result: ReadingGoal? {
        var result = goal
        result.kind = kind
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.due = hasDue ? GoalDay.string(from: due) : nil
        result.items = []
        result.firstPage = nil
        result.lastPage = nil
        result.chapterID = nil
        result.chapterTitle = nil

        switch kind {
        case .read, .study:
            result.items = typesChapters ? typedItems : pickedItems
        case .pages:
            guard pageProblem == nil else { return nil }
            result.firstPage = firstPage
            result.lastPage = lastPage
        case .problems:
            result.items = problems == ProblemList.text(for: goal.items) ? goal.items : ProblemList.parse(problems)
            if let index = outline.index(of: problemChapter) {
                result.chapterID = problemChapter
                result.chapterTitle = outline.entries[index].title
            } else {
                result.chapterTitle = typedProblemChapter.nilIfBlank
            }
        }
        return result.itemIDs.isEmpty ? nil : result
    }

    private var pickedItems: [ReadingGoal.Item] {
        guard let first = outline.index(of: firstChapter), let last = outline.index(of: lastChapter) else { return [] }
        return outline.covering(from: first, through: last).map { .init(id: $0.id, title: $0.title) }
    }

    private var typedItems: [ReadingGoal.Item] {
        var seen: Set<String> = []
        return typedChapters.components(separatedBy: .newlines)
            .compactMap(\.nilIfBlank)
            .filter { seen.insert($0).inserted }
            .map { title in
                // Lines left as they were keep their check marks.
                goal.items.first { $0.title == title } ?? .init(id: "t:" + title, title: title)
            }
    }
}
