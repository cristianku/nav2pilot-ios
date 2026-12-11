import Nav2PilotKit
import SwiftUI
import AppIntents
import StoreKit

@MainActor private enum PhoneSession {
    static let model = AppContainer.makeViewModel(withRoutePlanning: true)
}

/// Open a search on the phone. The spoken query never sends anything to a device.
struct FindDestinationIntent: AppIntent {
    static var title: LocalizedStringResource = "Find a destination"
    static var openAppWhenRun = true
    @Parameter(title: "Destination", requestValueDialog: "Where would you like to go?")
    var destination: String

    @MainActor func perform() async throws -> some IntentResult {
        await PhoneSession.model.voiceSearch(destination)
        return .result()
    }
}

struct Nav2PilotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: FindDestinationIntent(), phrases: [
            "Find a destination with \(.applicationName)"
        ], shortTitle: "Find destination", systemImageName: "magnifyingglass")
    }
}

@main
struct Nav2PilotApp: App {
    @State private var viewModel = PhoneSession.model
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(viewModel: viewModel)
                .onOpenURL { url in
                    // geo: links opened with Nav2Pilot
                    Task {
                        await viewModel.handleLink(url.absoluteString)
                    }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        // the share extension may have changed devices, favorites or the token
                        viewModel.reloadStoredData()
                        Task {
                            await viewModel.checkConnection()
                        }
                    }
                }
        }
    }
}

/// The map is the app; favorites and settings open as sheets over it.
struct RootView: View {
    @Bindable var viewModel: MainViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var settingsOpen = false
    @State private var favoritesOpen = false
    @AppStorage("releaseHighlights.seenEdition") private var seenEdition = ""
    @State private var invite = false
    @State private var writingFeedback = false
    @State private var consideredFeedback = false
    @State private var testerFeedback = TesterFeedback()
    @State private var storeUpdate: AppStoreUpdate?
    @State private var showsTestFlightLink = false
    @State private var lastStoreCheck: Date?
    @State private var showUpdate = false
    @AppStorage("storeUpdates.dismissedVersion") private var dismissedUpdate = ""

    private var canOfferUpdate: Bool {
        guard let storeUpdate, storeUpdate.version != dismissedUpdate else { return false }
        return scenePhase == .active && viewModel.destination == nil && viewModel.showSendTabRequest == 0 &&
            viewModel.voiceRequest == 0 && !viewModel.resolving && viewModel.choices.isEmpty && viewModel.suggestions.isEmpty &&
            !settingsOpen && !favoritesOpen && !invite && !writingFeedback &&
            !viewModel.tokenSheetVisible && !viewModel.mapboxSheetVisible
    }

    var body: some View {
        Group {
            if seenEdition != ReleaseHighlights.edition && viewModel.showSendTabRequest == 0 {
                ReleaseHighlights {
                    consideredFeedback = true
                    seenEdition = ReleaseHighlights.edition
                }
            } else {
                map
            }
        }
        .environment(testerFeedback)
        .task(id: scenePhase) {
            if scenePhase == .active { await checkForStoreUpdate() }
        }
    }

    private var map: some View {
        MapScreenView(
            viewModel: viewModel,
            openSettings: {
                settingsOpen = true
            },
            openFavorites: {
                favoritesOpen = true
            }
        )
        // a shared place or a picked favorite: back to the map
        .onChange(of: viewModel.showSendTabRequest) {
            invite = false
            writingFeedback = false
            settingsOpen = false
            favoritesOpen = false
            showUpdate = false
        }
        .onChange(of: canOfferUpdate, initial: true) { _, canOffer in
            showUpdate = canOffer
        }
        .task {
            guard !consideredFeedback else { return }
            consideredFeedback = true
            // Give a cold-start URL or Siri request priority.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard viewModel.showSendTabRequest == 0, viewModel.destination == nil, !settingsOpen, !favoritesOpen,
                  !showUpdate else { return }
            invite = testerFeedback.visit()
        }
        .alert("How is Nav2Pilot working for you?", isPresented: $invite) {
            Button("Write feedback") { testerFeedback.prepare(); writingFeedback = true }
            Button("Maybe later", role: .cancel) {}
            Button("Don’t ask again") { testerFeedback.stopAsking() }
        } message: { Text("Tell us what worked or what we could improve. Your message goes straight to the team.") }
        .alert("Update available", isPresented: $showUpdate, presenting: storeUpdate) { update in
            Button("Update") {
                dismissedUpdate = update.version
                openURL(update.url)
            }
            Button("Maybe later", role: .cancel) { dismissedUpdate = update.version }
        } message: { update in
            Text("Nav2Pilot \(update.version) is available on the App Store.")
        }
        .sheet(isPresented: $writingFeedback) { TesterFeedbackForm(model: testerFeedback) }
        .sheet(isPresented: $settingsOpen) {
            DevicesView(viewModel: viewModel, storeUpdate: storeUpdate, showsTestFlightLink: showsTestFlightLink, onClose: {
                settingsOpen = false
            })
        }
        .sheet(isPresented: $favoritesOpen) {
            FavoritesView(viewModel: viewModel, onClose: {
                favoritesOpen = false
            })
            .presentationDetents([.medium, .large])
        }
        // from the map panel; with the settings open, the settings present it themselves
        .sheet(isPresented: mapboxSheetOverMap()) {
            MapboxTokenSheet(viewModel: viewModel)
        }
        .sheet(isPresented: Binding(get: { viewModel.tokenSheetVisible && !settingsOpen },
                                   set: { if !$0 { viewModel.hideTokenSheet() } })) {
            TokenSheet(viewModel: viewModel)
        }
    }

    @MainActor private func checkForStoreUpdate() async {
        if let lastStoreCheck, Date().timeIntervalSince(lastStoreCheck) < 20 * 60 { return }
        // Inspect the local receipt name only. Asking for an AppTransaction on launch can
        // show a system sign-in prompt, and this optional check does not grant access.
        let isAppStoreInstall: Bool
        if let receipt = Bundle.main.appStoreReceiptURL, receipt.lastPathComponent == "receipt" {
            isAppStoreInstall = FileManager.default.fileExists(atPath: receipt.path)
        } else {
            isAppStoreInstall = false
        }
        // An iOS beta may not have a receipt yet. It can still offer the manual invite link.
        showsTestFlightLink = !isAppStoreInstall
        guard isAppStoreInstall,
              let bundleID = Bundle.main.bundleIdentifier,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let storefront = await Storefront.current, !Task.isCancelled else { return }
        let update = await AppStoreUpdate.check(
            http: URLSessionHttpClient(userAgent: "Nav2Pilot (iOS)"),
            bundleID: bundleID,
            storefront: storefront.countryCode,
            installedVersion: version
        )
        guard !Task.isCancelled else { return }
        lastStoreCheck = Date()
        storeUpdate = update
    }

    private func mapboxSheetOverMap() -> Binding<Bool> {
        return Binding(
            get: {
                return viewModel.mapboxSheetVisible && !settingsOpen
            },
            set: { visible in
                if !visible {
                    viewModel.hideMapboxSheet()
                }
            }
        )
    }
}
