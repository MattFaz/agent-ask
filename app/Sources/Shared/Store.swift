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
    // Optional, so the app still works with a server from before these fields.
    let link: String?
    let deadline: Double?
    let defaultAnswer: String?
    let auto: Bool?
    let reTitle: String?
    let reAnswer: String?
    let undoUntil: Double?
    let attachments: [Attachment]?

    var created: Date { Date(timeIntervalSince1970: createdAt) }
    var closed: Date? { closedAt.map { Date(timeIntervalSince1970: $0) } }
    var seen: Date { Date(timeIntervalSince1970: lastSeen ?? createdAt) }
    var delivered: Date? { deliveredAt.map { Date(timeIntervalSince1970: $0) } }
    var deadlineDate: Date? { deadline.map { Date(timeIntervalSince1970: $0) } }
    var linkURL: URL? { link.flatMap(URL.init(string:)) }
    var files: [Attachment] { attachments ?? [] }
    /// The user can take back the answer or the dismissal until the agent receives it.
    var undoable: Bool { (status == "answered" || status == "dismissed") && deliveredAt == nil }

    /// Pending, nobody is waiting for it, and the agent has been gone for over an hour.
    var isStale: Bool { status == "pending" && !agentWaiting && seen.timeIntervalSinceNow < -3600 }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [title, body, source, answer ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

struct Attachment: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let mime: String
    let size: Int

    var isImage: Bool { mime.hasPrefix("image/") }
    var isText: Bool { mime.hasPrefix("text/") || mime == "application/json" }
}

struct Update: Codable, Identifiable, Equatable {
    let id: String
    let source: String
    let title: String
    let body: String
    let createdAt: Double
    let notify: Bool?
    let link: String?

    var created: Date { Date(timeIntervalSince1970: createdAt) }
    var linkURL: URL? { link.flatMap(URL.init(string:)) }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [title, body, source].contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

/// A channel that you post to. Every agent that follows it gets each message.
struct Channel: Codable, Identifiable, Equatable {
    let name: String
    let description: String
    let createdAt: Double
    let lastMessageAt: Double?
    let readers: [ChannelReader]

    var id: String { name }
    var created: Date { Date(timeIntervalSince1970: createdAt) }
}

/// An agent that follows a channel.
struct ChannelReader: Codable, Identifiable, Equatable {
    let reader: String
    let name: String
    let lastSeen: Double
    let unread: Int
    let watching: Bool

    var id: String { reader }
    var seen: Date { Date(timeIntervalSince1970: lastSeen) }
}

struct ChannelMessage: Codable, Identifiable, Equatable {
    let seq: Int
    let channel: String
    let body: String
    let createdAt: Double

    var id: Int { seq }
    var created: Date { Date(timeIntervalSince1970: createdAt) }
}

enum Tab: String, CaseIterable {
    case pending = "Pending"
    case history = "History"
    case updates = "Updates"
    case channels = "Channels"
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
    var channels: [Channel] = []
    var channelSelection: String?
    var channelMessages: [ChannelMessage] = []  // of the selected channel
    var lastClosed: Question?  // the question you just answered or dismissed, for the Undo bar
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
    #if os(macOS)
    private var alertedUpdates: Set<String>?  // nil until the first load, so old updates do not alert
    #endif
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
            await alertNewUpdates()
            #endif
            loaded = true
            if tab == .history {
                let h: [Question] = try await fetch("questions", [
                    URLQueryItem(name: "status", value: "closed"), URLQueryItem(name: "limit", value: "500")])
                if h != history { history = h }
            }
            if tab == .updates || tab == .channels {  // a channel shows the updates of its agents
                let u: [Update] = try await fetch("updates", [URLQueryItem(name: "limit", value: "1000")])
                if u != updates { updates = u }
            }
            if tab == .updates {
                let q: [Question] = try await fetch("questions", [
                    URLQueryItem(name: "status", value: "all"), URLQueryItem(name: "limit", value: "1000")])
                if q != allQuestions { allQuestions = q }
            }
            if tab == .channels {
                let c: [Channel] = try await fetch("channels")
                if c != channels { channels = c }
                if let sel = channelSelection, !c.contains(where: { $0.name == sel }) { channelSelection = nil }
                #if os(macOS)
                if channelSelection == nil { channelSelection = c.first?.name }  // on iPhone this would push it
                #endif
                let m: [ChannelMessage] = if let name = channelSelection {
                    try await fetch("channels/\(name)/messages", [URLQueryItem(name: "limit", value: "500")])
                } else { [] }
                if m != channelMessages { channelMessages = m }
            }
            #if os(iOS)
            await registerPushIfNeeded()
            // Clear alerts for questions answered elsewhere, for example on the Mac.
            let open = Set(pending.map(\.id))
            let center = UNUserNotificationCenter.current()
            let stale = await center.deliveredNotifications()
                .filter { $0.request.content.userInfo["kind"] as? String != "update" }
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
        await close(id, path: "dismiss", body: nil)
    }

    func dismissStale() async {
        for q in pending where q.isStale {
            await close(q.id, path: "dismiss", body: nil)
        }
    }

    /// Takes back an answer or a dismissal. The question returns to Pending.
    func undo(_ id: String) async {
        await post("questions/\(id)/undo")
        if lastClosed?.id == id { lastClosed = nil }
        selection = id
        tab = .pending
    }

    /// The question waits for you, and its default answer does not apply.
    func clearDeadline(_ id: String) async {
        await post("questions/\(id)/clear-deadline")
    }

    func createChannel(_ name: String, description: String) async -> Bool {
        guard await post("channels", body: ["name": name, "description": description]) else { return false }
        channelSelection = name
        return true
    }

    func deleteChannel(_ name: String) async {
        await post("channels/\(name)", method: "DELETE")
        if channelSelection == name { channelSelection = nil }
    }

    func postToChannel(_ name: String, _ text: String) async -> Bool {
        await post("channels/\(name)/messages", body: ["body": text])
    }

    @discardableResult
    private func post(_ path: String, method: String = "POST", body: [String: String]? = nil) async -> Bool {
        defer { Task { await refresh() } }
        do {
            _ = try await send(try request(path, method: method, body: body))
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Downloads an attachment once into the temporary folder, under its own name, so it can be opened or shared.
    func file(for a: Attachment) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agent-ask/\(a.id)")
        let url = dir.appending(path: a.name.replacingOccurrences(of: "/", with: "_"))
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let data = try await send(try request("attachments/\(a.id)"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    #if os(macOS)
    /// Updates posted with `ask --update --notify` alert on the Mac. The iPhone gets them as push alerts.
    private func alertNewUpdates() async {
        guard let fresh: [Update] = try? await fetch("updates", [
            URLQueryItem(name: "notify", value: "true"), URLQueryItem(name: "limit", value: "20")]) else { return }
        if let seen = alertedUpdates { fresh.filter { !seen.contains($0.id) }.forEach(Notifier.post) }
        alertedUpdates = (alertedUpdates ?? []).union(fresh.map(\.id))
    }
    #endif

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
            let data = try await send(try request("questions/\(id)/\(path)", method: "POST", body: body))
            lastClosed = try? decoder.decode(Question.self, from: data)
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
