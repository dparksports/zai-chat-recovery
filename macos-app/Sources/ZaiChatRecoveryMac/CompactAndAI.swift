// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Plain-language conversation compression (collapsing revised code/drafts,
// stripping reasoning/tool bloat, human page/percent meter), Multimodal Photo &
// PDF preparer, Cherry-Pick Context Assembler, Cross-Provider Peer Review, and
// Multi-provider + 100% offline macOS 26 FoundationModels follow-up engine.

import AppKit
import CryptoKit
import Darwin
import Foundation
import FoundationModels
import ImageIO
import PDFKit

// MARK: - Multimodal Photo & PDF Preparer (Works Across Claude, Gemini, OpenAI, GLM, Ollama & Mac AI)

enum MultimodalAttachmentPreparer {
    static let maxInlinePDFBytes = 18 * 1024 * 1024

    static func prepareFile(at url: URL, mimeHint: String? = nil, existingExtractedText: String? = nil) -> PreparedMultimodalAttachment? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let category = AttachmentCategory.classify(name: name, kind: "file", mimeType: mimeHint)

        // 1. Photos / Images (.png, .jpg, .jpeg, .heic, .webp, .gif) -> Normalized upright JPEG (<=1568px) + Vision OCR
        if category == .image {
            let jpegB64 = encodeImageAsJPEGBase64(at: url, maxPixelSize: 1568)
            let ocr = existingExtractedText ?? AttachmentTextExtractor.extractText(from: url, category: .image, maxChars: 12_000)
            return PreparedMultimodalAttachment(
                fileName: name,
                fileURL: url,
                mimeType: "image/jpeg",
                category: .image,
                fileSize: fileSize,
                jpegBase64: jpegB64,
                pdfBase64: nil,
                renderedPDFPageJPEGsBase64: [],
                extractedText: ocr
            )
        }

        // 2. PDFs -> Native PDF base64 (for Claude & Gemini) + PDFKit extracted text + Rendered visual page JPEGs (for OpenAI / GLM-4V / Ollama)
        if ext == "pdf" {
            let pdfB64: String? = {
                guard fileSize > 0, fileSize <= Int64(maxInlinePDFBytes),
                      let data = try? Data(contentsOf: url) else { return nil }
                return data.base64EncodedString()
            }()
            let extracted = existingExtractedText ?? AttachmentTextExtractor.extractText(from: url, category: .document, maxChars: 32_000)
            let pageImages = renderPDFPagesAsJPEGBase64(at: url, maxPages: 4)
            return PreparedMultimodalAttachment(
                fileName: name,
                fileURL: url,
                mimeType: "application/pdf",
                category: .document,
                fileSize: fileSize,
                jpegBase64: nil,
                pdfBase64: pdfB64,
                renderedPDFPageJPEGsBase64: pageImages,
                extractedText: extracted
            )
        }

        // 3. Text, Code, CSV, Markdown, JSON, etc.
        let text = existingExtractedText ?? AttachmentTextExtractor.extractText(from: url, category: category, maxChars: 24_000)
        return PreparedMultimodalAttachment(
            fileName: name,
            fileURL: url,
            mimeType: mimeHint ?? "application/octet-stream",
            category: category,
            fileSize: fileSize,
            jpegBase64: nil,
            pdfBase64: nil,
            renderedPDFPageJPEGsBase64: [],
            extractedText: text
        )
    }

    static func encodeImageAsJPEGBase64(at url: URL, maxPixelSize: Int = 1568) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else { return nil }
        return jpeg.base64EncodedString()
    }

    static func renderPDFPagesAsJPEGBase64(at url: URL, maxPages: Int = 4) -> [String] {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0 else { return [] }
        var pages: [String] = []
        for idx in 0..<min(doc.pageCount, maxPages) {
            guard let page = doc.page(at: idx) else { continue }
            let img = page.thumbnail(of: NSSize(width: 1100, height: 1450), for: .mediaBox)
            guard let tiff = img.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.80]) else {
                continue
            }
            pages.append(jpeg.base64EncodedString())
        }
        return pages
    }
}

// MARK: - Cherry-Pick Context Assembler

