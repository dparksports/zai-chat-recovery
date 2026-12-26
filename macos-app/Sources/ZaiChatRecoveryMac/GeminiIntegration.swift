// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Streamlined Google Gemini Setup (BOTH 2-Click Free AI Studio Key Wizard with
// Auto-Clipboard Detection AND Zero-Key Signed-In Gemini Web Companion) +
// ALL 3 Gemini Chat Sync/Import Paths:
//   1. Live Signed-In `gemini.google.com` WebView Sync & Reply Capture
//   2. Google Takeout (`My Activity/Gemini Apps`) `.zip` / Folder Importer
//   3. Google AI Studio (`My Drive/Google AI Studio`) Prompt/Chat Folder Sync

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Pending Gemini Continuation Request (When User Asks Gemini Before Setting Up)

struct PendingGeminiContinuation: Identifiable {
    let id = UUID().uuidString
    let title: String
    let formattedPromptForWeb: String
    let targetChatId: String?
    let sourceRefs: [ContextSourceRef]
    let onAPIKeyReady: @MainActor () async -> Void
}

// MARK: - Gemini API Key Auto-Detection & Lightweight Verifier

enum GeminiKeyHelper {
    static let aiStudioKeyURL = URL(string: "https://aistudio.google.com/apikey")!
    static let geminiWebAppURL = URL(string: "https://gemini.google.com/app")!
    static let googleTakeoutURL = URL(string: "https://takeout.google.com/")!

    /// Extracts a Google AI Studio / Gemini API key (`AIza...`, 39 chars) from arbitrary clipboard text.
    static func extractGeminiKey(from raw: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\b(AIza[0-9A-Za-z\\-_]{33,45})\\b") else { return nil }
        let ns = raw as NSString
        guard let match = regex.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    /// Validates a Gemini API key against `v1beta/models`.
    static func verifyAPIKey(_ key: String) async -> (valid: Bool, detail: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("AIza"), trimmed.count >= 35 else {
            return (false, "Google Gemini API keys start with 'AIza' (39 characters).")
        }
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=3&key=\(trimmed)") else {
            return (false, "Invalid key characters.")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    return (true, "Verified with Google AI Studio!")
                }
                let msg = String(data: data.prefix(220), encoding: .utf8) ?? "HTTP \(http.statusCode)"
                return (false, "Google rejected key (HTTP \(http.statusCode)): \(msg)")
            }
            return (false, "Unexpected response from Google.")
        } catch {
            // Allow saving offline if network is temporarily unreachable and key matches exact format
            return (true, "Saved key locally (offline — will verify on next query).")
        }
    }
}

// MARK: - All 3 Gemini Chat Download / Sync Importers (`GeminiVaultImporter`)

struct GeminiImportSummary: Sendable {
    let importedChats: Int
    let importedMessages: Int
    let importedAttachments: Int
    let sourceLabel: String
}

enum GeminiVaultImporter {
    /// Discovers mounted `My Drive/Google AI Studio` folders on macOS (`~/Library/CloudStorage/GoogleDrive-*/My Drive/Google AI Studio`).
    static func discoverLocalAIStudioFolders() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var found: [URL] = []

