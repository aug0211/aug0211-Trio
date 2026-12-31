import Combine
import SwiftUI
import Swinject
import UIKit

extension RemoteControlConfig {
    struct RootView: BaseView {
        let resolver: Resolver

        @StateObject var state = StateModel()

        @State private var shouldDisplayHint: Bool = false
        @State var hintDetent = PresentationDetent.large
        @State var selectedVerboseHint: AnyView?
        @State var hintLabel: String?
        @State private var decimalPlaceholder: Decimal = 0.0
        @State private var isCopied: Bool = false

        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        var body: some View {
            List {
                SettingInputSection(
                    decimalValue: $decimalPlaceholder,
                    booleanValue: $state.isTrioRemoteControlEnabled,
                    shouldDisplayHint: $shouldDisplayHint,
                    selectedVerboseHint: Binding(
                        get: { selectedVerboseHint },
                        set: {
                            selectedVerboseHint = $0.map { AnyView($0) }
                            hintLabel = String(localized: "Enable Remote Command")
                        }
                    ),
                    units: state.units,
                    type: .boolean,
                    label: String(localized: "Enable Remote Control"),
                    miniHint: String(localized: "Allow Trio to receive commands from Loop Follow remotely."),
                    verboseHint: VStack(alignment: .leading, spacing: 10) {
                        Text("Default: OFF").bold()
                        Text(
                            "When Remote Control is enabled, you can send boluses, overrides, temporary targets, carbs, and other commands to Trio via push notifications."
                        )
                        Text(
                            "To ensure security, these commands are protected by a shared secret, which must be entered in the Loop Follow app."
                        )
                    },
                    headerText: String(localized: "Trio Remote Control")
                )

                Section(
                    header: Text("Shared Secret"),
                    content: {
                        TextField("Enter Shared Secret", text: $state.sharedSecret)
                            .disableAutocorrection(true)
                            .autocapitalization(.none)
                            .padding(8)
                            .background(Color(UIColor.systemGray6))
                            .cornerRadius(8)

                        Button(action: {
                            UIPasteboard.general.string = state.sharedSecret
                            isCopied = true
                        }) {
                            Label("Copy Secret", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                        .alert(isPresented: $isCopied) {
                            Alert(
                                title: Text("Copied"),
                                message: Text("Shared Secret copied to clipboard"),
                                dismissButton: .default(Text("OK"))
                            )
                        }

                        Button(action: {
                            state.generateNewSharedSecret()
                        }) {
                            Label("Generate Secret", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                    }
                ).listRowBackground(Color.chart)

                PushTokenStatusSection()
            }
            .listSectionSpacing(sectionSpacing)
            .sheet(isPresented: $shouldDisplayHint) {
                SettingInputHintView(
                    hintDetent: $hintDetent,
                    shouldDisplayHint: $shouldDisplayHint,
                    hintLabel: hintLabel ?? "",
                    hintText: selectedVerboseHint ?? AnyView(EmptyView()),
                    sheetTitle: String(localized: "Help", comment: "Help sheet title")
                )
            }
            .scrollContentBackground(.hidden).background(appState.trioBackgroundColor(for: colorScheme))
            .onAppear(perform: configureView)
            .navigationTitle("Remote Control")
            .navigationBarTitleDisplayMode(.automatic)
            .settingsHighlightScroll()
        }
    }
}

/// Whether Apple delivers pushes to this phone, which remote commands depend on.
private struct PushTokenStatusSection: View {
    @State private var check = PushTokenHealth.stored
    @State private var isChecking = false
    @State private var isRequesting = false
    @State private var requestResult: String?

    var body: some View {
        Section(
            header: Text("Push Delivery"),
            footer: Text(
                "Remote commands reach Trio as pushes from Apple. Trio sends itself a silent test push now and then to see that they arrive. The check needs one remote command to have arrived first."
            )
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol)
                    .foregroundStyle(check.verdict == .rejected ? Color.red : Color.primary)
                    .bold()
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                isChecking = true
                Task {
                    await PushTokenHealth.shared.tick(force: true)
                    check = PushTokenHealth.stored
                    isChecking = false
                }
            } label: {
                Label(isChecking ? "Checking…" : "Check Now", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isChecking || !PushTokenHealth.canCheck)

            Button {
                isRequesting = true
                requestResult = nil
                Task {
                    let changed = await PushTokenHealth.shared.requestNewToken()
                    requestResult = changed
                        ? String(localized: "iOS gave a new token. Trio uploaded it to Nightscout. Send a command to try it.")
                        : String(localized: "iOS gave the same token again.")
                    check = PushTokenHealth.stored
                    isRequesting = false
                }
            } label: {
                Label(isRequesting ? "Requesting…" : "Request New Token", systemImage: "key")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isRequesting)

            if let requestResult {
                Text(requestResult).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Color.chart)
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .pushTokenCheckDidChange)) { _ in
            check = PushTokenHealth.stored
        }
    }

    private var title: String {
        switch check.verdict {
        case .alive: String(localized: "Working")
        case .rejected: String(localized: "Not Working")
        case nil: String(localized: "Not Checked Yet")
        }
    }

    private var symbol: String {
        switch check.verdict {
        case .alive: "checkmark.circle"
        case .rejected: "exclamationmark.triangle.fill"
        case nil: "questionmark.circle"
        }
    }

    private var detail: String {
        let time = check.checkedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        switch check.verdict {
        case .alive:
            return String(localized: "Apple accepted this phone's push token. Checked \(time).")
        case .rejected:
            return String(
                localized: "Apple refuses this phone's push token (\(check.reason ?? "")), so remote commands cannot arrive. Trio checks again every few minutes: a refused token has come back by itself. Checked \(time)."
            )
        case nil:
            return PushTokenHealth.canCheck
                ? String(localized: "No answer from Apple yet.")
                : String(
                    localized: "Trio cannot check yet: no remote command has reached this build, and a command brings the key the check needs. If commands fail, try Request New Token."
                )
        }
    }
}
