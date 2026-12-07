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
                    Text("Channels").tag(Tab.channels)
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
                } else if store.tab == .channels {
                    ChannelList()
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
            } else if store.tab == .channels {
                if let c = store.channels.first(where: { $0.name == store.channelSelection }) {
                    ChannelView(channel: c).id(c.name)
                } else {
                    ContentUnavailableView("Select a channel", systemImage: "number")
                }
            } else {
                ContentUnavailableView("Select a question", systemImage: "questionmark.bubble")
            }
        }
        .overlay(alignment: .bottom) {
            if store.lastClosed != nil { UndoBar() }
        }
        .searchable(text: $store.search, placement: .sidebar, prompt: "Search")
        .onChange(of: store.tab) { Task { await store.refresh() } }
        .onChange(of: store.channelSelection) { Task { await store.refresh() } }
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
    var timeline: [TimelineEntry] {
        TimelineEntry.build(updates: store.updates, questions: store.allQuestions)
    }

    @ViewBuilder var banner: some View {
        if store.baseURL == nil {
            Banner(text: "Set the server address and token in Settings.")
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
                if q.status != "pending" { StatusBadge(q: q) }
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
        return (updates.map(TimelineEntry.update) + asked + closed)
            .sorted { $0.date > $1.date }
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
                if case .update(let u) = entry, let url = u.linkURL { LinkButton(url: url) }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var title: String {
        switch entry {
        case .update(let u): return u.title
        case .asked(let q): return "Asked: \(q.title)"
        case .closed(let q): return "\(StatusBadge.name(q)): \(q.title)"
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
        case .update(let u):
            if u.notify == true {
                Image(systemName: "bell.fill").foregroundStyle(.tint).font(.caption).accessibilityLabel("Alert")
            } else {
                Circle().fill(.tint).frame(width: 8, height: 8).padding(.top, 4)
            }
        case .asked(let q):
            Image(systemName: "questionmark.bubble.fill").foregroundStyle(q.urgent ? .red : .orange)
        case .closed(let q):
            StatusBadge(q: q)
        }
    }
}

struct StatusBadge: View {
    let q: Question

    static func name(_ q: Question) -> String {
        switch q.status {
        case "answered": return q.auto == true ? "Default applied" : "Answered"
        case "dismissed": return "Dismissed"
        default: return "Withdrawn"
        }
    }

    var body: some View {
        let (icon, color): (String, Color) = switch q.status {
        case "answered": (q.auto == true ? "timer" : "checkmark.circle.fill", .green)
        case "dismissed": ("xmark.circle.fill", .secondary)
        default: ("arrow.uturn.backward.circle.fill", .secondary)  // the agent withdrew it
        }
        Label(Self.name(q), systemImage: icon)
            .labelStyle(.iconOnly)
            .foregroundStyle(color)
            .help(Self.name(q))
    }
}

struct QuestionHeader: View {
    let q: Question
    @Environment(Store.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(q.title).font(.title2.bold()).textSelection(.enabled)
            HStack(spacing: 6) {
                Label(q.source, systemImage: "cpu")
                Text("asked \(q.created, style: .relative) ago")
                if let re = q.re, q.reTitle == nil { Text("follows up \(re)") }
                Text("id \(q.id)").monospaced().textSelection(.enabled)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let reTitle = q.reTitle {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Follows up: \(reTitle)").font(.callout.weight(.semibold))
                    Text(q.reAnswer.map { "You answered: \($0)" } ?? "That question has no answer.")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(4)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                .textSelection(.enabled)
            }
            if let url = q.linkURL { LinkButton(url: url) }
            if let rec = q.recommended {
                Label("Recommends: \(rec)", systemImage: "star.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if q.status == "pending", let deadline = q.deadlineDate, let answer = q.defaultAnswer {
                HStack(alignment: .firstTextBaseline) {
                    Label("If you do not answer by \(deadline.formatted(date: Calendar.current.isDateInToday(deadline) ? .omitted : .abbreviated, time: .shortened)), the agent proceeds with “\(answer)”.",
                          systemImage: "timer")
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                    Button("Keep Waiting") { Task { await store.clearDeadline(q.id) } }
                        .help("Turn off the deadline. The question then waits for your answer.")
                }
                .font(.callout)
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
    @Environment(Store.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                QuestionHeader(q: q)
                if !q.body.isEmpty { Markdown(text: q.body) }
                AttachmentList(files: q.files)
                Divider()
                HStack {
                    StatusBadge(q: q).labelStyle(.titleAndIcon).font(.headline)
                    if let closed = q.closed {
                        Text(closed, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if q.undoable {
                        Button("Undo") { Task { await store.undo(q.id) } }
                            .help("The agent has not received this yet. Undo returns the question to Pending.")
                    }
                }
                if q.auto == true {
                    Text("Nobody answered by the deadline, so the default answer applied.")
                        .font(.callout).foregroundStyle(.secondary)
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
                    AttachmentList(files: q.files)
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
                        .help("Close without answering. The agent learns that you dismissed it.")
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

struct LinkButton: View {
    let url: URL
    var body: some View {
        Link(destination: url) {
            Label(url.host() ?? url.absoluteString, systemImage: "arrow.up.right.square")
        }
        .font(.callout)
        .help(url.absoluteString)
    }
}

/// Shows for a few seconds after you answer or dismiss a question, while the agent cannot have it yet.
struct UndoBar: View {
    @Environment(Store.self) private var store

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            if let q = store.lastClosed, let until = q.undoUntil, context.date.timeIntervalSince1970 < until {
                HStack {
                    Text("\(q.status == "dismissed" ? "Dismissed" : "Answered") “\(q.title)”").lineLimit(1)
                    Spacer()
                    Button("Undo") { Task { await store.undo(q.id) } }
                        .accessibilityIdentifier("undo")
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .shadow(radius: 4)
                .padding(12)
                .frame(maxWidth: 520)
            }
        }
    }
}

/// Sidebar for the Channels tab.
struct ChannelList: View {
    @Environment(Store.self) private var store
    @State private var showNew = false

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            if store.channels.isEmpty {
                ContentUnavailableView("No channels", systemImage: "number",
                                       description: Text("Create a channel, then tell your agents to follow it."))
            } else {
                List(selection: $store.channelSelection) {
                    ForEach(store.channels) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(c.name)").lineLimit(1)
                            Text(summary(c)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.vertical, 2)
                        .tag(c.name)
                    }
                }
            }
            Button("New Channel", systemImage: "plus") { showNew = true }
                .padding(8)
                .accessibilityIdentifier("channel.new")
        }
        .sheet(isPresented: $showNew) { NewChannelSheet() }
    }

    private func summary(_ c: Channel) -> String {
        let n = c.readers.count, watching = c.readers.filter(\.watching).count
        if n == 0 { return c.description.isEmpty ? "No agents yet" : c.description }
        return "\(n) agent\(n == 1 ? "" : "s")" + (watching > 0 ? ", \(watching) watching" : "")
    }
}

struct NewChannelSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    @State private var saving = false
    @State private var error: String?

    /// The name as the server accepts it: lowercase letters, digits, - and _.
    private var slug: String {
        let allowed = name.lowercased().replacingOccurrences(of: " ", with: "-")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return String(allowed.drop { $0 == "-" || $0 == "_" }.prefix(40))
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name, prompt: Text("gtm"))
                    .accessibilityIdentifier("channel.name")
                TextField("Description", text: $description, prompt: Text("What the agents in this channel do"),
                          axis: .vertical)
                if !slug.isEmpty {
                    Text(LocalizedStringKey("Agents follow it with `ask --watch \(slug)`."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("New Channel")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }.disabled(slug.isEmpty || saving)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 240)
        #endif
    }

    private func create() {
        saving = true
        Task {
            if await store.createChannel(slug, description: description.trimmingCharacters(in: .whitespacesAndNewlines)) {
                dismiss()
            } else {
                error = store.lastError
            }
            saving = false
        }
    }
}

/// One channel: who follows it, your messages, and the updates of its agents, oldest first.
struct ChannelView: View {
    let channel: Channel
    @Environment(Store.self) private var store
    @State private var confirmDelete = false

    private enum Item: Identifiable {
        case message(ChannelMessage)
        case update(Update)

        var id: String {
            switch self {
            case .message(let m): return "m-\(m.seq)"
            case .update(let u): return "u-\(u.id)"
            }
        }

        var date: Date {
            switch self {
            case .message(let m): return m.created
            case .update(let u): return u.created
            }
        }
    }

    private var items: [Item] {
        let agents = Set(channel.readers.map(\.name))
        let msgs = store.channelMessages.filter { $0.channel == channel.name }.map(Item.message)
        let updates = store.updates.filter { agents.contains($0.source) && $0.createdAt >= channel.createdAt }
        return (msgs + updates.map(Item.update)).sorted { $0.date < $1.date }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if items.isEmpty {
                ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Every agent that follows #\(channel.name) gets what you write."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(items) { row($0) }
                    }
                    .padding(16)
                }
                .defaultScrollAnchor(.bottom)
            }
            Divider()
            ChannelComposer(channel: channel.name)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("#\(channel.name)").font(.title2.bold()).textSelection(.enabled)
                Spacer()
                Button("Delete Channel", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .labelStyle(.iconOnly)
                    .help("Delete this channel and its messages")
                    .accessibilityIdentifier("channel.delete")
                    .confirmationDialog("Delete #\(channel.name)?", isPresented: $confirmDelete) {
                        Button("Delete", role: .destructive) { Task { await store.deleteChannel(channel.name) } }
                    } message: {
                        Text("Its messages are deleted. Agents that watch it get an error the next time they check.")
                    }
            }
            if !channel.description.isEmpty {
                Text(channel.description).foregroundStyle(.secondary)
            }
            ForEach(channel.readers) { r in
                HStack(spacing: 6) {
                    Circle().fill(r.watching ? Color.green : Color.secondary.opacity(0.5)).frame(width: 8, height: 8)
                    Text(r.name).lineLimit(1)
                    Group {
                        if r.watching {
                            Text("watching")
                        } else {
                            Text("checked \(r.seen, style: .relative) ago")
                        }
                        if r.unread > 0 { Text("· \(r.unread) unread") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Text(LocalizedStringKey(channel.readers.isEmpty
                ? "No agent follows this channel yet. Tell an agent to run `ask --watch \(channel.name)`, or set `AGENT_ASK_CHANNELS=\(channel.name)` in its project."
                : "Agents follow with `ask --watch \(channel.name)` or `AGENT_ASK_CHANNELS=\(channel.name)`."))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ item: Item) -> some View {
        switch item {
        case .message(let m):
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(m.body)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    Text(m.created, format: .dateTime.hour().minute()).font(.caption2).foregroundStyle(.secondary)
                }
            }
        case .update(let u):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(u.source).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(u.created, format: .dateTime.hour().minute()).font(.caption2).foregroundStyle(.secondary)
                }
                Text(u.title).font(.body.weight(.semibold)).textSelection(.enabled)
                if !u.body.isEmpty { Markdown(text: u.body) }
                if let url = u.linkURL { LinkButton(url: url) }
            }
            .padding(.trailing, 40)
        }
    }
}

struct ChannelComposer: View {
    let channel: String
    @Environment(Store.self) private var store
    @State private var text = ""
    @State private var sending = false

    var body: some View {
        HStack(alignment: .bottom) {
            TextField("Message #\(channel)", text: $text, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("channel.text")
            Button("Send") { send() }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("channel.send")
        }
        .padding(12)
    }

    private func send() {
        sending = true
        Task {
            if await store.postToChannel(channel, text.trimmingCharacters(in: .whitespacesAndNewlines)) { text = "" }
            sending = false
        }
    }
}

struct AttachmentList: View {
    let files: [Attachment]
    var body: some View {
        ForEach(files) { AttachmentView(a: $0) }
    }
}

/// An image shows inline. A text file, for example a diff, shows its first lines. Every file can be opened.
struct AttachmentView: View {
    let a: Attachment
    @Environment(Store.self) private var store
    @State private var url: URL?
    @State private var image: Image?
    @State private var text: AttributedString?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(a.name, systemImage: a.isImage ? "photo" : "doc.text").font(.callout.weight(.semibold))
                Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let url {
                    #if os(macOS)
                    Button("Open") { NSWorkspace.shared.open(url) }
                    #else
                    ShareLink(item: url)
                    #endif
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if let image {
                image.resizable().scaledToFit().frame(maxHeight: 420, alignment: .leading)
            } else if let text {
                ScrollView(.horizontal) {
                    Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(8)
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
            }
        }
        .task(id: a.id) { await load() }
    }

    private func load() async {
        do {
            let file = try await store.file(for: a)
            url = file
            if a.isImage {
                #if os(macOS)
                image = NSImage(contentsOf: file).map(Image.init(nsImage:))
                #else
                image = UIImage(contentsOfFile: file.path).map(Image.init(uiImage:))
                #endif
            } else if a.isText, let content = try? String(contentsOf: file, encoding: .utf8) {
                let diff = a.name.hasSuffix(".diff") || a.name.hasSuffix(".patch") || content.contains("\n@@ ")
                text = Self.styled(content, diff: diff)
            }
        } catch {
            self.error = "Could not load \(a.name): \(error.localizedDescription)"
        }
    }

    /// The first 400 lines. In a diff, added lines are green and removed lines are red.
    static func styled(_ content: String, diff: Bool) -> AttributedString {
        let lines = content.trimmingCharacters(in: .newlines).split(separator: "\n", omittingEmptySubsequences: false)
        var out = AttributedString()
        for (i, line) in lines.prefix(400).enumerated() {
            var part = AttributedString(String(line) + (i < lines.count - 1 ? "\n" : ""))
            if diff && line.hasPrefix("+") && !line.hasPrefix("+++") {
                part.foregroundColor = .green
            } else if diff && line.hasPrefix("-") && !line.hasPrefix("---") {
                part.foregroundColor = .red
            } else if diff && line.hasPrefix("@@") {
                part.foregroundColor = .secondary
            }
            out += part
        }
        if lines.count > 400 { out += AttributedString("\n… \(lines.count - 400) more lines. Open the file to see all.") }
        return out
    }
}
