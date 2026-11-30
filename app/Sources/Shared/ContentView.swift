import SwiftUI
import Textual

struct ContentView: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var showSettings = false
    @State private var confirmStale = false

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            VStack(spacing: 0) {
                #if os(iOS)
                banner  // on iPhone a top inset would sit under the navigation bar buttons
                #endif
                Picker("View", selection: $store.tab) {
                    Text("Pending (\(store.pending.count))").tag(Tab.pending)
                    Text("History").tag(Tab.history)
                    Text("Timeline").tag(Tab.updates)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                if store.tab == .pending {
                    QuestionList(questions: store.pending.filter { $0.matches(store.search) },
                                 selection: $store.selection, grouped: true, empty: "No questions",
                                 emptyDetail: "Agents have nothing to ask right now.")
                    let stale = store.pending.filter(\.isStale).count
                    if stale > 0 {
                        Button("Dismiss \(stale) stale question\(stale == 1 ? "" : "s")", role: .destructive) {
                            confirmStale = true
                        }
                        .padding(8)
                        .help("Questions whose agent stopped waiting over an hour ago")
                        .accessibilityIdentifier("pending.dismissStale")
                        .confirmationDialog("Dismiss \(stale) stale question\(stale == 1 ? "" : "s")?",
                                            isPresented: $confirmStale) {
                            Button("Dismiss", role: .destructive) { Task { await store.dismissStale() } }
                        } message: {
                            Text("Their agents stopped waiting over an hour ago. If an agent comes back, it gets exit code 2.")
                        }
                    }
                } else if store.tab == .updates {
                    SourceList(entries: timeline, selection: $store.updateSource)
                } else {
                    QuestionList(questions: store.history.filter { $0.matches(store.search) },
                                 selection: $store.historySelection, grouped: false, empty: "No history",
                                 emptyDetail: "Answered and dismissed questions show here.")
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 300)
            #if os(iOS)
            .navigationTitle("Agent Ask")
            .toolbar {
                Button("Settings", systemImage: "gearshape") { showSettings = true }
                    .accessibilityIdentifier("settings.open")
            }
            #endif
        } detail: {
            if store.tab == .pending, let q = store.selected {
                QuestionView(q: q).id(q.id)
            } else if store.tab == .history, let q = store.selectedHistory {
                HistoryView(q: q).id(q.id)
            } else if store.tab == .updates {
                UpdatesFeed(entries: timeline.filter {
                    (store.updateSource.isEmpty || $0.source == store.updateSource) && $0.matches(store.search)
                }, showSource: store.updateSource.isEmpty)
            } else {
                ContentUnavailableView("Select a question", systemImage: "questionmark.bubble")
            }
        }
        .searchable(text: $store.search, placement: .sidebar, prompt: "Search")
        .onChange(of: store.tab) { Task { await store.refresh() } }
        #if os(macOS)
        .safeAreaInset(edge: .top, spacing: 0) { banner }
        .onAppear { store.openMain = { openWindow(id: "main") } }
        #else
        .onAppear { if store.baseURL == nil { showSettings = true } }
        .sheet(isPresented: $showSettings) { SettingsView() }
        #endif
    }
}

extension ContentView {
    var timeline: [TimelineEntry] { TimelineEntry.build(updates: store.updates, questions: store.allQuestions) }

    @ViewBuilder var banner: some View {
        if store.baseURL == nil {
            Banner(text: "Set the server address and pairing code in Settings.")
        } else if !store.serverUp {
            Banner(text: "Cannot reach \(store.serverURL): \(store.connectionError ?? "no response")")
        } else if let err = store.lastError {
            Banner(text: err)
        }
    }
}

struct QuestionList: View {
    let questions: [Question]
    @Binding var selection: String?
    let grouped: Bool
    let empty: String
    let emptyDetail: String

    var body: some View {
        List(selection: $selection) {
            if grouped {
                // Agents with an urgent question first, then the agent that has waited longest.
                let bySource = Dictionary(grouping: questions, by: \.source)
                let order = bySource.keys.sorted { a, b in
                    let ua = bySource[a]!.contains(where: \.urgent), ub = bySource[b]!.contains(where: \.urgent)
                    if ua != ub { return ua }
                    return bySource[a]!.map(\.createdAt).min()! < bySource[b]!.map(\.createdAt).min()!
                }
                ForEach(order, id: \.self) { source in
                    Section(source) {
                        ForEach(bySource[source]!) { QuestionRow(q: $0, showSource: false) }
                    }
                }
            } else {
                ForEach(questions) { QuestionRow(q: $0, showSource: true) }
            }
        }
        .overlay {
            if questions.isEmpty {
                ContentUnavailableView(empty, systemImage: "checkmark.circle", description: Text(emptyDetail))
            }
        }
    }
}

