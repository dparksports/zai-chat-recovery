// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// In-App AI Concierge ("Ask How to Use" + User-Enabled "Drive App for Me" Switch):
//   • Mode 1 (`driveAppEnabled == false`, default): Answers any question on how to
//     use the app in plain English and offers 1-click "Show Me →" spotlight buttons.
//   • Mode 2 (`driveAppEnabled == true`, user-enabled): Executes app features on
//     behalf of the user via a typed `ConciergeActionBus` with 3-tier safety
//     (Green read/nav, Amber reversible with 1-click Undo, Red confirmation gate
//     before any paid/external send) + Voice Talk-to-Concierge support.

import AppKit
import AVFoundation
import Foundation
import Speech
import SwiftUI

// MARK: - Typed Concierge Action Bus & Safety Tiers

enum ConciergeSafetyTier: String, Sendable {
    case greenReadNavigate = "Instant & Safe"
    case amberReversible = "Reversible (Undo Available)"
    case redConfirmExternal = "Requires Your Confirmation"
}

enum ConciergeAction: Equatable, Identifiable, Sendable {
    case clearFiltersAndShowAll
    case searchVault(query: String)
    case travelToDate(date: Date, label: String, mode: TimeTravelMode)
    case clearDateFilter
    case selectSourceFilter(SessionSourceKind)
    case selectZCodeProject(projectNameOrId: String)
    case selectFavorites
    case selectWithAttachments
    case selectNeedsRepair
    case openSessionMatching(query: String)
    case cherryPickRecentTurns(count: Int, openWorkbench: Bool)
    case openCherryPickWorkbench
    case openCompactChat
    case openSecondOpinionOnLatest
    case captureScreenPortion
    case openCameraStudio
    case openGeminiSetup
    case openGeminiSync
    case openZCodeImport
    case openZCodeExport
    case openSafariSignIn
    case openPhoneCompanion
    case sendFollowUpWithCurrentAI(question: String)

    var id: String { summaryLabel }

    var safetyTier: ConciergeSafetyTier {
        switch self {
        case .sendFollowUpWithCurrentAI:
            return .redConfirmExternal
        case .cherryPickRecentTurns, .captureScreenPortion:
            return .amberReversible
        default:
            return .greenReadNavigate
        }
    }

    var summaryLabel: String {
        switch self {
        case .clearFiltersAndShowAll:
            return "Show all conversations & clear filters"
        case .searchVault(let q):
            return "Search vault for \"\(q)\""
        case .travelToDate(_, let label, let mode):
            return "Calendar Time Travel → \(label) (\(mode == .onThisDay ? "On Day" : "As-Of"))"
        case .clearDateFilter:
            return "Reset left-panel calendar to All Days"
        case .selectSourceFilter(let src):
            return "Show \(src.badgeName) conversations"
        case .selectZCodeProject(let name):
            return "Open ZCode project \"\(name)\""
        case .selectFavorites:
            return "Show Favorite conversations"
        case .selectWithAttachments:
            return "Show conversations with attached files"
        case .selectNeedsRepair:
            return "Show conversations needing attachment repair"
        case .openSessionMatching(let q):
            return "Open conversation matching \"\(q)\""
        case .cherryPickRecentTurns(let count, _):
            return "Cherry-pick the last \(count) turns & open Workbench"
        case .openCherryPickWorkbench:
            return "Open Cherry-Pick & Provenance Workbench"
        case .openCompactChat:
            return "Open Smart Token Compactor"
        case .openSecondOpinionOnLatest:
            return "Open Second Opinion on latest AI reply"
        case .captureScreenPortion:
            return "Capture a screen portion for your query"
        case .openCameraStudio:
            return "Open Camera Studio (Mac / Continuity iPhone / USB)"
        case .openGeminiSetup:
            return "Open 2-Click Gemini Setup & Web Companion"
        case .openGeminiSync:
            return "Open Gemini Chat Sync (Web · Takeout · AI Studio)"
        case .openZCodeImport:
            return "Open ZCode Project & Attachment Importer"
        case .openZCodeExport:
            return "Open ZCode `.zcodetransfer` Exporter"
        case .openSafariSignIn:
            return "Open Browser Sign-In & Guided Safari Access"
        case .openPhoneCompanion:
            return "Open Phone Voice Companion (QR & Call)"
        case .sendFollowUpWithCurrentAI(let q):
            return "Ask active AI provider: \"\(q)\""
        }
    }
}

