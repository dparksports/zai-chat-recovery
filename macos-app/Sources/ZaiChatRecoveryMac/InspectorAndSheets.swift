// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Right-hand Inspector (Files · History & Diffs · Info), Safari/WebKit/Guided-FDA
// Sign-In Sheet, Plain-Language Compact Chat Sheet, Phone Companion QR + Paid Call
// Sheet, Backup Integrity Verifier, and macOS Settings (⌘,) Window.

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Right Inspector (.inspector, ⌥⌘I)

struct RightInspectorView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var fileFilter: AttachmentCategory = .all
    @ViewState private var tagInput: String = ""

    private var activeSession: ChatSessionSummary? {
        state.activeSession
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Inspector", selection: $state.inspectorTab) {
                    ForEach(InspectorPaneTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    state.requestFitMainColumns(.inspector)
                } label: {
                    Image(systemName: "arrow.left.and.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Auto-fit inspector width to attachment filenames & filter tabs (or double-click divider)")
            }
            .padding(12)

            Divider()

            if let session = activeSession {
                switch state.inspectorTab {
                case .files:
                    filesPane(for: session)
                case .history:
                    historyPane(for: session)
                case .info:
                    infoPane(for: session)
                }
            } else {
                ContentUnavailableView("No Chat Selected", systemImage: "sidebar.right",
                                       description: Text("Select a conversation to manage its attachments and version history."))
            }
        }
    }

    // MARK: Tab 1 — Per-Chat Attachments Manager (Online & Offline Tracking)

    private func filesPane(for session: ChatSessionSummary) -> some View {
        let allAtts = state.currentAttachments
        let filtered = fileFilter == .all ? allAtts : allAtts.filter { $0.category == fileFilter }
        let missing = allAtts.filter { !$0.isAvailableOffline }

        return VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach([AttachmentCategory.all, .image, .document, .spreadsheet, .audio, .code, .archive], id: \.self) { cat in
                        Button {
                            fileFilter = cat
                        } label: {
                            Text(cat.rawValue)
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(fileFilter == cat ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            Divider()

            if filtered.isEmpty {
                ContentUnavailableView(
                    allAtts.isEmpty ? "No Attachments" : "No \(fileFilter.rawValue)",
                    systemImage: "paperclip",
                    description: Text(allAtts.isEmpty ? "Files shared or generated in this chat appear here." : "Switch filter to All to see other files.")
                )
            } else {
                List(filtered) { att in
                    InspectorAttachmentRow(state: state, session: session, attachment: att)
                }
                .listStyle(.inset)
            }

            if !allAtts.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    let bytesText = ByteCountFormatter.string(fromByteCount: session.totalAttachmentBytes, countStyle: .file)
                    Text("\(allAtts.count) file\(allAtts.count == 1 ? "" : "s") · \(bytesText) · \(allAtts.count - missing.count) on Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button("Export All…") {
                            exportAttachments(filtered, session: session)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(!filtered.contains(where: \.isAvailableOffline))

                        if !missing.isEmpty {
                            Button("Retry Missing (\(missing.count))") {
                                for m in missing { state.retryAttachment(m) }
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private func exportAttachments(_ list: [AttachmentRecord], session: ChatSessionSummary) {
        let panel = NSOpenPanel()
        panel.title = "Export Attachments from \"\(session.title)\""
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        var usedNames = Set<String>()
        for att in list {
            guard let src = att.resolvedFileURL(backupRoot: state.vault.backupRootURL, snapshotFolder: session.latestSnapshotFolder) else {
                continue
            }
            var outName = ZaiSyncEngine.safeFilename(att.name, fallbackKind: att.kind, sourceURL: nil)
            if !usedNames.insert(outName.lowercased()).inserted {
                let ext = (outName as NSString).pathExtension
                let stem = (outName as NSString).deletingPathExtension
                outName = ext.isEmpty ? "\(stem)_\(usedNames.count)" : "\(stem)_\(usedNames.count).\(ext)"
            }
            let target = destDir.appendingPathComponent(outName)
            try? FileManager.default.copyItem(at: src, to: target)
        }
        NSWorkspace.shared.open(destDir)
    }

    // MARK: Tab 2 — Version History & Diffs ("What Changed & When")

    private func historyPane(for session: ChatSessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Toggle("Highlight changes in chat", isOn: $state.showChangeDiffs)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                Spacer()
            }
            .padding(12)

            Divider()

            if state.currentRevisions.isEmpty {
                ContentUnavailableView("Single Version", systemImage: "clock",
                                       description: Text("Future syncs, edits, regenerations, and follow-ups will appear here with exact diffs."))
            } else {
                List {
                    ForEach(state.currentRevisions) { rev in
                        let isSelected = (state.inspectedRevision?.id ?? state.currentRevisions.first?.id) == rev.id
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Circle()
                                    .fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.4))
                                    .frame(width: 8, height: 8)
                                Text(rev.capturedDate.formatted(date: .abbreviated, time: .shortened))
                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                Spacer()
                                Text("\(rev.messageCount) msgs")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Text(rev.summaryLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            ForEach(rev.events.prefix(3)) { ev in
                                Label(ev.summary, systemImage: iconForChange(ev.kind))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 8) {
                                Button(rev.id == state.currentRevisions.first?.id ? "View Latest" : "Inspect Version") {
                                    let target: ChatRevision? = rev.id == state.currentRevisions.first?.id ? nil : rev
                                    state.inspectedRevision = target
                                    state.reloadActiveConversation(chatId: session.id, overrideRevision: target)
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)

                                if let lastNodeId = rev.activeNodeIds.last,
                                   let node = state.currentNodeDAG[lastNodeId] {
                                    Button("Branch From Here") {
                                        state.inspectedRevision = nil
                                        state.reloadActiveConversation(chatId: session.id)
                                        state.branchFromNode = node
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.borderless)
                                }
                            }
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func iconForChange(_ kind: RevisionChangeKind) -> String {
        switch kind {
        case .initialImport: return "arrow.down.doc"
        case .messagesAdded: return "plus.bubble"
        case .messageEdited: return "pencil"
        case .replyRegenerated: return "arrow.triangle.branch"
        case .titleRenamed: return "character.cursor.ibeam"
        case .attachmentSaved, .attachmentHealed: return "paperclip.badge.ellipsis"
        case .attachmentExpired: return "exclamationmark.triangle"
        case .localFollowUpAdded: return "sparkles"
        case .voiceConversationAdded: return "waveform"
        case .peerReviewAdded: return "checkmark.seal.fill"
        case .removedUpstream: return "externaldrive.badge.checkmark"
        case .geminiSynced: return "sparkles.rectangle.stack"
        case .zcodeImported: return "hammer.fill"
        }
    }

    // MARK: Tab 3 — Info, Organization & Notes

    private func infoPane(for session: ChatSessionSummary) -> some View {
        Form {
            Section("Organization") {
                Toggle("Favorite", isOn: Binding(
                    get: { session.isPinned },
                    set: { val in
                        state.vault.updateSessionOrganization(chatId: session.id, isPinned: val)
                        state.reloadVaultMetadata()
                    }
                ))

                Picker("Folder", selection: Binding(
                    get: { session.folderName ?? "" },
                    set: { val in
                        state.vault.updateSessionOrganization(chatId: session.id, folderName: .some(val.isEmpty ? nil : val))
                        state.reloadVaultMetadata()
                    }
                )) {
                    Text("None").tag("")
                    ForEach(state.folders, id: \.self) { f in
                        Text(f).tag(f)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Tags")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !session.tags.isEmpty {
                        HStack {
                            ForEach(session.tags, id: \.self) { t in
                                HStack(spacing: 3) {
                                    Text(t)
                                    Button {
                                        let next = session.tags.filter { $0 != t }
                                        state.vault.updateSessionOrganization(chatId: session.id, tags: next)
                                        state.reloadVaultMetadata()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                    }
                                    .buttonStyle(.plain)
                                }
                                .font(.caption2)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                    HStack {
                        TextField("Add tag…", text: $tagInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit { addTag(to: session) }
                        Button("Add") { addTag(to: session) }
                            .controlSize(.small)
                    }
                }
            }

            Section("Personal Notes (Offline)") {
                TextEditor(text: Binding(
                    get: { session.userNotes },
                    set: { val in
                        state.vault.updateSessionOrganization(chatId: session.id, notes: val)
                        state.reloadVaultMetadata()
                    }
                ))
                .frame(minHeight: 85)
                .font(.callout)
            }

            Section("Details") {
                LabeledContent("Source", value: session.sourceKind.badgeName)
                LabeledContent("Account", value: session.accountEmail.isEmpty ? "Local Backup" : session.accountEmail)
                if let ws = session.workspacePath, !ws.isEmpty {
                    LabeledContent("Workspace") {
                        HStack(spacing: 4) {
                            Text((ws as NSString).lastPathComponent)
                                .font(.caption)
                                .help(ws)
                            if FileManager.default.fileExists(atPath: ws) {
                                Button("Reveal") {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: ws))
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                if session.metadata.subagentCount > 0 {
                    LabeledContent("Subagents", value: "\(session.metadata.subagentCount)")
                }
                if let grpTitle = session.metadata.taskGroupTitle {
                    LabeledContent("Task Group", value: grpTitle)
                }
                if let add = session.metadata.summaryAdditions, let del = session.metadata.summaryDeletions {
                    LabeledContent("Git Summary", value: "+\(add) / -\(del)")
                }
                LabeledContent("Status", value: session.onlineState.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                LabeledContent("Branches", value: "\(session.branchCount)")
                LabeledContent("Versions", value: "\(session.revisionCount)")
                if let snap = session.latestSnapshotFolder {
                    LabeledContent("Snapshot", value: snap)
                }
                Button("Copy Chat ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.id, forType: .string)
                }
                .controlSize(.small)
            }

            if !session.metadata.todos.isEmpty {
                Section("ZCode Task Checklist (\(session.metadata.todos.count))") {
                    ForEach(session.metadata.todos) { td in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: td.status == "completed" ? "checkmark.circle.fill" : (td.status == "in_progress" ? "clock.fill" : "circle"))
                                .foregroundStyle(td.status == "completed" ? .green : (td.status == "in_progress" ? .orange : .secondary))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(td.content)
                                    .font(.caption)
                                Text("\(td.status) · \(td.priority)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addTag(to session: ChatSessionSummary) {
        let clean = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !session.tags.contains(clean) else { tagInput = ""; return }
        state.vault.updateSessionOrganization(chatId: session.id, tags: session.tags + [clean])
        tagInput = ""
        state.reloadVaultMetadata()
    }
}

private struct InspectorAttachmentRow: View {
    @Bindable var state: WorkspaceAppState
    let session: ChatSessionSummary
    let attachment: AttachmentRecord

    var body: some View {
        let resolvedURL = attachment.resolvedFileURL(backupRoot: state.vault.backupRootURL, snapshotFolder: session.latestSnapshotFolder)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: attachment.isAvailableOffline ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(attachment.isAvailableOffline ? .green : .orange)
                Text(attachment.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 6) {
                Text(offlineLabel)
                    .foregroundStyle(attachment.isAvailableOffline ? .green : .orange)
                Text("·")
                Text(onlineLabel)
                let sz = max(attachment.actualSize, attachment.declaredSize)
                if sz > 0 {
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: sz, countStyle: .file))
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button("Jump to Turn") {
                    state.scrollToNodeId = attachment.messageNodeId
                }
                .controlSize(.mini)
                .buttonStyle(.borderless)

                if let url = resolvedURL {
                    Button("Quick Look") {
                        state.quickLookURL = url
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)

                    let picked = state.isAttachmentInBasket(attachment.id)
                    Button(picked ? "Picked ✓" : "+ Pick") {
                        state.toggleAttachmentInBasket(attachment)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)

                    Button("Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderless)
                } else {
                    Button("Retry Online") {
                        state.retryAttachment(attachment)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)

                    Button("Link Mac File…") {
                        state.linkLocalFileForAttachment(attachment)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var offlineLabel: String {
        switch attachment.offlineState {
        case .verifiedOnMac: return "Saved on Mac"
        case .healedFromSnapshot: return "Healed from Backup"
        case .userLinked: return "Linked on Mac"
        case .notDownloaded: return "Not Downloaded"
        case .missingOrCorrupt: return "Missing on Mac"
        }
    }

    private var onlineLabel: String {
        switch attachment.onlineState {
        case .available: return "Online OK"
        case .expired: return "Link Expired"
        case .localOnly: return "Local Only"
        case .unknown: return "Online Unknown"
        }
    }
}

// MARK: - Smart Sign-In Sheet (Safari WebView + Streamlined Guided FDA + Browser Channel + Guided Paste)

struct SmartSignInSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss

    enum MethodTab: String, CaseIterable, Identifiable {
        case inAppWebKit = "Sign In Here (WebKit)"
        case safariExisting = "Existing Safari Login"
        case otherBrowsers = "Other Browsers"
        case guidedPaste = "Paste Sign-In"
        var id: String { rawValue }
    }

    @ViewState private var selectedTab: MethodTab = BrowserAuth.systemDefaultBrowserName() == "Safari" ? .inAppWebKit : .otherBrowsers
    @ViewState private var webPage: WebPage = {
        var cfg = WebPage.Configuration()
        cfg.websiteDataStore = .nonPersistent()
        return WebPage(configuration: cfg)
    }()
    @ViewState private var webKitStatus: String = "Loading chat.z.ai in an isolated WebKit view…"
    @ViewState private var safariReadableNow: Bool = MacFullDiskAccessHelper.canReadSafariContainer()

    // Isolated Browser State
    @ViewState private var installedExternal: [InstalledBrowser] = BrowserAuth.installedBrowsers().filter { $0.engine != .safari }
    @ViewState private var pickedBrowser: InstalledBrowser? = nil
    @ViewState private var browserCaptureStatus: String = ""
    @ViewState private var isCapturingBrowser: Bool = false
    @ViewState private var browserCaptureTask: Task<Void, Never>? = nil

    // Guided Paste State
    @ViewState private var pastedToken: String = ""
    @ViewState private var revealToken: Bool = false
    @ViewState private var pasteError: String? = nil
    @ViewState private var copiedCommand: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect Your Z.ai Account")
                        .font(.title3.bold())
                    Text("Default browser on this Mac: \(BrowserAuth.systemDefaultBrowserName()) · Read-only sync, session-only token.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Picker("Sign-In Method", selection: $selectedTab) {
                ForEach(MethodTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Group {
                switch selectedTab {
                case .inAppWebKit:
                    inAppWebKitView
                case .safariExisting:
                    streamlinedSafariFDAView
                case .otherBrowsers:
                    externalBrowserChannelView
                case .guidedPaste:
                    guidedPasteView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Text("Your password goes only into chat.z.ai — never stored by this app.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    browserCaptureTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 590)
        .onAppear {
            pickedBrowser = installedExternal.first
        }
        .onDisappear {
            browserCaptureTask?.cancel()
        }
    }

    // Tab 1: Native macOS 26 SwiftUI WebView (Zero Permissions, Works on Safari-Only Macs!)
    private var inAppWebKitView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "safari")
                    .foregroundStyle(.tint)
                Text(webKitStatus)
                    .font(.callout)
                Spacer()
                Button("Reload Page") {
                    _ = webPage.load(URLRequest(url: BrowserAuth.chatZaiHome))
                }
                .controlSize(.small)
            }

            WebView(webPage)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .task {
                    _ = webPage.load(URLRequest(url: BrowserAuth.chatZaiHome))
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard let currentURL = webPage.url?.absoluteString,
                              BrowserAuth.isChatZaiURL(currentURL) else { continue }
                        if let raw = try? await webPage.callJavaScript("return localStorage.token || \"\"") as? String {
                            switch BrowserAuth.classifyToken(raw) {
                            case .account(let email, _):
                                webKitStatus = "Signed in as \(email) — connecting…"
                                _ = await state.acceptManualToken(raw)
                                return
                            case .guest:
                                webKitStatus = "Loaded chat.z.ai — click Log in inside the page below."
                            case .invalid:
                                break
                            }
                        }
                    }
                }
        }
    }

    // Tab 2: Streamlined Guided Full Disk Access for Existing Safari Session
    private var streamlinedSafariFDAView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Use the Sign-In Safari Already Saved")
                .font(.headline)

            Text("macOS protects Safari's WebsiteData container behind Full Disk Access. Follow these three quick steps — no typing required:")
                .font(.callout)
                .foregroundStyle(.secondary)

            // Step 0: Guard against AppTranslocation / Downloads
            if MacFullDiskAccessHelper.isTranslocated || !MacFullDiskAccessHelper.isInstalledInApplications {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Move ZaiChatRecovery.app into /Applications first")
                            .font(.callout.weight(.semibold))
                        Text("Granting Full Disk Access from Downloads or a temporary path won't stick on next launch.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Show App in Finder") {
                        MacFullDiskAccessHelper.revealCurrentAppInFinder()
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            // Step 1 + Draggable App Pill
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("1. Open Full Disk Access directly:", systemImage: "1.circle.fill")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Button("Open Full Disk Access") {
                        MacFullDiskAccessHelper.openFullDiskAccessSettings()
                    }
                    .buttonStyle(.borderedProminent)
                }

                Divider()

                HStack(spacing: 14) {
                    Label("2. Drag this app pill straight into the Full Disk Access list (or click + in Settings):",
                          systemImage: "2.circle.fill")
                        .font(.callout.weight(.medium))
                    Spacer()

                    // Native Draggable .app Proxy Pill!
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 28, height: 28)
                        Text("ZaiChatRecovery.app")
                            .font(.callout.weight(.semibold))
                        Image(systemName: "hand.draw")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5])))
                    .draggable(MacFullDiskAccessHelper.currentBundleURL)

                    Button("Reveal") {
                        MacFullDiskAccessHelper.revealCurrentAppInFinder()
                    }
                    .controlSize(.small)
                }

                Divider()

                HStack {
                    Label(safariReadableNow
                          ? "3. Safari access is active! Click Scan Safari Now."
                          : "3. After toggling it on, click Relaunch & Scan (macOS applies Full Disk Access on relaunch).",
                          systemImage: safariReadableNow ? "checkmark.circle.fill" : "3.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(safariReadableNow ? .green : .primary)
                    Spacer()
                    if safariReadableNow {
                        Button("Scan Safari Now") {
                            dismiss()
                            state.startCheckAndSync()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Quit & Reopen to Scan") {
                            MacFullDiskAccessHelper.relaunchApp(resumeSafariScan: true)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))

            Text("Note on updates: Because this open-source build uses ad-hoc signing (no paid Apple Developer certificate), macOS resets Full Disk Access after an app update — whereas \"Sign In Here (WebKit)\" never needs Settings.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .task {
            while !Task.isCancelled {
                safariReadableNow = MacFullDiskAccessHelper.canReadSafariContainer()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // Tab 3: Isolated External Browser Window (Brave, Chrome, Arc, Edge, Vivaldi, Firefox)
    private var externalBrowserChannelView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign In Using an Isolated Browser Window")
                .font(.headline)
            Text("Opens a clean, temporary browser window at chat.z.ai, reads your session token once you sign in, and deletes the temporary profile automatically.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if installedExternal.isEmpty {
                ContentUnavailableView(
                    "Only Safari Found",
                    systemImage: "safari",
                    description: Text("Use \"Sign In Here (WebKit)\", \"Existing Safari Login\", or \"Paste Sign-In\" — all three work directly with Safari!")
                )
            } else {
                HStack(spacing: 12) {
                    Picker("Browser", selection: $pickedBrowser) {
                        ForEach(installedExternal) { b in
                            Text(b.isSystemDefault ? "\(b.name) (System Default)" : b.name).tag(Optional(b))
                        }
                    }
                    .frame(maxWidth: 300)

                    if isCapturingBrowser {
                        Button("Stop Waiting") {
                            browserCaptureTask?.cancel()
                            isCapturingBrowser = false
                        }
                        .buttonStyle(.bordered)
                    } else if let browser = pickedBrowser {
                        Button("Open \(browser.name) Sign-In Window") {
                            launchBrowserCapture(browser)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if !browserCaptureStatus.isEmpty {
                    HStack(spacing: 8) {
                        if isCapturingBrowser { ProgressView().controlSize(.small) }
                        Text(browserCaptureStatus)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            Spacer()
        }
    }

    private func launchBrowserCapture(_ browser: InstalledBrowser) {
        browserCaptureTask?.cancel()
        isCapturingBrowser = true
        browserCaptureStatus = "Starting \(browser.name)…"
        browserCaptureTask = Task {
            let outcome = await IsolatedBrowserSignIn.captureSignIn(browser: browser) { line in
                Task { @MainActor in self.browserCaptureStatus = line }
            }
            await MainActor.run {
                self.isCapturingBrowser = false
                self.browserCaptureStatus = outcome.message
            }
            if let token = outcome.token {
                _ = await state.acceptManualToken(token)
            }
        }
    }

    // Tab 4: Upgraded Guided Paste (Browser-Specific Steps + Copy Command + Reveal + Live JWT Check)
    private var guidedPasteView: some View {
        let defaultBrowser = BrowserAuth.systemDefaultBrowserName()
        let steps = BrowserAuth.consolePasteSteps(for: defaultBrowser)
        let liveClass = BrowserAuth.classifyToken(pastedToken)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Quick Paste from \(defaultBrowser) (Zero Permissions)")
                    .font(.headline)
                Spacer()
                Button("Open chat.z.ai in \(defaultBrowser)") {
                    NSWorkspace.shared.open(BrowserAuth.chatZaiHome)
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.offset) { idx, line in
                    Text("\(idx + 1). \(line)")
                        .font(.callout)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 10) {
                Text("copy(localStorage.token)")
                    .font(.system(.callout, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                Button(copiedCommand ? "Copied ✓" : "Copy Console Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("copy(localStorage.token)", forType: .string)
                    copiedCommand = true
                }
                .buttonStyle(.bordered)

                Button("Paste From Clipboard") {
                    if let str = NSPasteboard.general.string(forType: .string) {
                        pastedToken = str
                    }
                }
                .buttonStyle(.bordered)
            }

            HStack {
                if revealToken {
                    TextField("Paste sign-in token here…", text: $pastedToken)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                } else {
                    SecureField("Paste sign-in token here…", text: $pastedToken)
                        .textFieldStyle(.roundedBorder)
                }
                Button {
                    revealToken.toggle()
                } label: {
                    Image(systemName: revealToken ? "eye.slash" : "eye")
                }
                .help(revealToken ? "Hide token" : "Reveal pasted text to check for stray quotes")
            }

            // Live Local JWT Validation Badge
            HStack {
                if !pastedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    switch liveClass {
                    case .account(let email, _):
                        Label("Detected account: \(email)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                    case .guest:
                        Label("That's a guest session — sign in on chat.z.ai first, then copy again.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    case .invalid:
                        Label("Doesn't look like a complete chat.z.ai token yet.", systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
                if let pasteError {
                    Text(pasteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
                Button("Use This Sign-In") {
                    Task {
                        let res = await state.acceptManualToken(pastedToken)
                        if !res.ok { pasteError = res.errorMessage }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled({
                    if case .account = liveClass { return false }
                    return true
                }())
            }
            Spacer()
        }
    }
}

// MARK: - Plain-Language Conversation Compression Sheet

struct CompactConversationSheet: View {
    @Bindable var state: WorkspaceAppState
    let sessions: [ChatSessionSummary]
    @Environment(\.dismiss) private var dismiss

    @ViewState private var options = CompactOptions()
    @ViewState private var editablePreview: String = ""
    @ViewState private var lastResult: CompactResult? = nil
    @ViewState private var showExactTextEditor = false
    @ViewState private var statusBanner: String = ""

    private var allChatAttachments: [AttachmentRecord] {
        sessions.flatMap { state.vault.fetchAttachments(chatId: $0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Human Savings Header
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sessions.count == 1 ? "Compact \"\(sessions[0].title)\"" : "Compact & Merge \(sessions.count) Conversations")
                        .font(.title3.bold())
                    if let r = lastResult {
                        HStack(spacing: 8) {
                            Text(r.percentSaved > 0 ? "Shrunk by \(r.percentSaved)%" : "Clean Reference Copy")
                                .font(.headline)
                                .foregroundStyle(.green)
                            Text("· \(r.originalPagesEstimate) page\(r.originalPagesEstimate == 1 ? "" : "s") → \(r.compactedPagesEstimate) page\(r.compactedPagesEstimate == 1 ? "" : "s")")
                                .font(.callout)
                            Text("(≈ \(r.estimatedTokens.formatted()) tokens)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            Picker("Detail Level", selection: $options.level) {
                ForEach(CompactLevel.allCases) { lvl in
                    Text(lvl.rawValue).tag(lvl)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(options.level.plainDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            // Interactive Plain-English Checklist
            GroupBox("What to Keep") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Keep all my questions & instructions", isOn: $options.keepAllUserQuestions)
                    Toggle("Collapse older revised code & document drafts into latest version only", isOn: $options.collapseOlderDrafts)
                    Toggle("Highlight unanswered questions at the end", isOn: $options.includeUnansweredQuestions)
                    Toggle("Include attachment references & extracted file excerpts (\(allChatAttachments.count) files)", isOn: $options.includeAttachmentNotes)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            DisclosureGroup("Preview or edit exact compacted text", isExpanded: $showExactTextEditor) {
                TextEditor(text: $editablePreview)
                    .font(.system(size: 12.5, design: .monospaced))
                    .frame(minHeight: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if !statusBanner.isEmpty {
                Text(statusBanner)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }

            Spacer(minLength: 0)

            Divider()

            HStack {
                Button("Save as Markdown…") {
                    saveMarkdownFile()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Copy + Open chat.z.ai") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(editablePreview, forType: .string)
                    NSWorkspace.shared.open(BrowserAuth.chatZaiHome)
                    statusBanner = "Copied and opened chat.z.ai — press ⌘V in a new chat!"
                }
                Button("Copy Compacted Chat") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(editablePreview, forType: .string)
                    statusBanner = "Copied to clipboard."
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680, height: showExactTextEditor ? 620 : 420)
        .onAppear { recompute() }
        .onChange(of: options) { _, _ in recompute() }
    }

    private func recompute() {
        let sources: [ConversationCompactor.SourceChat] = sessions.map { s in
            let thread = state.vault.fetchConversationThread(chatId: s.id)
            return ConversationCompactor.SourceChat(
                id: s.id,
                title: s.title,
                updatedText: s.updatedAtMs > 0 ? s.updatedDate.formatted(date: .abbreviated, time: .omitted) : "",
                messages: thread.messages
            )
        }
        let res = ConversationCompactor.compact(sources: sources, options: options)
        lastResult = res
        editablePreview = res.markdown
    }

    private func saveMarkdownFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(ZaiSyncEngine.safeTitlePrefix(sessions.first?.title ?? "compacted"))-brief.md"
        if panel.runModal() == .OK, let url = panel.url {
            try? editablePreview.write(to: url, atomically: true, encoding: .utf8)
            statusBanner = "Saved to \(url.lastPathComponent)."
        }
    }
}

// MARK: - Cherry-Pick Workbench Sheet (Combine Excerpts, Photos & PDFs -> Ask Any AI -> Optional Second Opinion)

struct CherryPickWorkbenchSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedItemID: String? = nil
    @ViewState private var userQuestion: String = ""
    @ViewState private var primaryProvider: FollowUpProviderKind = LocalSecretVault.loadProviderSettings().preferredProvider
    @ViewState private var targetZCodeProjectId: String = ""
    @ViewState private var newConversationTitle: String = "Cherry-Picked Synthesis"
    @ViewState private var isRunningPrimary: Bool = false
    @ViewState private var primaryReply: String = ""
    @ViewState private var primaryBadge: String = ""
    @ViewState private var primaryProvenance: ResponseProvenance? = nil
    @ViewState private var errorMessage: String? = nil

    // Inline Second-Opinion Review on the Primary Reply
    @ViewState private var reviewerProvider: FollowUpProviderKind = .anthropic
    @ViewState private var reviewFocus: PeerReviewFocus = .accuracyAndBlindSpots
    @ViewState private var isRunningReview: Bool = false
    @ViewState private var reviewReply: String = ""
    @ViewState private var reviewBadge: String = ""
    @ViewState private var reviewProvenance: ResponseProvenance? = nil
    @ViewState private var savedChatId: String? = nil
    @ViewState private var showInlineCamera: Bool = false
    @ViewState private var showInlineScreenStudio: Bool = false
    @ViewState private var croppingBasketIndex: Int? = nil
    @ViewState private var includeTranscribedFileText: Bool = true
    @ViewState private var scrubPrivacyBeforeSend: Bool = false
    @ViewState private var clipStatusBanner: String? = nil
    @ViewState private var showSaveClipInlinePopover: Bool = false
    @ViewState private var quickClipTitle: String = ""
    @ViewState private var workbenchSplitFitTrigger: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            Divider()

            HSplitView {
                basketColumn
                    .frame(minWidth: 280, idealWidth: 350, maxWidth: .infinity)
                    .background(
                        SmartHSplitDividerHelper(
                            autosaveKey: "smartWorkbenchLeftWidth_v1",
                            minLeftWidth: 280,
                            minRightWidth: 380,
                            fitTrigger: workbenchSplitFitTrigger,
                            idealLeftWidthProvider: {
                                SmartColumnWidthEstimator.idealBasketWidth(
                                    itemTitles: state.cherryPickBasket.map(\.title),
                                    scale: state.textScaleMultiplier
                                )
                            }
                        )
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                    )

                askAndReviewColumn
                    .frame(minWidth: 380, maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            footerBar
        }
        .padding(18)
        .frame(minWidth: 920, idealWidth: 1020, minHeight: 640, idealHeight: 680)
        .onAppear {
            if selectedItemID == nil {
                selectedItemID = state.cherryPickBasket.first?.id
            }
        }
        .sheet(isPresented: $showInlineCamera) {
            CameraCaptureSheet(backupRoot: state.vault.backupRootURL) { urls in
                state.addLocalFilesToBasket(urls)
                if selectedItemID == nil { selectedItemID = state.cherryPickBasket.first?.id }
            }
        }
        .sheet(isPresented: $showInlineScreenStudio) {
            ScreenCaptureStudioSheet(backupRoot: state.vault.backupRootURL) { urls in
                state.addLocalFilesToBasket(urls)
                if selectedItemID == nil { selectedItemID = state.cherryPickBasket.first?.id }
            }
        }
        .sheet(isPresented: Binding(
            get: { croppingBasketIndex != nil },
            set: { if !$0 { croppingBasketIndex = nil } }
        )) {
            if let idx = croppingBasketIndex,
               idx < state.cherryPickBasket.count,
               let srcURL = state.cherryPickBasket[idx].fileURL {
                ImageCropAndMarkupSheet(
                    sourceURL: srcURL,
                    backupRoot: state.vault.backupRootURL
                ) { editedURL in
                    let note = state.cherryPickBasket[idx].editableText
                    let cat = AttachmentCategory.classify(name: editedURL.lastPathComponent, kind: "file", mimeType: nil)
                    let ocr = AttachmentTextExtractor.extractText(from: editedURL, category: cat, maxChars: 32_000, highAccuracyOCR: true) ?? ""
                    state.cherryPickBasket[idx] = CherryPickItem(
                        id: "file|\(editedURL.standardizedFileURL.path)",
                        kind: .localMacFile(editedURL),
                        editableText: note,
                        transcribedText: ocr,
                        isIncluded: state.cherryPickBasket[idx].isIncluded
                    )
                    selectedItemID = state.cherryPickBasket[idx].id
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Cherry-Pick Workbench")
                    .font(.title3.bold())
                Text("Combine excerpts, code blocks, screenshots, camera photos, and PDFs — ask one AI, and have another AI review the answer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            Button {
                workbenchSplitFitTrigger += 1
            } label: {
                Label("Fit Basket", systemImage: "arrow.left.and.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Resize basket divider until no title is clipped (or double-click the vertical divider)")

            Menu {
                Button {
                    captureScreenIntoWorkbench(mode: .portionCrosshair)
                } label: {
                    Label("Select Portion of Any Display (Crosshair)", systemImage: "viewfinder.rectangular")
                }
                Button {
                    captureScreenIntoWorkbench(mode: .singleWindow)
                } label: {
                    Label("Snap Single Window", systemImage: "macwindow")
                }
                let displays = MacScreenCaptureService.connectedDisplays()
                if !displays.isEmpty {
                    Divider()
                    ForEach(displays) { disp in
                        Button {
                            state.captureFullDisplayForQuery(disp, destination: .cherryPickBasket)
                        } label: {
                            Label("Capture Entire \(disp.menuTitle)", systemImage: "display")
                        }
                    }
                }
                Divider()
                Button {
                    showInlineScreenStudio = true
                } label: {
                    Label("Screen Studio (Preview & Crop)…", systemImage: "crop")
                }
                if MacScreenCaptureService.clipboardContainsImage() {
                    Button {
                        state.pasteClipboardImage(destination: .cherryPickBasket)
                    } label: {
                        Label("Paste Clipboard Image", systemImage: "doc.on.clipboard")
                    }
                }
            } label: {
                Label("Screen", systemImage: "viewfinder.rectangular")
            } primaryAction: {
                captureScreenIntoWorkbench(mode: .portionCrosshair)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)

            Button {
                showInlineCamera = true
            } label: {
                Label("Camera…", systemImage: "camera")
            }
            .buttonStyle(.bordered)

            Button {
                pickMacFiles()
            } label: {
                Label("Files / PDFs…", systemImage: "plus.rectangle.on.folder")
            }
            .buttonStyle(.bordered)

            if !state.savedClips.isEmpty {
                Menu {
                    ForEach(state.savedClips) { clip in
                        Button("Load \"\(clip.title)\" (\(clip.items.count))") {
                            state.cherryPickBasket = ClipBuilder.cherryPickItems(from: clip.items, vault: state.vault)
                            state.activeWorkbenchClipId = clip.id
                            selectedItemID = state.cherryPickBasket.first?.id
                            if userQuestion.isEmpty && !clip.defaultPrompt.isEmpty {
                                userQuestion = clip.defaultPrompt
                            }
                            clipStatusBanner = "Loaded Saved Clip \"\(clip.title)\"."
                        }
                    }
                } label: {
                    Label("Load Clip", systemImage: "bookmark")
                }
                .menuStyle(.borderedButton)
            }

            Button {
                quickClipTitle = newConversationTitle == "Cherry-Picked Synthesis"
                    ? "Saved Clip (\(Date().formatted(date: .abbreviated, time: .omitted)))"
                    : newConversationTitle
                showSaveClipInlinePopover = true
            } label: {
                Label("Save as Clip", systemImage: "bookmark.fill")
            }
            .buttonStyle(.bordered)
            .disabled(state.cherryPickBasket.isEmpty)
            .popover(isPresented: $showSaveClipInlinePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Save Basket as Reusable Clip")
                        .font(.headline)
                    Text("Saves every excerpt plus attached photos, PDFs, and their transcribed text so you can reuse them with any local or online service.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Clip Title", text: $quickClipTitle)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button("Cancel") { showSaveClipInlinePopover = false }
                        Button("Save Clip") {
                            let clean = quickClipTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let saved = state.createAndSaveClipFromBasket(
                                title: clean.isEmpty ? "Saved Clip" : clean,
                                defaultPrompt: userQuestion
                            ) {
                                clipStatusBanner = "Saved Clip \"\(saved.title)\" (\(saved.items.count) items, \(saved.transcribedFileCount) transcribed file(s))."
                            }
                            showSaveClipInlinePopover = false
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(quickClipTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(14)
                .frame(width: 340)
            }
        }
    }

    private func captureScreenIntoWorkbench(mode: ScreenInteractiveMode) {
        let root = state.vault.backupRootURL
        Task { @MainActor in
            if let url = try? await MacScreenCaptureService.captureInteractively(
                mode: mode,
                hideAppWhileSelecting: true,
                backupRoot: root
            ) {
                state.addLocalFilesToBasket([url])
                if selectedItemID == nil { selectedItemID = state.cherryPickBasket.first?.id }
            }
        }
    }

    private var basketColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Picked Context (\(state.cherryPickBasket.filter(\.isIncluded).count) active)")
                    .font(.callout.weight(.semibold))
                Spacer()
                if !state.cherryPickBasket.isEmpty {
                    Button("Clear All") {
                        state.cherryPickBasket.removeAll()
                        selectedItemID = nil
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            if state.cherryPickBasket.isEmpty {
                ContentUnavailableView(
                    "Nothing Picked Yet",
                    systemImage: "tray",
                    description: Text("Click \"+ Pick\" on any message, code block, photo, or PDF across your chats — or click \"Add Photos / PDFs / Files…\" above.")
                )
            } else {
                List(selection: $selectedItemID) {
                    ForEach(state.cherryPickBasket.indices, id: \.self) { idx in
                        let item = state.cherryPickBasket[idx]
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { state.cherryPickBasket[idx].isIncluded },
                                set: { state.cherryPickBasket[idx].isIncluded = $0 }
                            ))
                            .labelsHidden()

                            Image(systemName: iconForItem(item))
                                .foregroundStyle(.tint)

                            Text("[\(sourceTagForBasketIndex(idx))]")
                                .font(.caption2.monospaced().bold())
                                .foregroundStyle(.tint)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(item.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            if let url = item.fileURL {
                                if AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil) == .image {
                                    Button {
                                        croppingBasketIndex = idx
                                    } label: {
                                        Image(systemName: "crop")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Crop, rotate, or highlight a portion of this image")
                                }

                                Button {
                                    state.quickLookURL = url
                                } label: {
                                    Image(systemName: "eye")
                                }
                                .buttonStyle(.borderless)
                                .help("Preview in Quick Look")
                            }

                            Button {
                                let removedId = item.id
                                state.cherryPickBasket.remove(at: idx)
                                if selectedItemID == removedId {
                                    selectedItemID = state.cherryPickBasket.first?.id
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                        .tag(item.id)
                    }
                }
                .listStyle(.inset)

                // Trim / Note & Transcribed Text Editor for Selected Item
                if let selId = selectedItemID,
                   let selIdx = state.cherryPickBasket.firstIndex(where: { $0.id == selId }) {
                    let isFile = state.cherryPickBasket[selIdx].isAttachment
                    VStack(alignment: .leading, spacing: 6) {
                        if isFile {
                            HStack {
                                Text("Transcribed / extracted text (from Photo / PDF):")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let url = state.cherryPickBasket[selIdx].fileURL {
                                    Button("Re-OCR") {
                                        let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil)
                                        let extracted = AttachmentTextExtractor.extractText(from: url, category: cat, maxChars: 32_000, highAccuracyOCR: true) ?? ""
                                        state.cherryPickBasket[selIdx].transcribedText = extracted
                                        clipStatusBanner = extracted.isEmpty
                                            ? "No readable text found in \(url.lastPathComponent)."
                                            : "Transcribed \(extracted.count) chars from \(url.lastPathComponent)."
                                    }
                                    .font(.caption2)
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            TextEditor(text: Binding(
                                get: { state.cherryPickBasket[selIdx].transcribedText },
                                set: { state.cherryPickBasket[selIdx].transcribedText = $0 }
                            ))
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(height: 82)
                            .clipShape(RoundedRectangle(cornerRadius: 6))

                            TextField("Optional note about this file…", text: Binding(
                                get: { state.cherryPickBasket[selIdx].editableText },
                                set: { state.cherryPickBasket[selIdx].editableText = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        } else {
                            Text("Edit / trim excerpt (keep just the lines you want):")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextEditor(text: Binding(
                                get: { state.cherryPickBasket[selIdx].editableText },
                                set: { state.cherryPickBasket[selIdx].editableText = $0 }
                            ))
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(.trailing, 12)
    }

    private var askAndReviewColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("1. Ask Any Service Provider") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Provider:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Provider", selection: $primaryProvider) {
                                ForEach(FollowUpProviderKind.allCases) { p in
                                    Text(p.rawValue).tag(p)
                                }
                            }
                            .labelsHidden()
                            Spacer()
                            Label(
                                primaryProvider.isLocalPrivate ? "Local" : "Online",
                                systemImage: primaryProvider.isLocalPrivate ? "lock.laptopcomputer" : "globe"
                            )
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(primaryProvider.isLocalPrivate ? .green : .blue)
                        }

                        if primaryProvider == .zcode {
                            HStack(spacing: 8) {
                                Text("ZCode Project:")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker("ZCode Project", selection: $targetZCodeProjectId) {
                                    Text("Auto / Staging Folder").tag("")
                                    ForEach(state.zcodeProjects) { proj in
                                        Text(proj.name).tag(proj.projectId)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                Spacer()
                            }
                        }

                        HStack(spacing: 12) {
                            Toggle("Include file transcribed text", isOn: $includeTranscribedFileText)
                                .font(.caption2)
                            Toggle("Scrub private details", isOn: $scrubPrivacyBeforeSend)
                                .font(.caption2)
                        }

                        if let banner = clipStatusBanner {
                            Text(banner)
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }

                        TextField("Ask any question across these picked excerpts, photos & PDFs…", text: $userQuestion, axis: .vertical)
                            .lineLimit(3...6)
                            .textFieldStyle(.roundedBorder)

                        HStack {
                            TextField("New vault title", text: $newConversationTitle)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)

                            Menu {
                                Button("Copy Prompt-Ready Markdown") {
                                    let assembled = CherryPickAssembler.assemble(
                                        items: state.cherryPickBasket,
                                        vault: state.vault,
                                        scrubPrivacy: scrubPrivacyBeforeSend,
                                        includeTranscribedFileText: includeTranscribedFileText
                                    )
                                    let q = scrubPrivacyBeforeSend ? ClipPrivacyScrubber.scrub(userQuestion) : userQuestion
                                    let out = q.isEmpty ? assembled.contextMarkdown : "\(assembled.contextMarkdown)\n---\n\n### Question\n\(q)"
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(out, forType: .string)
                                    clipStatusBanner = "Copied Clip + transcribed file text to clipboard."
                                }
                                Button("Send Selection to ZCode.app (with .zcodetransfer & files)") {
                                    primaryProvider = .zcode
                                    Task { await runPrimaryAsk() }
                                }
                                Divider()
                                ForEach(ExternalWebDestination.allCases.filter { $0 != .custom }) { dest in
                                    Button("Copy & Open \(dest.rawValue)") {
                                        let assembled = CherryPickAssembler.assemble(
                                            items: state.cherryPickBasket,
                                            vault: state.vault,
                                            scrubPrivacy: scrubPrivacyBeforeSend,
                                            includeTranscribedFileText: includeTranscribedFileText
                                        )
                                        let q = scrubPrivacyBeforeSend ? ClipPrivacyScrubber.scrub(userQuestion) : userQuestion
                                        let out = q.isEmpty ? assembled.contextMarkdown : "\(assembled.contextMarkdown)\n---\n\n### Question\n\(q)"
                                        clipStatusBanner = ClipQueryFormatter.copyAndOpenWebService(destination: dest, payload: out)
                                    }
                                }
                            } label: {
                                Label("Copy / Web", systemImage: "arrow.up.forward.app")
                            }
                            .menuStyle(.borderedButton)
                            .disabled(state.cherryPickBasket.isEmpty)

                            Button {
                                Task { await runPrimaryAsk() }
                            } label: {
                                if isRunningPrimary {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("Ask \(primaryProvider.badgeName)", systemImage: "paperplane.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isRunningPrimary || userQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(6)
                }

                if let err = errorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if !primaryReply.isEmpty {
                    GroupBox("Response from \(primaryBadge)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(primaryReply)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let prov = primaryProvenance, !prov.sources.isEmpty {
                                ProvenanceAttributionCard(state: state, provenance: prov)
                            }

                            Divider()

                            // Step 2: Cross-Provider Peer Review right inside Workbench!
                            VStack(alignment: .leading, spacing: 8) {
                                Text("2. Have Another Service Provider Review This Response")
                                    .font(.caption.weight(.semibold))
                                HStack(spacing: 8) {
                                    Picker("Reviewer", selection: $reviewerProvider) {
                                        ForEach(FollowUpProviderKind.allCases) { p in
                                            Text(p.rawValue).tag(p)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 195)

                                    Picker("Focus", selection: $reviewFocus) {
                                        ForEach(PeerReviewFocus.allCases.filter { $0 != .customPrompt }) { f in
                                            Text(f.rawValue).tag(f)
                                        }
                                    }
                                    .labelsHidden()

                                    Button {
                                        Task { await runSecondOpinionOnPrimary() }
                                    } label: {
                                        if isRunningReview {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Label("Review", systemImage: "checkmark.bubble.fill")
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(isRunningReview)
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                if !reviewReply.isEmpty {
                    GroupBox("Second Opinion — \(reviewBadge)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(reviewReply)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let rProv = reviewProvenance, !rProv.sources.isEmpty {
                                ProvenanceAttributionCard(state: state, provenance: rProv)
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .padding(.leading, 12)
        }
    }

    private var footerBar: some View {
        HStack {
            if let savedChatId {
                Button("Open Saved Session in Vault") {
                    state.selectSession(savedChatId)
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)

            if !primaryReply.isEmpty && savedChatId == nil {
                Button("Save to Vault as Conversation") {
                    saveToVault()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func sourceTagForBasketIndex(_ targetIdx: Int) -> String {
        var sCount = 0
        var fCount = 0
        for i in 0...targetIdx where i < state.cherryPickBasket.count {
            let it = state.cherryPickBasket[i]
            if it.isAttachment {
                fCount += 1
                if i == targetIdx { return "F\(fCount)" }
            } else {
                sCount += 1
                if i == targetIdx { return "S\(sCount)" }
            }
        }
        return "S1"
    }

    private func iconForItem(_ item: CherryPickItem) -> String {
        switch item.kind {
        case .messageExcerpt: return "quote.bubble"
        case .codeSnippet: return "chevron.left.forwardslash.chevron.right"
        case .vaultAttachment(let att, _):
            return att.category == .image ? "photo" : "doc.richtext"
        case .localMacFile(let url):
            let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil)
            return cat == .image ? "photo" : "doc.richtext"
        }
    }

    private func pickMacFiles() {
        let panel = NSOpenPanel()
        panel.title = "Add Photos, PDFs, or Files to Cherry-Pick Basket"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            state.addLocalFilesToBasket(panel.urls)
            if selectedItemID == nil { selectedItemID = state.cherryPickBasket.first?.id }
        }
    }

    private func runPrimaryAsk() async {
        isRunningPrimary = true
        errorMessage = nil
        savedChatId = nil
        reviewReply = ""
        reviewProvenance = nil
        defer { isRunningPrimary = false }

        let assembled = CherryPickAssembler.assemble(
            items: state.cherryPickBasket,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText
        )
        let questionToSend = scrubPrivacyBeforeSend ? ClipPrivacyScrubber.scrub(userQuestion) : userQuestion
        let selectedProj = state.zcodeProjects.first(where: { $0.projectId == targetZCodeProjectId })
        do {
            let outcome = try await FollowUpService.askCherryPicked(
                assembledContextMarkdown: assembled.contextMarkdown,
                preparedFiles: assembled.preparedFiles,
                sourceRefs: assembled.sourceRefs,
                userQuestion: questionToSend,
                provider: primaryProvider,
                settings: state.providerSettings,
                targetZCodeProject: selectedProj
            )
            primaryReply = outcome.replyText
            primaryBadge = outcome.providerBadge
            primaryProvenance = outcome.provenance
            reviewerProvider = FollowUpService.suggestReviewerProvider(
                for: outcome.providerBadge,
                preferred: state.providerSettings.preferredProvider
            )
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                state.pendingGeminiContinuation = PendingGeminiContinuation(
                    title: userQuestion,
                    formattedPromptForWeb: "\(assembled.contextMarkdown)\n\n---\n\n### Question\n\(userQuestion)",
                    targetChatId: nil,
                    sourceRefs: assembled.sourceRefs,
                    onAPIKeyReady: { }
                )
                dismiss()
                Task { @MainActor in state.activeSheet = .geminiHub(0) }
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    private func runSecondOpinionOnPrimary() async {
        guard !primaryReply.isEmpty else { return }
        isRunningReview = true
        errorMessage = nil
        defer { isRunningReview = false }

        let assembled = CherryPickAssembler.assemble(items: state.cherryPickBasket, vault: state.vault)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let syntheticQ = MessageNode(
            chatId: "workbench", nodeId: "wq", parentId: nil, childrenIds: ["wa"],
            role: "USER", timestampMs: nowMs,
            text: "\(userQuestion)\n\n\(assembled.contextMarkdown)",
            thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
            origin: .cherryPickSynthesis, contentHash: "", attachments: assembled.attachmentRecords
        )
        let syntheticA = MessageNode(
            chatId: "workbench", nodeId: "wa", parentId: "wq", childrenIds: [],
            role: "ASSISTANT", timestampMs: nowMs + 1,
            text: primaryReply, thinking: "", toolsSummary: "", toolCalls: [],
            modelOrProvider: primaryBadge, origin: .cherryPickSynthesis, contentHash: "", attachments: []
        )
        let target = PeerReviewTarget(
            chatId: "workbench",
            chatTitle: newConversationTitle,
            questionNode: syntheticQ,
            assistantNode: syntheticA,
            relatedAttachments: assembled.attachmentRecords
        )

        do {
            let out = try await FollowUpService.reviewResponse(
                target: target,
                reviewer: reviewerProvider,
                focus: reviewFocus,
                customQuestion: "",
                preparedFiles: assembled.preparedFiles,
                extraSourceRefs: assembled.sourceRefs,
                settings: state.providerSettings
            )
            reviewReply = out.replyText
            reviewBadge = out.providerBadge
            reviewProvenance = out.provenance
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                state.pendingGeminiContinuation = PendingGeminiContinuation(
                    title: userQuestion,
                    formattedPromptForWeb: "\(assembled.contextMarkdown)\n\n---\n\n### Question\n\(userQuestion)",
                    targetChatId: nil,
                    sourceRefs: assembled.sourceRefs,
                    onAPIKeyReady: { }
                )
                dismiss()
                Task { @MainActor in state.activeSheet = .geminiHub(0) }
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    private func saveToVault() {
        let assembled = CherryPickAssembler.assemble(items: state.cherryPickBasket, vault: state.vault)
        let title = newConversationTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Cherry-Picked Synthesis"
            : newConversationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let newId = try state.vault.createCherryPickedSession(
                title: title,
                assembledContextMarkdown: assembled.contextMarkdown,
                userQuestion: userQuestion,
                assistantReply: primaryReply,
                providerBadge: primaryBadge,
                attachments: assembled.attachmentRecords,
                provenance: primaryProvenance
            )
            if !reviewReply.isEmpty {
                _ = try state.vault.appendFollowUpExchange(
                    chatId: newId,
                    fromParentNodeId: nil,
                    userPrompt: "Second opinion request (\(reviewFocus.rawValue)) on \(primaryBadge)'s response:",
                    assistantReply: reviewReply,
                    providerBadge: reviewBadge,
                    origin: .peerReview,
                    provenance: reviewProvenance
                )
            }
            savedChatId = newId
            state.reloadVaultMetadata()
            state.selectSession(newId)
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                state.pendingGeminiContinuation = PendingGeminiContinuation(
                    title: userQuestion,
                    formattedPromptForWeb: "\(assembled.contextMarkdown)\n\n---\n\n### Question\n\(userQuestion)",
                    targetChatId: nil,
                    sourceRefs: assembled.sourceRefs,
                    onAPIKeyReady: { }
                )
                dismiss()
                Task { @MainActor in state.activeSheet = .geminiHub(0) }
                return
            }
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Cross-Provider Peer Review Sheet ("Second Opinion" on Any Conversation Response)

struct PeerReviewSheet: View {
    @Bindable var state: WorkspaceAppState
    let target: PeerReviewTarget
    @Environment(\.dismiss) private var dismiss

    @ViewState private var reviewer: FollowUpProviderKind = .appleLocal
    @ViewState private var focus: PeerReviewFocus = .accuracyAndBlindSpots
    @ViewState private var customInstruction: String = ""
    @ViewState private var includeConversationAttachments: Bool = true
    @ViewState private var extraMacFiles: [URL] = []
    @ViewState private var isReviewing: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var showPeerCamera: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Get a Second Opinion from Another AI")
                    .font(.title3.bold())
                Text("Reviewing response from \(target.assistantNode.modelOrProvider) in \"\(target.chatTitle)\"")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Original Response Summary Box
            GroupBox("Response Being Reviewed") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let q = target.questionNode, !q.text.isEmpty {
                            Text("Prompt: \(q.text.prefix(240))\(q.text.count > 240 ? "…" : "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Divider()
                        }
                        Text(target.assistantNode.text.prefix(1_200) + (target.assistantNode.text.count > 1_200 ? "…" : ""))
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(4)
                }
                .frame(maxHeight: 135)
            }

            Form {
                Picker("Reviewer Service Provider", selection: $reviewer) {
                    ForEach(FollowUpProviderKind.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }

                Picker("Review Goal", selection: $focus) {
                    ForEach(PeerReviewFocus.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }

                Text(focus.plainSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Optional specific question for the reviewer…", text: $customInstruction, axis: .vertical)
                    .lineLimit(2...4)

                if !target.relatedAttachments.isEmpty {
                    Toggle("Include \(target.relatedAttachments.count) conversation attachment(s) (photos, PDFs, files)",
                           isOn: $includeConversationAttachments)
                }

                HStack(spacing: 8) {
                    Button {
                        let root = state.vault.backupRootURL
                        Task { @MainActor in
                            if let url = try? await MacScreenCaptureService.captureInteractively(
                                mode: .portionCrosshair,
                                hideAppWhileSelecting: true,
                                backupRoot: root
                            ) {
                                extraMacFiles.append(url)
                            }
                        }
                    } label: {
                        Label("Screen Portion", systemImage: "viewfinder.rectangular")
                    }
                    .controlSize(.small)

                    Button {
                        showPeerCamera = true
                    } label: {
                        Label("Camera…", systemImage: "camera")
                    }
                    .controlSize(.small)

                    Button("Attach File / PDF…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK {
                            extraMacFiles.append(contentsOf: panel.urls)
                        }
                    }
                    .controlSize(.small)

                    if !extraMacFiles.isEmpty {
                        Text("\(extraMacFiles.count) extra capture/file(s)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            if let err = errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("The review will be saved non-destructively in this conversation's version history.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button {
                    Task { await executePeerReview() }
                } label: {
                    if isReviewing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Run Second Opinion", systemImage: "checkmark.bubble.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isReviewing)
            }
        }
        .padding(20)
        .frame(width: 650, height: 560)
        .onAppear {
            reviewer = FollowUpService.suggestReviewerProvider(
                for: target.assistantNode.modelOrProvider,
                preferred: state.providerSettings.preferredProvider
            )
        }
        .sheet(isPresented: $showPeerCamera) {
            CameraCaptureSheet(backupRoot: state.vault.backupRootURL) { urls in
                extraMacFiles.append(contentsOf: urls)
            }
        }
    }

    private func executePeerReview() async {
        isReviewing = true
        errorMessage = nil
        defer { isReviewing = false }

        var prepared: [PreparedMultimodalAttachment] = []
        let snap = state.vault.fetchSession(id: target.chatId)?.latestSnapshotFolder

        if includeConversationAttachments {
            for att in target.relatedAttachments.prefix(6) {
                if let url = att.resolvedFileURL(backupRoot: state.vault.backupRootURL, snapshotFolder: snap),
                   let p = MultimodalAttachmentPreparer.prepareFile(at: url, mimeHint: att.mimeType, existingExtractedText: att.extractedText) {
                    prepared.append(p)
                }
            }
        }

        var extraRecords: [AttachmentRecord] = []
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for url in extraMacFiles {
            if let p = MultimodalAttachmentPreparer.prepareFile(at: url) {
                prepared.append(p)
                extraRecords.append(AttachmentRecord(
                    id: UUID().uuidString, chatId: target.chatId, chatTitle: target.chatTitle,
                    messageNodeId: "", role: "USER", timestampMs: nowMs,
                    zFileId: nil, sourceURL: nil, name: p.fileName,
                    kind: p.category == .image ? "image" : "file",
                    mimeType: p.mimeType, declaredSize: p.fileSize, actualSize: p.fileSize,
                    sha256: VaultStore.sha256File(at: url), localRelativePath: nil,
                    absoluteOverridePath: url.path, onlineState: .localOnly,
                    offlineState: .userLinked, extractedText: p.extractedText, lastError: nil
                ))
            }
        }

        do {
            let outcome = try await FollowUpService.reviewResponse(
                target: target,
                reviewer: reviewer,
                focus: focus,
                customQuestion: customInstruction,
                preparedFiles: prepared,
                settings: state.providerSettings
            )
            let userSummaryPrompt: String = {
                let base = "Second opinion request (\(focus.rawValue)) on \(target.assistantNode.modelOrProvider)'s reply"
                let custom = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
                return custom.isEmpty ? base + "." : "\(base): \(custom)"
            }()

            let saved = try state.vault.appendFollowUpExchange(
                chatId: target.chatId,
                fromParentNodeId: target.assistantNode.nodeId,
                userPrompt: userSummaryPrompt,
                assistantReply: outcome.replyText,
                providerBadge: outcome.providerBadge,
                origin: .peerReview,
                extraAttachments: extraRecords,
                provenance: outcome.provenance
            )
            state.inspectedRevision = nil
            state.reloadVaultMetadata()
            state.scrollToNodeId = saved.assistantNode.nodeId
            dismiss()
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                let reviewPrompt = """
                \(focus.promptInstruction)

                ### [R1] Response from \(target.assistantNode.modelOrProvider) in "\(target.chatTitle)"
                \(target.assistantNode.text)
                """
                state.pendingGeminiContinuation = PendingGeminiContinuation(
                    title: "Second opinion (\(focus.rawValue)) on \(target.assistantNode.modelOrProvider)",
                    formattedPromptForWeb: reviewPrompt,
                    targetChatId: target.chatId,
                    sourceRefs: [],
                    onAPIKeyReady: { }
                )
                dismiss()
                Task { @MainActor in state.activeSheet = .geminiHub(0) }
                return
            }
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Phone Companion (QR WebRTC) & Paid PSTN Phone Call Sheet

struct PhoneCompanionSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var config = PhonePairingConfig.generateDefault()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Talk to Your Vault From Your Phone")
                .font(.title3.bold())

            HStack(alignment: .top, spacing: 18) {
                // Free QR WebRTC Companion Card
                GroupBox("Free: Mobile Voice Companion (Wi-Fi / 5G)") {
                    VStack(spacing: 10) {
                        if let qr = QRCodeGenerator.makeQRImage(from: config.pairingURLString, size: 155) {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 155, height: 155)
                                .padding(8)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        }
                        Text("Scan with iPhone or Android Camera")
                            .font(.callout.weight(.semibold))
                        Text("End-to-end encrypted WebRTC directly to this Mac (\(state.providerSettings.preferredProvider.badgeName)). Zero per-minute cost.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Regenerate Pairing Key") {
                            config = PhonePairingConfig.generateDefault()
                        }
                        .controlSize(.small)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity)
                }

                // Paid PSTN Phone Call Bridge Card
                GroupBox("Phone Call Access (PSTN Dial-In / Call Me)") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Call your Mac Vault from CarPlay or any cellular line — zero chat data stored on the relay.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        LabeledContent("Security PIN (DTMF)") {
                            Text(config.callerPIN)
                                .font(.system(.body, design: .monospaced).bold())
                        }

                        TextField("Verified Caller Number (+1…)", text: $config.verifiedPhoneNumber)
                            .textFieldStyle(.roundedBorder)

                        Picker("Carrier Mode", selection: $config.carrierProvider) {
                            Text("Turnkey Plan (Stripe)").tag("Turnkey")
                            Text("Self-Hosted Telnyx").tag("Telnyx")
                            Text("Self-Hosted Twilio").tag("Twilio")
                        }

                        if config.carrierProvider != "Turnkey" {
                            TextField("Outbound WSS Bridge URL", text: $config.bridgeEndpointURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }

                        Toggle("Keep Mac reachable while on power", isOn: $config.keepMacAwakeOnPower)
                            .font(.caption)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()

            HStack {
                Text("Every phone or mobile voice turn is saved into that chat's version history on this Mac.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 420)
    }
}

// MARK: - Backup Integrity Verification Sheet & Helper Sheets

struct BackupVerificationSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var summary: SnapshotManifest.VerifySummary? = nil
    @ViewState private var isChecking = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Snapshot Integrity Verification")
                .font(.title3.bold())
            Text("Recomputes SHA-256 checksums for every file across all dated backups in Documents/Z.ai Backups.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if isChecking {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Verifying backup files…")
                }
                .padding(.vertical, 24)
            } else if let s = summary {
                Label(
                    s.filesBad == 0
                        ? "All \(s.filesOK) files across \(s.snapshotCount) backup\(s.snapshotCount == 1 ? "" : "s") verified intact."
                        : "Verified \(s.filesOK) files · \(s.filesBad) issue\(s.filesBad == 1 ? "" : "s") detected.",
                    systemImage: s.filesBad == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                )
                .font(.headline)
                .foregroundStyle(s.filesBad == 0 ? .green : .orange)

                if !s.problems.isEmpty {
                    List(s.problems, id: \.self) { p in
                        Text(p).font(.caption.monospaced())
                    }
                    .frame(height: 150)
                }
            }

            HStack {
                Button("Show Backups in Finder") {
                    NSWorkspace.shared.open(state.vault.backupRootURL)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            let root = state.vault.backupRootURL
            let res = await Task.detached { SnapshotManifest.verifyAll(root: root) }.value
            summary = res
            isChecking = false
        }
    }
}

struct CalmDosAndDontsSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let doTips = [
        "Sync first so every conversation and attachment is saved offline on this Mac.",
        "Check which email/account is active if your chat list looks empty.",
        "Use Calendar (Any Day) to jump straight to conversations from any past date.",
        "Use Compact Chat on long threads for faster, cleaner follow-ups."
    ]
    private let dontTips = [
        "Don't delete chats on chat.z.ai in a panic when the sidebar looks blank.",
        "Don't clear browser site data before syncing or signing in.",
        "Don't continue important work in a guest session — guest chats aren't saved to your account."
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Calm Advice When Your Chat List Looks Empty")
                .font(.title3.bold())
            Text("Your conversations are almost never deleted — usually only the website's sidebar list failed to load, or another account was active.")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox("Do") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(doTips, id: \.self) { tip in
                        Label(tip, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.primary)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("Avoid") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(dontTips, id: \.self) { tip in
                        Label(tip, systemImage: "xmark.circle.fill")
                            .foregroundStyle(.primary)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

struct NewFolderSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Folder")
                .font(.headline)
            TextField("Folder name (e.g. Client Projects, Tax 2026)", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { create() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func create() {
        state.vault.createFolder(name: name)
        state.reloadVaultMetadata()
        dismiss()
    }
}

// MARK: - macOS Settings Window (⌘,)

struct MacSettingsView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var zaiKey = LocalSecretVault.apiKey(for: .zaiAPI)
    @ViewState private var claudeKey = LocalSecretVault.apiKey(for: .anthropic)
    @ViewState private var openAIKey = LocalSecretVault.apiKey(for: .openAI)
    @ViewState private var geminiKey = LocalSecretVault.apiKey(for: .gemini)
    @ViewState private var customKey = LocalSecretVault.apiKey(for: .openAICompatible)
    @ViewState private var monthlyReminder = LaunchAgentReminder.isEnabled()

    var body: some View {
        TabView {
            Form {
                Section("Reading & Comfort") {
                    Picker("Text Size", selection: Binding(
                        get: { state.textScaleMultiplier },
                        set: { val in
                            state.textScaleMultiplier = val
                            UserDefaults.standard.set(val, forKey: "uiTextScale")
                        }
                    )) {
                        Text("Standard").tag(1.0)
                        Text("Large").tag(1.18)
                        Text("Largest").tag(1.35)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Backups & Reminders") {
                    LabeledContent("Backup Folder") {
                        HStack {
                            Text(state.vault.backupRootURL.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Button("Reveal") {
                                NSWorkspace.shared.open(state.vault.backupRootURL)
                            }
                            .controlSize(.small)
                        }
                    }

                    Toggle("Monthly backup reminder (1st of month, 9:00 PM)", isOn: $monthlyReminder)
                        .onChange(of: monthlyReminder) { _, enabled in
                            LaunchAgentReminder.setEnabled(enabled)
                        }
                }

                Section("Search Domain & ZCode Auto-Indexing") {
                    Toggle("Auto-index local ~/.zcode projects, tasks & attachments in Search", isOn: $state.autoIndexLocalZCode)
                    Text("Safely snapshots ~/.zcode on app launch and Smart Clip Refresh (even while ZCode is open) so all ZCode projects, To-Do checklists, tool outputs, and attached files appear in keyword & semantic search. Strictly excludes credentials, certs, and .env secrets.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Sync Local ZCode into Search Now") {
                            state.syncLocalZCodeForSearch(force: true)
                        }
                        .controlSize(.small)
                        if state.zcodeHasUnindexedChanges {
                            Text("Unindexed local ZCode changes detected")
                                .font(.caption2)
                                .foregroundStyle(.teal)
                        }
                    }

                    Toggle("Show chat session titles in new Clips", isOn: Binding(
                        get: { (UserDefaults.standard.object(forKey: "clipDefaultShowChatTitles") as? Bool) ?? true },
                        set: { UserDefaults.standard.set($0, forKey: "clipDefaultShowChatTitles") }
                    ))
                    Toggle("Show ZCode project titles in new Clips", isOn: Binding(
                        get: { (UserDefaults.standard.object(forKey: "clipDefaultShowZCodeProjectNames") as? Bool) ?? true },
                        set: { UserDefaults.standard.set($0, forKey: "clipDefaultShowZCodeProjectNames") }
                    ))
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("Built-In & Local AI (100% Offline, No API Key Needed)") {
                    LabeledContent("Apple On-Device AI") {
                        Text(FollowUpService.isAppleOnDeviceAIAvailable ? "Available ✓" : "Enable Apple Intelligence in macOS Settings")
                            .foregroundStyle(FollowUpService.isAppleOnDeviceAIAvailable ? .green : .secondary)
                    }
                    TextField("Ollama / LM Studio URL", text: $state.providerSettings.ollamaBaseURL)
                    TextField("Local Model Name", text: $state.providerSettings.ollamaModel)
                }

                Section("Cloud AI Providers (Encrypted Locally via CryptoKit)") {
                    SecureField("Z.ai GLM API Key", text: $zaiKey)
                    TextField("Z.ai Model", text: $state.providerSettings.zaiModel)

                    SecureField("Anthropic (Claude) API Key", text: $claudeKey)
                    TextField("Claude Model", text: $state.providerSettings.anthropicModel)

                    SecureField("OpenAI API Key", text: $openAIKey)
                    TextField("OpenAI Model", text: $state.providerSettings.openAIModel)

                    SecureField("Google Gemini API Key", text: $geminiKey)
                    TextField("Gemini Model", text: $state.providerSettings.geminiModel)
                    HStack(spacing: 8) {
                        Button("2-Click Free AI Studio Key / Signed-In Web…") {
                            state.activeSheet = .geminiHub(0)
                        }
                        .controlSize(.small)

                        Button("Sync All Gemini Chats…") {
                            state.activeSheet = .geminiHub(2)
                        }
                        .controlSize(.small)
                    }

                    TextField("Custom Compatible Base URL", text: $state.providerSettings.customBaseURL)
                    TextField("Custom Model", text: $state.providerSettings.customModel)
                    SecureField("Custom API Key", text: $customKey)

                    Button("Save Provider Settings") {
                        LocalSecretVault.saveAPIKey(zaiKey, for: .zaiAPI)
                        LocalSecretVault.saveAPIKey(claudeKey, for: .anthropic)
                        LocalSecretVault.saveAPIKey(openAIKey, for: .openAI)
                        LocalSecretVault.saveAPIKey(geminiKey, for: .gemini)
                        LocalSecretVault.saveAPIKey(customKey, for: .openAICompatible)
                        LocalSecretVault.saveProviderSettings(state.providerSettings)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("AI & Follow-Ups", systemImage: "sparkles") }
        }
        .frame(width: 560, height: 470)
    }
}

// MARK: - Native macOS LaunchAgent Reminder (Replaces Deprecated `crontab` Bug!)

enum LaunchAgentReminder {
    private static let label = "org.dpark.zai-chat-recovery.reminder"
    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        let fm = FileManager.default
        if !enabled {
            let unload = Process()
            unload.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            unload.arguments = ["unload", plistURL.path]
            try? unload.run()
            unload.waitUntilExit()
            try? fm.removeItem(at: plistURL)
            return
        }

        try? fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let appPath = MacFullDiskAccessHelper.isInstalledInApplications
            ? MacFullDiskAccessHelper.currentBundleURL.path
            : "/Applications/ZaiChatRecovery.app"

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", appPath, "--args", "--backup-reminder"],
            "StartCalendarInterval": [
                "Day": 1,
                "Hour": 21,
                "Minute": 0
            ]
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? data.write(to: plistURL, options: .atomic)
            let load = Process()
            load.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            load.arguments = ["load", plistURL.path]
            try? load.run()
            load.waitUntilExit()
        }
    }
}
