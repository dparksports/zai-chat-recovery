// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Entry point for ZaiChatRecoveryMac: runs headless `--selftest` for instant
// CI/local verification, or launches the native macOS 26+ SwiftUI app with
// standard Apple HIG menu bar commands and Settings (⌘,).

import AppKit
import Combine
import SwiftUI

/// Command Line Tools-friendly SwiftUI local view state wrapper: avoids
/// `SwiftUIMacros.StateMacro` (which requires full Xcode.app on MacOSX27.3.sdk)
/// while preserving SwiftUI view-lifetime identity, `$binding`, and nonmutating writes.
@MainActor
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    final class Storage: ObservableObject {
        @Published var value: Value
        init(_ value: Value) { self.value = value }
    }

    @StateObject private var storage: Storage

    init(wrappedValue: Value) {
        _storage = StateObject(wrappedValue: Storage(wrappedValue))
    }

    var wrappedValue: Value {
        get { storage.value }
        nonmutating set { storage.value = newValue }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { storage.value }, set: { storage.value = $0 })
    }
}

@main
enum ZaiChatRecoveryEntrypoint {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--selftest") {
            let code = MacVaultSelfTest.runAll()
            Foundation.exit(Int32(code))
        }
        if args.contains("--import-selftest") {
            let code = MacVaultSelfTest.runLiveBackupDryImportCheck()
            Foundation.exit(Int32(code))
        }
        ZaiChatRecoveryMacApp.main()
    }
}

struct ZaiChatRecoveryMacApp: App {
    private let appState: WorkspaceAppState

    init() {
        let vault = (try? VaultStore()) ?? (try! VaultStore(
            dbURL: FileManager.default.temporaryDirectory.appendingPathComponent("fallback-vault.sqlite")
        ))
        self.appState = WorkspaceAppState(vault: vault)

        // Ensure menu bar + Dock icon appear cleanly even when run via `swift run`
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("Z.ai Chat Vault") {
            RootWorkspaceView(state: appState)
                .frame(minWidth: 960, minHeight: 620)
                .task {
                    let resumeSafari = CommandLine.arguments.contains("--resume-safari-check")
                    appState.startupImportAndCheck(resumeSafariScan: resumeSafari)
                }
        }
        .defaultSize(width: 1220, height: 780)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Local Query Session") {
                    _ = appState.startNewLocalSession(title: "New Visual Query")
                }
                .keyboardShortcut("n", modifiers: [.command])

                Divider()

                Button("Sync Conversations Now") {
                    appState.startCheckAndSync()
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Connect or Switch Account…") {
                    appState.activeSheet = .signIn
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Button("Google Gemini Setup & Chat Sync…") {
                    appState.activeSheet = .geminiHub(0)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])

                Button("Import or Export ZCode Projects…") {
                    appState.activeSheet = .zcodeHub(0)
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])

                Divider()

                Button("Verify All Backup Snapshots…") {
                    appState.activeSheet = .backupVerification
                }

                Button("Show Backups Folder in Finder") {
                    NSWorkspace.shared.open(appState.vault.backupRootURL)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }

            CommandMenu("Conversation") {
                Button("Capture Screen Portion for Query") {
                    appState.captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)
                }
                .keyboardShortcut("2", modifiers: [.command, .shift])

                Button("Screen Capture Studio (Displays & Crop)…") {
                    appState.activeSheet = .screenStudio(.activeQueryComposer)
                }
                .keyboardShortcut("2", modifiers: [.command, .option])

                Button("Capture Photo From Camera…") {
                    appState.activeSheet = .cameraStudio(.activeQueryComposer)
                }
                .keyboardShortcut("c", modifiers: [.command, .option])

                Button("Paste Image From Clipboard to Query") {
                    appState.pasteClipboardImage(destination: .activeQueryComposer)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Divider()

                Button("Toggle Inspector (Files & History)") {
                    appState.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Button("Fit Columns to Titles (Unclip All Dividers)") {
                    appState.requestFitMainColumns(.allMainColumns)
                }
                .keyboardShortcut("0", modifiers: [.command, .option])

                Button("Find in Current Chat…") {
                    appState.openInChatSearch()
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(appState.activeSessionId == nil)

                Button("Travel to Any Day…") {
                    appState.showCalendarPopover.toggle()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Divider()

                Button("Open Cherry-Pick Workbench…") {
                    appState.activeSheet = .cherryPickWorkbench
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])

                Button("Save Picked / Found Items as Clip…") {
                    if !appState.searchHits.isEmpty {
                        let chosen = appState.selectedSearchHitIds.isEmpty
                            ? appState.searchHits
                            : appState.searchHits.filter { appState.selectedSearchHitIds.contains($0.id) }
                        appState.activeSheet = .saveClipFromHits(chosen, appState.searchQuery, appState.searchFilter)
                    } else if !appState.cherryPickBasket.isEmpty {
                        appState.activeSheet = .saveClipFromBasket
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(appState.searchHits.isEmpty && appState.cherryPickBasket.isEmpty)

                Button("Compact Selected Conversation…") {
                    if let activeId = appState.activeSessionId,
                       let session = appState.vault.fetchSession(id: activeId) {
                        appState.activeSheet = .compact([session])
                    }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(appState.activeSessionId == nil)

                Button("Talk From Your Phone (QR & Call)…") {
                    appState.activeSheet = .phoneCompanion
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }

            CommandGroup(replacing: .help) {
                Button("Vault Concierge (Ask or Drive App for Me)…") {
                    appState.activeSheet = .concierge
                }
                .keyboardShortcut("/", modifiers: [.command, .shift])

                Divider()

                Button("Calm Advice: Dos & Don'ts") {
                    appState.activeSheet = .tipsHelp
                }
            }
        }

        Settings {
            MacSettingsView(state: appState)
        }

        WindowGroup("Saved Clip", id: SavedClipWindowView.windowID, for: String.self) { $clipId in
            if let clipId {
                SavedClipWindowView(state: appState, clipId: clipId)
                    .frame(minWidth: 820, minHeight: 560)
            } else {
                ContentUnavailableView(
                    "No Saved Clip Selected",
                    systemImage: "bookmark",
                    description: Text("Open any Saved Clip from the sidebar or Clip Studio to view it in its own window.")
                )
                .frame(minWidth: 520, minHeight: 360)
            }
        }
        .defaultSize(width: 1080, height: 740)
        .windowToolbarStyle(.unified)
    }
}