struct ConciergeTurn: Identifiable, Sendable {
    let id = UUID().uuidString
    let isUser: Bool
    let text: String
    let suggestedAction: ConciergeAction?
    let executedAutomatically: Bool
    let requiresConfirmation: Bool
    let timestamp = Date()
}

struct ConciergeUndoSnapshot {
    let description: String
    let sidebarSelection: SidebarDestination?
    let activeSessionId: String?
    let searchQuery: String
    let timeTravelDate: Date?
    let timeTravelMode: TimeTravelMode
    let cherryPickBasket: [CherryPickItem]
}

// MARK: - Deterministic + AI Intent Planner & Built-In App Guide

enum ConciergeBrain {
    struct PlannedReply: Sendable {
        let answerText: String
        let action: ConciergeAction?
    }

    static func plan(
        userUtterance: String,
        driveAppEnabled: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> PlannedReply {
        let trimmed = userUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty else {
            return PlannedReply(answerText: "Ask me how any feature works, or turn on **Drive App for Me** and tell me what you'd like done!", action: nil)
        }

        let isHowQuestion = lower.hasPrefix("how ") || lower.hasPrefix("where ") || lower.hasPrefix("what ") || lower.hasPrefix("why ") || lower.contains("how do i") || lower.contains("explain")

        // 1. Gemini API key / Gemini chat download questions & commands
        if lower.contains("gemini") || lower.contains("takeout") || lower.contains("ai studio") {
            let wantsSync = lower.contains("download") || lower.contains("sync") || lower.contains("import") || lower.contains("takeout") || lower.contains("history") || lower.contains("sessions")
            let act: ConciergeAction = wantsSync ? .openGeminiSync : .openGeminiSetup
            let guide = wantsSync
                ? "You can bring in all your Gemini chats in 3 ways: **Live Signed-In Web Sync**, **Google Takeout `.zip`** (no unzipping needed), or **Google AI Studio Drive folder**."
                : "You have **two easy options** for Gemini: **(A) 2-Click Free AI Studio Key** (we auto-detect the `AIza…` key from your clipboard!) or **(B) Signed-In Gemini Web** with zero API key needed."
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion ? "Opening Gemini \(wantsSync ? "Chat Sync" : "Quick Setup") for you now." : guide,
                action: act
            )
        }

        // 2. ZCode import / export
        if lower.contains("zcode") || lower.contains(".zcodetransfer") {
            let wantsExport = lower.contains("export") || lower.contains("transfer file") || lower.contains("pack")
            let act: ConciergeAction = wantsExport ? .openZCodeExport : .openZCodeImport
            if let projRange = lower.range(of: "project ") {
                let name = String(trimmed[projRange.upperBound...]).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if !name.isEmpty && !wantsExport && (lower.contains("open") || lower.contains("show")) {
                    return PlannedReply(
                        answerText: driveAppEnabled ? "Opening ZCode project \"\(name)\"." : "Select your ZCode project under **ZCode Projects** in the left sidebar, or click below.",
                        action: .selectZCodeProject(projectNameOrId: name)
                    )
                }
            }
            let guide = wantsExport
                ? "You can pack your ZCode projects, task conversations, subagents, and attached files into a single verified `.zcodetransfer` file to move to any computer."
                : "You can import ZCode projects, tasks, subagent threads, To-Do checklists, and attached artifacts in 1 click from `~/.zcode` (even while ZCode is open!) or from any `.zcodetransfer` file."
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion ? "Opening ZCode \(wantsExport ? "Exporter" : "Importer") for you now." : guide,
                action: act
            )
        }

