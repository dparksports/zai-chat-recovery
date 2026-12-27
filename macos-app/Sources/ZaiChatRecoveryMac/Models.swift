// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Core domain models for the native macOS conversation vault, revision history,
// online/offline attachment tracking, hybrid search, smart compression, and
// multi-provider / local / voice follow-ups.

import Foundation

// MARK: - Accounts & Browser Sign-In

enum BrowserEngineKind: String, Codable, Sendable {
    case safari = "Safari"
    case chromium = "Chromium"
    case firefox = "Firefox"
    case webkitSheet = "WebKit"
}

struct InstalledBrowser: Identifiable, Hashable, Sendable {
    var id: String { bundleURL.path }
    let name: String
    let executableURL: URL
    let bundleURL: URL
    let engine: BrowserEngineKind
    let isSystemDefault: Bool
}

enum TokenClassification: Equatable, Sendable {
    case invalid
    case guest(email: String)
    case account(email: String, userId: String?)
}

struct DiscoveredToken: Hashable, Sendable {
    let token: String
    let email: String
    let userId: String?
    let sourceLabel: String
    let modifiedAt: Date
    let byteOffset: Int
}

// MARK: - Sessions, Message Tree (DAG) & Versioning

enum SessionOnlineState: String, Codable, Sendable {
    case synced = "synced"
    case updatedOnline = "updated_online"
    case offlineOnly = "offline_only"       // Deleted/missing on z.ai, preserved on Mac
    case localExtended = "local_extended"   // Has local AI / voice follow-up turns
}

enum SessionSourceKind: String, Codable, CaseIterable, Sendable {
    case zai = "zai"
    case gemini = "gemini"
    case zcode = "zcode"
    case local = "local"

    var badgeName: String {
        switch self {
        case .zai: return "Z.ai"
        case .gemini: return "Gemini"
        case .zcode: return "ZCode"
        case .local: return "Local"
        }
    }
}

struct ZCodeTodoItem: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(position)-\(content)" }
    let content: String
    let status: String
    let priority: String
    let position: Int
}

struct SessionExtraMetadata: Codable, Hashable, Sendable {
    var todos: [ZCodeTodoItem] = []
    var summaryAdditions: Int? = nil
    var summaryDeletions: Int? = nil
    var summaryFiles: Int? = nil
    var summaryDiffs: String? = nil
    var worktreeRoot: String? = nil
    var subagentCount: Int = 0
    var taskGroupId: String? = nil
    var taskGroupTitle: String? = nil
    var zcodeMode: String? = nil
    var zcodeModel: String? = nil
    var geminiOriginMethod: String? = nil
}

struct ZCodeProjectSummary: Identifiable, Codable, Hashable, Sendable {
    var id: String { projectId }
    let projectId: String
    var name: String
    var position: Int
    var isPinned: Bool
    var primaryRootPath: String
    var rootPaths: [String]
    var gitRemote: String?
    var taskCount: Int = 0
    var createdAtMs: Int64
    var updatedAtMs: Int64
}

struct ChatSessionSummary: Identifiable, Hashable, Sendable {
    let id: String
    var accountEmail: String
    var title: String
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var lastSyncedAtMs: Int64
    var activeLeafId: String?
    var messageCount: Int
    var replyCount: Int
    var branchCount: Int
    var revisionCount: Int
    var savedAttachmentCount: Int
    var missingAttachmentCount: Int
    var totalAttachmentBytes: Int64
    var isPinned: Bool
    var folderName: String?
    var tags: [String]
    var userNotes: String
    var onlineState: SessionOnlineState
    var latestSnapshotFolder: String?
    var sourceKind: SessionSourceKind = .zai
    var projectId: String? = nil
    var workspacePath: String? = nil
    var metadata: SessionExtraMetadata = SessionExtraMetadata()

    var isReplyless: Bool { messageCount > 0 && replyCount == 0 }
    var updatedDate: Date {
        updatedAtMs > 0 ? Date(timeIntervalSince1970: Double(updatedAtMs) / 1000.0) : .distantPast
    }
}

enum MessageOriginKind: String, Codable, Sendable {
    case zaiSync = "zai_sync"
    case geminiSync = "gemini_sync"
    case zcodeImport = "zcode_import"
    case localFollowUp = "local_followup"
    case voiceTurn = "voice_turn"
    case phoneCall = "phone_call"
    case peerReview = "peer_review"
    case cherryPickSynthesis = "cherry_pick"
}

struct ToolCallRecord: Codable, Hashable, Sendable {
    let name: String
    let argumentsJSON: String?
    let resultsJSON: String?
}

struct MessageNode: Identifiable, Hashable, Sendable {
    var id: String { nodeId }
    let chatId: String
    let nodeId: String
    let parentId: String?
    var childrenIds: [String]
    let role: String               // "USER" | "ASSISTANT" | "SYSTEM"
    let timestampMs: Int64
    let text: String
    let thinking: String
    let toolsSummary: String
    let toolCalls: [ToolCallRecord]
    let modelOrProvider: String    // e.g. "glm-5", "Apple On-Device", "Claude Sonnet"
    let origin: MessageOriginKind
    let contentHash: String
    var attachments: [AttachmentRecord]
    var provenance: ResponseProvenance? = nil

    var isUser: Bool {
        role.uppercased().contains("USER") && !AgentHarnessFilter.isPureHarnessReminder(text)
    }
    var date: Date? {
        timestampMs > 0 ? Date(timeIntervalSince1970: Double(timestampMs) / 1000.0) : nil
    }
}

// MARK: - Synthetic Agent-Harness Reminder Detector (Filters Out ZCode / CLI Injected Nudges From "What I Said")