enum CherryPickAssembler {
    static func assemble(
        items: [CherryPickItem],
        vault: VaultStore,
        scrubPrivacy: Bool = false,
        includeTranscribedFileText: Bool = true
    ) -> (
        contextMarkdown: String,
        preparedFiles: [PreparedMultimodalAttachment],
        attachmentRecords: [AttachmentRecord],
        sourceRefs: [ContextSourceRef]
    ) {
        let activeItems = items.filter(\.isIncluded)
        var md = "### Cherry-Picked Source Sections & Attached Files\n\n"
        var sectionNum = 0
        var fileNum = 0
        var preparedFiles: [PreparedMultimodalAttachment] = []
        var attachmentRecords: [AttachmentRecord] = []
        var sourceRefs: [ContextSourceRef] = []
        var seenPaths = Set<String>()

        func maybeScrub(_ s: String) -> String {
            scrubPrivacy ? ClipPrivacyScrubber.scrub(s) : s
        }

        for item in activeItems {
            switch item.kind {
            case .messageExcerpt(let chatId, let chatTitle, let nodeId, let role, let author, let ts):
                let body = maybeScrub(item.editableText.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !body.isEmpty else { continue }
                sectionNum += 1
                let tag = "S\(sectionNum)"
                let dateNote = ts > 0
                    ? " · " + Date(timeIntervalSince1970: Double(ts) / 1000.0).formatted(date: .abbreviated, time: .omitted)
                    : ""
                let speaker = role.uppercased().contains("USER") ? "You" : author
                md += "**[\(tag)] Conversation Excerpt** *(from \"\(chatTitle)\" — said by \(speaker)\(dateNote))*:\n"
                md += "\(body)\n\n"
                sourceRefs.append(ContextSourceRef(
                    tag: tag,
                    kind: .conversationSection,
                    label: chatTitle,
                    originSpeaker: speaker,
                    sourceChatId: chatId,
                    sourceChatTitle: chatTitle,
                    sourceNodeId: nodeId,
                    excerptPreview: String(body.prefix(320)),
                    localFilePath: nil
                ))

            case .codeSnippet(let chatId, let chatTitle, let nodeId, let lang):
                let body = maybeScrub(item.editableText.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !body.isEmpty else { continue }
                sectionNum += 1
                let tag = "S\(sectionNum)"
                md += "**[\(tag)] Code Block (\(lang.isEmpty ? "code" : lang))** *(from \"\(chatTitle)\")*:\n"
                md += "```\(lang)\n\(body)\n```\n\n"
                sourceRefs.append(ContextSourceRef(
                    tag: tag,
                    kind: .codeSnippet,
                    label: "\(lang.isEmpty ? "Code" : lang.uppercased()) · \(chatTitle)",
                    originSpeaker: "Code Snippet",
                    sourceChatId: chatId,
                    sourceChatTitle: chatTitle,
                    sourceNodeId: nodeId,
                    excerptPreview: String(body.prefix(320)),
                    localFilePath: nil
                ))

            case .vaultAttachment(let att, let resolved):
                let snap = vault.fetchSession(id: att.chatId)?.latestSnapshotFolder
                let url = resolved ?? att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: snap)
                attachmentRecords.append(att)
                fileNum += 1
                let tag = "F\(fileNum)"
                let overrideTranscript = item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                var extractedText = overrideTranscript.isEmpty ? (att.extractedText ?? "") : overrideTranscript
                if let url, seenPaths.insert(url.standardizedFileURL.path).inserted,
                   let prep = MultimodalAttachmentPreparer.prepareFile(
                       at: url,
                       mimeHint: att.mimeType,
                       existingExtractedText: extractedText.isEmpty ? nil : extractedText
                   ) {
                    preparedFiles.append(prep)
                    if extractedText.isEmpty { extractedText = prep.extractedText ?? "" }
                }
                let srcKind: ContextSourceKind = att.category == .image ? .photo : (att.name.lowercased().hasSuffix(".pdf") ? .pdf : .file)
                let note = maybeScrub(item.editableText.trimmingCharacters(in: .whitespacesAndNewlines))
                let cleanTranscript = maybeScrub(extractedText.trimmingCharacters(in: .whitespacesAndNewlines))
                md += "- **[\(tag)] Attached \(srcKind.rawValue) `\(att.name)`** *(from \"\(att.chatTitle)\")*"
                if !note.isEmpty { md += " — User note: \(note)" }
                md += "\n"
                if includeTranscribedFileText && !cleanTranscript.isEmpty {
                    let clipped = cleanTranscript.count > 8_000
                        ? String(cleanTranscript.prefix(8_000)) + "\n_(…trimmed \(cleanTranscript.count - 8_000) chars of transcribed text)_"
                        : cleanTranscript
                    md += "  > **Transcribed text from `\(att.name)`:**\n"
                    for line in clipped.components(separatedBy: .newlines) {
                        md += "  > \(line)\n"
                    }
                }
                md += "\n"
                sourceRefs.append(ContextSourceRef(
                    tag: tag,
                    kind: srcKind,
                    label: att.name,
                    originSpeaker: att.chatTitle.isEmpty ? "Vault File" : att.chatTitle,
                    sourceChatId: att.chatId.isEmpty ? nil : att.chatId,
                    sourceChatTitle: att.chatTitle.isEmpty ? nil : att.chatTitle,
                    sourceNodeId: att.messageNodeId.isEmpty ? nil : att.messageNodeId,
                    excerptPreview: String((note.isEmpty ? cleanTranscript : "\(note)\n\(cleanTranscript)").prefix(320)),
                    localFilePath: url?.path
                ))

            case .localMacFile(let url):
                fileNum += 1
                let tag = "F\(fileNum)"
                let overrideTranscript = item.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                var extractedText = overrideTranscript
                let extLower = url.pathExtension.lowercased()
                let cat = AttachmentCategory.classify(name: url.lastPathComponent, kind: "file", mimeType: nil)
                let srcKind: ContextSourceKind = cat == .image ? .photo : (extLower == "pdf" ? .pdf : .file)
                if seenPaths.insert(url.standardizedFileURL.path).inserted,
                   let prep = MultimodalAttachmentPreparer.prepareFile(
                       at: url,
                       existingExtractedText: extractedText.isEmpty ? nil : extractedText
                   ) {
                    preparedFiles.append(prep)
                    if extractedText.isEmpty { extractedText = prep.extractedText ?? "" }
                    attachmentRecords.append(AttachmentRecord(
                        id: "local|\(UUID().uuidString)|\(prep.fileName)",
                        chatId: "", chatTitle: "Mac File", messageNodeId: "",
                        role: "USER", timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
                        zFileId: nil, sourceURL: nil, name: prep.fileName,
                        kind: prep.category == .image ? "image" : (prep.category == .audio ? "audio" : "file"),
                        mimeType: prep.mimeType, declaredSize: prep.fileSize, actualSize: prep.fileSize,
                        sha256: VaultStore.sha256File(at: url), localRelativePath: nil,
                        absoluteOverridePath: url.path, onlineState: .localOnly,
                        offlineState: .userLinked, extractedText: extractedText.isEmpty ? prep.extractedText : extractedText, lastError: nil
                    ))
                }
                let note = maybeScrub(item.editableText.trimmingCharacters(in: .whitespacesAndNewlines))
                let cleanTranscript = maybeScrub(extractedText.trimmingCharacters(in: .whitespacesAndNewlines))
                md += "- **[\(tag)] Attached \(srcKind.rawValue) `\(url.lastPathComponent)`**"
                if !note.isEmpty { md += " — User note: \(note)" }
                md += "\n"
                if includeTranscribedFileText && !cleanTranscript.isEmpty {
                    let clipped = cleanTranscript.count > 8_000
                        ? String(cleanTranscript.prefix(8_000)) + "\n_(…trimmed \(cleanTranscript.count - 8_000) chars of transcribed text)_"
                        : cleanTranscript
                    md += "  > **Transcribed text from `\(url.lastPathComponent)`:**\n"
                    for line in clipped.components(separatedBy: .newlines) {
                        md += "  > \(line)\n"
                    }
                }
                md += "\n"
                sourceRefs.append(ContextSourceRef(
                    tag: tag,
                    kind: srcKind,
                    label: url.lastPathComponent,
                    originSpeaker: "Mac File",
                    sourceChatId: nil,
                    sourceChatTitle: nil,
                    sourceNodeId: nil,
                    excerptPreview: String((note.isEmpty ? cleanTranscript : "\(note)\n\(cleanTranscript)").prefix(320)),
                    localFilePath: url.path
                ))
            }
        }

        if sectionNum == 0 && !preparedFiles.isEmpty {
            md += "Please examine the \(preparedFiles.count) tagged file(s) above.\n\n"
        }
        return (md, preparedFiles, attachmentRecords, sourceRefs)
    }
}

// MARK: - Provenance & Inline Citation Analyzer ("Who Said What & Based on Which Piece")

enum ProvenanceAnalyzer {
    private static let tagRegex = try! NSRegularExpression(pattern: #"\[((?:[SFR]\d+(?:\s*,\s*)?)+)\]"#)
    private static let singleTagRegex = try! NSRegularExpression(pattern: #"[SFR]\d+"#)

    static func buildProvenance(
        providerBadge: String,
        reviewedProvider: String? = nil,
        reviewFocus: String? = nil,
        replyText: String,
        sources: [ContextSourceRef]
    ) -> ResponseProvenance {
        let validTags = Set(sources.map(\.tag))
        guard !sources.isEmpty else {
            return ResponseProvenance(
                providerName: providerBadge,
                reviewedProvider: reviewedProvider,
                reviewFocus: reviewFocus,
                sources: [],
                attributions: []
            )
        }

        // Precompute distinctive terms per source for fallback lexical grounding when a model omits explicit [S1]/[F1] brackets
        let stopWords: Set<String> = [
            "that", "this", "with", "from", "your", "have", "will", "what", "when", "where",
            "which", "their", "there", "about", "would", "could", "should", "into", "more", "than", "also"
        ]
        var termsByTag: [String: Set<String>] = [:]
        for src in sources {
            let combined = "\(src.label) \(src.excerptPreview)".lowercased()
            let toks = Set(
                combined.components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count >= 4 && !stopWords.contains($0) }
            )
            termsByTag[src.tag] = toks
        }

        let paragraphs = replyText
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 18 && !$0.hasPrefix("```") && !$0.hasPrefix("#") }

        var attributions: [ClaimAttribution] = []
        for (idx, para) in paragraphs.prefix(12).enumerated() {
            var cited: [String] = []
            let ns = para as NSString
            for m in tagRegex.matches(in: para, range: NSRange(location: 0, length: ns.length)) {
                let inner = ns.substring(with: m.range(at: 1))
                let innerNS = inner as NSString
                for sub in singleTagRegex.matches(in: inner, range: NSRange(location: 0, length: innerNS.length)) {
                    let t = innerNS.substring(with: sub.range)
                    if validTags.contains(t) && !cited.contains(t) {
                        cited.append(t)
                    }
                }
            }

            // Fallback: match distinctive numbers/identifiers against source previews
            if cited.isEmpty {
                let pToks = Set(
                    para.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                        .filter { $0.count >= 4 && !stopWords.contains($0) }
                )
                if !pToks.isEmpty {
                    let scored = sources.compactMap { src -> (String, Int)? in
                        let overlap = pToks.intersection(termsByTag[src.tag] ?? []).count
                        return overlap >= 2 ? (src.tag, overlap) : nil
                    }.sorted { $0.1 > $1.1 }
                    cited = scored.prefix(2).map(\.0)
                }
            }

            if !cited.isEmpty {
                let cleaned = para
                    .replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-*• "))
                let preview = cleaned.count > 165 ? String(cleaned.prefix(165)) + "…" : cleaned
                attributions.append(ClaimAttribution(
                    id: "claim-\(idx)",
                    statementPreview: preview,
                    citedTags: cited
                ))
            }
        }

        return ResponseProvenance(
            providerName: providerBadge,
            reviewedProvider: reviewedProvider,
            reviewFocus: reviewFocus,
            sources: sources,
            attributions: attributions
        )
    }
}

// MARK: - Plain-Language Conversation Compactor

enum ConversationCompactor {
    struct SourceChat: Sendable {
        let id: String
        let title: String
        let updatedText: String
        let messages: [MessageNode]
    }

