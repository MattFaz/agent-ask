import SwiftUI

@main
struct AgentAskiOSApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var push
    @State private var store = Store.shared

    var body: some Scene {
        WindowGroup {
            ContentView().environment(store)
        }
    }
}

struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var testing = false
    @State private var result: String?

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section {
                    TextField("Server address", text: $store.serverURL, prompt: Text("https://ask.example.com"))
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("settings.serverURL")
                    SecureField("Token", text: $store.token, prompt: Text("Token"))
                        .accessibilityIdentifier("settings.token")
                } header: {
                    Text("Server")
                } footer: {
                    Text("For a server on your Mac, open the Agent Ask menu in the menu bar. It shows the address and copies the token. For a LAN address, type http:// before it.")
                }
                Section {
                    Button(testing ? "Testing…" : "Test Connection") { Task { await test() } }
                        .disabled(testing || store.baseURL == nil)
                        .accessibilityIdentifier("settings.test")
                    if let result {
                        Text(result).foregroundStyle(store.serverUp ? .green : .red)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                Button("Done") { dismiss() }.accessibilityIdentifier("settings.done")
            }
        }
    }

    private func test() async {
        testing = true
        await store.refresh()
        result = store.serverUp
            ? "Connected. \(store.pending.count) pending question\(store.pending.count == 1 ? "" : "s")."
            : store.connectionError ?? "No response."
        testing = false
    }
}