enum AgentHarnessFilter {
    private static let blockPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"<system-reminder>[\s\S]*?</system-reminder>"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"<system_message>[\s\S]*?</system_message>"#, options: [.caseInsensitive])
    ]

    /// Unmistakable multi-word phrases injected by ZCode / OpenCode / CLI agent harnesses into `role: "user"` turns.
    private static let signaturePhrases: [String] = [
        "the user hasn't heard from you in a while",
        "the todowrite tool hasn't been used recently",
        "consider using the todowrite tool to track progress",
        "also consider cleaning up the todo list if has become stale",
        "also consider cleaning up the todo list if it has become stale",
        "this is just a gentle reminder - ignore if not applicable",
        "this is just a gentle reminder — ignore if not applicable",
        "keep them updated when there's something to tell",
        "reminder: use the todowrite tool",
        "only use it if it's relevant to the current work",
        "if you're working on tasks that would benefit from tracking progress",
        "the user has not heard from you in a while",
        "your task is not complete yet",
        "continue if you have next steps"
    ]

    /// Strips `<system-reminder>` / `<SYSTEM_MESSAGE>` blocks and known synthetic harness reminder sentences
    /// while preserving any real text the user actually typed.
    static func stripHarnessReminders(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var cleaned = trimmed
        for regex in blockPatterns {
            let nsRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: nsRange, withTemplate: "")
        }

        let lowerCheck = cleaned.lowercased()
        let hasSignature = signaturePhrases.contains { lowerCheck.contains($0) }
        guard hasSignature else {
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Split on paragraph/line/sentence boundaries and drop any segment carrying a harness-reminder signature
        let paragraphs = cleaned.components(separatedBy: .newlines)
        var keptParagraphs: [String] = []
        for para in paragraphs {
            let pTrim = para.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pTrim.isEmpty else { continue }
            let pLower = pTrim.lowercased()
            if signaturePhrases.contains(where: { pLower.contains($0) }) {
                // Check sentence-by-sentence in case a real user sentence shares the same line
                let sentences = pTrim.components(separatedBy: ". ")
                let keptSentences = sentences.filter { sent in
                    let sLower = sent.lowercased()
                    return !signaturePhrases.contains(where: { sLower.contains($0) })
                }
                let rejoined = keptSentences.joined(separator: ". ").trimmingCharacters(in: .whitespacesAndNewlines)
                if rejoined.count > 12 {
                    keptParagraphs.append(rejoined)
                }
            } else {
                keptParagraphs.append(pTrim)
            }
        }
        return keptParagraphs.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns `true` when the entire message is synthetic agent-harness boilerplate (not spoken by the user).
    static func isPureHarnessReminder(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let looksTagged = lower.contains("<system-reminder>") || lower.contains("<system_message>")
        let looksSigned = signaturePhrases.contains { lower.contains($0) }
        guard looksTagged || looksSigned else { return false }
        let remaining = stripHarnessReminders(trimmed)
        return remaining.count <= 12
    }
}

// MARK: - Revision History ("What Changed & When")

enum RevisionChangeKind: String, Codable, Sendable {
    case initialImport = "initial_import"
    case messagesAdded = "messages_added"
    case messageEdited = "message_edited"
    case replyRegenerated = "reply_regenerated"
    case titleRenamed = "title_renamed"
    case attachmentSaved = "attachment_saved"
    case attachmentHealed = "attachment_healed"
    case attachmentExpired = "attachment_expired"
    case localFollowUpAdded = "local_followup"
    case voiceConversationAdded = "voice_followup"
    case peerReviewAdded = "peer_review"
    case removedUpstream = "removed_upstream"
    case geminiSynced = "gemini_synced"
    case zcodeImported = "zcode_imported"
}

struct RevisionChangeEvent: Identifiable, Codable, Hashable, Sendable {
    var id: String { "\(kind.rawValue)-\(nodeId ?? "")-\(summary)" }
    let kind: RevisionChangeKind
    let nodeId: String?
    let previousText: String?
    let summary: String
}

struct ChatRevision: Identifiable, Hashable, Sendable {
    let id: Int64
    let chatId: String
    let capturedAtMs: Int64
    let snapshotFolder: String?
    let title: String
    let activeLeafId: String?
    let activeNodeIds: [String]
    let messageCount: Int
    let savedAttachments: Int
    let missingAttachments: Int
    let treeHash: String
    let summaryLine: String
    let events: [RevisionChangeEvent]

    var capturedDate: Date {
        Date(timeIntervalSince1970: Double(capturedAtMs) / 1000.0)
    }
}

/// Annotated diff status when comparing two revisions or viewing "Show Changes".
enum TurnDiffBadge: Equatable, Sendable {
    case unchanged
    case addedInRevision
    case edited(previousText: String)
    case alternateBranch(siblingIndex: Int, siblingTotal: Int, siblingIds: [String])
}

// MARK: - Attachments (Online & Offline State Machine)

enum AttachmentOnlineState: String, Codable, Sendable {
    case available = "available"
    case expired = "expired"
    case unknown = "unknown"
    case localOnly = "local_only"
}

enum AttachmentOfflineState: String, Codable, Sendable {
    case verifiedOnMac = "verified"
    case notDownloaded = "not_downloaded"
    case missingOrCorrupt = "missing"
    case healedFromSnapshot = "healed"
    case userLinked = "user_linked"
}

enum AttachmentCategory: String, CaseIterable, Codable, Sendable {
    case all = "All"
    case image = "Images"
    case document = "Docs"
    case spreadsheet = "Sheets"
    case archive = "Archives"
    case audio = "Audio"
    case code = "Code"
    case other = "Other"

    static func classify(name: String, kind: String, mimeType: String?) -> AttachmentCategory {
        let lower = name.lowercased()
        let mime = (mimeType ?? "").lowercased()
        if kind == "image" || mime.hasPrefix("image/") || [".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".svg"].contains(where: lower.hasSuffix) {
            return .image
        }
        if kind == "audio" || mime.hasPrefix("audio/") || [".mp3", ".m4a", ".wav", ".ogg", ".flac", ".aac"].contains(where: lower.hasSuffix) {
            return .audio
        }
        if [".xlsx", ".xls", ".csv", ".tsv", ".numbers", ".ods"].contains(where: lower.hasSuffix) || mime.contains("spreadsheet") || mime.contains("csv") {
            return .spreadsheet
        }
        if [".pdf", ".doc", ".docx", ".ppt", ".pptx", ".pages", ".key", ".rtf", ".txt", ".md"].contains(where: lower.hasSuffix) || mime.contains("pdf") || mime.contains("word") {
            return .document
        }
        if [".zip", ".tar", ".gz", ".7z", ".rar", ".dmg"].contains(where: lower.hasSuffix) || mime.contains("zip") {
            return .archive
        }
        if [".py", ".swift", ".js", ".ts", ".cs", ".rs", ".go", ".java", ".c", ".cpp", ".json", ".yaml", ".yml", ".sql", ".sh", ".html", ".css"].contains(where: lower.hasSuffix) {
            return .code
        }
        return .other
    }
}

