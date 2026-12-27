// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Persistent Clip Saver & Universal Query Builder for macOS:
// - Filter keyword & semantic search hits by speaker ("What I Said", "My Words + Files",
//   "AI Replies", "Files & OCR") without collapsing multiple matches per conversation.
// - Save found excerpts AND attached files (photos, PDFs, documents) with durable offline
//   copies plus PDFKit / Vision OCR transcribed text whenever text is present.
// - Reuse any Saved Clip as a fresh query with ANY local service (Apple On-Device AI,
//   Ollama, LM Studio, localhost web/API) or online service (Z.ai, Gemini, Claude, ChatGPT,
//   Perplexity, custom endpoints, or portable Markdown/JSON/folder export), with optional
//   outbound privacy scrubbing and Smart Refresh for newly synced matches.

import AppKit
import Foundation
import NaturalLanguage
import SwiftUI

// MARK: - Outbound Privacy Scrubber (Optional Before Sending a Clip Externally)

enum ClipPrivacyScrubber {
    private struct Rule {
        let pattern: String
        let replacement: String
    }

    private static let rules: [Rule] = [
        // JWTs
        Rule(pattern: #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, replacement: "[REDACTED_TOKEN]"),
        // Common API keys & bearer tokens
        Rule(pattern: #"(?:Bearer\s+)[A-Za-z0-9._\-]{16,}"#, replacement: "Bearer [REDACTED_KEY]"),
        Rule(pattern: #"\b(?:sk-[A-Za-z0-9_\-]{16,}|AIza[0-9A-Za-z_\-]{24,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9\-]{16,})\b"#, replacement: "[REDACTED_KEY]"),
        // Email addresses
        Rule(pattern: #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#, replacement: "[REDACTED_EMAIL]"),
        // macOS / Linux local home paths
        Rule(pattern: #"/Users/[A-Za-z0-9._\-]+/"#, replacement: "~/"),
        // US/Intl phone numbers (7+ digits formatted with separators)
        Rule(pattern: #"(?<!\d)(?:\+\d{1,3}[\s.\-]?)?(?:\(\d{3}\)|\d{3})[\s.\-]\d{3}[\s.\-]\d{4}(?!\d)"#, replacement: "[REDACTED_PHONE]")
    ]

    static func scrub(_ text: String) -> String {
        var out = text
        for rule in rules {
            guard let rx = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = rx.stringByReplacingMatches(in: out, range: range, withTemplate: rule.replacement)
        }
        return out
    }

    static func detectSensitiveCount(in text: String) -> Int {
        var total = 0
        for rule in rules {
            guard let rx = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            total += rx.numberOfMatches(in: text, range: range)
        }
        return total
    }
}

// MARK: - On-Device Conversation Chatter Pruner (Canonical Order + Topic Segmentation + Noise Pruning + Optional Smart AI Prune)

enum ConversationChatterPruner {
    private static let stopWords: Set<String> = [
        "that", "this", "with", "from", "your", "have", "will", "what", "when", "where",
        "which", "their", "there", "about", "would", "could", "should", "into", "more",
        "than", "also", "just", "like", "here", "please", "some", "them", "they", "then",
        "been", "were", "very", "much", "need", "want", "make", "give", "tell", "know"
    ]

    private static let fillerPhrases: Set<String> = [
        "ok", "okay", "k", "kk", "thanks", "thank you", "thx", "ty", "tysm",
        "got it", "gotcha", "sounds good", "looks good", "cool", "great", "nice",
        "awesome", "perfect", "wonderful", "excellent", "amazing", "fantastic",
        "continue", "go on", "keep going", "please continue", "next", "proceed",
        "try again", "retry", "regenerate", "yes", "yep", "yup", "yeah", "sure",
        "alright", "all right", "understood", "noted", "hi", "hello", "hey",
        "good morning", "good afternoon", "good evening", "bye", "goodbye", "cheers"
    ]

    private static let decisionOverrideCues: [String] = [
        "option", "choose", "pick", "use ", "instead", "cancel", "budget", "under ",
        "over ", "don't", "do not", "switch", "change", "prefer", "keep ", "drop ",
        "remove", "add ", "include", "exclude", "limit", "max ", "min ", "$"
    ]

    private static let coreferenceCues: [String] = [
        "actually", "wait", "instead", "also ", "what about", "change that",
        "make it", "make that", "swap ", "switch to", "on second thought",
        "rather ", "correction", "one more thing", "forget that", "never mind",
        "and make", "but make", "can we make", "let's make", "update that",
        "adjust that", "lower that", "raise that", "cheaper", "faster", "shorter"
    ]

    private static let openingConstraintCues: [String] = [
        "budget", "goal", "constraint", "requirement", "designing", "planning",
        "building", "project", "max ", "under $", "maximum", "minimum", "deadline",
        "my plan", "i want to", "i need to", "we are", "help me plan"
    ]

    static func significantTokens(_ text: String) -> Set<String> {
        let lower = text.lowercased()
        let parts = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return Set(parts.filter { $0.count >= 4 && !stopWords.contains($0) })
    }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let inter = a.intersection(b).count
        let union = a.union(b).count
        return union > 0 ? Double(inter) / Double(union) : 0
    }

    static func isFillerTurn(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if decisionOverrideCues.contains(where: { lower.contains($0) }) {
            return false
        }
        // Strip trailing/leading punctuation to match short conversational acks
        let cleaned = lower
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if fillerPhrases.contains(cleaned) { return true }
        let words = cleaned.split(separator: " ")
        if words.count <= 4 && trimmed.count <= 40 {
            let fillerWordSet: Set<String> = [
                "ok", "okay", "thanks", "thank", "you", "so", "much", "thx", "great",
                "awesome", "perfect", "cool", "nice", "got", "it", "sounds", "good",
                "looks", "yes", "yep", "sure", "please", "continue", "go", "on",
                "keep", "going", "try", "again", "hi", "hello", "hey", "alright", "noted"
            ]
            if !words.isEmpty && words.allSatisfy({ fillerWordSet.contains(String($0)) }) {
                return true
            }
        }
        return false
    }

    static func isCoreferenceFollowUp(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return coreferenceCues.contains { cue in
            lower.hasPrefix(cue) || lower.contains(" \(cue)")
        }
    }

    private struct TurnSignal {
        let index: Int
        let isUser: Bool
        let text: String
        let hasAttachment: Bool
        let isDirectHit: Bool
        let tokens: Set<String>
        let embedding: [Float]?
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return b.withUnsafeBufferPointer { buf in
            LocalSemanticEmbedder.cosineSimilarity(a, buf)
        }
    }

    /// Segments a linearized conversation into contiguous semantic Topic Segments (TextTiling-style).
    /// New topic boundaries are only evaluated on substantive USER turns so Q→A pairs stay unified.
    private static func computeTopicSegments(signals: [TurnSignal]) -> [Int] {
        guard !signals.isEmpty else { return [] }
        var segments = Array(repeating: 0, count: signals.count)
        var currentSeg = 0
        var lastSubstantiveIdx: Int? = nil
        var lastSubstantiveUserIdx: Int? = nil

        for i in signals.indices {
            let s = signals[i]
            let filler = !s.isDirectHit && !s.hasAttachment && isFillerTurn(s.text)
            if filler {
                segments[i] = currentSeg
                continue
            }

            if s.isUser, let prevIdx = lastSubstantiveIdx {
                // Coreference follow-ups belong to the active topic segment
                if !isCoreferenceFollowUp(s.text) {
                    var bestSim: Double = 0
                    var bestLex: Double = 0

                    let compareIndices = [prevIdx, lastSubstantiveUserIdx].compactMap { $0 }
                    for cmpIdx in compareIndices {
                        let cmp = signals[cmpIdx]
                        let lex = jaccard(s.tokens, cmp.tokens)
                        if lex > bestLex { bestLex = lex }
                        if let e1 = s.embedding, let e2 = cmp.embedding {
                            let c = Double(cosine(e1, e2))
                            if c > bestSim { bestSim = c }
                        }
                    }

                    let hasEmbeddings = s.embedding != nil && compareIndices.contains(where: { signals[$0].embedding != nil })
                    let isBoundary: Bool
                    if hasEmbeddings {
                        // Apple NLEmbedding English sentence vectors typically sit in [0.30, 0.85];
                        // a shift with zero lexical overlap and cosine < 0.56 signals a topic boundary.
                        isBoundary = (bestSim < 0.56 && bestLex < 0.06) || (bestSim < 0.44 && bestLex < 0.12)
                    } else {
                        isBoundary = bestLex < 0.06 && s.tokens.count >= 2
                    }
                    if isBoundary {
                        currentSeg += 1
                    }
                }
            }

            segments[i] = currentSeg
            lastSubstantiveIdx = i
            if s.isUser { lastSubstantiveUserIdx = i }
        }
        return segments
    }

    private struct PruneDecision {
        let isIncluded: Bool
        let reason: String?
    }

    private static func evaluatePruning(
        signals: [TurnSignal],
        topicSegments: [Int],
        preset: ClipPrunePreset,
        userSaidOnly: Bool
    ) -> [PruneDecision] {
        let n = signals.count
        guard n > 0 else { return [] }

        let directHitIndices = Set(signals.indices.filter { signals[$0].isDirectHit })
        let anchorSegments = Set(directHitIndices.map { topicSegments[$0] })

        // 1. Deterministic filler & superseded near-duplicate retry detection
        var isFiller = Array(repeating: false, count: n)
        var isHarnessReminder = Array(repeating: false, count: n)
        var isSuperseded = Array(repeating: false, count: n)

        for i in 0..<n {
            let s = signals[i]
            if AgentHarnessFilter.isPureHarnessReminder(s.text) {
                isHarnessReminder[i] = true
                continue
            }
            if !s.isDirectHit && !s.hasAttachment && isFillerTurn(s.text) {
                isFiller[i] = true
            }
            if s.isUser && !s.isDirectHit && !s.hasAttachment && !isFiller[i] {
                var userAhead = 0
                for j in (i + 1)..<n where signals[j].isUser {
                    userAhead += 1
                    if userAhead > 2 { break }
                    let lex = jaccard(s.tokens, signals[j].tokens)
                    let sem: Double = {
                        if let e1 = s.embedding, let e2 = signals[j].embedding {
                            return Double(cosine(e1, e2))
                        }
                        return 0
                    }()
                    let normA = s.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let normB = signals[j].text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if normA == normB || lex >= 0.80 || sem >= 0.88 {
                        isSuperseded[i] = true
                        break
                    }
                }
            }
        }

        // 2. Base keep set before rescues
        var kept = Set<Int>()
        for i in 0..<n {
            let s = signals[i]
            if isHarnessReminder[i] && preset != .keepEverything { continue }
            if userSaidOnly && (!s.isUser || isHarnessReminder[i]) { continue }
            if preset == .keepEverything {
                kept.insert(i)
                continue
            }
            if s.isDirectHit {
                kept.insert(i)
                continue
            }
            if isFiller[i] || isSuperseded[i] { continue }
            switch preset {
            case .keepEverything, .lightCleanup:
                kept.insert(i)
            case .topicFocused:
                if anchorSegments.contains(topicSegments[i]) {
                    kept.insert(i)
                }
            case .tightWindow:
                let nearHit = directHitIndices.contains { abs($0 - i) <= 1 }
                if nearHit {
                    kept.insert(i)
                }
            }
        }

        // 3. Opening Goal / Constraint Rescue (Turn 0 or first substantive user turn)
        if preset == .topicFocused || preset == .tightWindow {
            if let firstUser = signals.indices.first(where: { signals[$0].isUser && !isFiller[$0] && !isSuperseded[$0] }),
               !kept.contains(firstUser), firstUser <= 1 {
                let s0 = signals[firstUser]
                let lower0 = s0.text.lowercased()
                let hasGoalCue = openingConstraintCues.contains { lower0.contains($0) }
                let anchorOverlap = directHitIndices.contains { hitIdx in
                    let hit = signals[hitIdx]
                    if !s0.tokens.intersection(hit.tokens).isEmpty { return true }
                    if let e0 = s0.embedding, let eh = hit.embedding, cosine(e0, eh) >= 0.28 { return true }
                    return false
                }
                if hasGoalCue || anchorOverlap {
                    kept.insert(firstUser)
                }
            }
        }

        // 4. Coreference / Correction Rescue (chained follow-ups right after a kept turn)
        if preset == .topicFocused || preset == .tightWindow {
            var changed = true
            while changed {
                changed = false
                for i in 1..<n where !kept.contains(i) && !isFiller[i] && !isSuperseded[i] {
                    let s = signals[i]
                    if userSaidOnly && !s.isUser { continue }
                    let prevKept = kept.contains(i - 1) || (i >= 2 && kept.contains(i - 2) && !signals[i - 1].isUser)
                    if prevKept && isCoreferenceFollowUp(s.text) {
                        kept.insert(i)
                        changed = true
                    }
                }
            }
        }

        // 5. Build final non-destructive PruneDecision array with clear plain-English reasons
        return (0..<n).map { i in
            let s = signals[i]
            if kept.contains(i) {
                return PruneDecision(isIncluded: true, reason: nil)
            }
            if isHarnessReminder[i] {
                return PruneDecision(isIncluded: false, reason: "Agent system reminder")
            }
            if userSaidOnly && !s.isUser {
                return PruneDecision(isIncluded: false, reason: "AI reply (user-only filter)")
            }
            if isFiller[i] {
                return PruneDecision(isIncluded: false, reason: "Short ack / filler")
            }
            if isSuperseded[i] {
                return PruneDecision(isIncluded: false, reason: "Superseded retry")
            }
            if preset == .tightWindow {
                return PruneDecision(isIncluded: false, reason: "Outside ±1 match window")
            }
            return PruneDecision(isIncluded: false, reason: "Off-topic tangent")
        }
    }

    /// Captures the ENTIRE linearized conversation(s) containing `hits` in canonical `turnIndex` order,
    /// anchors each turn's attached photos/PDFs (with transcribed text) right under that turn, and
    /// soft-prunes unnecessary chatter by setting `isIncluded = false` + `pruneReason` so users can review every pruned turn.
    static func buildWholeConversationClipItems(
        from hits: [SearchHit],
        clipId: String,
        query: String,
        preset: ClipPrunePreset,
        userSaidOnly: Bool,
        includeTurnAttachments: Bool,
        includeZCodeContext: Bool = true,
        vault: VaultStore
    ) -> [ClipItem] {
        guard !hits.isEmpty else { return [] }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hitsByChat = Dictionary(grouping: hits, by: \.chatId)

        // Order conversations chronologically (oldest session first, tie-breaking by earliest hit timestamp)
        let orderedChatIds = hitsByChat.keys.sorted { a, b in
            let sa = vault.fetchSession(id: a)
            let sb = vault.fetchSession(id: b)
            let ta = (sa?.createdAtMs ?? 0) > 0 ? sa!.createdAtMs : (hitsByChat[a]?.map(\.timestampMs).min() ?? 0)
            let tb = (sb?.createdAtMs ?? 0) > 0 ? sb!.createdAtMs : (hitsByChat[b]?.map(\.timestampMs).min() ?? 0)
            if ta != tb { return ta < tb }
            return (sa?.title ?? a) < (sb?.title ?? b)
        }

        var out: [ClipItem] = []
        var seen = Set<String>()
        let zcodeProjectById = Dictionary(uniqueKeysWithValues: vault.fetchZCodeProjects().map { ($0.projectId, $0) })

        for chatId in orderedChatIds {
            let chatHits = hitsByChat[chatId] ?? []
            let session = vault.fetchSession(id: chatId)
            let chatTitle = session?.title ?? (chatHits.first?.chatTitle ?? "Conversation")
            let srcKind = session?.sourceKind ?? chatHits.first?.sourceKind
            let projSummary = session?.projectId.flatMap { zcodeProjectById[$0] }
            let projName = projSummary?.name ?? chatHits.first?.projectName
            let thread = vault.fetchConversationThread(chatId: chatId).messages

            var hitMatchSourceByNode: [String: String] = [:]
            var keywordHitNodeIds = Set<String>()
            var rawHitNodeIds = Set<String>()
            var directHitAttachmentIds = Set<String>()
            var hasZCodeMetaHit = false
            for h in chatHits {
                if h.isZCodeMetaHit { hasZCodeMetaHit = true }
                if let nid = h.nodeId, !nid.isEmpty {
                    rawHitNodeIds.insert(nid)
                    if h.matchSource == .keywordMessage || h.matchSource == .hybridBoth || h.matchSource == .attachmentText {
                        keywordHitNodeIds.insert(nid)
                    }
                    if hitMatchSourceByNode[nid] == nil {
                        hitMatchSourceByNode[nid] = h.matchSource.rawValue
                    }
                }
                if let att = h.matchedAttachment {
                    directHitAttachmentIds.insert(att.id)
                    if !att.messageNodeId.isEmpty {
                        rawHitNodeIds.insert(att.messageNodeId)
                        keywordHitNodeIds.insert(att.messageNodeId)
                        if hitMatchSourceByNode[att.messageNodeId] == nil {
                            hitMatchSourceByNode[att.messageNodeId] = h.matchSource.rawValue
                        }
                    }
                }
            }

            // Include structured ZCode project, workspace, To-Do checklist & Git diff summary note when requested
            if includeZCodeContext, let session, srcKind == .zcode {
                let metaText = VaultStore.formatZCodeTaskMetaText(
                    session: session,
                    projectName: projName,
                    gitRemote: projSummary?.gitRemote
                )
                if !metaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let metaItem = ClipItem(
                        id: "clipitem|\(UUID().uuidString.lowercased())",
                        clipId: clipId,
                        position: out.count,
                        kind: .note,
                        chatId: chatId,
                        chatTitle: chatTitle,
                        nodeId: "zcode_meta",
                        role: "ZCODE_META",
                        speakerLabel: projName.map { "ZCode · \($0) Context" } ?? "ZCode Task Context",
                        timestampMs: session.createdAtMs > 0 ? session.createdAtMs : session.updatedAtMs,
                        sourceQuery: hasZCodeMetaHit && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                        matchSource: hasZCodeMetaHit ? "ZCode project / checklist match" : "ZCode project context",
                        language: "",
                        originalText: metaText,
                        editedText: metaText,
                        transcribedText: "",
                        attachmentId: nil,
                        attachmentName: nil,
                        attachmentMime: nil,
                        attachmentCategoryRaw: nil,
                        attachmentSha256: nil,
                        localFilePath: nil,
                        isIncluded: true,
                        turnIndex: -1,
                        isDirectHit: hasZCodeMetaHit,
                        topicSegmentId: 0,
                        pruneReason: nil,
                        sourceKind: .zcode,
                        projectName: projName
                    )
                    if seen.insert(metaItem.dedupKey).inserted {
                        out.append(metaItem)
                    }
                }
            }

            if thread.isEmpty {
                if includeTurnAttachments {
                    for att in vault.fetchAttachments(chatId: chatId) {
                        let attIsHit = directHitAttachmentIds.contains(att.id)
                        let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: session?.latestSnapshotFolder)
                        let preserved: (preservedURL: URL?, transcribedText: String?, sha256: String?, mimeType: String?)
                        if let resolved {
                            preserved = vault.preserveAndTranscribeFile(sourceURL: resolved, existingAttachment: att, highAccuracyOCR: true)
                        } else {
                            preserved = (nil, att.extractedText, att.sha256, att.mimeType)
                        }
                        let attItem = ClipItem(
                            id: "clipitem|\(UUID().uuidString.lowercased())",
                            clipId: clipId,
                            position: out.count,
                            kind: .vaultAttachment,
                            chatId: att.chatId,
                            chatTitle: chatTitle,
                            nodeId: att.messageNodeId,
                            role: att.role.isEmpty ? "ATTACHMENT" : att.role,
                            speakerLabel: srcKind == .zcode ? "ZCode Artifact" : "Attached File",
                            timestampMs: att.timestampMs,
                            sourceQuery: attIsHit && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                            matchSource: attIsHit ? "Matched file" : "Task attachment",
                            language: "",
                            originalText: "",
                            editedText: "",
                            transcribedText: preserved.transcribedText ?? "",
                            attachmentId: att.id,
                            attachmentName: att.name,
                            attachmentMime: preserved.mimeType ?? att.mimeType,
                            attachmentCategoryRaw: att.category.rawValue,
                            attachmentSha256: preserved.sha256 ?? att.sha256,
                            localFilePath: preserved.preservedURL?.path ?? resolved?.path,
                            isIncluded: true,
                            turnIndex: -1,
                            isDirectHit: attIsHit,
                            topicSegmentId: 0,
                            pruneReason: nil,
                            sourceKind: srcKind,
                            projectName: projName
                        )
                        if seen.insert(attItem.dedupKey).inserted {
                            out.append(attItem)
                        }
                    }
                }
                continue
            }

            let queryTokens = significantTokens(trimmedQuery)
            let queryEmb = trimmedQuery.isEmpty ? nil : LocalSemanticEmbedder.embed(trimmedQuery)

            // Verify true content hits on each turn's OWN text (preventing chat-title semantic spillover
            // from marking filler or off-topic turns as direct hits).
            var directHitNodeIds = Set<String>()
            for node in thread where rawHitNodeIds.contains(node.nodeId) {
                if keywordHitNodeIds.contains(node.nodeId) {
                    directHitNodeIds.insert(node.nodeId)
                    continue
                }
                // Pure semantic hit: verify turn isn't filler and genuinely relates to query on its own text
                let turnTokens = significantTokens(node.text)
                let sharesQueryWord = !queryTokens.isEmpty && !turnTokens.intersection(queryTokens).isEmpty
                if isFillerTurn(node.text) && !sharesQueryWord { continue }
                if sharesQueryWord {
                    directHitNodeIds.insert(node.nodeId)
                } else if let qEmb = queryEmb, let tEmb = LocalSemanticEmbedder.embed(node.text), cosine(qEmb, tEmb) >= 0.45 {
                    directHitNodeIds.insert(node.nodeId)
                }
            }
            if directHitNodeIds.isEmpty {
                // Fallback if every hit was title-only or below strict threshold: keep non-filler raw hits
                directHitNodeIds = Set(thread.filter { rawHitNodeIds.contains($0.nodeId) && !isFillerTurn($0.text) }.map(\.nodeId))
                if directHitNodeIds.isEmpty { directHitNodeIds = rawHitNodeIds }
            }

            // Build semantic & lexical signals on each turn's OWN text (no chatTitle bias!)
            let signals: [TurnSignal] = thread.enumerated().map { (idx, node) in
                let isHit = directHitNodeIds.contains(node.nodeId)
                return TurnSignal(
                    index: idx,
                    isUser: node.isUser,
                    text: node.text,
                    hasAttachment: !node.attachments.isEmpty,
                    isDirectHit: isHit,
                    tokens: significantTokens(node.text),
                    embedding: LocalSemanticEmbedder.embed(node.text)
                )
            }

            let topicSegments = computeTopicSegments(signals: signals)
            let decisions = evaluatePruning(
                signals: signals,
                topicSegments: topicSegments,
                preset: preset,
                userSaidOnly: userSaidOnly
            )

            for (turnIdx, node) in thread.enumerated() {
                let dec = decisions[turnIdx]
                let isHit = directHitNodeIds.contains(node.nodeId)
                let speaker = node.isUser ? "You" : (node.modelOrProvider.isEmpty ? "AI" : node.modelOrProvider)

                if !node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let item = ClipItem(
                        id: "clipitem|\(UUID().uuidString.lowercased())",
                        clipId: clipId,
                        position: out.count,
                        kind: .messageExcerpt,
                        chatId: chatId,
                        chatTitle: chatTitle,
                        nodeId: node.nodeId,
                        role: node.role,
                        speakerLabel: speaker,
                        timestampMs: node.timestampMs,
                        sourceQuery: isHit && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                        matchSource: hitMatchSourceByNode[node.nodeId],
                        language: "",
                        originalText: node.text,
                        editedText: node.text,
                        transcribedText: "",
                        attachmentId: nil,
                        attachmentName: nil,
                        attachmentMime: nil,
                        attachmentCategoryRaw: nil,
                        attachmentSha256: nil,
                        localFilePath: nil,
                        isIncluded: dec.isIncluded,
                        turnIndex: turnIdx,
                        isDirectHit: isHit,
                        topicSegmentId: topicSegments[turnIdx],
                        pruneReason: dec.reason,
                        sourceKind: srcKind,
                        projectName: projName
                    )
                    if seen.insert(item.dedupKey).inserted {
                        out.append(item)
                    }
                }

                // Anchor attached photos, PDFs & files directly beneath their owning turn
                if includeTurnAttachments {
                    for att in node.attachments {
                        let attIsHit = directHitAttachmentIds.contains(att.id)
                        let attIncluded = attIsHit || dec.isIncluded
                        let snap = session?.latestSnapshotFolder
                        let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: snap)
                        let preserved: (preservedURL: URL?, transcribedText: String?, sha256: String?, mimeType: String?)
                        if let resolved {
                            preserved = vault.preserveAndTranscribeFile(sourceURL: resolved, existingAttachment: att, highAccuracyOCR: true)
                        } else {
                            preserved = (nil, att.extractedText, att.sha256, att.mimeType)
                        }
                        let attItem = ClipItem(
                            id: "clipitem|\(UUID().uuidString.lowercased())",
                            clipId: clipId,
                            position: out.count,
                            kind: .vaultAttachment,
                            chatId: att.chatId,
                            chatTitle: chatTitle,
                            nodeId: att.messageNodeId,
                            role: att.role.isEmpty ? node.role : att.role,
                            speakerLabel: node.isUser ? "You (Attached File)" : (srcKind == .zcode ? "ZCode Artifact" : "Attached File"),
                            timestampMs: att.timestampMs > 0 ? att.timestampMs : node.timestampMs,
                            sourceQuery: attIsHit && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                            matchSource: attIsHit ? "Matched file" : "Attached to turn \(turnIdx + 1)",
                            language: "",
                            originalText: "",
                            editedText: "",
                            transcribedText: preserved.transcribedText ?? "",
                            attachmentId: att.id,
                            attachmentName: att.name,
                            attachmentMime: preserved.mimeType ?? att.mimeType,
                            attachmentCategoryRaw: att.category.rawValue,
                            attachmentSha256: preserved.sha256 ?? att.sha256,
                            localFilePath: preserved.preservedURL?.path ?? resolved?.path,
                            isIncluded: attIncluded,
                            turnIndex: turnIdx,
                            isDirectHit: attIsHit,
                            topicSegmentId: topicSegments[turnIdx],
                            pruneReason: attIncluded ? nil : dec.reason,
                            sourceKind: srcKind,
                            projectName: projName
                        )
                        if seen.insert(attItem.dedupKey).inserted {
                            out.append(attItem)
                        }
                    }
                }
            }

            // Include any chat/task-level attachments not bound to a specific thread node (e.g. ZCode workspace artifacts)
            if includeTurnAttachments {
                for att in vault.fetchAttachments(chatId: chatId) {
                    let attKey = "att|\(att.id)"
                    guard !seen.contains(attKey) else { continue }
                    let attIsHit = directHitAttachmentIds.contains(att.id)
                    let attIncluded = attIsHit || hasZCodeMetaHit || preset == .keepEverything
                    let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: session?.latestSnapshotFolder)
                    let preserved: (preservedURL: URL?, transcribedText: String?, sha256: String?, mimeType: String?)
                    if let resolved {
                        preserved = vault.preserveAndTranscribeFile(sourceURL: resolved, existingAttachment: att, highAccuracyOCR: true)
                    } else {
                        preserved = (nil, att.extractedText, att.sha256, att.mimeType)
                    }
                    let attItem = ClipItem(
                        id: "clipitem|\(UUID().uuidString.lowercased())",
                        clipId: clipId,
                        position: out.count,
                        kind: .vaultAttachment,
                        chatId: att.chatId,
                        chatTitle: chatTitle,
                        nodeId: att.messageNodeId,
                        role: att.role.isEmpty ? "ATTACHMENT" : att.role,
                        speakerLabel: srcKind == .zcode ? "ZCode Artifact" : "Attached File",
                        timestampMs: att.timestampMs,
                        sourceQuery: attIsHit && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                        matchSource: attIsHit ? "Matched file" : "Task attachment",
                        language: "",
                        originalText: "",
                        editedText: "",
                        transcribedText: preserved.transcribedText ?? "",
                        attachmentId: att.id,
                        attachmentName: att.name,
                        attachmentMime: preserved.mimeType ?? att.mimeType,
                        attachmentCategoryRaw: att.category.rawValue,
                        attachmentSha256: preserved.sha256 ?? att.sha256,
                        localFilePath: preserved.preservedURL?.path ?? resolved?.path,
                        isIncluded: attIncluded,
                        turnIndex: -1,
                        isDirectHit: attIsHit,
                        topicSegmentId: 0,
                        pruneReason: attIncluded ? nil : "Task attachment (not directly matched)",
                        sourceKind: srcKind,
                        projectName: projName
                    )
                    if seen.insert(attItem.dedupKey).inserted {
                        out.append(attItem)
                    }
                }
            }
        }

        return out
    }

