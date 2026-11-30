import SwiftUI
import Textual

struct ContentView: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var showSettings = false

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
                    Text("Updates").tag(Tab.updates)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                if store.tab == .pending {
                    QuestionList(questions: store.pending.filter { $0.matches(store.search) },
                                 selection: $store.selection, empty: "No questions",
                                 emptyDetail: "Agents have nothing to ask right now.")
                } else if store.tab == .updates {
                    SourceList(updates: store.updates, selection: $store.updateSource)
                } else {
                    QuestionList(questions: store.history.filter { $0.matches(store.search) },
                                 selection: $store.historySelection, empty: "No history",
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
                UpdatesFeed(updates: store.updates.filter {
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
    let empty: String
    let emptyDetail: String

    var body: some View {
        List(questions, selection: $selection) { q in
            VStack(alignment: .leading, spacing: 2) {
                Text(q.title).lineLimit(2)
                HStack(spacing: 4) {
                    if q.status != "pending" { StatusBadge(status: q.status) }
                    Text(q.source)
                    Text("·")
                    Text(q.closed ?? q.created, style: .relative)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            .tag(q.id)
        }
        .overlay {
            if questions.isEmpty {
                ContentUnavailableView(empty, systemImage: "checkmark.circle", description: Text(emptyDetail))
            }
        }
    }
}

/// Sidebar for the Updates tab: "All agents", then one row per source, most recent first.
struct SourceList: View {
    let updates: [Update]
    @Binding var selection: String

    var body: some View {
        // updates arrive newest first, so the first one seen per source is its latest
        var latest: [String: Date] = [:]
        var counts: [String: Int] = [:]
        for u in updates {
            if latest[u.source] == nil { latest[u.source] = u.created }
            counts[u.source, default: 0] += 1
        }
        let sources = latest.keys.sorted { latest[$0]! > latest[$1]! }
        return List(selection: Binding(get: { selection }, set: { selection = $0 ?? "" })) {
            row("All agents", count: updates.count, last: updates.first?.created).tag("")
            ForEach(sources, id: \.self) { s in
                row(s, count: counts[s] ?? 0, last: latest[s]).tag(s)
            }
        }
    }

    private func row(_ name: String, count: Int, last: Date?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).lineLimit(1)
            HStack(spacing: 4) {
                Text("\(count) update\(count == 1 ? "" : "s")")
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

/// The timeline: updates grouped by day, newest first.
struct UpdatesFeed: View {
    let updates: [Update]
    let showSource: Bool

    var body: some View {
        let days = Dictionary(grouping: updates) { Calendar.current.startOfDay(for: $0.created) }
        let order = days.keys.sorted(by: >)
        if updates.isEmpty {
            ContentUnavailableView("No updates", systemImage: "list.bullet.rectangle",
                                   description: Text("Agents post updates with ask --update."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(order, id: \.self) { day in
                        Section {
                            ForEach(days[day]!) { u in
                                UpdateRow(u: u, showSource: showSource)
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

struct UpdateRow: View {
    let u: Update
    let showSource: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(.tint).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(u.title).font(.body.weight(.semibold)).textSelection(.enabled)
                    Spacer()
                    Text(u.created, format: .dateTime.hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                        .help(u.created.formatted(date: .complete, time: .standard))
                }
                if showSource {
                    Text(u.source).font(.caption).foregroundStyle(.secondary)
                }
                if !u.body.isEmpty { Markdown(text: u.body) }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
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
