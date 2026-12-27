// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Native macOS 26+ SwiftUI workspace following Apple Human Interface Guidelines:
// 3-pane NavigationSplitView, unified toolbar, Calendar Time Travel ("On This Day"
// & "Vault State As Of Day"), Hybrid Search, selectable transcripts with
// monospace code blocks, Quick Look, < 2 of 3 > branch switcher, visual revision
// diffs, and unified Multi-AI Follow-Up + Live Voice composer.

import AppKit
import AVFoundation
import ImageIO
import Observation
import QuickLook
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar Navigation Item

enum SidebarDestination: Hashable {
    case allChats
    case pinned
    case withFiles
    case needsRepair
    case offlineOnly
    case allAttachmentsLibrary
    case savedClip(String)
    case geminiChats
    case zcodeAll
    case zcodeProject(String)
    case account(String)
    case folder(String)
}

enum InspectorPaneTab: String, CaseIterable, Identifiable {
    case files = "Files"
    case history = "History"
    case info = "Info"
    var id: String { rawValue }
}

enum ActiveModalSheet: Identifiable {
    case signIn
    case compact([ChatSessionSummary])
    case cherryPickWorkbench
    case saveClipFromHits([SearchHit], String, SearchFilter)
    case saveClipFromBasket
    case expandedSearchResults
    case peerReview(PeerReviewTarget)
    case screenStudio(CaptureDestination)
    case cameraStudio(CaptureDestination)
    case phoneCompanion
    case backupVerification
    case tipsHelp
    case newFolder
    case geminiHub(Int)
    case zcodeHub(Int)
    case concierge

    var id: String {
        switch self {
        case .signIn: return "signIn"
        case .compact(let s): return "compact-\(s.map(\.id).joined())"
        case .cherryPickWorkbench: return "cherryPickWorkbench"
        case .saveClipFromHits(_, let q, _): return "saveClipFromHits-\(q)"
        case .saveClipFromBasket: return "saveClipFromBasket"
        case .expandedSearchResults: return "expandedSearchResults"
        case .peerReview(let t): return "peerReview-\(t.id)"
        case .screenStudio(let d): return "screenStudio-\(d == .activeQueryComposer ? "q" : "b")"
        case .cameraStudio(let d): return "cameraStudio-\(d == .activeQueryComposer ? "q" : "b")"
        case .phoneCompanion: return "phone"
        case .backupVerification: return "verify"
        case .tipsHelp: return "tips"
        case .newFolder: return "newFolder"
        case .geminiHub(let tab): return "geminiHub-\(tab)"
        case .zcodeHub(let tab): return "zcodeHub-\(tab)"
        case .concierge: return "concierge"
        }
    }
}

// MARK: - Async Off-Thread Thumbnail Cache (Prevents UI Stalls on Media-Heavy Chats)

actor AsyncThumbnailCache {
    static let shared = AsyncThumbnailCache()
    private var memory: [String: NSImage] = [:]

    func thumbnail(for url: URL, maxPixelSize: Int = 720) -> NSImage? {
        let key = "\(url.path)|\(maxPixelSize)"
        if let cached = memory[key] { return cached }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if memory.count > 250 { memory.removeAll(keepingCapacity: true) }
        memory[key] = img
        return img
    }
}

// MARK: - Observable App State

@MainActor
@Observable
final class WorkspaceAppState {
    let vault: VaultStore
    let syncEngine: ZaiSyncEngine
    let voice = MacVoiceSessionController()

    // Navigation & Filtering
    var sidebarSelection: SidebarDestination? = .allChats
    var selectedSessionIds: Set<String> = []
    var activeSessionId: String? = nil
    var searchQuery: String = ""
    var searchResults: [SearchResultItem] = []
    var searchFilter: SearchFilter = SearchFilter()
    var searchHits: [SearchHit] = []
    var selectedSearchHitIds: Set<String> = []
    var searchResultsShowFoundItems: Bool = true
    var includeTurnAttachmentsOnClip: Bool = true
    var isSearchListExpanded: Bool = UserDefaults.standard.bool(forKey: "isSearchListExpanded") {
        didSet { UserDefaults.standard.set(isSearchListExpanded, forKey: "isSearchListExpanded") }
    }
    var showFullTitlesInSearchList: Bool = UserDefaults.standard.bool(forKey: "showFullTitlesInSearchList") {
        didSet { UserDefaults.standard.set(showFullTitlesInSearchList, forKey: "showFullTitlesInSearchList") }
    }
    var dividerFitRequest: SmartDividerFitRequest? = nil

    func requestFitMainColumns(_ target: SmartSplitColumnTarget = .allMainColumns) {
        dividerFitRequest = SmartDividerFitRequest(target: target)
    }

    var idealSidebarWidth: CGFloat {
        SmartColumnWidthEstimator.idealSidebarWidth(
            projectNames: zcodeProjects.map(\.name),
            clipTitles: savedClips.map(\.title),
            accountNames: accounts,
            folderNames: folders,
            scale: textScaleMultiplier
        )
    }

    var idealMiddleColumnWidth: CGFloat {
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return SmartColumnWidthEstimator.idealMiddleColumnWidth(
            sessionTitles: displayedSessions.map(\.title),
            hitTitles: searchHits.map(\.chatTitle),
            showingHits: isSearching && searchResultsShowFoundItems,
            scale: textScaleMultiplier
        )
    }

    var idealInspectorWidth: CGFloat {
        SmartColumnWidthEstimator.idealInspectorWidth(
            attachmentNames: currentAttachments.map(\.name),
            scale: textScaleMultiplier
        )
    }

    // Saved Clips & O(1) Clipped-Title Lookup Maps (zero SQLite work during search scrolling)
    var savedClips: [SavedClip] = []
    var savedClipsByDedupKey: [String: [SavedClip]] = [:]
    var savedClipsByChatId: [String: [SavedClip]] = [:]
    var activeWorkbenchClipId: String? = nil

    // Calendar Time Travel
    var timeTravelDate: Date? = nil
    var timeTravelMode: TimeTravelMode = .onThisDay
    var showCalendarPopover: Bool = false

    // Active Conversation & Versioning State
    var allSessions: [ChatSessionSummary] = []
    var sessionById: [String: ChatSessionSummary] = [:]
    var zcodeProjects: [ZCodeProjectSummary] = []
    var activeDaySet: Set<DateComponents> = []
    var accounts: [String] = []
    var folders: [String] = []
    var currentMessages: [MessageNode] = []
    var currentNodeDAG: [String: MessageNode] = [:]
    var currentRevisions: [ChatRevision] = []
    var currentAttachments: [AttachmentRecord] = []
    var inspectedRevision: ChatRevision? = nil
    var showChangeDiffs: Bool = true
    var scrollToNodeId: String? = nil
    var branchFromNode: MessageNode? = nil
    var isSearchingInFlight: Bool = false

    var activeSession: ChatSessionSummary? {
        activeSessionId.flatMap { sessionById[$0] }
    }

    // In-Chat Keyword & Semantic Search + Auto-Search Jump Target (from Clips / Search / Provenance)
    var pendingJumpTarget: ChatJumpTarget? = nil
    var showInChatSearchBar: Bool = false
    var inChatSearchQuery: String = ""
    var inChatSearchMode: SearchMatchMode = .hybrid
    var inChatSearchSpeaker: SearchSpeakerFilter = .all
    var inChatMatches: [InChatMatch] = []
    var activeInChatMatchIndex: Int = 0
    var focusedJumpNodeId: String? = nil
    var focusedJumpOriginLabel: String? = nil
    var focusedJumpAttachmentId: String? = nil

