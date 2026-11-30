import Foundation
import Observation
import UserNotifications

struct Question: Codable, Identifiable, Equatable {
    let id: String
    let source: String
    let title: String
    let body: String
    let choices: [String]
    let re: String?
    let recommended: String?
    let status: String
    let answer: String?
    let createdAt: Double
    let closedAt: Double?

    var created: Date { Date(timeIntervalSince1970: createdAt) }
    var closed: Date? { closedAt.map { Date(timeIntervalSince1970: $0) } }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [title, body, source, answer ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

enum Tab: String, CaseIterable {
    case pending = "Pending"
    case history = "History"
}

@MainActor
@Observable
final class Store {
    static let shared = Store()

    let baseURL = URL(string: ProcessInfo.processInfo.environment["AGENT_ASK_URL"] ?? "http://127.0.0.1:7317")!
    var pending: [Question] = []
    var selection: String?
    var tab: Tab = .pending
    var history: [Question] = []
    var historySelection: String?
    var search = ""
    var drafts: [String: String] = [:]
    var serverUp = true
    var lastError: String?
    var openMain: (() -> Void)?

    private var loaded = false
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    var selected: Question? { pending.first { $0.id == selection } }
    var selectedHistory: Question? { history.first { $0.id == historySelection } }

    private init() {
        Task { await pollForever() }
    }

    // shortcut: polls localhost every 2 s, fine for one user; switch to a long-poll endpoint if it ever matters.
    private func pollForever() async {
        while true {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh() async {
        do {
            let (data, _) = try await URLSession.shared.data(from: baseURL.appending(path: "questions"))
            let fresh = try decoder.decode([Question].self, from: data)
            let oldIDs = Set(pending.map(\.id))
            let newOnes = fresh.filter { !oldIDs.contains($0.id) }
            let gone = oldIDs.subtracting(fresh.map(\.id))
            pending = fresh
            serverUp = true
            if loaded { newOnes.forEach(Notifier.post) }
            if !gone.isEmpty { Notifier.remove(Array(gone)) }
            Notifier.syncCategories(fresh)
            loaded = true
            if selected == nil { selection = pending.first?.id }
            if tab == .history {
                let url = baseURL.appending(path: "questions").appending(queryItems: [
                    URLQueryItem(name: "status", value: "closed"), URLQueryItem(name: "limit", value: "500")])
                let (hdata, _) = try await URLSession.shared.data(from: url)
                history = try decoder.decode([Question].self, from: hdata)
            }
        } catch {
            serverUp = false
        }
    }

    func answer(_ id: String, _ text: String) async {
        await close(id, path: "answer", body: ["answer": text])
    }

    func dismiss(_ id: String) async {
        await close(id, path: "cancel", body: nil)
    }

    private func close(_ id: String, path: String, body: [String: String]?) async {
        var req = URLRequest(url: baseURL.appending(path: "questions/\(id)/\(path)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try? JSONEncoder().encode(body) }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code >= 400 {
                lastError = "Server said \(code): \(String(decoding: data, as: UTF8.self))"
            } else {
                lastError = nil
                drafts[id] = nil
                if selection == id {
                    let idx = pending.firstIndex { $0.id == id } ?? 0
                    let rest = pending.filter { $0.id != id }
                    selection = rest.isEmpty ? nil : rest[min(idx, rest.count - 1)].id
                }
            }
        } catch {
            lastError = "Could not reach the server: \(error.localizedDescription)"
        }
        await refresh()
    }
}