    /// Non-destructively re-applies a `ClipPrunePreset` to an existing Clip's items (preserving exact order and verbatim text).
    static func reapplyPrunePreset(
        _ preset: ClipPrunePreset,
        userSaidOnly: Bool,
        to items: [ClipItem]
    ) -> [ClipItem] {
        guard !items.isEmpty else { return items }
        var updated = items

        // Group message items per chat in order
        let messageIndicesByChat = Dictionary(grouping: updated.indices.filter { !updated[$0].isAttachment }) { idx in
            updated[idx].chatId ?? "__local__"
        }

        var turnDecisionByChatAndTurn: [String: PruneDecision] = [:]

        for (chatKey, indices) in messageIndicesByChat {
            let ordered = indices.sorted { a, b in
                let ta = updated[a].turnIndex
                let tb = updated[b].turnIndex
                if ta >= 0 && tb >= 0 && ta != tb { return ta < tb }
                return updated[a].position < updated[b].position
            }
            let attTurns = Set(updated.filter { $0.isAttachment && ($0.chatId ?? "__local__") == chatKey }.map(\.turnIndex))

            let signals: [TurnSignal] = ordered.enumerated().map { (pos, itemIdx) in
                let it = updated[itemIdx]
                let hasAtt = it.turnIndex >= 0 && attTurns.contains(it.turnIndex)
                return TurnSignal(
                    index: pos,
                    isUser: it.isUserSaid,
                    text: it.editedText.isEmpty ? it.originalText : it.editedText,
                    hasAttachment: hasAtt,
                    isDirectHit: it.isDirectHit,
                    tokens: significantTokens(it.editedText.isEmpty ? it.originalText : it.editedText),
                    embedding: LocalSemanticEmbedder.embed(it.editedText.isEmpty ? it.originalText : it.editedText)
                )
            }
            let topicSegments = computeTopicSegments(signals: signals)
            let decisions = evaluatePruning(
                signals: signals,
                topicSegments: topicSegments,
                preset: preset,
                userSaidOnly: userSaidOnly
            )

            for (pos, itemIdx) in ordered.enumerated() {
                let dec = decisions[pos]
                updated[itemIdx].isIncluded = dec.isIncluded
                updated[itemIdx].pruneReason = dec.reason
                updated[itemIdx].topicSegmentId = topicSegments[pos]
                if updated[itemIdx].turnIndex >= 0 {
                    turnDecisionByChatAndTurn["\(chatKey)|\(updated[itemIdx].turnIndex)"] = dec
                }
            }
        }

        // Sync attachment items with their owning turn's prune decision (direct-hit files stay checked!)
        for idx in updated.indices where updated[idx].isAttachment {
            if preset == .keepEverything || updated[idx].isDirectHit {
                updated[idx].isIncluded = true
                updated[idx].pruneReason = nil
                continue
            }
            let chatKey = updated[idx].chatId ?? "__local__"
            if updated[idx].turnIndex >= 0,
               let dec = turnDecisionByChatAndTurn["\(chatKey)|\(updated[idx].turnIndex)"] {
                updated[idx].isIncluded = dec.isIncluded
                updated[idx].pruneReason = dec.reason
            }
        }

        return updated
    }

    /// Optional Smart AI Pruner: asks the chosen local or online LLM to return ONLY strict JSON
    /// turn indices to keep (never rewriting or distorting verbatim user words!).
    static func applySmartAIPrune(
        clip: SavedClip,
        provider: FollowUpProviderKind,
        settings: ProviderSettings
    ) async throws -> (updatedItems: [ClipItem], keptCount: Int, prunedCount: Int) {
        let queriesText = clip.queryRecipe?.queries.joined(separator: ", ") ?? clip.title
        var outlineLines: [String] = []
        for (idx, item) in clip.items.enumerated() {
            let roleTag = item.isAttachment ? "FILE(\(item.attachmentName ?? "file"))" : (item.isUserSaid ? "USER" : "AI")
            let hitTag = item.isDirectHit ? " [MATCH]" : ""
            let previewSource = item.isAttachment
                ? (item.transcribedText.isEmpty ? item.editedText : item.transcribedText)
                : item.editedText
            let cleanPreview = String(previewSource.replacingOccurrences(of: "\n", with: " ").prefix(240))
            outlineLines.append("[\(idx)] \(roleTag)\(hitTag): \(cleanPreview)")
        }

        let systemContext = """
        You are pruning unnecessary chatter from a saved conversation clip so another LLM can understand the essential context cleanly.
        Return ONLY valid JSON with this exact shape (no prose outside JSON):
        {"keep": [0, 3, 4], "reasons": {"1": "Short greeting/filler", "2": "Off-topic tangent"}}
        Rules:
        1. ALWAYS keep items marked [MATCH] and any opening turn that establishes goals/constraints.
        2. Keep follow-up corrections/decisions that modify or build on matched items.
        3. Prune filler ("ok", "thanks"), duplicate retries, and unrelated off-topic tangents.
        """
        let userPrompt = """
        Clip topic / search query: \(queriesText)
        Numbered items in canonical conversation order:
        \(outlineLines.joined(separator: "\n"))
        """

        let outcome = try await FollowUpService.dispatchMultimodalQuery(
            systemContext: systemContext,
            userPrompt: userPrompt,
            attachments: [],
            provider: provider,
            settings: settings
        )

        // Extract JSON object from model response
        let raw = outcome.replyText
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"),
              start < end,
              let jsonData = String(raw[start...end]).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any],
              let keepArr = obj["keep"] as? [Any] else {
            throw NSError(domain: "ConversationChatterPruner", code: 422, userInfo: [
                NSLocalizedDescriptionKey: "The AI provider did not return a valid JSON keep-list. Try Topic-Focused local pruning instead."
            ])
        }

        var keepSet = Set<Int>()
        for v in keepArr {
            if let n = v as? Int { keepSet.insert(n) }
            else if let num = v as? NSNumber { keepSet.insert(num.intValue) }
        }
        let reasonsMap = (obj["reasons"] as? [String: String]) ?? [:]