    // Gemini Continuation & In-App Concierge State
    var pendingGeminiContinuation: PendingGeminiContinuation? = nil
    var conciergeDriveEnabled: Bool = UserDefaults.standard.bool(forKey: "conciergeDriveEnabled") {
        didSet { UserDefaults.standard.set(conciergeDriveEnabled, forKey: "conciergeDriveEnabled") }
    }
    var autoIndexLocalZCode: Bool = (UserDefaults.standard.object(forKey: "autoIndexLocalZCode") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoIndexLocalZCode, forKey: "autoIndexLocalZCode") }
    }
    var zcodeHasUnindexedChanges: Bool = false
    var conciergeTurns: [ConciergeTurn] = []
    var conciergeUndoStack: [ConciergeUndoSnapshot] = []
    var lastConciergeBanner: String? = nil

    // Inspector & Sheets
    var showInspector: Bool = true
    var inspectorTab: InspectorPaneTab = .files
    var activeSheet: ActiveModalSheet? = nil
    var quickLookURL: URL? = nil

    // Sync & Auth State
    var sessionToken: String? = nil
    var activeAccountEmail: String? = nil
    var blockedBrowsers: [String] = []
    var discoveredEmails: [String] = []
    var isSyncing: Bool = false
    var syncStatusText: String = ""
    var syncProgressFraction: Double = 0
    private var syncTask: Task<Void, Never>? = nil
    private var searchTask: Task<Void, Never>? = nil
    private var pendingPostSignInAction: (() async -> Void)? = nil

    // Follow-Up Composer & Cherry-Pick Basket
    var cherryPickBasket: [CherryPickItem] = []
    var followUpDraft: String = ""
    var isAskingFollowUp: Bool = false
    var followUpError: String? = nil
    var attachedFollowUpFiles: [URL] = []
    var providerSettings: ProviderSettings = LocalSecretVault.loadProviderSettings()
    var textScaleMultiplier: Double = UserDefaults.standard.double(forKey: "uiTextScale") == 0
        ? 1.0 : UserDefaults.standard.double(forKey: "uiTextScale")

    init(vault: VaultStore) {
        self.vault = vault
        self.syncEngine = ZaiSyncEngine(vault: vault)
        reloadVaultMetadata()
    }

    func startupImportAndCheck(resumeSafariScan: Bool) {
        let shouldAutoIndexZCode = autoIndexLocalZCode
        Task.detached(priority: .userInitiated) { [vault] in
            let imported = vault.importExistingBackupsIfNeeded { statusLine in
                Task { @MainActor in
                    self.syncStatusText = statusLine
                }
            }
            let zcodeTasksIndexed: Int = {
                if shouldAutoIndexZCode {
                    return ZCodeVaultManager.syncLocalStoreIfChanged(into: vault)?.importedTasks ?? 0
                } else {
                    _ = vault.reindexZCodeSessionsIfNeeded()
                    return 0
                }
            }()
            await MainActor.run {
                if imported > 0 {
                    self.syncStatusText = "Imported \(imported) saved conversation\(imported == 1 ? "" : "s") from your Mac backups."
                } else if zcodeTasksIndexed > 0 {
                    self.syncStatusText = "Indexed \(zcodeTasksIndexed) ZCode task\(zcodeTasksIndexed == 1 ? "" : "s") & attachments for Search and Clips."
                }
                if imported > 0 || zcodeTasksIndexed > 0 || self.allSessions.isEmpty {
                    self.reloadVaultMetadata()
                } else {
                    self.zcodeHasUnindexedChanges = ZCodeVaultManager.hasUnindexedLocalChanges(for: self.vault)
                }
                if resumeSafariScan {
                    self.startCheckAndSync()
                }
            }
        }
    }

    func syncLocalZCodeForSearch(force: Bool = false) {
        let vaultRef = vault
        syncStatusText = "Indexing local ~/.zcode projects, tasks & attachments…"
        Task.detached(priority: .userInitiated) {
            let res = ZCodeVaultManager.syncLocalStoreIfChanged(into: vaultRef, force: force)
            await MainActor.run {
                self.reloadVaultMetadata()
                if let res {
                    self.syncStatusText = "Indexed \(res.importedProjects) ZCode project\(res.importedProjects == 1 ? "" : "s"), \(res.importedTasks) task\(res.importedTasks == 1 ? "" : "s") & \(res.importedAttachments) attachment\(res.importedAttachments == 1 ? "" : "s")."
                } else {
                    self.syncStatusText = "Local ZCode projects & attachments are already up to date in Search."
                }
                if !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.performHybridSearch(immediate: true)
                }
            }
        }
    }

    func reloadVaultMetadata() {
        allSessions = vault.fetchAllSessions()
        sessionById = Dictionary(uniqueKeysWithValues: allSessions.map { ($0.id, $0) })
        zcodeProjects = vault.fetchZCodeProjects()
        zcodeHasUnindexedChanges = ZCodeVaultManager.hasUnindexedLocalChanges(for: vault)
        savedClips = vault.fetchAllClips()
        rebuildSavedClipLookupIndex()
        activeDaySet = vault.activeDays()
        accounts = vault.fetchAccounts()
        folders = vault.fetchFolders()
        if activeSessionId == nil, let first = displayedSessions.first {
            selectSession(first.id)
        } else if let active = activeSessionId {
            reloadActiveConversation(chatId: active)
        }
    }

    func reloadSavedClips() {
        savedClips = vault.fetchAllClips()
        rebuildSavedClipLookupIndex()
    }

    /// Precomputes O(1) maps from item `dedupKey` and `chatId` to all `SavedClip`s containing them,
    /// so every search result row can show its Saved Clip titles with zero SQLite queries while scrolling.
    func rebuildSavedClipLookupIndex() {
        var byKey: [String: [SavedClip]] = [:]
        var byChat: [String: [SavedClip]] = [:]
        var seenKeyClip = Set<String>()
        var seenChatClip = Set<String>()

        let sortedClips = savedClips.sorted { $0.updatedAtMs > $1.updatedAtMs }
        for clip in sortedClips {
            for item in clip.items {
                let dKey = item.dedupKey
                if seenKeyClip.insert("\(dKey)|\(clip.id)").inserted {
                    byKey[dKey, default: []].append(clip)
                }
                if let sha = item.attachmentSha256, !sha.isEmpty {
                    let sKey = "sha|\(sha)"
                    if seenKeyClip.insert("\(sKey)|\(clip.id)").inserted {
                        byKey[sKey, default: []].append(clip)
                    }
                }
                if let cid = item.chatId, !cid.isEmpty {
                    if seenChatClip.insert("\(cid)|\(clip.id)").inserted {
                        byChat[cid, default: []].append(clip)
                    }
                }
            }
        }
        savedClipsByDedupKey = byKey
        savedClipsByChatId = byChat
    }

    /// Returns all Saved Clips that already contain this exact search hit (or chat for title hits), newest first.
    func clipsContaining(hit: SearchHit) -> [SavedClip] {
        var keys: [String] = []
        if let att = hit.matchedAttachment {
            keys.append("att|\(att.id)")
            if let sha = att.sha256, !sha.isEmpty {
                keys.append("sha|\(sha)")
            }
        } else if hit.isZCodeMetaHit {
            keys.append("node|\(hit.chatId)|zcode_meta")
        } else if let nid = hit.nodeId, !nid.isEmpty {
            keys.append("node|\(hit.chatId)|\(nid)")
        } else {
            return savedClipsByChatId[hit.chatId] ?? []
        }

        var out: [SavedClip] = []
        var seen = Set<String>()
        for k in keys {
            for clip in (savedClipsByDedupKey[k] ?? []) {
                if seen.insert(clip.id).inserted {
                    out.append(clip)
                }
            }
        }
        return out
    }

    /// Returns all Saved Clips containing at least one excerpt or attachment from `chatId`.
    func clipsContaining(chatId: String) -> [SavedClip] {
        savedClipsByChatId[chatId] ?? []
    }

    func selectSession(_ chatId: String?, jumpToNode: String? = nil, revision: ChatRevision? = nil) {
        let switchedChat = (activeSessionId != chatId)
        activeSessionId = chatId
        if let chatId {
            selectedSessionIds = [chatId]
            inspectedRevision = revision
            branchFromNode = nil
            reloadActiveConversation(chatId: chatId, overrideRevision: revision)
            if switchedChat {
                focusedJumpNodeId = jumpToNode
                focusedJumpOriginLabel = nil
                focusedJumpAttachmentId = nil
                if showInChatSearchBar && !inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    performInChatSearch(preferringNodeId: jumpToNode)
                } else {
                    inChatMatches = []
                    activeInChatMatchIndex = 0
                }
            }
            if let jumpToNode {
                scrollToNodeId = jumpToNode
            }
        } else {
            currentMessages = []
            currentNodeDAG = [:]
            currentRevisions = []
            currentAttachments = []
            inspectedRevision = nil
            inChatMatches = []
            focusedJumpNodeId = nil
        }
    }

    // MARK: In-Chat Keyword/Semantic Search & Mount-Safe Auto-Search Jump

    func openInChatSearch(prefill: String? = nil, mode: SearchMatchMode? = nil) {
        showInChatSearchBar = true
        if let mode { inChatSearchMode = mode }
        if let prefill {
            inChatSearchQuery = prefill
        }
        performInChatSearch()
    }

    func performInChatSearch(preferringNodeId: String? = nil) {
        let q = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            inChatMatches = []
            activeInChatMatchIndex = 0
            return
        }
        let matches = InChatSearchEngine.search(
            in: currentMessages,
            query: q,
            mode: inChatSearchMode,
            speaker: inChatSearchSpeaker
        )
        inChatMatches = matches
        if matches.isEmpty {
            activeInChatMatchIndex = 0
            return
        }
        if let pref = preferringNodeId,
           let idx = matches.firstIndex(where: { $0.nodeId == pref }) {
            activeInChatMatchIndex = idx
        } else if activeInChatMatchIndex >= matches.count {
            activeInChatMatchIndex = 0
        }
        let active = matches[activeInChatMatchIndex]
        focusedJumpNodeId = active.nodeId
        if let attId = active.matchedAttachmentId {
            focusedJumpAttachmentId = attId
        }
        scrollToNodeId = active.nodeId
    }

    func stepInChatMatch(delta: Int) {
        guard !inChatMatches.isEmpty else { return }
        let count = inChatMatches.count
        activeInChatMatchIndex = (activeInChatMatchIndex + delta % count + count) % count
        let target = inChatMatches[activeInChatMatchIndex]
        focusedJumpNodeId = target.nodeId
        focusedJumpAttachmentId = target.matchedAttachmentId
        if let activeChat = activeSessionId {
            pendingJumpTarget = ChatJumpTarget(
                chatId: activeChat,
                nodeId: target.nodeId,
                autoSearchPhrase: inChatSearchQuery,
                matchMode: inChatSearchMode,
                highlightAttachmentId: target.matchedAttachmentId,
                originLabel: focusedJumpOriginLabel
            )
        }
        scrollToNodeId = target.nodeId
    }

    func clearInChatSearch() {
        showInChatSearchBar = false
        inChatSearchQuery = ""
        inChatMatches = []
        activeInChatMatchIndex = 0
        focusedJumpNodeId = nil
        focusedJumpOriginLabel = nil
        focusedJumpAttachmentId = nil
    }

    /// Navigates from any Clip item, Search hit, or Provenance chip directly to the original chat,
    /// auto-opening Find-in-Chat with the matched phrase, scrolling reliably on mount, and highlighting inline.
    func jumpToChat(
        chatId: String,
        nodeId: String?,
        autoSearchPhrase: String?,
        matchMode: SearchMatchMode = .hybrid,
        highlightAttachmentId: String? = nil,
        originLabel: String? = nil
    ) {
        if case .savedClip = sidebarSelection {
            sidebarSelection = .allChats
        } else if sidebarSelection == .allAttachmentsLibrary {
            sidebarSelection = .allChats
        }

        // Load conversation first so `currentMessages` is populated before running in-chat search
        activeSessionId = chatId
        selectedSessionIds = [chatId]
        inspectedRevision = nil
        branchFromNode = nil
        reloadActiveConversation(chatId: chatId)

        let cleanPhrase = autoSearchPhrase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        focusedJumpNodeId = nodeId
        focusedJumpOriginLabel = originLabel
        focusedJumpAttachmentId = highlightAttachmentId

        if !cleanPhrase.isEmpty {
            showInChatSearchBar = true
            inChatSearchQuery = cleanPhrase
            inChatSearchMode = matchMode
            inChatSearchSpeaker = .all
            performInChatSearch(preferringNodeId: nodeId)
        } else {
            inChatMatches = []
            activeInChatMatchIndex = 0
        }

        let resolvedNodeId = nodeId
            ?? (inChatMatches.indices.contains(activeInChatMatchIndex) ? inChatMatches[activeInChatMatchIndex].nodeId : nil)
        focusedJumpNodeId = resolvedNodeId
        scrollToNodeId = resolvedNodeId
        pendingJumpTarget = ChatJumpTarget(
            chatId: chatId,
            nodeId: resolvedNodeId,
            autoSearchPhrase: cleanPhrase.isEmpty ? nil : cleanPhrase,
            matchMode: matchMode,
            highlightAttachmentId: highlightAttachmentId,
            originLabel: originLabel
        )
    }

    func reloadActiveConversation(chatId: String, overrideRevision: ChatRevision? = nil) {
        if sessionById[chatId] == nil, let fetched = vault.fetchSession(id: chatId) {
            sessionById[chatId] = fetched
        }
        currentRevisions = vault.fetchRevisions(chatId: chatId)
        let revToLoad = overrideRevision ?? inspectedRevision
        let thread = vault.fetchConversationThread(chatId: chatId, revision: revToLoad)
        currentMessages = thread.messages
        currentNodeDAG = thread.allNodes
        currentAttachments = vault.fetchAttachments(chatId: chatId)
    }

    // MARK: Filtered & Time-Traveled Session List

    var displayedSessions: [ChatSessionSummary] {
        var base: [ChatSessionSummary]
        var timeJumpMap: [String: (String?, ChatRevision?)] = [:]

        if let day = timeTravelDate {
            let hits = vault.timeTravelSessions(on: day, mode: timeTravelMode)
            base = hits.map(\.session)
            for h in hits {
                timeJumpMap[h.session.id] = (h.jumpToNodeId, h.revisionAtDay)
            }
        } else {
            base = allSessions
        }

        // Apply sidebar destination filter
        switch sidebarSelection ?? .allChats {
        case .allChats, .allAttachmentsLibrary, .savedClip:
            break
        case .pinned:
            base = base.filter(\.isPinned)
        case .withFiles:
            base = base.filter { ($0.savedAttachmentCount + $0.missingAttachmentCount) > 0 }
        case .needsRepair:
            base = base.filter { $0.missingAttachmentCount > 0 || $0.isReplyless }
        case .offlineOnly:
            base = base.filter { $0.onlineState == .offlineOnly }
        case .geminiChats:
            base = base.filter { $0.sourceKind == .gemini }
        case .zcodeAll:
            base = base.filter { $0.sourceKind == .zcode }
        case .zcodeProject(let pid):
            base = base.filter { $0.sourceKind == .zcode && $0.projectId == pid }
        case .account(let email):
            base = base.filter { $0.accountEmail == email }
        case .folder(let folder):
            base = base.filter { $0.folderName == folder }
        }

        // Apply hybrid search ranking if query is non-empty
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let byId = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
            return searchResults.compactMap { byId[$0.chatId] }
        }

        return base
    }

    func performHybridSearch(immediate: Bool = false) {
        searchTask?.cancel()
        searchTask = nil

        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            isSearchingInFlight = false
            searchResults = []
            searchHits = []
            selectedSearchHitIds.removeAll()
            return
        }
        let vaultRef = vault
        let activeFilter = searchFilter
        isSearchingInFlight = true
        searchTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return }
            }
            let (hits, results) = await Task.detached(priority: .userInitiated) { () -> ([SearchHit], [SearchResultItem]) in
                let foundHits = vaultRef.searchHits(query: q, filter: activeFilter)
                let summarized = VaultStore.summarizeSearchResults(from: foundHits)
                return (foundHits, summarized)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q,
               self.searchFilter == activeFilter {
                self.searchHits = hits
                self.searchResults = results
                let validIds = Set(hits.map(\.id))
                self.selectedSearchHitIds = self.selectedSearchHitIds.intersection(validIds)
                self.isSearchingInFlight = false
            }
        }
    }

    // MARK: Sync, Sign-In & Targeted Attachment Repair

    func startCheckAndSync(forceFull: Bool = false) {
        guard !isSyncing else { return }
        if let token = sessionToken, let email = activeAccountEmail {
            runSyncWithToken(token: token, email: email, forceFull: forceFull)
            return
        }

        isSyncing = true
        syncStatusText = "Checking saved browser sign-ins…"
        syncProgressFraction = 0

        syncTask = Task { [self] in
            let scan = await Task.detached { LocalTokenScanner.scanAllBrowsers() }.value
            self.blockedBrowsers = scan.blockedBrowsers
            self.discoveredEmails = Array(Set(scan.candidates.map(\.email).filter { !$0.hasPrefix("guest-") })).sorted()

            let client = ZaiAPIClient()
            var validToken: String? = nil
            var validEmail: String? = nil

            for candidate in scan.candidates.prefix(8) where !candidate.email.hasPrefix("guest-") {
                if Task.isCancelled { break }
                self.syncStatusText = "Checking \(candidate.email)…"
                let check = await client.validateToken(candidate.token)
                if check.valid {
                    validToken = candidate.token
                    validEmail = check.email ?? candidate.email
                    break
                }
            }

            if let tok = validToken, let email = validEmail {
                self.sessionToken = tok
                self.activeAccountEmail = email
                self.isSyncing = false
                self.runSyncWithToken(token: tok, email: email, forceFull: forceFull)
            } else {
                self.isSyncing = false
                self.syncStatusText = scan.blockedBrowsers.isEmpty
                    ? "Sign in once to sync your conversations."
                    : "macOS kept \(scan.blockedBrowsers.joined(separator: ", ")) private — sign in or allow access."
                self.pendingPostSignInAction = { [weak weakSelf = self] in
                    guard let weakSelf, let tok = weakSelf.sessionToken, let email = weakSelf.activeAccountEmail else { return }
                    weakSelf.runSyncWithToken(token: tok, email: email, forceFull: forceFull)
                }
                self.activeSheet = .signIn
            }
        }
    }

    func acceptManualToken(_ rawToken: String) async -> (ok: Bool, errorMessage: String?) {
        let clean = BrowserAuth.cleanedToken(rawToken)
        let check = await ZaiAPIClient().validateToken(clean)
        guard check.valid, let email = check.email else {
            return (false, check.error ?? "chat.z.ai did not accept that sign-in.")
        }
        sessionToken = clean
        activeAccountEmail = email
        activeSheet = nil
        if let pending = pendingPostSignInAction {
            pendingPostSignInAction = nil
            await pending()
        } else {
            runSyncWithToken(token: clean, email: email, forceFull: false)
        }
        return (true, nil)
    }

    private func runSyncWithToken(token: String, email: String, forceFull: Bool) {
        guard !isSyncing else { return }
        isSyncing = true
        syncProgressFraction = 0.02
        syncStatusText = "Connecting to chat.z.ai as \(email)…"

        let engine = syncEngine
        syncTask = Task {
            do {
                let outcome = try await engine.syncAccount(
                    token: token,
                    accountEmail: email,
                    forceFullRefresh: forceFull
                ) { current, total, line in
                    Task { @MainActor in
                        self.syncProgressFraction = total > 0 ? Double(current) / Double(total) : 0
                        self.syncStatusText = line
                    }
                }
                self.reloadVaultMetadata()
                let healedNote = outcome.autoHealedAttachments > 0 ? " · \(outcome.autoHealedAttachments) healed" : ""
                self.syncStatusText = "Synced \(outcome.totalRemoteChats) chats (\(outcome.syncedUpdatedChats) updated, \(outcome.skippedUnchangedChats) unchanged\(healedNote))"
            } catch is CancellationError {
                self.syncStatusText = "Sync cancelled — saved conversations remain intact."
            } catch {
                self.syncStatusText = "Sync paused: \(error.localizedDescription)"
            }
            self.isSyncing = false
        }
    }

    func cancelSync() {
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
    }

    func retryAttachment(_ att: AttachmentRecord) {
        guard let token = sessionToken else {
            pendingPostSignInAction = { [weak self] in
                self?.retryAttachment(att)
            }
            activeSheet = .signIn
            return
        }
        syncStatusText = "Retrying \(att.name)…"
        let engine = syncEngine
        Task {
            do {
                _ = try await engine.retrySingleAttachment(att, token: token)
                self.reloadVaultMetadata()
                self.syncStatusText = "Saved \(att.name) on this Mac."
            } catch {
                self.reloadVaultMetadata()
                self.syncStatusText = error.localizedDescription
            }
        }
    }

    func linkLocalFileForAttachment(_ att: AttachmentRecord) {
        let panel = NSOpenPanel()
        panel.title = "Locate \"\(att.name)\" on This Mac"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: picked.path)[.size] as? Int64) ?? att.declaredSize
        let sha = VaultStore.sha256File(at: picked)
        let extracted = AttachmentTextExtractor.extractText(from: picked, category: att.category)
        vault.updateAttachmentState(
            attachmentId: att.id,
            absOverridePath: picked.path,
            actualSize: size,
            sha256: sha,
            offlineState: .userLinked,
            extractedText: extracted,
            lastError: .some(nil)
        )
        reloadVaultMetadata()
        syncStatusText = "Linked local copy for \(att.name)."
    }

    // MARK: Screen & Multi-Camera Capture Routing

    @discardableResult
    func startNewLocalSession(title: String = "New Visual Query") -> String? {
        guard let newId = try? vault.createEmptyLocalSession(title: title) else { return nil }
        sidebarSelection = .allChats
        timeTravelDate = nil
        searchQuery = ""
        reloadVaultMetadata()
        selectSession(newId)
        return newId
    }

    func ensureActiveSessionForQuery() {
        if let active = activeSessionId, vault.fetchSession(id: active) != nil {
            return
        }
        if let first = displayedSessions.first ?? allSessions.first {
            selectSession(first.id)
        } else {
            _ = startNewLocalSession(title: "New Visual Query")
        }
    }

    func attachCapturedMedia(_ urls: [URL], to destination: CaptureDestination = .activeQueryComposer) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }
        switch destination {
        case .activeQueryComposer:
            ensureActiveSessionForQuery()
            for url in valid where !attachedFollowUpFiles.contains(url) {
                attachedFollowUpFiles.append(url)
            }
            syncStatusText = valid.count == 1
                ? "Attached \(valid[0].lastPathComponent) to your query."
                : "Attached \(valid.count) captures to your query."
        case .cherryPickBasket:
            addLocalFilesToBasket(valid)
            syncStatusText = valid.count == 1
                ? "Added \(valid[0].lastPathComponent) to Cherry-Pick Basket."
                : "Added \(valid.count) captures to Cherry-Pick Basket."
        }
    }

    func captureScreenPortionForQuery(
        mode: ScreenInteractiveMode = .portionCrosshair,
        destination: CaptureDestination = .activeQueryComposer
    ) {
        let root = vault.backupRootURL
        Task { @MainActor in
            do {
                if let url = try await MacScreenCaptureService.captureInteractively(
                    mode: mode,
                    hideAppWhileSelecting: true,
                    backupRoot: root
                ) {
                    attachCapturedMedia([url], to: destination)
                }
            } catch {
                followUpError = error.localizedDescription
            }
        }
    }

    func captureFullDisplayForQuery(
        _ display: ConnectedMacDisplay,
        destination: CaptureDestination = .activeQueryComposer
    ) {
        let root = vault.backupRootURL
        Task { @MainActor in
            do {
                if let url = try await MacScreenCaptureService.captureFullDisplay(
                    display,
                    excludeOwnApp: true,
                    backupRoot: root
                ) {
                    attachCapturedMedia([url], to: destination)
                }
            } catch {
                followUpError = error.localizedDescription
            }
        }
    }

    func pasteClipboardImage(destination: CaptureDestination = .activeQueryComposer) {
        guard let saved = MacScreenCaptureService.saveClipboardImage(under: vault.backupRootURL) else {
            followUpError = "No image found on the macOS clipboard."
            return
        }
        attachCapturedMedia([saved], to: destination)
    }

    // MARK: Follow-Up & Voice Submission

    func sendFollowUpQuestion(_ questionOverride: String? = nil, origin: MessageOriginKind = .localFollowUp) async -> String? {
        ensureActiveSessionForQuery()
        guard let chatId = activeSessionId, let session = vault.fetchSession(id: chatId) else { return nil }
        let rawTyped = (questionOverride ?? followUpDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if rawTyped.isEmpty {
            guard !attachedFollowUpFiles.isEmpty else { return nil }
            prompt = "Please examine the attached capture(s) carefully, explain what is shown, and help address any question, error, or detail visible."
        } else {
            prompt = rawTyped
        }
        if questionOverride == nil { followUpDraft = "" }

        isAskingFollowUp = true
        followUpError = nil
        defer { isAskingFollowUp = false }

        // Trim history up to branchFromNode if the user clicked "Continue from here"
        let contextMessages: [MessageNode] = {
            if let branchNode = branchFromNode,
               let cutIdx = currentMessages.firstIndex(where: { $0.nodeId == branchNode.nodeId }) {
                return Array(currentMessages.prefix(through: cutIdx))
            }
            return currentMessages
        }()

        // Prepare any newly attached local files (including multimodal photos & PDFs!)
        var extraAtts: [AttachmentRecord] = []
        var preparedMultimodal: [PreparedMultimodalAttachment] = []
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for url in attachedFollowUpFiles {
            let name = url.lastPathComponent
            let cat = AttachmentCategory.classify(name: name, kind: "file", mimeType: nil)
            let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let prep = MultimodalAttachmentPreparer.prepareFile(at: url)
            if let prep { preparedMultimodal.append(prep) }
            let ext = prep?.extractedText ?? AttachmentTextExtractor.extractText(from: url, category: cat)
            extraAtts.append(AttachmentRecord(
                id: UUID().uuidString, chatId: chatId, chatTitle: session.title,
                messageNodeId: "", role: "USER", timestampMs: nowMs,
                zFileId: nil, sourceURL: nil, name: name,
                kind: cat == .image ? "image" : (cat == .audio ? "audio" : "file"),
                mimeType: prep?.mimeType, declaredSize: sz, actualSize: sz,
                sha256: VaultStore.sha256File(at: url), localRelativePath: nil,
                absoluteOverridePath: url.path, onlineState: .localOnly,
                offlineState: .userLinked, extractedText: ext, lastError: nil
            ))
        }
        attachedFollowUpFiles.removeAll()

        // Also prepare up to 4 recent saved photos/PDFs already in this conversation so vision/PDF follow-ups see them directly
        let existingChatAtts = contextMessages.flatMap(\.attachments)
        for att in existingChatAtts.suffix(4) where preparedMultimodal.count < 6 {
            if let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: session.latestSnapshotFolder),
               (att.category == .image || resolved.pathExtension.lowercased() == "pdf"),
               let prep = MultimodalAttachmentPreparer.prepareFile(at: resolved, mimeHint: att.mimeType, existingExtractedText: att.extractedText) {
                preparedMultimodal.append(prep)
            }
        }

        var enrichedMessages = contextMessages
        if !extraAtts.isEmpty {
            let synthetic = MessageNode(
                chatId: chatId, nodeId: "temp-att", parentId: nil, childrenIds: [],
                role: "USER", timestampMs: nowMs, text: "", thinking: "",
                toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                origin: .localFollowUp, contentHash: "", attachments: extraAtts
            )
            enrichedMessages.append(synthetic)
        }

        // In voice mode, ensure we use a direct answering model rather than opening a web tab
        let effectiveProvider: FollowUpProviderKind = {
            if origin == .voiceTurn && providerSettings.preferredProvider == .zaiWeb {
                return FollowUpService.isAppleOnDeviceAIAvailable ? .appleLocal : .ollamaLocal
            }
            return providerSettings.preferredProvider
        }()

        do {
            let outcome = try await FollowUpService.askFollowUp(
                chatId: chatId,
                chatTitle: session.title,
                historyMessages: enrichedMessages,
                userQuestion: prompt,
                provider: effectiveProvider,
                settings: providerSettings,
                multimodalFiles: preparedMultimodal
            )
            let parentId = branchFromNode?.nodeId ?? session.activeLeafId
            let saved = try vault.appendFollowUpExchange(
                chatId: chatId,
                fromParentNodeId: parentId,
                userPrompt: prompt,
                assistantReply: outcome.replyText,
                providerBadge: outcome.providerBadge,
                origin: origin,
                extraAttachments: extraAtts,
                provenance: outcome.provenance
            )
            inspectedRevision = nil
            branchFromNode = nil
            reloadVaultMetadata()
            scrollToNodeId = saved.assistantNode.nodeId
            return outcome.replyText
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                let webPrompt = """
                ### Context from "\(session.title)"
                \(enrichedMessages.suffix(6).map { "\($0.isUser ? "User" : $0.modelOrProvider): \($0.text)" }.joined(separator: "\n\n"))

                ---
                ### Question
                \(prompt)
                """
                let ref = ContextSourceRef(
                    tag: "S1", kind: .conversationSection, label: session.title,
                    originSpeaker: "\(enrichedMessages.count) turns",
                    sourceChatId: chatId, sourceChatTitle: session.title,
                    sourceNodeId: enrichedMessages.last?.nodeId,
                    excerptPreview: String(prompt.prefix(240)), localFilePath: nil
                )
                pendingGeminiContinuation = PendingGeminiContinuation(
                    title: prompt,
                    formattedPromptForWeb: webPrompt,
                    targetChatId: chatId,
                    sourceRefs: [ref],
                    onAPIKeyReady: { [weak self] in
                        _ = await self?.sendFollowUpQuestion(prompt, origin: origin)
                    }
                )
                activeSheet = .geminiHub(0)
                return nil
            }
            followUpError = error.localizedDescription
            return nil
        }
    }

    // MARK: Concierge Typed Action Execution & 1-Click Undo

    func executeConciergeAction(_ action: ConciergeAction, closeConciergeOnModal: Bool = false, dismissSheet: (() -> Void)? = nil) {
        conciergeUndoStack.append(ConciergeUndoSnapshot(
            description: action.summaryLabel,
            sidebarSelection: sidebarSelection,
            activeSessionId: activeSessionId,
            searchQuery: searchQuery,
            timeTravelDate: timeTravelDate,
            timeTravelMode: timeTravelMode,
            cherryPickBasket: cherryPickBasket
        ))
        if conciergeUndoStack.count > 20 { conciergeUndoStack.removeFirst() }

        switch action {
        case .clearFiltersAndShowAll:
            sidebarSelection = .allChats
            searchQuery = ""
            searchResults = []
            timeTravelDate = nil
            inspectedRevision = nil
            lastConciergeBanner = "Showing all conversations"

        case .searchVault(let query):
            sidebarSelection = .allChats
            searchQuery = query
            performHybridSearch(immediate: true)
            lastConciergeBanner = "Searched Vault for \"\(query)\""

        case .travelToDate(let date, let label, let mode):
            timeTravelMode = mode
            timeTravelDate = date
            if let first = displayedSessions.first {
                selectSession(first.id)
            }
            lastConciergeBanner = "Calendar set to \(label) (\(mode == .onThisDay ? "On Day" : "As-Of"))"

        case .clearDateFilter:
            timeTravelDate = nil
            inspectedRevision = nil
            if let active = activeSessionId { reloadActiveConversation(chatId: active) }
            lastConciergeBanner = "Reset left-panel Calendar to All Days"

        case .selectSourceFilter(let src):
            switch src {
            case .gemini: sidebarSelection = .geminiChats
            case .zcode: sidebarSelection = .zcodeAll
            default: sidebarSelection = .allChats
            }
            lastConciergeBanner = "Filtered to \(src.badgeName) conversations"

        case .selectZCodeProject(let query):
            if let match = zcodeProjects.first(where: { $0.name.localizedCaseInsensitiveContains(query) || $0.projectId.localizedCaseInsensitiveContains(query) }) {
                sidebarSelection = .zcodeProject(match.projectId)
                if let first = displayedSessions.first { selectSession(first.id) }
                lastConciergeBanner = "Opened ZCode project \"\(match.name)\""
            } else {
                sidebarSelection = .zcodeAll
                lastConciergeBanner = "Showing ZCode tasks"
            }

        case .selectFavorites:
            sidebarSelection = .pinned
            lastConciergeBanner = "Showing Favorites"

        case .selectWithAttachments:
            sidebarSelection = .withFiles
            lastConciergeBanner = "Showing chats with attachments"

        case .selectNeedsRepair:
            sidebarSelection = .needsRepair
            lastConciergeBanner = "Showing chats needing repair"

        case .openSessionMatching(let query):
            if let hit = allSessions.first(where: { $0.title.localizedCaseInsensitiveContains(query) }) ?? vault.search(query: query).first.flatMap({ r in vault.fetchSession(id: r.chatId) }) {
                selectSession(hit.id)
                lastConciergeBanner = "Opened \"\(hit.title)\""
            } else {
                searchQuery = query
                performHybridSearch(immediate: true)
                lastConciergeBanner = "Searched for \"\(query)\""
            }

        case .cherryPickRecentTurns(let count, let openWB):
            if let activeId = activeSessionId, let sess = vault.fetchSession(id: activeId) {
                for msg in currentMessages.suffix(max(1, count)) where !isMessageInBasket(msg.nodeId) {
                    toggleMessageInBasket(msg, chatTitle: sess.title)
                }
            }
            lastConciergeBanner = "Picked \(count) recent turn(s) into Cherry-Pick Basket"
            if openWB {
                if closeConciergeOnModal { dismissSheet?() }
                Task { @MainActor in self.activeSheet = .cherryPickWorkbench }
            }

        case .openCherryPickWorkbench:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .cherryPickWorkbench }

        case .openCompactChat:
            if let activeId = activeSessionId, let sess = vault.fetchSession(id: activeId) {
                if closeConciergeOnModal { dismissSheet?() }
                Task { @MainActor in self.activeSheet = .compact([sess]) }
            }

        case .openSecondOpinionOnLatest:
            if let activeId = activeSessionId,
               let sess = vault.fetchSession(id: activeId),
               let lastAssistant = currentMessages.last(where: { !$0.isUser }) {
                if closeConciergeOnModal { dismissSheet?() }
                Task { @MainActor in self.openPeerReview(for: lastAssistant, in: sess) }
            }

        case .captureScreenPortion:
            if closeConciergeOnModal { dismissSheet?() }
            captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)

        case .openCameraStudio:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .cameraStudio(.activeQueryComposer) }

        case .openGeminiSetup:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .geminiHub(0) }

        case .openGeminiSync:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .geminiHub(2) }

        case .openZCodeImport:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .zcodeHub(0) }

        case .openZCodeExport:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .zcodeHub(1) }

        case .openSafariSignIn:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .signIn }

        case .openPhoneCompanion:
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in self.activeSheet = .phoneCompanion }

        case .sendFollowUpWithCurrentAI(let question):
            if closeConciergeOnModal { dismissSheet?() }
            Task { @MainActor in _ = await self.sendFollowUpQuestion(question, origin: .localFollowUp) }
        }
    }

    func undoLastConciergeAction() {
        guard let snap = conciergeUndoStack.popLast() else { return }
        sidebarSelection = snap.sidebarSelection
        searchQuery = snap.searchQuery
        performHybridSearch(immediate: true)
        timeTravelMode = snap.timeTravelMode
        timeTravelDate = snap.timeTravelDate
        cherryPickBasket = snap.cherryPickBasket
        selectSession(snap.activeSessionId)
        lastConciergeBanner = "Undid: \(snap.description)"
    }

    // MARK: Cherry-Pick Basket & Peer Review Helpers

    func isMessageInBasket(_ nodeId: String) -> Bool {
        cherryPickBasket.contains { item in
            if case .messageExcerpt(_, _, let nid, _, _, _) = item.kind { return nid == nodeId }
            return false
        }
    }

    func toggleMessageInBasket(_ message: MessageNode, chatTitle: String) {
        if isMessageInBasket(message.nodeId) {
            cherryPickBasket.removeAll { item in
                if case .messageExcerpt(_, _, let nid, _, _, _) = item.kind { return nid == message.nodeId }
                return false
            }
        } else {
            let item = CherryPickItem(
                id: "msg|\(message.chatId)|\(message.nodeId)",
                kind: .messageExcerpt(
                    chatId: message.chatId,
                    chatTitle: chatTitle,
                    nodeId: message.nodeId,
                    role: message.role,
                    author: message.modelOrProvider,
                    timestampMs: message.timestampMs
                ),
                editableText: message.text
            )
            cherryPickBasket.append(item)
            // Automatically include any offline attachments belonging to that turn as well
            for att in message.attachments where !isAttachmentInBasket(att.id) {
                toggleAttachmentInBasket(att)
            }
        }
    }

    func addCodeSnippetToBasket(chatId: String, chatTitle: String, nodeId: String, language: String, code: String) {
        let id = "code|\(chatId)|\(nodeId)|\(VaultStore.sha256Hex(code).prefix(10))"
        guard !cherryPickBasket.contains(where: { $0.id == id }) else { return }
        cherryPickBasket.append(CherryPickItem(
            id: id,
            kind: .codeSnippet(chatId: chatId, chatTitle: chatTitle, nodeId: nodeId, language: language),
            editableText: code
        ))
    }

    func isAttachmentInBasket(_ attachmentId: String) -> Bool {
        cherryPickBasket.contains { item in
            if case .vaultAttachment(let att, _) = item.kind { return att.id == attachmentId }
            return false
        }
    }

    func toggleAttachmentInBasket(_ att: AttachmentRecord) {
        if isAttachmentInBasket(att.id) {
            cherryPickBasket.removeAll { item in
                if case .vaultAttachment(let existing, _) = item.kind { return existing.id == att.id }
                return false
            }
        } else {
            let snap = vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
            let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: snap)
            let transcript: String = {
                if let ext = att.extractedText, !ext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ext
                }
                if let resolved {
                    return AttachmentTextExtractor.extractText(from: resolved, category: att.category, maxChars: 32_000, highAccuracyOCR: true) ?? ""
                }
                return ""
            }()
            cherryPickBasket.append(CherryPickItem(
                id: "att|\(att.id)",
                kind: .vaultAttachment(att, resolvedURL: resolved),
                editableText: "",
                transcribedText: transcript
            ))
        }
    }

    func addLocalFilesToBasket(_ urls: [URL]) {
        for url in urls {
            let id = "file|\(url.standardizedFileURL.path)"
            guard !cherryPickBasket.contains(where: { $0.id == id }) else { continue }
            let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil)
            let transcript = AttachmentTextExtractor.extractText(from: url, category: cat, maxChars: 32_000, highAccuracyOCR: true) ?? ""
            cherryPickBasket.append(CherryPickItem(
                id: id,
                kind: .localMacFile(url),
                editableText: "",
                transcribedText: transcript
            ))
        }
    }

    // MARK: Persistent Saved Clip Helpers

    func addSearchHitsToBasket(_ hits: [SearchHit], includeTurnAttachments: Bool) {
        let tempId = "basket-\(UUID().uuidString.lowercased())"
        let clipItems = ClipBuilder.itemsFromSearchHits(
            hits,
            clipId: tempId,
            query: searchQuery,
            includeTurnAttachments: includeTurnAttachments,
            vault: vault
        )
        let newBasketItems = ClipBuilder.cherryPickItems(from: clipItems, vault: vault)
        for item in newBasketItems where !cherryPickBasket.contains(where: { $0.id == item.id }) {
            cherryPickBasket.append(item)
        }
    }

    @discardableResult
    func createAndSaveClip(
        title: String,
        notes: String = "",
        defaultPrompt: String = "",
        mode: ClipMode = .smartRefreshable,
        hits: [SearchHit],
        query: String,
        filter: SearchFilter,
        includeTurnAttachments: Bool,
        captureScope: ClipCaptureScope = .wholeConversationAutoPruned,
        prunePreset: ClipPrunePreset = .topicFocused,
        showChatTitles: Bool = true,
        showZCodeProjectNames: Bool = true,
        precomputedItems: [ClipItem]? = nil
    ) -> SavedClip? {
        let clipId = "clip|\(UUID().uuidString.lowercased())"
        let rawItems: [ClipItem]
        if let precomputedItems {
            rawItems = precomputedItems.enumerated().map { (idx, it) in
                var copy = it
                copy.clipId = clipId
                copy.position = idx
                return copy
            }
        } else if captureScope == .wholeConversationAutoPruned {
            let userOnly = filter.speaker == .userOnly || filter.speaker == .userAndFiles
            rawItems = ConversationChatterPruner.buildWholeConversationClipItems(
                from: hits,
                clipId: clipId,
                query: query,
                preset: prunePreset,
                userSaidOnly: userOnly,
                includeTurnAttachments: includeTurnAttachments,
                vault: vault
            )
        } else {
            rawItems = ClipBuilder.itemsFromSearchHits(
                hits,
                clipId: clipId,
                query: query,
                includeTurnAttachments: includeTurnAttachments,
                vault: vault
            )
        }
        guard !rawItems.isEmpty else { return nil }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let trimmedQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipe: ClipQueryRecipe? = trimmedQ.isEmpty ? nil : ClipQueryRecipe(
            queries: [trimmedQ],
            filter: filter,
            includeUserAttachments: includeTurnAttachments,
            captureScope: captureScope,
            prunePreset: prunePreset
        )
        let clip = SavedClip(
            id: clipId,
            title: title,
            notes: notes,
            mode: mode,
            queryRecipe: recipe,
            defaultPrompt: defaultPrompt,
            tags: [],
            isPinned: false,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            items: rawItems,
            runCount: 0,
            showChatTitles: showChatTitles,
            showZCodeProjectNames: showZCodeProjectNames
        )
        do {
            try vault.saveClip(clip)
            reloadSavedClips()
            return clip
        } catch {
            return nil
        }
    }

    @discardableResult
    func createAndSaveClipFromBasket(
        title: String,
        notes: String = "",
        defaultPrompt: String = "",
        showChatTitles: Bool = true,
        showZCodeProjectNames: Bool = true,
        overrideBasket: [CherryPickItem]? = nil,
        precomputedItems: [ClipItem]? = nil
    ) -> SavedClip? {
        let clipId = "clip|\(UUID().uuidString.lowercased())"
        let items: [ClipItem]
        if let precomputedItems {
            items = precomputedItems.enumerated().map { (idx, it) in
                var copy = it
                copy.clipId = clipId
                copy.position = idx
                return copy
            }
        } else {
            let sourceBasket = overrideBasket ?? cherryPickBasket
            items = ClipBuilder.itemsFromCherryPickBasket(sourceBasket, clipId: clipId, vault: vault)
        }
        guard !items.isEmpty else { return nil }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let clip = SavedClip(
            id: clipId,
            title: title,
            notes: notes,
            mode: .staticSnapshot,
            queryRecipe: nil,
            defaultPrompt: defaultPrompt,
            tags: [],
            isPinned: false,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            items: items,
            runCount: 0,
            showChatTitles: showChatTitles,
            showZCodeProjectNames: showZCodeProjectNames
        )
        do {
            try vault.saveClip(clip)
            activeWorkbenchClipId = clip.id
            reloadSavedClips()
            return clip
        } catch {
            return nil
        }
    }

    @discardableResult
    func appendSearchHitsToClip(_ hits: [SearchHit], clipId: String, includeTurnAttachments: Bool) -> Int {
        let items = ClipBuilder.itemsFromSearchHits(
            hits,
            clipId: clipId,
            query: searchQuery,
            includeTurnAttachments: includeTurnAttachments,
            vault: vault
        )
        let added = (try? vault.appendItems(items, toClipId: clipId, mergingQuery: searchQuery)) ?? 0
        reloadSavedClips()
        return added
    }

    func openClipInWorkbench(_ clip: SavedClip) {
        cherryPickBasket = ClipBuilder.cherryPickItems(from: clip.items, vault: vault)
        activeWorkbenchClipId = clip.id
        activeSheet = .cherryPickWorkbench
    }

    func selectSavedClip(_ clipId: String) {
        sidebarSelection = .savedClip(clipId)
    }

    func deleteClip(_ clipId: String) {
        try? vault.deleteClip(id: clipId)
        if activeWorkbenchClipId == clipId { activeWorkbenchClipId = nil }
        if case .savedClip(let active) = sidebarSelection, active == clipId {
            sidebarSelection = .allChats
        }
        reloadSavedClips()
    }

    func openPeerReview(for assistantMessage: MessageNode, in session: ChatSessionSummary) {
        let qNode = assistantMessage.parentId.flatMap { currentNodeDAG[$0] }
        var relatedAtts: [AttachmentRecord] = []
        if let qNode { relatedAtts.append(contentsOf: qNode.attachments) }
        relatedAtts.append(contentsOf: assistantMessage.attachments)
        if relatedAtts.isEmpty {
            relatedAtts = vault.fetchAttachments(chatId: session.id).filter(\.isAvailableOffline)
        }
        let target = PeerReviewTarget(
            chatId: session.id,
            chatTitle: session.title,
            questionNode: qNode,
            assistantNode: assistantMessage,
            relatedAttachments: relatedAtts
        )
        activeSheet = .peerReview(target)
    }
}