struct AttachmentRecord: Identifiable, Hashable, Sendable {
    let id: String                     // Stable key: chatId + messageNodeId + zFileId/name
    let chatId: String
    var chatTitle: String
    let messageNodeId: String
    let role: String
    let timestampMs: Int64
    let zFileId: String?
    let sourceURL: String?
    let name: String
    let kind: String                   // "image" | "audio" | "file"
    let mimeType: String?
    let declaredSize: Int64
    var actualSize: Int64
    var sha256: String?
    var localRelativePath: String?
    var absoluteOverridePath: String?  // Set when user links an existing local file on Mac
    var onlineState: AttachmentOnlineState
    var offlineState: AttachmentOfflineState
    var extractedText: String?         // Populated via PDFKit / Vision OCR / UTF-8
    var lastError: String?

    var category: AttachmentCategory {
        AttachmentCategory.classify(name: name, kind: kind, mimeType: mimeType)
    }

    var isAvailableOffline: Bool {
        switch offlineState {
        case .verifiedOnMac, .healedFromSnapshot, .userLinked:
            return true
        case .notDownloaded, .missingOrCorrupt:
            return false
        }
    }

    func resolvedFileURL(backupRoot: URL, snapshotFolder: String?) -> URL? {
        if let override = absoluteOverridePath, !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        guard let rel = localRelativePath, !rel.isEmpty else { return nil }
        if let snap = snapshotFolder {
            let candidate = backupRoot.appendingPathComponent(snap, isDirectory: true)
                .appendingPathComponent(rel)
                .standardizedFileURL
            let snapRoot = backupRoot.appendingPathComponent(snap, isDirectory: true).standardizedFileURL
            if candidate.path.hasPrefix(snapRoot.path + "/"),
               FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let vaultCandidate = backupRoot.appendingPathComponent("_vault_files", isDirectory: true)
            .appendingPathComponent(rel)
            .standardizedFileURL
        let vaultRoot = backupRoot.appendingPathComponent("_vault_files", isDirectory: true).standardizedFileURL
        if vaultCandidate.path.hasPrefix(vaultRoot.path + "/"),
           FileManager.default.fileExists(atPath: vaultCandidate.path) {
            return vaultCandidate
        }
        return nil
    }
}

// MARK: - Hybrid Search & Time Travel

enum SearchMatchSource: String, Codable, Hashable, Sendable {
    case keywordTitle = "Title match"
    case keywordMessage = "Exact match"
    case attachmentText = "Inside file"
    case semanticMeaning = "Related meaning"
    case hybridBoth = "Exact + meaning"
}

enum SearchSpeakerFilter: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case all = "All"
    case userOnly = "What I Said"
    case userAndFiles = "My Words + Files"
    case assistantOnly = "AI Replies"
    case attachmentsOnly = "Files & OCR"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .all: return "text.magnifyingglass"
        case .userOnly: return "person.fill"
        case .userAndFiles: return "person.crop.rectangle.stack"
        case .assistantOnly: return "sparkles"
        case .attachmentsOnly: return "paperclip"
        }
    }
}

enum SearchMatchMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case hybrid = "Exact + Meaning"
    case keywordOnly = "Exact Words"
    case semanticOnly = "Meaning"

    var id: String { rawValue }
}

struct SearchFilter: Codable, Hashable, Sendable {
    var speaker: SearchSpeakerFilter = .all
    var mode: SearchMatchMode = .hybrid
    var sourceKinds: [SessionSourceKind]? = nil
    var projectIds: [String]? = nil
    var account: String? = nil
    var onlyWithFiles: Bool = false
    var startDateMs: Int64? = nil
    var endDateMs: Int64? = nil

    init(
        speaker: SearchSpeakerFilter = .all,
        mode: SearchMatchMode = .hybrid,
        sourceKinds: [SessionSourceKind]? = nil,
        projectIds: [String]? = nil,
        account: String? = nil,
        onlyWithFiles: Bool = false,
        startDateMs: Int64? = nil,
        endDateMs: Int64? = nil
    ) {
        self.speaker = speaker
        self.mode = mode
        self.sourceKinds = sourceKinds
        self.projectIds = projectIds
        self.account = account
        self.onlyWithFiles = onlyWithFiles
        self.startDateMs = startDateMs
        self.endDateMs = endDateMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speaker = (try? c.decode(SearchSpeakerFilter.self, forKey: .speaker)) ?? .all
        mode = (try? c.decode(SearchMatchMode.self, forKey: .mode)) ?? .hybrid
        sourceKinds = try? c.decodeIfPresent([SessionSourceKind].self, forKey: .sourceKinds)
        projectIds = try? c.decodeIfPresent([String].self, forKey: .projectIds)
        account = try? c.decodeIfPresent(String.self, forKey: .account)
        onlyWithFiles = (try? c.decode(Bool.self, forKey: .onlyWithFiles)) ?? false
        startDateMs = try? c.decodeIfPresent(Int64.self, forKey: .startDateMs)
        endDateMs = try? c.decodeIfPresent(Int64.self, forKey: .endDateMs)
    }
}

struct SearchHit: Identifiable, Hashable, Sendable {
    let id: String
    let chatId: String
    let chatTitle: String
    let nodeId: String?
    let role: String                      // "USER" | "ASSISTANT" | "ATTACHMENT" | "TITLE" | "ZCODE_META"
    let speakerLabel: String              // "You" | provider name | "File" | "Title" | "ZCode Task"
    let timestampMs: Int64
    let snippet: String
    let fullText: String
    let matchSource: SearchMatchSource
    let score: Double
    let matchedAttachment: AttachmentRecord?
    let turnAttachments: [AttachmentRecord]
    var sourceKind: SessionSourceKind = .zai
    var projectId: String? = nil
    var projectName: String? = nil

    var isUserMessage: Bool {
        matchedAttachment == nil && role.uppercased().contains("USER")
    }

    var isAttachmentHit: Bool {
        matchedAttachment != nil || role.uppercased() == "ATTACHMENT"
    }