        // 3. Calendar / Time Travel / Yesterday / Specific Dates
        if lower.contains("yesterday") {
            let yest = calendar.date(byAdding: .day, value: -1, to: now) ?? now
            let act = ConciergeAction.travelToDate(date: yest, label: "Yesterday", mode: .onThisDay)
            return PlannedReply(
                answerText: driveAppEnabled ? "Jumped the left-panel Calendar to **Yesterday**." : "Use the **Calendar** right below the search bar on the left panel to pick Yesterday, or click below.",
                action: act
            )
        }
        if lower.contains("today's chat") || lower.contains("chats from today") || lower.contains("on today") {
            let act = ConciergeAction.travelToDate(date: now, label: "Today", mode: .onThisDay)
            return PlannedReply(answerText: "Filtered the left-panel Calendar to **Today**.", action: act)
        }
        if lower.contains("clear date") || lower.contains("all days") || lower.contains("any day") || lower.contains("reset calendar") {
            return PlannedReply(answerText: "Cleared the calendar date filter to show **All Days**.", action: .clearDateFilter)
        }
        if let parsedDate = parseExplicitDate(from: trimmed, calendar: calendar) {
            let mode: TimeTravelMode = (lower.contains("as of") || lower.contains("state on")) ? .libraryAsOfDay : .onThisDay
            let lbl = parsedDate.formatted(date: .abbreviated, time: .omitted)
            return PlannedReply(
                answerText: driveAppEnabled
                    ? "Set the left-panel Calendar to **\(lbl)** (\(mode.rawValue))."
                    : "Click **\(lbl)** on the Calendar right below the left-panel search bar, or use the shortcut below.",
                action: .travelToDate(date: parsedDate, label: lbl, mode: mode)
            )
        }
        if lower.contains("calendar") || lower.contains("go back in time") || lower.contains("time travel") || lower.contains("what changed") {
            return PlannedReply(
                answerText: "The **Calendar** lives right below the search bar on the left panel! Dots mark every day with activity — click any day to see chats from that day (**On Day**) or reconstruct your exact vault version on that date (**As-Of**). For turn-by-turn diffs, open the right **Inspector → History**.",
                action: .clearDateFilter
            )
        }

