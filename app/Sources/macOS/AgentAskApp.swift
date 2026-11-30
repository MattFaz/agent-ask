import ServiceManagement
import SwiftUI

@main
struct AgentAskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var store = Store.shared

    var body: some Scene {
        Window("Agent Ask", id: "main") {
            ContentView()
                .environment(store)
        }
        .defaultSize(width: 900, height: 600)

        MenuBarExtra {
            MenuContent().environment(store)
        } label: {
            MenuLabel().environment(store)
        }
    }
}

struct MenuLabel: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let n = store.pending.count
        HStack(spacing: 2) {
            Image(systemName: n > 0 ? "questionmark.bubble.fill" : "questionmark.bubble")
            if n > 0 { Text("\(n)") }
        }
        .onAppear { store.openMain = { openWindow(id: "main") } }
        .accessibilityLabel("\(n) pending agent questions")
    }
}

struct MenuContent: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        if !store.serverUp {
            Text("Server not reachable")
        }
        ForEach(store.pending.prefix(10)) { q in
            Button("\(q.title)  (\(q.source))") { open(q.id) }
        }
        if store.pending.isEmpty && store.serverUp {
            Text("No pending questions")
        }
        Divider()
        if let p = store.pairing {
            if p.lan, let url = p.urls.first {
                Text("iPhone: \(url)")
                Text("Pairing code: \(p.code)")
                Button("Copy iPhone Address") { copy(url) }
                Button("Copy Pairing Code") { copy(p.code) }
            } else {
                Text("LAN access is off")
            }
            Divider()
        }
        Button("Open Agent Ask") { open(nil) }.keyboardShortcut("o")
        Toggle("Open at Login", isOn: $atLogin)
            .onChange(of: atLogin) { _, on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch {
                    atLogin = SMAppService.mainApp.status == .enabled
                }
            }
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func open(_ id: String?) {
        if let id { store.selection = id }
        openWindow(id: "main")
        NSApp.activate()
    }
}