    static let preamble =
        "Below is a compacted context from my previous conversation(s). " +
        "Keep every decision, constraint, number, and open thread intact, and continue from where we left off. " +
        "Ask me if any omitted detail is needed instead of guessing."

    static func estimateTokens(_ text: String) -> Int {
        max(1, (text.count + 3) / 4)
    }

    static func estimatePages(_ charCount: Int) -> Int {
        max(1, Int(ceil(Double(max(1, charCount)) / 2_200.0)))
    }

    static func compact(sources: [SourceChat], options: CompactOptions) -> CompactResult {
        var rawTotalChars = 0
        var totalCollapsedDrafts = 0
        var totalOmittedReplies = 0
        var openQuestions: [String] = []
        var referencedFiles: [(chat: String, att: AttachmentRecord)] = []
        var seenFileIds = Set<String>()

        var body = ""
        let isMulti = sources.count > 1

        for src in sources {
            for m in src.messages {
                rawTotalChars += m.text.count + m.thinking.count + m.toolsSummary.count
                for tc in m.toolCalls {
                    rawTotalChars += (tc.argumentsJSON?.count ?? 0) + (tc.resultsJSON?.count ?? 0)
                }
                if options.includeAttachmentNotes {
                    for a in m.attachments {
                        if !options.selectedAttachmentIds.isEmpty && !options.selectedAttachmentIds.contains(a.id) {
                            continue
                        }
                        if seenFileIds.insert(a.id).inserted {
                            referencedFiles.append((src.title, a))
                        }
                    }
                }
            }

            let part = renderSingleChat(src, options: options)
            body += part.markdown
            totalCollapsedDrafts += part.collapsedDrafts
            totalOmittedReplies += part.omittedReplies

            if options.includeUnansweredQuestions {
                appendTrailingOpenQuestions(from: src, into: &openQuestions)
            }
        }

        if options.includeAttachmentNotes && !referencedFiles.isEmpty {
            body += "### Attached files in play\n\n"
            for (idx, entry) in referencedFiles.enumerated() {
                let a = entry.att
                let status = a.isAvailableOffline ? "Saved on Mac" : "Website link expired"
                let chatPrefix = isMulti ? "[\(entry.chat)] " : ""
                let sizeText = ByteCountFormatter.string(fromByteCount: max(a.actualSize, a.declaredSize), countStyle: .file)
                body += "- **\(idx + 1). \(chatPrefix)\(a.name)** (\(a.category.rawValue), \(sizeText), \(status))"
                if let rel = a.localRelativePath {
                    body += " — `\(rel)`"
                }
                if let ext = a.extractedText, !ext.isEmpty {
                    let preview = String(ext.replacingOccurrences(of: "\n", with: " ").prefix(360))
                    body += "\n  > Excerpt: \(preview)\(ext.count > 360 ? "…" : "")"
                }
                body += "\n"
            }
            body += "\n"
        }

        if options.includeUnansweredQuestions && !openQuestions.isEmpty {
            body += "### Still unanswered\n\n"
            for q in openQuestions {
                body += "- \(q)\n"
            }
            body += "\n"
        }

        let assembled = "# Compacted Conversation Context\n\n\(preamble)\n\n---\n\n\(body)"
        let compChars = assembled.count
        let origChars = max(rawTotalChars, compChars)

        return CompactResult(
            markdown: assembled,
            originalCharacters: origChars,
            compactedCharacters: compChars,
            originalPagesEstimate: estimatePages(origChars),
            compactedPagesEstimate: estimatePages(compChars),
            estimatedTokens: estimateTokens(assembled),
            collapsedDraftCount: totalCollapsedDrafts,
            omittedReplyCount: totalOmittedReplies
        )
    }