    var isZCodeMetaHit: Bool {
        role.uppercased() == "ZCODE_META"
    }

    var domainBadgeLabel: String? {
        switch sourceKind {
        case .zcode:
            if let projectName, !projectName.isEmpty {
                return "ZCode · \(projectName)"
            }
            return "ZCode"
        case .gemini:
            return "Gemini"
        case .local:
            return "Local"
        case .zai:
            return nil
        }
    }

    var date: Date? {
        timestampMs > 0 ? Date(timeIntervalSince1970: Double(timestampMs) / 1000.0) : nil
    }

    var hasTranscribedAttachmentText: Bool {
        if let ma = matchedAttachment, let txt = ma.extractedText, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return turnAttachments.contains { att in
            guard let txt = att.extractedText else { return false }
            return !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

struct SearchResultItem: Identifiable, Hashable, Sendable {
    var id: String { chatId }
    let chatId: String
    let matchedNodeId: String?
    let snippet: String
    let matchSource: SearchMatchSource
    let score: Double
    let matchedDateMs: Int64?
}

enum InChatMatchKind: String, Hashable, Sendable {
    case exactPhrase = "Exact match"
    case semanticSentence = "Related meaning"
    case attachmentText = "Inside file"
}

struct InChatMatch: Identifiable, Hashable, Sendable {
    let id: String
    let nodeId: String
    let turnIndex: Int
    let kind: InChatMatchKind
    let matchedPhrase: String
    let semanticScore: Double?
    let matchedAttachmentId: String?
    let matchedAttachmentName: String?
}

struct ChatJumpTarget: Equatable, Hashable, Sendable {
    let id: UUID
    let chatId: String
    let nodeId: String?
    let autoSearchPhrase: String?
    let matchMode: SearchMatchMode
    let highlightAttachmentId: String?
    let originLabel: String?

    init(
        id: UUID = UUID(),
        chatId: String,
        nodeId: String? = nil,
        autoSearchPhrase: String? = nil,
        matchMode: SearchMatchMode = .hybrid,
        highlightAttachmentId: String? = nil,
        originLabel: String? = nil
    ) {
        self.id = id
        self.chatId = chatId
        self.nodeId = nodeId
        self.autoSearchPhrase = autoSearchPhrase
        self.matchMode = matchMode
        self.highlightAttachmentId = highlightAttachmentId
        self.originLabel = originLabel
    }
}

enum TimeTravelMode: String, CaseIterable, Identifiable, Sendable {
    case onThisDay = "Conversations on This Day"
    case libraryAsOfDay = "Vault State As of Day"

    var id: String { rawValue }
}

// MARK: - Plain-Language Compression & Multi-Provider Follow-Ups

enum CompactLevel: String, CaseIterable, Identifiable, Sendable {
    case keyTakeaways = "Key Takeaways"
    case smartBalance = "Smart Balance"
    case cleanFullCopy = "Clean Full Copy"

    var id: String { rawValue }

    var plainDescription: String {
        switch self {
        case .keyTakeaways:
            return "Fastest — keeps your questions, the final answer, and latest working code."
        case .smartBalance:
            return "Recommended — keeps decisions, recent back-and-forth, and collapses older drafts."
        case .cleanFullCopy:
            return "Keeps every message while stripping hidden AI thinking and raw tool payloads."
        }
    }
}

struct CompactOptions: Equatable, Sendable {
    var level: CompactLevel = .smartBalance
    var keepAllUserQuestions: Bool = true
    var collapseOlderDrafts: Bool = true
    var includeAttachmentNotes: Bool = true
    var includeUnansweredQuestions: Bool = true
    var selectedAttachmentIds: Set<String> = []
}

struct CompactResult: Equatable, Sendable {
    let markdown: String
    let originalCharacters: Int
    let compactedCharacters: Int
    let originalPagesEstimate: Int
    let compactedPagesEstimate: Int
    let estimatedTokens: Int
    let collapsedDraftCount: Int
    let omittedReplyCount: Int

    var percentSaved: Int {
        guard originalCharacters > 0, compactedCharacters < originalCharacters else { return 0 }
        return max(1, Int(round((1.0 - Double(compactedCharacters) / Double(originalCharacters)) * 100.0)))
    }
}

enum FollowUpProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleLocal = "On This Mac (Private)"
    case zaiWeb = "Continue on chat.z.ai"
    case geminiWeb = "Google Gemini Web (Signed-In — No Key)"
    case gemini = "Google Gemini (API Key)"
    case ollamaLocal = "Local Ollama / LM Studio"
    case zaiAPI = "Z.ai API (GLM)"
    case zcode = "ZCode (Online Agent)"
    case anthropic = "Claude (Anthropic)"
    case openAI = "ChatGPT (OpenAI)"
    case openAICompatible = "Custom Compatible API"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        if raw == "Google Gemini" {
            self = .gemini
        } else {
            self = FollowUpProviderKind(rawValue: raw) ?? .appleLocal
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .zaiAPI, .anthropic, .openAI, .gemini:
            return true
        case .appleLocal, .zaiWeb, .geminiWeb, .zcode, .ollamaLocal, .openAICompatible:
            return false
        }
    }

    var badgeName: String {
        switch self {
        case .appleLocal: return "On-Device Mac AI"
        case .zaiWeb: return "chat.z.ai Web"
        case .geminiWeb: return "Gemini Web"
        case .ollamaLocal: return "Local Model"
        case .zaiAPI: return "Z.ai GLM"
        case .zcode: return "ZCode"
        case .anthropic: return "Claude"
        case .openAI: return "OpenAI"
        case .gemini: return "Gemini"
        case .openAICompatible: return "Custom AI"
        }
    }

    var isLocalPrivate: Bool {
        switch self {
        case .appleLocal, .ollamaLocal:
            return true
        case .zaiWeb, .geminiWeb, .zaiAPI, .zcode, .anthropic, .openAI, .gemini, .openAICompatible:
            return false
        }
    }
}

struct ProviderSettings: Codable, Equatable, Sendable {
    var preferredProvider: FollowUpProviderKind = .appleLocal
    var ollamaBaseURL: String = "http://127.0.0.1:11434"
    var ollamaModel: String = "llama3.2"
    var zaiModel: String = "glm-4-plus"
    var anthropicModel: String = "claude-sonnet-4-5"
    var openAIModel: String = "gpt-4o"
    var geminiModel: String = "gemini-2.5-flash"
    var customBaseURL: String = "https://openrouter.ai/api/v1"
    var customModel: String = "meta-llama/llama-3.3-70b-instruct"
}

// MARK: - Cherry-Pick Context Basket & Cross-Provider Peer Review

struct CherryPickItem: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case messageExcerpt(chatId: String, chatTitle: String, nodeId: String, role: String, author: String, timestampMs: Int64)
        case codeSnippet(chatId: String, chatTitle: String, nodeId: String, language: String)
        case vaultAttachment(AttachmentRecord, resolvedURL: URL?)
        case localMacFile(URL)
    }

    let id: String
    let kind: Kind
    var editableText: String
    var transcribedText: String = ""
    var isIncluded: Bool = true

    var isUserSaid: Bool {
        if case .messageExcerpt(_, _, _, let role, _, _) = kind {
            return role.uppercased().contains("USER")
        }
        return false
    }

    var title: String {
        switch kind {
        case .messageExcerpt(_, let chatTitle, _, let role, let author, _):
            return "\(role.uppercased().contains("USER") ? "Question" : author) · \(chatTitle)"
        case .codeSnippet(_, let chatTitle, _, let lang):
            return "\(lang.isEmpty ? "Code" : lang.uppercased()) snippet · \(chatTitle)"
        case .vaultAttachment(let att, _):
            return att.name
        case .localMacFile(let url):
            return url.lastPathComponent
        }
    }

    var subtitle: String {
        switch kind {
        case .messageExcerpt(_, _, _, _, _, let ts):
            if ts > 0 {
                return Date(timeIntervalSince1970: Double(ts) / 1000.0).formatted(date: .abbreviated, time: .shortened)
            }
            return "Conversation excerpt"
        case .codeSnippet(_, let chatTitle, _, _):
            return "From \(chatTitle)"
        case .vaultAttachment(let att, let url):
            let status = url != nil ? "Ready on Mac" : "Missing offline"
            return "\(att.category.rawValue) from \"\(att.chatTitle)\" · \(status)"
        case .localMacFile(let url):
            let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            return "Mac file · \(ByteCountFormatter.string(fromByteCount: sz, countStyle: .file))"
        }
    }

    var fileURL: URL? {
        switch kind {
        case .vaultAttachment(_, let url): return url
        case .localMacFile(let url): return url
        case .messageExcerpt, .codeSnippet: return nil
        }
    }

    var isAttachment: Bool {
        switch kind {
        case .vaultAttachment, .localMacFile: return true
        case .messageExcerpt, .codeSnippet: return false
        }
    }
}