        // 4. Cherry-Pick & Second Opinion / Provenance
        if lower.contains("cherry") || lower.contains("pick ") || lower.contains("combine") {
            let count = extractSmallNumber(from: lower) ?? 2
            let wantsRecent = lower.contains("last") || lower.contains("recent") || lower.contains("these")
            let act: ConciergeAction = wantsRecent ? .cherryPickRecentTurns(count: count, openWorkbench: true) : .openCherryPickWorkbench
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? (wantsRecent ? "Picked the last \(count) turns from this chat and opened the Cherry-Pick Workbench!" : "Opening the Cherry-Pick Workbench.")
                    : "Click **+ Pick** on any message, code block, or attachment across any Z.ai, Gemini, or ZCode session, then open **Cherry-Pick** (`⇧⌘B`) to ask any AI with `[S#]` / `[F#]` source badges!",
                action: act
            )
        }

        if lower.contains("second opinion") || lower.contains("peer review") || lower.contains("another ai review") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Opening **Second Opinion** on the latest AI reply so another provider can cross-check it."
                    : "Click **Second Opinion** on any AI reply bubble to have a different provider (e.g. Claude reviewing GLM or Gemini) fact-check claims against your attached PDFs and photos!",
                action: .openSecondOpinionOnLatest
            )
        }

        // 5. Compact / Compress tokens
        if lower.contains("compact") || lower.contains("compress") || lower.contains("shrink") || lower.contains("token") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Opening **Smart Chat Compactor** for the current conversation."
                    : "Click **Compact Chat** (`⇧⌘K`) in the toolbar to shrink a long conversation by ~80–85% into a clean Continuation Brief while keeping all your questions and latest working code.",
                action: .openCompactChat
            )
        }

        // 6. Screen portion & Camera
        if lower.contains("screenshot") || lower.contains("screen portion") || lower.contains("screen capture") || lower.contains("display") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Starting interactive **Screen Portion Capture** (`⇧⌘2`)."
                    : "Press **⇧⌘2** (or click the viewfinder icon in the bottom bar) to drag across any portion of any Mac display, crop/highlight it, and attach it straight to your AI query.",
                action: .captureScreenPortion
            )
        }
        if lower.contains("camera") || lower.contains("webcam") || lower.contains("continuity") || lower.contains("take a photo") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Opening **Multi-Camera Studio** (`⌥⌘C`)."
                    : "Press **⌥⌘C** (or click the camera icon in the bottom bar) to snap a live photo from your Mac camera, iPhone Continuity Camera, Desk View, or USB camera.",
                action: .openCameraStudio
            )
        }

        // 7. Safari / Login / Full Disk Access / Phone
        if lower.contains("safari") || lower.contains("full disk") || lower.contains("sign in") || lower.contains("login") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Opening **Smart Sign-In & Browser Setup**."
                    : "You don't even need Full Disk Access to sign in — click **Sign In** (`⇧⌘L`) to log in via your default browser or built-in WebKit sheet, or follow the guided 2-step Safari access helper.",
                action: .openSafariSignIn
            )
        }
        if lower.contains("phone") || lower.contains("qr") || lower.contains("call") {
            return PlannedReply(
                answerText: driveAppEnabled && !isHowQuestion
                    ? "Opening **Phone Voice Companion**."
                    : "Click **Phone Voice** (`⇧⌘P`) in the toolbar to scan an encrypted QR code on your iPhone/Android (free on Wi-Fi/Tailscale) or dial in by phone call.",
                action: .openPhoneCompanion
            )
        }

        // 8. Sidebar filters & Search / Open chat
        if lower.contains("favorite") || lower.contains("pinned") || lower.contains("starred") {
            return PlannedReply(answerText: "Showing your **Favorite** conversations.", action: .selectFavorites)
        }
        if lower.contains("missing") || lower.contains("repair") || lower.contains("broken") {
            return PlannedReply(answerText: "Filtering to conversations with **missing attachments** that need repair.", action: .selectNeedsRepair)
        }
        if lower.contains("with file") || lower.contains("with attachment") {
            return PlannedReply(answerText: "Showing conversations that have **attached files**.", action: .selectWithAttachments)
        }
        if lower.contains("show all") || lower.contains("clear search") || lower.contains("reset filter") {
            return PlannedReply(answerText: "Resetting filters to show **All Conversations**.", action: .clearFiltersAndShowAll)
        }

        for prefix in ["search for ", "search ", "find chats about ", "find ", "look for "] {
            if lower.hasPrefix(prefix) {
                let q = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if !q.isEmpty {
                    return PlannedReply(
                        answerText: driveAppEnabled
                            ? "Searching your Vault (keywords + meaning + inside PDFs/OCR) for **\"\(q)\"**."
                            : "Type **\"\(q)\"** in the search bar at the top-left, or click below to search now.",
                        action: .searchVault(query: q)
                    )
                }
            }
        }

        for prefix in ["open chat ", "open conversation ", "open "] {
            if lower.hasPrefix(prefix) {
                let q = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if !q.isEmpty {
                    return PlannedReply(
                        answerText: "Opening conversation matching **\"\(q)\"**.",
                        action: .openSessionMatching(query: q)
                    )
                }
            }
        }

        // 9. Explicit "ask AI: ..." command (Tier-3 Red confirmation gate!)
        for prefix in ["ask ai ", "ask my chat ", "send follow-up ", "ask: "] {
            if lower.hasPrefix(prefix) {
                let q = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty {
                    return PlannedReply(
                        answerText: "Ready to send your follow-up question to your selected AI provider — please confirm below before sending.",
                        action: .sendFollowUpWithCurrentAI(question: q)
                    )
                }
            }
        }

        // Default helpful overview
        return PlannedReply(
            answerText: """
            Here is what I can explain or **do for you** when **Drive App for Me** is switched ON:
            • **Search & Time Travel:** *"Find roof quote PDFs"*, *"Show chats from yesterday"*, *"Go to Oct 14, 2026"*
            • **Google Gemini:** *"Set up Gemini"* (2-click free key or zero-key Web) or *"Sync my Gemini chats"*
            • **ZCode Projects:** *"Import my ZCode projects & files"* or *"Export ZCode to .zcodetransfer"*
            • **Cherry-Pick & Review:** *"Cherry-pick the last 2 messages"*, *"Get a Second Opinion"*, *"Compact this chat"*
            • **Visual Capture:** *"Take a screen portion"* or *"Open camera"*
            """,
            action: nil
        )
    }

    private static func extractSmallNumber(from lower: String) -> Int? {
        let wordMap = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5]
        for (w, n) in wordMap where lower.contains(" \(w) ") { return n }
        if let regex = try? NSRegularExpression(pattern: "\\b([1-9])\\b"),
           let m = regex.firstMatch(in: lower, range: NSRange(location: 0, length: (lower as NSString).length)) {
            return Int((lower as NSString).substring(with: m.range(at: 1)))
        }
        return nil
    }

    private static func parseExplicitDate(from text: String, calendar: Calendar) -> Date? {
        // ISO `YYYY-MM-DD`
        if let regex = try? NSRegularExpression(pattern: "\\b(20\\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\\d|3[01])\\b"),
           let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let ns = text as NSString
            let y = Int(ns.substring(with: m.range(at: 1))) ?? 2026
            let mo = Int(ns.substring(with: m.range(at: 2))) ?? 1
            let d = Int(ns.substring(with: m.range(at: 3))) ?? 1
            return calendar.date(from: DateComponents(year: y, month: mo, day: d))
        }
        // Natural `Oct 14, 2026` or `October 14 2026`
        let formats = ["MMM d, yyyy", "MMMM d, yyyy", "MMM d yyyy", "MMMM d yyyy"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            df.dateFormat = fmt
            // Scan 3-word windows
            let words = text.replacingOccurrences(of: "?", with: "").replacingOccurrences(of: ".", with: "").split(separator: " ")
            if words.count >= 3 {
                for i in 0...(words.count - 3) {
                    let candidate = words[i..<(i + 3)].joined(separator: " ")
                    if let dt = df.date(from: candidate) { return dt }
                }
            }
        }
        return nil
    }
}