struct QuestionRow: View {
    let q: Question
    let showSource: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if q.urgent {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                        .accessibilityLabel("Urgent")
                }
                Text(q.title).lineLimit(2)
            }
            HStack(spacing: 4) {
                if q.status != "pending" { StatusBadge(status: q.status) }
                if q.status == "pending" && !q.agentWaiting {
                    Image(systemName: "moon.zzz").foregroundStyle(.orange).help("The agent is not waiting")
                        .accessibilityLabel("Agent not waiting")
                }
                if showSource {
                    Text(q.source)
                    Text("·")
                }
                Text(q.closed ?? q.created, style: .relative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .tag(q.id)
    }
}

/// One row in the timeline: a status update, a question being asked, or a question being closed.
enum TimelineEntry: Identifiable {
    case update(Update)
    case asked(Question)
    case closed(Question)

    var id: String {
        switch self {
        case .update(let u): return "u-\(u.id)"
        case .asked(let q): return "a-\(q.id)"
        case .closed(let q): return "c-\(q.id)"
        }
    }

    var source: String {
        switch self {
        case .update(let u): return u.source
        case .asked(let q), .closed(let q): return q.source
        }
    }

    var date: Date {
        switch self {
        case .update(let u): return u.created
        case .asked(let q): return q.created
        case .closed(let q): return q.closed ?? q.created
        }
    }

    func matches(_ search: String) -> Bool {
        switch self {
        case .update(let u): return u.matches(search)
        case .asked(let q), .closed(let q): return q.matches(search)
        }
    }

    static func build(updates: [Update], questions: [Question]) -> [TimelineEntry] {
        let asked = questions.map(TimelineEntry.asked)
        let closed = questions.filter { $0.closedAt != nil }.map(TimelineEntry.closed)
        return (updates.map(TimelineEntry.update) + asked + closed).sorted { $0.date > $1.date }
    }
}

/// Sidebar for the Timeline tab: "All agents", then one row per source, most recent first.
struct SourceList: View {
    let entries: [TimelineEntry]
    @Binding var selection: String

    var body: some View {
        // entries arrive newest first, so the first one seen per source is its latest
        var latest: [String: Date] = [:]
        var counts: [String: Int] = [:]
        for e in entries {
            if latest[e.source] == nil { latest[e.source] = e.date }
            counts[e.source, default: 0] += 1
        }
        let sources = latest.keys.sorted { latest[$0]! > latest[$1]! }
        return List(selection: Binding(get: { selection }, set: { selection = $0 ?? "" })) {
            row("All agents", count: entries.count, last: entries.first?.date).tag("")
            ForEach(sources, id: \.self) { s in
                row(s, count: counts[s] ?? 0, last: latest[s]).tag(s)
            }
        }
    }

    private func row(_ name: String, count: Int, last: Date?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).lineLimit(1)
            HStack(spacing: 4) {
                Text("\(count) event\(count == 1 ? "" : "s")")
                if let last {
                    Text("·")
                    Text(last, style: .relative)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// The timeline: updates and question events grouped by day, newest first.
struct UpdatesFeed: View {
    let entries: [TimelineEntry]
    let showSource: Bool

    var body: some View {
        let days = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.date) }
        let order = days.keys.sorted(by: >)
        if entries.isEmpty {
            ContentUnavailableView("Nothing yet", systemImage: "list.bullet.rectangle",
                                   description: Text("Agents post updates with ask --update. Questions show here too."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(order, id: \.self) { day in
                        Section {
                            ForEach(days[day]!) { e in
                                TimelineRow(entry: e, showSource: showSource)
                                Divider().padding(.leading, 40)
                            }
                        } header: {
                            Text(dayTitle(day))
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 6)
                                .background(.bar)
                        }
                    }
                }
            }
        }
    }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month().day())
    }
}

struct TimelineRow: View {
    let entry: TimelineEntry
    let showSource: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon.frame(width: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.body.weight(.semibold)).textSelection(.enabled)
                    Spacer()
                    Text(entry.date, format: .dateTime.hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                        .help(entry.date.formatted(date: .complete, time: .standard))
                }
                if showSource {
                    Text(entry.source).font(.caption).foregroundStyle(.secondary)
                }
                if !detail.isEmpty { Markdown(text: detail) }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var title: String {
        switch entry {
        case .update(let u): return u.title
        case .asked(let q): return "Asked: \(q.title)"
        case .closed(let q): return (q.status == "answered" ? "Answered: " : "Dismissed: ") + q.title
        }
    }