struct PreparedMultimodalAttachment: Sendable {
    let fileName: String
    let fileURL: URL
    let mimeType: String
    let category: AttachmentCategory
    let fileSize: Int64
    let jpegBase64: String?
    let pdfBase64: String?
    let renderedPDFPageJPEGsBase64: [String]
    let extractedText: String?
}

enum PeerReviewFocus: String, CaseIterable, Identifiable, Sendable {
    case accuracyAndBlindSpots = "Check Accuracy & Blind Spots"
    case improveAndRewrite = "Improve & Rewrite"
    case prosConsTradeoffs = "Alternative Angle & Trade-Offs"
    case verifyAgainstFiles = "Verify Against Attached Photos & PDFs"
    case customPrompt = "Custom Review Question"

    var id: String { rawValue }

    var plainSubtitle: String {
        switch self {
        case .accuracyAndBlindSpots:
            return "Fact-check claims, math, code, and call out anything missed or questionable."
        case .improveAndRewrite:
            return "Critique briefly, then produce a stronger, clearer version."
        case .prosConsTradeoffs:
            return "Challenge assumptions and surface alternative approaches with trade-offs."
        case .verifyAgainstFiles:
            return "Cross-check every statement directly against the attached photos, PDFs, and files."
        case .customPrompt:
            return "Ask the reviewer AI your own specific question about this response."
        }
    }

    var promptInstruction: String {
        switch self {
        case .accuracyAndBlindSpots:
            return "Carefully review the response below for factual accuracy, logical soundness, edge cases, and blind spots. Clearly list (1) What holds up well, (2) Corrections or risks, and (3) Anything important that was missed."
        case .improveAndRewrite:
            return "Review the response below, note the top 2–3 improvements needed, and then provide an improved, ready-to-use version."
        case .prosConsTradeoffs:
            return "Provide an independent second opinion on the response below: challenge its key assumptions, present alternative options, and compare concrete pros and cons."
        case .verifyAgainstFiles:
            return "Cross-check every claim, figure, and conclusion in the response below against the attached photos, PDFs, and documents. Flag any discrepancy or unsupported claim."
        case .customPrompt:
            return "Review the response below and address the user's specific review request."
        }
    }
}

struct PeerReviewTarget: Identifiable, Hashable, Sendable {
    var id: String { assistantNode.nodeId }
    let chatId: String
    let chatTitle: String
    let questionNode: MessageNode?
    let assistantNode: MessageNode
    let relatedAttachments: [AttachmentRecord]
}

// MARK: - Provider & Context Provenance Annotations ("Who Said What & Based on Which Piece")

enum ContextSourceKind: String, Codable, Hashable, Sendable {
    case conversationSection = "Conversation Excerpt"
    case codeSnippet = "Code Block"
    case photo = "Photo"
    case pdf = "PDF Document"
    case file = "Attached File"
    case reviewedResponse = "Reviewed AI Response"
}

struct ContextSourceRef: Identifiable, Codable, Hashable, Sendable {
    var id: String { tag }
    let tag: String                // e.g. "S1", "S2", "F1", "R1"
    let kind: ContextSourceKind
    let label: String              // e.g. "Home Roof & Discount Model" or "sample_invoice.pdf"
    let originSpeaker: String      // e.g. "You", "glm-5", "Claude", "Local File"
    let sourceChatId: String?
    let sourceChatTitle: String?
    let sourceNodeId: String?
    let excerptPreview: String
    let localFilePath: String?
}

struct ClaimAttribution: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let statementPreview: String
    let citedTags: [String]
}