    private static func renderSingleChat(
        _ chat: SourceChat,
        options: CompactOptions
    ) -> (markdown: String, collapsedDrafts: Int, omittedReplies: Int) {
        var md = "## \(chat.title)\(chat.updatedText.isEmpty ? "" : " — \(chat.updatedText)") (\(chat.messages.count) messages)\n\n"
        var collapsedDrafts = 0
        var omittedReplies = 0

        switch options.level {
        case .cleanFullCopy:
            for (idx, m) in chat.messages.enumerated() {
                if !options.keepAllUserQuestions && m.isUser && idx < max(0, chat.messages.count - 4) { continue }
                let text = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                md += "**\(idx + 1). \(m.isUser ? "Me" : m.modelOrProvider):**\n\(text)\n\n"
            }
            return (md, 0, 0)

        case .keyTakeaways:
            if options.keepAllUserQuestions {
                md += "### My questions & decisions\n\n"
                var uNum = 0
                for m in chat.messages where m.isUser {
                    let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { continue }
                    uNum += 1
                    md += "**\(uNum).** \(trimDisclosed(t, limit: 1_400))\n\n"
                }
            }

            let assistantMsgs = chat.messages.filter { !$0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let finalReply = assistantMsgs.last {
                omittedReplies = max(0, assistantMsgs.count - 1)
                md += "### Final outcome\n\n"
                md += "\(trimDisclosed(finalReply.text.trimmingCharacters(in: .whitespacesAndNewlines), limit: 3_600))\n\n"
            }

            let fences = extractAllCodeFences(from: chat.messages)
            let deduped = options.collapseOlderDrafts ? collapseRevisedFences(fences) : (kept: fences, collapsed: 0)
            collapsedDrafts = deduped.collapsed
            let latestFences = Array(deduped.kept.suffix(8))
            if !latestFences.isEmpty {
                md += "### Latest code & working drafts"
                if collapsedDrafts > 0 {
                    md += " (\(collapsedDrafts) earlier draft revision\(collapsedDrafts == 1 ? "" : "s") collapsed)"
                }
                md += "\n\n"
                for block in latestFences {
                    md += "```\(block.lang)\n\(trimDisclosed(block.code, limit: 3_800))\n```\n\n"
                }
            }
            return (md, collapsedDrafts, omittedReplies)

        case .smartBalance:
            let assistantIndices = chat.messages.indices.filter { !chat.messages[$0].isUser }
            let recentAssistantSet = Set(assistantIndices.suffix(5))
            let codeAssistantIndices = assistantIndices.filter { chat.messages[$0].text.contains("```") }
            let keptAssistantSet = recentAssistantSet.union(codeAssistantIndices.suffix(6))
            omittedReplies = max(0, assistantIndices.count - keptAssistantSet.count)

            var supersededCodes = Set<String>()
            if options.collapseOlderDrafts {
                let allFences = extractAllCodeFences(from: chat.messages)
                let dedup = collapseRevisedFences(allFences)
                collapsedDrafts = dedup.collapsed
                let survivingCodes = Set(dedup.kept.map(\.code))
                for f in allFences where !survivingCodes.contains(f.code) {
                    supersededCodes.insert(f.code)
                }
            }

            md += "### Key conversation flow\n\n"
            for i in chat.messages.indices {
                let m = chat.messages[i]
                if m.isUser {
                    guard options.keepAllUserQuestions || i >= max(0, chat.messages.count - 8) else { continue }
                    let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { continue }
                    md += "**Me:** \(trimDisclosed(t, limit: 1_500))\n\n"
                } else if keptAssistantSet.contains(i) {
                    var replyText = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !supersededCodes.isEmpty {
                        replyText = replaceSupersededFences(in: replyText, superseded: supersededCodes)
                    }
                    guard !replyText.isEmpty else { continue }
                    let isLast = i == assistantIndices.last
                    let label = isLast ? " *(latest answer)*" : ""
                    md += "**\(m.modelOrProvider)\(label):**\n\(trimDisclosed(replyText, limit: 5_000))\n\n"
                }
            }
            if omittedReplies > 0 {
                md += "_(\(omittedReplies) earlier intermediate repl\(omittedReplies == 1 ? "y" : "ies") omitted — preserved in full inside your Mac Vault.)_\n\n"
            }
            return (md, collapsedDrafts, omittedReplies)
        }
    }

    struct CodeBlock: Equatable {
        let lang: String
        let code: String
        let signatureTokens: Set<String>
    }

    static func splitMarkdownSegments(_ text: String) -> [(text: String, isCode: Bool, language: String)] {
        guard !text.isEmpty else { return [] }
        let parts = text.components(separatedBy: "```")
        var segments: [(String, Bool, String)] = []
        for (idx, raw) in parts.enumerated() {
            let isCode = (idx % 2 == 1)
            if isCode {
                var lang = ""
                var body = raw
                if let nl = raw.firstIndex(of: "\n") {
                    let firstLine = raw[..<nl].trimmingCharacters(in: .whitespacesAndNewlines)
                    if firstLine.count <= 24 && !firstLine.contains(" ") {
                        lang = firstLine
                        body = String(raw[raw.index(after: nl)...])
                    }
                }
                let trimmed = body.trimmingCharacters(in: CharacterSet.newlines)
                if !trimmed.isEmpty {
                    segments.append((trimmed, true, lang))
                }
            } else if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append((raw, false, ""))
            }
        }
        return segments
    }

    private static func extractAllCodeFences(from messages: [MessageNode]) -> [CodeBlock] {
        var out: [CodeBlock] = []
        for m in messages {
            for seg in splitMarkdownSegments(m.text) where seg.isCode {
                let toks = Set(
                    seg.text.components(separatedBy: CharacterSet.alphanumerics.inverted)
                        .filter { $0.count >= 4 }
                        .prefix(120)
                )
                out.append(CodeBlock(lang: seg.language, code: seg.text, signatureTokens: toks))
            }
        }
        return out
    }

    private static func collapseRevisedFences(_ blocks: [CodeBlock]) -> (kept: [CodeBlock], collapsed: Int) {
        guard blocks.count > 1 else { return (blocks, 0) }
        var keptReversed: [CodeBlock] = []
        var collapsed = 0
        for candidate in blocks.reversed() {
            let isSuperseded = keptReversed.contains { newer in
                if newer.code == candidate.code { return true }
                guard newer.lang == candidate.lang || newer.lang.isEmpty || candidate.lang.isEmpty else { return false }
                guard candidate.signatureTokens.count >= 6, newer.signatureTokens.count >= 6 else { return false }
                let inter = candidate.signatureTokens.intersection(newer.signatureTokens).count
                let smaller = min(candidate.signatureTokens.count, newer.signatureTokens.count)
                return Double(inter) / Double(smaller) >= 0.58
            }
            if isSuperseded {
                collapsed += 1
            } else {
                keptReversed.append(candidate)
            }
        }
        return (keptReversed.reversed(), collapsed)
    }

