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

// MARK: - Clip Builder, File Preservation/Transcription & Smart Refresh

enum ClipBuilder {
    /// Converts selected message/attachment `SearchHit`s into deduplicated `ClipItem`s.
    /// When `includeTurnAttachments` is true, also saves attached photos, PDFs, and files
    /// belonging to matched turns, preserving verified offline copies and transcribing any text.
    static func itemsFromSearchHits(
        _ hits: [SearchHit],
        clipId: String,
        query: String,
        includeTurnAttachments: Bool,
        vault: VaultStore
    ) -> [ClipItem] {
        var out: [ClipItem] = []
        var seen = Set<String>()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        func addAttachmentRecord(_ att: AttachmentRecord, sourceQuery: String?, matchSource: String?) {
            let snap = vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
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
                speakerLabel: att.role.uppercased().contains("USER") ? "You (Attached File)" : "Attached File",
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
                isIncluded: true
            )
            if seen.insert(item.dedupKey).inserted {
                out.append(item)
            }
        }

        for hit in hits {
            if let att = hit.matchedAttachment {
                addAttachmentRecord(att, sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery, matchSource: hit.matchSource.rawValue)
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
                    isIncluded: true
                )
                if seen.insert(item.dedupKey).inserted {
                    out.append(item)
                }
            }