struct ResponseProvenance: Codable, Hashable, Sendable {
    let providerName: String
    let reviewedProvider: String?
    let reviewFocus: String?
    let sources: [ContextSourceRef]
    let attributions: [ClaimAttribution]
}

// MARK: - Persistent Saved Clips (Curated "What I Said" + Attached Photos/PDFs & Transcribed Text)

enum ClipMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case staticSnapshot = "static"
    case smartRefreshable = "smart"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .staticSnapshot: return "Static Snapshot"
        case .smartRefreshable: return "Refreshable Search Clip"
        }
    }
}

enum ClipItemKind: String, Codable, Hashable, Sendable {
    case messageExcerpt = "message_excerpt"
    case codeSnippet = "code_snippet"
    case vaultAttachment = "vault_attachment"
    case localFile = "local_file"
    case note = "note"
}

enum ClipSortOrder: String, CaseIterable, Identifiable, Sendable {
    case conversationOrder = "Conversation Order"
    case manual = "Manual Order"
    case chronological = "Timeline (Oldest First)"
    case reverseChronological = "Newest First"
    case byChat = "Group by Chat"

    var id: String { rawValue }
}

enum ClipGroupByMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case byChat = "By Chat"
    case byZCodeProject = "By ZCode Project"
    case flat = "Flat List"

    var id: String { rawValue }
}

enum ClipItemFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All (Kept + Pruned)"
    case includedOnly = "Included"
    case prunedOnly = "Pruned (Review)"
    case userSaidOnly = "Only What I Said"
    case filesOnly = "Photos, PDFs & Files"

    var id: String { rawValue }
}

enum ClipCaptureScope: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case wholeConversationAutoPruned = "whole_pruned"
    case matchedExcerptsOnly = "excerpts_only"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wholeConversationAutoPruned: return "Whole Matching Chat(s) · Auto-Pruned"
        case .matchedExcerptsOnly: return "Matched Excerpts Only (Ordered)"
        }
    }
}

enum ClipPrunePreset: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case topicFocused = "topic_focused"
    case tightWindow = "tight_window"
    case lightCleanup = "light_cleanup"
    case keepEverything = "keep_all"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .topicFocused: return "Topic-Focused (Recommended)"
        case .tightWindow: return "Matched Moments (±1 Turn)"
        case .lightCleanup: return "Light Cleanup (Filler Only)"
        case .keepEverything: return "Keep Everything"
        }
    }

    var plainDescription: String {
        switch self {
        case .topicFocused:
            return "Keeps full relevant topic section(s), opening context, and follow-up corrections; unchecks off-topic tangents & filler."
        case .tightWindow:
            return "Keeps direct keyword/semantic hits ±1 turn plus opening context & corrections; unchecks everything else."
        case .lightCleanup:
            return "Keeps the full conversation in order; unchecks only short acknowledgments ('ok', 'thanks') & duplicate retries."
        case .keepEverything:
            return "Checks every turn verbatim in canonical conversation order."
        }
    }
}

enum ClipExportFormat: String, CaseIterable, Identifiable, Sendable {
    case promptMarkdown = "Prompt-Ready Markdown"
    case myWordsAndFileText = "My Words + File Text (Plain)"
    case structuredJSON = "Structured JSON (.vaultclip.json)"

    var id: String { rawValue }
}

enum ExternalWebDestination: String, CaseIterable, Identifiable, Sendable {
    case chatGPT = "ChatGPT Web"
    case claude = "Claude.ai"
    case perplexity = "Perplexity"
    case geminiWeb = "Google Gemini Web"
    case chatZai = "chat.z.ai"
    case custom = "Custom Online or Local Web URL…"

    var id: String { rawValue }

    var defaultURLString: String {
        switch self {
        case .chatGPT: return "https://chatgpt.com/"
        case .claude: return "https://claude.ai/new"
        case .perplexity: return "https://www.perplexity.ai/"
        case .geminiWeb: return "https://gemini.google.com/app"
        case .chatZai: return "https://chat.z.ai/"
        case .custom: return "http://127.0.0.1:3000/"
        }
    }
}

struct ClipQueryRecipe: Codable, Hashable, Sendable {
    var queries: [String]
    var filter: SearchFilter
    var includeUserAttachments: Bool = true
    var captureScope: ClipCaptureScope = .wholeConversationAutoPruned
    var prunePreset: ClipPrunePreset = .topicFocused

    init(
        queries: [String],
        filter: SearchFilter,
        includeUserAttachments: Bool = true,
        captureScope: ClipCaptureScope = .wholeConversationAutoPruned,
        prunePreset: ClipPrunePreset = .topicFocused
    ) {
        self.queries = queries
        self.filter = filter
        self.includeUserAttachments = includeUserAttachments
        self.captureScope = captureScope
        self.prunePreset = prunePreset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queries = try c.decode([String].self, forKey: .queries)
        filter = try c.decode(SearchFilter.self, forKey: .filter)
        includeUserAttachments = (try? c.decode(Bool.self, forKey: .includeUserAttachments)) ?? true
        captureScope = (try? c.decode(ClipCaptureScope.self, forKey: .captureScope)) ?? .wholeConversationAutoPruned
        prunePreset = (try? c.decode(ClipPrunePreset.self, forKey: .prunePreset)) ?? .topicFocused
    }
}