// MARK: - Root 3-Pane Workspace View

struct RootWorkspaceView: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.openWindow) private var openWindow
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all

    private var needsrepairCount: Int {
        state.allSessions.filter { $0.missingAttachmentCount > 0 || $0.isReplyless }.count
    }
    private var withFilesCount: Int {
        state.allSessions.filter { ($0.savedAttachmentCount + $0.missingAttachmentCount) > 0 }.count
    }
    private var offlineOnlyCount: Int {
        state.allSessions.filter { $0.onlineState == .offlineOnly }.count
    }

    private var geminiCount: Int {
        state.allSessions.filter { $0.sourceKind == .gemini }.count
    }
    private var zcodeCount: Int {
        state.allSessions.filter { $0.sourceKind == .zcode }.count
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarColumn
                .navigationSplitViewColumnWidth(min: 200, ideal: 266, max: 900)
        } content: {
            middleColumn
                .navigationSplitViewColumnWidth(
                    min: state.isSearchListExpanded ? 440 : 240,
                    ideal: state.isSearchListExpanded ? 580 : 340,
                    max: 1400
                )
        } detail: {
            detailColumn
                .frame(minWidth: 320)
        }
        .inspector(isPresented: $state.showInspector) {
            RightInspectorView(state: state)
                .inspectorColumnWidth(min: 250, ideal: 320, max: 900)
        }
        .background(
            MainSplitViewSmartController(state: state)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .searchable(text: $state.searchQuery, placement: .sidebar, prompt: "Search keywords or meaning…")
        .onChange(of: state.searchQuery) { _, _ in
            state.performHybridSearch()
        }
        .quickLookPreview($state.quickLookURL)
        .sheet(item: $state.activeSheet) { sheet in
            switch sheet {
            case .signIn:
                SmartSignInSheet(state: state)
            case .compact(let sessions):
                CompactConversationSheet(state: state, sessions: sessions)
            case .cherryPickWorkbench:
                CherryPickWorkbenchSheet(state: state)
            case .saveClipFromHits(let hits, let q, let filter):
                SaveClipSheet(state: state, source: .searchHits(hits: hits, query: q, filter: filter))
            case .saveClipFromBasket:
                SaveClipSheet(state: state, source: .cherryPickBasket)
            case .expandedSearchResults:
                ExpandedSearchResultsSheet(state: state)
            case .peerReview(let target):
                PeerReviewSheet(state: state, target: target)
            case .screenStudio(let dest):
                ScreenCaptureStudioSheet(backupRoot: state.vault.backupRootURL) { urls in
                    state.attachCapturedMedia(urls, to: dest)
                }
            case .cameraStudio(let dest):
                CameraCaptureSheet(backupRoot: state.vault.backupRootURL) { urls in
                    state.attachCapturedMedia(urls, to: dest)
                }
            case .phoneCompanion:
                PhoneCompanionSheet(state: state)
            case .backupVerification:
                BackupVerificationSheet(state: state)
            case .tipsHelp:
                CalmDosAndDontsSheet()
            case .newFolder:
                NewFolderSheet(state: state)
            case .geminiHub(let tab):
                GeminiHubSheet(state: state, initialTab: tab)
            case .zcodeHub(let tab):
                ZCodeHubSheet(state: state)
                    .onAppear { _ = tab }
            case .concierge:
                ConciergeAssistantSheet(state: state)
            }
        }
    }

    // MARK: Column 1 — Native Source-List Sidebar (Search Bar → Inline Calendar → Library & ZCode Projects)

    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            // Calendar placed directly below the Search Bar on the Left Panel
            SidebarInlineCalendarView(state: state)

            Divider()

            List(selection: $state.sidebarSelection) {
                Section("Library") {
                    Label("All Chats", systemImage: "bubble.left.and.bubble.right")
                        .badge(state.allSessions.count)
                        .tag(SidebarDestination.allChats)

                    Label("Favorites", systemImage: "star")
                        .badge(state.allSessions.filter(\.isPinned).count)
                        .tag(SidebarDestination.pinned)

                    Label("With Attachments", systemImage: "paperclip")
                        .badge(withFilesCount)
                        .tag(SidebarDestination.withFiles)

                    if needsrepairCount > 0 {
                        Label("Needs Repair", systemImage: "exclamationmark.triangle")
                            .badge(needsrepairCount)
                            .tag(SidebarDestination.needsRepair)
                    }

                    if offlineOnlyCount > 0 {
                        Label("Offline Only", systemImage: "externaldrive.badge.checkmark")
                            .badge(offlineOnlyCount)
                            .tag(SidebarDestination.offlineOnly)
                    }

                    Label("All Files", systemImage: "doc.on.doc")
                        .tag(SidebarDestination.allAttachmentsLibrary)
                }

                Section("Saved Clips") {
                    if state.savedClips.isEmpty {
                        Text("Search & save what you said + files")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.savedClips) { clip in
                            HStack(spacing: 4) {
                                Label(clip.title, systemImage: clip.isPinned ? "bookmark.fill" : "bookmark")
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Button {
                                    openWindow(id: SavedClipWindowView.windowID, value: clip.id)
                                } label: {
                                    Image(systemName: "macwindow.badge.plus")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Open \"\(clip.title)\" in its own window")
                            }
                            .badge(clip.items.count)
                            .tag(SidebarDestination.savedClip(clip.id))
                            .help("\(clip.userExcerptCount) user excerpt(s) · \(clip.fileCount) attached file(s) (\(clip.transcribedFileCount) transcribed)")
                            .contextMenu {
                                Button {
                                    openWindow(id: SavedClipWindowView.windowID, value: clip.id)
                                } label: {
                                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                                }
                                Button("Open in Cherry-Pick Workbench") {
                                    state.openClipInWorkbench(clip)
                                }
                                    Button(clip.isPinned ? "Unpin Clip" : "Pin Clip") {
                                        try? state.vault.updateClipMetadata(clipId: clip.id, isPinned: !clip.isPinned)
                                        state.reloadSavedClips()
                                    }
                                    Divider()
                                    Button("Copy as Prompt Markdown") {
                                        let txt = ClipQueryFormatter.formatExportText(clip: clip, format: .promptMarkdown)
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(txt, forType: .string)
                                    }
                                    Button("Copy My Words + File Text") {
                                        let txt = ClipQueryFormatter.formatExportText(clip: clip, format: .myWordsAndFileText, onlyUserSaid: true)
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(txt, forType: .string)
                                    }
                                    Divider()
                                    Button("Delete Clip", role: .destructive) {
                                        state.deleteClip(clip.id)
                                    }
                                }
                        }
                    }
                }

                Section("Sources & ZCode Projects") {
                    Label("Google Gemini", systemImage: "sparkles.rectangle.stack")
                        .badge(geminiCount)
                        .tag(SidebarDestination.geminiChats)

                    Label("All ZCode Tasks", systemImage: "hammer")
                        .badge(zcodeCount)
                        .tag(SidebarDestination.zcodeAll)

                    ForEach(state.zcodeProjects) { proj in
                        Label(proj.name, systemImage: "folder.badge.gearshape")
                            .badge(proj.taskCount)
                            .tag(SidebarDestination.zcodeProject(proj.projectId))
                            .help(proj.primaryRootPath.isEmpty ? proj.name : "\(proj.name) — \(proj.primaryRootPath)")
                            .contextMenu {
                                if !proj.primaryRootPath.isEmpty && FileManager.default.fileExists(atPath: proj.primaryRootPath) {
                                    Button("Reveal Project Folder in Finder") {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: proj.primaryRootPath))
                                    }
                                }
                                Button("Export Project (.zcodetransfer)…") {
                                    state.activeSheet = .zcodeHub(1)
                                }
                            }
                    }

                    HStack(spacing: 6) {
                        Button {
                            state.activeSheet = .geminiHub(2)
                        } label: {
                            Label("Gemini Sync", systemImage: "arrow.down.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)

                        Text("·").foregroundStyle(.tertiary)

                        Button {
                            state.activeSheet = .zcodeHub(0)
                        } label: {
                            Label("ZCode Import/Export", systemImage: "hammer.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if state.accounts.count > 1 {
                    Section("Accounts") {
                        ForEach(state.accounts, id: \.self) { email in
                            Label(email, systemImage: "person.crop.circle")
                                .tag(SidebarDestination.account(email))
                        }
                    }
                }

                Section {
                    ForEach(state.folders, id: \.self) { folder in
                        Label(folder, systemImage: "folder")
                            .tag(SidebarDestination.folder(folder))
                    }
                    Button {
                        state.activeSheet = .newFolder
                    } label: {
                        Label("New Folder…", systemImage: "folder.badge.plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Folders")
                }
            }
            .listStyle(.sidebar)

            Divider()

            // Calm Sync & Account Footer
            VStack(alignment: .leading, spacing: 6) {
                if state.isSyncing {
                    ProgressView(value: state.syncProgressFraction)
                        .progressViewStyle(.linear)
                    HStack {
                        Text(state.syncStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Cancel") { state.cancelSync() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                } else {
                    HStack(spacing: 8) {
                        Button {
                            state.startCheckAndSync()
                        } label: {
                            Label(state.allSessions.isEmpty ? "Sync Chats" : "Sync", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.regular)
                        .buttonStyle(.borderedProminent)

                        Button {
                            state.activeSheet = .signIn
                        } label: {
                            Image(systemName: "person.badge.key")
                        }
                        .help(state.activeAccountEmail.map { "Signed in as \($0) — switch or manage sign-in" } ?? "Sign in with \(BrowserAuth.systemDefaultBrowserName())")
                    }
                    if !state.syncStatusText.isEmpty {
                        Text(state.syncStatusText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .padding(10)
        }
    }

    // MARK: Column 2 — Session List + Calendar Time Travel (or Global Files View)

    @ViewBuilder
    private var middleColumn: some View {
        let isSearching = !state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if state.sidebarSelection == .allAttachmentsLibrary {
            GlobalAttachmentsListView(state: state)
        } else if isSearching && state.searchResultsShowFoundItems {
            SearchHitsColumnView(state: state)
        } else {
            VStack(spacing: 0) {
                if isSearching {
                    // Quick switcher back to Found Items + Expand Search List controls while browsing Chats
                    HStack(spacing: 6) {
                        Picker("View", selection: $state.searchResultsShowFoundItems) {
                            Text("Found Items (\(state.searchHits.count))").tag(true)
                            Text("Chats (\(state.displayedSessions.count))").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)

                        Button {
                            state.isSearchListExpanded.toggle()
                        } label: {
                            Image(systemName: state.isSearchListExpanded ? "arrow.right.and.left.square.fill" : "arrow.left.and.right.square")
                                .font(.caption)
                                .foregroundStyle(state.isSearchListExpanded ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(state.isSearchListExpanded ? "Collapse search list width" : "Expand search list to show full titles & Saved Clip names")

                        Button {
                            state.activeSheet = .expandedSearchResults
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Open full-width search list sheet")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    Divider()
                }
                // Time-Travel & Count Header Bar
                HStack(spacing: 8) {
                    Button {
                        state.showCalendarPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: state.timeTravelDate == nil ? "calendar" : "clock.arrow.circlepath")
                            Text(state.timeTravelDate.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "Any Day")
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(state.timeTravelDate == nil ? nil : .accentColor)
                    .popover(isPresented: $state.showCalendarPopover, arrowEdge: .bottom) {
                        TimeTravelCalendarPopover(state: state)
                    }

                    if state.timeTravelDate != nil {
                        Button {
                            state.timeTravelDate = nil
                            state.inspectedRevision = nil
                            if let active = state.activeSessionId {
                                state.reloadActiveConversation(chatId: active)
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Return to Today")
                    }

                    Spacer()

                    Text("\(state.displayedSessions.count) chat\(state.displayedSessions.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        state.requestFitMainColumns(.middle)
                    } label: {
                        Image(systemName: "arrow.left.and.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Auto-fit column width until no chat title is clipped (or double-click any vertical divider)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if state.displayedSessions.isEmpty {
                    ContentUnavailableView {
                        Label(state.searchQuery.isEmpty ? "No Conversations Here" : "No Matches",
                              systemImage: state.searchQuery.isEmpty ? "tray" : "magnifyingglass")
                    } description: {
                        Text(state.searchQuery.isEmpty
                             ? (state.timeTravelDate != nil ? "No conversations recorded on that date." : "Sync your Z.ai account to keep a complete offline archive on this Mac.")
                             : "Try searching by topic, a phrase inside an attached PDF, or another date.")
                    }
                } else {
                    let searchLookup = Dictionary(uniqueKeysWithValues: state.searchResults.map { ($0.chatId, $0) })
                    let unwrapTitles = state.isSearchListExpanded || state.showFullTitlesInSearchList
                    List(selection: $state.selectedSessionIds) {
                        ForEach(state.displayedSessions) { session in
                            SessionRowView(
                                session: session,
                                searchHit: searchLookup[session.id],
                                scale: state.textScaleMultiplier,
                                expandTitles: unwrapTitles,
                                clippedIn: (isSearching || unwrapTitles) ? state.clipsContaining(chatId: session.id) : [],
                                onOpenClip: { clipId in
                                    state.selectSavedClip(clipId)
                                }
                            )
                            .tag(session.id)
                            .contextMenu {
                                sessionContextMenu(for: session)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .onChange(of: state.selectedSessionIds) { _, newSelection in
                        if newSelection.count == 1, let only = newSelection.first, only != state.activeSessionId {
                            if let day = state.timeTravelDate {
                                let match = state.vault.timeTravelSessions(on: day, mode: state.timeTravelMode)
                                    .first(where: { $0.session.id == only })
                                state.selectSession(only, jumpToNode: match?.jumpToNodeId, revision: match?.revisionAtDay)
                            } else if let hit = searchLookup[only] {
                                state.jumpToChat(
                                    chatId: only,
                                    nodeId: hit.matchedNodeId,
                                    autoSearchPhrase: state.searchQuery,
                                    matchMode: state.searchFilter.mode,
                                    originLabel: "Search Match"
                                )
                            } else {
                                state.selectSession(only)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sessionContextMenu(for session: ChatSessionSummary) -> some View {
        Button(session.isPinned ? "Remove from Favorites" : "Add to Favorites") {
            state.vault.updateSessionOrganization(chatId: session.id, isPinned: !session.isPinned)
            state.reloadVaultMetadata()
        }

        Menu("Move to Folder") {
            Button("None") {
                state.vault.updateSessionOrganization(chatId: session.id, folderName: .some(nil))
                state.reloadVaultMetadata()
            }
            Divider()
            ForEach(state.folders, id: \.self) { folder in
                Button(folder) {
                    state.vault.updateSessionOrganization(chatId: session.id, folderName: .some(folder))
                    state.reloadVaultMetadata()
                }
            }
            Divider()
            Button("New Folder…") { state.activeSheet = .newFolder }
        }

        Divider()

        Button("Compact Selected (\(max(1, state.selectedSessionIds.count)))…") {
            let targets = state.selectedSessionIds.contains(session.id)
                ? state.allSessions.filter { state.selectedSessionIds.contains($0.id) }
                : [session]
            state.activeSheet = .compact(targets)
        }

        Button("Open on chat.z.ai") {
            if let url = URL(string: "https://chat.z.ai/c/\(session.id)") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: Column 3 — Conversation Detail Canvas (or First-Launch Welcome)

    @ViewBuilder
    private var detailColumn: some View {
        if case .savedClip(let clipId) = state.sidebarSelection {
            SavedClipDetailView(state: state, clipId: clipId)
        } else if state.allSessions.isEmpty {
            FirstLaunchWelcomeView(state: state)
        } else if let session = state.activeSession {
            ConversationCanvasView(state: state, session: session)
        } else {
            ContentUnavailableView("Select a Conversation", systemImage: "bubble.left.and.text.bubble.right",
                                   description: Text("Pick any conversation on the left, travel to any date, or search by keyword or meaning."))
        }
    }
}

// MARK: - First-Launch Calm Welcome View

private struct FirstLaunchWelcomeView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var showPrivacyPopover = false

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "externaldrive.fill.badge.checkmark")
                .font(.system(size: 52))
                .foregroundStyle(.tint)

            VStack(spacing: 8) {
                Text("Your Z.ai Conversation Vault")
                    .font(.largeTitle.bold())
                Text("Keep every conversation and attachment safe offline on this Mac — search by meaning, browse any past day, and ask follow-up questions anytime.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 540)
            }

            HStack(spacing: 12) {
                Button {
                    state.startCheckAndSync()
                } label: {
                    Label("Bring In My Chats", systemImage: "arrow.down.circle.fill")
                        .font(.headline)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("Sign In with \(BrowserAuth.systemDefaultBrowserName())…") {
                    state.activeSheet = .signIn
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            HStack(spacing: 10) {
                Button {
                    state.captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)
                } label: {
                    Label("Ask AI with Screen Portion", systemImage: "viewfinder.rectangular")
                }
                .buttonStyle(.bordered)

                Button {
                    state.activeSheet = .cameraStudio(.activeQueryComposer)
                } label: {
                    Label("Ask AI with Camera", systemImage: "camera")
                }
                .buttonStyle(.bordered)

                Button {
                    _ = state.startNewLocalSession(title: "New Local Chat")
                } label: {
                    Label("Start Blank Local Chat", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 10) {
                Button {
                    state.activeSheet = .geminiHub(2)
                } label: {
                    Label("Sync Google Gemini Chats", systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.bordered)

                Button {
                    state.activeSheet = .zcodeHub(0)
                } label: {
                    Label("Import ZCode Projects & Files", systemImage: "hammer.circle")
                }
                .buttonStyle(.bordered)

                Button {
                    state.activeSheet = .concierge
                } label: {
                    Label("Ask Vault Concierge", systemImage: "steeringwheel")
                }
                .buttonStyle(.bordered)
            }

            Button {
                showPrivacyPopover.toggle()
            } label: {
                Label("Read-only to chat.z.ai · Everything stays on this Mac", systemImage: "checkmark.shield.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showPrivacyPopover) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("How Your Privacy Is Protected")
                        .font(.headline)
                    Text("• Read-only sync: never deletes or alters your Z.ai account.\n• Local SQLite + SHA-256 verified snapshots in Documents/Z.ai Backups.\n• Semantic search, OCR, and Apple AI run 100% on this Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(width: 360)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Session Row View

private struct SessionRowView: View {
    let session: ChatSessionSummary
    let searchHit: SearchResultItem?
    let scale: Double
    var expandTitles: Bool = false
    var clippedIn: [SavedClip] = []
    var onOpenClip: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if session.isPinned {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
                Text(session.title)
                    .font(.system(size: 13.5 * scale, weight: .semibold))
                    .lineLimit(expandTitles ? nil : 1)
                    .fixedSize(horizontal: false, vertical: expandTitles)
                    .help(session.title)
                Spacer(minLength: 4)
                if session.updatedAtMs > 0 {
                    Text(session.updatedDate.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                }
            }

            if let hit = searchHit {
                HStack(alignment: .top, spacing: 5) {
                    Text(hit.matchSource.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    Text(hit.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandTitles ? 3 : 1)
                }
            }

            if !clippedIn.isEmpty {
                if expandTitles {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(clippedIn) { clip in
                            Button {
                                onOpenClip?(clip.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.system(size: 9))
                                    Text("Clipped in: \(clip.title)")
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                }
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.13), in: Capsule())
                                .foregroundStyle(.purple)
                            }
                            .buttonStyle(.plain)
                            .help("Open Saved Clip \"\(clip.title)\"")
                        }
                    }
                } else if let first = clippedIn.first {
                    HStack(spacing: 4) {
                        Button {
                            onOpenClip?(first.id)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 9))
                                Text(first.title)
                                    .lineLimit(1)
                            }
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.purple.opacity(0.13), in: Capsule())
                            .foregroundStyle(.purple)
                        }
                        .buttonStyle(.plain)
                        .help("Open Saved Clip \"\(first.title)\"")

                        if clippedIn.count > 1 {
                            Text("+\(clippedIn.count - 1)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                if session.sourceKind != .zai {
                    Text(session.sourceKind.badgeName)
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(ProviderIdentityStyle.tint(for: session.sourceKind.badgeName).opacity(0.15), in: Capsule())
                        .foregroundStyle(ProviderIdentityStyle.tint(for: session.sourceKind.badgeName))
                }
                Text("\(session.messageCount) msgs")
                if session.revisionCount > 1 {
                    Label("v\(session.revisionCount)", systemImage: "clock.arrow.circlepath")
                }
                if session.missingAttachmentCount > 0 {
                    Label("\(session.missingAttachmentCount) missing", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if session.savedAttachmentCount > 0 {
                    Label("\(session.savedAttachmentCount)", systemImage: "paperclip")
                }
                if session.onlineState == .offlineOnly {
                    Text("Offline Copy")
                        .foregroundStyle(.green)
                } else if session.onlineState == .localExtended {
                    Text("Continued")
                        .foregroundStyle(.blue)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .padding(.trailing, 8)
    }
}

// MARK: - Smart Resizable Vertical Dividers (Unclamped Drag, Double-Click Auto-Fit & Width Persistence)

enum SmartSplitColumnTarget: Equatable, Sendable {
    case sidebar
    case middle
    case inspector
    case allMainColumns
}

struct SmartDividerFitRequest: Equatable {
    let id = UUID()
    let target: SmartSplitColumnTarget
}

enum SmartColumnWidthEstimator {
    static func measuredMaxTextWidth(_ strings: [String], font: NSFont) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var widest: CGFloat = 0
        for raw in strings.prefix(350) {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { continue }
            let w = (s as NSString).size(withAttributes: attrs).width
            if w > widest { widest = w }
        }
        return ceil(widest)
    }

    static func idealSidebarWidth(
        projectNames: [String],
        clipTitles: [String],
        accountNames: [String],
        folderNames: [String],
        scale: Double
    ) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(13.0 * scale), weight: .regular)
        let widest = measuredMaxTextWidth(projectNames + clipTitles + accountNames + folderNames, font: font)
        return min(620, max(240, widest + 110))
    }

    static func idealMiddleColumnWidth(
        sessionTitles: [String],
        hitTitles: [String],
        showingHits: Bool,
        scale: Double
    ) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(13.5 * scale), weight: .semibold)
        let pool = showingHits && !hitTitles.isEmpty ? hitTitles : sessionTitles
        let widest = measuredMaxTextWidth(pool, font: font)
        // Account for compact date ("Dec 26, 2026" ~82pt), leading star/checkbox, row padding, and overlay scrollbar
        return min(960, max(300, widest + 150))
    }

    static func idealInspectorWidth(attachmentNames: [String], scale: Double) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(13.0 * scale), weight: .medium)
        let widest = measuredMaxTextWidth(attachmentNames, font: font)
        return min(760, max(380, widest + 148))
    }

    static func idealClipItemsWidth(itemTitles: [String], scale: Double) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(12.0 * scale), weight: .medium)
        let widest = measuredMaxTextWidth(itemTitles, font: font)
        return min(860, max(330, widest + 185))
    }

    static func idealBasketWidth(itemTitles: [String], scale: Double) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(12.5 * scale), weight: .medium)
        let widest = measuredMaxTextWidth(itemTitles, font: font)
        return min(760, max(320, widest + 155))
    }

    /// Computes a clamped divider position so neither the resized column nor its neighbor can crush below minimums.
    static func clampedDividerPosition(
        desiredPosition: CGFloat,
        minPosition: CGFloat,
        maxPosition: CGFloat
    ) -> CGFloat {
        guard maxPosition >= minPosition else { return minPosition }
        return min(maxPosition, max(minPosition, desiredPosition))
    }
}

/// Transparent AppKit coordinator for `RootWorkspaceView` that unlocks macOS `NSSplitViewItem.maximumThickness`,
/// persists user-dragged column widths across launches, supports Finder-style double-clicking any vertical divider
/// to auto-fit unclipped titles, and responds to programmatic `Fit Columns to Titles` requests (`⌥⌘0`).
struct MainSplitViewSmartController: NSViewRepresentable {
    var state: WorkspaceAppState

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.state = state
        context.coordinator.attachIfNeeded(from: nsView)
        if let req = state.dividerFitRequest, req.id != context.coordinator.lastHandledFitId {
            context.coordinator.lastHandledFitId = req.id
            DispatchQueue.main.async {
                context.coordinator.performFit(req.target)
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator {
        var state: WorkspaceAppState
        weak var window: NSWindow?
        var lastHandledFitId: UUID?
        private var clickMonitor: Any?
        private var resizeObserver: NSObjectProtocol?
        private var hasRestoredSavedWidths = false
        private var isApplyingProgrammaticResize = false
        private static let defaultsKey = "smartMainSplitWidths_v1"

        init(state: WorkspaceAppState) {
            self.state = state
        }

        deinit {
            if let m = clickMonitor { NSEvent.removeMonitor(m) }
            if let o = resizeObserver { NotificationCenter.default.removeObserver(o) }
        }

        func teardown() {
            if let m = clickMonitor {
                NSEvent.removeMonitor(m)
                clickMonitor = nil
            }
            if let o = resizeObserver {
                NotificationCenter.default.removeObserver(o)
                resizeObserver = nil
            }
        }

        func attachIfNeeded(from view: NSView) {
            guard let win = view.window else { return }
            let changedWindow = (window !== win)
            window = win
            unlockAllVerticalSplitViews(in: win)

            if changedWindow {
                teardown()
                clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    guard let self, self.handlePotentialDividerDoubleClick(event) else { return event }
                    return nil
                }
                resizeObserver = NotificationCenter.default.addObserver(
                    forName: NSSplitView.didResizeSubviewsNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] note in
                    guard let sv = note.object as? NSSplitView else { return }
                    MainActor.assumeIsolated {
                        guard let self,
                              sv.window === self.window,
                              sv.isVertical else { return }
                        self.unlockSplitViewController(for: sv)
                        self.persistMainWidthsIfAppropriate(from: sv)
                    }
                }
                if !hasRestoredSavedWidths {
                    hasRestoredSavedWidths = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        self?.restoreSavedMainWidths()
                    }
                }
            }
        }

        private func allVerticalSplitViews(in window: NSWindow) -> [NSSplitView] {
            guard let root = window.contentView else { return [] }
            var found: [NSSplitView] = []
            func walk(_ v: NSView) {
                if let sv = v as? NSSplitView, sv.isVertical {
                    found.append(sv)
                }
                for child in v.subviews { walk(child) }
            }
            walk(root)
            return found
        }

        private func unlockSplitViewController(for sv: NSSplitView) {
            guard let svc = sv.delegate as? NSSplitViewController else { return }
            for item in svc.splitViewItems {
                if item.maximumThickness != NSSplitViewItem.unspecifiedDimension && item.maximumThickness < 1800 {
                    item.maximumThickness = NSSplitViewItem.unspecifiedDimension
                }
            }
        }

        private func unlockAllVerticalSplitViews(in window: NSWindow) {
            for sv in allVerticalSplitViews(in: window) {
                unlockSplitViewController(for: sv)
            }
        }

        /// Identifies the main 3-column (or 4-column with inspector) `NSSplitView` and optional separate outer inspector `NSSplitView`.
        private func locateMainSplitViews() -> (primary: NSSplitView?, inspectorHost: NSSplitView?) {
            guard let win = window else { return (nil, nil) }
            let splits = allVerticalSplitViews(in: win).filter { !$0.isHidden && $0.bounds.width > 200 }
            // Primary split view is the NavigationSplitView's NSSplitViewController split with >= 3 arranged subviews
            let primary = splits.first(where: { ($0.delegate as? NSSplitViewController) != nil && $0.arrangedSubviews.count >= 3 })
                ?? splits.first(where: { ($0.delegate as? NSSplitViewController) != nil && $0.arrangedSubviews.count >= 2 })
            let inspectorHost: NSSplitView? = {
                if let primary, primary.arrangedSubviews.count >= 4 { return primary }
                // macOS `.inspector` often wraps the primary split view inside an outer 2-pane NSSplitViewController
                return splits.first(where: { sv in
                    sv !== primary
                        && (sv.delegate as? NSSplitViewController) != nil
                        && sv.arrangedSubviews.count == 2
                        && primary.map { sv.arrangedSubviews.first?.isDescendant(of: sv) == true && $0.isDescendant(of: sv) } ?? false
                })
            }()
            return (primary, inspectorHost)
        }

        private func visibleArrangedSubviews(of sv: NSSplitView) -> [NSView] {
            sv.arrangedSubviews.filter { !$0.isHidden && !sv.isSubviewCollapsed($0) && $0.frame.width > 1 }
        }

        private func handlePotentialDividerDoubleClick(_ event: NSEvent) -> Bool {
            guard event.clickCount == 2,
                  let win = window,
                  event.window === win else { return false }

            let (primary, inspectorHost) = locateMainSplitViews()
            let candidates = [primary, inspectorHost].compactMap { $0 }
            for sv in candidates {
                let pt = sv.convert(event.locationInWindow, from: nil)
                guard sv.bounds.insetBy(dx: -4, dy: 0).contains(pt) else { continue }
                let visible = visibleArrangedSubviews(of: sv)
                guard visible.count >= 2 else { continue }

                // Find if click landed within ±6pt of divider `i` (at right edge of visible[i])
                let allArranged = sv.arrangedSubviews
                for i in 0..<(visible.count - 1) {
                    let dividerX = visible[i].frame.maxX
                    if abs(pt.x - dividerX) <= 6.5 {
                        guard let realIdx = allArranged.firstIndex(where: { $0 === visible[i] }) else { continue }
                        unlockSplitViewController(for: sv)
                        if sv === inspectorHost && sv !== primary {
                            // Outer 2-pane inspector divider
                            fitInspectorDivider(in: sv, dividerIndex: realIdx)
                            return true
                        }
                        if visible.count >= 4 && i == visible.count - 2 {
                            fitInspectorDivider(in: sv, dividerIndex: realIdx)
                            return true
                        }
                        if i == 0 && visible.count >= 3 {
                            fitSidebarDivider(in: sv, dividerIndex: realIdx)
                            return true
                        }
                        fitMiddleDivider(in: sv, dividerIndex: realIdx, leftEdge: visible[i].frame.minX)
                        return true
                    }
                }
            }
            return false
        }

        func performFit(_ target: SmartSplitColumnTarget) {
            guard let win = window else { return }
            unlockAllVerticalSplitViews(in: win)
            let (primary, inspectorHost) = locateMainSplitViews()

            isApplyingProgrammaticResize = true
            defer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.isApplyingProgrammaticResize = false
                    if let primary { self?.persistMainWidthsIfAppropriate(from: primary) }
                }
            }

            if let primary {
                let visible = visibleArrangedSubviews(of: primary)
                let all = primary.arrangedSubviews
                if (target == .sidebar || target == .allMainColumns),
                   visible.count >= 3,
                   let idx0 = all.firstIndex(where: { $0 === visible[0] }) {
                    fitSidebarDivider(in: primary, dividerIndex: idx0)
                }
                if target == .middle || target == .allMainColumns {
                    let updatedVisible = visibleArrangedSubviews(of: primary)
                    let midVisIdx = updatedVisible.count >= 3 ? 1 : 0
                    if updatedVisible.count >= 2,
                       midVisIdx < updatedVisible.count - 1,
                       let realMidIdx = all.firstIndex(where: { $0 === updatedVisible[midVisIdx] }) {
                        fitMiddleDivider(in: primary, dividerIndex: realMidIdx, leftEdge: updatedVisible[midVisIdx].frame.minX)
                    }
                }
            }

            if (target == .inspector || target == .allMainColumns),
               state.showInspector,
               let inspSV = inspectorHost {
                let vis = visibleArrangedSubviews(of: inspSV)
                let all = inspSV.arrangedSubviews
                if vis.count >= 2,
                   let realIdx = all.firstIndex(where: { $0 === vis[vis.count - 2] }) {
                    fitInspectorDivider(in: inspSV, dividerIndex: realIdx)
                }
            }
        }

        private func fitSidebarDivider(in sv: NSSplitView, dividerIndex: Int) {
            let desired = state.idealSidebarWidth
            let maxPos = max(240, sv.bounds.width - 580)
            let pos = SmartColumnWidthEstimator.clampedDividerPosition(desiredPosition: desired, minPosition: 200, maxPosition: maxPos)
            sv.setPosition(pos, ofDividerAt: dividerIndex)
        }

        private func fitMiddleDivider(in sv: NSSplitView, dividerIndex: Int, leftEdge: CGFloat) {
            let desiredWidth = state.idealMiddleColumnWidth
            let desiredPos = leftEdge + desiredWidth
            let minPos = leftEdge + 260
            let reserveRight: CGFloat = (sv.arrangedSubviews.count >= 4 && state.showInspector) ? 580 : 320
            let maxPos = max(minPos, sv.bounds.width - reserveRight)
            let pos = SmartColumnWidthEstimator.clampedDividerPosition(desiredPosition: desiredPos, minPosition: minPos, maxPosition: maxPos)
            sv.setPosition(pos, ofDividerAt: dividerIndex)
        }

        private func fitInspectorDivider(in sv: NSSplitView, dividerIndex: Int) {
            let desiredInspWidth = state.idealInspectorWidth
            let desiredPos = sv.bounds.width - desiredInspWidth
            let minPos = max(320, sv.bounds.width - 760)
            let maxPos = max(minPos, sv.bounds.width - 250)
            let pos = SmartColumnWidthEstimator.clampedDividerPosition(desiredPosition: desiredPos, minPosition: minPos, maxPosition: maxPos)
            sv.setPosition(pos, ofDividerAt: dividerIndex)
        }

        private func persistMainWidthsIfAppropriate(from sv: NSSplitView) {
            guard !isApplyingProgrammaticResize,
                  let win = window, win.isVisible,
                  sv.bounds.width > 400 else { return }
            let (primary, inspectorHost) = locateMainSplitViews()
            var saved = (UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Double]) ?? [:]
            if sv === primary {
                let vis = visibleArrangedSubviews(of: sv)
                if vis.count >= 3 {
                    let w0 = vis[0].frame.width
                    let w1 = vis[1].frame.width
                    if w0 >= 190 && w0 <= 900 { saved["sidebar"] = Double(w0) }
                    if w1 >= 230 && w1 <= 1400 { saved["middle"] = Double(w1) }
                }
                if vis.count >= 4 {
                    let wInsp = vis[vis.count - 1].frame.width
                    if wInsp >= 240 && wInsp <= 900 { saved["inspector"] = Double(wInsp) }
                }
                UserDefaults.standard.set(saved, forKey: Self.defaultsKey)
            } else if sv === inspectorHost {
                let vis = visibleArrangedSubviews(of: sv)
                if vis.count >= 2 {
                    let wInsp = vis[vis.count - 1].frame.width
                    if wInsp >= 240 && wInsp <= 900 {
                        saved["inspector"] = Double(wInsp)
                        UserDefaults.standard.set(saved, forKey: Self.defaultsKey)
                    }
                }
            }
        }

        private func restoreSavedMainWidths() {
            guard let win = window, win.isVisible,
                  let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Double],
                  !saved.isEmpty else { return }
            unlockAllVerticalSplitViews(in: win)
            let (primary, inspectorHost) = locateMainSplitViews()
            isApplyingProgrammaticResize = true
            defer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.isApplyingProgrammaticResize = false
                }
            }
            if let primary {
                let vis = visibleArrangedSubviews(of: primary)
                let all = primary.arrangedSubviews
                if let sbW = saved["sidebar"], vis.count >= 3,
                   let idx0 = all.firstIndex(where: { $0 === vis[0] }) {
                    let pos = SmartColumnWidthEstimator.clampedDividerPosition(
                        desiredPosition: CGFloat(sbW), minPosition: 200, maxPosition: max(240, primary.bounds.width - 580)
                    )
                    primary.setPosition(pos, ofDividerAt: idx0)
                }
                if let midW = saved["middle"] {
                    let vis2 = visibleArrangedSubviews(of: primary)
                    if vis2.count >= 3, let idx1 = all.firstIndex(where: { $0 === vis2[1] }) {
                        let leftEdge = vis2[1].frame.minX
                        let pos = SmartColumnWidthEstimator.clampedDividerPosition(
                            desiredPosition: leftEdge + CGFloat(midW),
                            minPosition: leftEdge + 240,
                            maxPosition: max(leftEdge + 260, primary.bounds.width - 320)
                        )
                        primary.setPosition(pos, ofDividerAt: idx1)
                    }
                }
            }
            if let inspW = saved["inspector"], state.showInspector, let inspSV = inspectorHost {
                let vis = visibleArrangedSubviews(of: inspSV)
                let all = inspSV.arrangedSubviews
                if vis.count >= 2, let idx = all.firstIndex(where: { $0 === vis[vis.count - 2] }) {
                    let pos = SmartColumnWidthEstimator.clampedDividerPosition(
                        desiredPosition: inspSV.bounds.width - CGFloat(inspW),
                        minPosition: max(320, inspSV.bounds.width - 900),
                        maxPosition: max(320, inspSV.bounds.width - 250)
                    )
                    inspSV.setPosition(pos, ofDividerAt: idx)
                }
            }
        }
    }
}

/// Reusable AppKit divider helper for inner `HSplitView` panes (Saved Clip Studio & Cherry-Pick Workbench):
/// persists dragged left-column width, snaps on double-clicking the divider, and responds to 1-click "Fit Width".
struct SmartHSplitDividerHelper: NSViewRepresentable {
    let autosaveKey: String
    let minLeftWidth: CGFloat
    let minRightWidth: CGFloat
    let fitTrigger: Int
    let idealLeftWidthProvider: () -> CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(
            autosaveKey: autosaveKey,
            minLeftWidth: minLeftWidth,
            minRightWidth: minRightWidth,
            idealLeftWidthProvider: idealLeftWidthProvider
        )
    }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(from: v)
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.idealLeftWidthProvider = idealLeftWidthProvider
        context.coordinator.attachIfNeeded(from: nsView)
        if fitTrigger != context.coordinator.lastFitTrigger {
            context.coordinator.lastFitTrigger = fitTrigger
            DispatchQueue.main.async {
                context.coordinator.snapToIdealWidth()
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator {
        let autosaveKey: String
        let minLeftWidth: CGFloat
        let minRightWidth: CGFloat
        var idealLeftWidthProvider: () -> CGFloat
        var lastFitTrigger: Int = 0
        weak var splitView: NSSplitView?
        private var clickMonitor: Any?
        private var resizeObserver: NSObjectProtocol?
        private var hasRestored = false

        init(
            autosaveKey: String,
            minLeftWidth: CGFloat,
            minRightWidth: CGFloat,
            idealLeftWidthProvider: @escaping () -> CGFloat
        ) {
            self.autosaveKey = autosaveKey
            self.minLeftWidth = minLeftWidth
            self.minRightWidth = minRightWidth
            self.idealLeftWidthProvider = idealLeftWidthProvider
        }

        deinit {
            if let m = clickMonitor { NSEvent.removeMonitor(m) }
            if let o = resizeObserver { NotificationCenter.default.removeObserver(o) }
        }

        func teardown() {
            if let m = clickMonitor {
                NSEvent.removeMonitor(m)
                clickMonitor = nil
            }
            if let o = resizeObserver {
                NotificationCenter.default.removeObserver(o)
                resizeObserver = nil
            }
        }

        func attachIfNeeded(from view: NSView) {
            guard view.window != nil else { return }
            var cursor: NSView? = view.superview
            var found: NSSplitView? = nil
            while let cur = cursor {
                if let sv = cur as? NSSplitView, sv.isVertical {
                    found = sv
                    break
                }
                cursor = cur.superview
            }
            guard let sv = found, sv !== splitView else { return }
            teardown()
            splitView = sv

            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self,
                      event.clickCount == 2,
                      let sv = self.splitView,
                      let win = sv.window,
                      event.window === win,
                      sv.arrangedSubviews.count >= 2 else { return event }
                let pt = sv.convert(event.locationInWindow, from: nil)
                guard sv.bounds.insetBy(dx: -4, dy: 0).contains(pt) else { return event }
                let dividerX = sv.arrangedSubviews[0].frame.maxX
                if abs(pt.x - dividerX) <= 6.5 {
                    self.snapToIdealWidth()
                    return nil
                }
                return event
            }

            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification,
                object: sv,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let sv = self.splitView,
                          sv.window?.isVisible == true,
                          let first = sv.arrangedSubviews.first,
                          first.frame.width >= self.minLeftWidth else { return }
                    UserDefaults.standard.set(Double(first.frame.width), forKey: self.autosaveKey)
                }
            }

            if !hasRestored {
                hasRestored = true
                let saved = UserDefaults.standard.double(forKey: autosaveKey)
                if saved >= Double(minLeftWidth) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                        guard let self, let sv = self.splitView, sv.bounds.width > (self.minLeftWidth + self.minRightWidth) else { return }
                        let pos = SmartColumnWidthEstimator.clampedDividerPosition(
                            desiredPosition: CGFloat(saved),
                            minPosition: self.minLeftWidth,
                            maxPosition: sv.bounds.width - self.minRightWidth
                        )
                        sv.setPosition(pos, ofDividerAt: 0)
                    }
                }
            }
        }

        func snapToIdealWidth() {
            guard let sv = splitView, sv.arrangedSubviews.count >= 2, sv.bounds.width > (minLeftWidth + minRightWidth) else { return }
            let desired = idealLeftWidthProvider()
            let pos = SmartColumnWidthEstimator.clampedDividerPosition(
                desiredPosition: desired,
                minPosition: minLeftWidth,
                maxPosition: sv.bounds.width - minRightWidth
            )
            sv.setPosition(pos, ofDividerAt: 0)
            UserDefaults.standard.set(Double(pos), forKey: autosaveKey)
        }
    }
}

// MARK: - Left-Panel Inline Calendar (Shown Directly Below Search Bar in Sidebar)

private struct SidebarInlineCalendarView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var displayedMonth: Date = Date()
    @ViewState private var isExpanded: Bool = true

    private let cal = Calendar.current
    private let weekdays = ["S", "M", "T", "W", "T", "F", "S"]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                        Image(systemName: state.timeTravelDate == nil ? "calendar" : "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(state.timeTravelDate == nil ? Color.secondary : Color.accentColor)
                        Text(displayedMonth.formatted(.dateTime.month(.abbreviated).year()))
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                if state.timeTravelDate != nil {
                    Button("All Days") {
                        state.timeTravelDate = nil
                        state.inspectedRevision = nil
                        if let active = state.activeSessionId {
                            state.reloadActiveConversation(chatId: active)
                        }
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                HStack(spacing: 2) {
                    Button {
                        if let prev = cal.date(byAdding: .month, value: -1, to: displayedMonth) {
                            displayedMonth = prev
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption2)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)

                    Button {
                        if let next = cal.date(byAdding: .month, value: 1, to: displayedMonth) {
                            displayedMonth = next
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                }
            }

            if isExpanded {
                // Compact Time-Travel Mode Switch ("On Day" vs "As-Of")
                Picker("Mode", selection: $state.timeTravelMode) {
                    Text("On Day").tag(TimeTravelMode.onThisDay)
                    Text("Vault As-Of").tag(TimeTravelMode.libraryAsOfDay)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)

                // Weekday Header
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 22), spacing: 2), count: 7), spacing: 3) {
                    ForEach(Array(weekdays.enumerated()), id: \.offset) { _, sym in
                        Text(sym)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                    }

                    ForEach(Array(monthCells().enumerated()), id: \.offset) { _, dayDate in
                        if let dayDate {
                            let dayNum = cal.component(.day, from: dayDate)
                            let comps = cal.dateComponents([.year, .month, .day], from: dayDate)
                            let hasActivity = state.activeDaySet.contains(comps)
                            let isSelected = state.timeTravelDate.map { cal.isDate($0, inSameDayAs: dayDate) } ?? false
                            let isToday = cal.isDateInToday(dayDate)

                            Button {
                                if isSelected {
                                    state.timeTravelDate = nil
                                    state.inspectedRevision = nil
                                    if let active = state.activeSessionId {
                                        state.reloadActiveConversation(chatId: active)
                                    }
                                } else {
                                    state.timeTravelDate = dayDate
                                    if let first = state.displayedSessions.first {
                                        let hit = state.vault.timeTravelSessions(on: dayDate, mode: state.timeTravelMode)
                                            .first(where: { $0.session.id == first.id })
                                        state.selectSession(first.id, jumpToNode: hit?.jumpToNodeId, revision: hit?.revisionAtDay)
                                    }
                                }
                            } label: {
                                VStack(spacing: 1) {
                                    Text("\(dayNum)")
                                        .font(.system(size: 10.5, weight: (isSelected || hasActivity) ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? Color.white : (hasActivity ? Color.primary : Color.secondary))
                                    Circle()
                                        .fill(isSelected ? Color.white : (hasActivity ? Color.accentColor : Color.clear))
                                        .frame(width: 3.5, height: 3.5)
                                }
                                .frame(maxWidth: .infinity, minHeight: 23)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(isSelected ? Color.accentColor : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(isToday && !isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        } else {
                            Color.clear.frame(height: 23)
                        }
                    }
                }
            } else if let sel = state.timeTravelDate {
                Text("Filtered to \(sel.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .onChange(of: state.timeTravelDate) { _, newDate in
            if let newDate {
                displayedMonth = newDate
            }
        }
    }

    private func monthCells() -> [Date?] {
        let comps = cal.dateComponents([.year, .month], from: displayedMonth)
        guard let firstOfMonth = cal.date(from: comps),
              let range = cal.range(of: .day, in: .month, for: firstOfMonth) else { return [] }
        let firstWeekday = cal.component(.weekday, from: firstOfMonth) // 1 = Sun ... 7 = Sat
        let leadingBlanks = max(0, firstWeekday - 1)
        var cells: [Date?] = Array(repeating: nil, count: leadingBlanks)
        for day in range {
            cells.append(cal.date(byAdding: .day, value: day - 1, to: firstOfMonth))
        }
        return cells
    }
}

// MARK: - Calendar Time-Travel Popover

private struct TimeTravelCalendarPopover: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var pickerDate: Date = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Travel Back in Time", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                if state.timeTravelDate != nil {
                    Button("Today") {
                        state.timeTravelDate = nil
                        state.inspectedRevision = nil
                        state.showCalendarPopover = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Picker("Mode", selection: $state.timeTravelMode) {
                ForEach(TimeTravelMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(state.timeTravelMode == .onThisDay
                 ? "Shows every conversation with messages on the selected date and jumps right to that day."
                 : "Reconstructs your vault and each conversation's exact version as saved on that date.")
                .font(.caption)
                .foregroundStyle(.secondary)

            DatePicker(
                "Select Date",
                selection: $pickerDate,
                in: ...Date(),
                displayedComponents: [.date]
            )
            .datePickerStyle(.graphical)
            .labelsHidden()
            .onChange(of: pickerDate) { _, newDate in
                state.timeTravelDate = newDate
            }

            HStack {
                Button("Show \(pickerDate.formatted(date: .abbreviated, time: .omitted))") {
                    state.timeTravelDate = pickerDate
                    state.showCalendarPopover = false
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                let activeCount = state.activeDaySet.count
                Text("\(activeCount) active day\(activeCount == 1 ? "" : "s") indexed")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            if let existing = state.timeTravelDate { pickerDate = existing }
        }
    }
}

// MARK: - Conversation Detail Canvas

private struct ConversationCanvasView: View {
    @Bindable var state: WorkspaceAppState
    let session: ChatSessionSummary

    private var activeRevisionForDiff: ChatRevision? {
        state.inspectedRevision ?? state.currentRevisions.first
    }

    private var diffBadges: [String: TurnDiffBadge] {
        guard let rev = activeRevisionForDiff else { return [:] }
        return VaultStore.computeDiffBadges(revision: rev, revisions: state.currentRevisions, allNodes: state.currentNodeDAG)
    }

    private var providerContributors: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for m in state.currentMessages where !m.isUser {
            let key = ProviderIdentityStyle.shortProviderName(m.modelOrProvider)
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        return order.map { ($0, counts[$0] ?? 0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Live Concierge Action Toast (when Concierge operated the app on user's behalf)
            if let banner = state.lastConciergeBanner {
                HStack(spacing: 8) {
                    Image(systemName: "steeringwheel.circle.fill")
                        .foregroundStyle(.green)
                    Text("Concierge: \(banner)")
                        .font(.caption.weight(.medium))
                    Spacer()
                    if !state.conciergeUndoStack.isEmpty {
                        Button("Undo") {
                            state.undoLastConciergeAction()
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                    Button {
                        state.lastConciergeBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.10))
                Divider()
            }

            // Multi-Provider Speaker Legend Bar (shown whenever 2+ AI providers contributed to this thread!)
            if providerContributors.count > 1 {
                HStack(spacing: 8) {
                    Image(systemName: "person.2.wave.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Speakers in this chat:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(providerContributors, id: \.name) { item in
                        let color = ProviderIdentityStyle.tint(for: item.name)
                        HStack(spacing: 4) {
                            Circle().fill(color).frame(width: 7, height: 7)
                            Text("\(item.name) (\(item.count))")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(color.opacity(0.12), in: Capsule())
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.03))
                Divider()
            }

            // Revision / Time-Travel Banner
            if let rev = state.inspectedRevision {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Viewing version from \(rev.capturedDate.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout.weight(.semibold))
                        Text(rev.summaryLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Highlight changes", isOn: $state.showChangeDiffs)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Button("Return to Latest") {
                        state.inspectedRevision = nil
                        state.reloadActiveConversation(chatId: session.id)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                Divider()
            }

            // Missing Attachments / Replyless Repair Banner
            if session.missingAttachmentCount > 0 || session.isReplyless {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(session.isReplyless
                         ? "Saved by an older version without assistant replies."
                         : "\(session.missingAttachmentCount) attachment\(session.missingAttachmentCount == 1 ? "" : "s") missing offline — inspect in Files (⌥⌘I) to retry or link a local copy.")
                        .font(.callout)
                    Spacer()
                    Button("Open Files Inspector") {
                        state.inspectorTab = .files
                        state.showInspector = true
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.yellow.opacity(0.10))
                Divider()
            }

            // Inline Find-in-Chat Bar (Keyword + Sentence-Level Semantic Search & Auto-Search from Clips)
            if state.showInChatSearchBar {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("Find keyword or meaning in this chat…", text: $state.inChatSearchQuery)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit {
                            if state.inChatMatches.isEmpty {
                                state.performInChatSearch()
                            } else {
                                state.stepInChatMatch(delta: 1)
                            }
                        }
                        .onChange(of: state.inChatSearchQuery) { _, _ in
                            state.performInChatSearch(preferringNodeId: state.focusedJumpNodeId)
                        }

                    // Match Counter + Prev/Next Stepper
                    if !state.inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if state.inChatMatches.isEmpty {
                            Text("0 matches")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(state.activeInChatMatchIndex + 1) of \(state.inChatMatches.count)")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(.primary)
                        }

                        HStack(spacing: 2) {
                            Button {
                                state.stepInChatMatch(delta: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.inChatMatches.isEmpty)
                            .help("Previous match in chat")

                            Button {
                                state.stepInChatMatch(delta: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.inChatMatches.isEmpty)
                            .help("Next match in chat")
                        }
                    }

                    // Match Mode (Exact + Meaning / Exact / Meaning)
                    Picker("Mode", selection: $state.inChatSearchMode) {
                        ForEach(SearchMatchMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 132)
                    .controlSize(.small)
                    .onChange(of: state.inChatSearchMode) { _, _ in
                        state.performInChatSearch(preferringNodeId: state.focusedJumpNodeId)
                    }

                    // Speaker Scope (All / What I Said / AI / Files)
                    Picker("Speaker", selection: $state.inChatSearchSpeaker) {
                        ForEach(SearchSpeakerFilter.allCases) { sp in
                            Text(sp.rawValue).tag(sp)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 122)
                    .controlSize(.small)
                    .onChange(of: state.inChatSearchSpeaker) { _, _ in
                        state.performInChatSearch(preferringNodeId: state.focusedJumpNodeId)
                    }

                    // One-Click Save In-Chat Matches as a Pruned Clip
                    if !state.inChatMatches.isEmpty {
                        Button {
                            let hits = InChatSearchEngine.buildSearchHits(
                                from: state.inChatMatches,
                                in: session,
                                messages: state.currentMessages
                            )
                            var flt = SearchFilter()
                            flt.mode = state.inChatSearchMode
                            flt.speaker = state.inChatSearchSpeaker
                            state.activeSheet = .saveClipFromHits(hits, state.inChatSearchQuery, flt)
                        } label: {
                            Label("Save Clip…", systemImage: "bookmark.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("Save this chat with matched turns highlighted & unnecessary chatter pruned as a reusable Clip")
                    }

                    Button {
                        state.clearInChatSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close Find-in-Chat bar")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.06))
                Divider()
            }

            // Scrollable Message Stream (or Quick Visual Capture Starter when session is brand-new)
            if state.currentMessages.isEmpty {
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "viewfinder.rectangular")
                        .font(.system(size: 42))
                        .foregroundStyle(.tint)
                    Text("Ask Anything with a Screen Portion or Camera Photo")
                        .font(.title3.bold())
                    Text("Drag across any portion of any Mac display, snap a photo from your Mac, USB, or iPhone Continuity Camera, or type a question below.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 500)

                    HStack(spacing: 10) {
                        Button {
                            state.captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)
                        } label: {
                            Label("Select Screen Portion (⇧⌘2)", systemImage: "viewfinder.rectangular")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            state.activeSheet = .screenStudio(.activeQueryComposer)
                        } label: {
                            Label("Screen Studio…", systemImage: "display.2")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            state.activeSheet = .cameraStudio(.activeQueryComposer)
                        } label: {
                            Label("Take Camera Photo (⌥⌘C)", systemImage: "camera")
                        }
                        .buttonStyle(.bordered)

                        if MacScreenCaptureService.clipboardContainsImage() {
                            Button {
                                state.pasteClipboardImage(destination: .activeQueryComposer)
                            } label: {
                                Label("Paste Clipboard Image", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(state.currentMessages) { message in
                                MessageBubbleView(
                                    state: state,
                                    message: message,
                                    badge: diffBadges[message.nodeId] ?? .unchanged,
                                    showDiffHighlight: state.showChangeDiffs && (state.currentRevisions.count > 1 || state.inspectedRevision != nil)
                                )
                                .id(message.nodeId)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 18)
                    }
                    .textSelection(.enabled)
                    .task(id: state.pendingJumpTarget?.id) {
                        guard let target = state.pendingJumpTarget,
                              target.chatId == session.id,
                              let targetNode = target.nodeId else { return }
                        // Yield briefly so LazyVStack materializes target rows after mounting from SavedClipDetailView
                        try? await Task.sleep(for: .milliseconds(70))
                        await MainActor.run {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(targetNode, anchor: .center)
                            }
                            if state.scrollToNodeId == targetNode {
                                state.scrollToNodeId = nil
                            }
                        }
                    }
                    .task(id: state.scrollToNodeId) {
                        guard let target = state.scrollToNodeId else { return }
                        try? await Task.sleep(for: .milliseconds(40))
                        await MainActor.run {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(target, anchor: .center)
                            }
                            if state.scrollToNodeId == target {
                                state.scrollToNodeId = nil
                            }
                        }
                    }
                }
            }

            Divider()

            // Unified Follow-Up & Voice Conversation Bar
            FollowUpComposerBar(state: state, session: session)
        }
        .navigationTitle(session.title)
        .navigationSubtitle("\(state.currentMessages.count) messages · \(session.savedAttachmentCount) saved files\(session.revisionCount > 1 ? " · \(session.revisionCount) versions" : "")")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if state.showInChatSearchBar {
                        state.clearInChatSearch()
                    } else {
                        state.openInChatSearch()
                    }
                } label: {
                    Label("Find in Chat", systemImage: "magnifyingglass")
                }
                .tint(state.showInChatSearchBar ? .accentColor : nil)
                .help("Search keywords or meaning inside this conversation (⌘F)")

                Button {
                    state.activeSheet = .concierge
                } label: {
                    Label(
                        state.conciergeDriveEnabled ? "Concierge (Driving)" : "Concierge",
                        systemImage: state.conciergeDriveEnabled ? "steeringwheel.circle.fill" : "sparkles"
                    )
                }
                .tint(state.conciergeDriveEnabled ? .green : nil)
                .help("Ask how to use any feature, or enable 'Drive App for Me' so Concierge operates the app for you (⇧⌘/)")

                Button {
                    state.activeSheet = .geminiHub(0)
                } label: {
                    Label("Gemini", systemImage: "sparkles.rectangle.stack")
                }
                .help("2-Click Google Gemini Setup, Signed-In Web Companion & Gemini Chat Sync (⇧⌘G)")

                Button {
                    state.activeSheet = .zcodeHub(0)
                } label: {
                    Label("ZCode", systemImage: "hammer")
                }
                .help("Import or Export ZCode Projects, Tasks, Subagents & Attached Files (⇧⌘Z)")

                if session.sourceKind == .zai {
                    Button {
                        if let url = URL(string: "https://chat.z.ai/c/\(session.id)") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label("Open Online", systemImage: "arrow.up.right.square")
                    }
                    .help("Open this chat on chat.z.ai in \(BrowserAuth.systemDefaultBrowserName())")
                } else if let ws = session.workspacePath, !ws.isEmpty, FileManager.default.fileExists(atPath: ws) {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: ws))
                    } label: {
                        Label("Project Folder", systemImage: "folder")
                    }
                    .help("Reveal ZCode project folder (\(ws)) in Finder")
                }

                Button {
                    state.activeSheet = .cherryPickWorkbench
                } label: {
                    Label(
                        state.cherryPickBasket.isEmpty ? "Cherry-Pick" : "Picked (\(state.cherryPickBasket.count))",
                        systemImage: state.cherryPickBasket.isEmpty ? "tray.and.arrow.down" : "tray.full.fill"
                    )
                }
                .tint(state.cherryPickBasket.isEmpty ? nil : .accentColor)
                .help("Combine hand-picked messages, code, photos, and PDFs from any conversations and ask any AI (⇧⌘B)")

                Button {
                    state.activeSheet = .compact([session])
                } label: {
                    Label("Compact Chat", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .help("Shrink this conversation to save tokens for faster, sharper follow-ups")

                Button {
                    state.activeSheet = .phoneCompanion
                } label: {
                    Label("Phone Voice", systemImage: "iphone.radiowaves.left.and.right")
                }
                .help("Talk to your conversations from your phone (QR companion or phone call)")

                Button {
                    state.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .help("Show or hide Files, Version History, and Chat Info (⌥⌘I)")
            }
        }
    }
}

// MARK: - Message Bubble View (Selectable, Monospace Code, Diffs, Branch Switcher, Quick Look)

private struct MessageBubbleView: View {
    @Bindable var state: WorkspaceAppState
    let message: MessageNode
    let badge: TurnDiffBadge
    let showDiffHighlight: Bool
    @ViewState private var showPreviousEdit = false
    @ViewState private var copiedCodeIndex: Int? = nil

    private var nodeMatches: [InChatMatch] {
        state.inChatMatches.filter { $0.nodeId == message.nodeId }
    }

    private var activeFocusedMatch: InChatMatch? {
        guard state.inChatMatches.indices.contains(state.activeInChatMatchIndex) else { return nil }
        let m = state.inChatMatches[state.activeInChatMatchIndex]
        return m.nodeId == message.nodeId ? m : nil
    }

    private var isFocusedJumpBubble: Bool {
        activeFocusedMatch != nil || state.focusedJumpNodeId == message.nodeId
    }

    private var primarySemanticSentence: String? {
        if let active = activeFocusedMatch, active.kind == .semanticSentence {
            return active.matchedPhrase
        }
        return nodeMatches.first(where: { $0.kind == .semanticSentence })?.matchedPhrase
    }

    var body: some View {
        HStack {
            if message.isUser { Spacer(minLength: 48) }

            VStack(alignment: .leading, spacing: 8) {
                // Header: Color-Coded Provider Pill, Timestamp, Diff Pills & `< 2 of 3 >` Branch Switcher
                HStack(spacing: 8) {
                    if message.isUser {
                        Label("You", systemImage: headerIcon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        let pColor = ProviderIdentityStyle.tint(for: message.modelOrProvider)
                        HStack(spacing: 4) {
                            Image(systemName: headerIcon)
                            Text(message.modelOrProvider)
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(pColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(pColor)
                    }

                    if let dt = message.date {
                        Text(dt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    if showDiffHighlight {
                        diffPillView
                    } else if case .alternateBranch(let idx, let total, let siblings) = badge {
                        branchSwitcher(index: idx, total: total, siblings: siblings)
                    }

                    if isFocusedJumpBubble, let origin = state.focusedJumpOriginLabel, !origin.isEmpty {
                        Label(origin, systemImage: "scope")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.20), in: Capsule())
                            .foregroundStyle(.orange)
                    } else if let sem = nodeMatches.first(where: { $0.kind == .semanticSentence }), let score = sem.semanticScore {
                        Text("Related meaning · \(Int(round(score * 100)))%")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.mint.opacity(0.22), in: Capsule())
                            .foregroundStyle(.teal)
                    } else if let attHit = nodeMatches.first(where: { $0.kind == .attachmentText }) {
                        Label("Matched in \(attHit.matchedAttachmentName ?? "file")", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }

                    Spacer(minLength: 4)

                    // Second Opinion (Cross-Provider Peer Review) on any Assistant Reply
                    if !message.isUser {
                        Button {
                            if let sess = state.vault.fetchSession(id: message.chatId) {
                                state.openPeerReview(for: message, in: sess)
                            }
                        } label: {
                            Label("Second Opinion", systemImage: "checkmark.bubble")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("Have another AI provider review, fact-check, or improve this response")
                    }

                    // One-Click Cherry-Pick Toggle
                    let picked = state.isMessageInBasket(message.nodeId)
                    Button {
                        let title = state.vault.fetchSession(id: message.chatId)?.title ?? "Conversation"
                        state.toggleMessageInBasket(message, chatTitle: title)
                    } label: {
                        Label(picked ? "Picked" : "Pick", systemImage: picked ? "checkmark.circle.fill" : "plus.circle")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(picked ? Color.accentColor : Color.secondary)
                    .help(picked ? "Remove this turn from your Cherry-Pick Basket" : "Add this turn to your Cherry-Pick Basket to ask any AI")

                    Menu {
                        Button(picked ? "Remove from Cherry-Pick Basket" : "Add Turn to Cherry-Pick Basket") {
                            let title = state.vault.fetchSession(id: message.chatId)?.title ?? "Conversation"
                            state.toggleMessageInBasket(message, chatTitle: title)
                        }
                        if !message.isUser {
                            Button("Review Response with Another AI…") {
                                if let sess = state.vault.fetchSession(id: message.chatId) {
                                    state.openPeerReview(for: message, in: sess)
                                }
                            }
                        }
                        Divider()
                        Button("Continue Conversation From Here") {
                            state.branchFromNode = message
                        }
                        Button("Copy Message Text") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.text, forType: .string)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 20)
                }

                // Previous Edited Text Disclosure (When Viewing Diffs)
                if showPreviousEdit, case .edited(let previousText) = badge {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Previous version:")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(previousText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                // Assistant Reasoning Disclosure
                if !message.thinking.isEmpty {
                    DisclosureGroup("Model reasoning (\(message.thinking.count) chars)") {
                        Text(message.thinking.prefix(3_000))
                            .font(.system(size: 12.5 * state.textScaleMultiplier))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                // Segmented Markdown Body + Monospace Code Fences
                segmentsView

                if !message.toolsSummary.isEmpty {
                    Label("Tools used: \(message.toolsSummary)", systemImage: "wrench.and.screwdriver")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Inline Attachments
                if !message.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.attachments) { att in
                            InlineAttachmentCard(state: state, attachment: att)
                        }
                    }
                }

                // Provider & Cherry-Picked Context Provenance Annotations ("Who said what & based on which pieces")
                if !message.isUser, let provenance = message.provenance, !provenance.sources.isEmpty {
                    ProvenanceAttributionCard(state: state, provenance: provenance)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: 760, alignment: .leading)
            .background(bubbleBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(bubbleBorderColor, lineWidth: isFocusedJumpBubble ? 2.2 : 1)
            )

            if !message.isUser { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder
    private var segmentsView: some View {
        let segments = ConversationCompactor.splitMarkdownSegments(message.text)
        let activeQuery = state.showInChatSearchBar ? state.inChatSearchQuery : ""
        let semSent = primarySemanticSentence
        let hasHighlight = !activeQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || semSent != nil
        ForEach(segments.indices, id: \.self) { idx in
            let seg = segments[idx]
            if seg.isCode {
                codeSegmentCard(idx: idx, language: seg.language, code: seg.text, highlightQuery: hasHighlight ? activeQuery : "")
            } else if hasHighlight {
                Text(InChatSearchEngine.highlightedAttributedString(
                    for: seg.text,
                    query: activeQuery,
                    semanticSentence: semSent,
                    isFocusedBubble: isFocusedJumpBubble
                ))
                .font(.system(size: 14.5 * state.textScaleMultiplier))
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(seg.text)
                    .font(.system(size: 14.5 * state.textScaleMultiplier))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func codeSegmentCard(idx: Int, language: String, code: String, highlightQuery: String = "") -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    let title = state.vault.fetchSession(id: message.chatId)?.title ?? "Conversation"
                    state.addCodeSnippetToBasket(
                        chatId: message.chatId,
                        chatTitle: title,
                        nodeId: message.nodeId,
                        language: language,
                        code: code
                    )
                } label: {
                    Label("Pick", systemImage: "plus.circle")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("Add this code block to your Cherry-Pick Basket")

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copiedCodeIndex = idx
                } label: {
                    Label(copiedCodeIndex == idx ? "Copied" : "Copy",
                          systemImage: copiedCodeIndex == idx ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05))

            ScrollView(.horizontal, showsIndicators: true) {
                if !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(InChatSearchEngine.highlightedAttributedString(
                        for: code,
                        query: highlightQuery,
                        semanticSentence: nil,
                        isFocusedBubble: isFocusedJumpBubble
                    ))
                    .font(.system(size: 12.5 * state.textScaleMultiplier, design: .monospaced))
                    .padding(10)
                } else {
                    Text(code)
                        .font(.system(size: 12.5 * state.textScaleMultiplier, design: .monospaced))
                        .padding(10)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private var headerIcon: String {
        switch message.origin {
        case .voiceTurn, .phoneCall: return "waveform"
        case .peerReview: return "checkmark.seal.fill"
        case .cherryPickSynthesis: return "tray.full.fill"
        case .localFollowUp: return message.isUser ? "person.fill" : "sparkles"
        case .geminiSync: return message.isUser ? "person" : "sparkles.rectangle.stack"
        case .zcodeImport: return message.isUser ? "person.fill" : "hammer.fill"
        case .zaiSync: return message.isUser ? "person" : "cpu"
        }
    }

    private var bubbleBackground: Color {
        if isFocusedJumpBubble {
            return Color.orange.opacity(0.09)
        }
        if !nodeMatches.isEmpty {
            return Color.yellow.opacity(0.07)
        }
        if message.isUser {
            return Color.accentColor.opacity(0.11)
        }
        return Color(nsColor: .controlBackgroundColor)
    }

    private var bubbleBorderColor: Color {
        if isFocusedJumpBubble {
            return Color.orange.opacity(0.85)
        }
        if !nodeMatches.isEmpty {
            return Color.yellow.opacity(0.65)
        }
        if showDiffHighlight {
            switch badge {
            case .addedInRevision: return Color.green.opacity(0.45)
            case .edited: return Color.orange.opacity(0.45)
            default: break
            }
        }
        return Color.primary.opacity(0.09)
    }

    @ViewBuilder
    private var diffPillView: some View {
        switch badge {
        case .addedInRevision:
            Text("New")
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.green.opacity(0.18), in: Capsule())
                .foregroundStyle(.green)
        case .edited:
            Button {
                showPreviousEdit.toggle()
            } label: {
                Text(showPreviousEdit ? "Hide previous" : "Edited · View previous")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
        case .alternateBranch(let idx, let total, let siblings):
            branchSwitcher(index: idx, total: total, siblings: siblings)
        case .unchanged:
            EmptyView()
        }
    }

    private func branchSwitcher(index: Int, total: Int, siblings: [String]) -> some View {
        HStack(spacing: 3) {
            Button {
                let prev = siblings[max(0, index - 2)]
                try? state.vault.switchActiveBranch(chatId: message.chatId, targetNodeId: prev)
                state.reloadVaultMetadata()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(index <= 1)
            Text("\(index)/\(total)")
            Button {
                let next = siblings[min(siblings.count - 1, index)]
                try? state.vault.switchActiveBranch(chatId: message.chatId, targetNodeId: next)
                state.reloadVaultMetadata()
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(index >= total)
        }
        .font(.caption2.monospacedDigit())
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .help("Switch between regenerated replies or follow-up branches")
    }
}

// MARK: - Inline Attachment Card (Async Thumbnail, Audio Player, Quick Look)

private struct InlineAttachmentCard: View {
    @Bindable var state: WorkspaceAppState
    let attachment: AttachmentRecord
    @ViewState private var thumbnail: NSImage? = nil
    @ViewState private var audioPlayer: AVAudioPlayer? = nil
    @ViewState private var isPlayingAudio = false

    private var fileURL: URL? {
        let snap = state.sessionById[attachment.chatId]?.latestSnapshotFolder
        return attachment.resolvedFileURL(backupRoot: state.vault.backupRootURL, snapshotFolder: snap)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if attachment.category == .image, let thumbnail, let url = fileURL {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 360, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture {
                        state.quickLookURL = url
                    }
                    .help("Click to preview in Quick Look")
            }

            HStack(spacing: 10) {
                Image(systemName: iconForCategory(attachment.category))
                    .foregroundStyle(attachment.isAvailableOffline ? Color.accentColor : Color.orange)

                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        let bytes = max(attachment.actualSize, attachment.declaredSize)
                        if bytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        }
                        Text(attachment.isAvailableOffline ? "On This Mac" : "Missing Offline")
                            .foregroundStyle(attachment.isAvailableOffline ? .green : .orange)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if let url = fileURL {
                    if attachment.category == .audio {
                        Button {
                            toggleAudio(url: url)
                        } label: {
                            Image(systemName: isPlayingAudio ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                    }

                    Button("Preview") {
                        state.quickLookURL = url
                    }
                    .controlSize(.small)

                    let attPicked = state.isAttachmentInBasket(attachment.id)
                    Button {
                        state.toggleAttachmentInBasket(attachment)
                    } label: {
                        Label(attPicked ? "Picked" : "Pick", systemImage: attPicked ? "checkmark.circle.fill" : "plus.circle")
                    }
                    .controlSize(.small)
                    .help("Add this photo/PDF/file to your Cherry-Pick Basket")

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .controlSize(.small)
                    .help("Show in Finder")
                } else {
                    Button("Retry") {
                        state.retryAttachment(attachment)
                    }
                    .controlSize(.small)
                    Button("Link File…") {
                        state.linkLocalFileForAttachment(attachment)
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                (state.focusedJumpAttachmentId == attachment.id || state.inChatMatches.contains(where: { $0.matchedAttachmentId == attachment.id }))
                    ? Color.orange.opacity(0.14)
                    : Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        (state.focusedJumpAttachmentId == attachment.id || state.inChatMatches.contains(where: { $0.matchedAttachmentId == attachment.id }))
                            ? Color.orange.opacity(0.85)
                            : Color.clear,
                        lineWidth: 1.5
                    )
            )
        }
        .task(id: fileURL) {
            if attachment.category == .image, let url = fileURL {
                thumbnail = await AsyncThumbnailCache.shared.thumbnail(for: url, maxPixelSize: 720)
            }
        }
    }

    private func toggleAudio(url: URL) {
        if isPlayingAudio {
            audioPlayer?.stop()
            isPlayingAudio = false
            return
        }
        if let player = try? AVAudioPlayer(contentsOf: url) {
            audioPlayer = player
            player.play()
            isPlayingAudio = true
        }
    }

    private func iconForCategory(_ cat: AttachmentCategory) -> String {
        switch cat {
        case .image: return "photo"
        case .document: return "doc.richtext"
        case .spreadsheet: return "tablecells"
        case .archive: return "doc.zipper"
        case .audio: return "waveform"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .all, .other: return "doc"
        }
    }
}

// MARK: - Unified Bottom Follow-Up, Screen Portion & Multi-Camera Query Bar

private struct FollowUpComposerBar: View {
    @Bindable var state: WorkspaceAppState
    let session: ChatSessionSummary
    @ViewState private var editingAttachmentIndex: Int? = nil
    @ViewState private var isDropTargeted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Cherry-Pick Basket Ready Strip
            if !state.cherryPickBasket.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "tray.full.fill")
                        .foregroundStyle(.tint)
                    Text("\(state.cherryPickBasket.count) piece\(state.cherryPickBasket.count == 1 ? "" : "s") cherry-picked across your chats")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button("Ask Any AI…") {
                        state.activeSheet = .cherryPickWorkbench
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    Button("Clear") {
                        state.cherryPickBasket.removeAll()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            // Active Live Voice Pill
            if state.voice.isActive {
                HStack(spacing: 12) {
                    Image(systemName: state.voice.state == .speaking ? "speaker.wave.3.fill" : "waveform.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .symbolEffect(.pulse, isActive: state.voice.state == .listening || state.voice.state == .speaking)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(voiceHeadline)
                            .font(.callout.weight(.semibold))
                        Text(state.voice.liveTranscript.isEmpty
                             ? "Speak naturally — pausing sends your question; speaking interrupts playback."
                             : state.voice.liveTranscript)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    if !state.voice.liveTranscript.isEmpty && state.voice.state == .listening {
                        Button("Send Now") {
                            state.voice.sendCurrentTranscriptNow()
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }

                    Button {
                        state.voice.toggleMute()
                    } label: {
                        Image(systemName: state.voice.isMuted ? "mic.slash.fill" : "mic.fill")
                    }
                    .controlSize(.small)

                    Button("End Voice") {
                        state.voice.stopVoiceConversation()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            }

            // "Continue From Earlier Message" Indicator
            if let branchNode = state.branchFromNode {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.branch")
                        .foregroundStyle(.tint)
                    Text("Branching from earlier turn: \"\(branchNode.text.prefix(60))…\"")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Use Latest Turn") {
                        state.branchFromNode = nil
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            // Rich Visual Thumbnail Strip for Attached Screenshots, Camera Photos & Files
            if !state.attachedFollowUpFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(state.attachedFollowUpFiles.enumerated()), id: \.element.path) { idx, url in
                            ComposerAttachmentChip(
                                url: url,
                                onPreview: { state.quickLookURL = url },
                                onCropEdit: { editingAttachmentIndex = idx },
                                onRemove: {
                                    state.attachedFollowUpFiles.removeAll { $0 == url }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let err = state.followUpError {
                HStack {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dismiss") { state.followUpError = nil }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }

            // Main Input Row: File + Screenshot Portion/Display Menu + Any Camera + Prompt + Provider + Voice + Send
            HStack(alignment: .bottom, spacing: 7) {
                Button {
                    pickLocalAttachment()
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.title3)
                }
                .buttonStyle(.plain)
                .help("Attach local files, photos, or PDFs from this Mac")

                // Multi-Display Screen Capture Menu (Crosshair Portion, Single Window, Specific Display, Studio, Clipboard)
                Menu {
                    Button {
                        state.captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)
                    } label: {
                        Label("Select Portion of Any Display (Crosshair)", systemImage: "viewfinder.rectangular")
                    }

                    Button {
                        state.captureScreenPortionForQuery(mode: .singleWindow, destination: .activeQueryComposer)
                    } label: {
                        Label("Snap Single Window", systemImage: "macwindow")
                    }

                    let displays = MacScreenCaptureService.connectedDisplays()
                    if !displays.isEmpty {
                        Divider()
                        ForEach(displays) { disp in
                            Button {
                                state.captureFullDisplayForQuery(disp, destination: .activeQueryComposer)
                            } label: {
                                Label("Capture Entire \(disp.menuTitle)", systemImage: "display")
                            }
                        }
                    }

                    Divider()

                    Button {
                        state.activeSheet = .screenStudio(.activeQueryComposer)
                    } label: {
                        Label("Screen Studio (Preview & Crop Display)…", systemImage: "crop")
                    }

                    if MacScreenCaptureService.clipboardContainsImage() {
                        Button {
                            state.pasteClipboardImage(destination: .activeQueryComposer)
                        } label: {
                            Label("Paste Image from Clipboard", systemImage: "doc.on.clipboard")
                        }
                    }
                } label: {
                    Image(systemName: "viewfinder.rectangular")
                        .font(.callout)
                } primaryAction: {
                    // Clicking the main button immediately starts native crosshair portion selection!
                    state.captureScreenPortionForQuery(mode: .portionCrosshair, destination: .activeQueryComposer)
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Click to drag-select any portion of any Mac display (⇧⌘2), or click the arrow for Window, Full Display, or Clipboard")

                // Multi-Camera Capture Button (Built-in, Continuity Camera iPhone/iPad, Desk View, USB)
                Button {
                    state.activeSheet = .cameraStudio(.activeQueryComposer)
                } label: {
                    Image(systemName: "camera")
                        .font(.callout)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Take a photo with your Mac camera, iPhone Continuity Camera, Desk View, or any USB camera (⌥⌘C)")

                TextField(
                    state.attachedFollowUpFiles.isEmpty
                        ? "Ask a follow-up, capture screen (⇧⌘2), or snap camera (⌥⌘C)…"
                        : "Ask anything about your capture (or press Return to analyze)…",
                    text: $state.followUpDraft,
                    axis: .vertical
                )
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if !NSEvent.modifierFlags.contains(.shift) {
                        Task { _ = await state.sendFollowUpQuestion() }
                    }
                }

                // Provider Selector Pill
                Picker("", selection: $state.providerSettings.preferredProvider) {
                    ForEach(FollowUpProviderKind.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .labelsHidden()
                .frame(width: 185)
                .onChange(of: state.providerSettings.preferredProvider) { _, _ in
                    LocalSecretVault.saveProviderSettings(state.providerSettings)
                }

                // Native Voice Button
                Button {
                    if state.voice.isActive {
                        state.voice.stopVoiceConversation()
                    } else {
                        Task {
                            await state.voice.startVoiceConversation(chatId: session.id) { spoken in
                                await state.sendFollowUpQuestion(spoken, origin: .voiceTurn)
                            }
                        }
                    }
                } label: {
                    Image(systemName: state.voice.isActive ? "waveform.circle.fill" : "mic")
                }
                .buttonStyle(.bordered)
                .help("Start a hands-free voice conversation on this chat")

                // Send Button (enabled when prompt OR attached screenshot/photo is present!)
                let canSend = !state.followUpDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !state.attachedFollowUpFiles.isEmpty
                Button {
                    Task { _ = await state.sendFollowUpQuestion() }
                } label: {
                    if state.isAskingFollowUp {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title3)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.isAskingFollowUp || !canSend)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(isDropTargeted ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(.bar))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .sheet(isPresented: Binding(
            get: { editingAttachmentIndex != nil },
            set: { if !$0 { editingAttachmentIndex = nil } }
        )) {
            if let idx = editingAttachmentIndex, idx < state.attachedFollowUpFiles.count {
                ImageCropAndMarkupSheet(
                    sourceURL: state.attachedFollowUpFiles[idx],
                    backupRoot: state.vault.backupRootURL
                ) { editedURL in
                    if idx < state.attachedFollowUpFiles.count {
                        state.attachedFollowUpFiles[idx] = editedURL
                    }
                }
            }
        }
    }

    private var voiceHeadline: String {
        switch state.voice.state {
        case .idle: return "Voice idle"
        case .listening: return state.voice.isMuted ? "Microphone muted" : "Listening…"
        case .thinking: return "Thinking (\(state.providerSettings.preferredProvider.badgeName))…"
        case .speaking: return "Speaking (\(state.providerSettings.preferredProvider.badgeName))…"
        case .error(let msg): return msg
        }
    }

    private func pickLocalAttachment() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            state.attachCapturedMedia(panel.urls, to: .activeQueryComposer)
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let resolvedURL: URL? = {
                    if let data = item as? Data {
                        return URL(dataRepresentation: data, relativeTo: nil)
                    }
                    return item as? URL
                }()
                if let url = resolvedURL {
                    Task { @MainActor in
                        state.attachCapturedMedia([url], to: .activeQueryComposer)
                    }
                }
            }
        }
        return handled
    }
}

private struct ComposerAttachmentChip: View {
    let url: URL
    let onPreview: () -> Void
    let onCropEdit: () -> Void
    let onRemove: () -> Void

    @ViewState private var thumb: NSImage? = nil
    @ViewState private var pixelSummary: String = ""

    private var isImage: Bool {
        AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil) == .image
    }

    var body: some View {
        HStack(spacing: 8) {
            if isImage {
                Group {
                    if let thumb {
                        Image(nsImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.primary.opacity(0.08)
                    }
                }
                .frame(width: 56, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onTapGesture(perform: onPreview)
            } else {
                Image(systemName: "doc.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28, height: 36)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 165, alignment: .leading)

                HStack(spacing: 6) {
                    if !pixelSummary.isEmpty {
                        Text(pixelSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button("Preview", action: onPreview)
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    if isImage {
                        Button("Crop / Mark", action: onCropEdit)
                            .font(.caption2)
                            .buttonStyle(.borderless)
                    }
                }
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove from query")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.09), lineWidth: 1))
        .task(id: url) {
            if isImage {
                thumb = await AsyncThumbnailCache.shared.thumbnail(for: url, maxPixelSize: 220)
                if let dims = VaultCaptureStore.imagePixelDimensions(at: url) {
                    pixelSummary = "\(dims.width)×\(dims.height)"
                }
            }
        }
    }
}

// MARK: - Provider Visual Identity & Interactive Provenance Attribution Card

enum ProviderIdentityStyle {
    static func shortProviderName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("zcode") { return "ZCode" }
        if lower.contains("claude") || lower.contains("anthropic") { return "Claude" }
        if lower.contains("openai") || lower.contains("gpt") { return "ChatGPT" }
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("mac ai") || lower.contains("on-device") { return "On-Device Mac AI" }
        if lower.contains("local (") || lower.contains("ollama") { return "Local Model" }
        if lower.contains("glm") || lower.contains("z.ai") { return "Z.ai GLM" }
        return raw.isEmpty ? "AI" : raw
    }

    static func tint(for raw: String) -> Color {
        let lower = raw.lowercased()
        if lower.contains("zcode") { return .cyan }
        if lower.contains("claude") || lower.contains("anthropic") { return .orange }
        if lower.contains("openai") || lower.contains("gpt") { return .teal }
        if lower.contains("gemini") { return .blue }
        if lower.contains("mac ai") || lower.contains("on-device") { return .purple }
        if lower.contains("local (") || lower.contains("ollama") { return .mint }
        return .indigo
    }
}

struct ProvenanceAttributionCard: View {
    @Bindable var state: WorkspaceAppState
    let provenance: ResponseProvenance
    @ViewState private var inspectedSource: ContextSourceRef? = nil
    @ViewState private var showClaimBreakdown: Bool = false

    var body: some View {
        let providerTint = ProviderIdentityStyle.tint(for: provenance.providerName)
        VStack(alignment: .leading, spacing: 7) {
            // Summary Attribution Line
            HStack(spacing: 6) {
                Image(systemName: provenance.reviewedProvider != nil ? "checkmark.seal.fill" : "link.badge.plus")
                    .foregroundStyle(providerTint)
                if let reviewed = provenance.reviewedProvider {
                    Text("\(provenance.providerName) reviewed \(reviewed)\(provenance.reviewFocus.map { " (\($0))" } ?? "") · using \(provenance.sources.count) source piece\(provenance.sources.count == 1 ? "" : "s"):")
                        .font(.caption.weight(.semibold))
                } else {
                    Text("Said by \(provenance.providerName) · based on \(provenance.sources.count) provided piece\(provenance.sources.count == 1 ? "" : "s"):")
                        .font(.caption.weight(.semibold))
                }
                Spacer()
            }

            // Clickable Source Tag Chips ([S1], [F1], [R1]...)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(provenance.sources) { src in
                        Button {
                            inspectedSource = src
                        } label: {
                            HStack(spacing: 4) {
                                Text("[\(src.tag)]")
                                    .font(.caption2.monospaced().bold())
                                    .foregroundStyle(providerTint)
                                Image(systemName: iconForSourceKind(src.kind))
                                    .font(.caption2)
                                Text("\(src.label) · \(src.originSpeaker)")
                                    .font(.caption2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(providerTint.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Click to see exact excerpt or open source")
                    }
                }
            }
            .popover(item: $inspectedSource) { src in
                sourceDetailPopover(src)
            }

            // Per-Statement Claim-to-Source Mapping Disclosure
            if !provenance.attributions.isEmpty {
                DisclosureGroup(
                    "What came from which piece (\(provenance.attributions.count) grounded point\(provenance.attributions.count == 1 ? "" : "s"))",
                    isExpanded: $showClaimBreakdown
                ) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(provenance.attributions) { attr in
                            HStack(alignment: .top, spacing: 6) {
                                Text(attr.citedTags.map { "[\($0)]" }.joined(separator: " "))
                                    .font(.caption2.monospaced().bold())
                                    .foregroundStyle(providerTint)
                                    .frame(minWidth: 38, alignment: .leading)
                                Text(attr.statementPreview)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(providerTint.opacity(0.22), lineWidth: 1))
    }

    private func iconForSourceKind(_ kind: ContextSourceKind) -> String {
        switch kind {
        case .conversationSection: return "quote.bubble"
        case .codeSnippet: return "chevron.left.forwardslash.chevron.right"
        case .photo: return "photo"
        case .pdf: return "doc.richtext"
        case .file: return "doc"
        case .reviewedResponse: return "checkmark.bubble"
        }
    }

    private func sourceDetailPopover(_ src: ContextSourceRef) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("[\(src.tag)] \(src.kind.rawValue)")
                    .font(.caption.monospaced().bold())
                    .foregroundStyle(.tint)
                Spacer()
                Text("Said / Provided by: \(src.originSpeaker)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(src.label)
                .font(.headline)

            if !src.excerptPreview.isEmpty {
                ScrollView {
                    Text(src.excerptPreview)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(8)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                if let chatId = src.sourceChatId, !chatId.isEmpty, state.vault.fetchSession(id: chatId) != nil {
                    Button("Jump to Source Conversation") {
                        inspectedSource = nil
                        let anchor = ClipBuilder.extractAnchorPhrase(from: src.excerptPreview) ?? src.label
                        state.jumpToChat(
                            chatId: chatId,
                            nodeId: src.sourceNodeId,
                            autoSearchPhrase: anchor,
                            matchMode: .hybrid,
                            originLabel: "Source [\(src.tag)]"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if let filePath = src.localFilePath, FileManager.default.fileExists(atPath: filePath) {
                    Button("Preview File in Quick Look") {
                        inspectedSource = nil
                        state.quickLookURL = URL(fileURLWithPath: filePath)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }
        }
        .padding(14)
        .frame(width: 390)
    }
}

// MARK: - Global Attachments Library View (Middle Column when "All Files" Selected)

private struct GlobalAttachmentsListView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var categoryFilter: AttachmentCategory = .all
    @ViewState private var onlyMissing: Bool = false

    private var filteredAttachments: [AttachmentRecord] {
        var list = state.vault.fetchAttachments()
        if categoryFilter != .all {
            list = list.filter { $0.category == categoryFilter }
        }
        if onlyMissing {
            list = list.filter { !$0.isAvailableOffline }
        }
        let q = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(q)
                    || $0.chatTitle.localizedCaseInsensitiveContains(q)
                    || ($0.extractedText?.localizedCaseInsensitiveContains(q) ?? false)
            }
        }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Type", selection: $categoryFilter) {
                    ForEach(AttachmentCategory.allCases, id: \.self) { cat in
                        Text(cat.rawValue).tag(cat)
                    }
                }
                .labelsHidden()
                .controlSize(.small)

                Toggle("Missing only", isOn: $onlyMissing)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
            .padding(10)

            Divider()

            let items = filteredAttachments
            if items.isEmpty {
                ContentUnavailableView("No Matching Files", systemImage: "paperclip")
            } else {
                List(items) { att in
                    Button {
                        state.selectSession(att.chatId, jumpToNode: att.messageNodeId)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: att.isAvailableOffline ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(att.isAvailableOffline ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(att.name)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(att.chatTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let url = att.resolvedFileURL(
                                backupRoot: state.vault.backupRootURL,
                                snapshotFolder: state.vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
                            ) {
                                Button {
                                    state.quickLookURL = url
                                } label: {
                                    Image(systemName: "eye")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
    }
}