    private var detail: String {
        switch entry {
        case .update(let u): return u.body
        case .asked: return ""  // the full question is in Pending or History
        case .closed(let q): return q.answer ?? ""
        }
    }

    @ViewBuilder private var icon: some View {
        switch entry {
        case .update:
            Circle().fill(.tint).frame(width: 8, height: 8).padding(.top, 4)
        case .asked(let q):
            Image(systemName: "questionmark.bubble.fill").foregroundStyle(q.urgent ? .red : .orange)
        case .closed(let q):
            StatusBadge(status: q.status)
        }
    }
}

struct StatusBadge: View {
    let status: String
    var body: some View {
        let answered = status == "answered"
        Label(answered ? "Answered" : "Dismissed",
              systemImage: answered ? "checkmark.circle.fill" : "xmark.circle.fill")
            .labelStyle(.iconOnly)
            .foregroundStyle(answered ? .green : .secondary)
            .help(answered ? "Answered" : "Dismissed or cancelled")
    }
}

struct QuestionHeader: View {
    let q: Question
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(q.title).font(.title2.bold()).textSelection(.enabled)
            HStack(spacing: 6) {
                Label(q.source, systemImage: "cpu")
                Text("asked \(q.created, style: .relative) ago")
                if let re = q.re { Text("follows up \(re)") }
                Text("id \(q.id)").monospaced().textSelection(.enabled)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let rec = q.recommended {
                Label("Recommends: \(rec)", systemImage: "star.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Group {
                if q.urgent {
                    Label("Urgent: the agent cannot do other work until you answer",
                          systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                }
                if q.status == "pending" {
                    if q.agentWaiting {
                        Label("The agent is waiting for your answer", systemImage: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(.green)
                    } else {
                        Label("The agent is not waiting. Last seen \(q.seen, style: .relative) ago.",
                              systemImage: "moon.zzz")
                            .foregroundStyle(.orange)
                    }
                } else if q.status == "answered" {
                    if let delivered = q.delivered {
                        Label("The agent received your answer \(delivered, style: .relative) ago.",
                              systemImage: "checkmark.message")
                            .foregroundStyle(.green)
                    } else {
                        Label("The agent has not picked up your answer.", systemImage: "tray")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .font(.callout)
        }
    }
}

struct Markdown: View {
    let text: String
    var body: some View {
        StructuredText(markdown: text)
            .textual.structuredTextStyle(.gitHub)
            .textual.textSelection(.enabled)
    }
}

struct HistoryView: View {
    let q: Question

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                QuestionHeader(q: q)
                if !q.body.isEmpty { Markdown(text: q.body) }
                Divider()
                HStack {
                    StatusBadge(status: q.status).labelStyle(.titleAndIcon).font(.headline)
                    if let closed = q.closed {
                        Text(closed, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let answer = q.answer {
                    Markdown(text: answer)
                } else {
                    Text("Closed without an answer.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }
}

struct Banner: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.red.opacity(0.15))
    }
}

struct QuestionView: View {
    let q: Question
    @Environment(Store.self) private var store
    @FocusState private var replyFocused: Bool
    @State private var sending = false

    var body: some View {
        let draft = Binding(get: { store.drafts[q.id] ?? "" }, set: { store.drafts[q.id] = $0 })
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    QuestionHeader(q: q)
                    if !q.body.isEmpty { Markdown(text: q.body) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if !q.choices.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(q.choices, id: \.self) { c in
                                if c == q.recommended {
                                    Button { send(c) } label: { Label(c, systemImage: "star.fill") }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.orange)
                                        .controlSize(.large)
                                        .help("The agent recommends this choice")
                                        .accessibilityLabel("\(c), recommended")
                                } else {
                                    Button(c) { send(c) }.controlSize(.large)
                                }
                            }
                        }
                    }
                }
                TextEditor(text: draft)
                    .font(.body)
                    .frame(minHeight: 70, maxHeight: 160)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.background))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                    .focused($replyFocused)
                    .accessibilityLabel("Reply")
                HStack {
                    Button("Dismiss", role: .destructive) { Task { await store.dismiss(q.id) } }
                        .help("Close without answering. The agent gets exit code 2.")
                    Spacer()
                    Text("⌘↩ to send").font(.caption).foregroundStyle(.secondary)
                    Button("Send") { send(draft.wrappedValue) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(sending || draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
        }
        #if os(macOS)
        .onAppear { replyFocused = q.choices.isEmpty }  // on iPhone the keyboard would cover the question
        #endif
    }

    private func send(_ text: String) {
        sending = true
        Task {
            await store.answer(q.id, text)
            sending = false
        }
    }
}