struct ClipItem: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var clipId: String
    var position: Int
    var kind: ClipItemKind
    var chatId: String?
    var chatTitle: String
    var nodeId: String?
    var role: String                      // "USER" | "ASSISTANT" | "ATTACHMENT" | "NOTE"
    var speakerLabel: String
    var timestampMs: Int64
    var sourceQuery: String?
    var matchSource: String?
    var language: String = ""
    var originalText: String
    var editedText: String                // Trimmed/edited excerpt (for messages/code/notes) or optional user note (for files)
    var transcribedText: String = ""      // Extracted/OCR/PDF text for attached photos, PDFs, & files (editable!)
    var attachmentId: String?
    var attachmentName: String?
    var attachmentMime: String?
    var attachmentCategoryRaw: String?
    var attachmentSha256: String?
    var localFilePath: String?
    var isIncluded: Bool = true
    var turnIndex: Int = -1               // Canonical 0-based turn index along linearized conversation thread
    var isDirectHit: Bool = false         // True if turn directly matched keyword/semantic search
    var topicSegmentId: Int = 0           // On-device semantic topic segment ID within the chat
    var pruneReason: String? = nil        // Non-nil when unchecked/soft-pruned by ConversationChatterPruner
    var sourceKind: SessionSourceKind? = nil
    var projectName: String? = nil

    /// Returns a copy bound to `newClipId` with a fresh unique primary-key `id`
    /// so saving it into a new `SavedClip` never overwrites the original clip's rows in SQLite.
    func clonedForClip(_ newClipId: String, position newPosition: Int) -> ClipItem {
        ClipItem(
            id: "clipitem|\(UUID().uuidString.lowercased())",
            clipId: newClipId,
            position: newPosition,
            kind: kind,
            chatId: chatId,
            chatTitle: chatTitle,
            nodeId: nodeId,
            role: role,
            speakerLabel: speakerLabel,
            timestampMs: timestampMs,
            sourceQuery: sourceQuery,
            matchSource: matchSource,
            language: language,
            originalText: originalText,
            editedText: editedText,
            transcribedText: transcribedText,
            attachmentId: attachmentId,
            attachmentName: attachmentName,
            attachmentMime: attachmentMime,
            attachmentCategoryRaw: attachmentCategoryRaw,
            attachmentSha256: attachmentSha256,
            localFilePath: localFilePath,
            isIncluded: isIncluded,
            turnIndex: turnIndex,
            isDirectHit: isDirectHit,
            topicSegmentId: topicSegmentId,
            pruneReason: pruneReason,
            sourceKind: sourceKind,
            projectName: projectName
        )
    }

    var isAttachment: Bool {
        kind == .vaultAttachment || kind == .localFile
    }

    var isUserSaid: Bool {
        guard !isAttachment && (role.uppercased().contains("USER") || kind == .note) else { return false }
        let body = editedText.isEmpty ? originalText : editedText
        return !AgentHarnessFilter.isPureHarnessReminder(body)
    }

    var hasTranscribedText: Bool {
        !transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var category: AttachmentCategory {
        if let raw = attachmentCategoryRaw, let parsed = AttachmentCategory(rawValue: raw) {
            return parsed
        }
        return AttachmentCategory.classify(name: attachmentName ?? "", kind: "file", mimeType: attachmentMime)
    }

    var fileURL: URL? {
        guard let path = localFilePath, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var displayTitle: String {
        formattedDisplayTitle(showChatTitles: true, showZCodeProjectNames: true)
    }

    var displaySubtitle: String {
        formattedDisplaySubtitle(showChatTitles: true, showZCodeProjectNames: true)
    }

    func formattedDisplayTitle(showChatTitles: Bool, showZCodeProjectNames: Bool) -> String {
        let projPrefix: String = {
            guard sourceKind == .zcode, showZCodeProjectNames else { return "" }
            if let p = projectName, !p.isEmpty { return "ZCode/\(p) · " }
            return "ZCode · "
        }()
        let cleanChatTitle = showChatTitles ? (chatTitle.isEmpty ? "Conversation" : chatTitle) : ""
        switch kind {
        case .messageExcerpt:
            let who = role.uppercased().contains("USER") ? "You" : (speakerLabel.isEmpty ? "AI" : speakerLabel)
            if cleanChatTitle.isEmpty {
                return projPrefix.isEmpty ? who : "\(who) · \(projPrefix.trimmingCharacters(in: CharacterSet(charactersIn: " ·")))"
            }
            return "\(who) · \(projPrefix)\(cleanChatTitle)"
        case .codeSnippet:
            let langLabel = "\(language.isEmpty ? "Code" : language.uppercased()) snippet"
            if cleanChatTitle.isEmpty {
                return projPrefix.isEmpty ? langLabel : "\(langLabel) · \(projPrefix.trimmingCharacters(in: CharacterSet(charactersIn: " ·")))"
            }
            return "\(langLabel) · \(projPrefix)\(cleanChatTitle)"
        case .vaultAttachment, .localFile:
            return attachmentName ?? (localFilePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Attached File")
        case .note:
            if !showChatTitles {
                if role == "ZCODE_META" {
                    return showZCodeProjectNames ? (projectName.map { "ZCode/\($0) Context" } ?? "ZCode Task Context") : "Task Context"
                }
                return "Note"
            }
            return chatTitle.isEmpty ? "Note" : "\(projPrefix)\(chatTitle)"
        }
    }

    func formattedDisplaySubtitle(showChatTitles: Bool, showZCodeProjectNames: Bool) -> String {
        switch kind {
        case .messageExcerpt, .note:
            var parts: [String] = []
            if sourceKind == .zcode && showZCodeProjectNames {
                parts.append(projectName.map { "ZCode · \($0)" } ?? "ZCode Task")
            }
            if timestampMs > 0 {
                parts.append(Date(timeIntervalSince1970: Double(timestampMs) / 1000.0).formatted(date: .abbreviated, time: .shortened))
            }
            if let q = sourceQuery, !q.isEmpty {
                parts.append("matched \"\(q)\"")
            }
            return parts.isEmpty ? "Saved excerpt" : parts.joined(separator: " · ")
        case .codeSnippet:
            return (!showChatTitles || chatTitle.isEmpty) ? "Saved code block" : "From \(chatTitle)"
        case .vaultAttachment, .localFile:
            var parts: [String] = [category.rawValue]
            if sourceKind == .zcode && showZCodeProjectNames {
                parts.append(projectName.map { "ZCode/\($0)" } ?? "ZCode Artifact")
            }
            if showChatTitles && !chatTitle.isEmpty { parts.append("from \"\(chatTitle)\"") }
            parts.append(fileURL != nil ? "Saved on Mac" : "File unlinked")
            if hasTranscribedText { parts.append("Text transcribed") }
            return parts.joined(separator: " · ")
        }
    }

    /// Stable deduplication key across multi-search clip appends.
    var dedupKey: String {
        if let aid = attachmentId, !aid.isEmpty { return "att|\(aid)" }
        if isAttachment, let sha = attachmentSha256, !sha.isEmpty { return "sha|\(sha)" }
        if isAttachment, let path = localFilePath, !path.isEmpty { return "path|\(path)" }
        if let cid = chatId, let nid = nodeId, !cid.isEmpty, !nid.isEmpty {
            if kind == .codeSnippet {
                return "code|\(cid)|\(nid)|\(VaultStore.sha256Hex(originalText).prefix(12))"
            }
            return "node|\(cid)|\(nid)"
        }
        return "id|\(id)"
    }
}

struct SavedClip: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var title: String
    var notes: String = ""
    var mode: ClipMode = .staticSnapshot
    var queryRecipe: ClipQueryRecipe? = nil
    var defaultPrompt: String = ""
    var tags: [String] = []
    var isPinned: Bool = false
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var items: [ClipItem] = []
    var runCount: Int = 0
    var showChatTitles: Bool = true
    var showZCodeProjectNames: Bool = true
    var hiddenChatKeys: [String] = []
    var hiddenZCodeProjects: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, title, notes, mode, queryRecipe, defaultPrompt, tags, isPinned
        case createdAtMs, updatedAtMs, items, runCount, showChatTitles, showZCodeProjectNames
        case hiddenChatKeys, hiddenZCodeProjects
    }

    init(
        id: String,
        title: String,
        notes: String = "",
        mode: ClipMode = .staticSnapshot,
        queryRecipe: ClipQueryRecipe? = nil,
        defaultPrompt: String = "",
        tags: [String] = [],
        isPinned: Bool = false,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        items: [ClipItem] = [],
        runCount: Int = 0,
        showChatTitles: Bool = true,
        showZCodeProjectNames: Bool = true,
        hiddenChatKeys: [String] = [],
        hiddenZCodeProjects: [String] = []
    ) {
        self.id = id
        self.title = title
        self.notes = notes
        self.mode = mode
        self.queryRecipe = queryRecipe
        self.defaultPrompt = defaultPrompt
        self.tags = tags
        self.isPinned = isPinned
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.items = items
        self.runCount = runCount
        self.showChatTitles = showChatTitles
        self.showZCodeProjectNames = showZCodeProjectNames
        self.hiddenChatKeys = hiddenChatKeys
        self.hiddenZCodeProjects = hiddenZCodeProjects
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        mode = try c.decodeIfPresent(ClipMode.self, forKey: .mode) ?? .staticSnapshot
        queryRecipe = try c.decodeIfPresent(ClipQueryRecipe.self, forKey: .queryRecipe)
        defaultPrompt = try c.decodeIfPresent(String.self, forKey: .defaultPrompt) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        createdAtMs = try c.decode(Int64.self, forKey: .createdAtMs)
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        items = try c.decodeIfPresent([ClipItem].self, forKey: .items) ?? []
        runCount = try c.decodeIfPresent(Int.self, forKey: .runCount) ?? 0
        showChatTitles = try c.decodeIfPresent(Bool.self, forKey: .showChatTitles) ?? true
        showZCodeProjectNames = try c.decodeIfPresent(Bool.self, forKey: .showZCodeProjectNames) ?? true
        hiddenChatKeys = try c.decodeIfPresent([String].self, forKey: .hiddenChatKeys) ?? []
        hiddenZCodeProjects = try c.decodeIfPresent([String].self, forKey: .hiddenZCodeProjects) ?? []
    }

    var includedItems: [ClipItem] { items.filter(\.isIncluded) }
    var prunedItemCount: Int { items.filter { !$0.isIncluded }.count }
    var directHitCount: Int { items.filter(\.isDirectHit).count }
    var userExcerptCount: Int { items.filter(\.isUserSaid).count }
    var fileCount: Int { items.filter(\.isAttachment).count }
    var transcribedFileCount: Int { items.filter { $0.isAttachment && $0.hasTranscribedText }.count }
}