        var updated = clip.items
        var keptCount = 0
        var prunedCount = 0
        for idx in updated.indices {
            // Never drop direct search matches unless user manually unchecks them
            if updated[idx].isDirectHit || keepSet.contains(idx) {
                updated[idx].isIncluded = true
                updated[idx].pruneReason = nil
                keptCount += 1
            } else {
                updated[idx].isIncluded = false
                updated[idx].pruneReason = reasonsMap["\(idx)"] ?? "Pruned by AI (\(outcome.providerBadge))"
                prunedCount += 1
            }
        }
        return (updated, keptCount, prunedCount)
    }

    // MARK: - User Pruning by Chat Session Title or ZCode Project Title

    static func distinctChatSources(in items: [ClipItem]) -> [(chatKey: String, title: String, totalCount: Int, includedCount: Int)] {
        var order: [String] = []
        var titleByKey: [String: String] = [:]
        var totalByKey: [String: Int] = [:]
        var incByKey: [String: Int] = [:]
        for item in items {
            let key = item.chatId ?? item.chatTitle
            guard !key.isEmpty else { continue }
            if titleByKey[key] == nil {
                order.append(key)
                titleByKey[key] = item.chatTitle.isEmpty ? "Untitled Chat" : item.chatTitle
            }
            totalByKey[key, default: 0] += 1
            if item.isIncluded { incByKey[key, default: 0] += 1 }
        }
        return order.map { k in
            (k, titleByKey[k] ?? "Untitled Chat", totalByKey[k] ?? 0, incByKey[k] ?? 0)
        }
    }

    static func distinctZCodeProjects(in items: [ClipItem]) -> [(projectName: String, totalCount: Int, includedCount: Int)] {
        var order: [String] = []
        var totalByProj: [String: Int] = [:]
        var incByProj: [String: Int] = [:]
        for item in items where item.sourceKind == .zcode {
            let p = (item.projectName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Uncategorized ZCode"
            if totalByProj[p] == nil { order.append(p) }
            totalByProj[p, default: 0] += 1
            if item.isIncluded { incByProj[p, default: 0] += 1 }
        }
        return order.map { p in
            (p, totalByProj[p] ?? 0, incByProj[p] ?? 0)
        }
    }

    static func setChatSourceIncluded(_ included: Bool, forChatKey chatKey: String, in items: [ClipItem]) -> [ClipItem] {
        items.map { item in
            let key = item.chatId ?? item.chatTitle
            guard key == chatKey else { return item }
            var copy = item
            copy.isIncluded = included
            copy.pruneReason = included ? nil : "Pruned chat: \(item.chatTitle.isEmpty ? "Untitled" : item.chatTitle)"
            return copy
        }
    }

    static func setZCodeProjectIncluded(_ included: Bool, projectName: String, in items: [ClipItem]) -> [ClipItem] {
        items.map { item in
            guard item.sourceKind == .zcode else { return item }
            let p = (item.projectName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Uncategorized ZCode"
            guard p == projectName else { return item }
            var copy = item
            copy.isIncluded = included
            copy.pruneReason = included ? nil : "Pruned ZCode project: \(projectName)"
            return copy
        }
    }
}

// MARK: - Clip Builder, File Preservation/Transcription & Smart Refresh

enum ClipBuilder {
    /// Converts selected message/attachment `SearchHit`s into deduplicated `ClipItem`s ordered canonically
    /// by conversation chronology and ascending `turnIndex` (never scrambled by relevance score).
    static func itemsFromSearchHits(
        _ hits: [SearchHit],
        clipId: String,
        query: String,
        includeTurnAttachments: Bool,
        includeZCodeContext: Bool = true,
        vault: VaultStore
    ) -> [ClipItem] {
        var out: [ClipItem] = []
        var seen = Set<String>()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let zcodeProjectById = Dictionary(uniqueKeysWithValues: vault.fetchZCodeProjects().map { ($0.projectId, $0) })

        // Precompute canonical `nodeId -> turnIndex` per chat so excerpts always preserve exact chat order
        var turnIndexByChatAndNode: [String: Int] = [:]
        var chatCreatedMs: [String: Int64] = [:]
        var sessionByChatId: [String: ChatSessionSummary] = [:]
        for chatId in Set(hits.map(\.chatId)) {
            let thread = vault.fetchConversationThread(chatId: chatId).messages
            for (idx, m) in thread.enumerated() {
                turnIndexByChatAndNode["\(chatId)|\(m.nodeId)"] = idx
            }
            if let sess = vault.fetchSession(id: chatId) {
                sessionByChatId[chatId] = sess
                chatCreatedMs[chatId] = sess.createdAtMs
            } else {
                chatCreatedMs[chatId] = 0
            }
        }

        // Order hits canonically: conversation chronology -> ZCode meta first -> ascending turnIndex -> messages before attachments
        let orderedHits = hits.sorted { a, b in
            if a.chatId != b.chatId {
                let ca = chatCreatedMs[a.chatId] ?? 0
                let cb = chatCreatedMs[b.chatId] ?? 0
                if ca != cb { return ca < cb }
                return a.chatTitle < b.chatTitle
            }
            if a.isZCodeMetaHit != b.isZCodeMetaHit { return a.isZCodeMetaHit }
            let ta = a.nodeId.flatMap { turnIndexByChatAndNode["\(a.chatId)|\($0)"] } ?? Int.max
            let tb = b.nodeId.flatMap { turnIndexByChatAndNode["\(b.chatId)|\($0)"] } ?? Int.max
            if ta != tb { return ta < tb }
            if a.isAttachmentHit != b.isAttachmentHit { return !a.isAttachmentHit }
            return a.timestampMs < b.timestampMs
        }

        func addAttachmentRecord(
            _ att: AttachmentRecord,
            turnIdx: Int,
            isDirectHit: Bool,
            sourceQuery: String?,
            matchSource: String?,
            sourceKind: SessionSourceKind?,
            projectName: String?
        ) {
            let snap = sessionByChatId[att.chatId]?.latestSnapshotFolder ?? vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
            let resolved = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: snap)
            let preserved: (preservedURL: URL?, transcribedText: String?, sha256: String?, mimeType: String?)
            if let resolved {
                preserved = vault.preserveAndTranscribeFile(sourceURL: resolved, existingAttachment: att, highAccuracyOCR: true)
            } else {
                preserved = (nil, att.extractedText, att.sha256, att.mimeType)
            }
            let item = ClipItem(
                id: "clipitem|\(UUID().uuidString.lowercased())",
                clipId: clipId,
                position: out.count,
                kind: .vaultAttachment,
                chatId: att.chatId,
                chatTitle: att.chatTitle,
                nodeId: att.messageNodeId,
                role: att.role.isEmpty ? "ATTACHMENT" : att.role,
                speakerLabel: att.role.uppercased().contains("USER") ? "You (Attached File)" : (sourceKind == .zcode ? "ZCode Artifact" : "Attached File"),
                timestampMs: att.timestampMs,
                sourceQuery: sourceQuery,
                matchSource: matchSource,
                language: "",
                originalText: "",
                editedText: "",
                transcribedText: preserved.transcribedText ?? "",
                attachmentId: att.id,
                attachmentName: att.name,
                attachmentMime: preserved.mimeType ?? att.mimeType,
                attachmentCategoryRaw: att.category.rawValue,
                attachmentSha256: preserved.sha256 ?? att.sha256,
                localFilePath: preserved.preservedURL?.path ?? resolved?.path,
                isIncluded: true,
                turnIndex: turnIdx,
                isDirectHit: isDirectHit,
                topicSegmentId: 0,
                pruneReason: nil,
                sourceKind: sourceKind,
                projectName: projectName
            )
            if seen.insert(item.dedupKey).inserted {
                out.append(item)
            }
        }

        for hit in orderedHits {
            let sess = sessionByChatId[hit.chatId]
            let projSummary = (hit.projectId ?? sess?.projectId).flatMap { zcodeProjectById[$0] }
            let resolvedProjName = hit.projectName ?? projSummary?.name
            let turnIdx = hit.nodeId.flatMap { turnIndexByChatAndNode["\(hit.chatId)|\($0)"] } ?? -1

            if hit.isZCodeMetaHit {
                let metaBody = sess.map {
                    VaultStore.formatZCodeTaskMetaText(session: $0, projectName: resolvedProjName, gitRemote: projSummary?.gitRemote)
                } ?? hit.fullText
                if !metaBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let metaItem = ClipItem(
                        id: "clipitem|\(UUID().uuidString.lowercased())",
                        clipId: clipId,
                        position: out.count,
                        kind: .note,
                        chatId: hit.chatId,
                        chatTitle: hit.chatTitle,
                        nodeId: "zcode_meta",
                        role: "ZCODE_META",
                        speakerLabel: resolvedProjName.map { "ZCode · \($0) Context" } ?? "ZCode Task Context",
                        timestampMs: hit.timestampMs,
                        sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                        matchSource: hit.matchSource.rawValue,
                        language: "",
                        originalText: metaBody,
                        editedText: metaBody,
                        transcribedText: "",
                        attachmentId: nil,
                        attachmentName: nil,
                        attachmentMime: nil,
                        attachmentCategoryRaw: nil,
                        attachmentSha256: nil,
                        localFilePath: nil,
                        isIncluded: true,
                        turnIndex: -1,
                        isDirectHit: true,
                        topicSegmentId: 0,
                        pruneReason: nil,
                        sourceKind: .zcode,
                        projectName: resolvedProjName
                    )
                    if seen.insert(metaItem.dedupKey).inserted {
                        out.append(metaItem)
                    }
                }
                if includeTurnAttachments {
                    for att in hit.turnAttachments {
                        addAttachmentRecord(
                            att, turnIdx: -1, isDirectHit: false,
                            sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                            matchSource: "Attached to ZCode task",
                            sourceKind: .zcode,
                            projectName: resolvedProjName
                        )
                    }
                }
                continue
            }

            if let att = hit.matchedAttachment {
                addAttachmentRecord(
                    att, turnIdx: turnIdx, isDirectHit: true,
                    sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                    matchSource: hit.matchSource.rawValue,
                    sourceKind: hit.sourceKind,
                    projectName: resolvedProjName
                )
                continue
            }

            if !hit.fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let item = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: out.count,
                    kind: .messageExcerpt,
                    chatId: hit.chatId,
                    chatTitle: hit.chatTitle,
                    nodeId: hit.nodeId,
                    role: hit.role,
                    speakerLabel: hit.speakerLabel,
                    timestampMs: hit.timestampMs,
                    sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                    matchSource: hit.matchSource.rawValue,
                    language: "",
                    originalText: hit.fullText,
                    editedText: hit.fullText,
                    transcribedText: "",
                    attachmentId: nil,
                    attachmentName: nil,
                    attachmentMime: nil,
                    attachmentCategoryRaw: nil,
                    attachmentSha256: nil,
                    localFilePath: nil,
                    isIncluded: true,
                    turnIndex: turnIdx,
                    isDirectHit: true,
                    topicSegmentId: 0,
                    pruneReason: nil,
                    sourceKind: hit.sourceKind,
                    projectName: resolvedProjName
                )
                if seen.insert(item.dedupKey).inserted {
                    out.append(item)
                }
            }

            if includeTurnAttachments {
                for att in hit.turnAttachments {
                    addAttachmentRecord(
                        att, turnIdx: turnIdx, isDirectHit: false,
                        sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                        matchSource: "Attached to matched message",
                        sourceKind: hit.sourceKind,
                        projectName: resolvedProjName
                    )
                }
            }
        }

        // Attach ZCode project/checklist summary context once per matched ZCode task when requested
        if includeZCodeContext {
            var zcodeChatOrder: [String] = []
            for h in orderedHits where h.sourceKind == .zcode {
                if !zcodeChatOrder.contains(h.chatId) { zcodeChatOrder.append(h.chatId) }
            }
            for cid in zcodeChatOrder {
                guard !seen.contains("node|\(cid)|zcode_meta"),
                      let sess = sessionByChatId[cid] else { continue }
                let projSummary = sess.projectId.flatMap { zcodeProjectById[$0] }
                let projName = projSummary?.name
                let metaBody = VaultStore.formatZCodeTaskMetaText(session: sess, projectName: projName, gitRemote: projSummary?.gitRemote)
                guard !metaBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let metaItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: out.count,
                    kind: .note,
                    chatId: cid,
                    chatTitle: sess.title,
                    nodeId: "zcode_meta",
                    role: "ZCODE_META",
                    speakerLabel: projName.map { "ZCode · \($0) Context" } ?? "ZCode Task Context",
                    timestampMs: sess.createdAtMs > 0 ? sess.createdAtMs : sess.updatedAtMs,
                    sourceQuery: nil,
                    matchSource: "ZCode project context",
                    language: "",
                    originalText: metaBody,
                    editedText: metaBody,
                    transcribedText: "",
                    attachmentId: nil,
                    attachmentName: nil,
                    attachmentMime: nil,
                    attachmentCategoryRaw: nil,
                    attachmentSha256: nil,
                    localFilePath: nil,
                    isIncluded: true,
                    turnIndex: -1,
                    isDirectHit: false,
                    topicSegmentId: 0,
                    pruneReason: nil,
                    sourceKind: .zcode,
                    projectName: projName
                )
                if seen.insert(metaItem.dedupKey).inserted {
                    out.append(metaItem)
                }
            }
        }

        return sortItems(out, by: .conversationOrder)
    }

    static func itemsFromCherryPickBasket(
        _ basket: [CherryPickItem],
        clipId: String,
        vault: VaultStore
    ) -> [ClipItem] {
        var out: [ClipItem] = []
        var seen = Set<String>()
        let zcodeProjectById = Dictionary(uniqueKeysWithValues: vault.fetchZCodeProjects().map { ($0.projectId, $0) })

        for (idx, item) in basket.enumerated() {
            let clipItem: ClipItem
            switch item.kind {
            case .messageExcerpt(let chatId, let chatTitle, let nodeId, let role, let author, let ts):
                let sess = vault.fetchSession(id: chatId)
                let projName = sess?.projectId.flatMap { zcodeProjectById[$0]?.name }
                clipItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: idx,
                    kind: role == "ZCODE_META" ? .note : .messageExcerpt,
                    chatId: chatId,
                    chatTitle: chatTitle,
                    nodeId: nodeId,
                    role: role,
                    speakerLabel: role.uppercased().contains("USER") ? "You" : author,
                    timestampMs: ts,
                    sourceQuery: nil,
                    matchSource: "Manual pick",
                    language: "",
                    originalText: item.editableText,
                    editedText: item.editableText,
                    transcribedText: "",
                    attachmentId: nil,
                    attachmentName: nil,
                    attachmentMime: nil,
                    attachmentCategoryRaw: nil,
                    attachmentSha256: nil,
                    localFilePath: nil,
                    isIncluded: item.isIncluded,
                    sourceKind: sess?.sourceKind,
                    projectName: projName
                )
            case .codeSnippet(let chatId, let chatTitle, let nodeId, let lang):
                let sess = vault.fetchSession(id: chatId)
                let projName = sess?.projectId.flatMap { zcodeProjectById[$0]?.name }
                clipItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: idx,
                    kind: .codeSnippet,
                    chatId: chatId,
                    chatTitle: chatTitle,
                    nodeId: nodeId,
                    role: "CODE",
                    speakerLabel: "Code Snippet",
                    timestampMs: 0,
                    sourceQuery: nil,
                    matchSource: "Manual pick",
                    language: lang,
                    originalText: item.editableText,
                    editedText: item.editableText,
                    transcribedText: "",
                    attachmentId: nil,
                    attachmentName: nil,
                    attachmentMime: nil,
                    attachmentCategoryRaw: nil,
                    attachmentSha256: nil,
                    localFilePath: nil,
                    isIncluded: item.isIncluded,
                    sourceKind: sess?.sourceKind,
                    projectName: projName
                )
            case .vaultAttachment(let att, let resolved):
                let sess = vault.fetchSession(id: att.chatId)
                let projName = sess?.projectId.flatMap { zcodeProjectById[$0]?.name }
                let snap = sess?.latestSnapshotFolder
                let url = resolved ?? att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: snap)
                let preserved = url.map { vault.preserveAndTranscribeFile(sourceURL: $0, existingAttachment: att, highAccuracyOCR: true) }
                let manualTranscript = item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalTranscript = manualTranscript.isEmpty ? (preserved?.transcribedText ?? att.extractedText ?? "") : manualTranscript
                clipItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: idx,
                    kind: .vaultAttachment,
                    chatId: att.chatId,
                    chatTitle: att.chatTitle,
                    nodeId: att.messageNodeId,
                    role: att.role.isEmpty ? "ATTACHMENT" : att.role,
                    speakerLabel: att.role.uppercased().contains("USER") ? "You (Attached File)" : (sess?.sourceKind == .zcode ? "ZCode Artifact" : "Attached File"),
                    timestampMs: att.timestampMs,
                    sourceQuery: nil,
                    matchSource: "Manual pick",
                    language: "",
                    originalText: "",
                    editedText: item.editableText,
                    transcribedText: finalTranscript,
                    attachmentId: att.id,
                    attachmentName: att.name,
                    attachmentMime: preserved?.mimeType ?? att.mimeType,
                    attachmentCategoryRaw: att.category.rawValue,
                    attachmentSha256: preserved?.sha256 ?? att.sha256,
                    localFilePath: preserved?.preservedURL?.path ?? url?.path,
                    isIncluded: item.isIncluded,
                    sourceKind: sess?.sourceKind,
                    projectName: projName
                )
            case .localMacFile(let url):
                let preserved = vault.preserveAndTranscribeFile(sourceURL: url, existingAttachment: nil, highAccuracyOCR: true)
                let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: preserved.mimeType)
                let manualTranscript = item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalTranscript = manualTranscript.isEmpty ? (preserved.transcribedText ?? "") : manualTranscript
                clipItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: idx,
                    kind: .localFile,
                    chatId: nil,
                    chatTitle: "Mac File",
                    nodeId: nil,
                    role: "USER",
                    speakerLabel: "You (Mac File)",
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
                    sourceQuery: nil,
                    matchSource: "Local file",
                    language: "",
                    originalText: "",
                    editedText: item.editableText,
                    transcribedText: finalTranscript,
                    attachmentId: nil,
                    attachmentName: url.lastPathComponent,
                    attachmentMime: preserved.mimeType,
                    attachmentCategoryRaw: cat.rawValue,
                    attachmentSha256: preserved.sha256,
                    localFilePath: preserved.preservedURL?.path ?? url.path,
                    isIncluded: item.isIncluded
                )
            }

            if seen.insert(clipItem.dedupKey).inserted {
                out.append(clipItem)
            }
        }
        return out
    }

    static func makeLocalFileClipItem(from url: URL, clipId: String, position: Int, vault: VaultStore) -> ClipItem {
        let preserved = vault.preserveAndTranscribeFile(sourceURL: url, existingAttachment: nil, highAccuracyOCR: true)
        let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: preserved.mimeType)
        return ClipItem(
            id: "clipitem|\(UUID().uuidString.lowercased())",
            clipId: clipId,
            position: position,
            kind: .localFile,
            chatId: nil,
            chatTitle: "Mac File",
            nodeId: nil,
            role: "USER",
            speakerLabel: "You (Mac File)",
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
            sourceQuery: nil,
            matchSource: "Added file",
            language: "",
            originalText: "",
            editedText: "",
            transcribedText: preserved.transcribedText ?? "",
            attachmentId: nil,
            attachmentName: url.lastPathComponent,
            attachmentMime: preserved.mimeType,
            attachmentCategoryRaw: cat.rawValue,
            attachmentSha256: preserved.sha256,
            localFilePath: preserved.preservedURL?.path ?? url.path,
            isIncluded: true
        )
    }

    static func cherryPickItems(from clipItems: [ClipItem], vault: VaultStore) -> [CherryPickItem] {
        clipItems.compactMap { item in
            switch item.kind {
            case .messageExcerpt, .note:
                return CherryPickItem(
                    id: item.id,
                    kind: .messageExcerpt(
                        chatId: item.chatId ?? "",
                        chatTitle: item.chatTitle,
                        nodeId: item.nodeId ?? item.id,
                        role: item.role,
                        author: item.speakerLabel,
                        timestampMs: item.timestampMs
                    ),
                    editableText: item.editedText,
                    transcribedText: "",
                    isIncluded: item.isIncluded
                )
            case .codeSnippet:
                return CherryPickItem(
                    id: item.id,
                    kind: .codeSnippet(
                        chatId: item.chatId ?? "",
                        chatTitle: item.chatTitle,
                        nodeId: item.nodeId ?? item.id,
                        language: item.language
                    ),
                    editableText: item.editedText,
                    transcribedText: "",
                    isIncluded: item.isIncluded
                )
            case .vaultAttachment:
                let url = item.fileURL
                let fileSize = url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) } ?? 0
                let att = AttachmentRecord(
                    id: item.attachmentId ?? item.id,
                    chatId: item.chatId ?? "",
                    chatTitle: item.chatTitle,
                    messageNodeId: item.nodeId ?? "",
                    role: item.role,
                    timestampMs: item.timestampMs,
                    zFileId: nil,
                    sourceURL: nil,
                    name: item.attachmentName ?? (url?.lastPathComponent ?? "Attached File"),
                    kind: item.category == .image ? "image" : (item.category == .audio ? "audio" : "file"),
                    mimeType: item.attachmentMime,
                    declaredSize: fileSize,
                    actualSize: fileSize,
                    sha256: item.attachmentSha256,
                    localRelativePath: nil,
                    absoluteOverridePath: url?.path ?? item.localFilePath,
                    onlineState: .unknown,
                    offlineState: url != nil ? .verifiedOnMac : .notDownloaded,
                    extractedText: item.transcribedText.isEmpty ? nil : item.transcribedText,
                    lastError: nil
                )
                return CherryPickItem(
                    id: item.id,
                    kind: .vaultAttachment(att, resolvedURL: url),
                    editableText: item.editedText,
                    transcribedText: item.transcribedText,
                    isIncluded: item.isIncluded
                )
            case .localFile:
                guard let url = item.fileURL else { return nil }
                return CherryPickItem(
                    id: item.id,
                    kind: .localMacFile(url),
                    editableText: item.editedText,
                    transcribedText: item.transcribedText,
                    isIncluded: item.isIncluded
                )
            }
        }
    }

    /// Re-runs a saved clip's search recipe across the latest Vault contents (including incrementally
    /// syncing local `~/.zcode` when ZCode is in the clip's search domain) and returns only matches not already in the clip.
    static func findNewMatches(
        for clip: SavedClip,
        in vault: VaultStore,
        zcodeDataRoot: URL? = ZCodeVaultManager.defaultDataRootURL()
    ) -> [SearchHit] {
        guard let recipe = clip.queryRecipe, !recipe.queries.isEmpty else { return [] }
        let zcodeInDomain = recipe.filter.sourceKinds == nil || recipe.filter.sourceKinds?.contains(.zcode) == true
        let autoIndexZCode = UserDefaults.standard.object(forKey: "autoIndexLocalZCode") as? Bool ?? true
        if let zcodeDataRoot, zcodeInDomain && autoIndexZCode {
            _ = ZCodeVaultManager.syncLocalStoreIfChanged(dataRoot: zcodeDataRoot, into: vault)
        }
        let existingKeys = Set(clip.items.map(\.dedupKey))
        let existingChatIds = Set(clip.items.compactMap(\.chatId).filter { !$0.isEmpty })
        var seenHitIds = Set<String>()
        var fresh: [SearchHit] = []

        for q in recipe.queries {
            let hits = vault.searchHits(query: q, filter: recipe.filter)
            for hit in hits {
                guard seenHitIds.insert(hit.id).inserted else { continue }
                if hit.role == "TITLE" && existingChatIds.contains(hit.chatId) { continue }
                let candidateKey: String = {
                    if let att = hit.matchedAttachment { return "att|\(att.id)" }
                    if hit.isZCodeMetaHit { return "node|\(hit.chatId)|zcode_meta" }
                    if let nid = hit.nodeId, !nid.isEmpty { return "node|\(hit.chatId)|\(nid)" }
                    return "id|\(hit.id)"
                }()
                if !existingKeys.contains(candidateKey) {
                    fresh.append(hit)
                }
            }
        }
        return fresh.sorted { $0.timestampMs > $1.timestampMs }
    }

    static func sortItems(_ items: [ClipItem], by order: ClipSortOrder) -> [ClipItem] {
        var sorted: [ClipItem]
        switch order {
        case .conversationOrder:
            // Preserve first-seen conversation order, ZCode task context first, and strict canonical ascending turnIndex inside each chat
            var chatOrder: [String: Int] = [:]
            for it in items {
                let key = it.chatId ?? it.chatTitle
                if chatOrder[key] == nil { chatOrder[key] = chatOrder.count }
            }
            sorted = items.sorted { a, b in
                let ka = a.chatId ?? a.chatTitle
                let kb = b.chatId ?? b.chatTitle
                if ka != kb {
                    return (chatOrder[ka] ?? 0) < (chatOrder[kb] ?? 0)
                }
                let aIsMeta = (a.kind == .note && a.role == "ZCODE_META")
                let bIsMeta = (b.kind == .note && b.role == "ZCODE_META")
                if aIsMeta != bIsMeta { return aIsMeta }
                if a.turnIndex >= 0 && b.turnIndex >= 0 && a.turnIndex != b.turnIndex {
                    return a.turnIndex < b.turnIndex
                }
                if a.turnIndex == b.turnIndex && a.isAttachment != b.isAttachment {
                    return !a.isAttachment
                }
                if a.timestampMs != b.timestampMs { return a.timestampMs < b.timestampMs }
                return a.position < b.position
            }
        case .manual:
            sorted = items
        case .chronological:
            sorted = items.sorted {
                if $0.timestampMs != $1.timestampMs { return $0.timestampMs < $1.timestampMs }
                if $0.turnIndex != $1.turnIndex { return $0.turnIndex < $1.turnIndex }
                return $0.position < $1.position
            }
        case .reverseChronological:
            sorted = items.sorted {
                if $0.timestampMs != $1.timestampMs { return $0.timestampMs > $1.timestampMs }
                return $0.position < $1.position
            }
        case .byChat:
            sorted = items.sorted {
                if $0.chatTitle != $1.chatTitle { return $0.chatTitle.localizedCaseInsensitiveCompare($1.chatTitle) == .orderedAscending }
                if $0.turnIndex >= 0 && $1.turnIndex >= 0 && $0.turnIndex != $1.turnIndex { return $0.turnIndex < $1.turnIndex }
                return $0.timestampMs < $1.timestampMs
            }
        }
        for i in sorted.indices { sorted[i].position = i }
        return sorted
    }

    /// Returns a clean `SavedClip` containing strictly the items currently checked (`isIncluded == true`),
    /// NOT inside a hidden Chat Conversation or ZCode Project group, and matching the active `ClipItemFilter`.
    static func effectiveSelectedClip(
        from clip: SavedClip,
        itemFilter: ClipItemFilter = .all
    ) -> SavedClip {
        let hiddenChats = Set(clip.hiddenChatKeys)
        let hiddenProjects = Set(clip.hiddenZCodeProjects)

        let selectedItems: [ClipItem] = clip.items.compactMap { item -> ClipItem? in
            guard item.isIncluded else { return nil }
            let chatKey = item.chatId ?? item.chatTitle
            if hiddenChats.contains(chatKey) { return nil }
            if item.sourceKind == .zcode {
                let rawProj = item.projectName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let projKey = rawProj.isEmpty ? "Uncategorized ZCode" : rawProj
                if hiddenProjects.contains(projKey) { return nil }
            }
            switch itemFilter {
            case .userSaidOnly:
                guard item.isUserSaid else { return nil }
            case .filesOnly:
                guard item.isAttachment else { return nil }
            case .all, .includedOnly, .prunedOnly:
                break
            }
            return item
        }.enumerated().map { (idx, item) in
            var copy = item
            copy.position = idx
            return copy
        }

        var clean = clip
        clean.items = selectedItems
        clean.hiddenChatKeys = []
        clean.hiddenZCodeProjects = []
        return clean
    }

    /// Restores full verbatim `originalText` on all non-attachment items that were edited or previously trimmed.
    static func restoreOriginalTexts(_ items: [ClipItem]) -> (items: [ClipItem], restoredCount: Int) {
        var restored = 0
        let updated = items.map { item -> ClipItem in
            var copy = item
            if !copy.isAttachment && !copy.originalText.isEmpty && copy.editedText != copy.originalText {
                copy.editedText = copy.originalText
                restored += 1
            }
            return copy
        }
        return (updated, restored)
    }

    static func estimateSize(items: [ClipItem], includeTranscribedFileText: Bool) -> (characters: Int, pages: Int, tokens: Int) {
        var chars = 0
        for item in items where item.isIncluded {
            chars += item.editedText.count
            if item.isAttachment && includeTranscribedFileText {
                chars += item.transcribedText.count
            }
        }
        let pages = max(1, (chars + 1799) / 1800)
        let tokens = max(1, (chars + 3) / 4)
        return (chars, pages, tokens)
    }

    /// Selects the sharpest auto-search phrase when jumping from a Clip item back to its original chat
    /// so the user's eye lands directly on the exact phrase or attached file without manual hunting.
    static func anchorPhraseForJump(item: ClipItem) -> (phrase: String?, mode: SearchMatchMode) {
        if item.isAttachment {
            if let q = item.sourceQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                return (q, .hybrid)
            }
            if let name = item.attachmentName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return (name, .keywordOnly)
            }
            return (nil, .hybrid)
        }

        let edited = item.editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = item.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceQ = item.sourceQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Priority 1: If the user trimmed the clip down to a specific phrase, highlight that exact phrase!
        if !edited.isEmpty && !original.isEmpty && edited.count + 8 < original.count {
            if let anchor = extractAnchorPhrase(from: edited) {
                return (anchor, .keywordOnly)
            }
        }

        // Priority 2: If this item came from a keyword or semantic search query, auto-search with that query!
        if !sourceQ.isEmpty {
            return (sourceQ, .hybrid)
        }

        // Priority 3: Otherwise extract a clean 6-10 word verbatim anchor phrase from the excerpt!
        if let anchor = extractAnchorPhrase(from: edited.isEmpty ? original : edited) {
            return (anchor, .keywordOnly)
        }
        return (nil, .hybrid)
    }

    static func extractAnchorPhrase(from text: String) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("_(") }
        guard let firstLine = lines.first, !firstLine.isEmpty else { return nil }
        // Strip leading markdown bullets/hashes
        let cleaned = firstLine.replacingOccurrences(of: #"^(?:[#>\-\*\d\.\)]+\s*)+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= 68 { return cleaned }
        let words = cleaned.split(separator: " ")
        let snippet = words.prefix(9).joined(separator: " ")
        return snippet.count >= 6 ? snippet : String(cleaned.prefix(64))
    }
}

// MARK: - In-Chat Keyword & Sentence-Level Semantic Search Engine

enum InChatSearchEngine {
    /// Searches within a single chat's linearized turns in strict canonical `turnIndex` order,
    /// supporting exact keyword/phrase matching, attachment text matching, and sentence-level
    /// on-device semantic matching (`NLTokenizer` + `LocalSemanticEmbedder` + `Accelerate vDSP`).
    static func search(
        in messages: [MessageNode],
        query: String,
        mode: SearchMatchMode = .hybrid,
        speaker: SearchSpeakerFilter = .all
    ) -> [InChatMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !messages.isEmpty else { return [] }

        let queryTokens = trimmed
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        let queryVec: [Float]? = (mode != .keywordOnly) ? LocalSemanticEmbedder.embed(trimmed) : nil

        var results: [InChatMatch] = []

        for (turnIdx, msg) in messages.enumerated() {
            let allowMsg: Bool = {
                switch speaker {
                case .all: return true
                case .userOnly, .userAndFiles: return msg.isUser
                case .assistantOnly: return !msg.isUser
                case .attachmentsOnly: return false
                }
            }()
            let allowFiles: Bool = {
                switch speaker {
                case .all, .userAndFiles, .attachmentsOnly: return true
                case .userOnly, .assistantOnly: return false
                }
            }()

            var matchedTextExactly = false

            // 1. Exact phrase / multi-token keyword search inside message body
            if allowMsg && mode != .semanticOnly && !msg.text.isEmpty {
                if let range = msg.text.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) {
                    let exactSlice = String(msg.text[range])
                    results.append(InChatMatch(
                        id: "\(msg.nodeId)|exact",
                        nodeId: msg.nodeId,
                        turnIndex: turnIdx,
                        kind: .exactPhrase,
                        matchedPhrase: exactSlice,
                        semanticScore: nil,
                        matchedAttachmentId: nil,
                        matchedAttachmentName: nil
                    ))
                    matchedTextExactly = true
                } else if !queryTokens.isEmpty {
                    let lowerBody = msg.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    let matchedToks = queryTokens.filter { lowerBody.contains($0) }
                    if matchedToks.count == queryTokens.count || (queryTokens.count >= 3 && matchedToks.count >= max(2, (queryTokens.count * 2) / 3)) {
                        results.append(InChatMatch(
                            id: "\(msg.nodeId)|exact",
                            nodeId: msg.nodeId,
                            turnIndex: turnIdx,
                            kind: .exactPhrase,
                            matchedPhrase: matchedToks.first ?? trimmed,
                            semanticScore: nil,
                            matchedAttachmentId: nil,
                            matchedAttachmentName: nil
                        ))
                        matchedTextExactly = true
                    }
                }
            }

            // 2. Exact keyword match inside attached file names or transcribed/extracted PDF & photo text
            if allowFiles && mode != .semanticOnly {
                for att in msg.attachments {
                    let haystack = "\(att.name)\n\(att.extractedText ?? "")"
                    let hitExact = haystack.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    let hitTokens: Bool = {
                        guard !hitExact, !queryTokens.isEmpty else { return false }
                        let folded = haystack.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                        return queryTokens.allSatisfy { folded.contains($0) }
                    }()
                    if hitExact || hitTokens {
                        results.append(InChatMatch(
                            id: "\(msg.nodeId)|att|\(att.id)",
                            nodeId: msg.nodeId,
                            turnIndex: turnIdx,
                            kind: .attachmentText,
                            matchedPhrase: trimmed,
                            semanticScore: nil,
                            matchedAttachmentId: att.id,
                            matchedAttachmentName: att.name
                        ))
                    }
                }
            }

            // 3. Sentence-level semantic search inside message body (highlights the exact best sentence!)
            if allowMsg && !matchedTextExactly, let qVec = queryVec,
               msg.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 14 {
                let sentences = splitCandidateSentences(msg.text)
                var bestSentence: String? = nil
                var bestSim: Float = 0

                for sent in sentences.prefix(24) {
                    guard sent.count >= 12, let sVec = LocalSemanticEmbedder.embed(sent) else { continue }
                    let sim = sVec.withUnsafeBufferPointer { LocalSemanticEmbedder.cosineSimilarity(qVec, $0) }
                    if sim > bestSim {
                        bestSim = sim
                        bestSentence = sent
                    }
                }
                // Fallback to whole-turn embedding if sentence split yielded nothing above threshold
                if bestSim < 0.44, let fullVec = LocalSemanticEmbedder.embed(msg.text) {
                    let fullSim = fullVec.withUnsafeBufferPointer { LocalSemanticEmbedder.cosineSimilarity(qVec, $0) }
                    if fullSim >= 0.42 {
                        bestSim = fullSim
                        bestSentence = bestSentence ?? sentences.first ?? String(msg.text.prefix(160))
                    }
                }

                if bestSim >= 0.42, let bestSentence {
                    results.append(InChatMatch(
                        id: "\(msg.nodeId)|sem",
                        nodeId: msg.nodeId,
                        turnIndex: turnIdx,
                        kind: .semanticSentence,
                        matchedPhrase: bestSentence,
                        semanticScore: Double(bestSim),
                        matchedAttachmentId: nil,
                        matchedAttachmentName: nil
                    ))
                }
            }

            // 4. Semantic match inside attached file transcribed text
            if allowFiles, let qVec = queryVec {
                let alreadyMatchedAttIds = Set(results.filter { $0.nodeId == msg.nodeId }.compactMap(\.matchedAttachmentId))
                for att in msg.attachments where !alreadyMatchedAttIds.contains(att.id) {
                    guard let ext = att.extractedText, ext.count >= 14,
                          let aVec = LocalSemanticEmbedder.embed("\(att.name): \(ext)") else { continue }
                    let sim = aVec.withUnsafeBufferPointer { LocalSemanticEmbedder.cosineSimilarity(qVec, $0) }
                    if sim >= 0.42 {
                        results.append(InChatMatch(
                            id: "\(msg.nodeId)|attsem|\(att.id)",
                            nodeId: msg.nodeId,
                            turnIndex: turnIdx,
                            kind: .attachmentText,
                            matchedPhrase: att.name,
                            semanticScore: Double(sim),
                            matchedAttachmentId: att.id,
                            matchedAttachmentName: att.name
                        ))
                    }
                }
            }
        }