            if includeTurnAttachments {
                for att in hit.turnAttachments {
                    addAttachmentRecord(att, sourceQuery: trimmedQuery.isEmpty ? nil : trimmedQuery, matchSource: "Attached to matched message")
                }
            }
        }

        return out
    }

    static func itemsFromCherryPickBasket(
        _ basket: [CherryPickItem],
        clipId: String,
        vault: VaultStore
    ) -> [ClipItem] {
        var out: [ClipItem] = []
        var seen = Set<String>()

        for (idx, item) in basket.enumerated() {
            let clipItem: ClipItem
            switch item.kind {
            case .messageExcerpt(let chatId, let chatTitle, let nodeId, let role, let author, let ts):
                clipItem = ClipItem(
                    id: "clipitem|\(UUID().uuidString.lowercased())",
                    clipId: clipId,
                    position: idx,
                    kind: .messageExcerpt,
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
                    isIncluded: item.isIncluded
                )
            case .codeSnippet(let chatId, let chatTitle, let nodeId, let lang):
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
                    isIncluded: item.isIncluded
                )
            case .vaultAttachment(let att, let resolved):
                let snap = vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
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
                    speakerLabel: att.role.uppercased().contains("USER") ? "You (Attached File)" : "Attached File",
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
                    isIncluded: item.isIncluded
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

    /// Re-runs a saved clip's search recipe across the latest Vault contents and returns only matches not already in the clip.
    static func findNewMatches(for clip: SavedClip, in vault: VaultStore) -> [SearchHit] {
        guard let recipe = clip.queryRecipe, !recipe.queries.isEmpty else { return [] }
        let existingKeys = Set(clip.items.map(\.dedupKey))
        var seenHitIds = Set<String>()
        var fresh: [SearchHit] = []

        for q in recipe.queries {
            let hits = vault.searchHits(query: q, filter: recipe.filter)
            for hit in hits {
                guard seenHitIds.insert(hit.id).inserted else { continue }
                let candidateKey: String = {
                    if let att = hit.matchedAttachment { return "att|\(att.id)" }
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
        case .manual:
            sorted = items
        case .chronological:
            sorted = items.sorted {
                if $0.timestampMs != $1.timestampMs { return $0.timestampMs < $1.timestampMs }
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
                return $0.timestampMs < $1.timestampMs
            }
        }
        for i in sorted.indices { sorted[i].position = i }
        return sorted
    }

    static func trimLongExcerpts(_ items: [ClipItem], maxChars: Int = 1200) -> [ClipItem] {
        items.map { item in
            var copy = item
            if !copy.isAttachment && copy.editedText.count > maxChars {
                let kept = String(copy.editedText.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
                copy.editedText = "\(kept)\n\n_(…trimmed \(copy.editedText.count - maxChars) characters — original kept in Vault)_"
            } else if copy.isAttachment && copy.transcribedText.count > maxChars * 2 {
                let limit = maxChars * 2
                let kept = String(copy.transcribedText.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
                copy.transcribedText = "\(kept)\n\n_(…trimmed \(copy.transcribedText.count - limit) chars of file transcript)_"
            }
            return copy
        }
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
}

// MARK: - Universal Clip Query Formatter, External Web Launcher & Portable Bundle Exporter

enum ClipQueryFormatter {
    static func assembleForProvider(
        items: [ClipItem],
        vault: VaultStore,
        scrubPrivacy: Bool = false,
        includeTranscribedFileText: Bool = true
    ) -> (
        contextMarkdown: String,
        preparedFiles: [PreparedMultimodalAttachment],
        attachmentRecords: [AttachmentRecord],
        sourceRefs: [ContextSourceRef]
    ) {
        let basket = ClipBuilder.cherryPickItems(from: items, vault: vault)
        return CherryPickAssembler.assemble(
            items: basket,
            vault: vault,
            scrubPrivacy: scrubPrivacy,
            includeTranscribedFileText: includeTranscribedFileText
        )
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

        let activeItems = clip.items.filter { item in
            guard item.isIncluded else { return false }
            if onlyUserSaid {
                return item.isUserSaid || item.isAttachment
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
            var sIdx = 0
            var fIdx = 0
            for item in activeItems {
                if item.isAttachment {
                    fIdx += 1
                    let name = item.attachmentName ?? "Attached File"
                    let note = maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let transcript = maybeScrub(item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    md += "### [F\(fIdx)] Attached \(item.category.rawValue): `\(name)`"
                    if !item.chatTitle.isEmpty { md += " *(from \"\(maybeScrub(item.chatTitle))\")*" }
                    md += "\n"
                    if !note.isEmpty { md += "Note: \(note)\n" }
                    if includeTranscribedFileText && !transcript.isEmpty {
                        md += "\n**Transcribed text from `\(name)`:**\n"
                        md += "```text\n\(transcript)\n```\n"
                    }
                    md += "\n"
                } else if item.kind == .codeSnippet {
                    sIdx += 1
                    md += "### [S\(sIdx)] Code (\(item.language.isEmpty ? "code" : item.language)) — \(maybeScrub(item.chatTitle))\n"
                    md += "```\(item.language)\n\(maybeScrub(item.editedText))\n```\n\n"
                } else {
                    sIdx += 1
                    let who = item.role.uppercased().contains("USER") ? "You" : item.speakerLabel
                    let dateStr = item.timestampMs > 0
                        ? " · " + Date(timeIntervalSince1970: Double(item.timestampMs) / 1000.0).formatted(date: .abbreviated, time: .omitted)
                        : ""
                    md += "### [S\(sIdx)] \(who) — \(maybeScrub(item.chatTitle))\(dateStr)\n"
                    md += "\(maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines)))\n\n"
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
            for item in activeItems {
                if item.isAttachment {
                    let name = item.attachmentName ?? "Attached File"
                    let note = maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let transcript = maybeScrub(item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    lines.append("")
                    lines.append("[Attached \(item.category.rawValue): \(name)]" + (note.isEmpty ? "" : " — \(note)"))
                    if includeTranscribedFileText && !transcript.isEmpty {
                        lines.append(transcript)
                    }
                } else {
                    let body = maybeScrub(item.editedText.trimmingCharacters(in: .whitespacesAndNewlines))
                    if !body.isEmpty {
                        lines.append("- \(body)")
                    }
                }
            }
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        case .structuredJSON:
            let itemDicts: [[String: Any]] = activeItems.map { item in
                var d: [String: Any] = [
                    "id": item.id,
                    "kind": item.kind.rawValue,
                    "role": item.role,
                    "speaker": item.speakerLabel,
                    "chat_title": maybeScrub(item.chatTitle),
                    "timestamp_ms": item.timestampMs,
                    "text": maybeScrub(item.editedText),
                    "is_included": item.isIncluded
                ]
                if let q = item.sourceQuery { d["source_query"] = q }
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
                root["query_recipe"] = [
                    "queries": recipe.queries,
                    "speaker": recipe.filter.speaker.rawValue,
                    "match_mode": recipe.filter.mode.rawValue,
                    "include_user_attachments": recipe.includeUserAttachments
                ]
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
        scrubPrivacy: Bool = false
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

        let md = formatExportText(clip: exportedClip, format: .promptMarkdown, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy)
        let plain = formatExportText(clip: exportedClip, format: .myWordsAndFileText, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy)
        let json = formatExportText(clip: exportedClip, format: .structuredJSON, customPrompt: customPrompt, scrubPrivacy: scrubPrivacy)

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
    @ViewState private var statusToast: String? = nil

    private var selectedHits: [SearchHit] {
        state.searchHits.filter { state.selectedSearchHitIds.contains($0.id) }
    }

    private var effectiveTargetHits: [SearchHit] {
        selectedHits.isEmpty ? state.searchHits : selectedHits
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Speaker & Match Mode Filter Bar
            VStack(alignment: .leading, spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(SearchSpeakerFilter.allCases) { sp in
                            let isSelected = state.searchFilter.speaker == sp
                            Button {
                                state.searchFilter.speaker = sp
                                state.performHybridSearch()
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

                    Menu {
                        ForEach(SearchMatchMode.allCases) { mode in
                            Button {
                                state.searchFilter.mode = mode
                                state.performHybridSearch()
                            } label: {
                                HStack {
                                    Text(mode.rawValue)
                                    if state.searchFilter.mode == mode {
                                        Image(systemName: "checkmark")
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
                    .help("Search match mode: \(state.searchFilter.mode.rawValue)")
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
    private func searchHitRow(_ hit: SearchHit) -> some View {
        let isChecked = state.selectedSearchHitIds.contains(hit.id)
        let isPeeking = expandedContextHitId == hit.id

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
                        Text(hit.isAttachmentHit ? "File" : (hit.isUserMessage ? "You" : hit.speakerLabel))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(hit.isAttachmentHit ? Color.orange.opacity(0.18) : (hit.isUserMessage ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.15)))
                            .foregroundStyle(hit.isAttachmentHit ? .orange : (hit.isUserMessage ? Color.accentColor : .secondary))
                            .clipShape(Capsule())

                        Text(hit.matchSource.rawValue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Spacer()

                        if let dt = hit.date {
                            Text(dt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Text(hit.chatTitle)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)

                    Text(hit.snippet)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)

                    // Show attached files (photos / PDFs / docs) & whether text is transcribed
                    if !hit.turnAttachments.isEmpty {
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

                    HStack(spacing: 10) {
                        Button("Open in Chat") {
                            state.selectSession(hit.chatId, jumpToNode: hit.nodeId)
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)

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
    @ViewState private var includeTurnAttachments: Bool = true
    @ViewState private var onlyKeepUserSaid: Bool = false
    @ViewState private var isSaving: Bool = false
    @ViewState private var errorMessage: String? = nil

    private var previewCounts: (excerpts: Int, files: Int) {
        switch source {
        case .searchHits(let hits, _, _):
            let filtered = onlyKeepUserSaid ? hits.filter { $0.isUserMessage || $0.isAttachmentHit } : hits
            var excerpts = 0
            var fileIds = Set<String>()
            for h in filtered {
                if let att = h.matchedAttachment {
                    fileIds.insert(att.id)
                } else {
                    excerpts += 1
                    if includeTurnAttachments {
                        for att in h.turnAttachments { fileIds.insert(att.id) }
                    }
                }
            }
            return (excerpts, fileIds.count)
        case .cherryPickBasket:
            let active = state.cherryPickBasket.filter(\.isIncluded)
            let filtered = onlyKeepUserSaid ? active.filter { $0.isUserSaid || $0.isAttachment } : active
            let files = filtered.filter(\.isAttachment).count
            return (filtered.count - files, files)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Save Reusable Clip")
                    .font(.title3.bold())
                Text("Save what you said along with attached photos, PDFs, and their transcribed text so you can reuse them as a query with any local or online AI service.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Form {
                TextField("Clip Title", text: $title, prompt: Text("e.g. Roofing Quotes & Decisions"))
                TextField("Notes (optional)", text: $notes, prompt: Text("What this clip is for…"))
                TextField("Default Query Prompt (optional)", text: $defaultPrompt, prompt: Text("e.g. Compare my past requirements and attached quotes…"), axis: .vertical)
                    .lineLimit(2...4)

                if case .searchHits = source {
                    Picker("Clip Behavior", selection: $clipMode) {
                        ForEach(ClipMode.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }

                    Toggle("Save attached photos, PDFs & files from matched turns (and transcribe text)", isOn: $includeTurnAttachments)
                }

                Toggle("Filter to only what I said (+ attached files)", isOn: $onlyKeepUserSaid)
            }
            .formStyle(.grouped)

            HStack(spacing: 10) {
                Label("\(previewCounts.excerpts) excerpt\(previewCounts.excerpts == 1 ? "" : "s")", systemImage: "quote.bubble")
                Label("\(previewCounts.files) attached file\(previewCounts.files == 1 ? "" : "s") (photos/PDFs transcribed on save)", systemImage: "doc.text.viewfinder")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let err = errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    saveNow()
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Save Clip", systemImage: "bookmark.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 540)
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
            case .cherryPickBasket:
                if title.isEmpty {
                    title = "Curated Clip (\(Date().formatted(date: .abbreviated, time: .omitted)))"
                }
                clipMode = .staticSnapshot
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
            let targetHits = onlyKeepUserSaid ? hits.filter { $0.isUserMessage || $0.isAttachmentHit } : hits
            if let saved = state.createAndSaveClip(
                title: cleanTitle,
                notes: cleanNotes,
                defaultPrompt: cleanPrompt,
                mode: clipMode,
                hits: targetHits,
                query: query,
                filter: filter,
                includeTurnAttachments: includeTurnAttachments
            ) {
                state.selectSavedClip(saved.id)
                dismiss()
            } else {
                errorMessage = "Could not save clip — make sure at least one excerpt or file is included."
                isSaving = false
            }

        case .cherryPickBasket:
            let items = onlyKeepUserSaid
                ? state.cherryPickBasket.filter { $0.isUserSaid || $0.isAttachment }
                : state.cherryPickBasket
            if let saved = state.createAndSaveClipFromBasket(
                title: cleanTitle,
                notes: cleanNotes,
                defaultPrompt: cleanPrompt,
                overrideBasket: items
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

struct SavedClipDetailView: View {
    @Bindable var state: WorkspaceAppState
    let clipId: String

    @ViewState private var clip: SavedClip? = nil
    @ViewState private var runs: [ClipRunRecord] = []
    @ViewState private var selectedItemId: String? = nil
    @ViewState private var itemFilter: ClipItemFilter = .all
    @ViewState private var sortOrder: ClipSortOrder = .manual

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
    @ViewState private var smartRefreshHits: [SearchHit]? = nil
    @ViewState private var isTranscribingItem: Bool = false

    private var visibleItemIndices: [Int] {
        guard let clip else { return [] }
        return clip.items.indices.filter { idx in
            let item = clip.items[idx]
            switch itemFilter {
            case .all: return true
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
                            .frame(minWidth: 280, idealWidth: 330, maxWidth: 420)

                        rightEditorAndQueryPane(currentClip)
                            .frame(minWidth: 420, maxWidth: .infinity)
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
                    Text("\(currentClip.userExcerptCount) user excerpt\(currentClip.userExcerptCount == 1 ? "" : "s")")
                    Text("·")
                    Text("\(currentClip.fileCount) attached file\(currentClip.fileCount == 1 ? "" : "s") (\(currentClip.transcribedFileCount) with transcribed text)")
                    Text("·")
                    Text("~\(sizeEst.pages) page\(sizeEst.pages == 1 ? "" : "s") · ~\(sizeEst.tokens) tokens")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if currentClip.queryRecipe != nil {
                Button {
                    let fresh = ClipBuilder.findNewMatches(for: currentClip, in: state.vault)
                    if fresh.isEmpty {
                        statusBanner = "Up to date — no new matching messages or files since this clip was saved."
                    } else {
                        smartRefreshHits = fresh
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
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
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

            Button("Trim Long Text") {
                guard var c = clip else { return }
                c.items = ClipBuilder.trimLongExcerpts(c.items, maxChars: 1200)
                clip = c
                persistClip()
                statusBanner = "Trimmed long excerpts while keeping originals safely in your Vault."
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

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

    @ViewBuilder
    private func clipItemsPane(_ currentClip: SavedClip) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if visibleItemIndices.isEmpty {
                ContentUnavailableView(
                    "No Items in This Filter",
                    systemImage: "line.3.horizontal.decrease",
                    description: Text("Switch the filter above or add photos, PDFs, or search results to this Clip.")
                )
            } else {
                List(selection: $selectedItemId) {
                    ForEach(visibleItemIndices, id: \.self) { idx in
                        let item = currentClip.items[idx]
                        HStack(spacing: 7) {
                            Toggle("", isOn: Binding(
                                get: { clip?.items[idx].isIncluded ?? true },
                                set: { clip?.items[idx].isIncluded = $0; persistClip() }
                            ))
                            .labelsHidden()

                            Image(systemName: iconForClipItem(item))
                                .foregroundStyle(item.isAttachment ? .orange : Color.accentColor)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayTitle)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(item.displaySubtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if item.isAttachment && item.hasTranscribedText {
                                        Image(systemName: "text.viewfinder")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                            .help("Contains transcribed text")
                                    }
                                }
                            }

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
                                        state.sidebarSelection = .allChats
                                        state.selectSession(cid, jumpToNode: item.nodeId)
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
                        .tag(item.id)
                    }
                }
                .listStyle(.inset)
            }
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
                                Text(item.displayTitle)
                                    .font(.callout.weight(.semibold))
                                Spacer()
                                if let cid = item.chatId, !cid.isEmpty {
                                    Button("Open Source Chat") {
                                        state.sidebarSelection = .allChats
                                        state.selectSession(cid, jumpToNode: item.nodeId)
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

                                TextEditor(text: Binding(
                                    get: { clip?.items[selIdx].transcribedText ?? "" },
                                    set: { clip?.items[selIdx].transcribedText = $0; persistClip() }
                                ))
                                .font(.system(size: 12, design: .monospaced))
                                .frame(height: 125)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))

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
                                TextEditor(text: Binding(
                                    get: { clip?.items[selIdx].editedText ?? "" },
                                    set: { clip?.items[selIdx].editedText = $0; persistClip() }
                                ))
                                .font(.system(size: 12.5))
                                .frame(height: 120)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))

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
                            .disabled(isRunningQuery || queryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || currentClip.includedItems.isEmpty)

                            Menu {
                                Section("Copy Formatted Query to Clipboard") {
                                    ForEach(ClipExportFormat.allCases) { fmt in
                                        Button("Copy as \(fmt.rawValue)") {
                                            let txt = ClipQueryFormatter.formatExportText(
                                                clip: currentClip,
                                                format: fmt,
                                                customPrompt: queryPrompt,
                                                scrubPrivacy: scrubPrivacyBeforeSend,
                                                onlyUserSaid: itemFilter == .userSaidOnly,
                                                includeTranscribedFileText: includeTranscribedFileText
                                            )
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(txt, forType: .string)
                                            statusBanner = "Copied Clip as \(fmt.rawValue) to clipboard."
                                        }
                                    }
                                }
                                Section("Copy & Open Any Online or Local Web Service") {
                                    ForEach(ExternalWebDestination.allCases) { dest in
                                        Button(dest.rawValue) {
                                            if dest == .custom {
                                                showCustomURLSheet = true
                                            } else {
                                                let payload = ClipQueryFormatter.formatExportText(
                                                    clip: currentClip,
                                                    format: .promptMarkdown,
                                                    customPrompt: queryPrompt,
                                                    scrubPrivacy: scrubPrivacyBeforeSend,
                                                    onlyUserSaid: itemFilter == .userSaidOnly,
                                                    includeTranscribedFileText: includeTranscribedFileText
                                                )
                                                statusBanner = ClipQueryFormatter.copyAndOpenWebService(destination: dest, payload: payload)
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button("Send Clip to ZCode.app (with .zcodetransfer & files)") {
                                    selectedProvider = .zcode
                                    Task { await runClipQuery(currentClip) }
                                }
                                Button("Export Portable Folder (Markdown + JSON + Photos/PDFs)…") {
                                    exportClipBundlePanel(currentClip)
                                }
                            } label: {
                                Label("Use Elsewhere…", systemImage: "arrow.up.forward.app")
                            }
                            .menuStyle(.borderedButton)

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
                        let payload = ClipQueryFormatter.formatExportText(
                            clip: currentClip,
                            format: .promptMarkdown,
                            customPrompt: queryPrompt,
                            scrubPrivacy: scrubPrivacyBeforeSend,
                            onlyUserSaid: itemFilter == .userSaidOnly,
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

    private func runClipQuery(_ currentClip: SavedClip) async {
        isRunningQuery = true
        errorMessage = nil
        savedResultChatId = nil
        reviewReply = ""
        reviewProvenance = nil
        defer { isRunningQuery = false }

        let active = currentClip.items.filter { item in
            guard item.isIncluded else { return false }
            if itemFilter == .userSaidOnly { return item.isUserSaid }
            if itemFilter == .filesOnly { return item.isAttachment }
            return true
        }
        let assembled = ClipQueryFormatter.assembleForProvider(
            items: active,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText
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

        let assembled = ClipQueryFormatter.assembleForProvider(
            items: currentClip.includedItems,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText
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
        let assembled = ClipQueryFormatter.assembleForProvider(
            items: currentClip.includedItems,
            vault: state.vault,
            scrubPrivacy: scrubPrivacyBeforeSend,
            includeTranscribedFileText: includeTranscribedFileText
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
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Export Saved Clip Bundle"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let dir = panel.url {
            do {
                let bundleDir = try ClipQueryFormatter.exportPortableBundle(
                    clip: currentClip,
                    toDirectory: dir,
                    vault: state.vault,
                    customPrompt: queryPrompt,
                    scrubPrivacy: scrubPrivacyBeforeSend
                )
                statusBanner = "Exported Clip + photos/PDFs + transcribed text to \(bundleDir.lastPathComponent)/"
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