        let cloudStorage = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        if let mounts = try? fm.contentsOfDirectory(at: cloudStorage, includingPropertiesForKeys: nil) {
            for m in mounts where m.lastPathComponent.lowercased().hasPrefix("googledrive") {
                for sub in ["My Drive/Google AI Studio", "Google AI Studio"] {
                    let candidate = m.appendingPathComponent(sub, isDirectory: true)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                        found.append(candidate)
                    }
                }
            }
        }
        let legacy = home.appendingPathComponent("Google Drive/My Drive/Google AI Studio", isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: legacy.path, isDirectory: &isDir), isDir.boolValue, !found.contains(legacy) {
            found.append(legacy)
        }
        return found
    }

    // MARK: Path 1 — Import Google Takeout (`.zip` Archive OR Unpacked Takeout Folder) + Exported Gemini JSON/HTML

    static func importTakeoutOrExport(at url: URL, into vault: VaultStore) throws -> GeminiImportSummary {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NSError(domain: "GeminiVaultImporter", code: 404, userInfo: [NSLocalizedDescriptionKey: "File not found: \(url.path)"])
        }

        let entries: [String]
        let readEntry: (String) throws -> Data

        if isDir.boolValue {
            let rootPath = url.standardizedFileURL.path
            var all: [String] = []
            if let en = FileManager.default.enumerator(atPath: rootPath) {
                while let rel = en.nextObject() as? String {
                    let full = (rootPath as NSString).appendingPathComponent(rel)
                    var d: ObjCBool = false
                    if FileManager.default.fileExists(atPath: full, isDirectory: &d), !d.boolValue {
                        all.append(rel.replacingOccurrences(of: "\\", with: "/"))
                    }
                }
            }
            entries = all.sorted()
            readEntry = { rel in try Data(contentsOf: url.appendingPathComponent(rel)) }
        } else if url.pathExtension.lowercased() == "zip" {
            let zip = try VaultZipArchive.Reader(fileURL: url)
            entries = zip.listRawEntries()
            readEntry = { raw in try zip.extractRawEntry(raw) }
        } else {
            // Single JSON, HTML, or AI Studio prompt file
            let bytes = try Data(contentsOf: url)
            entries = [url.lastPathComponent]
            readEntry = { _ in bytes }
        }

        var chatsImported = 0
        var msgsImported = 0
        var attsImported = 0

        // Build lookup map of sibling media files in Takeout folder/zip for attachment linking
        let mediaByBasename: [String: String] = {
            var map: [String: String] = [:]
            for e in entries {
                let lower = e.lowercased()
                if lower.hasSuffix(".json") || lower.hasSuffix(".html") { continue }
                map[(e as NSString).lastPathComponent] = e
            }
            return map
        }()

        for entry in entries {
            let lower = entry.lowercased()
            let isGeminiPath = lower.contains("gemini") || lower.contains("bard") || entries.count == 1
            if lower.hasSuffix(".json") && isGeminiPath {
                guard let data = try? readEntry(entry) else { continue }
                // Could be Google Takeout `MyActivity.json` array, Google AI Studio `chunkedPrompt`, or exported Gemini chat list
                let res = try parseAndSaveGeminiJSONData(
                    data,
                    fileHint: (entry as NSString).lastPathComponent,
                    siblingMediaLookup: mediaByBasename,
                    readSibling: readEntry,
                    into: vault
                )
                chatsImported += res.importedChats
                msgsImported += res.importedMessages
                attsImported += res.importedAttachments
            } else if (lower.hasSuffix(".html") || lower.hasSuffix(".htm")) && isGeminiPath {
                guard let data = try? readEntry(entry),
                      let html = String(data: data, encoding: .utf8) else { continue }
                let res = try parseAndSaveTakeoutHTML(
                    html,
                    siblingMediaLookup: mediaByBasename,
                    readSibling: readEntry,
                    into: vault
                )
                chatsImported += res.importedChats
                msgsImported += res.importedMessages
                attsImported += res.importedAttachments
            }
        }

        return GeminiImportSummary(
            importedChats: chatsImported,
            importedMessages: msgsImported,
            importedAttachments: attsImported,
            sourceLabel: url.lastPathComponent
        )
    }

    // MARK: Path 2 — Import Google AI Studio Folder (`My Drive/Google AI Studio`)

    static func importAIStudioFolder(at folderURL: URL, into vault: VaultStore) throws -> GeminiImportSummary {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw NSError(domain: "GeminiVaultImporter", code: 404, userInfo: [NSLocalizedDescriptionKey: "Cannot read folder \(folderURL.path)."])
        }
        var chats = 0
        var msgs = 0
        var atts = 0

        for fileURL in items {
            let name = fileURL.lastPathComponent
            if name.hasPrefix(".") { continue }
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
                  !data.isEmpty else { continue }
            // AI Studio saves prompts as extensionless JSON or `.prompt` / `.json`
            if let firstByte = data.first, firstByte == UInt8(ascii: "{") || firstByte == UInt8(ascii: "[") {
                let res = try parseAndSaveGeminiJSONData(
                    data,
                    fileHint: name,
                    siblingMediaLookup: [:],
                    readSibling: { _ in Data() },
                    into: vault,
                    defaultMethod: "ai_studio"
                )
                chats += res.importedChats
                msgs += res.importedMessages
                atts += res.importedAttachments
            }
        }
        return GeminiImportSummary(
            importedChats: chats,
            importedMessages: msgs,
            importedAttachments: atts,
            sourceLabel: "Google AI Studio (\(folderURL.lastPathComponent))"
        )
    }

    // MARK: Path 3 — Save Live Web-Synced Gemini Thread Directly Into Vault

    @discardableResult
    static func saveWebSyncedThread(
        geminiThreadId: String,
        title: String,
        turns: [(role: String, text: String)],
        into vault: VaultStore
    ) throws -> String? {
        let validTurns = turns.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !validTurns.isEmpty else { return nil }
        let cleanId = geminiThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
        let chatId = cleanId.isEmpty ? "gemini:web-\(VaultStore.sha256Hex(title + validTurns[0].text).prefix(16))" : (cleanId.hasPrefix("gemini:") ? cleanId : "gemini:\(cleanId)")
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        var nodes: [MessageNode] = []
        var prevId: String? = nil
        for (idx, turn) in validTurns.enumerated() {
            let isUser = turn.role.uppercased().contains("USER")
            let nid = "gw-\(idx)-\(VaultStore.sha256Hex("\(idx)|\(turn.text.prefix(120))").prefix(10))"
            let node = MessageNode(
                chatId: chatId, nodeId: nid, parentId: prevId, childrenIds: [],
                role: isUser ? "USER" : "ASSISTANT",
                timestampMs: nowMs - Int64((validTurns.count - idx) * 1000),
                text: turn.text, thinking: "", toolsSummary: "", toolCalls: [],
                modelOrProvider: isUser ? "You" : "Gemini Web",
                origin: .geminiSync,
                contentHash: VaultStore.sha256Hex("\(turn.role)|\(turn.text)"),
                attachments: []
            )
            if !nodes.isEmpty { nodes[nodes.count - 1].childrenIds = [nid] }
            nodes.append(node)
            prevId = nid
        }

        var meta = SessionExtraMetadata()
        meta.geminiOriginMethod = "web_sync"
        _ = try vault.upsertSessionGraph(
            chatId: chatId,
            accountEmail: "Gemini Web",
            title: title.isEmpty ? "Gemini Conversation" : title,
            createdAtMs: nodes.first?.timestampMs ?? nowMs,
            updatedAtMs: nowMs,
            capturedAtMs: nowMs,
            activeLeafId: nodes.last?.nodeId,
            nodes: nodes,
            snapshotFolder: nil,
            onlineState: .synced,
            customChangeKind: .geminiSynced,
            customSummary: "Synced from Gemini Web (\(nodes.count) turns)",
            sourceKind: .gemini,
            metadata: meta,
            folderName: "Google Gemini"
        )
        return chatId
    }

    // MARK: - Parsers for AI Studio `chunkedPrompt`, Takeout `MyActivity.json`, and `MyActivity.html`

    private static func parseAndSaveGeminiJSONData(
        _ data: Data,
        fileHint: String,
        siblingMediaLookup: [String: String],
        readSibling: (String) throws -> Data,
        into vault: VaultStore,
        defaultMethod: String = "takeout_json"
    ) throws -> GeminiImportSummary {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return GeminiImportSummary(importedChats: 0, importedMessages: 0, importedAttachments: 0, sourceLabel: fileHint)
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        // Format A: Google AI Studio Prompt / Chat file (`chunkedPrompt.chunks[]`)
        if let dict = root as? [String: Any],
           let chunked = dict["chunkedPrompt"] as? [String: Any],
           let chunks = chunked["chunks"] as? [[String: Any]], !chunks.isEmpty {
            let rawModel = ((dict["runSettings"] as? [String: Any])?["model"] as? String) ?? "Gemini (AI Studio)"
            let modelBadge = rawModel.replacingOccurrences(of: "models/", with: "")
            let stem = (fileHint as NSString).deletingPathExtension
            let chatId = "gemini:aistudio-\(VaultStore.sha256Hex(fileHint).prefix(16))"

            var nodes: [MessageNode] = []
            var prevId: String? = nil
            var pendingThought = ""
            var savedAtts = 0

            for (idx, chunk) in chunks.enumerated() {
                let roleRaw = ((chunk["role"] as? String) ?? "user").lowercased()
                let isThought = (chunk["isThought"] as? Bool) ?? false
                let text = (chunk["text"] as? String) ?? ""
                if isThought {
                    if !text.isEmpty {
                        pendingThought += (pendingThought.isEmpty ? "" : "\n\n") + text
                    }
                    continue
                }
                let isUser = roleRaw == "user"
                let nid = "ais-\(idx)"
                var chunkAtts: [AttachmentRecord] = []

                if let inline = chunk["inlineData"] as? [String: Any],
                   let b64 = inline["data"] as? String,
                   let rawBytes = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                    let mime = (inline["mimeType"] as? String) ?? "application/octet-stream"
                    let ext = mime.contains("pdf") ? "pdf" : (mime.contains("png") ? "png" : (mime.contains("jpeg") ? "jpg" : "bin"))
                    let fName = "aistudio_\(idx).\(ext)"
                    if let stored = try? vault.storeManagedAttachmentData(rawBytes, preferredName: fName, subfolder: "gemini") {
                        let cat = AttachmentCategory.classify(name: fName, kind: "file", mimeType: mime)
                        let extracted = AttachmentTextExtractor.extractText(from: stored.absURL, category: cat)
                        chunkAtts.append(AttachmentRecord(
                            id: "\(chatId)|\(nid)|\(fName)", chatId: chatId, chatTitle: stem,
                            messageNodeId: nid, role: isUser ? "USER" : "ASSISTANT", timestampMs: nowMs,
                            zFileId: "gemini-\(stored.sha256.prefix(16))", sourceURL: nil, name: fName,
                            kind: cat == .image ? "image" : "file", mimeType: mime,
                            declaredSize: stored.size, actualSize: stored.size, sha256: stored.sha256,
                            localRelativePath: stored.relPath, absoluteOverridePath: stored.absURL.path,
                            onlineState: .localOnly, offlineState: .verifiedOnMac, extractedText: extracted, lastError: nil
                        ))
                        savedAtts += 1
                    }
                }

                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chunkAtts.isEmpty { continue }
                let node = MessageNode(
                    chatId: chatId, nodeId: nid, parentId: prevId, childrenIds: [],
                    role: isUser ? "USER" : "ASSISTANT",
                    timestampMs: nowMs + Int64(idx),
                    text: text.isEmpty ? "(Attached media)" : text,
                    thinking: isUser ? "" : pendingThought,
                    toolsSummary: "", toolCalls: [],
                    modelOrProvider: isUser ? "You" : "Gemini (\(modelBadge))",
                    origin: .geminiSync,
                    contentHash: VaultStore.sha256Hex("\(roleRaw)|\(text)|\(pendingThought)"),
                    attachments: chunkAtts
                )
                if !isUser { pendingThought = "" }
                if !nodes.isEmpty { nodes[nodes.count - 1].childrenIds = [nid] }
                nodes.append(node)
                prevId = nid
            }

            guard !nodes.isEmpty else {
                return GeminiImportSummary(importedChats: 0, importedMessages: 0, importedAttachments: 0, sourceLabel: fileHint)
            }
            var meta = SessionExtraMetadata()
            meta.geminiOriginMethod = "ai_studio"
            meta.zcodeModel = modelBadge
            _ = try vault.upsertSessionGraph(
                chatId: chatId, accountEmail: "Google AI Studio", title: stem,
                createdAtMs: nowMs, updatedAtMs: nowMs, capturedAtMs: nowMs,
                activeLeafId: nodes.last?.nodeId, nodes: nodes, snapshotFolder: nil,
                onlineState: .offlineOnly, customChangeKind: .geminiSynced,
                customSummary: "Imported from Google AI Studio (\(nodes.count) turns)",
                sourceKind: .gemini, metadata: meta, folderName: "Google AI Studio"
            )
            return GeminiImportSummary(importedChats: 1, importedMessages: nodes.count, importedAttachments: savedAtts, sourceLabel: fileHint)
        }

        // Format B: Google Takeout `MyActivity.json` array (`[{"header":"Gemini Apps","title":"Prompted ...","time":"...","safeHtmlItem":[{"html":"..."}]}]`)
        if let arr = root as? [[String: Any]] {
            return try importTakeoutActivityItems(arr, siblingMediaLookup: siblingMediaLookup, readSibling: readSibling, into: vault, method: defaultMethod)
        }

        // Format C: Wrapper `{"conversations": [...]}`
        if let dict = root as? [String: Any], let convs = dict["conversations"] as? [[String: Any]] {
            var cCount = 0
            var mCount = 0
            for conv in convs {
                let title = (conv["title"] as? String) ?? "Gemini Chat"
                let cid = (conv["id"] as? String) ?? VaultStore.sha256Hex(title).prefix(14).description
                let rawMsgs = (conv["messages"] as? [[String: Any]]) ?? (conv["turns"] as? [[String: Any]]) ?? []
                let turns: [(String, String)] = rawMsgs.compactMap { m in
                    let r = (m["role"] as? String) ?? (m["author"] as? String) ?? "assistant"
                    let t = (m["text"] as? String) ?? (m["content"] as? String) ?? ""
                    return t.isEmpty ? nil : (r, t)
                }
                if try saveWebSyncedThread(geminiThreadId: cid, title: title, turns: turns, into: vault) != nil {
                    cCount += 1
                    mCount += turns.count
                }
            }
            return GeminiImportSummary(importedChats: cCount, importedMessages: mCount, importedAttachments: 0, sourceLabel: fileHint)
        }

        return GeminiImportSummary(importedChats: 0, importedMessages: 0, importedAttachments: 0, sourceLabel: fileHint)
    }

    private static func importTakeoutActivityItems(
        _ items: [[String: Any]],
        siblingMediaLookup: [String: String],
        readSibling: (String) throws -> Data,
        into vault: VaultStore,
        method: String
    ) throws -> GeminiImportSummary {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()

        struct ParsedExchange {
            let tsMs: Int64
            let prompt: String
            let reply: String
            let mediaFiles: [String]
        }

        var exchanges: [ParsedExchange] = []
        for item in items {
            let rawTitle = (item["title"] as? String) ?? ""
            guard !rawTitle.isEmpty else { continue }
            var prompt = rawTitle
            for prefix in ["Prompted ", "Asked ", "Submitted "] where prompt.hasPrefix(prefix) {
                prompt = String(prompt.dropFirst(prefix.count))
                break
            }
            let timeStr = (item["time"] as? String) ?? ""
            let date = iso.date(from: timeStr) ?? isoPlain.date(from: timeStr) ?? Date()
            let tsMs = Int64(date.timeIntervalSince1970 * 1000)

            var replyParts: [String] = []
            if let htmlItems = item["safeHtmlItem"] as? [[String: Any]] {
                for h in htmlItems {
                    if let rawHtml = h["html"] as? String {
                        let cleaned = stripHTMLToReadableMarkdown(rawHtml)
                        if !cleaned.isEmpty { replyParts.append(cleaned) }
                    }
                }
            }
            if let subs = item["subtitles"] as? [[String: Any]] {
                for s in subs {
                    if let v = s["name"] as? String, !v.isEmpty, v != rawTitle {
                        replyParts.append(v)
                    }
                }
            }
            var mediaNames: [String] = []
            if let atts = item["attachments"] as? [[String: Any]] {
                for a in atts {
                    if let n = (a["name"] as? String) ?? (a["filePath"] as? String) {
                        mediaNames.append((n as NSString).lastPathComponent)
                    }
                }
            }
            exchanges.append(ParsedExchange(
                tsMs: tsMs,
                prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                reply: replyParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines),
                mediaFiles: mediaNames
            ))
        }

        exchanges.sort { $0.tsMs < $1.tsMs }
        guard !exchanges.isEmpty else {
            return GeminiImportSummary(importedChats: 0, importedMessages: 0, importedAttachments: 0, sourceLabel: "Takeout")
        }

        // Group turns within 45 minutes into multi-turn sessions
        var groups: [[ParsedExchange]] = []
        for ex in exchanges {
            if let lastGroup = groups.last, let prev = lastGroup.last, (ex.tsMs - prev.tsMs) <= 45 * 60 * 1000 {
                groups[groups.count - 1].append(ex)
            } else {
                groups.append([ex])
            }
        }

        var chatCount = 0
        var msgCount = 0
        var attCount = 0

        for grp in groups {
            let first = grp[0]
            let titleLine = first.prompt.components(separatedBy: .newlines).first ?? "Gemini Chat"
            let title = titleLine.count > 64 ? String(titleLine.prefix(64)) + "…" : titleLine
            let chatId = "gemini:takeout-\(VaultStore.sha256Hex("\(first.tsMs)|\(first.prompt)").prefix(16))"

            var nodes: [MessageNode] = []
            var prevId: String? = nil
            for (idx, ex) in grp.enumerated() {
                let uId = "u-\(idx)"
                let aId = "a-\(idx)"
                var uAtts: [AttachmentRecord] = []

                for mName in ex.mediaFiles {
                    if let entryPath = siblingMediaLookup[mName],
                       let bytes = try? readSibling(entryPath), !bytes.isEmpty,
                       let stored = try? vault.storeManagedAttachmentData(bytes, preferredName: mName, subfolder: "gemini") {
                        let cat = AttachmentCategory.classify(name: mName, kind: "file", mimeType: nil)
                        let extracted = AttachmentTextExtractor.extractText(from: stored.absURL, category: cat)
                        uAtts.append(AttachmentRecord(
                            id: "\(chatId)|\(uId)|\(mName)", chatId: chatId, chatTitle: title,
                            messageNodeId: uId, role: "USER", timestampMs: ex.tsMs,
                            zFileId: "gemini-\(stored.sha256.prefix(16))", sourceURL: nil, name: mName,
                            kind: cat == .image ? "image" : "file", mimeType: nil,
                            declaredSize: stored.size, actualSize: stored.size, sha256: stored.sha256,
                            localRelativePath: stored.relPath, absoluteOverridePath: stored.absURL.path,
                            onlineState: .localOnly, offlineState: .verifiedOnMac, extractedText: extracted, lastError: nil
                        ))
                        attCount += 1
                    }
                }

                let uNode = MessageNode(
                    chatId: chatId, nodeId: uId, parentId: prevId, childrenIds: ex.reply.isEmpty ? [] : [aId],
                    role: "USER", timestampMs: ex.tsMs, text: ex.prompt, thinking: "",
                    toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .geminiSync, contentHash: VaultStore.sha256Hex("U|\(ex.prompt)"), attachments: uAtts
                )
                if !nodes.isEmpty { nodes[nodes.count - 1].childrenIds = [uId] }
                nodes.append(uNode)
                prevId = uId

                if !ex.reply.isEmpty {
                    let aNode = MessageNode(
                        chatId: chatId, nodeId: aId, parentId: uId, childrenIds: [],
                        role: "ASSISTANT", timestampMs: ex.tsMs + 500, text: ex.reply, thinking: "",
                        toolsSummary: "", toolCalls: [], modelOrProvider: "Google Gemini",
                        origin: .geminiSync, contentHash: VaultStore.sha256Hex("A|\(ex.reply)"), attachments: []
                    )
                    nodes.append(aNode)
                    prevId = aId
                }
            }

            var meta = SessionExtraMetadata()
            meta.geminiOriginMethod = method
            _ = try vault.upsertSessionGraph(
                chatId: chatId, accountEmail: "Gemini Takeout", title: title,
                createdAtMs: first.tsMs, updatedAtMs: grp.last?.tsMs ?? first.tsMs,
                capturedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                activeLeafId: nodes.last?.nodeId, nodes: nodes, snapshotFolder: nil,
                onlineState: .offlineOnly, customChangeKind: .geminiSynced,
                customSummary: "Imported from Google Takeout (\(nodes.count) messages)",
                sourceKind: .gemini, metadata: meta, folderName: "Google Gemini"
            )
            chatCount += 1
            msgCount += nodes.count
        }
        return GeminiImportSummary(importedChats: chatCount, importedMessages: msgCount, importedAttachments: attCount, sourceLabel: "Google Takeout")
    }

    private static func parseAndSaveTakeoutHTML(
        _ html: String,
        siblingMediaLookup: [String: String],
        readSibling: (String) throws -> Data,
        into vault: VaultStore
    ) throws -> GeminiImportSummary {
        // Google Takeout `MyActivity.html` divides entries by `<div class="outer-cell ...">` and starts prompts with `Prompted `
        let blocks = html.components(separatedBy: "outer-cell")
        guard blocks.count > 1 else {
            return GeminiImportSummary(importedChats: 0, importedMessages: 0, importedAttachments: 0, sourceLabel: "HTML")
        }
        var syntheticItems: [[String: Any]] = []
        for blk in blocks.dropFirst() {
            let text = stripHTMLToReadableMarkdown(blk)
            let lines = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "Gemini Apps" }
            guard let pIdx = lines.firstIndex(where: { $0.hasPrefix("Prompted ") }) else { continue }
            let promptLine = lines[pIdx]
            let rest = lines.dropFirst(pIdx + 1).filter { !$0.contains("Why this activity") && !$0.hasPrefix("Products:") }
            let reply = rest.dropFirst().joined(separator: "\n")
            syntheticItems.append([
                "title": promptLine,
                "safeHtmlItem": [["html": reply]]
            ])
        }
        return try importTakeoutActivityItems(
            syntheticItems,
            siblingMediaLookup: siblingMediaLookup,
            readSibling: readSibling,
            into: vault,
            method: "takeout_html"
        )
    }

    static func stripHTMLToReadableMarkdown(_ html: String) -> String {
        var s = html
            .replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</p>", with: "\n\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</li>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<li>", with: "• ", options: .caseInsensitive)
        if let regex = try? NSRegularExpression(pattern: "<[^>]+>") {
            let ns = s as NSString
            s = regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        return s
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Embedded Persistent `WKWebView` for Signed-In Gemini Web (Companion + Live Sync)

@MainActor
final class GeminiWebController: ObservableObject {
    let webView: WKWebView
    @Published var currentTitle: String = "gemini.google.com"
    @Published var statusLine: String = "Sign in once to your Google account — cookies stay private inside this Mac app."

    init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        self.webView = WKWebView(frame: .zero, configuration: cfg)
        self.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
        self.webView.load(URLRequest(url: GeminiKeyHelper.geminiWebAppURL))
    }

    func injectPromptText(_ prompt: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        let escaped = (try? String(data: SafeJSON.encode([prompt]), encoding: .utf8)) ?? "[\"\"]"
        let js = """
        (function() {
            const text = (\(escaped))[0];
            const el = document.querySelector('div.ql-editor[contenteditable="true"], rich-textarea div[contenteditable="true"], div[contenteditable="true"], textarea');
            if (!el) return 'copied_only';
            el.focus();
            if (el.tagName === 'TEXTAREA') {
                el.value = text;
                el.dispatchEvent(new Event('input', { bubbles: true }));
            } else {
                document.execCommand('selectAll', false, null);
                document.execCommand('insertText', false, text);
            }
            return 'inserted';
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            if (result as? String) == "inserted" {
                self?.statusLine = "Inserted your prompt & context into Gemini — press Return in Gemini to send, then click 'Save Gemini Reply to Vault'!"
            } else {
                self?.statusLine = "Copied prompt to clipboard — click Gemini's message box and press ⌘V."
            }
        }
    }

    func extractCurrentThread() async -> (threadId: String, title: String, turns: [(role: String, text: String)]) {
        let js = """
        (function() {
            const pathMatch = location.pathname.match(/\\/app\\/([A-Za-z0-9_\\-]+)/);
            const threadId = pathMatch ? pathMatch[1] : '';
            const title = (document.title || 'Gemini Chat').replace(/\\s*-\\s*Gemini.*$/i, '').trim();
            const turns = [];
            const nodes = document.querySelectorAll('user-query, model-response, [data-message-author-role], .query-text, .model-response-text');
            nodes.forEach(n => {
                const tag = (n.tagName || '').toLowerCase();
                const cls = (n.className || '').toString().toLowerCase();
                const roleAttr = (n.getAttribute('data-message-author-role') || '').toLowerCase();
                const isUser = tag === 'user-query' || roleAttr === 'user' || cls.includes('query-text');
                const txt = (n.innerText || '').trim();
                if (txt && (!turns.length || turns[turns.length - 1].text !== txt)) {
                    turns.push({ role: isUser ? 'USER' : 'ASSISTANT', text: txt });
                }
            });
            return JSON.stringify({ threadId, title, turns });
        })();
        """
        return await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { res, _ in
                guard let str = res as? String,
                      let data = str.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    cont.resume(returning: ("", "Gemini Chat", []))
                    return
                }
                let tid = (obj["threadId"] as? String) ?? ""
                let title = (obj["title"] as? String) ?? "Gemini Chat"
                let rawTurns = (obj["turns"] as? [[String: Any]]) ?? []
                let turns: [(String, String)] = rawTurns.compactMap { t in
                    guard let r = t["role"] as? String, let txt = t["text"] as? String, !txt.isEmpty else { return nil }
                    return (r, txt)
                }
                cont.resume(returning: (tid, title, turns))
            }
        }
    }
}

private struct EmbeddedGeminiWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

// MARK: - Unified Gemini Setup, Web Companion & 3-Way Chat Sync Sheet

struct GeminiHubSheet: View {
    @Bindable var state: WorkspaceAppState
    var initialTab: Int = 0
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedTab: Int = 0
    @ViewState private var apiKeyInput: String = LocalSecretVault.apiKey(for: .gemini)
    @ViewState private var clipboardWatchActive: Bool = true
    @ViewState private var isVerifyingKey: Bool = false
    @ViewState private var keyStatusMessage: String? = nil
    @ViewState private var keyIsValid: Bool = !LocalSecretVault.apiKey(for: .gemini).isEmpty
    @ViewState private var syncBanner: String? = nil
    @ViewState private var syncError: String? = nil
    @ViewState private var isImporting: Bool = false
    @StateObject private var webController = GeminiWebController()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Google Gemini — Setup, Web Companion & Chat Sync", systemImage: "sparkles.rectangle.stack.fill")
                    .font(.title3.bold())
                    .foregroundStyle(.blue)
                Spacer()
                Picker("Section", selection: $selectedTab) {
                    Text("1. Quick Connect (2 Options)").tag(0)
                    Text("2. Signed-In Gemini Web").tag(1)
                    Text("3. Download All Gemini Chats").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 470)
            }

            if let pending = state.pendingGeminiContinuation {
                HStack(spacing: 10) {
                    Image(systemName: "paperplane.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ready to answer your question: \"\(pending.title)\"")
                            .font(.callout.weight(.semibold))
                        Text("Pick Option A (2-Click Free Key — auto-detected as soon as you copy it!) or Option B (Signed-In Gemini Web — zero API key needed).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(10)
                .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            switch selectedTab {
            case 0:
                quickConnectPane
            case 1:
                webCompanionPane
            default:
                syncAllGeminiChatsPane
            }

            HStack {
                if keyIsValid {
                    Label("Gemini API Key Connected", systemImage: "checkmark.seal.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("Close") {
                    state.pendingGeminiContinuation = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 780, height: selectedTab == 1 ? 650 : 540)
        .onAppear {
            selectedTab = initialTab
        }
        .task(id: clipboardWatchActive && selectedTab == 0) {
            guard clipboardWatchActive && selectedTab == 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 650_000_000)
                if let str = NSPasteboard.general.string(forType: .string),
                   let detected = GeminiKeyHelper.extractGeminiKey(from: str),
                   detected != apiKeyInput,
                   detected != LocalSecretVault.apiKey(for: .gemini) {
                    apiKeyInput = detected
                    await verifyAndSaveKey(detected, autoTriggered: true)
                }
            }
        }
    }

    // MARK: Tab 0 — Both Recommended Gemini Key / Access Options

    private var quickConnectPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Option A — 2-Click Free Google AI Studio Key (Recommended · Full Multimodal Photos & PDFs)") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Google gives every account a free Gemini API key in 2 clicks. While this window is open, copying the key automatically connects it for you!")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        Button {
                            clipboardWatchActive = true
                            NSWorkspace.shared.open(GeminiKeyHelper.aiStudioKeyURL)
                        } label: {
                            Label("Step 1: Open Google AI Studio & Click 'Create API Key'", systemImage: "safari.fill")
                        }
                        .buttonStyle(.borderedProminent)

                        Toggle("Auto-detect from Clipboard (`AIza…`)", isOn: $clipboardWatchActive)
                            .font(.caption)
                    }

                    HStack(spacing: 8) {
                        SecureField("Or paste your `AIzaSy…` key here", text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                        Picker("Model", selection: $state.providerSettings.geminiModel) {
                            Text("gemini-2.5-flash (Fast & Free Tier)").tag("gemini-2.5-flash")
                            Text("gemini-2.5-pro (Deep Reasoning)").tag("gemini-2.5-pro")
                        }
                        .labelsHidden()
                        .frame(width: 230)

                        Button {
                            Task { await verifyAndSaveKey(apiKeyInput, autoTriggered: false) }
                        } label: {
                            if isVerifyingKey {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Connect & Save")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifyingKey)
                    }

                    if let msg = keyStatusMessage {
                        Label(msg, systemImage: keyIsValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(keyIsValid ? .green : .orange)
                    }
                }
                .padding(8)
            }

            GroupBox("Option B — Use My Signed-In Gemini Web Account (Zero API Key Needed)") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Prefer not to create an API key?")
                            .font(.callout.weight(.semibold))
                        Text("Use your regular Google login inside our built-in Gemini Web Companion — 1 click inserts your cherry-picked excerpts & question, and 1 click saves Gemini's answer right back into your offline Vault with `[S#]`/`[F#]` provenance.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        state.providerSettings.preferredProvider = .geminiWeb
                        LocalSecretVault.saveProviderSettings(state.providerSettings)
                        selectedTab = 1
                        if let pending = state.pendingGeminiContinuation {
                            webController.injectPromptText(pending.formattedPromptForWeb)
                        }
                    } label: {
                        Label("Open Gemini Web Companion", systemImage: "globe")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                }
                .padding(8)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Tab 1 — Built-In Signed-In Gemini Web Companion + Live Sync

    private var webCompanionPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let pending = state.pendingGeminiContinuation {
                    Button {
                        webController.injectPromptText(pending.formattedPromptForWeb)
                    } label: {
                        Label("1. Insert Pending Prompt into Gemini", systemImage: "doc.on.clipboard.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    Task { await captureLatestWebReplyOrThread() }
                } label: {
                    Label("Save Current Gemini Conversation / Reply to Vault", systemImage: "square.and.arrow.down.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    webController.webView.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reload gemini.google.com")

                Spacer()
            }

            Text(webController.statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)

            EmbeddedGeminiWebView(webView: webController.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))
        }
    }

    // MARK: Tab 2 — All 3 Ways to Download / Sync Gemini Chat Sessions

    private var syncAllGeminiChatsPane: some View {
        let aiStudioFolders = GeminiVaultImporter.discoverLocalAIStudioFolders()

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("Path 1 — Live Signed-In Gemini Web Sync (`gemini.google.com`)") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Open any Gemini thread in the Signed-In Web tab and click 'Save Current Gemini Conversation to Vault', or import a saved Gemini HTML/JSON page.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open Signed-In Web Tab") { selectedTab = 1 }
                            .buttonStyle(.bordered)
                    }
                    .padding(6)
                }

                GroupBox("Path 2 — Google Takeout Bulk Archive (`.zip` or Unpacked Folder — Downloads All History)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. Click 'Open Google Takeout', click 'Deselect all', check **My Activity** (select **Gemini Apps**), and download the `.zip`.\n2. Pick the downloaded `.zip` right here — no need to unzip it first!")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                NSWorkspace.shared.open(GeminiKeyHelper.googleTakeoutURL)
                            } label: {
                                Label("Step 1: Open Google Takeout", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.bordered)

                            Button {
                                pickTakeoutFileOrFolder(chooseDir: false)
                            } label: {
                                Label("Step 2: Import Takeout `.zip` / JSON / HTML…", systemImage: "doc.zipper")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isImporting)

                            Button("Import Unpacked Folder…") {
                                pickTakeoutFileOrFolder(chooseDir: true)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImporting)
                        }
                    }
                    .padding(6)
                }

                GroupBox("Path 3 — Google AI Studio (`My Drive/Google AI Studio`) Sync") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let firstDrive = aiStudioFolders.first {
                            Label("Auto-detected Google Drive AI Studio folder: \(firstDrive.path)", systemImage: "externaldrive.fill.badge.checkmark")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Text("Imports all `.prompt` / multi-turn JSON sessions, model thoughts, and inline attachments saved by Google AI Studio in Google Drive.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 10) {
                            if let firstDrive = aiStudioFolders.first {
                                Button {
                                    runAIStudioImport(at: firstDrive)
                                } label: {
                                    Label("Sync Auto-Detected AI Studio Folder", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(isImporting)
                            }

                            Button("Choose AI Studio Folder…") {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                if panel.runModal() == .OK, let url = panel.url {
                                    runAIStudioImport(at: url)
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImporting)
                        }
                    }
                    .padding(6)
                }

                if let ok = syncBanner {
                    Label(ok, systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                }
                if let err = syncError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - Actions

    private func verifyAndSaveKey(_ candidate: String, autoTriggered: Bool) async {
        isVerifyingKey = true
        let check = await GeminiKeyHelper.verifyAPIKey(candidate)
        isVerifyingKey = false
        keyIsValid = check.valid
        keyStatusMessage = autoTriggered && check.valid
            ? "Auto-detected your AI Studio key from Clipboard — \(check.detail)"
            : check.detail
        guard check.valid else { return }

        LocalSecretVault.saveAPIKey(candidate, for: .gemini)
        state.providerSettings.preferredProvider = .gemini
        LocalSecretVault.saveProviderSettings(state.providerSettings)

        if let pending = state.pendingGeminiContinuation {
            state.pendingGeminiContinuation = nil
            dismiss()
            await pending.onAPIKeyReady()
        }
    }

    private func captureLatestWebReplyOrThread() async {
        let extracted = await webController.extractCurrentThread()
        guard !extracted.turns.isEmpty else {
            webController.statusLine = "No messages detected on the page yet — open a Gemini conversation first."
            return
        }

        // If user had a pending follow-up question in an existing Vault session, append the latest assistant reply with provenance!
        if let pending = state.pendingGeminiContinuation,
           let targetChatId = pending.targetChatId,
           let lastAssistant = extracted.turns.last(where: { $0.role == "ASSISTANT" }) {
            let prov = ProvenanceAnalyzer.buildProvenance(
                providerBadge: "Gemini Web",
                replyText: lastAssistant.text,
                sources: pending.sourceRefs
            )
            let session = state.vault.fetchSession(id: targetChatId)
            _ = try? state.vault.appendFollowUpExchange(
                chatId: targetChatId,
                fromParentNodeId: session?.activeLeafId,
                userPrompt: pending.title,
                assistantReply: lastAssistant.text,
                providerBadge: "Gemini Web",
                origin: .localFollowUp,
                provenance: prov
            )
            state.pendingGeminiContinuation = nil
            state.reloadVaultMetadata()
            state.selectSession(targetChatId)
            webController.statusLine = "Saved Gemini Web's reply directly into '\(session?.title ?? "conversation")'!"
            dismiss()
            return
        }

        if let savedId = try? GeminiVaultImporter.saveWebSyncedThread(
            geminiThreadId: extracted.threadId,
            title: extracted.title,
            turns: extracted.turns,
            into: state.vault
        ) {
            state.reloadVaultMetadata()
            state.selectSession(savedId)
            webController.statusLine = "Synced '\(extracted.title)' (\(extracted.turns.count) turns) into your Offline Vault!"
        }
    }

    private func pickTakeoutFileOrFolder(chooseDir: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !chooseDir
        panel.canChooseDirectories = chooseDir
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isImporting = true
        syncBanner = nil
        syncError = nil
        let vault = state.vault
        Task.detached(priority: .userInitiated) {
            do {
                let res = try GeminiVaultImporter.importTakeoutOrExport(at: url, into: vault)
                await MainActor.run {
                    state.reloadVaultMetadata()
                    syncBanner = "Imported \(res.importedChats) Gemini conversation(s), \(res.importedMessages) message(s), and \(res.importedAttachments) attachment(s) from \(res.sourceLabel)."
                    state.syncStatusText = syncBanner ?? ""
                    isImporting = false
                }
            } catch {
                await MainActor.run {
                    syncError = error.localizedDescription
                    isImporting = false
                }
            }
        }
    }

    private func runAIStudioImport(at folderURL: URL) {
        isImporting = true
        syncBanner = nil
        syncError = nil
        let vault = state.vault
        Task.detached(priority: .userInitiated) {
            do {
                let res = try GeminiVaultImporter.importAIStudioFolder(at: folderURL, into: vault)
                await MainActor.run {
                    state.reloadVaultMetadata()
                    syncBanner = "Synced \(res.importedChats) Google AI Studio session(s), \(res.importedMessages) turn(s), and \(res.importedAttachments) inline file(s)."
                    state.syncStatusText = syncBanner ?? ""
                    isImporting = false
                }
            } catch {
                await MainActor.run {
                    syncError = error.localizedDescription
                    isImporting = false
                }
            }
        }
    }
}
