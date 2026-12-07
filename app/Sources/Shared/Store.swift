import Foundation
import Observation
import Security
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
    let urgent: Bool
    let lastSeen: Double?
    let deliveredAt: Double?
    let agentWaiting: Bool

    var created: Date { Date(timeIntervalSince1970: createdAt) }
    var closed: Date? { closedAt.map { Date(timeIntervalSince1970: $0) } }
    var seen: Date { Date(timeIntervalSince1970: lastSeen ?? createdAt) }
    var delivered: Date? { deliveredAt.map { Date(timeIntervalSince1970: $0) } }

    /// Pending, nobody is waiting for it, and the agent has been gone for over an hour.
    var isStale: Bool { status == "pending" && !agentWaiting && seen.timeIntervalSinceNow < -3600 }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [title, body, source, answer ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

struct Update: Codable, Identifiable, Equatable {
    let id: String
    let source: String
    let title: String
    let body: String
    let createdAt: Double

    var created: Date { Date(timeIntervalSince1970: createdAt) }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [title, body, source].contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

enum Tab: String, CaseIterable {
    case pending = "Pending"
    case history = "History"
    case updates = "Updates"
}

/// The addresses the server reports for connecting a phone.
struct Pairing: Codable {
    let urls: [String]
}

#if os(iOS)
/// Keeps the server token in the Keychain, because the token guards a server that can face the internet.
enum Keychain {
    private static let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: "agent-ask", kSecAttrAccount as String: "token"]

    static func read() -> String? {
        var out: CFTypeRef?
        let query = item.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ value: String) {
        SecItemDelete(item as CFDictionary)
        guard !value.isEmpty else { return }
        // AfterFirstUnlock, so answering from a push alert works while the phone is locked.
        let attrs = item.merging([kSecValueData as String: Data(value.utf8),
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]) { $1 }
        SecItemAdd(attrs as CFDictionary, nil)
    }
}
#endif

struct ServerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
@Observable
final class Store {
    static let shared = Store()

    #if os(macOS)
    // Read like `ask` reads them, on each use, so the app and the CLI always use the same server.
    var serverURL: String { Self.setting("AGENT_ASK_URL", file: "url", default: "http://127.0.0.1:7317") }
    var token: String { Self.setting("AGENT_ASK_TOKEN", file: "token") }
    var pairing: Pairing?

    /// An environment variable, else a file in ~/.agent-ask, else the default.
    private static func setting(_ env: String, file: String, default fallback: String = "") -> String {
        if let value = ProcessInfo.processInfo.environment[env], !value.isEmpty { return value }
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".agent-ask/\(file)")
        let value = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty else { return fallback }
        return value
    }
    #else
    var serverURL = UserDefaults.standard.string(forKey: "serverURL") ?? "" {
        didSet { UserDefaults.standard.set(serverURL, forKey: "serverURL") }
    }
    var token = Keychain.read() ?? "" {
        didSet { Keychain.save(token) }
    }
    #endif

    var pending: [Question] = []
    var selection: String?
    var tab: Tab = .pending
    var history: [Question] = []
    var historySelection: String?
    var search = ""
    var updates: [Update] = []
    var allQuestions: [Question] = []  // for the timeline
    #if os(iOS)
    var pushToken: String?
    private var registeredPush: String?  // "<server>|<token>" last sent to the server
    #endif
    var updateSource = ""  // "" means all agents
    var drafts: [String: String] = [:]
    var serverUp = true
    var connectionError: String?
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

    /// The server address with `https://` added if the user typed only a host. A LAN address needs `http://` typed.
    var baseURL: URL? {
        let text = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return URL(string: text.contains("://") ? text : "https://\(text)")
    }

    private init() {
        #if os(iOS)
        UserDefaults.standard.removeObject(forKey: "pairingCode")  // replaced by the token in the Keychain
        #endif
        Task { await pollForever() }
    }

    // shortcut: polls every 2 s, fine for one user on a LAN; switch to a long-poll endpoint if it ever matters.
    private func pollForever() async {
        while true {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func request(_ path: String, _ query: [URLQueryItem] = [], method: String = "GET",
                         body: [String: String]? = nil) throws -> URLRequest {
        guard let baseURL else { throw ServerError(message: "No server address is set.") }
        var req = URLRequest(url: baseURL.appending(path: path).appending(queryItems: query))
        req.httpMethod = method
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { req.httpBody = try JSONEncoder().encode(body) }
        return req
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code < 400 else {
            let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["detail"]
            throw ServerError(message: detail.map { "\($0) (\(code))" } ?? "Server said \(code): \(String(decoding: data, as: UTF8.self))")
        }
        return data
    }

    private func fetch<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        try decoder.decode(T.self, from: try await send(try request(path, query)))
    }

    func refresh() async {
        do {
            let fresh: [Question] = try await fetch("questions")
            let oldIDs = Set(pending.map(\.id))
            let newOnes = fresh.filter { !oldIDs.contains($0.id) }
            let gone = oldIDs.subtracting(fresh.map(\.id))
            if fresh != pending { pending = fresh }
            serverUp = true
            connectionError = nil
            #if os(macOS)
            if loaded { newOnes.forEach(Notifier.post) }
            if !gone.isEmpty { Notifier.remove(Array(gone)) }
            Notifier.syncCategories(fresh)
            if selected == nil { selection = pending.first?.id }
            if pairing == nil { pairing = try? await fetch("pairing") }
            #endif
            loaded = true
            if tab == .history {
                let h: [Question] = try await fetch("questions", [
                    URLQueryItem(name: "status", value: "closed"), URLQueryItem(name: "limit", value: "500")])
                if h != history { history = h }
            }
            if tab == .updates {
                let u: [Update] = try await fetch("updates", [URLQueryItem(name: "limit", value: "1000")])
                if u != updates { updates = u }
                let q: [Question] = try await fetch("questions", [
                    URLQueryItem(name: "status", value: "all"), URLQueryItem(name: "limit", value: "1000")])
                if q != allQuestions { allQuestions = q }
            }
            #if os(iOS)
            await registerPushIfNeeded()
            // Clear alerts for questions answered elsewhere, for example on the Mac.
            let open = Set(pending.map(\.id))
            let center = UNUserNotificationCenter.current()
            let stale = await center.deliveredNotifications()
                .filter { !open.contains($0.request.content.userInfo["id"] as? String ?? "") }
                .map(\.request.identifier)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
            #endif
        } catch {
            serverUp = false
            connectionError = error.localizedDescription
        }
    }

    func answer(_ id: String, _ text: String) async {
        await close(id, path: "answer", body: ["answer": text])
    }

    func dismiss(_ id: String) async {
        await close(id, path: "cancel", body: nil)
    }

    func dismissStale() async {
        for q in pending where q.isStale {
            await close(q.id, path: "cancel", body: nil)
        }
    }

    #if os(iOS)
    private func registerPushIfNeeded() async {
        guard let pushToken, registeredPush != "\(serverURL)|\(pushToken)" else { return }
        #if DEBUG
        let sandbox = "true"  // Xcode debug builds get tokens from Apple's sandbox push service
        #else
        let sandbox = "false"
        #endif
        do {
            var req = try request("devices", method: "POST")
            req.httpBody = Data(#"{"token":"\#(pushToken)","sandbox":\#(sandbox)}"#.utf8)
            _ = try await send(req)
            registeredPush = "\(serverURL)|\(pushToken)"
        } catch {
            lastError = "Could not register for notifications: \(error.localizedDescription)"
        }
    }
    #endif

    private func close(_ id: String, path: String, body: [String: String]?) async {
        do {
            _ = try await send(try request("questions/\(id)/\(path)", method: "POST", body: body))
            lastError = nil
            drafts[id] = nil
            if selection == id {
                let idx = pending.firstIndex { $0.id == id } ?? 0
                let rest = pending.filter { $0.id != id }
                selection = rest.isEmpty ? nil : rest[min(idx, rest.count - 1)].id
            }
        } catch {
            lastError = error.localizedDescription
        }
        await refresh()
    }
}