        return results
    }

    static func splitCandidateSentences(_ text: String) -> [String] {
        var out: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { out.append(s) }
            return true
        }
        if out.isEmpty {
            out = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return out
    }

    /// Produces a SwiftUI `AttributedString` with warm yellow/amber highlighting on exact keyword/phrase hits
    /// and soft mint/cyan highlighting on semantically matched sentences.
    static func highlightedAttributedString(
        for text: String,
        query: String,
        semanticSentence: String?,
        isFocusedBubble: Bool
    ) -> AttributedString {
        var attr = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Highlight semantic sentence first (soft mint/cyan) so exact tokens can layer cleanly on top
        if let sent = semanticSentence?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sent.isEmpty,
           let strRange = text.range(of: sent, options: [.caseInsensitive, .diacriticInsensitive]),
           let attrRange = Range(strRange, in: attr) {
            attr[attrRange].backgroundColor = Color.mint.opacity(isFocusedBubble ? 0.36 : 0.22)
        }

        guard !trimmed.isEmpty else { return attr }

        let exactBg = isFocusedBubble ? Color.orange.opacity(0.42) : Color.yellow.opacity(0.36)

        // 2. Highlight all verbatim phrase occurrences
        var highlightedAnyExact = false
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex) {
            if let attrRange = Range(range, in: attr) {
                attr[attrRange].backgroundColor = exactBg
                highlightedAnyExact = true
            }
            searchStart = range.upperBound
        }

        // 3. Fallback: highlight individual matching tokens (length >= 3) when query is multi-word
        if !highlightedAnyExact {
            let tokens = trimmed
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 }
            for tok in tokens {
                var start = text.startIndex
                while start < text.endIndex,
                      let range = text.range(of: tok, options: [.caseInsensitive, .diacriticInsensitive], range: start..<text.endIndex) {
                    if let attrRange = Range(range, in: attr) {
                        attr[attrRange].backgroundColor = exactBg
                    }
                    start = range.upperBound
                }
            }
        }

        return attr
    }

    /// Converts in-chat search matches directly into `SearchHit`s so users can click "Save Matches as Clip…" from inside any chat.
    static func buildSearchHits(
        from matches: [InChatMatch],
        in session: ChatSessionSummary,
        messages: [MessageNode]
    ) -> [SearchHit] {
        let byNodeId = Dictionary(uniqueKeysWithValues: messages.map { ($0.nodeId, $0) })
        var out: [SearchHit] = []
        var seen = Set<String>()
        for m in matches {
            guard let node = byNodeId[m.nodeId] else { continue }
            if let attId = m.matchedAttachmentId,
               let att = node.attachments.first(where: { $0.id == attId }) {
                let key = "\(session.id)|\(node.nodeId)|attachment|\(att.name)"
                guard seen.insert(key).inserted else { continue }
                out.append(SearchHit(
                    id: key,
                    chatId: session.id,
                    chatTitle: session.title,
                    nodeId: node.nodeId,
                    role: "ATTACHMENT",
                    speakerLabel: att.name,
                    timestampMs: att.timestampMs > 0 ? att.timestampMs : node.timestampMs,
                    snippet: String((att.extractedText ?? att.name).prefix(200)),
                    fullText: att.extractedText ?? att.name,
                    matchSource: .attachmentText,
                    score: m.semanticScore ?? 1.0,
                    matchedAttachment: att,
                    turnAttachments: [att]
                ))
            } else {
                let key = "\(session.id)|\(node.nodeId)|message"
                guard seen.insert(key).inserted else { continue }
                out.append(SearchHit(
                    id: key,
                    chatId: session.id,
                    chatTitle: session.title,
                    nodeId: node.nodeId,
                    role: node.role,
                    speakerLabel: node.isUser ? "You" : (node.modelOrProvider.isEmpty ? "AI" : node.modelOrProvider),
                    timestampMs: node.timestampMs,
                    snippet: String(m.matchedPhrase.prefix(200)),
                    fullText: node.text,
                    matchSource: m.kind == .semanticSentence ? .semanticMeaning : .keywordMessage,
                    score: m.semanticScore ?? 1.0,
                    matchedAttachment: nil,
                    turnAttachments: node.attachments
                ))
            }
        }
        return out
    }
}

// MARK: - Universal Clip Query Formatter, External Web Launcher & Portable Bundle Exporter

enum ClipQueryFormatter {
    /// Produces canonically ordered, conversation-grouped, gap-marked context for ANY local or online LLM,
    /// keeping attached photos/PDFs and transcribed text anchored directly beneath their owning turns.
    static func assembleForProvider(
        items: [ClipItem],
        vault: VaultStore,
        scrubPrivacy: Bool = false,
        includeTranscribedFileText: Bool = true,
        showChatTitles: Bool = true,
        showZCodeProjectNames: Bool = true
    ) -> (
        contextMarkdown: String,
        preparedFiles: [PreparedMultimodalAttachment],
        attachmentRecords: [AttachmentRecord],
        sourceRefs: [ContextSourceRef]
    ) {
        let orderedAll = ClipBuilder.sortItems(items, by: .conversationOrder)
        let includedOrdered = orderedAll.filter(\.isIncluded)
        let basket = ClipBuilder.cherryPickItems(from: includedOrdered, vault: vault)
        let base = CherryPickAssembler.assemble(
            items: basket,
            vault: vault,
            scrubPrivacy: scrubPrivacy,
            includeTranscribedFileText: includeTranscribedFileText
        )

        // If items carry canonical turnIndex / pruned chatter metadata (or title-hiding flags), render conversation-grouped
        // markdown with explicit gap markers so downstream LLMs preserve exact causal context!
        let hasCanonicalTurns = orderedAll.contains { $0.turnIndex >= 0 }
        guard hasCanonicalTurns || !showChatTitles || !showZCodeProjectNames else { return base }

        let syntheticClip = SavedClip(
            id: "assemble",
            title: "Conversation Context",
            createdAtMs: 0,
            updatedAtMs: 0,
            items: orderedAll,
            showChatTitles: showChatTitles,
            showZCodeProjectNames: showZCodeProjectNames
        )
        let structuredMD = formatExportText(
            clip: syntheticClip,
            format: .promptMarkdown,
            customPrompt: "",
            scrubPrivacy: scrubPrivacy,
            onlyUserSaid: false,
            includeTranscribedFileText: includeTranscribedFileText
        )
        return (structuredMD, base.preparedFiles, base.attachmentRecords, base.sourceRefs)
    }

    static func formatExportText(
        clip: SavedClip,
        format: ClipExportFormat,
        customPrompt: String = "",
        scrubPrivacy: Bool = false,
        onlyUserSaid: Bool = false,
        includeTranscribedFileText: Bool = true
    ) -> String {
        func maybeScrub(_ s: String) -> String {
            scrubPrivacy ? ClipPrivacyScrubber.scrub(s) : s
        }

        func filterZCodeMetaLines(_ raw: String) -> String {
            guard !clip.showChatTitles || !clip.showZCodeProjectNames else { return raw }
            return raw
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in
                    if !clip.showZCodeProjectNames && line.hasPrefix("ZCode Project: ") { return false }
                    if !clip.showChatTitles && line.hasPrefix("Task: ") { return false }
                    return true
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let orderedAll = ClipBuilder.sortItems(clip.items, by: .conversationOrder)
        let activeItems = orderedAll.filter { item in
            guard item.isIncluded else { return false }
            if onlyUserSaid {
                return item.isUserSaid || item.isAttachment || (item.kind == .note && item.role == "ZCODE_META")
            }
            return true
        }
        let prompt = maybeScrub((customPrompt.isEmpty ? clip.defaultPrompt : customPrompt).trimmingCharacters(in: .whitespacesAndNewlines))

        switch format {
        case .promptMarkdown:
            var md = "# Saved Clip: \(maybeScrub(clip.title))\n"
            if !clip.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                md += "_\(maybeScrub(clip.notes))_\n"
            }
            md += "\n"

            // Preserve conversation grouping + exact turn order + explicit gap markers for pruned turns
            var chatOrder: [String] = []
            var totalTurnsByChat: [String: Int] = [:]
            for it in orderedAll {
                let key = it.chatId ?? it.chatTitle
                if !chatOrder.contains(key) { chatOrder.append(key) }
                if !it.isAttachment && !(it.kind == .note && it.role == "ZCODE_META") {
                    totalTurnsByChat[key, default: 0] += 1
                }
            }

            var sIdx = 0
            var fIdx = 0
            var convNum = 0

            for chatKey in chatOrder {
                let chatActive = activeItems.filter { ($0.chatId ?? $0.chatTitle) == chatKey }
                guard !chatActive.isEmpty else { continue }
                convNum += 1
                let title = maybeScrub(chatActive.first?.chatTitle ?? "Conversation")
                let totalTurns = totalTurnsByChat[chatKey] ?? chatActive.filter { !$0.isAttachment && !($0.kind == .note && $0.role == "ZCODE_META") }.count
                let keptTurns = chatActive.filter { !$0.isAttachment && !($0.kind == .note && $0.role == "ZCODE_META") }.count
                let firstTs = chatActive.compactMap { $0.timestampMs > 0 ? $0.timestampMs : nil }.min()
                let dateNote = firstTs.map {
                    " (" + Date(timeIntervalSince1970: Double($0) / 1000.0).formatted(date: .abbreviated, time: .omitted) + ")"
                } ?? ""
                let isZCode = chatActive.contains { $0.sourceKind == .zcode }
                let zcodeProj = clip.showZCodeProjectNames ? chatActive.compactMap(\.projectName).first { !$0.isEmpty } : nil
                let headerPrefix = isZCode
                    ? (zcodeProj.map { "ZCode Task \(convNum) [\($0)]" } ?? "ZCode Task \(convNum)")
                    : "Conversation \(convNum)"
                let titleSegment = clip.showChatTitles ? ": \"\(title)\"" : ""
                md += "## \(headerPrefix)\(titleSegment)\(dateNote) — \(keptTurns) of \(max(totalTurns, keptTurns)) turns kept\n\n"

                var lastRenderedTurnIdx: Int? = nil
                let allChatTurnIndices = Set(orderedAll.filter { ($0.chatId ?? $0.chatTitle) == chatKey && !$0.isAttachment && $0.turnIndex >= 0 }.map(\.turnIndex))

                for item in chatActive {
                    // Emit explicit gap marker if pruned turns sit before this turn in the conversation
                    if !item.isAttachment, item.turnIndex >= 0 {
                        if let prevTurn = lastRenderedTurnIdx {
                            if item.turnIndex > prevTurn + 1 {
                                let gapStart = prevTurn + 2 // 1-based for humans/LLMs
                                let gapEnd = item.turnIndex // 1-based
                                let omittedCount = item.turnIndex - prevTurn - 1
                                md += "_(… \(omittedCount) pruned turn\(omittedCount == 1 ? "" : "s") omitted: turns \(gapStart)–\(gapEnd) …)_\n\n"
                            }
                        } else if item.turnIndex > 0 && allChatTurnIndices.contains(where: { $0 < item.turnIndex }) {
                            md += "_(… \(item.turnIndex) earlier pruned turn\(item.turnIndex == 1 ? "" : "s") omitted: turns 1–\(item.turnIndex) …)_\n\n"
                        }
                        lastRenderedTurnIdx = item.turnIndex
                    }

                    if item.isAttachment {
                        fIdx += 1
                        let name = item.attachmentName ?? "Attached File"
                        let note = maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines))
                        let transcript = maybeScrub(item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines))
                        let turnSuffix = item.turnIndex >= 0 ? " *(attached at Turn \(item.turnIndex + 1))*" : ""
                        md += "### [F\(fIdx)] Attached \(item.category.rawValue): `\(name)`\(turnSuffix)\n"
                        if !note.isEmpty { md += "Note: \(note)\n" }
                        if includeTranscribedFileText && !transcript.isEmpty {
                            md += "\n**Transcribed text from `\(name)`:**\n"
                            md += "```text\n\(transcript)\n```\n"
                        }
                        md += "\n"
                    } else if item.kind == .codeSnippet {
                        sIdx += 1
                        let codeTitleSuffix = clip.showChatTitles ? " — \(title)" : ""
                        md += "### [S\(sIdx)] Code (\(item.language.isEmpty ? "code" : item.language))\(codeTitleSuffix)\n"
                        md += "```\(item.language)\n\(maybeScrub(item.editedText))\n```\n\n"
                    } else {
                        sIdx += 1
                        let who = item.role.uppercased().contains("USER") ? "You" : item.speakerLabel
                        let turnTag = item.turnIndex >= 0 ? "Turn \(item.turnIndex + 1) · " : ""
                        let hitTag = item.isDirectHit ? " ★" : ""
                        let dateStr = item.timestampMs > 0
                            ? " · " + Date(timeIntervalSince1970: Double(item.timestampMs) / 1000.0).formatted(date: .abbreviated, time: .omitted)
                            : ""
                        let bodyText = (item.kind == .note && item.role == "ZCODE_META")
                            ? filterZCodeMetaLines(item.editedText)
                            : item.editedText
                        md += "### [S\(sIdx)] \(turnTag)\(who)\(hitTag)\(dateStr)\n"
                        md += "\(maybeScrub(bodyText.trimmingCharacters(in: .whitespacesAndNewlines)))\n\n"
                    }
                }

                // Trailing omitted turns note if conversation ended with pruned chatter
                if let lastTurn = lastRenderedTurnIdx,
                   let maxTurn = allChatTurnIndices.max(),
                   maxTurn > lastTurn {
                    let trailingCount = maxTurn - lastTurn
                    md += "_(… \(trailingCount) trailing pruned turn\(trailingCount == 1 ? "" : "s") omitted: turns \(lastTurn + 2)–\(maxTurn + 1) …)_\n\n"
                }
            }

            if !prompt.isEmpty {
                md += "---\n\n### Question / Instruction\n\(prompt)\n"
            }
            return md.trimmingCharacters(in: .whitespacesAndNewlines)

        case .myWordsAndFileText:
            var lines: [String] = []
            if !prompt.isEmpty {
                lines.append(prompt)
                lines.append("")
            }
            lines.append("Context from my saved notes & files (\(maybeScrub(clip.title))):")
            var currentChatKey = ""
            var plainConvNum = 0
            for item in activeItems {
                let cKey = item.chatId ?? item.chatTitle
                if cKey != currentChatKey && !item.chatTitle.isEmpty {
                    currentChatKey = cKey
                    plainConvNum += 1
                    lines.append("")
                    let proj = clip.showZCodeProjectNames
                        ? (item.projectName.flatMap { $0.isEmpty ? nil : " [\($0)]" } ?? "")
                        : ""
                    if clip.showChatTitles {
                        if item.sourceKind == .zcode {
                            lines.append("=== ZCode\(proj): \(maybeScrub(item.chatTitle)) ===")
                        } else {
                            lines.append("=== \(maybeScrub(item.chatTitle)) ===")
                        }
                    } else {
                        lines.append("=== \(item.sourceKind == .zcode ? "ZCode Task" : "Conversation") \(plainConvNum)\(proj) ===")
                    }
                }
                if item.isAttachment {
                    let name = item.attachmentName ?? "Attached File"
                    let note = maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let transcript = maybeScrub(item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    lines.append("[Attached \(item.category.rawValue): \(name)]" + (note.isEmpty ? "" : " — \(note)"))
                    if includeTranscribedFileText && !transcript.isEmpty {
                        lines.append(transcript)
                    }
                } else {
                    let rawBody = (item.kind == .note && item.role == "ZCODE_META")
                        ? filterZCodeMetaLines(item.editedText)
                        : item.editedText
                    let body = maybeScrub(rawBody.trimmingCharacters(in: .whitespacesAndNewlines))
                    if !body.isEmpty {
                        let turnPrefix = item.turnIndex >= 0 ? "[Turn \(item.turnIndex + 1)] " : ""
                        lines.append("- \(turnPrefix)\(body)")
                    }
                }
            }
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        case .structuredJSON:
            let itemDicts: [[String: Any]] = activeItems.map { item in
                let rawBody = (item.kind == .note && item.role == "ZCODE_META")
                    ? filterZCodeMetaLines(item.editedText)
                    : item.editedText
                var d: [String: Any] = [
                    "id": item.id,
                    "kind": item.kind.rawValue,
                    "role": item.role,
                    "speaker": item.speakerLabel,
                    "timestamp_ms": item.timestampMs,
                    "turn_index": item.turnIndex,
                    "is_direct_hit": item.isDirectHit,
                    "topic_segment_id": item.topicSegmentId,
                    "text": maybeScrub(rawBody),
                    "is_included": item.isIncluded
                ]
                if clip.showChatTitles { d["chat_title"] = maybeScrub(item.chatTitle) }
                if let q = item.sourceQuery { d["source_query"] = q }
                if let pr = item.pruneReason { d["prune_reason"] = pr }
                if let sk = item.sourceKind { d["source_kind"] = sk.rawValue }
                if clip.showZCodeProjectNames, let pn = item.projectName, !pn.isEmpty { d["project_name"] = pn }
                if let name = item.attachmentName { d["attachment_name"] = name }
                if let mime = item.attachmentMime { d["attachment_mime"] = mime }
                if let sha = item.attachmentSha256 { d["attachment_sha256"] = sha }
                if includeTranscribedFileText && !item.transcribedText.isEmpty {
                    d["transcribed_text"] = maybeScrub(item.transcribedText)
                }
                if let path = item.localFilePath, !scrubPrivacy {
                    d["local_file_path"] = path
                }
                return d
            }
            var root: [String: Any] = [
                "schema": "vault-clip/1",
                "id": clip.id,
                "title": maybeScrub(clip.title),
                "notes": maybeScrub(clip.notes),
                "mode": clip.mode.rawValue,
                "prompt": prompt,
                "exported_at_ms": Int64(Date().timeIntervalSince1970 * 1000),
                "items": itemDicts
            ]
            if let recipe = clip.queryRecipe {
                var recDict: [String: Any] = [
                    "queries": recipe.queries,
                    "speaker": recipe.filter.speaker.rawValue,
                    "match_mode": recipe.filter.mode.rawValue,
                    "include_user_attachments": recipe.includeUserAttachments,
                    "capture_scope": recipe.captureScope.rawValue,
                    "prune_preset": recipe.prunePreset.rawValue
                ]
                if let kinds = recipe.filter.sourceKinds {
                    recDict["source_kinds"] = kinds.map(\.rawValue)
                }
                if let pids = recipe.filter.projectIds {
                    recDict["project_ids"] = pids
                }
                root["query_recipe"] = recDict
            }
            if let data = try? SafeJSON.encode(root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return "{}"
        }
    }

    /// Exports a portable Clip folder containing Markdown, Plain Text, `.vaultclip.json`, and copies of all attached photos/PDFs.
    @discardableResult
    static func exportPortableBundle(
        clip: SavedClip,
        toDirectory parentDir: URL,
        vault: VaultStore,
        customPrompt: String = "",
        scrubPrivacy: Bool = false,
        includeTranscribedFileText: Bool = true
    ) throws -> URL {
        let safeTitle = clip.title
            .unicodeScalars
            .map { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_")).contains($0) ? Character($0) : "_" }
        let folderName = {
            let s = String(safeTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? "Saved Clip" : String(s.prefix(70))
        }()
        let bundleDir = parentDir.appendingPathComponent(folderName, isDirectory: true)
        let filesDir = bundleDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        // Copy attached files (photos, PDFs, etc.) into `files/` and build a copy of clip with relative paths for JSON
        var exportedClip = clip
        var copiedNames = Set<String>()
        for idx in exportedClip.items.indices {
            guard exportedClip.items[idx].isAttachment, exportedClip.items[idx].isIncluded,
                  let srcURL = exportedClip.items[idx].fileURL else { continue }
            var destName = exportedClip.items[idx].attachmentName ?? srcURL.lastPathComponent
            if !copiedNames.insert(destName).inserted {
                let stem = URL(fileURLWithPath: destName).deletingPathExtension().lastPathComponent
                let ext = URL(fileURLWithPath: destName).pathExtension
                destName = ext.isEmpty ? "\(stem)_\(idx + 1)" : "\(stem)_\(idx + 1).\(ext)"
            }
            let destURL = filesDir.appendingPathComponent(destName)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try? FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: srcURL, to: destURL)
            exportedClip.items[idx].localFilePath = "files/\(destName)"
        }

        let md = formatExportText(clip: exportedClip, format: .promptMarkdown, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy, includeTranscribedFileText: includeTranscribedFileText)
        let plain = formatExportText(clip: exportedClip, format: .myWordsAndFileText, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy, includeTranscribedFileText: includeTranscribedFileText)
        let json = formatExportText(clip: exportedClip, format: .structuredJSON, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy, includeTranscribedFileText: includeTranscribedFileText)

        try Data(md.utf8).write(to: bundleDir.appendingPathComponent("clip-query.md"))
        try Data(plain.utf8).write(to: bundleDir.appendingPathComponent("my-words-and-file-text.txt"))
        try Data(json.utf8).write(to: bundleDir.appendingPathComponent("clip.vaultclip.json"))
        return bundleDir
    }

    @MainActor
    static func copyAndOpenWebService(
        destination: ExternalWebDestination,
        customURLString: String? = nil,
        payload: String
    ) -> String {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)

        let rawURL = (destination == .custom ? (customURLString ?? "") : destination.defaultURLString)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            NSWorkspace.shared.open(url)
            return "Copied Clip query to clipboard and opened \(url.host ?? rawURL). Press ⌘V to paste!"
        }
        return "Copied Clip query to clipboard (press ⌘V in any online or local AI service)."
    }
}

// MARK: - Middle Column Search Hits View (Filter "What I Said" + Attached Photos/PDFs & Save as Clip)

struct SearchHitsColumnView: View {
    @Bindable var state: WorkspaceAppState
    @ViewState private var expandedContextHitId: String? = nil
    @ViewState private var expandedRowIds: Set<String> = []
    @ViewState private var statusToast: String? = nil

    private var selectedHits: [SearchHit] {
        state.searchHits.filter { state.selectedSearchHitIds.contains($0.id) }
    }

