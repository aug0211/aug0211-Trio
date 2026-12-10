import ShareClient
import SwiftUI

/// Settings > CGM > Dexcom Share Fallback: the Dexcom Share login Trio uses to recover G6 readings
/// that Bluetooth missed (see `DexcomShareFallback`).
struct DexcomShareFallbackView: View {
    @State private var savedUsername: String?
    @State private var savedServerName: String?
    @State private var username = ""
    @State private var password = ""
    @State private var server: KnownShareServers = .US
    @State private var isChecking = false
    @State private var message: String?
    @State private var messageIsError = false
    @State private var checkFailed = false
    @State private var showRemoveConfirmation = false

    @Environment(\.colorScheme) var colorScheme
    @Environment(AppState.self) var appState

    private var canSave: Bool {
        !isChecking && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    var body: some View {
        List {
            Section {
                if let savedUsername = savedUsername {
                    HStack(alignment: .top) {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        VStack(alignment: .leading) {
                            Text("Login saved for \(savedUsername)")
                            if let savedServerName = savedServerName {
                                Text(savedServerName).font(.footnote).foregroundColor(.secondary)
                            }
                        }
                    }
                } else {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text("No login saved. Readings Bluetooth misses are not recovered from Dexcom Share.")
                    }
                }
            } header: {
                Text("Status")
            }
            .listRowBackground(Color.chart)

            Section {
                TextField("Username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Picker("Server", selection: $server) {
                    ForEach(DexcomShareLogin.servers) { entry in
                        Text(entry.name).tag(entry.server)
                    }
                }
            } header: {
                Text("Dexcom Share Login")
            } footer: {
                Text(
                    "Use the Dexcom account the Dexcom app on this phone is signed in to, the one that shares readings, not a follower's account. Sharing must be on in the Dexcom app. Trio only reads from Dexcom Share; it never uploads."
                )
            }
            .listRowBackground(Color.chart)

            Section {
                Button {
                    checkAndSave()
                } label: {
                    HStack {
                        Text("Check and Save")
                        if isChecking {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(!canSave)

                if checkFailed {
                    Button("Save Without Checking") {
                        save(newestReading: nil, checked: false)
                    }
                    .disabled(!canSave)
                }

                if let message = message {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(messageIsError ? .red : .secondary)
                }
            }
            .listRowBackground(Color.chart)

            if savedUsername != nil {
                Section {
                    Button("Remove Login", role: .destructive) {
                        showRemoveConfirmation = true
                    }
                }.listRowBackground(Color.chart)
            }
        }
        .scrollContentBackground(.hidden).background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Dexcom Share Fallback")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadSaved)
        .confirmationDialog(
            "Remove the Dexcom Share login?",
            isPresented: $showRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Login", role: .destructive) {
                remove()
            }
        } message: {
            Text("Readings Bluetooth misses will no longer be recovered from Dexcom Share.")
        }
    }

    private func loadSaved() {
        guard let credentials = DexcomShareLogin.load() else {
            savedUsername = nil
            savedServerName = nil
            return
        }
        savedUsername = credentials.username
        savedServerName = DexcomShareLogin.serverName(for: credentials.url)
        username = credentials.username
        password = credentials.password
        server = DexcomShareLogin.servers.first { $0.server.rawValue == credentials.url.absoluteString }?.server ?? .US
    }

    private func checkAndSave() {
        isChecking = true
        checkFailed = false
        message = nil

        DexcomShareLogin.verify(
            username: username.trimmingCharacters(in: .whitespaces),
            password: password,
            server: server
        ) { result in
            isChecking = false
            switch result {
            case let .success(newestReading):
                save(newestReading: newestReading, checked: true)
            case let .failure(error):
                checkFailed = true
                messageIsError = true
                message = DexcomShareLogin.describe(error)
            }
        }
    }

    private func save(newestReading: Date?, checked: Bool) {
        do {
            try DexcomShareLogin.save(
                username: username.trimmingCharacters(in: .whitespaces),
                password: password,
                server: server
            )
        } catch {
            messageIsError = true
            message = String(localized: "Could not save the login: \(error.localizedDescription)")
            return
        }

        checkFailed = false
        messageIsError = false
        if !checked {
            message = String(localized: "Saved without checking.")
        } else if let newestReading = newestReading {
            message = String(
                localized: "Saved. Newest reading on Dexcom Share: \(newestReading.formatted(.relative(presentation: .named)))."
            )
        } else {
            messageIsError = true
            message = String(
                localized: "Saved, but Dexcom Share has no reading from the last 30 minutes. Check that sharing is on in the Dexcom app."
            )
        }
        loadSaved()
    }

    private func remove() {
        do {
            try DexcomShareLogin.remove()
            message = String(localized: "Login removed.")
            messageIsError = false
        } catch {
            messageIsError = true
            message = String(localized: "Could not remove the login: \(error.localizedDescription)")
        }
        password = ""
        loadSaved()
    }
}