// MARK: - Concierge Sheet / Drawer UI (`⇧⌘/` or Toolbar `✨ Concierge`)

struct ConciergeAssistantSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss

    @ViewState private var promptInput: String = ""
    @ViewState private var speakRepliesAloud: Bool = false
    @ViewState private var pendingConfirmationAction: ConciergeAction? = nil
    private static let speechSynth = AVSpeechSynthesizer()

    private let quickExamples = [
        "Show chats from yesterday",
        "Set up Google Gemini",
        "Sync all Gemini chats",
        "Import my ZCode projects",
        "Cherry-pick the last 2 messages",
        "Compact this chat",
        "Get a Second Opinion"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header + Prominent User-Controlled "Drive App for Me" Switch!
            HStack(spacing: 12) {
                Image(systemName: state.conciergeDriveEnabled ? "steeringwheel.circle.fill" : "sparkles")
                    .font(.system(size: 28))
                    .foregroundStyle(state.conciergeDriveEnabled ? .green : .accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Vault Concierge")
                        .font(.title3.bold())
                    Text(state.conciergeDriveEnabled
                         ? "Drive App for Me is ON — tell me what you want done and I'll operate the app with 1-click Undo."
                         : "Guide Mode — ask how any feature works, or switch ON 'Drive App for Me' so I do it for you.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Toggle("Drive App for Me", isOn: $state.conciergeDriveEnabled)
                        .toggleStyle(.switch)
                        .font(.callout.weight(.semibold))
                        .tint(.green)

                    if !state.conciergeUndoStack.isEmpty {
                        Button {
                            state.undoLastConciergeAction()
                        } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Undo: \(state.conciergeUndoStack.last?.description ?? "last Concierge action")")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    (state.conciergeDriveEnabled ? Color.green : Color.primary).opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 9)
                )
            }

            // Quick 1-Click Starter Chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickExamples, id: \.self) { ex in
                        Button(ex) {
                            submitToConcierge(ex)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Divider()

            // Conversation Log
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if state.conciergeTurns.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Try asking or saying:")
                                .font(.callout.weight(.semibold))
                            Text("• \"How do I cherry-pick messages from two chats and get a Second Opinion?\"\n• \"Why did Gemini ask for an API key, and how do I download my Gemini chats?\"\n• \"Import my ZCode projects and their attached files\"\n• (With **Drive App for Me** ON) \"Show me chats from yesterday\" or \"Find PDFs about roofing\"")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    }

                    ForEach(state.conciergeTurns) { turn in
                        VStack(alignment: turn.isUser ? .trailing : .leading, spacing: 6) {
                            HStack {
                                if turn.isUser { Spacer(minLength: 40) }
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(.init(turn.text))
                                        .font(.callout)
                                        .textSelection(.enabled)

                                    if let act = turn.suggestedAction {
                                        HStack(spacing: 8) {
                                            if turn.executedAutomatically {
                                                Label("Done: \(act.summaryLabel)", systemImage: "checkmark.circle.fill")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.green)
                                            } else {
                                                Button {
                                                    if act.safetyTier == .redConfirmExternal {
                                                        pendingConfirmationAction = act
                                                    } else {
                                                        state.executeConciergeAction(act, closeConciergeOnModal: true, dismissSheet: { dismiss() })
                                                    }
                                                } label: {
                                                    Label(
                                                        state.conciergeDriveEnabled ? "Run: \(act.summaryLabel)" : "Show Me: \(act.summaryLabel) →",
                                                        systemImage: "hand.tap.fill"
                                                    )
                                                }
                                                .buttonStyle(.borderedProminent)
                                                .controlSize(.small)
                                            }
                                        }
                                    }
                                }
                                .padding(10)
                                .background(
                                    turn.isUser ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                if !turn.isUser { Spacer(minLength: 40) }
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 240, maxHeight: 330)

            // Tier-3 Safety Confirmation Banner (Never silently triggers external AI calls without confirmation!)
            if let confirmAct = pendingConfirmationAction {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.orange)
                    Text("Confirm external action: **\(confirmAct.summaryLabel)**?")
                        .font(.callout)
                    Spacer()
                    Button("Cancel") { pendingConfirmationAction = nil }
                        .controlSize(.small)
                    Button("Confirm & Run") {
                        let target = confirmAct
                        pendingConfirmationAction = nil
                        state.executeConciergeAction(target, closeConciergeOnModal: true, dismissSheet: { dismiss() })
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Input & Voice Dictation Bar
            HStack(spacing: 8) {
                Toggle(isOn: $speakRepliesAloud) {
                    Image(systemName: speakRepliesAloud ? "speaker.wave.2.fill" : "speaker.slash")
                }
                .toggleStyle(.button)
                .help("Read Concierge replies aloud")

                TextField(
                    state.conciergeDriveEnabled
                        ? "Tell Concierge what to do (e.g. 'Show chats from yesterday', 'Import ZCode')…"
                        : "Ask how to use any feature, or enable 'Drive App for Me' above…",
                    text: $promptInput
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let q = promptInput
                    promptInput = ""
                    submitToConcierge(q)
                }

                Button {
                    let q = promptInput
                    promptInput = ""
                    submitToConcierge(q)
                } label: {
                    Label("Ask", systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }

    private func submitToConcierge(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        state.conciergeTurns.append(ConciergeTurn(
            isUser: true, text: trimmed, suggestedAction: nil,
            executedAutomatically: false, requiresConfirmation: false
        ))

        let planned = ConciergeBrain.plan(userUtterance: trimmed, driveAppEnabled: state.conciergeDriveEnabled)
        var didAutoRun = false
        var needsConfirm = false

        if state.conciergeDriveEnabled, let act = planned.action {
            if act.safetyTier == .redConfirmExternal {
                needsConfirm = true
                pendingConfirmationAction = act
            } else {
                didAutoRun = true
                state.executeConciergeAction(act, closeConciergeOnModal: true, dismissSheet: { dismiss() })
            }
        }

        state.conciergeTurns.append(ConciergeTurn(
            isUser: false,
            text: planned.answerText,
            suggestedAction: planned.action,
            executedAutomatically: didAutoRun,
            requiresConfirmation: needsConfirm
        ))

        if speakRepliesAloud {
            Self.speechSynth.stopSpeaking(at: .immediate)
            let plain = planned.answerText.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            let utt = AVSpeechUtterance(string: String(plain.prefix(260)))
            utt.rate = AVSpeechUtteranceDefaultSpeechRate
            Self.speechSynth.speak(utt)
        }
    }
}
