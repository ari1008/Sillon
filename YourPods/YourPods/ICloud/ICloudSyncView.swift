#if os(iOS)
import SwiftUI

/// Réglages > Synchro iCloud : dire si elle marche, ou l'activer.
struct ICloudSyncView: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(EntitlementStore.self) private var entitlements
    @State private var isConnecting = false

    static let title = LocalizedStringResource("icloud.title", defaultValue: "iCloud Sync",
                                               comment: "Settings row and screen: syncing the library through iCloud.")

    var body: some View {
        Form {
            Section {
                if settings.activeProfile?.isICloud == true {
                    Label(LocalizedStringResource("icloud.on", defaultValue: "On", comment: "Status: iCloud sync is on."),
                          systemImage: "checkmark.icloud")
                } else if !ICloudSync.isAvailable {
                    Text(ICloudSync.Failure.unavailable.errorDescription ?? "")
                } else if let vault = settings.activeProfile, vault.isLocal {
                    Button { isConnecting = true } label: {
                        Label(LocalizedStringResource("icloud.turnOn", defaultValue: "Turn On…", comment: "Button that starts setting up iCloud sync."),
                              systemImage: "icloud")
                    }
                    .sheet(isPresented: $isConnecting) {
                        setup(vault)
                            .environment(downloadManager)
                            .environment(entitlements)
                            .environment(playerManager)
                            .environment(podcastManager)
                            .environment(settings)
                            .environment(subscriptionManager)
                    }
                } else {
                    Text(LocalizedStringResource("icloud.otherSync", defaultValue: "This library already syncs with a server.",
                                                 comment: "Shown instead of the button when another sync service is in use."))
                }
            } footer: {
                Text(LocalizedStringResource("icloud.footer", defaultValue: "Subscriptions, LibriVox books, positions and what you have finished follow you on every device signed in to the same Apple account. Your own files and downloads stay on this device.",
                                             comment: "Explains what iCloud sync carries and what it does not."))
            }
        }
        .navigationTitle(Text(Self.title))
        .miniPlayerScrollInset()
    }

    private func setup(_ vault: ServerProfile) -> some View {
        SyncSetupView(entry: .connectVault(profileID: vault.id, podcastCount: podcastManager.subscriptions.count, hasYourPodsProfile: false)) { _ in
            isConnecting = false
        }
    }
}
#endif
