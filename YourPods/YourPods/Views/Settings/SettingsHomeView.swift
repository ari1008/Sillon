#if os(iOS)
import SwiftUI

/// The first Settings screen on iPhone and iPad: one row per category, then About. Each row
/// opens that category's sections, the same ones the Mac's Settings window shows in its tab (grouped
/// like the Mac, not one long scroll).
struct SettingsHomeView: View {
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    // The optional key, never `@Environment(UltraStore.self)`: its flag decides whether the YourPods Ultra row is listed at all.
    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(SettingsPane.visiblePhoneCategories(ultraEnabled: ultraStore?.isEnabled == true)) { pane in
                        categoryLink(pane)
                    }
                }

                Section {
                    NavigationLink { ICloudSyncView() } label: { Label { Text(ICloudSyncView.title) } icon: { Image(systemName: "icloud") } }
                    NavigationLink { BackupView() } label: { Label { Text(BackupView.title) } icon: { Image(systemName: "externaldrive") } }
                }

                Section {
                    categoryLink(.about)
                }
            }
            .formStyle(.grouped)
            .miniPlayerScrollInset()
            .navigationTitle("Settings")
        }
    }

    private func categoryLink(_ pane: SettingsPane) -> some View {
        NavigationLink {
            if pane == .transcription {
                if let composition = transcriptPresentation as? MacTranscriptUIComposition {
                    TranscriptionSettingsView(composition: composition)
                        .navigationTitle(pane.title)
                        .miniPlayerScrollInset()
                } else {
                    ProgressView(String(localized: "transcription.preparing", defaultValue: "Preparing transcription…"))
                }
            } else {
                SettingsView(pane: pane, embedsNavigationStack: false)
            }
        } label: {
            Label(pane.title, systemImage: pane.systemImage)
        }
    }
}
#endif
