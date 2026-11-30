import SwiftUI
import Textual

struct ContentView: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            VStack(spacing: 0) {
                Picker("View", selection: $store.tab) {
                    Text("Pending (\(store.pending.count))").tag(Tab.pending)
                    Text("History").tag(Tab.history)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                if store.tab == .pending {
                    QuestionList(questions: store.pending.filter { $0.matches(store.search) },
                                 selection: $store.selection, empty: "No questions",
                                 emptyDetail: "Agents have nothing to ask right now.")
                } else {
                    QuestionList(questions: store.history.filter { $0.matches(store.search) },
                                 selection: $store.historySelection, empty: "No history",
                                 emptyDetail: "Answered and dismissed questions show here.")
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            if store.tab == .pending, let q = store.selected {
                QuestionView(q: q).id(q.id)
            } else if store.tab == .history, let q = store.selectedHistory {
                HistoryView(q: q).id(q.id)
            } else {
                ContentUnavailableView("Select a question", systemImage: "questionmark.bubble")
            }
        }
        .searchable(text: $store.search, placement: .sidebar, prompt: "Search")
        .onChange(of: store.tab) { Task { await store.refresh() } }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !store.serverUp {
                Banner(text: "Cannot reach the agent-ask server at \(store.baseURL.absoluteString). Is it running?")
            } else if let err = store.lastError {
                Banner(text: err)
            }
        }
        .onAppear { store.openMain = { openWindow(id: "main") } }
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
        .onAppear { replyFocused = q.choices.isEmpty }
    }

    private func send(_ text: String) {
        sending = true
        Task {
            await store.answer(q.id, text)
            sending = false
        }
    }
}