    private static func replaceSupersededFences(in text: String, superseded: Set<String>) -> String {
        let segs = splitMarkdownSegments(text)
        var out = ""
        for s in segs {
            if s.isCode {
                if superseded.contains(s.text) {
                    out += "_(earlier code draft superseded by newer version below)_\n\n"
                } else {
                    out += "```\(s.language)\n\(s.text)\n```\n\n"
                }
            } else {
                out += s.text + "\n"
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendTrailingOpenQuestions(from chat: SourceChat, into list: inout [String]) {
        var trailing: [String] = []
        for m in chat.messages.reversed() {
            if !m.isUser { break }
            let clean = m.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            if !clean.isEmpty { trailing.insert(clean, at: 0) }
            if trailing.count >= 3 { break }
        }
        for q in trailing {
            let clipped = q.count > 260 ? String(q.prefix(260)) + "…" : q
            list.append("\"\(clipped)\" — unanswered at the end of \"\(chat.title)\"")
        }
    }

    private static func trimDisclosed(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(kept)\n\n_(…trimmed \(text.count - limit) characters — full copy saved in your Mac Vault)_"
    }
}

// MARK: - Ad-Hoc Safe Encrypted Secret Store (Avoids -34018 Keychain Entitlement Trap)

enum LocalSecretVault {
    private static var appDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ZaiChatRecovery", isDirectory: true)
    }

    private static var keyFile: URL { appDir.appendingPathComponent(".vault.key") }
    private static var secretsFile: URL { appDir.appendingPathComponent("provider-secrets.enc") }
    private static var settingsFile: URL { appDir.appendingPathComponent("provider-settings.json") }

    private static func loadOrCreateSymmetricKey() throws -> SymmetricKey {
        let fm = FileManager.default
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: keyFile.path),
           let raw = try? Data(contentsOf: keyFile), raw.count == 32 {
            return SymmetricKey(data: raw)
        }
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        try keyData.write(to: keyFile, options: .atomic)
        chmod(keyFile.path, S_IRUSR | S_IWUSR)
        return key
    }

    static func saveAPIKey(_ value: String, for provider: FollowUpProviderKind) {
        var map = loadAllKeys()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            map.removeValue(forKey: provider.rawValue)
        } else {
            map[provider.rawValue] = trimmed
        }
        guard let key = try? loadOrCreateSymmetricKey(),
              let plain = try? JSONEncoder().encode(map),
              let sealed = try? AES.GCM.seal(plain, using: key),
              let combined = sealed.combined else { return }
        try? combined.write(to: secretsFile, options: .atomic)
        chmod(secretsFile.path, S_IRUSR | S_IWUSR)
    }

    static func apiKey(for provider: FollowUpProviderKind) -> String {
        loadAllKeys()[provider.rawValue] ?? ""
    }

    private static func loadAllKeys() -> [String: String] {
        guard let key = try? loadOrCreateSymmetricKey(),
              let combined = try? Data(contentsOf: secretsFile),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key),
              var map = try? JSONDecoder().decode([String: String].self, from: plain) else {
            return [:]
        }
        // Migrate legacy "Google Gemini" rawValue key seamlessly
        if let legacy = map["Google Gemini"], map[FollowUpProviderKind.gemini.rawValue] == nil {
            map[FollowUpProviderKind.gemini.rawValue] = legacy
        }
        return map
    }

    static func loadProviderSettings() -> ProviderSettings {
        guard let data = try? Data(contentsOf: settingsFile),
              let cfg = try? JSONDecoder().decode(ProviderSettings.self, from: data) else {
            return ProviderSettings()
        }
        return cfg
    }

    static func saveProviderSettings(_ settings: ProviderSettings) {
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(settings) {
            try? data.write(to: settingsFile, options: .atomic)
        }
    }
}

// MARK: - Multi-Provider Multimodal AI & Cross-Provider Peer Review Service

enum FollowUpService {
    struct ReplyOutcome: Sendable {
        let replyText: String
        let providerBadge: String
        let openedInBrowserOnly: Bool
        var provenance: ResponseProvenance? = nil
    }

    static var isAppleOnDeviceAIAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        return false
    }

    /// Suggests a different AI provider than the one that authored `originalProviderBadge` for an independent Second Opinion.
    static func suggestReviewerProvider(for originalProviderBadge: String, preferred: FollowUpProviderKind) -> FollowUpProviderKind {
        let lower = originalProviderBadge.lowercased()
        func wroteOriginal(_ kind: FollowUpProviderKind) -> Bool {
            switch kind {
            case .zaiAPI, .zaiWeb:
                return lower.contains("glm") || lower.contains("z.ai")
            case .anthropic:
                return lower.contains("claude") || lower.contains("anthropic")
            case .openAI:
                return lower.contains("openai") || lower.contains("gpt")
            case .gemini, .geminiWeb:
                return lower.contains("gemini")
            case .appleLocal:
                return lower.contains("mac ai") || lower.contains("on-device")
            case .ollamaLocal:
                return lower.contains("local (") || lower.contains("ollama")
            case .zcode:
                return lower.contains("zcode")
            case .openAICompatible:
                return false
            }
        }

        if !wroteOriginal(preferred) {
            return preferred
        }
        // Pick the best configured alternative
        let configuredOrder: [FollowUpProviderKind] = [.anthropic, .openAI, .gemini, .zaiAPI, .zcode, .appleLocal, .ollamaLocal, .geminiWeb, .zaiWeb]
        for candidate in configuredOrder where !wroteOriginal(candidate) {
            if candidate == .appleLocal && isAppleOnDeviceAIAvailable { return candidate }
            if candidate.requiresAPIKey && !LocalSecretVault.apiKey(for: candidate).isEmpty { return candidate }
            if candidate == .zaiWeb { return candidate }
        }
        return .appleLocal
    }

    static func askFollowUp(
        chatId: String,
        chatTitle: String,
        historyMessages: [MessageNode],
        userQuestion: String,
        provider: FollowUpProviderKind,
        settings: ProviderSettings,
        multimodalFiles: [PreparedMultimodalAttachment] = [],
        compactOptions: CompactOptions = CompactOptions()
    ) async throws -> ReplyOutcome {
        let source = ConversationCompactor.SourceChat(
            id: chatId,
            title: chatTitle,
            updatedText: "",
            messages: historyMessages
        )
        let compacted = ConversationCompactor.compact(sources: [source], options: compactOptions)
        var refs: [ContextSourceRef] = [
            ContextSourceRef(
                tag: "S1",
                kind: .conversationSection,
                label: chatTitle,
                originSpeaker: "\(historyMessages.count) turns",
                sourceChatId: chatId,
                sourceChatTitle: chatTitle,
                sourceNodeId: historyMessages.last?.nodeId,
                excerptPreview: String(compacted.markdown.suffix(300)),
                localFilePath: nil
            )
        ]
        for (idx, file) in multimodalFiles.enumerated() {
            let fKind: ContextSourceKind = file.category == .image ? .photo : (file.mimeType == "application/pdf" ? .pdf : .file)
            refs.append(ContextSourceRef(
                tag: "F\(idx + 1)",
                kind: fKind,
                label: file.fileName,
                originSpeaker: "Attached File",
                sourceChatId: chatId,
                sourceChatTitle: chatTitle,
                sourceNodeId: nil,
                excerptPreview: String((file.extractedText ?? "").prefix(280)),
                localFilePath: file.fileURL.path
            ))
        }
        let citationInstruction = refs.count > 1
            ? "\n\nWhen referencing an attached file (`[F1]`, `[F2]`…) or the prior conversation (`[S1]`), cite its tag inline (e.g. `[F1]`) so the user sees which piece backs each statement."
            : ""
        var out = try await dispatchMultimodalQuery(
            systemContext: compacted.markdown + citationInstruction,
            userPrompt: userQuestion,
            attachments: multimodalFiles,
            provider: provider,
            settings: settings
        )
        out.provenance = ProvenanceAnalyzer.buildProvenance(
            providerBadge: out.providerBadge,
            replyText: out.replyText,
            sources: refs
        )
        return out
    }

    /// Sends cherry-picked pieces from any conversation(s) + photos/PDFs/files to any chosen provider with explicit `[S#]` / `[F#]` provenance tags.
    static func askCherryPicked(
        assembledContextMarkdown: String,
        preparedFiles: [PreparedMultimodalAttachment],
        sourceRefs: [ContextSourceRef] = [],
        userQuestion: String,
        provider: FollowUpProviderKind,
        settings: ProviderSettings,
        targetZCodeProject: ZCodeProjectSummary? = nil
    ) async throws -> ReplyOutcome {
        let systemPrompt = """
        You are answering the user's question based on hand-picked excerpts (`[S1]`, `[S2]`…) and attached photos/PDFs/files (`[F1]`, `[F2]`…) from their conversations.
        1. Cite the exact source tag inline (such as `[S1]`, `[F1]`, `[S2, F1]`) right beside each fact, figure, quote, or conclusion derived from that piece.
        2. When comparing what different earlier speakers or AI models said across `[S1]`, `[S2]`, etc., name who said what clearly.
        3. Say honestly if any detail is not supported by the provided pieces.

        \(assembledContextMarkdown)
        """
        var out = try await dispatchMultimodalQuery(
            systemContext: systemPrompt,
            userPrompt: userQuestion,
            attachments: preparedFiles,
            provider: provider,
            settings: settings,
            targetZCodeProject: targetZCodeProject
        )
        out.provenance = ProvenanceAnalyzer.buildProvenance(
            providerBadge: out.providerBadge,
            replyText: out.replyText,
            sources: sourceRefs
        )
        return out
    }

    /// Has one AI service provider review, fact-check, or improve a response produced by another provider, recording full provenance.
    static func reviewResponse(
        target: PeerReviewTarget,
        reviewer: FollowUpProviderKind,
        focus: PeerReviewFocus,
        customQuestion: String,
        preparedFiles: [PreparedMultimodalAttachment],
        extraSourceRefs: [ContextSourceRef] = [],
        settings: ProviderSettings
    ) async throws -> ReplyOutcome {
        let originalQuestion = target.questionNode?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "(See conversation context)"
        let originalAuthor = target.assistantNode.modelOrProvider.isEmpty ? "Original AI" : target.assistantNode.modelOrProvider
        let originalReply = target.assistantNode.text.trimmingCharacters(in: .whitespacesAndNewlines)

        var refs: [ContextSourceRef] = []
        if let qNode = target.questionNode, !qNode.text.isEmpty {
            refs.append(ContextSourceRef(
                tag: "S1",
                kind: .conversationSection,
                label: "Prompt in \(target.chatTitle)",
                originSpeaker: "You",
                sourceChatId: target.chatId,
                sourceChatTitle: target.chatTitle,
                sourceNodeId: qNode.nodeId,
                excerptPreview: String(qNode.text.prefix(300)),
                localFilePath: nil
            ))
        }
        refs.append(ContextSourceRef(
            tag: "R1",
            kind: .reviewedResponse,
            label: "Response by \(originalAuthor)",
            originSpeaker: originalAuthor,
            sourceChatId: target.chatId,
            sourceChatTitle: target.chatTitle,
            sourceNodeId: target.assistantNode.nodeId,
            excerptPreview: String(originalReply.prefix(320)),
            localFilePath: nil
        ))
        for existingRef in extraSourceRefs where !refs.contains(where: { $0.tag == existingRef.tag }) {
            refs.append(existingRef)
        }
        for (idx, file) in preparedFiles.enumerated() {
            let tag = "F\(idx + 1)"
            if refs.contains(where: { $0.tag == tag }) { continue }
            let fKind: ContextSourceKind = file.category == .image ? .photo : (file.mimeType == "application/pdf" ? .pdf : .file)
            refs.append(ContextSourceRef(
                tag: tag,
                kind: fKind,
                label: file.fileName,
                originSpeaker: "Attached \(fKind.rawValue)",
                sourceChatId: target.chatId,
                sourceChatTitle: target.chatTitle,
                sourceNodeId: nil,
                excerptPreview: String((file.extractedText ?? "").prefix(280)),
                localFilePath: file.fileURL.path
            ))
        }

        let systemContext = """
        You are providing an independent peer review ("Second Opinion") of response `[R1]` written by "\(originalAuthor)" inside "\(target.chatTitle)".
        \(focus.promptInstruction)
        Cite `[R1]` when quoting or critiquing "\(originalAuthor)"'s response, and cite `[S1]` or `[F1]`, `[F2]`… when referencing the user's prompt, excerpts, photos, or PDFs so the user sees clearly what "\(originalAuthor)" said versus what the source files/excerpts show.
        """

        var reviewPrompt = """
        ### [S1] Original Question / Prompt
        \(originalQuestion)

        ---

        ### [R1] Response from \(originalAuthor) (To Review)
        \(originalReply)
        """

        let trimmedCustom = customQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            reviewPrompt += "\n\n---\n\n### Specific Review Request\n\(trimmedCustom)"
        }

        let outcome = try await dispatchMultimodalQuery(
            systemContext: systemContext,
            userPrompt: reviewPrompt,
            attachments: preparedFiles,
            provider: reviewer,
            settings: settings
        )
        let combinedBadge = "\(outcome.providerBadge) · Reviewing \(originalAuthor)"
        let prov = ProvenanceAnalyzer.buildProvenance(
            providerBadge: outcome.providerBadge,
            reviewedProvider: originalAuthor,
            reviewFocus: focus.rawValue,
            replyText: outcome.replyText,
            sources: refs
        )
        return ReplyOutcome(
            replyText: outcome.replyText,
            providerBadge: combinedBadge,
            openedInBrowserOnly: outcome.openedInBrowserOnly,
            provenance: prov
        )
    }

    // MARK: - Unified Multimodal Dispatcher (Photos + PDFs + Extracted Text Across All Providers)

    static func dispatchMultimodalQuery(
        systemContext: String,
        userPrompt: String,
        attachments: [PreparedMultimodalAttachment],
        provider: FollowUpProviderKind,
        settings: ProviderSettings,
        targetZCodeProject: ZCodeProjectSummary? = nil
    ) async throws -> ReplyOutcome {
        let textFileDigest = buildExtractedFilesTextDigest(attachments)

        switch provider {
        case .zcode:
            let fullContext = textFileDigest.isEmpty ? systemContext : "\(systemContext)\n\n\(textFileDigest)"
            let handoff = try await ZCodeContinuityService.continueInZCode(
                title: String(userPrompt.prefix(64)),
                systemContext: fullContext,
                userPrompt: userPrompt,
                attachments: attachments,
                targetProject: targetZCodeProject,
                backupRoot: VaultStore.defaultBackupRootURL
            )
            return ReplyOutcome(
                replyText: handoff.summaryMessage,
                providerBadge: handoff.usedCLI ? "ZCode CLI" : "ZCode.app Handoff",
                openedInBrowserOnly: !handoff.usedCLI
            )

        case .zaiWeb:
            var pastePackage = "\(systemContext)\n\n"
            if !textFileDigest.isEmpty {
                pastePackage += "\(textFileDigest)\n\n"
            }
            pastePackage += "---\n\n### Question\n\n\(userPrompt)"
            let finalPastePackage = pastePackage
            let urlsToReveal = attachments.map(\.fileURL)
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(finalPastePackage, forType: .string)
                if !urlsToReveal.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(urlsToReveal)
                }
                NSWorkspace.shared.open(BrowserAuth.chatZaiHome)
            }
            let fileHint = urlsToReveal.isEmpty
                ? ""
                : " Also highlighted \(urlsToReveal.count) file(s) in Finder so you can drag them right into chat.z.ai."
            return ReplyOutcome(
                replyText: "Copied your context + question to the clipboard and opened chat.z.ai in \(BrowserAuth.systemDefaultBrowserName()). Press ⌘V there to continue!\(fileHint)",
                providerBadge: "chat.z.ai Handoff",
                openedInBrowserOnly: true
            )

        case .appleLocal:
            guard isAppleOnDeviceAIAvailable else {
                throw NSError(
                    domain: "FollowUpService",
                    code: 503,
                    userInfo: [NSLocalizedDescriptionKey: "Apple On-Device AI is not currently enabled on this Mac. Enable Apple Intelligence in System Settings, or pick Claude, OpenAI, Gemini, Local Ollama, or chat.z.ai."]
                )
            }
            let combinedContext = String((systemContext + "\n\n" + textFileDigest).suffix(11_000))
            let session = LanguageModelSession(
                instructions: "Answer clearly, accurately, and concisely using the provided conversation excerpts and extracted photo/PDF contents."
            )
            let prompt = """
            \(combinedContext)

            ---
            Request:
            \(userPrompt)
            """
            let response = try await session.respond(to: prompt)
            return ReplyOutcome(
                replyText: response.content.trimmingCharacters(in: .whitespacesAndNewlines),
                providerBadge: "On-Device Mac AI",
                openedInBrowserOnly: false
            )

        case .ollamaLocal:
            let base = settings.ollamaBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let url = URL(string: "\(base)/api/chat")!
            let imagesB64 = attachments.flatMap { att -> [String] in
                if let j = att.jpegBase64 { return [j] }
                return att.renderedPDFPageJPEGsBase64
            }
            let fullUserText = textFileDigest.isEmpty ? userPrompt : "\(textFileDigest)\n\n---\n\n\(userPrompt)"
            var userMsg: [String: Any] = ["role": "user", "content": fullUserText]
            if !imagesB64.isEmpty { userMsg["images"] = imagesB64 }

            let payload: [String: Any] = [
                "model": settings.ollamaModel,
                "stream": false,
                "messages": [
                    ["role": "system", "content": systemContext],
                    userMsg
                ]
            ]
            do {
                let reply = try await postJSON(url: url, headers: [:], payload: payload) { json in
                    ((json["message"] as? [String: Any])?["content"] as? String)
                        ?? (((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String)
                }
                return ReplyOutcome(replyText: reply, providerBadge: "Local (\(settings.ollamaModel))", openedInBrowserOnly: false)
            } catch {
                // Graceful fallback if local Ollama model is text-only and rejected `images`
                if !imagesB64.isEmpty {
                    let fallbackPayload: [String: Any] = [
                        "model": settings.ollamaModel,
                        "stream": false,
                        "messages": [
                            ["role": "system", "content": systemContext],
                            ["role": "user", "content": fullUserText]
                        ]
                    ]
                    let reply = try await postJSON(url: url, headers: [:], payload: fallbackPayload) { json in
                        ((json["message"] as? [String: Any])?["content"] as? String)
                    }
                    return ReplyOutcome(replyText: reply, providerBadge: "Local (\(settings.ollamaModel))", openedInBrowserOnly: false)
                }
                throw error
            }

        case .anthropic:
            let key = LocalSecretVault.apiKey(for: .anthropic)
            guard !key.isEmpty else { throw missingKeyError("Anthropic (Claude)") }
            let url = URL(string: "https://api.anthropic.com/v1/messages")!

            var contentBlocks: [[String: Any]] = []
            for att in attachments {
                if let pdfB64 = att.pdfBase64 {
                    contentBlocks.append([
                        "type": "document",
                        "source": [
                            "type": "base64",
                            "media_type": "application/pdf",
                            "data": pdfB64
                        ]
                    ])
                } else if let jpgB64 = att.jpegBase64 {
                    contentBlocks.append([
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": jpgB64
                        ]
                    ])
                } else if let text = att.extractedText, !text.isEmpty {
                    contentBlocks.append([
                        "type": "text",
                        "text": "Attached file `\(att.fileName)`:\n\(text)"
                    ])
                }
            }
            contentBlocks.append(["type": "text", "text": userPrompt])

            let payload: [String: Any] = [
                "model": settings.anthropicModel,
                "max_tokens": 4096,
                "system": systemContext,
                "messages": [
                    ["role": "user", "content": contentBlocks]
                ]
            ]
            let headers = [
                "x-api-key": key,
                "anthropic-version": "2023-06-01"
            ]
            let reply = try await postJSON(url: url, headers: headers, payload: payload) { json in
                if let content = json["content"] as? [[String: Any]] {
                    return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
                return nil
            }
            return ReplyOutcome(replyText: reply, providerBadge: "Claude (\(settings.anthropicModel))", openedInBrowserOnly: false)

        case .geminiWeb:
            var pastePackage = "\(systemContext)\n\n"
            if !textFileDigest.isEmpty {
                pastePackage += "\(textFileDigest)\n\n"
            }
            pastePackage += "---\n\n### Question\n\n\(userPrompt)"
            let finalPastePackage = pastePackage
            let urlsToReveal = attachments.map(\.fileURL)
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(finalPastePackage, forType: .string)
                if !urlsToReveal.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(urlsToReveal)
                }
                if let url = URL(string: "https://gemini.google.com/app") {
                    NSWorkspace.shared.open(url)
                }
            }
            let fileHint = urlsToReveal.isEmpty
                ? ""
                : " Also highlighted \(urlsToReveal.count) file(s) in Finder so you can drop them straight into Gemini."
            return ReplyOutcome(
                replyText: "Copied your context + question to the clipboard and opened gemini.google.com (no API key needed!). Press ⌘V in Gemini, or open the built-in Gemini Web Companion (⇧⌘G) to inject prompts & save Gemini's reply straight back to your Vault!\(fileHint)",
                providerBadge: "Gemini Web",
                openedInBrowserOnly: true
            )

        case .gemini:
            let key = LocalSecretVault.apiKey(for: .gemini)
            guard !key.isEmpty else { throw missingGeminiKeyError() }
            let escapedModel = settings.geminiModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? settings.geminiModel
            let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(escapedModel):generateContent?key=\(key)")!

            var parts: [[String: Any]] = []
            for att in attachments {
                if let pdfB64 = att.pdfBase64 {
                    parts.append([
                        "inline_data": [
                            "mime_type": "application/pdf",
                            "data": pdfB64
                        ]
                    ])
                } else if let jpgB64 = att.jpegBase64 {
                    parts.append([
                        "inline_data": [
                            "mime_type": "image/jpeg",
                            "data": jpgB64
                        ]
                    ])
                } else if let text = att.extractedText, !text.isEmpty {
                    parts.append(["text": "Attached file `\(att.fileName)`:\n\(text)"])
                }
            }
            parts.append(["text": userPrompt])

            let payload: [String: Any] = [
                "systemInstruction": ["parts": [["text": systemContext]]],
                "contents": [
                    ["role": "user", "parts": parts]
                ]
            ]
            let reply = try await postJSON(url: url, headers: [:], payload: payload) { json in
                if let cands = json["candidates"] as? [[String: Any]],
                   let content = cands.first?["content"] as? [String: Any],
                   let rParts = content["parts"] as? [[String: Any]] {
                    return rParts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
                return nil
            }
            return ReplyOutcome(replyText: reply, providerBadge: "Gemini (\(settings.geminiModel))", openedInBrowserOnly: false)

        case .openAI:
            let key = LocalSecretVault.apiKey(for: .openAI)
            guard !key.isEmpty else { throw missingKeyError("OpenAI") }
            let url = URL(string: "https://api.openai.com/v1/chat/completions")!
            let reply = try await callOpenAICompatibleMultimodal(
                url: url, apiKey: key, model: settings.openAIModel,
                systemContext: systemContext, userQuestion: userPrompt,
                attachments: attachments, textDigest: textFileDigest
            )
            return ReplyOutcome(replyText: reply, providerBadge: "OpenAI (\(settings.openAIModel))", openedInBrowserOnly: false)

        case .zaiAPI:
            let key = LocalSecretVault.apiKey(for: .zaiAPI)
            guard !key.isEmpty else { throw missingKeyError("Z.ai GLM API") }
            let url = URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions")!
            let hasVisuals = attachments.contains { $0.jpegBase64 != nil || !$0.renderedPDFPageJPEGsBase64.isEmpty }
            let effectiveModel = (hasVisuals && settings.zaiModel == "glm-4-plus") ? "glm-4v-plus" : settings.zaiModel
            let reply = try await callOpenAICompatibleMultimodal(
                url: url, apiKey: key, model: effectiveModel,
                systemContext: systemContext, userQuestion: userPrompt,
                attachments: attachments, textDigest: textFileDigest
            )
            return ReplyOutcome(replyText: reply, providerBadge: "Z.ai (\(effectiveModel))", openedInBrowserOnly: false)

        case .openAICompatible:
            let key = LocalSecretVault.apiKey(for: .openAICompatible)
            let base = settings.customBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            guard let url = URL(string: "\(base)/chat/completions") else {
                throw NSError(domain: "FollowUpService", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid custom API base URL in Settings."])
            }
            let reply = try await callOpenAICompatibleMultimodal(
                url: url, apiKey: key, model: settings.customModel,
                systemContext: systemContext, userQuestion: userPrompt,
                attachments: attachments, textDigest: textFileDigest
            )
            return ReplyOutcome(replyText: reply, providerBadge: settings.customModel, openedInBrowserOnly: false)
        }
    }

    private static func buildExtractedFilesTextDigest(_ attachments: [PreparedMultimodalAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        var out = "### Attached Files & Extracted Contents\n\n"
        for (idx, att) in attachments.enumerated() {
            let sz = ByteCountFormatter.string(fromByteCount: att.fileSize, countStyle: .file)
            out += "#### \(idx + 1). \(att.fileName) (\(att.category.rawValue), \(sz))\n"
            if let text = att.extractedText, !text.isEmpty {
                out += "\(text)\n\n"
            } else {
                out += "_(Visual attachment included directly.)_\n\n"
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let missingGeminiKeyErrorCode = 4011

    static func isMissingGeminiKeyError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "FollowUpService" && ns.code == missingGeminiKeyErrorCode
    }

    private static func missingGeminiKeyError() -> NSError {
        NSError(
            domain: "FollowUpService",
            code: missingGeminiKeyErrorCode,
            userInfo: [NSLocalizedDescriptionKey: "Connect Google Gemini in 2 clicks (Free AI Studio key auto-detected from clipboard) or use Signed-In Gemini Web with no API key."]
        )
    }

    private static func missingKeyError(_ name: String) -> NSError {
        NSError(
            domain: "FollowUpService",
            code: 401,
            userInfo: [NSLocalizedDescriptionKey: "No API key saved for \(name) yet. Add it in Settings (⌘,), or pick \"On This Mac (Private)\" or \"Continue on chat.z.ai\" which need no key."]
        )
    }

    private static func callOpenAICompatibleMultimodal(
        url: URL,
        apiKey: String,
        model: String,
        systemContext: String,
        userQuestion: String,
        attachments: [PreparedMultimodalAttachment],
        textDigest: String
    ) async throws -> String {
        var headers: [String: String] = [:]
        if !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }

        let visualJPEGs: [String] = attachments.flatMap { att -> [String] in
            if let jpg = att.jpegBase64 { return [jpg] }
            return att.renderedPDFPageJPEGsBase64
        }
        let combinedText = textDigest.isEmpty ? userQuestion : "\(textDigest)\n\n---\n\n\(userQuestion)"

        if !visualJPEGs.isEmpty {
            var contentArray: [[String: Any]] = [
                ["type": "text", "text": combinedText]
            ]
            for b64 in visualJPEGs.prefix(8) {
                contentArray.append([
                    "type": "image_url",
                    "image_url": ["url": "data:image/jpeg;base64,\(b64)"]
                ])
            }
            let visionPayload: [String: Any] = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemContext],
                    ["role": "user", "content": contentArray]
                ]
            ]
            do {
                return try await postJSON(url: url, headers: headers, payload: visionPayload) { json in
                    ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
                }
            } catch {
                // Fallback to text-digest payload if endpoint/model is text-only
            }
        }

        let textPayload: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemContext],
                ["role": "user", "content": combinedText]
            ]
        ]
        return try await postJSON(url: url, headers: headers, payload: textPayload) { json in
            ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
        }
    }

    private static func postJSON(
        url: URL,
        headers: [String: String],
        payload: [String: Any],
        extract: ([String: Any]) -> String?
    ) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try SafeJSON.encode(payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            let errBody = String(data: data.prefix(400), encoding: .utf8) ?? ""
            throw NSError(domain: "FollowUpService", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Provider returned HTTP \(http.statusCode). \(errBody)"])
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = extract(json)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            throw NSError(domain: "FollowUpService", code: 502,
                          userInfo: [NSLocalizedDescriptionKey: "Provider returned an empty response."])
        }
        return text
    }
}