    private var effectiveTargetHits: [SearchHit] {
        selectedHits.isEmpty ? state.searchHits : selectedHits
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Search Domain, Speaker & Match Mode Filter Bar
            VStack(alignment: .leading, spacing: 6) {
                // Search Domain Filter Row (All Vault | Z.ai | Gemini | ZCode | Project picker | Sync ZCode)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        domainChip(title: "All Vault", icon: "tray.full", isSelected: state.searchFilter.sourceKinds == nil && state.searchFilter.projectIds == nil) {
                            state.searchFilter.sourceKinds = nil
                            state.searchFilter.projectIds = nil
                            state.performHybridSearch(immediate: true)
                        }
                        domainChip(title: "Z.ai", icon: "bubble.left.and.bubble.right", isSelected: state.searchFilter.sourceKinds == [.zai]) {
                            state.searchFilter.sourceKinds = [.zai]
                            state.searchFilter.projectIds = nil
                            state.performHybridSearch(immediate: true)
                        }
                        domainChip(title: "Gemini", icon: "sparkles", isSelected: state.searchFilter.sourceKinds == [.gemini]) {
                            state.searchFilter.sourceKinds = [.gemini]
                            state.searchFilter.projectIds = nil
                            state.performHybridSearch(immediate: true)
                        }
                        domainChip(title: "ZCode", icon: "hammer", isSelected: state.searchFilter.sourceKinds == [.zcode] && state.searchFilter.projectIds == nil, tint: .teal) {
                            state.searchFilter.sourceKinds = [.zcode]
                            state.searchFilter.projectIds = nil
                            state.performHybridSearch(immediate: true)
                        }

                        if !state.zcodeProjects.isEmpty && (state.searchFilter.sourceKinds == nil || state.searchFilter.sourceKinds?.contains(.zcode) == true) {
                            let activeProjName = state.searchFilter.projectIds?.first.flatMap { pid in
                                state.zcodeProjects.first(where: { $0.projectId == pid })?.name
                            }
                            Menu {
                                Button {
                                    state.searchFilter.projectIds = nil
                                    state.performHybridSearch(immediate: true)
                                } label: {
                                    HStack {
                                        Text("All ZCode Projects")
                                        if state.searchFilter.projectIds == nil { Image(systemName: "checkmark") }
                                    }
                                }
                                Divider()
                                ForEach(state.zcodeProjects) { proj in
                                    Button {
                                        state.searchFilter.sourceKinds = [.zcode]
                                        state.searchFilter.projectIds = [proj.projectId]
                                        state.performHybridSearch(immediate: true)
                                    } label: {
                                        HStack {
                                            Text("\(proj.name) (\(proj.taskCount))")
                                            if state.searchFilter.projectIds == [proj.projectId] { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "folder.badge.gearshape")
                                    Text(activeProjName ?? "Project")
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 8))
                                }
                                .font(.caption2.weight(activeProjName != nil ? .semibold : .regular))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(activeProjName != nil ? Color.teal.opacity(0.20) : Color.secondary.opacity(0.1))
                                .foregroundStyle(activeProjName != nil ? .teal : .primary)
                                .clipShape(Capsule())
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }

                        if state.zcodeHasUnindexedChanges {
                            Button {
                                state.syncLocalZCodeForSearch(force: true)
                            } label: {
                                Label("Sync ZCode", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.teal.opacity(0.18))
                                    .foregroundStyle(.teal)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Local ~/.zcode has newer tasks or files — click to index them into Search now")
                        }
                    }
                    .padding(.horizontal, 10)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(SearchSpeakerFilter.allCases) { sp in
                            let isSelected = state.searchFilter.speaker == sp
                            Button {
                                state.searchFilter.speaker = sp
                                state.performHybridSearch(immediate: true)
                            } label: {
                                Label(sp.rawValue, systemImage: sp.systemImage)
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1))
                                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                }

                HStack(spacing: 6) {
                    Picker("View", selection: $state.searchResultsShowFoundItems) {
                        Text("Found Items (\(state.searchHits.count))").tag(true)
                        Text("Chats (\(state.displayedSessions.count))").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)

                    Button {
                        state.requestFitMainColumns(.middle)
                    } label: {
                        Image(systemName: "arrow.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Auto-fit search column width to longest title (or double-click the vertical divider)")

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

                    Menu {
                        Section("Display") {
                            Button {
                                state.isSearchListExpanded.toggle()
                            } label: {
                                HStack {
                                    Text("Expand Search List Column")
                                    if state.isSearchListExpanded { Image(systemName: "checkmark") }
                                }
                            }
                            Button {
                                state.showFullTitlesInSearchList.toggle()
                            } label: {
                                HStack {
                                    Text("Wrap Full Titles (No Clipping)")
                                    if state.showFullTitlesInSearchList { Image(systemName: "checkmark") }
                                }
                            }
                            Button {
                                state.activeSheet = .expandedSearchResults
                            } label: {
                                Label("Open Full-Width Search Sheet…", systemImage: "arrow.up.left.and.arrow.down.right")
                            }
                        }
                        Divider()
                        Section("Match Mode") {
                            ForEach(SearchMatchMode.allCases) { mode in
                                Button {
                                    state.searchFilter.mode = mode
                                    state.performHybridSearch(immediate: true)
                                } label: {
                                    HStack {
                                        Text(mode.rawValue)
                                        if state.searchFilter.mode == mode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Search display & match mode: \(state.searchFilter.mode.rawValue)")
                }
                .padding(.horizontal, 10)
            }
            .padding(.vertical, 7)

            Divider()

            if state.searchHits.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Items", systemImage: "magnifyingglass")
                } description: {
                    Text("Try switching speaker filter (e.g. All or My Words + Files) or searching by topic or words inside a photo/PDF.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Quick Selection Row
                HStack(spacing: 8) {
                    Button(state.selectedSearchHitIds.count == state.searchHits.count ? "Clear Selection" : "Select All (\(state.searchHits.count))") {
                        if state.selectedSearchHitIds.count == state.searchHits.count {
                            state.selectedSearchHitIds.removeAll()
                        } else {
                            state.selectedSearchHitIds = Set(state.searchHits.map(\.id))
                        }
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)

                    Spacer()

                    Toggle("Include attached files", isOn: $state.includeTurnAttachmentsOnClip)
                        .toggleStyle(.checkbox)
                        .font(.caption2)
                        .help("Automatically save photos, PDFs & files attached to selected messages along with their transcribed text.")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.3))

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(state.searchHits) { hit in
                            searchHitRow(hit)
                        }
                    }
                    .padding(8)
                }

                Divider()

                // Sticky Clip Action Bar
                VStack(alignment: .leading, spacing: 6) {
                    if let toast = statusToast {
                        Text(toast)
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }

                    HStack(spacing: 6) {
                        let countLabel = selectedHits.isEmpty ? "All \(state.searchHits.count)" : "\(selectedHits.count) Selected"
                        Button {
                            state.activeSheet = .saveClipFromHits(effectiveTargetHits, state.searchQuery, state.searchFilter)
                        } label: {
                            Label("Save \(countLabel) as Clip…", systemImage: "bookmark.fill")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if !state.savedClips.isEmpty {
                            Menu {
                                ForEach(state.savedClips) { clip in
                                    Button("Add to \"\(clip.title)\"") {
                                        let added = state.appendSearchHitsToClip(
                                            effectiveTargetHits,
                                            clipId: clip.id,
                                            includeTurnAttachments: state.includeTurnAttachmentsOnClip
                                        )
                                        statusToast = added > 0
                                            ? "Added \(added) new item(s) to \"\(clip.title)\"."
                                            : "All selected items are already in \"\(clip.title)\"."
                                    }
                                }
                            } label: {
                                Label("Add to Clip", systemImage: "plus.circle")
                                    .font(.caption)
                            }
                            .menuStyle(.borderedButton)
                            .controlSize(.small)
                        }

                        Button {
                            state.addSearchHitsToBasket(effectiveTargetHits, includeTurnAttachments: state.includeTurnAttachmentsOnClip)
                            statusToast = "Added to Cherry-Pick Basket (\(state.cherryPickBasket.count) total)."
                        } label: {
                            Image(systemName: "tray.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Add selected items & attached files to Cherry-Pick Basket")
                    }
                }
                .padding(8)
                .background(.regularMaterial)
            }
        }
    }

    @ViewBuilder
    private func domainChip(title: String, icon: String, isSelected: Bool, tint: Color = .accentColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption2.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(isSelected ? tint.opacity(0.20) : Color.secondary.opacity(0.08))
                .foregroundStyle(isSelected ? tint : .secondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func searchHitRow(_ hit: SearchHit) -> some View {
        let isChecked = state.selectedSearchHitIds.contains(hit.id)
        let isPeeking = expandedContextHitId == hit.id
        let isIndividuallyExpanded = expandedRowIds.contains(hit.id)
        let showFull = state.isSearchListExpanded || state.showFullTitlesInSearchList || isIndividuallyExpanded
        let matchedClips = state.clipsContaining(hit: hit)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 7) {
                Button {
                    if isChecked {
                        state.selectedSearchHitIds.remove(hit.id)
                    } else {
                        state.selectedSearchHitIds.insert(hit.id)
                    }
                } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isChecked ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        let speakerChipText = hit.isAttachmentHit
                            ? "File"
                            : (hit.isZCodeMetaHit ? "Project / Checklist" : (hit.isUserMessage ? "You" : hit.speakerLabel))
                        let speakerTint: Color = hit.isAttachmentHit
                            ? .orange
                            : (hit.isZCodeMetaHit ? .teal : (hit.isUserMessage ? .accentColor : .secondary))
                        Text(speakerChipText)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(speakerTint.opacity(0.18))
                            .foregroundStyle(speakerTint)
                            .clipShape(Capsule())

                        if let badge = hit.domainBadgeLabel, (hit.sourceKind == .zcode || hit.sourceKind == .gemini || state.searchFilter.sourceKinds == nil) {
                            let domainTint: Color = hit.sourceKind == .zcode ? .teal : (hit.sourceKind == .gemini ? .blue : .secondary)
                            Text(badge)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(domainTint.opacity(0.13))
                                .foregroundStyle(domainTint)
                                .clipShape(Capsule())
                                .lineLimit(showFull ? nil : 1)
                        }

                        Text(hit.matchSource.rawValue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer()

                        if let dt = hit.date {
                            Text(dt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Text(hit.chatTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(showFull ? nil : 1)
                        .fixedSize(horizontal: false, vertical: showFull)
                        .help(hit.chatTitle)

                    // Saved Clip membership pills ("Clipped in: <Clip Title>")
                    if !matchedClips.isEmpty {
                        if showFull {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(matchedClips) { clip in
                                    Button {
                                        state.selectSavedClip(clip.id)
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
                                        .background(Color.purple.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.purple)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Open Saved Clip \"\(clip.title)\"")
                                }
                            }
                        } else if let firstClip = matchedClips.first {
                            HStack(spacing: 4) {
                                Button {
                                    state.selectSavedClip(firstClip.id)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "bookmark.fill")
                                            .font(.system(size: 9))
                                        Text(firstClip.title)
                                            .lineLimit(1)
                                    }
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.purple.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.purple)
                                }
                                .buttonStyle(.plain)
                                .help("Open Saved Clip \"\(firstClip.title)\"")

                                if matchedClips.count > 1 {
                                    Button("+\(matchedClips.count - 1) clip\(matchedClips.count - 1 == 1 ? "" : "s")") {
                                        expandedRowIds.insert(hit.id)
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.purple)
                                }
                            }
                        }
                    }

                    Text(hit.snippet)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(showFull ? 6 : 3)
                        .fixedSize(horizontal: false, vertical: showFull)

                    // Show attached files (photos / PDFs / docs) & whether text is transcribed
                    if !hit.turnAttachments.isEmpty {
                        if showFull {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(hit.turnAttachments) { att in
                                    let hasText = !(att.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                                    HStack(spacing: 4) {
                                        Image(systemName: att.category == .image ? "photo" : "doc.richtext")
                                        Text(att.name)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if hasText {
                                            Image(systemName: "text.viewfinder")
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.1))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                            }
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 4) {
                                    ForEach(hit.turnAttachments) { att in
                                        let hasText = !(att.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                                        HStack(spacing: 3) {
                                            Image(systemName: att.category == .image ? "photo" : "doc.richtext")
                                            Text(att.name)
                                                .lineLimit(1)
                                            if hasText {
                                                Image(systemName: "text.viewfinder")
                                                    .foregroundStyle(.green)
                                            }
                                        }
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.1))
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                    }
                                }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button("Open in Chat") {
                            state.jumpToChat(
                                chatId: hit.chatId,
                                nodeId: hit.nodeId,
                                autoSearchPhrase: state.searchQuery,
                                matchMode: state.searchFilter.mode,
                                highlightAttachmentId: hit.matchedAttachment?.id,
                                originLabel: "Search Result"
                            )
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)

                        if !(state.isSearchListExpanded || state.showFullTitlesInSearchList) {
                            Button(isIndividuallyExpanded ? "Less" : "Full Title") {
                                if isIndividuallyExpanded {
                                    expandedRowIds.remove(hit.id)
                                } else {
                                    expandedRowIds.insert(hit.id)
                                }
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        }

                        if hit.isUserMessage, let nid = hit.nodeId {
                            Button(isPeeking ? "Hide Context" : "Peek Context") {
                                expandedContextHitId = isPeeking ? nil : hit.id
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .onAppear { _ = nid }
                        }
                    }
                }
            }

            if isPeeking, let nid = hit.nodeId {
                let ctx = state.vault.fetchTurnContext(chatId: hit.chatId, nodeId: nid)
                VStack(alignment: .leading, spacing: 4) {
                    if let prev = ctx.parent {
                        Text("Before (\(prev.isUser ? "You" : prev.modelOrProvider)): \(prev.text.replacingOccurrences(of: "\n", with: " ").prefix(160))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let next = ctx.firstReply {
                        Text("Reply (\(next.isUser ? "You" : next.modelOrProvider)): \(next.text.replacingOccurrences(of: "\n", with: " ").prefix(180))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(6)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(8)
        .background(isChecked ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isChecked ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.15), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Full-Width Expanded Search Results Sheet (Full Unclipped Titles + Saved Clip Badges)

struct ExpandedSearchResultsSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var statusToast: String? = nil

    private var selectedHits: [SearchHit] {
        state.searchHits.filter { state.selectedSearchHitIds.contains($0.id) }
    }

    private var effectiveTargetHits: [SearchHit] {
        selectedHits.isEmpty ? state.searchHits : selectedHits
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with live search bar & domain/speaker filters
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Label("Expanded Search Results", systemImage: "magnifyingglass.circle.fill")
                        .font(.title3.bold())
                    Text("\(state.searchHits.count) item\(state.searchHits.count == 1 ? "" : "s") across \(state.displayedSessions.count) chat\(state.displayedSessions.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }

                HStack(spacing: 8) {
                    TextField("Search keywords, meaning, ZCode projects, or text inside photos/PDFs…", text: $state.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: state.searchQuery) { _, _ in
                            state.performHybridSearch()
                        }

                    Picker("Match", selection: $state.searchFilter.mode) {
                        ForEach(SearchMatchMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .onChange(of: state.searchFilter.mode) { _, _ in
                        state.performHybridSearch(immediate: true)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        let isAll = state.searchFilter.sourceKinds == nil && state.searchFilter.projectIds == nil
                        Button {
                            state.searchFilter.sourceKinds = nil
                            state.searchFilter.projectIds = nil
                            state.performHybridSearch(immediate: true)
                        } label: {
                            Label("All Vault", systemImage: "tray.full")
                                .font(.caption2.weight(isAll ? .semibold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(isAll ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08), in: Capsule())
                                .foregroundStyle(isAll ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)

                        ForEach([(SessionSourceKind.zai, "Z.ai", "bubble.left.and.bubble.right", Color.accentColor),
                                 (SessionSourceKind.gemini, "Gemini", "sparkles", Color.blue),
                                 (SessionSourceKind.zcode, "ZCode", "hammer", Color.teal)], id: \.1) { kind, label, icon, tint in
                            let sel = state.searchFilter.sourceKinds == [kind] && state.searchFilter.projectIds == nil
                            Button {
                                state.searchFilter.sourceKinds = [kind]
                                state.searchFilter.projectIds = nil
                                state.performHybridSearch(immediate: true)
                            } label: {
                                Label(label, systemImage: icon)
                                    .font(.caption2.weight(sel ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(sel ? tint.opacity(0.18) : Color.secondary.opacity(0.08), in: Capsule())
                                    .foregroundStyle(sel ? tint : .secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        if !state.zcodeProjects.isEmpty {
                            let activeProjName = state.searchFilter.projectIds?.first.flatMap { pid in
                                state.zcodeProjects.first(where: { $0.projectId == pid })?.name
                            }
                            Menu {
                                Button("All ZCode Projects") {
                                    state.searchFilter.projectIds = nil
                                    state.performHybridSearch(immediate: true)
                                }
                                Divider()
                                ForEach(state.zcodeProjects) { proj in
                                    Button("\(proj.name) (\(proj.taskCount))") {
                                        state.searchFilter.sourceKinds = [.zcode]
                                        state.searchFilter.projectIds = [proj.projectId]
                                        state.performHybridSearch(immediate: true)
                                    }
                                }
                            } label: {
                                Label(activeProjName ?? "ZCode Project", systemImage: "folder.badge.gearshape")
                                    .font(.caption2.weight(activeProjName != nil ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(activeProjName != nil ? Color.teal.opacity(0.18) : Color.secondary.opacity(0.08), in: Capsule())
                                    .foregroundStyle(activeProjName != nil ? .teal : .secondary)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }

                HStack(spacing: 6) {
                    ForEach(SearchSpeakerFilter.allCases) { sp in
                        let sel = state.searchFilter.speaker == sp
                        Button {
                            state.searchFilter.speaker = sp
                            state.performHybridSearch(immediate: true)
                        } label: {
                            Label(sp.rawValue, systemImage: sp.systemImage)
                                .font(.caption2.weight(sel ? .semibold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(sel ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1))
                                .foregroundStyle(sel ? Color.accentColor : .primary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    Toggle("Include attached files", isOn: $state.includeTurnAttachmentsOnClip)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
            }
            .padding(14)

            Divider()

            if state.searchHits.isEmpty {
                ContentUnavailableView(
                    "No Matching Items",
                    systemImage: "magnifyingglass",
                    description: Text("Try a broader keyword, semantic phrase, or switch domain/speaker filters.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(state.searchHits) { hit in
                            expandedHitCard(hit)
                        }
                    }
                    .padding(14)
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button(state.selectedSearchHitIds.count == state.searchHits.count && !state.searchHits.isEmpty ? "Clear Selection" : "Select All (\(state.searchHits.count))") {
                    if state.selectedSearchHitIds.count == state.searchHits.count {
                        state.selectedSearchHitIds.removeAll()
                    } else {
                        state.selectedSearchHitIds = Set(state.searchHits.map(\.id))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(state.searchHits.isEmpty)

                if let toast = statusToast {
                    Text(toast)
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                Spacer()

                let targetCount = selectedHits.isEmpty ? "All \(state.searchHits.count)" : "\(selectedHits.count) Selected"
                if !state.savedClips.isEmpty {
                    Menu {
                        ForEach(state.savedClips) { clip in
                            Button("Add to \"\(clip.title)\"") {
                                let added = state.appendSearchHitsToClip(
                                    effectiveTargetHits,
                                    clipId: clip.id,
                                    includeTurnAttachments: state.includeTurnAttachmentsOnClip
                                )
                                statusToast = added > 0
                                    ? "Added \(added) new item(s) to \"\(clip.title)\"."
                                    : "All selected items are already in \"\(clip.title)\"."
                            }
                        }
                    } label: {
                        Label("Add to Clip", systemImage: "plus.circle")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .disabled(state.searchHits.isEmpty)
                }

                Button {
                    let targets = effectiveTargetHits
                    let q = state.searchQuery
                    let f = state.searchFilter
                    dismiss()
                    Task { @MainActor in
                        state.activeSheet = .saveClipFromHits(targets, q, f)
                    }
                } label: {
                    Label("Save \(targetCount) as Clip…", systemImage: "bookmark.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(state.searchHits.isEmpty)
            }
            .padding(12)
            .background(.regularMaterial)
        }
        .frame(width: 920, height: 680)
    }

    @ViewBuilder
    private func expandedHitCard(_ hit: SearchHit) -> some View {
        let isChecked = state.selectedSearchHitIds.contains(hit.id)
        let matchedClips = state.clipsContaining(hit: hit)

        HStack(alignment: .top, spacing: 10) {
            Button {
                if isChecked { state.selectedSearchHitIds.remove(hit.id) }
                else { state.selectedSearchHitIds.insert(hit.id) }
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isChecked ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    let speakerChip = hit.isAttachmentHit
                        ? "File"
                        : (hit.isZCodeMetaHit ? "Project / Checklist" : (hit.isUserMessage ? "You" : hit.speakerLabel))
                    let speakerTint: Color = hit.isAttachmentHit ? .orange : (hit.isZCodeMetaHit ? .teal : (hit.isUserMessage ? .accentColor : .secondary))
                    Text(speakerChip)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(speakerTint.opacity(0.18), in: Capsule())
                        .foregroundStyle(speakerTint)

                    if let badge = hit.domainBadgeLabel {
                        let domainTint: Color = hit.sourceKind == .zcode ? .teal : (hit.sourceKind == .gemini ? .blue : .secondary)
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(domainTint.opacity(0.14), in: Capsule())
                            .foregroundStyle(domainTint)
                    }

                    Text(hit.matchSource.rawValue)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if let dt = hit.date {
                        Text(dt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    Button("Open in Chat") {
                        dismiss()
                        Task { @MainActor in
                            state.jumpToChat(
                                chatId: hit.chatId,
                                nodeId: hit.nodeId,
                                autoSearchPhrase: state.searchQuery,
                                matchMode: state.searchFilter.mode,
                                highlightAttachmentId: hit.matchedAttachment?.id,
                                originLabel: "Expanded Search"
                            )
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Text(hit.chatTitle)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                if !matchedClips.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(matchedClips) { clip in
                            Button {
                                dismiss()
                                Task { @MainActor in
                                    state.selectSavedClip(clip.id)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.system(size: 9))
                                    Text("Clipped in: \(clip.title)")
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                }
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(Color.purple.opacity(0.14), in: Capsule())
                                .foregroundStyle(.purple)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Text(hit.snippet)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)

                if !hit.turnAttachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(hit.turnAttachments) { att in
                                let hasText = !(att.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                                HStack(spacing: 4) {
                                    Image(systemName: att.category == .image ? "photo" : "doc.richtext")
                                    Text(att.name)
                                    if hasText {
                                        Image(systemName: "text.viewfinder")
                                            .foregroundStyle(.green)
                                    }
                                }
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(isChecked ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isChecked ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

// MARK: - Save Clip Sheet (From Search Hits or Cherry-Pick Basket)

struct SaveClipSheet: View {
    enum Source {
        case searchHits(hits: [SearchHit], query: String, filter: SearchFilter)
        case cherryPickBasket
    }

    @Bindable var state: WorkspaceAppState
    let source: Source
    @Environment(\.dismiss) private var dismiss

    @ViewState private var title: String = ""
    @ViewState private var notes: String = ""
    @ViewState private var defaultPrompt: String = ""
    @ViewState private var clipMode: ClipMode = .smartRefreshable
    @ViewState private var captureScope: ClipCaptureScope = .wholeConversationAutoPruned
    @ViewState private var prunePreset: ClipPrunePreset = .topicFocused
    @ViewState private var includeTurnAttachments: Bool = true
    @ViewState private var includeZCodeChecklistContext: Bool = true
    @ViewState private var showChatTitles: Bool = (UserDefaults.standard.object(forKey: "clipDefaultShowChatTitles") as? Bool) ?? true
    @ViewState private var showZCodeProjectNames: Bool = (UserDefaults.standard.object(forKey: "clipDefaultShowZCodeProjectNames") as? Bool) ?? true
    @ViewState private var onlyKeepUserSaid: Bool = false
    @ViewState private var previewItems: [ClipItem] = []
    @ViewState private var previewFilter: Int = 0 // 0 = All, 1 = Included, 2 = Pruned (Off)
    @ViewState private var isSaving: Bool = false
    @ViewState private var errorMessage: String? = nil

    private var hasZCodeHits: Bool {
        if previewItems.contains(where: { $0.sourceKind == .zcode }) { return true }
        if case .searchHits(let hits, _, _) = source {
            return hits.contains { $0.sourceKind == .zcode }
        }
        return false
    }

    private var includedCount: Int { previewItems.filter(\.isIncluded).count }
    private var prunedCount: Int { previewItems.filter { !$0.isIncluded }.count }
    private var includedFileCount: Int { previewItems.filter { $0.isIncluded && $0.isAttachment }.count }

    private var visiblePreviewIndices: [Int] {
        previewItems.indices.filter { idx in
            switch previewFilter {
            case 1: return previewItems[idx].isIncluded
            case 2: return !previewItems[idx].isIncluded
            default: return true
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Save Reusable Clip")
                    .font(.title3.bold())
                Text("Preserves exact conversation order, attached photos/PDFs & transcribed text, and soft-prunes unnecessary chatter (unchecked below so you can review every pruned turn).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Form {
                TextField("Clip Title", text: $title, prompt: Text("e.g. Roofing Quotes & Decisions"))
                TextField("Notes (optional)", text: $notes, prompt: Text("What this clip is for…"))
                TextField("Default Query Prompt (optional)", text: $defaultPrompt, prompt: Text("e.g. Compare my past requirements and attached quotes…"), axis: .vertical)
                    .lineLimit(2...3)

                if case .searchHits = source {
                    Picker("Capture Scope", selection: $captureScope) {
                        ForEach(ClipCaptureScope.allCases) { s in
                            Text(s.displayName).tag(s)
                        }
                    }

                    if captureScope == .wholeConversationAutoPruned {
                        Picker("Chatter Pruning", selection: $prunePreset) {
                            ForEach(ClipPrunePreset.allCases) { p in
                                Text(p.displayName).tag(p)
                            }
                        }
                        Text(prunePreset.plainDescription)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Picker("Clip Behavior", selection: $clipMode) {
                        ForEach(ClipMode.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }

                    Toggle("Save attached photos, PDFs & files (and transcribe text)", isOn: $includeTurnAttachments)

                    if hasZCodeHits {
                        Toggle("Include ZCode project context, To-Do checklist & Git summary", isOn: $includeZCodeChecklistContext)
                    }
                }

                Toggle("Filter to only what I said (+ attached files)", isOn: $onlyKeepUserSaid)
                Toggle("Show chat session titles in this Clip", isOn: $showChatTitles)
                if hasZCodeHits {
                    Toggle("Show ZCode project titles in this Clip", isOn: $showZCodeProjectNames)
                }
            }
            .formStyle(.grouped)
            .frame(maxHeight: 330)

            // Live Reviewable List of Kept (Checked) vs Pruned (Unchecked) Turns
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Review Clip Items (Exact Chat Order)")
                        .font(.caption.weight(.semibold))

                    Picker("Preview Filter", selection: $previewFilter) {
                        Text("All (\(previewItems.count))").tag(0)
                        Text("Included (\(includedCount))").tag(1)
                        Text("Pruned / Off (\(prunedCount))").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 300)

                    Menu {
                        let projects = ConversationChatterPruner.distinctZCodeProjects(in: previewItems)
                        if !projects.isEmpty {
                            Section("Prune / Include by ZCode Project Title") {
                                ForEach(projects, id: \.projectName) { proj in
                                    let allIn = proj.includedCount > 0
                                    Button {
                                        previewItems = ConversationChatterPruner.setZCodeProjectIncluded(!allIn, projectName: proj.projectName, in: previewItems)
                                    } label: {
                                        HStack {
                                            Text("\(proj.projectName) (\(proj.includedCount)/\(proj.totalCount))")
                                            if allIn { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            }
                        }
                        let chats = ConversationChatterPruner.distinctChatSources(in: previewItems)
                        if !chats.isEmpty {
                            Section("Prune / Include by Chat Session Title") {
                                ForEach(chats, id: \.chatKey) { ch in
                                    let allIn = ch.includedCount > 0
                                    Button {
                                        previewItems = ConversationChatterPruner.setChatSourceIncluded(!allIn, forChatKey: ch.chatKey, in: previewItems)
                                    } label: {
                                        HStack {
                                            Text("\(ch.title) (\(ch.includedCount)/\(ch.totalCount))")
                                            if allIn { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("By Source", systemImage: "line.3.horizontal.decrease.circle")
                            .font(.caption2)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .help("Toggle items in or out by Chat Session Title or ZCode Project Title")

                    Spacer()

                    Label("\(includedFileCount) file\(includedFileCount == 1 ? "" : "s")", systemImage: "doc.text.viewfinder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if visiblePreviewIndices.isEmpty {
                    Text(previewFilter == 2 ? "No turns were pruned." : "No items match this filter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
                        .background(Color.secondary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(visiblePreviewIndices, id: \.self) { idx in
                                let item = previewItems[idx]
                                HStack(alignment: .top, spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: { previewItems[idx].isIncluded },
                                        set: { newVal in
                                            previewItems[idx].isIncluded = newVal
                                            if newVal {
                                                previewItems[idx].pruneReason = nil
                                            } else if previewItems[idx].pruneReason == nil {
                                                previewItems[idx].pruneReason = "Manually unchecked"
                                            }
                                        }
                                    ))
                                    .labelsHidden()
                                    .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            if item.turnIndex >= 0 {
                                                Text("T\(item.turnIndex + 1)")
                                                    .font(.caption2.monospaced().weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                            }
                                            Text(item.isAttachment ? (item.attachmentName ?? "File") : (item.isUserSaid ? "You" : item.speakerLabel))
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(item.isAttachment ? .orange : (item.role == "ZCODE_META" ? .teal : (item.isUserSaid ? Color.accentColor : .secondary)))
                                            if item.sourceKind == .zcode && showZCodeProjectNames {
                                                Text(item.projectName.map { "ZCode · \($0)" } ?? "ZCode")
                                                    .font(.caption2.weight(.medium))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.teal.opacity(0.16))
                                                    .foregroundStyle(.teal)
                                                    .clipShape(Capsule())
                                            }
                                            if item.isDirectHit {
                                                Text("★ Match")
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.yellow.opacity(0.22))
                                                    .foregroundStyle(.orange)
                                                    .clipShape(Capsule())
                                            }
                                            if !item.isIncluded {
                                                Text("Pruned · \(item.pruneReason ?? "Excluded")")
                                                    .font(.caption2)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.secondary.opacity(0.16))
                                                    .foregroundStyle(.secondary)
                                                    .clipShape(Capsule())
                                            }
                                            Spacer()
                                            if showChatTitles {
                                                Text(item.chatTitle)
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                                    .lineLimit(1)
                                            }
                                        }

                                        let bodyPreview = item.isAttachment
                                            ? (item.hasTranscribedText ? "Transcribed: \(item.transcribedText)" : "Attached \(item.category.rawValue)")
                                            : item.editedText
                                        Text(bodyPreview.replacingOccurrences(of: "\n", with: " "))
                                            .font(.caption2)
                                            .foregroundStyle(item.isIncluded ? .primary : .secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(item.isIncluded ? Color(nsColor: .controlBackgroundColor) : Color.secondary.opacity(0.06))
                                .opacity(item.isIncluded ? 1.0 : 0.68)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 190)
                    .background(Color.secondary.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            if let err = errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("Checked items (\(includedCount)) are sent to AI services; unchecked pruned items (\(prunedCount)) stay hidden & reviewable.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    saveNow()
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Save Clip (\(includedCount) Included)", systemImage: "bookmark.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || includedCount == 0)
            }
        }
        .padding(18)
        .frame(width: 660, height: 670)
        .onAppear {
            switch source {
            case .searchHits(_, let query, let filter):
                let cleanQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty {
                    title = cleanQ.isEmpty ? "Saved Search Clip" : "Clip: \(cleanQ)"
                }
                onlyKeepUserSaid = (filter.speaker == .userOnly || filter.speaker == .userAndFiles)
                includeTurnAttachments = state.includeTurnAttachmentsOnClip
                clipMode = .smartRefreshable
                captureScope = .wholeConversationAutoPruned
                prunePreset = .topicFocused
            case .cherryPickBasket:
                if title.isEmpty {
                    title = "Curated Clip (\(Date().formatted(date: .abbreviated, time: .omitted)))"
                }
                clipMode = .staticSnapshot
            }
            rebuildPreview()
        }
        .onChange(of: captureScope) { _, _ in rebuildPreview() }
        .onChange(of: prunePreset) { _, _ in rebuildPreview() }
        .onChange(of: includeTurnAttachments) { _, _ in rebuildPreview() }
        .onChange(of: includeZCodeChecklistContext) { _, _ in rebuildPreview() }
        .onChange(of: onlyKeepUserSaid) { _, _ in rebuildPreview() }
    }

    private func rebuildPreview() {
        let previewId = "preview-clip"
        switch source {
        case .searchHits(let hits, let query, _):
            if captureScope == .wholeConversationAutoPruned {
                previewItems = ConversationChatterPruner.buildWholeConversationClipItems(
                    from: hits,
                    clipId: previewId,
                    query: query,
                    preset: prunePreset,
                    userSaidOnly: onlyKeepUserSaid,
                    includeTurnAttachments: includeTurnAttachments,
                    includeZCodeContext: includeZCodeChecklistContext,
                    vault: state.vault
                )
            } else {
                let targetHits = onlyKeepUserSaid ? hits.filter { $0.isUserMessage || $0.isAttachmentHit || $0.isZCodeMetaHit } : hits
                previewItems = ClipBuilder.itemsFromSearchHits(
                    targetHits,
                    clipId: previewId,
                    query: query,
                    includeTurnAttachments: includeTurnAttachments,
                    includeZCodeContext: includeZCodeChecklistContext,
                    vault: state.vault
                )
            }
        case .cherryPickBasket:
            let items = ClipBuilder.itemsFromCherryPickBasket(state.cherryPickBasket, clipId: previewId, vault: state.vault)
            if onlyKeepUserSaid {
                previewItems = items.map { it in
                    var copy = it
                    if !copy.isUserSaid && !copy.isAttachment {
                        copy.isIncluded = false
                        copy.pruneReason = "AI reply (user-only filter)"
                    }
                    return copy
                }
            } else {
                previewItems = items
            }
        }
    }

    private func saveNow() {
        isSaving = true
        errorMessage = nil
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = defaultPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        switch source {
        case .searchHits(let hits, let query, var filter):
            if onlyKeepUserSaid && filter.speaker == .all {
                filter.speaker = includeTurnAttachments ? .userAndFiles : .userOnly
            }
            if let saved = state.createAndSaveClip(
                title: cleanTitle,
                notes: cleanNotes,
                defaultPrompt: cleanPrompt,
                mode: clipMode,
                hits: hits,
                query: query,
                filter: filter,
                includeTurnAttachments: includeTurnAttachments,
                captureScope: captureScope,
                prunePreset: prunePreset,
                showChatTitles: showChatTitles,
                showZCodeProjectNames: showZCodeProjectNames,
                precomputedItems: previewItems
            ) {
                state.selectSavedClip(saved.id)
                dismiss()
            } else {
                errorMessage = "Could not save clip — make sure at least one excerpt or file is included."
                isSaving = false
            }

        case .cherryPickBasket:
            if let saved = state.createAndSaveClipFromBasket(
                title: cleanTitle,
                notes: cleanNotes,
                defaultPrompt: cleanPrompt,
                showChatTitles: showChatTitles,
                showZCodeProjectNames: showZCodeProjectNames,
                precomputedItems: previewItems
            ) {
                state.selectSavedClip(saved.id)
                dismiss()
            } else {
                errorMessage = "Could not save clip — basket has no active items."
                isSaving = false
            }
        }
    }
}

// MARK: - Saved Clip Studio & Universal Local/Online Query Runner (Detail Column)

/// Dedicated standalone macOS window hosting a single `SavedClip` so users can open
/// multiple Saved Clips side-by-side in independent windows alongside the main Vault.
struct SavedClipWindowView: View {
    static let windowID = "saved-clip-window"

    @Bindable var state: WorkspaceAppState
    let clipId: String

    var body: some View {
        SavedClipDetailView(state: state, clipId: clipId, isStandaloneWindow: true)
            .quickLookPreview($state.quickLookURL)
    }
}

struct SavedClipDetailView: View {
    @Bindable var state: WorkspaceAppState
    let clipId: String
    var isStandaloneWindow: Bool = false

    @Environment(\.openWindow) private var openWindow
    @ViewState private var clip: SavedClip? = nil
    @ViewState private var runs: [ClipRunRecord] = []
    @ViewState private var selectedItemId: String? = nil
    @ViewState private var itemFilter: ClipItemFilter = .all
    @ViewState private var sortOrder: ClipSortOrder = .conversationOrder
    @ViewState private var groupByMode: ClipGroupByMode = {
        let raw = UserDefaults.standard.string(forKey: "clipGroupByMode_v1") ?? ""
        return ClipGroupByMode(rawValue: raw) ?? .byChat
    }()
    @ViewState private var collapsedGroupKeys: Set<String> = []
    @ViewState private var isRunningSmartPrune: Bool = false
    @ViewState private var clipSplitFitTrigger: Int = 0
    @ViewState private var excerptEditorHeight: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "clipExcerptEditorHeight_v1")
        return saved >= 100 && saved <= 760 ? CGFloat(saved) : 200
    }()

    // Query & Provider Runner
    @ViewState private var queryPrompt: String = ""
    @ViewState private var selectedProvider: FollowUpProviderKind = LocalSecretVault.loadProviderSettings().preferredProvider
    @ViewState private var targetZCodeProjectId: String = ""
    @ViewState private var zcodeHandoffStartedAtMs: Int64 = 0
    @ViewState private var scrubPrivacyBeforeSend: Bool = false
    @ViewState private var includeTranscribedFileText: Bool = true
    @ViewState private var isRunningQuery: Bool = false
    @ViewState private var queryReply: String = ""
    @ViewState private var queryBadge: String = ""
    @ViewState private var queryProvenance: ResponseProvenance? = nil
    @ViewState private var savedResultChatId: String? = nil
    @ViewState private var statusBanner: String? = nil
    @ViewState private var errorMessage: String? = nil

    // Second Opinion
    @ViewState private var reviewerProvider: FollowUpProviderKind = .anthropic
    @ViewState private var reviewFocus: PeerReviewFocus = .accuracyAndBlindSpots
    @ViewState private var isRunningReview: Bool = false
    @ViewState private var reviewReply: String = ""
    @ViewState private var reviewBadge: String = ""
    @ViewState private var reviewProvenance: ResponseProvenance? = nil

    // Sub-sheets
    @ViewState private var showCameraSheet: Bool = false
    @ViewState private var showScreenStudioSheet: Bool = false
    @ViewState private var showCustomURLSheet: Bool = false
    @ViewState private var customServiceURL: String = "http://127.0.0.1:3000/"
    @ViewState private var showSaveSelectedAsNewClipSheet: Bool = false
    @ViewState private var newSelectedClipTitle: String = ""
    @ViewState private var smartRefreshHits: [SearchHit]? = nil
    @ViewState private var isTranscribingItem: Bool = false

    private func chatGroupKey(for item: ClipItem) -> String {
        item.chatId ?? item.chatTitle
    }

    private func zcodeProjectName(for item: ClipItem) -> String? {
        guard item.sourceKind == .zcode else { return nil }
        let trimmed = item.projectName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Uncategorized ZCode" : trimmed
    }

    private func isGroupHidden(_ item: ClipItem, in currentClip: SavedClip) -> Bool {
        if currentClip.hiddenChatKeys.contains(chatGroupKey(for: item)) { return true }
        if let proj = zcodeProjectName(for: item), currentClip.hiddenZCodeProjects.contains(proj) { return true }
        return false
    }

    private func toggleHideChatGroup(_ key: String) {
        guard var c = clip else { return }
        if let idx = c.hiddenChatKeys.firstIndex(of: key) {
            c.hiddenChatKeys.remove(at: idx)
        } else {
            c.hiddenChatKeys.append(key)
        }
        clip = c
        persistClip()
    }

    private func toggleHideZCodeProjectGroup(_ projectName: String) {
        guard var c = clip else { return }
        if let idx = c.hiddenZCodeProjects.firstIndex(of: projectName) {
            c.hiddenZCodeProjects.remove(at: idx)
        } else {
            c.hiddenZCodeProjects.append(projectName)
        }
        clip = c
        persistClip()
    }

    private func showAllHiddenGroups() {
        guard var c = clip else { return }
        c.hiddenChatKeys.removeAll()
        c.hiddenZCodeProjects.removeAll()
        clip = c
        persistClip()
        statusBanner = "Showing all Chat Conversation and ZCode Project groups."
    }

    private var visibleItemIndices: [Int] {
        guard let clip else { return [] }
        return clip.items.indices.filter { idx in
            let item = clip.items[idx]
            guard !isGroupHidden(item, in: clip) else { return false }
            switch itemFilter {
            case .all: return true
            case .includedOnly: return item.isIncluded
            case .prunedOnly: return !item.isIncluded
            case .userSaidOnly: return item.isUserSaid
            case .filesOnly: return item.isAttachment
            }
        }
    }

    private var detectedSensitiveCount: Int {
        guard let clip else { return 0 }
        let sample = clip.includedItems.map { "\($0.editedText)\n\($0.transcribedText)" }.joined(separator: "\n")
        return ClipPrivacyScrubber.detectSensitiveCount(in: sample)
    }

    var body: some View {
        Group {
            if let currentClip = clip {
                VStack(spacing: 0) {
                    clipHeaderBar(currentClip)
                    Divider()
                    clipToolbar(currentClip)
                    Divider()

                    HSplitView {
                        clipItemsPane(currentClip)
                            .frame(minWidth: 260, idealWidth: 350, maxWidth: .infinity)
                            .background(
                                SmartHSplitDividerHelper(
                                    autosaveKey: "smartClipStudioLeftWidth_v1",
                                    minLeftWidth: 260,
                                    minRightWidth: 380,
                                    fitTrigger: clipSplitFitTrigger,
                                    idealLeftWidthProvider: {
                                        SmartColumnWidthEstimator.idealClipItemsWidth(
                                            itemTitles: currentClip.items.map {
                                                $0.formattedDisplayTitle(
                                                    showChatTitles: currentClip.showChatTitles,
                                                    showZCodeProjectNames: currentClip.showZCodeProjectNames
                                                )
                                            },
                                            scale: state.textScaleMultiplier
                                        )
                                    }
                                )
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                            )

                        rightEditorAndQueryPane(currentClip)
                            .frame(minWidth: 380, maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .navigationTitle(currentClip.title)
                .navigationSubtitle("\(currentClip.includedItems.count) active · \(currentClip.fileCount) file\(currentClip.fileCount == 1 ? "" : "s") (\(currentClip.transcribedFileCount) transcribed)")
            } else {
                ContentUnavailableView(
                    "Clip Not Found",
                    systemImage: "bookmark.slash",
                    description: Text("Select another Saved Clip from the sidebar or search to create one.")
                )
            }
        }
        .onAppear { loadClip() }
        .onChange(of: clipId) { _, _ in loadClip() }
        .sheet(isPresented: $showCameraSheet) {
            CameraCaptureSheet(backupRoot: state.vault.backupRootURL) { urls in
                addLocalFilesToClip(urls)
            }
        }
        .sheet(isPresented: $showScreenStudioSheet) {
            ScreenCaptureStudioSheet(backupRoot: state.vault.backupRootURL) { urls in
                addLocalFilesToClip(urls)
            }
        }
        .sheet(isPresented: $showCustomURLSheet) {
            customWebServiceSheet
        }
        .sheet(isPresented: $showSaveSelectedAsNewClipSheet) {
            saveSelectedAsNewClipSheet
        }
        .sheet(isPresented: Binding(
            get: { smartRefreshHits != nil },
            set: { if !$0 { smartRefreshHits = nil } }
        )) {
            if let currentClip = clip, let newHits = smartRefreshHits {
                SmartRefreshClipSheet(
                    state: state,
                    clip: currentClip,
                    newHits: newHits
                ) {
                    loadClip()
                    state.reloadSavedClips()
                }
            }
        }
    }

    private func loadClip() {
        clip = state.vault.fetchClip(id: clipId)
        runs = state.vault.fetchClipRuns(clipId: clipId)
        selectedItemId = clip?.items.first?.id
        queryPrompt = clip?.defaultPrompt ?? ""
        queryReply = ""
        queryProvenance = nil
        reviewReply = ""
        reviewProvenance = nil
        savedResultChatId = nil
        errorMessage = nil
        statusBanner = nil
    }

    private func persistClip() {
        guard var current = clip else { return }
        current.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        for i in current.items.indices { current.items[i].position = i }
        clip = current
        try? state.vault.saveClip(current)
        state.reloadSavedClips()
    }

    @ViewBuilder
    private func clipHeaderBar(_ currentClip: SavedClip) -> some View {
        let sizeEst = ClipBuilder.estimateSize(items: currentClip.items, includeTranscribedFileText: includeTranscribedFileText)
        HStack(spacing: 10) {
            Image(systemName: currentClip.isPinned ? "bookmark.fill" : "bookmark")
                .font(.title2)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 2) {
                TextField("Clip Title", text: Binding(
                    get: { clip?.title ?? "" },
                    set: { clip?.title = $0; persistClip() }
                ))
                .textFieldStyle(.plain)
                .font(.headline)

                HStack(spacing: 8) {
                    Text("\(currentClip.includedItems.count) included")
                        .foregroundStyle(.primary)
                    if currentClip.prunedItemCount > 0 {
                        Text("·")
                        Text("\(currentClip.prunedItemCount) pruned (unchecked)")
                            .foregroundStyle(.orange)
                    }
                    Text("·")
                    Text("\(currentClip.fileCount) file\(currentClip.fileCount == 1 ? "" : "s") (\(currentClip.transcribedFileCount) transcribed)")
                    Text("·")
                    Text("~\(sizeEst.pages) page\(sizeEst.pages == 1 ? "" : "s") · ~\(sizeEst.tokens) tokens")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if currentClip.queryRecipe != nil {
                Button {
                    statusBanner = "Checking Vault & local ZCode projects for new matches…"
                    let vaultRef = state.vault
                    Task.detached(priority: .userInitiated) {
                        let fresh = ClipBuilder.findNewMatches(for: currentClip, in: vaultRef)
                        await MainActor.run {
                            state.reloadVaultMetadata()
                            if fresh.isEmpty {
                                statusBanner = "Up to date — no new matching messages, ZCode tasks, or files since this clip was saved."
                            } else {
                                statusBanner = nil
                                smartRefreshHits = fresh
                            }
                        }
                    }
                } label: {
                    Label("Check New Matches", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                clip?.isPinned.toggle()
                persistClip()
            } label: {
                Image(systemName: currentClip.isPinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(currentClip.isPinned ? "Unpin Clip" : "Pin Clip")

            if !isStandaloneWindow {
                Button {
                    openWindow(id: SavedClipWindowView.windowID, value: currentClip.id)
                } label: {
                    Label("New Window", systemImage: "macwindow.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open \"\(currentClip.title)\" in its own dedicated window (you can open multiple Clips side-by-side)")
            }

            Button {
                state.openClipInWorkbench(currentClip)
            } label: {
                Label("Open in Workbench", systemImage: "tray.full")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                exportClipBundlePanel(currentClip)
            } label: {
                Label("Export Folder…", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func clipToolbar(_ currentClip: SavedClip) -> some View {
        HStack(spacing: 8) {
            Picker("Filter", selection: $itemFilter) {
                ForEach(ClipItemFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .labelsHidden()
            .frame(width: 170)
            .controlSize(.small)

            Picker("Sort", selection: $sortOrder) {
                ForEach(ClipSortOrder.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .labelsHidden()
            .frame(width: 155)
            .controlSize(.small)
            .onChange(of: sortOrder) { _, newOrder in
                guard var c = clip else { return }
                c.items = ClipBuilder.sortItems(c.items, by: newOrder)
                clip = c
                persistClip()
            }

            Menu {
                Section("Local Chatter Pruning (Unchecks Noise — Fully Reviewable)") {
                    ForEach(ClipPrunePreset.allCases) { preset in
                        Button(preset.displayName) {
                            guard var c = clip else { return }
                            let userOnly = itemFilter == .userSaidOnly || (c.queryRecipe?.filter.speaker == .userOnly)
                            c.items = ConversationChatterPruner.reapplyPrunePreset(preset, userSaidOnly: userOnly, to: c.items)
                            if var recipe = c.queryRecipe {
                                recipe.prunePreset = preset
                                c.queryRecipe = recipe
                            }
                            clip = c
                            persistClip()
                            statusBanner = "Applied \(preset.displayName): \(c.includedItems.count) included, \(c.prunedItemCount) unchecked for review."
                        }
                    }
                }
                Divider()
                Button {
                    Task { await runSmartAIPrune(currentClip) }
                } label: {
                    Label("Smart AI Prune (\(selectedProvider.badgeName))", systemImage: "wand.and.stars")
                }
                .disabled(isRunningSmartPrune || currentClip.items.isEmpty)

                if currentClip.prunedItemCount > 0 {
                    Divider()
                    Button("Remove All \(currentClip.prunedItemCount) Unchecked Item(s) Permanently", role: .destructive) {
                        guard var c = clip else { return }
                        c.items.removeAll { !$0.isIncluded }
                        clip = c
                        if let sel = selectedItemId, !c.items.contains(where: { $0.id == sel }) {
                            selectedItemId = c.items.first?.id
                        }
                        persistClip()
                        statusBanner = "Removed unchecked pruned items from this Clip."
                    }
                }
            } label: {
                if isRunningSmartPrune {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Prune Chatter", systemImage: "scissors")
                }
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)

            Picker("Group", selection: $groupByMode) {
                ForEach(ClipGroupByMode.allCases) { g in
                    Text(g.rawValue).tag(g)
                }
            }
            .labelsHidden()
            .frame(width: 140)
            .controlSize(.small)
            .onChange(of: groupByMode) { _, mode in
                UserDefaults.standard.set(mode.rawValue, forKey: "clipGroupByMode_v1")
            }

            let hiddenCount = currentClip.hiddenChatKeys.count + currentClip.hiddenZCodeProjects.count
            if hiddenCount > 0 {
                Menu {
                    Button("Show All Hidden Groups (\(hiddenCount))") {
                        showAllHiddenGroups()
                    }
                    if !currentClip.hiddenZCodeProjects.isEmpty {
                        Divider()
                        Section("Hidden ZCode Project Groups") {
                            ForEach(currentClip.hiddenZCodeProjects, id: \.self) { proj in
                                Button("Show ZCode · \(proj)") {
                                    toggleHideZCodeProjectGroup(proj)
                                }
                            }
                        }
                    }
                    if !currentClip.hiddenChatKeys.isEmpty {
                        Divider()
                        Section("Hidden Chat Conversation Groups") {
                            let titleMap = Dictionary(
                                currentClip.items.map { (chatGroupKey(for: $0), $0.chatTitle.isEmpty ? "Untitled Chat" : $0.chatTitle) },
                                uniquingKeysWith: { first, _ in first }
                            )
                            ForEach(currentClip.hiddenChatKeys, id: \.self) { key in
                                Button("Show \(titleMap[key] ?? key)") {
                                    toggleHideChatGroup(key)
                                }
                            }
                        }
                    }
                } label: {
                    Label("Hidden (\(hiddenCount))", systemImage: "eye.slash")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .tint(.orange)
                .help("One or more Chat Conversation or ZCode Project groups are hidden in this Clip window")
            }

            Menu {
                Section("Title Visibility (UI & AI Exports)") {
                    Button {
                        guard var c = clip else { return }
                        c.showChatTitles.toggle()
                        clip = c
                        persistClip()
                        statusBanner = c.showChatTitles ? "Showing chat session titles in this Clip." : "Hid chat session titles from this Clip list & exports."
                    } label: {
                        HStack {
                            Text("Show Chat Session Titles")
                            if currentClip.showChatTitles { Image(systemName: "checkmark") }
                        }
                    }

                    if currentClip.items.contains(where: { $0.sourceKind == .zcode }) {
                        Button {
                            guard var c = clip else { return }
                            c.showZCodeProjectNames.toggle()
                            clip = c
                            persistClip()
                            statusBanner = c.showZCodeProjectNames ? "Showing ZCode project titles in this Clip." : "Hid ZCode project titles from this Clip list & exports."
                        } label: {
                            HStack {
                                Text("Show ZCode Project Titles")
                                if currentClip.showZCodeProjectNames { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }

                let zcodeProjects = ConversationChatterPruner.distinctZCodeProjects(in: currentClip.items)
                if !zcodeProjects.isEmpty {
                    Divider()
                    Section("Prune / Include by ZCode Project Title") {
                        ForEach(zcodeProjects, id: \.projectName) { proj in
                            let hasIncluded = proj.includedCount > 0
                            Button {
                                guard var c = clip else { return }
                                c.items = ConversationChatterPruner.setZCodeProjectIncluded(!hasIncluded, projectName: proj.projectName, in: c.items)
                                clip = c
                                persistClip()
                                statusBanner = hasIncluded
                                    ? "Pruned ZCode project \"\(proj.projectName)\" (\(proj.totalCount) item(s) unchecked)."
                                    : "Re-included ZCode project \"\(proj.projectName)\"."
                            } label: {
                                HStack {
                                    Text("\(proj.projectName) (\(proj.includedCount)/\(proj.totalCount))")
                                    if hasIncluded { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    Divider()
                    Section("Hide / Show ZCode Project Groups in Window") {
                        ForEach(zcodeProjects, id: \.projectName) { proj in
                            let isHidden = currentClip.hiddenZCodeProjects.contains(proj.projectName)
                            Button {
                                toggleHideZCodeProjectGroup(proj.projectName)
                            } label: {
                                HStack {
                                    Text(isHidden ? "Show \(proj.projectName)" : "Hide \(proj.projectName)")
                                    Image(systemName: isHidden ? "eye.slash" : "eye")
                                }
                            }
                        }
                    }
                }

                let chatSources = ConversationChatterPruner.distinctChatSources(in: currentClip.items)
                if !chatSources.isEmpty {
                    Divider()
                    Section("Prune / Include by Chat Session Title") {
                        ForEach(chatSources, id: \.chatKey) { ch in
                            let hasIncluded = ch.includedCount > 0
                            Button {
                                guard var c = clip else { return }
                                c.items = ConversationChatterPruner.setChatSourceIncluded(!hasIncluded, forChatKey: ch.chatKey, in: c.items)
                                clip = c
                                persistClip()
                                statusBanner = hasIncluded
                                    ? "Pruned chat \"\(ch.title)\" (\(ch.totalCount) item(s) unchecked)."
                                    : "Re-included chat \"\(ch.title)\"."
                            } label: {
                                HStack {
                                    Text("\(ch.title) (\(ch.includedCount)/\(ch.totalCount))")
                                    if hasIncluded { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    Divider()
                    Section("Hide / Show Chat Conversation Groups in Window") {
                        ForEach(chatSources, id: \.chatKey) { ch in
                            let isHidden = currentClip.hiddenChatKeys.contains(ch.chatKey)
                            Button {
                                toggleHideChatGroup(ch.chatKey)
                            } label: {
                                HStack {
                                    Text(isHidden ? "Show \(ch.title)" : "Hide \(ch.title)")
                                    Image(systemName: isHidden ? "eye.slash" : "eye")
                                }
                            }
                        }
                    }
                }
            } label: {
                let anyTitleHidden = !currentClip.showChatTitles || !currentClip.showZCodeProjectNames
                Label("Titles & Sources", systemImage: anyTitleHidden ? "eye.slash" : "text.badge.checkmark")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .help("Toggle chat/project title visibility or prune items by Chat Title or ZCode Project Title")

            let editedItemCount = currentClip.items.filter { !$0.isAttachment && !$0.originalText.isEmpty && $0.editedText != $0.originalText }.count
            if editedItemCount > 0 {
                Button {
                    guard var c = clip else { return }
                    let res = ClipBuilder.restoreOriginalTexts(c.items)
                    c.items = res.items
                    clip = c
                    persistClip()
                    statusBanner = "Restored full original text on \(res.restoredCount) item\(res.restoredCount == 1 ? "" : "s")."
                } label: {
                    Label("Restore Originals (\(editedItemCount))", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Restore full untrimmed original text from Vault for all edited or previously trimmed items")
            }

            Button {
                clipSplitFitTrigger += 1
            } label: {
                Label("Fit List", systemImage: "arrow.left.and.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Resize the Clip item list divider until no title is clipped (or double-click the vertical divider)")

            Spacer()

            Button {
                captureScreenIntoClip()
            } label: {
                Label("Screen", systemImage: "viewfinder.rectangular")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                showCameraSheet = true
            } label: {
                Label("Camera", systemImage: "camera")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                pickLocalFilesForClip()
            } label: {
                Label("Add Photos / PDFs…", systemImage: "plus.rectangle.on.folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.25))
    }

    private struct ClipSectionGroup: Identifiable {
        let id: String
        let title: String
        let isZCodeProject: Bool
        let indices: [Int]
    }

    private func buildClipGroups(from indices: [Int], in currentClip: SavedClip) -> [ClipSectionGroup] {
        var order: [String] = []
        var indicesByGroup: [String: [Int]] = [:]
        var metaByGroup: [String: (title: String, isZCode: Bool)] = [:]

        for idx in indices {
            let item = currentClip.items[idx]
            let key: String
            let title: String
            let isZCode: Bool

            if groupByMode == .byZCodeProject {
                if let proj = zcodeProjectName(for: item) {
                    key = "proj|\(proj)"
                    title = currentClip.showZCodeProjectNames ? "ZCode · \(proj)" : "ZCode Project"
                    isZCode = true
                } else {
                    let src = item.sourceKind == .gemini ? "Google Gemini" : "Z.ai Conversations"
                    key = "src|\(src)"
                    title = src
                    isZCode = false
                }
            } else {
                let cKey = chatGroupKey(for: item)
                key = "chat|\(cKey)"
                if currentClip.showChatTitles {
                    let baseTitle = item.chatTitle.isEmpty ? "Untitled Conversation" : item.chatTitle
                    if let proj = zcodeProjectName(for: item), currentClip.showZCodeProjectNames {
                        title = "ZCode · \(proj) — \(baseTitle)"
                    } else {
                        title = baseTitle
                    }
                } else {
                    if let proj = zcodeProjectName(for: item), currentClip.showZCodeProjectNames {
                        title = "ZCode · \(proj)"
                    } else {
                        title = item.sourceKind == .zcode ? "ZCode Task" : "Conversation"
                    }
                }
                isZCode = (item.sourceKind == .zcode)
            }

            if indicesByGroup[key] == nil {
                order.append(key)
                metaByGroup[key] = (title, isZCode)
            }
            indicesByGroup[key, default: []].append(idx)
        }

        return order.compactMap { k in
            guard let idxs = indicesByGroup[k], let meta = metaByGroup[k] else { return nil }
            return ClipSectionGroup(id: k, title: meta.title, isZCodeProject: meta.isZCode, indices: idxs)
        }
    }

    @ViewBuilder
    private func clipItemsPane(_ currentClip: SavedClip) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if visibleItemIndices.isEmpty {
                let hasHiddenGroups = !currentClip.hiddenChatKeys.isEmpty || !currentClip.hiddenZCodeProjects.isEmpty
                ContentUnavailableView {
                    Label(hasHiddenGroups ? "All Matching Groups Hidden" : "No Items in This Filter",
                          systemImage: hasHiddenGroups ? "eye.slash" : "line.3.horizontal.decrease")
                } description: {
                    Text(hasHiddenGroups
                         ? "One or more Chat Conversation or ZCode Project groups are hidden in this Clip window."
                         : "Switch the filter above or add photos, PDFs, or search results to this Clip.")
                } actions: {
                    if hasHiddenGroups {
                        Button("Show All Hidden Groups") {
                            showAllHiddenGroups()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else if groupByMode == .flat {
                List(selection: $selectedItemId) {
                    ForEach(visibleItemIndices, id: \.self) { idx in
                        clipItemRow(currentClip.items[idx], at: idx, in: currentClip)
                            .tag(currentClip.items[idx].id)
                    }
                }
                .listStyle(.inset)
            } else {
                let groups = buildClipGroups(from: visibleItemIndices, in: currentClip)
                List(selection: $selectedItemId) {
                    ForEach(groups) { group in
                        let isCollapsed = collapsedGroupKeys.contains(group.id)
                        let includedInGroup = group.indices.filter { currentClip.items[$0].isIncluded }.count
                        let anyIncluded = includedInGroup > 0

                        Section {
                            if !isCollapsed {
                                ForEach(group.indices, id: \.self) { idx in
                                    clipItemRow(currentClip.items[idx], at: idx, in: currentClip)
                                        .tag(currentClip.items[idx].id)
                                }
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Button {
                                    if isCollapsed {
                                        collapsedGroupKeys.remove(group.id)
                                    } else {
                                        collapsedGroupKeys.insert(group.id)
                                    }
                                } label: {
                                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)

                                Toggle("", isOn: Binding(
                                    get: { anyIncluded },
                                    set: { newVal in
                                        guard var c = clip else { return }
                                        if group.id.hasPrefix("proj|") {
                                            let proj = String(group.id.dropFirst(5))
                                            c.items = ConversationChatterPruner.setZCodeProjectIncluded(newVal, projectName: proj, in: c.items)
                                        } else if group.id.hasPrefix("chat|") {
                                            let cKey = String(group.id.dropFirst(5))
                                            c.items = ConversationChatterPruner.setChatSourceIncluded(newVal, forChatKey: cKey, in: c.items)
                                        } else {
                                            for idx in group.indices {
                                                c.items[idx].isIncluded = newVal
                                                c.items[idx].pruneReason = newVal ? nil : "Pruned group"
                                            }
                                        }
                                        clip = c
                                        persistClip()
                                    }
                                ))
                                .labelsHidden()
                                .help("Include or exclude all items in this group")

                                Text(group.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(group.isZCodeProject ? .teal : .primary)
                                    .lineLimit(1)

                                Text("(\(includedInGroup)/\(group.indices.count))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                Spacer()

                                if group.id.hasPrefix("proj|") || group.id.hasPrefix("chat|") {
                                    Button {
                                        if group.id.hasPrefix("proj|") {
                                            toggleHideZCodeProjectGroup(String(group.id.dropFirst(5)))
                                        } else {
                                            toggleHideChatGroup(String(group.id.dropFirst(5)))
                                        }
                                    } label: {
                                        Image(systemName: "eye.slash")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Hide this \(group.id.hasPrefix("proj|") ? "ZCode project" : "chat conversation") group in this Clip window")
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    @ViewBuilder
    private func clipItemRow(_ item: ClipItem, at idx: Int, in currentClip: SavedClip) -> some View {
        HStack(spacing: 7) {
            Toggle("", isOn: Binding(
                get: { clip?.items[idx].isIncluded ?? true },
                set: { newVal in
                    clip?.items[idx].isIncluded = newVal
                    if newVal {
                        clip?.items[idx].pruneReason = nil
                    } else if clip?.items[idx].pruneReason == nil {
                        clip?.items[idx].pruneReason = "Manually unchecked"
                    }
                    persistClip()
                }
            ))
            .labelsHidden()

            Image(systemName: iconForClipItem(item))
                .foregroundStyle(item.isIncluded ? (item.isAttachment ? .orange : (item.role == "ZCODE_META" ? .teal : Color.accentColor)) : .secondary)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if item.turnIndex >= 0 {
                        Text("T\(item.turnIndex + 1)")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if item.sourceKind == .zcode && currentClip.showZCodeProjectNames {
                        Text(item.projectName.map { "ZCode · \($0)" } ?? "ZCode")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.teal.opacity(0.15))
                            .foregroundStyle(.teal)
                            .clipShape(Capsule())
                            .lineLimit(1)
                    }
                    Text(item.formattedDisplayTitle(showChatTitles: currentClip.showChatTitles, showZCodeProjectNames: currentClip.showZCodeProjectNames))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if item.isDirectHit {
                        Text("★")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help("Direct keyword or semantic match")
                    }
                }
                HStack(spacing: 4) {
                    if !item.isIncluded {
                        Text("Pruned · \(item.pruneReason ?? "Excluded")")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                            .lineLimit(1)
                    } else {
                        Text(item.formattedDisplaySubtitle(showChatTitles: currentClip.showChatTitles, showZCodeProjectNames: currentClip.showZCodeProjectNames))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if item.isAttachment && item.hasTranscribedText {
                        Image(systemName: "text.viewfinder")
                            .font(.caption2)
                            .foregroundStyle(.green)
                            .help("Contains transcribed text")
                    }
                }
            }
            .opacity(item.isIncluded ? 1.0 : 0.62)

            Spacer()

            if let url = item.fileURL {
                Button {
                    state.quickLookURL = url
                } label: {
                    Image(systemName: "eye")
                }
                .buttonStyle(.borderless)
                .help("Preview in Quick Look")
            }

            Menu {
                if idx > 0 {
                    Button("Move Up") {
                        clip?.items.swapAt(idx, idx - 1)
                        persistClip()
                    }
                }
                if idx + 1 < currentClip.items.count {
                    Button("Move Down") {
                        clip?.items.swapAt(idx, idx + 1)
                        persistClip()
                    }
                }
                if let cid = item.chatId, !cid.isEmpty {
                    Button("Jump to Original Chat") {
                        let anchor = ClipBuilder.anchorPhraseForJump(item: item)
                        state.jumpToChat(
                            chatId: cid,
                            nodeId: item.nodeId,
                            autoSearchPhrase: anchor.phrase,
                            matchMode: anchor.mode,
                            highlightAttachmentId: item.attachmentId,
                            originLabel: "From Clip"
                        )
                        if isStandaloneWindow {
                            NSApp.windows.first(where: { $0.title == "Z.ai Chat Vault" })?.makeKeyAndOrderFront(nil)
                        }
                    }
                }
                Divider()
                Button("Remove from Clip", role: .destructive) {
                    let removedId = item.id
                    clip?.items.remove(at: idx)
                    if selectedItemId == removedId {
                        selectedItemId = clip?.items.first?.id
                    }
                    persistClip()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    @ViewBuilder
    private func rightEditorAndQueryPane(_ currentClip: SavedClip) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let banner = statusBanner {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(banner).font(.caption)
                        Spacer()
                        Button { statusBanner = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                    }
                    .padding(8)
                    .background(Color.green.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // 1. Selected Item Inspector (Excerpt Editor OR Photo/PDF + Transcribed Text Editor)
                if let selId = selectedItemId,
                   let selIdx = currentClip.items.firstIndex(where: { $0.id == selId }) {
                    let item = currentClip.items[selIdx]
                    GroupBox(item.isAttachment ? "Selected Attached File & Transcribed Text" : "Selected Excerpt (Editable)") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(item.formattedDisplayTitle(showChatTitles: currentClip.showChatTitles, showZCodeProjectNames: currentClip.showZCodeProjectNames))
                                    .font(.callout.weight(.semibold))
                                Spacer()
                                Button {
                                    let sample = item.isAttachment ? item.transcribedText : item.editedText
                                    let font = item.isAttachment
                                        ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                                        : NSFont.systemFont(ofSize: 12.5, weight: .regular)
                                    let fitted = ResizableTextEditorBox.idealHeight(
                                        for: sample,
                                        width: 520,
                                        font: font,
                                        minHeight: 120,
                                        maxHeight: 680
                                    )
                                    excerptEditorHeight = fitted
                                    UserDefaults.standard.set(Double(fitted), forKey: "clipExcerptEditorHeight_v1")
                                } label: {
                                    Label("Fit Text", systemImage: "arrow.up.and.down")
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Resize text box to fit full excerpt (or drag / double-click the bottom handle)")

                                if let cid = item.chatId, !cid.isEmpty {
                                    Button("Open Source Chat") {
                                        let anchor = ClipBuilder.anchorPhraseForJump(item: item)
                                        state.jumpToChat(
                                            chatId: cid,
                                            nodeId: item.nodeId,
                                            autoSearchPhrase: anchor.phrase,
                                            matchMode: anchor.mode,
                                            highlightAttachmentId: item.attachmentId,
                                            originLabel: "From Clip"
                                        )
                                        if isStandaloneWindow {
                                            NSApp.windows.first(where: { $0.title == "Z.ai Chat Vault" })?.makeKeyAndOrderFront(nil)
                                        }
                                    }
                                    .font(.caption)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            if item.isAttachment {
                                HStack(spacing: 10) {
                                    if let url = item.fileURL {
                                        Label(url.lastPathComponent, systemImage: iconForClipItem(item))
                                            .font(.caption)
                                        Button("Quick Look") { state.quickLookURL = url }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        Button {
                                            retranscribeItem(at: selIdx)
                                        } label: {
                                            if isTranscribingItem {
                                                ProgressView().controlSize(.small)
                                            } else {
                                                Label("Transcribe / Re-OCR", systemImage: "text.viewfinder")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(isTranscribingItem)
                                    } else {
                                        Label("Local file path not found on disk (saved transcribed text is still available below).", systemImage: "exclamationmark.triangle")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }

                                Text("Transcribed / Extracted Text (from Photo OCR, PDF, or File — editable before sending):")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)

                                ResizableTextEditorBox(
                                    text: Binding(
                                        get: { clip?.items[selIdx].transcribedText ?? "" },
                                        set: { clip?.items[selIdx].transcribedText = $0; persistClip() }
                                    ),
                                    height: $excerptEditorHeight,
                                    font: .system(size: 12, design: .monospaced),
                                    nsFont: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                                    defaultsKey: "clipExcerptEditorHeight_v1"
                                )

                                TextField(
                                    "Optional note about this file (e.g. 'Contractor #2 quote, ignore line 4')",
                                    text: Binding(
                                        get: { clip?.items[selIdx].editedText ?? "" },
                                        set: { clip?.items[selIdx].editedText = $0; persistClip() }
                                    )
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            } else {
                                ResizableTextEditorBox(
                                    text: Binding(
                                        get: { clip?.items[selIdx].editedText ?? "" },
                                        set: { clip?.items[selIdx].editedText = $0; persistClip() }
                                    ),
                                    height: $excerptEditorHeight,
                                    font: .system(size: 12.5),
                                    nsFont: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                                    defaultsKey: "clipExcerptEditorHeight_v1"
                                )

                                if item.editedText != item.originalText && !item.originalText.isEmpty {
                                    Button("Reset to Original Text") {
                                        clip?.items[selIdx].editedText = item.originalText
                                        persistClip()
                                    }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                // 2. Use Saved Clip as a Query With ANY Local or Online Service
                GroupBox("Use This Clip as a Query — Any Local or Online Service") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("Service:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Service", selection: $selectedProvider) {
                                ForEach(FollowUpProviderKind.allCases) { p in
                                    Text(p.rawValue).tag(p)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 290)

                            Label(
                                selectedProvider.isLocalPrivate ? "Local · Private" : "Online · External",
                                systemImage: selectedProvider.isLocalPrivate ? "lock.laptopcomputer" : "globe"
                            )
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(selectedProvider.isLocalPrivate ? Color.green.opacity(0.15) : Color.blue.opacity(0.14))
                            .foregroundStyle(selectedProvider.isLocalPrivate ? .green : .blue)
                            .clipShape(Capsule())

                            Spacer()
                        }

                        if selectedProvider == .zcode {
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
                                Text(ZCodeContinuityService.installedZCodeAppURL() != nil ? "ZCode.app ready" : "Stages .zcodetransfer")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 14) {
                            Toggle("Include transcribed text from photos & PDFs", isOn: $includeTranscribedFileText)
                                .font(.caption)

                            Toggle(isOn: $scrubPrivacyBeforeSend) {
                                if detectedSensitiveCount > 0 && !selectedProvider.isLocalPrivate {
                                    Text("Scrub private details (\(detectedSensitiveCount) detected)")
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("Scrub private details")
                                }
                            }
                            .font(.caption)
                            .help("Masks emails, API keys/tokens, local home paths, and phone numbers in the outbound query without changing your saved Clip.")
                        }

                        TextField(
                            "Enter your new question or instruction to run with this Clip…",
                            text: $queryPrompt,
                            axis: .vertical
                        )
                        .lineLimit(3...6)
                        .textFieldStyle(.roundedBorder)

                        HStack(spacing: 8) {
                            let effectiveClip = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
                            let selectedCount = effectiveClip.items.count

                            Button {
                                Task { await runClipQuery(currentClip) }
                            } label: {
                                if isRunningQuery {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("Ask \(selectedProvider.badgeName)", systemImage: "paperplane.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isRunningQuery || queryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedCount == 0)

                            Menu {
                                Section("Copy Only Selected (\(selectedCount) item\(selectedCount == 1 ? "" : "s")) to Clipboard") {
                                    ForEach(ClipExportFormat.allCases) { fmt in
                                        Button("Copy as \(fmt.rawValue)") {
                                            let txt = ClipQueryFormatter.formatExportText(
                                                clip: effectiveClip,
                                                format: fmt,
                                                customPrompt: queryPrompt,
                                                scrubPrivacy: scrubPrivacyBeforeSend,
                                                onlyUserSaid: false,
                                                includeTranscribedFileText: includeTranscribedFileText
                                            )
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(txt, forType: .string)
                                            statusBanner = "Copied \(selectedCount) selected item\(selectedCount == 1 ? "" : "s") as \(fmt.rawValue) to clipboard."
                                        }
                                    }
                                }
                                Section("Copy Selected & Open Any Online or Local Web Service") {
                                    ForEach(ExternalWebDestination.allCases) { dest in
                                        Button(dest.rawValue) {
                                            if dest == .custom {
                                                showCustomURLSheet = true
                                            } else {
                                                let payload = ClipQueryFormatter.formatExportText(
                                                    clip: effectiveClip,
                                                    format: .promptMarkdown,
                                                    customPrompt: queryPrompt,
                                                    scrubPrivacy: scrubPrivacyBeforeSend,
                                                    onlyUserSaid: false,
                                                    includeTranscribedFileText: includeTranscribedFileText
                                                )
                                                statusBanner = ClipQueryFormatter.copyAndOpenWebService(destination: dest, payload: payload)
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Section("Save or Export Only Selected (\(selectedCount))") {
                                    Button {
                                        newSelectedClipTitle = "\(currentClip.title) (Selected)"
                                        showSaveSelectedAsNewClipSheet = true
                                    } label: {
                                        Label("Save Only Selected (\(selectedCount)) as New Clip…", systemImage: "bookmark.badge.plus")
                                    }

                                    if selectedCount < currentClip.items.count {
                                        Button(role: .destructive) {
                                            guard var c = clip else { return }
                                            c.items = effectiveClip.items
                                            c.hiddenChatKeys = []
                                            c.hiddenZCodeProjects = []
                                            clip = c
                                            if let sel = selectedItemId, !c.items.contains(where: { $0.id == sel }) {
                                                selectedItemId = c.items.first?.id
                                            }
                                            persistClip()
                                            statusBanner = "Saved Clip with only the \(c.items.count) selected item\(c.items.count == 1 ? "" : "s")."
                                        } label: {
                                            Label("Drop Unselected & Hidden Items from This Clip", systemImage: "trash")
                                        }
                                    }

                                    Button("Send Selected to ZCode.app (with .zcodetransfer & files)") {
                                        selectedProvider = .zcode
                                        Task { await runClipQuery(currentClip) }
                                    }
                                    Button("Export Selected Portable Folder (Markdown + JSON + Files)…") {
                                        exportClipBundlePanel(currentClip)
                                    }
                                }
                            } label: {
                                Label("Use Elsewhere (\(selectedCount))…", systemImage: "arrow.up.forward.app")
                            }
                            .menuStyle(.borderedButton)
                            .disabled(selectedCount == 0)

                            Spacer()

                            if queryPrompt != currentClip.defaultPrompt && !queryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Save Default Prompt") {
                                    clip?.defaultPrompt = queryPrompt
                                    persistClip()
                                    statusBanner = "Saved default prompt on this Clip."
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }

                        if let err = errorMessage {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(6)
                }

                // 3. Inline Response + Second Opinion + Save to Vault
                if !queryReply.isEmpty {
                    GroupBox("Response from \(queryBadge)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(queryReply)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let prov = queryProvenance, !prov.sources.isEmpty {
                                ProvenanceAttributionCard(state: state, provenance: prov)
                            }

                            HStack(spacing: 8) {
                                if selectedProvider == .zcode || queryBadge.contains("ZCode") {
                                    Button {
                                        syncZCodeReplyBack(currentClip)
                                    } label: {
                                        Label("Sync ZCode Reply Back", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                    .buttonStyle(.borderedProminent)
                                } else if let savedId = savedResultChatId {
                                    Button("Open Saved Conversation") {
                                        state.sidebarSelection = .allChats
                                        state.selectSession(savedId)
                                    }
                                    .buttonStyle(.bordered)
                                } else {
                                    Button("Save Answer to Vault") {
                                        saveClipAnswerToVault(currentClip)
                                    }
                                    .buttonStyle(.borderedProminent)
                                }

                                Spacer()

                                Picker("Reviewer", selection: $reviewerProvider) {
                                    ForEach(FollowUpProviderKind.allCases) { p in
                                        Text(p.rawValue).tag(p)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 175)

                                Button {
                                    Task { await runSecondOpinionOnClip(currentClip) }
                                } label: {
                                    if isRunningReview {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("Second Opinion", systemImage: "checkmark.bubble.fill")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(isRunningReview)
                            }
                        }
                        .padding(6)
                    }
                }

                if !reviewReply.isEmpty {
                    GroupBox("Second Opinion — \(reviewBadge)") {
                        VStack(alignment: .leading, spacing: 8) {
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

                // 4. Recent Clip Runs History
                if !runs.isEmpty {
                    GroupBox("Past Queries Run From This Clip (\(runs.count))") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(runs.prefix(8)) { r in
                                HStack {
                                    Text(r.providerBadge)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.14))
                                        .clipShape(Capsule())
                                    Text(r.promptText)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    if let cid = r.resultChatId {
                                        Button("Open") {
                                            state.sidebarSelection = .allChats
                                            state.selectSession(cid)
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.borderless)
                                    }
                                    Text(Date(timeIntervalSince1970: Double(r.ranAtMs) / 1000.0).formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .padding(14)
        }
    }

    private var customWebServiceSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copy Clip & Open Any Online or Local Web Service")
                .font(.headline)
            Text("Enter any web AI URL — e.g. Open WebUI (`http://127.0.0.1:3000/`), LM Studio, ChatGPT, Claude, DeepSeek, or an internal company portal. Your formatted Clip + transcribed file text will be copied to your clipboard.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://… or http://127.0.0.1:…", text: $customServiceURL)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { showCustomURLSheet = false }
                Button("Copy & Open") {
                    if let currentClip = clip {
                        let effective = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
                        let payload = ClipQueryFormatter.formatExportText(
                            clip: effective,
                            format: .promptMarkdown,
                            customPrompt: queryPrompt,
                            scrubPrivacy: scrubPrivacyBeforeSend,
                            onlyUserSaid: false,
                            includeTranscribedFileText: includeTranscribedFileText
                        )
                        statusBanner = ClipQueryFormatter.copyAndOpenWebService(
                            destination: .custom,
                            customURLString: customServiceURL,
                            payload: payload
                        )
                    }
                    showCustomURLSheet = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private var saveSelectedAsNewClipSheet: some View {
        let effective = clip.map { ClipBuilder.effectiveSelectedClip(from: $0, itemFilter: itemFilter) }
        let count = effective?.items.count ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            Text("Save Only Selected Items as New Clip")
                .font(.headline)
            Text("Creates a clean Saved Clip containing strictly the \(count) checked & visible item\(count == 1 ? "" : "s") (excluding unchecked items, hidden groups, and filtered-out turns). Your original Clip stays untouched.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("New Clip Title", text: $newSelectedClipTitle)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { showSaveSelectedAsNewClipSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save New Clip (\(count))") {
                    guard let currentClip = clip, let effective, !effective.items.isEmpty else { return }
                    let cleanTitle = newSelectedClipTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalTitle = cleanTitle.isEmpty ? "\(currentClip.title) (Selected)" : cleanTitle
                    let newId = "clip|\(UUID().uuidString.lowercased())"
                    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                    let clonedItems = effective.items.enumerated().map { (idx, it) -> ClipItem in
                        it.clonedForClip(newId, position: idx)
                    }
                    let newClip = SavedClip(
                        id: newId,
                        title: finalTitle,
                        notes: currentClip.notes,
                        mode: .staticSnapshot,
                        queryRecipe: nil,
                        defaultPrompt: queryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? currentClip.defaultPrompt : queryPrompt,
                        tags: currentClip.tags,
                        isPinned: false,
                        createdAtMs: nowMs,
                        updatedAtMs: nowMs,
                        items: clonedItems,
                        runCount: 0,
                        showChatTitles: currentClip.showChatTitles,
                        showZCodeProjectNames: currentClip.showZCodeProjectNames
                    )
                    do {
                        try state.vault.saveClip(newClip)
                        state.reloadSavedClips()
                        showSaveSelectedAsNewClipSheet = false
                        statusBanner = "Saved new Clip \"\(finalTitle)\" with only the \(clonedItems.count) selected item\(clonedItems.count == 1 ? "" : "s")."
                        if isStandaloneWindow {
                            openWindow(id: SavedClipWindowView.windowID, value: newId)
                        } else {
                            state.selectSavedClip(newId)
                        }
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(count == 0)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private func iconForClipItem(_ item: ClipItem) -> String {
        switch item.kind {
        case .messageExcerpt, .note:
            return item.isUserSaid ? "person.crop.circle" : "quote.bubble"
        case .codeSnippet:
            return "chevron.left.forwardslash.chevron.right"
        case .vaultAttachment, .localFile:
            switch item.category {
            case .image: return "photo"
            case .document: return "doc.richtext"
            case .audio: return "waveform"
            case .spreadsheet: return "tablecells"
            case .code: return "chevron.left.forwardslash.chevron.right"
            default: return "paperclip"
            }
        }
    }

    private func captureScreenIntoClip() {
        let root = state.vault.backupRootURL
        Task { @MainActor in
            if let url = try? await MacScreenCaptureService.captureInteractively(
                mode: .portionCrosshair,
                hideAppWhileSelecting: true,
                backupRoot: root
            ) {
                addLocalFilesToClip([url])
            }
        }
    }

    private func pickLocalFilesForClip() {
        let panel = NSOpenPanel()
        panel.title = "Add Photos, PDFs, or Files to Clip"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            addLocalFilesToClip(panel.urls)
        }
    }

    private func addLocalFilesToClip(_ urls: [URL]) {
        guard var current = clip else { return }
        var added = 0
        for url in urls {
            let newItem = ClipBuilder.makeLocalFileClipItem(
                from: url,
                clipId: current.id,
                position: current.items.count,
                vault: state.vault
            )
            current.items.append(newItem)
            selectedItemId = newItem.id
            added += 1
        }
        clip = current
        persistClip()
        statusBanner = "Saved \(added) attached file\(added == 1 ? "" : "s") into this Clip (text transcribed automatically when present)."
    }

    private func retranscribeItem(at idx: Int) {
        guard let current = clip, idx < current.items.count, let url = current.items[idx].fileURL else { return }
        let cat = current.items[idx].category
        let attId = current.items[idx].attachmentId
        isTranscribingItem = true
        let vaultRef = state.vault
        Task.detached(priority: .userInitiated) {
            let extracted = AttachmentTextExtractor.extractText(from: url, category: cat, maxChars: 32_000, highAccuracyOCR: true) ?? ""
            if let attId, !extracted.isEmpty {
                vaultRef.updateAttachmentState(attachmentId: attId, extractedText: extracted)
            }
            await MainActor.run {
                isTranscribingItem = false
                if idx < (self.clip?.items.count ?? 0) {
                    self.clip?.items[idx].transcribedText = extracted
                    self.persistClip()
                    self.statusBanner = extracted.isEmpty
                        ? "No readable text was detected in this file."
                        : "Transcribed \(extracted.count) characters of text from \(url.lastPathComponent)."
                }
            }
        }
    }

    private func runSmartAIPrune(_ currentClip: SavedClip) async {
        isRunningSmartPrune = true
        errorMessage = nil
        defer { isRunningSmartPrune = false }
        do {
            let res = try await ConversationChatterPruner.applySmartAIPrune(
                clip: currentClip,
                provider: selectedProvider,
                settings: state.providerSettings
            )
            clip?.items = res.updatedItems
            persistClip()
            statusBanner = "Smart AI Prune finished: \(res.keptCount) included, \(res.prunedCount) unchecked for review."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runClipQuery(_ currentClip: SavedClip) async {
        isRunningQuery = true
        errorMessage = nil
        savedResultChatId = nil
        reviewReply = ""
        reviewProvenance = nil
        defer { isRunningQuery = false }

        let effectiveClip = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
        let assembled = ClipQueryFormatter.assembleForProvider(
            items: effectiveClip.items,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText,
            showChatTitles: currentClip.showChatTitles,
            showZCodeProjectNames: currentClip.showZCodeProjectNames
        )
        let promptToSend = scrubPrivacyBeforeSend ? ClipPrivacyScrubber.scrub(queryPrompt) : queryPrompt
        let selectedProj = state.zcodeProjects.first(where: { $0.projectId == targetZCodeProjectId })
        if selectedProvider == .zcode {
            zcodeHandoffStartedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }

        do {
            let outcome = try await FollowUpService.askCherryPicked(
                assembledContextMarkdown: assembled.contextMarkdown,
                preparedFiles: assembled.preparedFiles,
                sourceRefs: assembled.sourceRefs,
                userQuestion: promptToSend,
                provider: selectedProvider,
                settings: state.providerSettings,
                targetZCodeProject: selectedProj
            )
            queryReply = outcome.replyText
            queryBadge = outcome.providerBadge
            queryProvenance = outcome.provenance
            reviewerProvider = FollowUpService.suggestReviewerProvider(
                for: outcome.providerBadge,
                preferred: state.providerSettings.preferredProvider
            )
            let runRec = ClipRunRecord(
                id: "cliprun|\(UUID().uuidString.lowercased())",
                clipId: currentClip.id,
                providerKind: selectedProvider.rawValue,
                providerBadge: outcome.providerBadge,
                modelName: outcome.providerBadge,
                promptText: queryPrompt,
                resultChatId: nil,
                ranAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            try? state.vault.recordClipRun(runRec)
            runs = state.vault.fetchClipRuns(clipId: currentClip.id)
            state.reloadSavedClips()
        } catch {
            if FollowUpService.isMissingGeminiKeyError(error) {
                state.pendingGeminiContinuation = PendingGeminiContinuation(
                    title: queryPrompt,
                    formattedPromptForWeb: "\(assembled.contextMarkdown)\n\n---\n\n### Question\n\(promptToSend)",
                    targetChatId: nil,
                    sourceRefs: assembled.sourceRefs,
                    onAPIKeyReady: {}
                )
                state.activeSheet = .geminiHub(0)
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    private func runSecondOpinionOnClip(_ currentClip: SavedClip) async {
        guard !queryReply.isEmpty else { return }
        isRunningReview = true
        errorMessage = nil
        defer { isRunningReview = false }

        let effectiveClip = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
        let assembled = ClipQueryFormatter.assembleForProvider(
            items: effectiveClip.items,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText,
            showChatTitles: currentClip.showChatTitles,
            showZCodeProjectNames: currentClip.showZCodeProjectNames
        )
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let syntheticQ = MessageNode(
            chatId: currentClip.id, nodeId: "cq", parentId: nil, childrenIds: ["ca"],
            role: "USER", timestampMs: nowMs,
            text: "\(queryPrompt)\n\n\(assembled.contextMarkdown)",
            thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
            origin: .cherryPickSynthesis, contentHash: "", attachments: assembled.attachmentRecords
        )
        let syntheticA = MessageNode(
            chatId: currentClip.id, nodeId: "ca", parentId: "cq", childrenIds: [],
            role: "ASSISTANT", timestampMs: nowMs + 1,
            text: queryReply, thinking: "", toolsSummary: "", toolCalls: [],
            modelOrProvider: queryBadge, origin: .cherryPickSynthesis, contentHash: "", attachments: []
        )
        let target = PeerReviewTarget(
            chatId: currentClip.id,
            chatTitle: currentClip.title,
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
            errorMessage = error.localizedDescription
        }
    }

    private func syncZCodeReplyBack(_ currentClip: SavedClip) {
        let since = zcodeHandoffStartedAtMs > 0 ? zcodeHandoffStartedAtMs : Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000
        let projId = targetZCodeProjectId.isEmpty ? nil : targetZCodeProjectId
        let res = ZCodeContinuityService.syncLatestReply(into: state.vault, sinceMs: since, preferredProjectId: projId)
        state.reloadVaultMetadata()
        if let latest = res.latestSession {
            let runRec = ClipRunRecord(
                id: "cliprun|\(UUID().uuidString.lowercased())",
                clipId: currentClip.id,
                providerKind: FollowUpProviderKind.zcode.rawValue,
                providerBadge: "ZCode (Synced)",
                modelName: "ZCode",
                promptText: queryPrompt,
                resultChatId: latest.id,
                ranAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            try? state.vault.recordClipRun(runRec)
            runs = state.vault.fetchClipRuns(clipId: currentClip.id)
            savedResultChatId = latest.id
            statusBanner = "Synced \(res.importedTasks) ZCode task(s). Latest: \"\(latest.title)\"."
        } else {
            statusBanner = "Checked live ZCode store (\(res.importedTasks) task(s) imported)."
        }
    }

    private func saveClipAnswerToVault(_ currentClip: SavedClip) {
        let effectiveClip = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
        let assembled = ClipQueryFormatter.assembleForProvider(
            items: effectiveClip.items,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText,
            showChatTitles: currentClip.showChatTitles,
            showZCodeProjectNames: currentClip.showZCodeProjectNames
        )
        do {
            let newChatId = try state.vault.createCherryPickedSession(
                title: "\(currentClip.title) — \(queryBadge)",
                assembledContextMarkdown: assembled.contextMarkdown,
                userQuestion: queryPrompt,
                assistantReply: queryReply,
                providerBadge: queryBadge,
                attachments: assembled.attachmentRecords,
                provenance: queryProvenance
            )
            if !reviewReply.isEmpty {
                _ = try state.vault.appendFollowUpExchange(
                    chatId: newChatId,
                    fromParentNodeId: nil,
                    userPrompt: "Second opinion (\(reviewFocus.rawValue)) on \(queryBadge)'s answer:",
                    assistantReply: reviewReply,
                    providerBadge: reviewBadge,
                    origin: .peerReview,
                    provenance: reviewProvenance
                )
            }
            let runRec = ClipRunRecord(
                id: "cliprun|\(UUID().uuidString.lowercased())",
                clipId: currentClip.id,
                providerKind: selectedProvider.rawValue,
                providerBadge: queryBadge,
                modelName: queryBadge,
                promptText: queryPrompt,
                resultChatId: newChatId,
                ranAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            try? state.vault.recordClipRun(runRec)
            savedResultChatId = newChatId
            runs = state.vault.fetchClipRuns(clipId: currentClip.id)
            state.reloadVaultMetadata()
            statusBanner = "Saved answer to Vault as a new conversation."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportClipBundlePanel(_ currentClip: SavedClip) {
        let effectiveClip = ClipBuilder.effectiveSelectedClip(from: currentClip, itemFilter: itemFilter)
        guard !effectiveClip.items.isEmpty else {
            errorMessage = "No selected items to export — check at least one visible item first."
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Export Saved Clip Bundle (\(effectiveClip.items.count) Selected)"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let dir = panel.url {
            do {
                let bundleDir = try ClipQueryFormatter.exportPortableBundle(
                    clip: effectiveClip,
                    toDirectory: dir,
                    vault: state.vault,
                    customPrompt: queryPrompt,
                    scrubPrivacy: scrubPrivacyBeforeSend,
                    includeTranscribedFileText: includeTranscribedFileText
                )
                statusBanner = "Exported \(effectiveClip.items.count) selected item\(effectiveClip.items.count == 1 ? "" : "s") to \(bundleDir.lastPathComponent)/"
                NSWorkspace.shared.open(bundleDir)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Smart Refresh Sheet ("Check for New Matches" on a Saved Search Clip)

struct SmartRefreshClipSheet: View {
    @Bindable var state: WorkspaceAppState
    let clip: SavedClip
    let newHits: [SearchHit]
    let onAdded: () -> Void
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedIds: Set<String> = []
    @ViewState private var includeTurnAttachments: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Matches for \"\(clip.title)\"")
                .font(.title3.bold())
            Text("Found \(newHits.count) new matching item\(newHits.count == 1 ? "" : "s") since this Clip was last updated. Choose which ones to add (your existing edits stay untouched).")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Also save attached photos, PDFs & files from selected messages (with transcribed text)", isOn: $includeTurnAttachments)
                .font(.caption)

            List {
                ForEach(newHits) { hit in
                    let isOn = selectedIds.contains(hit.id)
                    HStack(alignment: .top, spacing: 8) {
                        Button {
                            if isOn { selectedIds.remove(hit.id) } else { selectedIds.insert(hit.id) }
                        } label: {
                            Image(systemName: isOn ? "checkmark.square.fill" : "square")
                                .foregroundStyle(isOn ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(hit.speakerLabel) · \(hit.chatTitle)")
                                .font(.caption.weight(.semibold))
                            Text(hit.snippet)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .frame(height: 280)

            HStack {
                Button(selectedIds.count == newHits.count ? "Deselect All" : "Select All") {
                    if selectedIds.count == newHits.count { selectedIds.removeAll() }
                    else { selectedIds = Set(newHits.map(\.id)) }
                }
                .buttonStyle(.bordered)

                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add \(selectedIds.count) Selected") {
                    let chosen = newHits.filter { selectedIds.contains($0.id) }
                    _ = state.appendSearchHitsToClip(chosen, clipId: clip.id, includeTurnAttachments: includeTurnAttachments)
                    onAdded()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIds.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            selectedIds = Set(newHits.map(\.id))
            includeTurnAttachments = clip.queryRecipe?.includeUserAttachments ?? true
        }
    }
}

// MARK: - Resizable Multi-Line Text Editor (Drag Bottom Handle or Double-Click to Auto-Fit Full Text)

struct ResizableTextEditorBox: View {
    @Binding var text: String
    @Binding var height: CGFloat
    let font: Font
    let nsFont: NSFont
    var minHeight: CGFloat = 100
    var maxHeight: CGFloat = 760
    let defaultsKey: String

    @ViewState private var dragStartHeight: CGFloat? = nil
    @ViewState private var liveDragHeight: CGFloat? = nil
    @ViewState private var isHoveringHandle: Bool = false
    @ViewState private var measuredWidth: CGFloat = 520

    private var displayedHeight: CGFloat {
        liveDragHeight ?? height
    }

    static func idealHeight(
        for text: String,
        width: CGFloat,
        font: NSFont,
        minHeight: CGFloat = 100,
        maxHeight: CGFloat = 760
    ) -> CGFloat {
        let usableWidth = max(200, width - 24)
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: usableWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return min(maxHeight, max(minHeight, ceil(rect.height) + 28))
    }

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: $text)
                .font(font)
                .frame(height: displayedHeight)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { measuredWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, w in
                                if w > 100 { measuredWidth = w }
                            }
                    }
                )

            // Bottom Drag-to-Resize Handle (Double-Click to Fit Full Text)
            ZStack {
                Rectangle()
                    .fill(isHoveringHandle || liveDragHeight != nil ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
                    .frame(height: 12)
                Capsule()
                    .fill(isHoveringHandle || liveDragHeight != nil ? Color.accentColor : Color.secondary.opacity(0.45))
                    .frame(width: 44, height: 3)
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHoveringHandle = hovering
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onTapGesture(count: 2) {
                let fitted = Self.idealHeight(
                    for: text,
                    width: measuredWidth,
                    font: nsFont,
                    minHeight: minHeight,
                    maxHeight: maxHeight
                )
                liveDragHeight = nil
                height = fitted
                UserDefaults.standard.set(Double(fitted), forKey: defaultsKey)
            }
            .gesture(
                // Use `.global` coordinate space so moving the handle itself never feeds back into `translation.height`,
                // and keep live drag height local so `SavedClipDetailView` doesn't re-render its 1,000+ item list per pixel.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil { dragStartHeight = height }
                        let base = dragStartHeight ?? height
                        liveDragHeight = min(maxHeight, max(minHeight, base + value.translation.height))
                    }
                    .onEnded { _ in
                        if let finalH = liveDragHeight {
                            height = finalH
                            UserDefaults.standard.set(Double(finalH), forKey: defaultsKey)
                        }
                        liveDragHeight = nil
                        dragStartHeight = nil
                    }
            )
            .help("Drag up or down to resize text box (double-click to fit full text)")
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
    }
}