struct ClipRunRecord: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let clipId: String
    let providerKind: String
    let providerBadge: String
    let modelName: String
    let promptText: String
    let resultChatId: String?
    let ranAtMs: Int64
}

// MARK: - Objective-C Exception-Safe JSON Helpers
//
// Foundation's `+[NSJSONSerialization dataWithJSONObject:options:error:]` throws an
// uncatchable Objective-C `NSInvalidArgumentException` (`SIGABRT`) instead of returning
// an `NSError` whenever a top-level value is a String, Number, Bool, NSNull, bridged
// Swift `Optional.none as Any`, or contains non-finite floats. Always sanitize and
// check `JSONSerialization.isValidJSONObject` before encoding!

enum SafeJSON {
    /// Converts any decoded JSON fragment (`String`, `NSNull`, `NSNumber`, `Bool`, `[Any]`, `[String: Any]`)
    /// into a compact JSON/string representation without ever throwing an Objective-C exception.
    static func stringifyFragment(_ value: Any?) -> String? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        if let str = value as? String { return str }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            let d = num.doubleValue
            return d.isFinite ? num.stringValue : nil
        }
        let cleaned = sanitizeValue(value)
        if JSONSerialization.isValidJSONObject(cleaned),
           let data = try? JSONSerialization.data(withJSONObject: cleaned),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return nil
    }

    /// Safely encodes a JSON container (`[String: Any]` or `[Any]`) to `Data`, converting
    /// bridged Swift `nil`s and non-finite numbers cleanly and verifying `isValidJSONObject`
    /// so `NSJSONSerialization` can never abort the process.
    static func encode(_ object: Any, options: JSONSerialization.WritingOptions = []) throws -> Data {
        let cleaned = sanitizeValue(object)
        guard JSONSerialization.isValidJSONObject(cleaned) else {
            throw NSError(domain: "SafeJSON", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid top-level or nested JSON value prevented unsafe serialization."
            ])
        }
        return try JSONSerialization.data(withJSONObject: cleaned, options: options)
    }

    private static func sanitizeValue(_ raw: Any) -> Any {
        let mirror = Mirror(reflecting: raw)
        if mirror.displayStyle == .optional {
            if let child = mirror.children.first {
                return sanitizeValue(child.value)
            }
            return NSNull()
        }
        if raw is NSNull || raw is String {
            return raw
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num }
            return num.doubleValue.isFinite ? num : NSNull()
        }
        if let dict = raw as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = sanitizeValue(v)
            }
            return out
        }
        if let arr = raw as? [Any] {
            return arr.map { sanitizeValue($0) }
        }
        return String(describing: raw)
    }
}
