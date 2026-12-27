// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Local Vault Engine backed by macOS system SQLite3 (FTS5) + Accelerate (vDSP) +
// NaturalLanguage (NLEmbedding) + PDFKit + Vision OCR.
// Never mutates dated backup snapshots on disk; stores full message-tree DAGs,
// per-session revision logs ("what changed & when"), online/offline attachment
// states, and hybrid keyword + semantic embeddings in library.sqlite.

import Accelerate
import AppKit
import CryptoKit
import Foundation
import NaturalLanguage
import PDFKit
import SQLite3
import Vision

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Attachment Text & OCR Extractor (PDFKit + Scanned-PDF/Photo Vision OCR + RTF + Plain Text)

enum AttachmentTextExtractor {
    static func extractText(
        from url: URL,
        category: AttachmentCategory,
        maxChars: Int = 16_000,
        highAccuracyOCR: Bool = false
    ) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attr[.size] as? Int64,
              fileSize > 0 else {
            return nil
        }
        let ext = url.pathExtension.lowercased()

        if ext == "pdf" {
            guard fileSize <= 60 * 1024 * 1024, let doc = PDFDocument(url: url) else { return nil }
            var out = ""
            let limit = min(doc.pageCount, 40)
            var ocrPagesRun = 0
            let maxOCRPages = highAccuracyOCR ? 10 : 4
            for idx in 0..<limit {
                guard let page = doc.page(at: idx) else { continue }
                let nativeText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if nativeText.count >= 12 {
                    out += nativeText + "\n"
                } else if ocrPagesRun < maxOCRPages {
                    // Fallback Vision OCR for scanned / image-only PDF pages
                    let thumb = page.thumbnail(of: NSSize(width: 1400, height: 1850), for: .mediaBox)
                    if let tiff = thumb.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let cg = rep.cgImage,
                       let pageOCR = recognizeText(cgImage: cg, highAccuracy: highAccuracyOCR),
                       !pageOCR.isEmpty {
                        out += pageOCR + "\n"
                    }
                    ocrPagesRun += 1
                }
                if out.count >= maxChars { break }
            }
            let trimmed = String(out.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        if category == .image {
            guard fileSize <= 30 * 1024 * 1024 else { return nil }
            return recognizeText(at: url, maxChars: maxChars, highAccuracy: highAccuracyOCR)
        }

        if ext == "rtf", fileSize <= 5_000_000,
           let data = try? Data(contentsOf: url),
           let attrStr = try? NSAttributedString(
               data: data,
               options: [.documentType: NSAttributedString.DocumentType.rtf],
               documentAttributes: nil
           ) {
            let trimmed = String(attrStr.string.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let readableExts: Set<String> = [
            "txt", "md", "csv", "tsv", "json", "yaml", "yml", "xml", "html",
            "py", "swift", "js", "ts", "cs", "rs", "go", "java", "c", "cpp", "h", "sql", "sh", "log"
        ]
        if readableExts.contains(ext) {
            if fileSize <= 2_000_000,
               let data = try? Data(contentsOf: url),
               let text = String(data: data, encoding: .utf8) {
                let trimmed = String(text.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return nil
    }

    private static func recognizeText(at url: URL, maxChars: Int, highAccuracy: Bool) -> String? {
        let levels: [VNRequestTextRecognitionLevel] = highAccuracy ? [.accurate, .fast] : [.fast]
        for level in levels {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(url: url, options: [:])
            if let joined = performRecognition(handler: handler, request: request, maxChars: maxChars) {
                return joined
            }
        }
        return nil
    }

    private static func recognizeText(cgImage: CGImage, highAccuracy: Bool) -> String? {
        let levels: [VNRequestTextRecognitionLevel] = highAccuracy ? [.accurate, .fast] : [.fast]
        for level in levels {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            if let joined = performRecognition(handler: handler, request: request, maxChars: 16_000) {
                return joined
            }
        }
        return nil
    }

    private static func performRecognition(
        handler: VNImageRequestHandler,
        request: VNRecognizeTextRequest,
        maxChars: Int
    ) -> String? {
        do {
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let joined = String(lines.joined(separator: "\n").prefix(maxChars))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        } catch {
            return nil
        }
    }
}

// MARK: - Semantic Embedder (Apple NaturalLanguage + Accelerate vDSP)

enum LocalSemanticEmbedder {
    private static let lock = NSLock()
    private static var embeddingCache: [NLLanguage: NLEmbedding] = [:]

    private static func cachedSentenceEmbedding(for lang: NLLanguage) -> NLEmbedding? {
        lock.lock()
        defer { lock.unlock() }
        if let hit = embeddingCache[lang] { return hit }
        if let loaded = NLEmbedding.sentenceEmbedding(for: lang) {
            embeddingCache[lang] = loaded
            return loaded
        }
        if lang != .english {
            if let en = embeddingCache[.english] { return en }
            if let loadedEn = NLEmbedding.sentenceEmbedding(for: .english) {
                embeddingCache[.english] = loadedEn
                return loadedEn
            }
        }
        return nil
    }

    /// Generates a L2-normalized Float32 sentence/passage vector on-device using Apple's NaturalLanguage framework.
    static func embed(_ text: String) -> [Float]? {
        let cleaned = text
            .replacingOccurrences(of: "```", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 8 else { return nil }
        let sample = String(cleaned.prefix(512))

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        let lang = recognizer.dominantLanguage ?? .english
        guard let emb = cachedSentenceEmbedding(for: lang),
              let raw = emb.vector(for: sample), !raw.isEmpty else {
            return nil
        }
        var floats = raw.map { Float($0) }
        var sumSq: Float = 0
        vDSP_svesq(floats, 1, &sumSq, vDSP_Length(floats.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return nil }
        var inv = 1.0 / norm
        vDSP_vsmul(floats, 1, &inv, &floats, 1, vDSP_Length(floats.count))
        return floats
    }

    /// Dot product of two L2-normalized vectors via Apple Accelerate SIMD.
    static func cosineSimilarity(_ a: [Float], _ b: UnsafeBufferPointer<Float>) -> Float {
        guard a.count == b.count, !a.isEmpty, let bBase = b.baseAddress else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, bBase, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}

// MARK: - VaultStore

final class VaultStore: @unchecked Sendable {
    private struct CachedEmbeddingRow {
        let chunkId: String
        let chatId: String
        let nodeId: String?
        let timestampMs: Int64
        let snippet: String
        let upperRole: String
        let dim: Int
        let vector: [Float]
    }

    let dbURL: URL
    let backupRootURL: URL
    private let queue = DispatchQueue(label: "org.dpark.zai-chat-recovery.vault", qos: .userInitiated)
    private var db: OpaquePointer?
    private var embeddingCache: [CachedEmbeddingRow]? = nil

    static var defaultBackupRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Z.ai Backups", isDirectory: true)
    }

    static var defaultDatabaseURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("ZaiChatRecovery", isDirectory: true)
            .appendingPathComponent("library.sqlite")
    }

    init(dbURL: URL = VaultStore.defaultDatabaseURL, backupRootURL: URL = VaultStore.defaultBackupRootURL) throws {
        self.dbURL = dbURL
        self.backupRootURL = backupRootURL
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unable to open sqlite"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "VaultStore", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        try migrate()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private static let sessionSelectColumns = """
        id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
        active_leaf_id, message_count, reply_count, branch_count, revision_count,
        saved_att_count, missing_att_count, total_att_bytes, is_pinned, folder_name,
        tags_json, user_notes, online_state, latest_snapshot_folder,
        source_kind, project_id, workspace_path, metadata_json
        """

    // MARK: - Schema & Migrations

    private func migrate() throws {
        try queue.sync {
            try exec("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;

            CREATE TABLE IF NOT EXISTS accounts (
                email TEXT PRIMARY KEY,
                user_id TEXT,
                last_checked_ms INTEGER NOT NULL DEFAULT 0,
                chat_count INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS folders (
                name TEXT PRIMARY KEY,
                created_at_ms INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS imported_snapshots (
                folder_name TEXT PRIMARY KEY,
                imported_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY,
                account_email TEXT NOT NULL DEFAULT '',
                title TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0,
                last_synced_at_ms INTEGER NOT NULL DEFAULT 0,
                active_leaf_id TEXT,
                message_count INTEGER NOT NULL DEFAULT 0,
                reply_count INTEGER NOT NULL DEFAULT 0,
                branch_count INTEGER NOT NULL DEFAULT 1,
                revision_count INTEGER NOT NULL DEFAULT 0,
                saved_att_count INTEGER NOT NULL DEFAULT 0,
                missing_att_count INTEGER NOT NULL DEFAULT 0,
                total_att_bytes INTEGER NOT NULL DEFAULT 0,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                folder_name TEXT,
                tags_json TEXT NOT NULL DEFAULT '[]',
                user_notes TEXT NOT NULL DEFAULT '',
                online_state TEXT NOT NULL DEFAULT 'synced',
                latest_snapshot_folder TEXT
            );

            CREATE TABLE IF NOT EXISTS message_nodes (
                chat_id TEXT NOT NULL,
                node_id TEXT NOT NULL,
                parent_id TEXT,
                children_json TEXT NOT NULL DEFAULT '[]',
                seq_order INTEGER NOT NULL DEFAULT 0,
                role TEXT NOT NULL,
                timestamp_ms INTEGER NOT NULL DEFAULT 0,
                text TEXT NOT NULL DEFAULT '',
                thinking TEXT NOT NULL DEFAULT '',
                tools_summary TEXT NOT NULL DEFAULT '',
                tool_calls_json TEXT NOT NULL DEFAULT '[]',
                model_or_provider TEXT NOT NULL DEFAULT '',
                origin TEXT NOT NULL DEFAULT 'zai_sync',
                content_hash TEXT NOT NULL DEFAULT '',
                provenance_json TEXT,
                PRIMARY KEY (chat_id, node_id)
            );
            CREATE INDEX IF NOT EXISTS idx_nodes_chat ON message_nodes(chat_id, seq_order);
            CREATE INDEX IF NOT EXISTS idx_nodes_timestamp ON message_nodes(timestamp_ms);

            CREATE TABLE IF NOT EXISTS chat_revisions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                chat_id TEXT NOT NULL,
                captured_at_ms INTEGER NOT NULL,
                snapshot_folder TEXT,
                title TEXT NOT NULL,
                active_leaf_id TEXT,
                active_nodes_json TEXT NOT NULL,
                message_count INTEGER NOT NULL,
                saved_atts INTEGER NOT NULL,
                missing_atts INTEGER NOT NULL,
                tree_hash TEXT NOT NULL,
                summary_line TEXT NOT NULL,
                events_json TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_revisions_chat ON chat_revisions(chat_id, captured_at_ms DESC);
            CREATE INDEX IF NOT EXISTS idx_revisions_time ON chat_revisions(captured_at_ms);

            CREATE TABLE IF NOT EXISTS attachments (
                id TEXT PRIMARY KEY,
                chat_id TEXT NOT NULL,
                chat_title TEXT NOT NULL DEFAULT '',
                message_node_id TEXT NOT NULL,
                role TEXT NOT NULL DEFAULT 'USER',
                timestamp_ms INTEGER NOT NULL DEFAULT 0,
                z_file_id TEXT,
                source_url TEXT,
                name TEXT NOT NULL,
                kind TEXT NOT NULL DEFAULT 'file',
                mime_type TEXT,
                declared_size INTEGER NOT NULL DEFAULT 0,
                actual_size INTEGER NOT NULL DEFAULT 0,
                sha256 TEXT,
                local_rel_path TEXT,
                abs_override_path TEXT,
                online_state TEXT NOT NULL DEFAULT 'unknown',
                offline_state TEXT NOT NULL DEFAULT 'not_downloaded',
                extracted_text TEXT,
                last_error TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_att_chat ON attachments(chat_id);
            CREATE INDEX IF NOT EXISTS idx_att_sha ON attachments(sha256);
            CREATE INDEX IF NOT EXISTS idx_att_file_id ON attachments(z_file_id);

            CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                chat_id UNINDEXED,
                node_id UNINDEXED,
                source_kind UNINDEXED,
                title,
                body,
                tokenize = 'unicode61 remove_diacritics 2'
            );

            CREATE TABLE IF NOT EXISTS message_embeddings (
                chunk_id TEXT PRIMARY KEY,
                chat_id TEXT NOT NULL,
                node_id TEXT,
                timestamp_ms INTEGER NOT NULL DEFAULT 0,
                snippet TEXT NOT NULL,
                dim INTEGER NOT NULL,
                vector BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_emb_chat ON message_embeddings(chat_id);

            CREATE TABLE IF NOT EXISTS zcode_projects (
                project_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                position INTEGER NOT NULL DEFAULT 0,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                primary_root_path TEXT NOT NULL DEFAULT '',
                roots_json TEXT NOT NULL DEFAULT '[]',
                git_remote TEXT,
                groups_json TEXT NOT NULL DEFAULT '{}',
                created_at_ms INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS saved_clips (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                notes TEXT NOT NULL DEFAULT '',
                clip_mode TEXT NOT NULL DEFAULT 'static',
                query_recipe_json TEXT,
                default_prompt TEXT NOT NULL DEFAULT '',
                tags_json TEXT NOT NULL DEFAULT '[]',
                is_pinned INTEGER NOT NULL DEFAULT 0,
                created_at_ms INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0,
                show_chat_titles INTEGER NOT NULL DEFAULT 1,
                show_zcode_project_names INTEGER NOT NULL DEFAULT 1,
                hidden_chat_keys_json TEXT NOT NULL DEFAULT '[]',
                hidden_zcode_projects_json TEXT NOT NULL DEFAULT '[]'
            );
            CREATE INDEX IF NOT EXISTS idx_saved_clips_updated ON saved_clips(is_pinned DESC, updated_at_ms DESC);

            CREATE TABLE IF NOT EXISTS clip_items (
                id TEXT PRIMARY KEY,
                clip_id TEXT NOT NULL REFERENCES saved_clips(id) ON DELETE CASCADE,
                position INTEGER NOT NULL DEFAULT 0,
                item_kind TEXT NOT NULL,
                chat_id TEXT,
                chat_title TEXT NOT NULL DEFAULT '',
                node_id TEXT,
                role TEXT NOT NULL DEFAULT 'USER',
                speaker_label TEXT NOT NULL DEFAULT 'You',
                timestamp_ms INTEGER NOT NULL DEFAULT 0,
                source_query TEXT,
                match_source TEXT,
                language TEXT NOT NULL DEFAULT '',
                original_text TEXT NOT NULL DEFAULT '',
                edited_text TEXT NOT NULL DEFAULT '',
                transcribed_text TEXT NOT NULL DEFAULT '',
                attachment_id TEXT,
                attachment_name TEXT,
                attachment_mime TEXT,
                attachment_category TEXT,
                attachment_sha256 TEXT,
                local_file_path TEXT,
                is_included INTEGER NOT NULL DEFAULT 1,
                turn_index INTEGER NOT NULL DEFAULT -1,
                is_direct_hit INTEGER NOT NULL DEFAULT 0,
                topic_segment_id INTEGER NOT NULL DEFAULT 0,
                prune_reason TEXT,
                source_kind TEXT,
                project_name TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_clip_items_clip ON clip_items(clip_id, position ASC);

            CREATE TABLE IF NOT EXISTS clip_runs (
                id TEXT PRIMARY KEY,
                clip_id TEXT NOT NULL REFERENCES saved_clips(id) ON DELETE CASCADE,
                provider_kind TEXT NOT NULL,
                provider_badge TEXT NOT NULL DEFAULT '',
                model_name TEXT NOT NULL DEFAULT '',
                prompt_text TEXT NOT NULL DEFAULT '',
                result_chat_id TEXT,
                ran_at_ms INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_clip_runs_clip ON clip_runs(clip_id, ran_at_ms DESC);
            """)
            // Safe non-destructive migrations for existing databases
            try? exec("ALTER TABLE message_nodes ADD COLUMN provenance_json TEXT;")
            try? exec("ALTER TABLE sessions ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'zai';")
            try? exec("ALTER TABLE sessions ADD COLUMN project_id TEXT;")
            try? exec("ALTER TABLE sessions ADD COLUMN workspace_path TEXT;")
            try? exec("ALTER TABLE sessions ADD COLUMN metadata_json TEXT NOT NULL DEFAULT '{}';")
            try? exec("ALTER TABLE message_embeddings ADD COLUMN role TEXT NOT NULL DEFAULT '';")
            try? exec("ALTER TABLE clip_items ADD COLUMN turn_index INTEGER NOT NULL DEFAULT -1;")
            try? exec("ALTER TABLE clip_items ADD COLUMN is_direct_hit INTEGER NOT NULL DEFAULT 0;")
            try? exec("ALTER TABLE clip_items ADD COLUMN topic_segment_id INTEGER NOT NULL DEFAULT 0;")
            try? exec("ALTER TABLE clip_items ADD COLUMN prune_reason TEXT;")
            try? exec("ALTER TABLE clip_items ADD COLUMN source_kind TEXT;")
            try? exec("ALTER TABLE clip_items ADD COLUMN project_name TEXT;")
            try? exec("ALTER TABLE saved_clips ADD COLUMN show_chat_titles INTEGER NOT NULL DEFAULT 1;")
            try? exec("ALTER TABLE saved_clips ADD COLUMN show_zcode_project_names INTEGER NOT NULL DEFAULT 1;")
            try? exec("ALTER TABLE saved_clips ADD COLUMN hidden_chat_keys_json TEXT NOT NULL DEFAULT '[]';")
            try? exec("ALTER TABLE saved_clips ADD COLUMN hidden_zcode_projects_json TEXT NOT NULL DEFAULT '[]';")
        }
    }

    // MARK: -SHA256 Helpers

    static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256File(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Linearization of Message Tree (DAG)

    static func linearizeActiveBranch(nodes: [String: MessageNode], activeLeafId: String?) -> [MessageNode] {
        if let leaf = activeLeafId, !leaf.isEmpty, nodes[leaf] != nil {
            var chain: [MessageNode] = []
            var visited: Set<String> = []
            var cursor: String? = leaf
            while let currentId = cursor, let node = nodes[currentId], visited.insert(currentId).inserted {
                chain.append(node)
                if let pid = node.parentId, !pid.isEmpty {
                    cursor = pid
                } else {
                    cursor = nil
                }
            }
            return chain.reversed()
        }

        // Fallback iterative root -> last-child walk (handles trees without currentId)
        var byParent: [String: [String]] = [:]
        for (id, node) in nodes {
            let parent = node.parentId ?? ""
            byParent[parent, default: []].append(id)
        }
        for key in byParent.keys {
            byParent[key]?.sort { (a, b) in
                let ta = nodes[a]?.timestampMs ?? 0
                let tb = nodes[b]?.timestampMs ?? 0
                return ta == tb ? a < b : ta < tb
            }
        }
        var ordered: [MessageNode] = []
        var visited: Set<String> = []
        let roots = byParent[""] ?? []
        if !roots.isEmpty {
            for r in roots {
                var cur: String? = r
                while let cid = cur, let node = nodes[cid], visited.insert(cid).inserted {
                    ordered.append(node)
                    cur = byParent[cid]?.last
                    if ordered.count > nodes.count { break }
                }
            }
            return ordered
        }
        return nodes.values.sorted { $0.timestampMs < $1.timestampMs }
    }

    // MARK: - Upsert Session + Compute Revision Diffs + Index Search

    @discardableResult
    func upsertSessionGraph(
        chatId: String,
        accountEmail: String,
        title: String,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        capturedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        activeLeafId: String?,
        nodes: [MessageNode],
        snapshotFolder: String?,
        onlineState: SessionOnlineState = .synced,
        customChangeKind: RevisionChangeKind? = nil,
        customSummary: String? = nil,
        sourceKind: SessionSourceKind? = nil,
        projectId: String? = nil,
        workspacePath: String? = nil,
        metadata: SessionExtraMetadata? = nil,
        folderName: String? = nil
    ) throws -> ChatRevision? {
        try queue.sync {
            try exec("BEGIN IMMEDIATE TRANSACTION;")
            do {
                if !accountEmail.isEmpty {
                    try run("INSERT INTO accounts(email, last_checked_ms) VALUES(?, ?) ON CONFLICT(email) DO UPDATE SET last_checked_ms=excluded.last_checked_ms;",
                            binds: [accountEmail, capturedAtMs])
                }

                // Load existing nodes & attachments for diffing and non-destructive merge
                let previousNodes = try fetchNodeMapLocked(chatId: chatId)
                let previousLatestRev = try fetchRevisionsLocked(chatId: chatId).first

                // Merge nodes (preserve any local follow-ups or alternate branches already in the DAG!)
                var mergedMap = previousNodes
                for (idx, incoming) in nodes.enumerated() {
                    var updated = incoming
                    if let prev = mergedMap[incoming.nodeId] {
                        // Union childrenIds so earlier regeneration branches are never forgotten
                        var combinedChildren = prev.childrenIds
                        for ch in incoming.childrenIds where !combinedChildren.contains(ch) {
                            combinedChildren.append(ch)
                        }
                        updated.childrenIds = combinedChildren
                    }
                    mergedMap[incoming.nodeId] = updated
                    try saveNodeLocked(updated, seqOrder: idx)
                    for var att in incoming.attachments {
                        att.chatTitle = title
                        try saveAttachmentLocked(att)
                    }
                }

                // Ensure parent -> children links are consistent in the DAG
                for (_, node) in mergedMap {
                    if let pid = node.parentId, var parent = mergedMap[pid], !parent.childrenIds.contains(node.nodeId) {
                        parent.childrenIds.append(node.nodeId)
                        mergedMap[pid] = parent
                        try updateChildrenJSONLocked(chatId: chatId, nodeId: pid, children: parent.childrenIds)
                    }
                }

                let resolvedLeaf: String? = {
                    // If session had local follow-ups extending beyond z.ai's leaf, keep activeLeafId unless incoming explicitly advances
                    if let activeLeafId, mergedMap[activeLeafId] != nil { return activeLeafId }
                    return mergedMap.values.max(by: { $0.timestampMs < $1.timestampMs })?.nodeId
                }()

                let activeChain = Self.linearizeActiveBranch(nodes: mergedMap, activeLeafId: resolvedLeaf)
                let activeIds = activeChain.map(\.nodeId)
                let allChatAttachments = try fetchAttachmentsLocked(chatId: chatId)
                let activeIdSet = Set(activeIds)
                let activeAtts = allChatAttachments.filter { activeIdSet.contains($0.messageNodeId) }

                let savedAtts = activeAtts.filter(\.isAvailableOffline).count
                let missingAtts = activeAtts.count - savedAtts
                let totalBytes = activeAtts.reduce(Int64(0)) { $0 + max($1.actualSize, $1.declaredSize) }
                let replyCount = activeChain.filter { !$0.isUser }.count
                let branchForks = max(1, mergedMap.values.filter { $0.childrenIds.count > 1 }.count + 1)

                let treeSignature = ([title, resolvedLeaf ?? ""]
                    + activeChain.map { "\($0.nodeId):\($0.contentHash)" }
                    + activeAtts.map { "\($0.id):\($0.offlineState.rawValue):\($0.onlineState.rawValue)" })
                    .joined(separator: "|")
                let treeHash = Self.sha256Hex(treeSignature)

                var createdRevision: ChatRevision? = nil
                if previousLatestRev?.treeHash != treeHash {
                    let (events, summaryLine) = buildRevisionDiff(
                        previousRev: previousLatestRev,
                        previousNodes: previousNodes,
                        newTitle: title,
                        newActiveChain: activeChain,
                        attachments: activeAtts,
                        customKind: customChangeKind,
                        customSummary: customSummary
                    )
                    let activeJSON = (try? String(data: JSONEncoder().encode(activeIds), encoding: .utf8)) ?? "[]"
                    let eventsJSON = (try? String(data: JSONEncoder().encode(events), encoding: .utf8)) ?? "[]"
                    try run("""
                        INSERT INTO chat_revisions(
                            chat_id, captured_at_ms, snapshot_folder, title, active_leaf_id,
                            active_nodes_json, message_count, saved_atts, missing_atts,
                            tree_hash, summary_line, events_json
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                        """, binds: [
                            chatId, capturedAtMs, snapshotFolder, title, resolvedLeaf,
                            activeJSON, activeChain.count, savedAtts, missingAtts,
                            treeHash, summaryLine, eventsJSON
                        ])
                    let revId = sqlite3_last_insert_rowid(db)
                    createdRevision = ChatRevision(
                        id: revId, chatId: chatId, capturedAtMs: capturedAtMs,
                        snapshotFolder: snapshotFolder, title: title,
                        activeLeafId: resolvedLeaf, activeNodeIds: activeIds,
                        messageCount: activeChain.count, savedAttachments: savedAtts,
                        missingAttachments: missingAtts, treeHash: treeHash,
                        summaryLine: summaryLine, events: events
                    )
                }

                let revCount = try scalarIntLocked("SELECT COUNT(*) FROM chat_revisions WHERE chat_id = ?;", binds: [chatId])
                let hasLocal = mergedMap.values.contains { $0.origin != .zaiSync }
                let effectiveState: SessionOnlineState = hasLocal && onlineState == .synced ? .localExtended : onlineState
                let effectiveCreated = createdAtMs > 0 ? createdAtMs : (activeChain.first?.timestampMs ?? updatedAtMs)
                let effectiveUpdated = max(updatedAtMs, activeChain.last?.timestampMs ?? 0)
                let metadataString: String? = metadata.flatMap {
                    (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) }
                }

                try run("""
                    INSERT INTO sessions(
                        id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                        active_leaf_id, message_count, reply_count, branch_count, revision_count,
                        saved_att_count, missing_att_count, total_att_bytes, online_state, latest_snapshot_folder,
                        source_kind, project_id, workspace_path, metadata_json, folder_name
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, COALESCE(?, '{}'), ?)
                    ON CONFLICT(id) DO UPDATE SET
                        account_email = CASE WHEN excluded.account_email != '' THEN excluded.account_email ELSE sessions.account_email END,
                        title = excluded.title,
                        created_at_ms = CASE WHEN sessions.created_at_ms = 0 THEN excluded.created_at_ms ELSE MIN(sessions.created_at_ms, excluded.created_at_ms) END,
                        updated_at_ms = MAX(sessions.updated_at_ms, excluded.updated_at_ms),
                        last_synced_at_ms = MAX(sessions.last_synced_at_ms, excluded.last_synced_at_ms),
                        active_leaf_id = excluded.active_leaf_id,
                        message_count = excluded.message_count,
                        reply_count = excluded.reply_count,
                        branch_count = excluded.branch_count,
                        revision_count = excluded.revision_count,
                        saved_att_count = excluded.saved_att_count,
                        missing_att_count = excluded.missing_att_count,
                        total_att_bytes = excluded.total_att_bytes,
                        online_state = excluded.online_state,
                        latest_snapshot_folder = COALESCE(excluded.latest_snapshot_folder, sessions.latest_snapshot_folder),
                        source_kind = CASE WHEN ? IS NOT NULL THEN excluded.source_kind ELSE sessions.source_kind END,
                        project_id = COALESCE(excluded.project_id, sessions.project_id),
                        workspace_path = COALESCE(excluded.workspace_path, sessions.workspace_path),
                        metadata_json = CASE WHEN ? IS NOT NULL THEN excluded.metadata_json ELSE sessions.metadata_json END,
                        folder_name = COALESCE(excluded.folder_name, sessions.folder_name);
                    """, binds: [
                        chatId, accountEmail, title, effectiveCreated, effectiveUpdated, capturedAtMs,
                        resolvedLeaf, activeChain.count, replyCount, branchForks, revCount,
                        savedAtts, missingAtts, totalBytes, effectiveState.rawValue, snapshotFolder,
                        (sourceKind ?? .zai).rawValue, projectId, workspacePath, metadataString, folderName,
                        sourceKind?.rawValue, metadataString
                    ])

                try rebuildSearchIndexForChatLocked(
                    chatId: chatId,
                    title: title,
                    nodes: Array(mergedMap.values),
                    attachments: allChatAttachments
                )

                try exec("COMMIT TRANSACTION;")
                return createdRevision
            } catch {
                try? exec("ROLLBACK TRANSACTION;")
                throw error
            }
        }
    }

    private func buildRevisionDiff(
        previousRev: ChatRevision?,
        previousNodes: [String: MessageNode],
        newTitle: String,
        newActiveChain: [MessageNode],
        attachments: [AttachmentRecord],
        customKind: RevisionChangeKind?,
        customSummary: String?
    ) -> ([RevisionChangeEvent], String) {
        if let customKind, let customSummary {
            return ([RevisionChangeEvent(kind: customKind, nodeId: newActiveChain.last?.nodeId, previousText: nil, summary: customSummary)], customSummary)
        }
        guard let prev = previousRev else {
            let fileNote = attachments.isEmpty ? "" : " · \(attachments.filter(\.isAvailableOffline).count) file\(attachments.count == 1 ? "" : "s")"
            let line = "First saved (\(newActiveChain.count) message\(newActiveChain.count == 1 ? "" : "s")\(fileNote))"
            return ([RevisionChangeEvent(kind: .initialImport, nodeId: nil, previousText: nil, summary: line)], line)
        }

        var events: [RevisionChangeEvent] = []
        var fragments: [String] = []

        if prev.title != newTitle {
            let msg = "Renamed from \"\(prev.title)\" to \"\(newTitle)\""
            events.append(RevisionChangeEvent(kind: .titleRenamed, nodeId: nil, previousText: prev.title, summary: msg))
            fragments.append("title renamed")
        }

        let prevSet = Set(prev.activeNodeIds)
        let addedNodes = newActiveChain.filter { !prevSet.contains($0.nodeId) }
        var editedCount = 0
        for node in newActiveChain where prevSet.contains(node.nodeId) {
            if let old = previousNodes[node.nodeId], old.contentHash != node.contentHash {
                editedCount += 1
                events.append(RevisionChangeEvent(
                    kind: .messageEdited,
                    nodeId: node.nodeId,
                    previousText: old.text,
                    summary: "Edited \(node.isUser ? "question" : "reply")"
                ))
            }
        }

        // Detect branch regeneration vs linear addition
        let newIdSet = Set(newActiveChain.map(\.nodeId))
        let droppedFromActive = prev.activeNodeIds.filter { !newIdSet.contains($0) }
        if !droppedFromActive.isEmpty && !addedNodes.isEmpty {
            let msg = "Switched/regenerated branch (+\(addedNodes.count) turn\(addedNodes.count == 1 ? "" : "s"), \(droppedFromActive.count) earlier kept in history)"
            events.append(RevisionChangeEvent(kind: .replyRegenerated, nodeId: addedNodes.first?.nodeId, previousText: nil, summary: msg))
            fragments.append("regenerated reply")
        } else if !addedNodes.isEmpty {
            let msg = "+\(addedNodes.count) new message\(addedNodes.count == 1 ? "" : "s")"
            events.append(RevisionChangeEvent(kind: .messagesAdded, nodeId: addedNodes.first?.nodeId, previousText: nil, summary: msg))
            fragments.append(msg)
        }

        if editedCount > 0 {
            fragments.append("\(editedCount) edited")
        }

        let savedNow = attachments.filter(\.isAvailableOffline).count
        let healedNow = attachments.filter { $0.offlineState == .healedFromSnapshot }.count
        let missingNow = attachments.count - savedNow
        if healedNow > 0 {
            let msg = "\(healedNow) file\(healedNow == 1 ? "" : "s") auto-healed from earlier backup"
            events.append(RevisionChangeEvent(kind: .attachmentHealed, nodeId: nil, previousText: nil, summary: msg))
            fragments.append(msg)
        } else if savedNow > prev.savedAttachments {
            let delta = savedNow - prev.savedAttachments
            let msg = "+\(delta) file\(delta == 1 ? "" : "s") saved offline"
            events.append(RevisionChangeEvent(kind: .attachmentSaved, nodeId: nil, previousText: nil, summary: msg))
            fragments.append(msg)
        }
        if missingNow > prev.missingAttachments {
            let delta = missingNow - prev.missingAttachments
            let msg = "\(delta) file link\(delta == 1 ? "" : "s") expired online"
            events.append(RevisionChangeEvent(kind: .attachmentExpired, nodeId: nil, previousText: nil, summary: msg))
            fragments.append(msg)
        }

        if fragments.isEmpty {
            let fallback = "Updated metadata (\(newActiveChain.count) messages)"
            events.append(RevisionChangeEvent(kind: .messagesAdded, nodeId: nil, previousText: nil, summary: fallback))
            return (events, fallback)
        }
        return (events, fragments.joined(separator: " · "))
    }

    // MARK: - Append Local / Cloud / Voice Follow-Up Turn (Non-Destructive Branching)

    @discardableResult
    func appendFollowUpExchange(
        chatId: String,
        fromParentNodeId: String?,
        userPrompt: String,
        assistantReply: String,
        thinking: String = "",
        providerBadge: String,
        origin: MessageOriginKind = .localFollowUp,
        extraAttachments: [AttachmentRecord] = [],
        provenance: ResponseProvenance? = nil
    ) throws -> (userNode: MessageNode, assistantNode: MessageNode, revision: ChatRevision?) {
        guard let session = fetchSession(id: chatId) else {
            throw NSError(domain: "VaultStore", code: 404, userInfo: [NSLocalizedDescriptionKey: "Conversation not found"])
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let rawParent = fromParentNodeId ?? session.activeLeafId
        let parentId = (rawParent?.isEmpty == false) ? rawParent : nil
        let uId = "local-u-" + UUID().uuidString.lowercased()
        let aId = "local-a-" + UUID().uuidString.lowercased()

        // Auto-title fresh local visual query sessions from the user's first question
        let effectiveTitle: String = {
            if session.messageCount == 0 && session.title.hasPrefix("New Visual Query") {
                let firstLine = userPrompt
                    .components(separatedBy: .newlines)
                    .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !firstLine.isEmpty {
                    return firstLine.count > 56 ? String(firstLine.prefix(56)) + "…" : firstLine
                }
            }
            return session.title
        }()

        let uAtts = extraAttachments.enumerated().map { (idx, a) in
            AttachmentRecord(
                id: "\(chatId)|\(uId)|\(a.name)|\(idx)",
                chatId: chatId, chatTitle: effectiveTitle, messageNodeId: uId,
                role: "USER", timestampMs: nowMs, zFileId: nil, sourceURL: nil,
                name: a.name, kind: a.kind, mimeType: a.mimeType,
                declaredSize: a.declaredSize, actualSize: a.actualSize, sha256: a.sha256,
                localRelativePath: a.localRelativePath, absoluteOverridePath: a.absoluteOverridePath,
                onlineState: .localOnly, offlineState: .userLinked,
                extractedText: a.extractedText, lastError: nil
            )
        }

        let uNode = MessageNode(
            chatId: chatId, nodeId: uId, parentId: parentId, childrenIds: [aId],
            role: "USER", timestampMs: nowMs, text: userPrompt, thinking: "",
            toolsSummary: "", toolCalls: [], modelOrProvider: "You",
            origin: origin, contentHash: Self.sha256Hex("USER|\(userPrompt)"),
            attachments: uAtts
        )
        let aNode = MessageNode(
            chatId: chatId, nodeId: aId, parentId: uId, childrenIds: [],
            role: "ASSISTANT", timestampMs: nowMs + 1, text: assistantReply, thinking: thinking,
            toolsSummary: "", toolCalls: [], modelOrProvider: providerBadge,
            origin: origin, contentHash: Self.sha256Hex("ASSISTANT|\(assistantReply)|\(thinking)"),
            attachments: [], provenance: provenance
        )

        let kind: RevisionChangeKind = {
            switch origin {
            case .voiceTurn, .phoneCall: return .voiceConversationAdded
            case .peerReview: return .peerReviewAdded
            default: return .localFollowUpAdded
            }
        }()
        let summary: String = {
            switch origin {
            case .voiceTurn, .phoneCall: return "Voice conversation turn (\(providerBadge))"
            case .peerReview: return "Second-opinion review by \(providerBadge)"
            case .cherryPickSynthesis: return "Cherry-picked synthesis by \(providerBadge)"
            default: return "Follow-up answered by \(providerBadge)"
            }
        }()

        let rev = try upsertSessionGraph(
            chatId: chatId,
            accountEmail: session.accountEmail,
            title: effectiveTitle,
            createdAtMs: session.createdAtMs,
            updatedAtMs: nowMs + 1,
            capturedAtMs: nowMs + 1,
            activeLeafId: aId,
            nodes: [uNode, aNode],
            snapshotFolder: session.latestSnapshotFolder,
            onlineState: .localExtended,
            customChangeKind: kind,
            customSummary: summary
        )
        return (uNode, aNode, rev)
    }

    /// Creates an empty local Vault session so users can immediately ask a visual query
    /// with a display screenshot or camera photo even before syncing any remote chats.
    @discardableResult
    func createEmptyLocalSession(title: String = "New Visual Query") throws -> String {
        let chatId = "local-" + UUID().uuidString.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Visual Query" : title
        try queue.sync {
            try run("""
                INSERT INTO sessions(
                    id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                    active_leaf_id, message_count, reply_count, branch_count, revision_count,
                    saved_att_count, missing_att_count, total_att_bytes, is_pinned, folder_name,
                    tags_json, user_notes, online_state, latest_snapshot_folder, source_kind
                ) VALUES(?, '', ?, ?, ?, 0, NULL, 0, 0, 1, 0, 0, 0, 0, 0, NULL, '[]', '', ?, NULL, 'local');
                """, binds: [chatId, cleanTitle, nowMs, nowMs, SessionOnlineState.localExtended.rawValue])
        }
        return chatId
    }

    /// Creates a brand-new local Vault conversation from cherry-picked excerpts, photos, PDFs, and an AI response.
    @discardableResult
    func createCherryPickedSession(
        title: String,
        assembledContextMarkdown: String,
        userQuestion: String,
        assistantReply: String,
        providerBadge: String,
        attachments: [AttachmentRecord],
        provenance: ResponseProvenance? = nil
    ) throws -> String {
        let chatId = "cherry-" + UUID().uuidString.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let uId = "u-" + UUID().uuidString.lowercased()
        let aId = "a-" + UUID().uuidString.lowercased()

        let promptBody = """
        \(userQuestion)

        ---
        \(assembledContextMarkdown)
        """

        let boundAtts = attachments.enumerated().map { (idx, a) in
            AttachmentRecord(
                id: "\(chatId)|\(uId)|\(a.name)|\(idx)",
                chatId: chatId, chatTitle: title, messageNodeId: uId,
                role: "USER", timestampMs: nowMs, zFileId: a.zFileId, sourceURL: a.sourceURL,
                name: a.name, kind: a.kind, mimeType: a.mimeType,
                declaredSize: a.declaredSize, actualSize: a.actualSize, sha256: a.sha256,
                localRelativePath: a.localRelativePath, absoluteOverridePath: a.absoluteOverridePath,
                onlineState: a.onlineState, offlineState: a.offlineState,
                extractedText: a.extractedText, lastError: nil
            )
        }

        let uNode = MessageNode(
            chatId: chatId, nodeId: uId, parentId: nil, childrenIds: [aId],
            role: "USER", timestampMs: nowMs, text: promptBody, thinking: "",
            toolsSummary: "", toolCalls: [], modelOrProvider: "You (Cherry-Picked)",
            origin: .cherryPickSynthesis, contentHash: Self.sha256Hex("USER|\(promptBody)"),
            attachments: boundAtts
        )
        let aNode = MessageNode(
            chatId: chatId, nodeId: aId, parentId: uId, childrenIds: [],
            role: "ASSISTANT", timestampMs: nowMs + 1, text: assistantReply, thinking: "",
            toolsSummary: "", toolCalls: [], modelOrProvider: providerBadge,
            origin: .cherryPickSynthesis, contentHash: Self.sha256Hex("ASSISTANT|\(assistantReply)"),
            attachments: [], provenance: provenance
        )

        _ = try upsertSessionGraph(
            chatId: chatId,
            accountEmail: "",
            title: title,
            createdAtMs: nowMs,
            updatedAtMs: nowMs + 1,
            capturedAtMs: nowMs + 1,
            activeLeafId: aId,
            nodes: [uNode, aNode],
            snapshotFolder: nil,
            onlineState: .localExtended,
            customChangeKind: .localFollowUpAdded,
            customSummary: "Created from cherry-picked excerpts (\(providerBadge))"
        )
        return chatId
    }

    /// Switches which branch leaf is active (for `< 2 of 3 >` regeneration/fork switcher).
    func switchActiveBranch(chatId: String, targetNodeId: String) throws {
        try queue.sync {
            let map = try fetchNodeMapLocked(chatId: chatId)
            guard map[targetNodeId] != nil else { return }
            // Walk down to the newest leaf below targetNodeId
            var leaf = targetNodeId
            var seen: Set<String> = [leaf]
            while let cur = map[leaf], let lastChild = cur.childrenIds.last, map[lastChild] != nil, seen.insert(lastChild).inserted {
                leaf = lastChild
            }
            let chain = Self.linearizeActiveBranch(nodes: map, activeLeafId: leaf)
            let replies = chain.filter { !$0.isUser }.count
            try run("UPDATE sessions SET active_leaf_id = ?, message_count = ?, reply_count = ? WHERE id = ?;",
                    binds: [leaf, chain.count, replies, chatId])
        }
    }

    // MARK: - Queries: Sessions, Messages, Revisions, Diffs, Time Travel

    func fetchAllSessions(account: String? = nil, folder: String? = nil) -> [ChatSessionSummary] {
        queue.sync {
            var sql = "SELECT \(Self.sessionSelectColumns) FROM sessions WHERE 1=1"
            var binds: [Any?] = []
            if let account, !account.isEmpty {
                sql += " AND account_email = ?"
                binds.append(account)
            }
            if let folder, !folder.isEmpty {
                sql += " AND folder_name = ?"
                binds.append(folder)
            }
            sql += " ORDER BY is_pinned DESC, updated_at_ms DESC, title ASC;"
            return (try? querySessionsLocked(sql, binds: binds)) ?? []
        }
    }

    func fetchSession(id: String) -> ChatSessionSummary? {
        queue.sync {
            let sql = "SELECT \(Self.sessionSelectColumns) FROM sessions WHERE id = ? LIMIT 1;"
            return (try? querySessionsLocked(sql, binds: [id]))?.first
        }
    }

    func fetchAccounts() -> [String] {
        queue.sync {
            var out: [String] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT DISTINCT account_email FROM sessions WHERE account_email != '' ORDER BY account_email;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    func fetchFolders() -> [String] {
        queue.sync {
            var set = Set<String>()
            for query in [
                "SELECT name FROM folders;",
                "SELECT DISTINCT folder_name FROM sessions WHERE folder_name IS NOT NULL AND folder_name != '';"
            ] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let c = sqlite3_column_text(stmt, 0) { set.insert(String(cString: c)) }
                    }
                }
                sqlite3_finalize(stmt)
            }
            return set.sorted()
        }
    }

    func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queue.sync {
            try? run("INSERT OR IGNORE INTO folders(name, created_at_ms) VALUES(?, ?);",
                     binds: [trimmed, Int64(Date().timeIntervalSince1970 * 1000)])
        }
    }

    func updateSessionOrganization(chatId: String, isPinned: Bool? = nil, folderName: String?? = nil, tags: [String]? = nil, notes: String? = nil) {
        queue.sync {
            if let isPinned {
                try? run("UPDATE sessions SET is_pinned = ? WHERE id = ?;", binds: [isPinned ? 1 : 0, chatId])
            }
            if let folderName {
                try? run("UPDATE sessions SET folder_name = ? WHERE id = ?;", binds: [folderName, chatId])
            }
            if let tags, let data = try? JSONEncoder().encode(tags), let json = String(data: data, encoding: .utf8) {
                try? run("UPDATE sessions SET tags_json = ? WHERE id = ?;", binds: [json, chatId])
            }
            if let notes {
                try? run("UPDATE sessions SET user_notes = ? WHERE id = ?;", binds: [notes, chatId])
            }
        }
    }

    func markSessionsDeletedUpstream(accountEmail: String, liveChatIds: Set<String>) {
        queue.sync {
            let current = (try? querySessionsLocked("""
                SELECT id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                       active_leaf_id, message_count, reply_count, branch_count, revision_count,
                       saved_att_count, missing_att_count, total_att_bytes, is_pinned, folder_name,
                       tags_json, user_notes, online_state, latest_snapshot_folder
                FROM sessions WHERE account_email = ?;
                """, binds: [accountEmail])) ?? []
            for s in current where !liveChatIds.contains(s.id) && s.onlineState == .synced {
                try? run("UPDATE sessions SET online_state = ? WHERE id = ?;",
                         binds: [SessionOnlineState.offlineOnly.rawValue, s.id])
            }
        }
    }

    /// Returns active branch messages + full DAG node map (for `< 2 of 3 >` sibling navigation & diffs).
    func fetchConversationThread(chatId: String, revision: ChatRevision? = nil) -> (messages: [MessageNode], allNodes: [String: MessageNode]) {
        queue.sync {
            let map = (try? fetchNodeMapLocked(chatId: chatId)) ?? [:]
            let atts = (try? fetchAttachmentsLocked(chatId: chatId)) ?? []
            let attByNode = Dictionary(grouping: atts, by: \.messageNodeId)
            var hydrated: [String: MessageNode] = [:]
            for (k, var v) in map {
                v.attachments = attByNode[k] ?? []
                hydrated[k] = v
            }
            if let revision, !revision.activeNodeIds.isEmpty {
                let revMsgs = revision.activeNodeIds.compactMap { hydrated[$0] }
                if !revMsgs.isEmpty { return (revMsgs, hydrated) }
            }
            let sessionLeaf = fetchSessionLeafLocked(chatId: chatId)
            let active = Self.linearizeActiveBranch(nodes: hydrated, activeLeafId: sessionLeaf)
            return (active, hydrated)
        }
    }

    func fetchRevisions(chatId: String) -> [ChatRevision] {
        queue.sync {
            (try? fetchRevisionsLocked(chatId: chatId)) ?? []
        }
    }

    /// Pure in-memory visual diff badge computation using already-loaded revisions & DAG nodes (zero SQLite lock).
    static func computeDiffBadges(
        revision: ChatRevision,
        revisions: [ChatRevision],
        allNodes: [String: MessageNode]
    ) -> [String: TurnDiffBadge] {
        guard let idx = revisions.firstIndex(where: { $0.id == revision.id }) else { return [:] }
        var out: [String: TurnDiffBadge] = [:]

        // Populate sibling `< 2 of 3 >` indicators from the DAG
        for nodeId in revision.activeNodeIds {
            if let node = allNodes[nodeId], let pid = node.parentId, let parent = allNodes[pid], parent.childrenIds.count > 1,
               let pos = parent.childrenIds.firstIndex(of: nodeId) {
                out[nodeId] = .alternateBranch(siblingIndex: pos + 1, siblingTotal: parent.childrenIds.count, siblingIds: parent.childrenIds)
            }
        }

        // Overlay revision-to-revision additions & edits
        if idx + 1 < revisions.count {
            let older = revisions[idx + 1]
            let olderSet = Set(older.activeNodeIds)
            let editedMap = Dictionary(
                revision.events.compactMap { e -> (String, String)? in
                    guard e.kind == .messageEdited, let nid = e.nodeId, let prev = e.previousText else { return nil }
                    return (nid, prev)
                },
                uniquingKeysWith: { first, _ in first }
            )
            for nodeId in revision.activeNodeIds {
                if let prevText = editedMap[nodeId] {
                    out[nodeId] = .edited(previousText: prevText)
                } else if !olderSet.contains(nodeId) {
                    out[nodeId] = .addedInRevision
                }
            }
        }
        return out
    }

    /// Computes visual diff badges comparing `revision` against the immediately older revision.
    func diffBadges(for chatId: String, revision: ChatRevision, allNodes: [String: MessageNode]) -> [String: TurnDiffBadge] {
        Self.computeDiffBadges(revision: revision, revisions: fetchRevisions(chatId: chatId), allNodes: allNodes)
    }

    // MARK: - Calendar Time Travel ("On This Day" + "Vault State As Of Day")

    func timeTravelSessions(on date: Date, mode: TimeTravelMode, calendar: Calendar = .current) -> [(session: ChatSessionSummary, jumpToNodeId: String?, revisionAtDay: ChatRevision?)] {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let startMs = Int64(start.timeIntervalSince1970 * 1000)
        let endMs = Int64(end.timeIntervalSince1970 * 1000)

        return queue.sync {
            let allSessions = (try? querySessionsLocked("SELECT \(Self.sessionSelectColumns) FROM sessions;", binds: [])) ?? []
            let byId = Dictionary(uniqueKeysWithValues: allSessions.map { ($0.id, $0) })

            switch mode {
            case .onThisDay:
                // Find every chat with messages sent on [startMs, endMs), or created/updated that day
                var matchedNodeByChat: [String: (String, Int64)] = [:]
                var stmt: OpaquePointer?
                let sql = """
                    SELECT chat_id, node_id, timestamp_ms FROM message_nodes
                    WHERE timestamp_ms >= ? AND timestamp_ms < ?
                    ORDER BY timestamp_ms ASC;
                    """
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_int64(stmt, 1, startMs)
                    sqlite3_bind_int64(stmt, 2, endMs)
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        guard let cChat = sqlite3_column_text(stmt, 0),
                              let cNode = sqlite3_column_text(stmt, 1) else { continue }
                        let cid = String(cString: cChat)
                        let nid = String(cString: cNode)
                        let ts = sqlite3_column_int64(stmt, 2)
                        if matchedNodeByChat[cid] == nil {
                            matchedNodeByChat[cid] = (nid, ts)
                        }
                    }
                }
                sqlite3_finalize(stmt)

                var results: [(ChatSessionSummary, String?, ChatRevision?)] = []
                for s in allSessions {
                    if let hit = matchedNodeByChat[s.id] {
                        results.append((s, hit.0, nil))
                    } else if (s.createdAtMs >= startMs && s.createdAtMs < endMs) || (s.updatedAtMs >= startMs && s.updatedAtMs < endMs) {
                        results.append((s, nil, nil))
                    }
                }
                return results.sorted { $0.0.updatedAtMs > $1.0.updatedAtMs }

            case .libraryAsOfDay:
                // Reconstruct each chat's latest revision captured on or before endMs
                var results: [(ChatSessionSummary, String?, ChatRevision?)] = []
                for (cid, var sess) in byId {
                    let revs = (try? fetchRevisionsLocked(chatId: cid)) ?? []
                    if let asOf = revs.first(where: { $0.capturedAtMs < endMs }) {
                        sess.title = asOf.title
                        sess.messageCount = asOf.messageCount
                        sess.savedAttachmentCount = asOf.savedAttachments
                        sess.missingAttachmentCount = asOf.missingAttachments
                        sess.latestSnapshotFolder = asOf.snapshotFolder ?? sess.latestSnapshotFolder
                        results.append((sess, asOf.activeNodeIds.last, asOf))
                    } else if sess.createdAtMs > 0 && sess.createdAtMs < endMs {
                        results.append((sess, nil, nil))
                    }
                }
                return results.sorted { $0.0.updatedAtMs > $1.0.updatedAtMs }
            }
        }
    }

    /// Returns the set of start-of-day timestamps that have conversation activity (for Calendar indicators).
    func activeDays(calendar: Calendar = .current) -> Set<DateComponents> {
        queue.sync {
            var days = Set<DateComponents>()
            for sql in [
                "SELECT timestamp_ms FROM message_nodes WHERE timestamp_ms > 0;",
                "SELECT captured_at_ms FROM chat_revisions WHERE captured_at_ms > 0;"
            ] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let ms = sqlite3_column_int64(stmt, 0)
                        let dt = Date(timeIntervalSince1970: Double(ms) / 1000.0)
                        days.insert(calendar.dateComponents([.year, .month, .day], from: dt))
                    }
                }
                sqlite3_finalize(stmt)
            }
            return days
        }
    }

    // MARK: - Attachments Registry & Local File Repair

    func fetchAttachments(chatId: String? = nil) -> [AttachmentRecord] {
        queue.sync {
            (try? fetchAttachmentsLocked(chatId: chatId)) ?? []
        }
    }

    /// Finds an already-verified offline copy across ANY snapshot or chat (for cross-snapshot self-healing!).
    func findExistingVerifiedAttachment(zFileId: String?, name: String, declaredSize: Int64) -> AttachmentRecord? {
        queue.sync {
            var stmt: OpaquePointer?
            if let zFileId, !zFileId.isEmpty {
                let sql = "SELECT id FROM attachments WHERE z_file_id = ? AND offline_state IN ('verified', 'healed', 'user_linked') LIMIT 1;"
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, zFileId, -1, SQLITE_TRANSIENT)
                    if sqlite3_step(stmt) == SQLITE_ROW, let cid = sqlite3_column_text(stmt, 0) {
                        let attId = String(cString: cid)
                        sqlite3_finalize(stmt)
                        return try? fetchAttachmentByIdLocked(attId)
                    }
                }
                sqlite3_finalize(stmt)
                stmt = nil
            }
            if declaredSize > 0 {
                let sql = "SELECT id FROM attachments WHERE name = ? AND actual_size = ? AND offline_state IN ('verified', 'healed', 'user_linked') LIMIT 1;"
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(stmt, 2, declaredSize)
                    if sqlite3_step(stmt) == SQLITE_ROW, let cid = sqlite3_column_text(stmt, 0) {
                        let attId = String(cString: cid)
                        sqlite3_finalize(stmt)
                        return try? fetchAttachmentByIdLocked(attId)
                    }
                }
                sqlite3_finalize(stmt)
            }
            return nil
        }
    }

    func updateAttachmentState(
        attachmentId: String,
        localRelPath: String? = nil,
        absOverridePath: String? = nil,
        actualSize: Int64? = nil,
        sha256: String? = nil,
        onlineState: AttachmentOnlineState? = nil,
        offlineState: AttachmentOfflineState? = nil,
        extractedText: String? = nil,
        lastError: String?? = nil
    ) {
        queue.sync {
            guard var current = try? fetchAttachmentByIdLocked(attachmentId) else { return }
            if let localRelPath { current.localRelativePath = localRelPath }
            if let absOverridePath { current.absoluteOverridePath = absOverridePath }
            if let actualSize { current.actualSize = actualSize }
            if let sha256 { current.sha256 = sha256 }
            if let onlineState { current.onlineState = onlineState }
            if let offlineState { current.offlineState = offlineState }
            if let extractedText { current.extractedText = extractedText }
            if let lastError { current.lastError = lastError }
            try? saveAttachmentLocked(current)
            try? refreshAttachmentCountsLocked(chatId: current.chatId)
            if let extractedText, !extractedText.isEmpty {
                try? run("DELETE FROM messages_fts WHERE chat_id = ? AND node_id = ? AND source_kind = 'attachment' AND title = ?;",
                         binds: [current.chatId, current.messageNodeId, current.name])
                let searchable = [current.name, extractedText].joined(separator: "\n")
                try? run("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, ?, 'attachment', ?, ?);",
                         binds: [current.chatId, current.messageNodeId, current.name, searchable])
                if let vec = LocalSemanticEmbedder.embed("\(current.name): \(extractedText)") {
                    let snip = "\(current.name): " + String(extractedText.replacingOccurrences(of: "\n", with: " ").prefix(140))
                    try? saveEmbeddingLocked(
                        chunkId: "\(current.chatId)|att|\(current.id)",
                        chatId: current.chatId,
                        nodeId: current.messageNodeId,
                        timestampMs: current.timestampMs,
                        snippet: snip,
                        vector: vec,
                        role: "ATTACHMENT"
                    )
                }
            }
        }
    }

    // MARK: - Unified Hybrid Search (SQLite FTS5 Keyword + NLEmbedding/Accelerate Semantic RRF)

    private func loadEmbeddingCacheLocked() -> [CachedEmbeddingRow] {
        if let cached = embeddingCache { return cached }
        var rows: [CachedEmbeddingRow] = []
        var stmt: OpaquePointer?
        let sql = "SELECT chunk_id, chat_id, node_id, timestamp_ms, snippet, dim, vector, role FROM message_embeddings;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let dim = Int(sqlite3_column_int(stmt, 5))
                let byteCount = Int(sqlite3_column_bytes(stmt, 6))
                guard dim > 0, byteCount == dim * MemoryLayout<Float>.size,
                      let rawPtr = sqlite3_column_blob(stmt, 6) else { continue }
                let floatPtr = rawPtr.assumingMemoryBound(to: Float.self)
                let vec = Array(UnsafeBufferPointer(start: floatPtr, count: dim))
                let chunkId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let cid = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let rawNid = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                let nid = (rawNid?.isEmpty == false) ? rawNid : nil
                let ts = sqlite3_column_int64(stmt, 3)
                let snip = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                let role = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
                rows.append(CachedEmbeddingRow(
                    chunkId: chunkId, chatId: cid, nodeId: nid, timestampMs: ts,
                    snippet: snip, upperRole: role.uppercased(), dim: dim, vector: vec
                ))
            }
        }
        sqlite3_finalize(stmt)
        embeddingCache = rows
        return rows
    }

    /// Returns message-level and attachment-level hybrid search hits (without collapsing to 1 per chat),
    /// filtered by speaker (`What I Said`, `My Words + Files`, `AI Replies`, `Files & OCR`), match mode,
    /// date range, and source.
    ///
    /// Lock-minimal 4-phase design so typing in the search bar never stalls the Main Thread:
    ///   A. Run `NLEmbedding` neural inference outside `queue.sync` (skipped for 1–2 Latin chars in hybrid mode).
    ///   B. Short `queue.sync` for FTS5 `MATCH` + in-memory semantic vector cache snapshot.
    ///   C. Pure-memory Accelerate `vDSP_dotpr` cosine scan completely outside `queue.sync`.
    ///   D. Short `queue.sync` hydrating ONLY matched `node_id`s & attachments for matched chats.
    func searchHits(query: String, filter: SearchFilter = SearchFilter()) -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        struct RawKWHit {
            let chatId: String
            let nodeId: String?
            let kind: String      // "title" | "zcode_meta" | "message" | "attachment"
            let ftsTitle: String  // attachment name when kind == "attachment"
            let snippet: String
        }
        struct RawSemHit {
            let chunkId: String
            let chatId: String
            let nodeId: String?
            let kind: String      // "title" | "zcode_meta" | "message" | "attachment"
            let attachmentIdHint: String?
            let snippet: String
            let similarity: Float
            let ts: Int64
        }

        // Phase A (NO SQLite lock): compute query embedding only when semantic search is active & query is meaningful
        let hasCJK = trimmed.unicodeScalars.contains { $0.value >= 0x2E80 }
        let shouldRunSemantic = (filter.mode == .semanticOnly)
            || (filter.mode == .hybrid && (trimmed.count >= 3 || hasCJK))
        let qVec: [Float]? = shouldRunSemantic ? LocalSemanticEmbedder.embed(trimmed) : nil
        let ftsQuery: String? = (filter.mode != .semanticOnly) ? Self.makeSafeFTSQuery(trimmed) : nil

        // Phase B (Brief SQLite lock #1): FTS5 MATCH + snapshot of cached semantic embeddings
        let (keywordHits, cachedEmbeddings): ([RawKWHit], [CachedEmbeddingRow]) = queue.sync {
            var kwHits: [RawKWHit] = []
            if let ftsQuery {
                var stmt: OpaquePointer?
                let sql = """
                    SELECT chat_id, node_id, source_kind, title, snippet(messages_fts, 4, '', '', ' … ', 22), bm25(messages_fts, 5.0, 1.0) AS rank
                    FROM messages_fts
                    WHERE messages_fts MATCH ?
                    ORDER BY rank ASC
                    LIMIT 220;
                    """
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let cid = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                        let rawNid = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                        let nid = (rawNid?.isEmpty == false) ? rawNid : nil
                        let kind = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "message"
                        let titleCol = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                        let snip = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                        if !cid.isEmpty {
                            kwHits.append(RawKWHit(chatId: cid, nodeId: nid, kind: kind, ftsTitle: titleCol, snippet: snip))
                        }
                    }
                }
                sqlite3_finalize(stmt)
            }
            let embSnapshot: [CachedEmbeddingRow] = (qVec != nil) ? loadEmbeddingCacheLocked() : []
            return (kwHits, embSnapshot)
        }

        // Phase C (NO SQLite lock): Pure-memory SIMD cosine scan via Apple Accelerate vDSP
        var semanticHits: [RawSemHit] = []
        if let qVec, !cachedEmbeddings.isEmpty {
            let qDim = qVec.count
            for row in cachedEmbeddings {
                guard row.dim == qDim else { continue }
                if !row.upperRole.isEmpty {
                    switch filter.speaker {
                    case .userOnly where !row.upperRole.contains("USER"):
                        continue
                    case .assistantOnly where !row.upperRole.contains("ASSISTANT"):
                        continue
                    case .attachmentsOnly where row.upperRole != "ATTACHMENT":
                        continue
                    case .userAndFiles where !row.upperRole.contains("USER") && row.upperRole != "ATTACHMENT" && row.upperRole != "ZCODE_META":
                        continue
                    default:
                        break
                    }
                }
                let sim: Float = row.vector.withUnsafeBufferPointer { buf in
                    LocalSemanticEmbedder.cosineSimilarity(qVec, buf)
                }
                if sim >= 0.34 {
                    let kind: String
                    var attIdHint: String? = nil
                    if row.chunkId.hasSuffix("|title") {
                        kind = "title"
                    } else if row.chunkId.hasSuffix("|zcode_meta") {
                        kind = "zcode_meta"
                    } else if let range = row.chunkId.range(of: "|att|") {
                        kind = "attachment"
                        attIdHint = String(row.chunkId[range.upperBound...])
                    } else {
                        kind = "message"
                    }
                    semanticHits.append(RawSemHit(
                        chunkId: row.chunkId, chatId: row.chatId, nodeId: row.nodeId, kind: kind,
                        attachmentIdHint: attIdHint, snippet: row.snippet, similarity: sim, ts: row.timestampMs
                    ))
                }
            }
            semanticHits.sort { $0.similarity > $1.similarity }
            if semanticHits.count > 160 { semanticHits = Array(semanticHits.prefix(160)) }
        }

        guard !keywordHits.isEmpty || !semanticHits.isEmpty else { return [] }

        // Phase D (Brief SQLite lock #2): Filter allowed sessions, hydrate ONLY matched nodes & attachments, fuse RRF
        return queue.sync { () -> [SearchHit] in
            let sessions = fetchAllSessionsUnlocked(account: filter.account)
            let projectNamesById = fetchZCodeProjectNameMapLocked()
            let allowedSessionsById: [String: ChatSessionSummary] = {
                var map: [String: ChatSessionSummary] = [:]
                let allowedSources = filter.sourceKinds.map { Set($0) }
                let allowedProjects: Set<String>? = {
                    guard let pids = filter.projectIds, !pids.isEmpty else { return nil }
                    return Set(pids)
                }()
                for s in sessions {
                    if filter.onlyWithFiles && (s.savedAttachmentCount + s.missingAttachmentCount) == 0 { continue }
                    if let allowedSources, !allowedSources.contains(s.sourceKind) { continue }
                    if let allowedProjects {
                        guard let pid = s.projectId, allowedProjects.contains(pid) else { continue }
                    }
                    map[s.id] = s
                }
                return map
            }()

            var candidateChatIds = Set<String>()
            var matchedNodeIdsByChat: [String: Set<String>] = [:]
            for h in keywordHits where allowedSessionsById[h.chatId] != nil {
                candidateChatIds.insert(h.chatId)
                if let nid = h.nodeId, !nid.isEmpty {
                    matchedNodeIdsByChat[h.chatId, default: []].insert(nid)
                }
            }
            for h in semanticHits where allowedSessionsById[h.chatId] != nil {
                candidateChatIds.insert(h.chatId)
                if let nid = h.nodeId, !nid.isEmpty {
                    matchedNodeIdsByChat[h.chatId, default: []].insert(nid)
                }
            }
            guard !candidateChatIds.isEmpty else { return [] }

            var nodesByChat: [String: [String: MessageNode]] = [:]
            var attsByChat: [String: [AttachmentRecord]] = [:]
            var attNameById: [String: String] = [:]
            for cid in candidateChatIds {
                if let nids = matchedNodeIdsByChat[cid], !nids.isEmpty {
                    nodesByChat[cid] = (try? fetchNodesByIdsLocked(chatId: cid, nodeIds: nids)) ?? [:]
                }
                let atts = (try? fetchAttachmentsLocked(chatId: cid)) ?? []
                attsByChat[cid] = atts
                for a in atts { attNameById[a.id] = a.name }
            }

            // Reciprocal Rank Fusion (RRF) at hit granularity
            struct HitAgg {
                let key: String
                let chatId: String
                let nodeId: String?
                let kind: String
                var ftsTitle: String = ""
                var attachmentIdHint: String? = nil
                var rrfScore: Double = 0
                var snippet: String = ""
                var hasKeyword = false
                var hasSemantic = false
                var matchedDateMs: Int64 = 0
            }
            var fused: [String: HitAgg] = [:]

            var kwRank = 0
            var seenKwKeys = Set<String>()
            for hit in keywordHits where allowedSessionsById[hit.chatId] != nil {
                let disc = hit.kind == "attachment" ? "|\(hit.ftsTitle)" : ""
                let key = "\(hit.chatId)|\(hit.nodeId ?? "")|\(hit.kind)\(disc)"
                guard seenKwKeys.insert(key).inserted else { continue }
                kwRank += 1
                var agg = fused[key] ?? HitAgg(key: key, chatId: hit.chatId, nodeId: hit.nodeId, kind: hit.kind)
                agg.rrfScore += 1.0 / Double(50 + kwRank)
                agg.hasKeyword = true
                agg.ftsTitle = hit.ftsTitle
                agg.snippet = hit.snippet.replacingOccurrences(of: "\n", with: " ")
                fused[key] = agg
            }

            var semRank = 0
            var seenSemKeys = Set<String>()
            for hit in semanticHits where allowedSessionsById[hit.chatId] != nil {
                let disc: String = {
                    if hit.kind == "attachment" {
                        if let aid = hit.attachmentIdHint, let name = attNameById[aid] {
                            return "|\(name)"
                        }
                        return "|\(hit.chunkId)"
                    }
                    return ""
                }()
                let key = "\(hit.chatId)|\(hit.nodeId ?? "")|\(hit.kind)\(disc)"
                guard seenSemKeys.insert(key).inserted else { continue }
                semRank += 1
                var agg = fused[key] ?? HitAgg(key: key, chatId: hit.chatId, nodeId: hit.nodeId, kind: hit.kind)
                agg.rrfScore += (1.0 / Double(55 + semRank)) * Double(max(0.5, hit.similarity))
                agg.hasSemantic = true
                if agg.attachmentIdHint == nil { agg.attachmentIdHint = hit.attachmentIdHint }
                if agg.snippet.isEmpty { agg.snippet = hit.snippet }
                if agg.matchedDateMs == 0 && hit.ts > 0 { agg.matchedDateMs = hit.ts }
                fused[key] = agg
            }

            guard !fused.isEmpty else { return [] }

            // Build rich SearchHit values and apply speaker + date range filters
            var out: [SearchHit] = []
            for agg in fused.values {
                guard let session = allowedSessionsById[agg.chatId] else { continue }
                let chatNodes = nodesByChat[agg.chatId] ?? [:]
                let chatAtts = attsByChat[agg.chatId] ?? []
                let projName = session.projectId.flatMap { projectNamesById[$0] }

                let matchSource: SearchMatchSource = {
                    if agg.hasKeyword && agg.hasSemantic { return .hybridBoth }
                    if agg.hasKeyword {
                        if agg.kind == "title" || agg.kind == "zcode_meta" { return .keywordTitle }
                        if agg.kind == "attachment" { return .attachmentText }
                        return .keywordMessage
                    }
                    return .semanticMeaning
                }()

                if agg.kind == "attachment" {
                    guard filter.speaker == .all || filter.speaker == .userAndFiles || filter.speaker == .attachmentsOnly else {
                        continue
                    }
                    var matchedAtt: AttachmentRecord? = nil
                    if let aid = agg.attachmentIdHint {
                        matchedAtt = chatAtts.first(where: { $0.id == aid })
                    }
                    if matchedAtt == nil, !agg.ftsTitle.isEmpty {
                        matchedAtt = chatAtts.first(where: {
                            $0.name == agg.ftsTitle && (agg.nodeId == nil || $0.messageNodeId == agg.nodeId)
                        }) ?? chatAtts.first(where: { $0.name == agg.ftsTitle })
                    }
                    if matchedAtt == nil, let nid = agg.nodeId {
                        matchedAtt = chatAtts.first(where: { $0.messageNodeId == nid })
                    }
                    let ts = matchedAtt?.timestampMs ?? (agg.matchedDateMs > 0 ? agg.matchedDateMs : session.updatedAtMs)
                    if let sMs = filter.startDateMs, ts > 0, ts < sMs { continue }
                    if let eMs = filter.endDateMs, ts > 0, ts >= eMs { continue }

                    let full = matchedAtt?.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let fallbackName = matchedAtt?.name ?? (agg.ftsTitle.isEmpty ? "Attached File" : agg.ftsTitle)
                    let displaySnippet = agg.snippet.isEmpty
                        ? (full.isEmpty ? fallbackName : String(full.replacingOccurrences(of: "\n", with: " ").prefix(200)))
                        : agg.snippet
                    out.append(SearchHit(
                        id: agg.key,
                        chatId: session.id,
                        chatTitle: session.title,
                        nodeId: matchedAtt?.messageNodeId ?? agg.nodeId,
                        role: "ATTACHMENT",
                        speakerLabel: fallbackName,
                        timestampMs: ts,
                        snippet: displaySnippet,
                        fullText: full.isEmpty ? fallbackName : full,
                        matchSource: matchSource,
                        score: agg.rrfScore,
                        matchedAttachment: matchedAtt,
                        turnAttachments: matchedAtt.map { [$0] } ?? [],
                        sourceKind: session.sourceKind,
                        projectId: session.projectId,
                        projectName: projName
                    ))
                } else if agg.kind == "zcode_meta" {
                    guard filter.speaker == .all || filter.speaker == .userAndFiles else { continue }
                    let ts = session.updatedAtMs > 0 ? session.updatedAtMs : session.createdAtMs
                    if let sMs = filter.startDateMs, ts > 0, ts < sMs { continue }
                    if let eMs = filter.endDateMs, ts > 0, ts >= eMs { continue }
                    let contextText = Self.formatZCodeTaskMetaText(session: session, projectName: projName, gitRemote: nil)
                    let snip = agg.snippet.isEmpty
                        ? String(contextText.replacingOccurrences(of: "\n", with: " ").prefix(220))
                        : agg.snippet
                    out.append(SearchHit(
                        id: agg.key,
                        chatId: session.id,
                        chatTitle: session.title,
                        nodeId: nil,
                        role: "ZCODE_META",
                        speakerLabel: projName.map { "ZCode · \($0)" } ?? "ZCode Task",
                        timestampMs: ts,
                        snippet: snip,
                        fullText: contextText,
                        matchSource: matchSource,
                        score: agg.rrfScore,
                        matchedAttachment: nil,
                        turnAttachments: chatAtts,
                        sourceKind: session.sourceKind,
                        projectId: session.projectId,
                        projectName: projName
                    ))
                } else if agg.kind == "title" {
                    guard filter.speaker == .all else { continue }
                    let ts = session.updatedAtMs
                    if let sMs = filter.startDateMs, ts > 0, ts < sMs { continue }
                    if let eMs = filter.endDateMs, ts > 0, ts >= eMs { continue }
                    let titleLabel = projName.map { "ZCode · \($0) — \(session.title)" } ?? session.title
                    out.append(SearchHit(
                        id: agg.key,
                        chatId: session.id,
                        chatTitle: session.title,
                        nodeId: nil,
                        role: "TITLE",
                        speakerLabel: session.sourceKind == .zcode ? "ZCode Task Title" : "Chat Title",
                        timestampMs: ts,
                        snippet: titleLabel,
                        fullText: titleLabel,
                        matchSource: matchSource,
                        score: agg.rrfScore,
                        matchedAttachment: nil,
                        turnAttachments: session.sourceKind == .zcode ? chatAtts : [],
                        sourceKind: session.sourceKind,
                        projectId: session.projectId,
                        projectName: projName
                    ))
                } else {
                    guard let nid = agg.nodeId, let node = chatNodes[nid] else { continue }
                    let isUser = node.isUser
                    switch filter.speaker {
                    case .all:
                        break
                    case .userOnly, .userAndFiles:
                        guard isUser else { continue }
                    case .assistantOnly:
                        guard !isUser else { continue }
                    case .attachmentsOnly:
                        continue
                    }
                    let ts = node.timestampMs > 0 ? node.timestampMs : (agg.matchedDateMs > 0 ? agg.matchedDateMs : session.updatedAtMs)
                    if let sMs = filter.startDateMs, ts > 0, ts < sMs { continue }
                    if let eMs = filter.endDateMs, ts > 0, ts >= eMs { continue }

                    let turnAtts = chatAtts.filter { $0.messageNodeId == node.nodeId }
                    let speaker = isUser ? "You" : (node.modelOrProvider.isEmpty ? "AI" : node.modelOrProvider)
                    let snip = agg.snippet.isEmpty
                        ? String(node.text.replacingOccurrences(of: "\n", with: " ").prefix(220))
                        : agg.snippet
                    out.append(SearchHit(
                        id: agg.key,
                        chatId: session.id,
                        chatTitle: session.title,
                        nodeId: node.nodeId,
                        role: node.role,
                        speakerLabel: speaker,
                        timestampMs: ts,
                        snippet: snip,
                        fullText: node.text,
                        matchSource: matchSource,
                        score: agg.rrfScore,
                        matchedAttachment: nil,
                        turnAttachments: turnAtts,
                        sourceKind: session.sourceKind,
                        projectId: session.projectId,
                        projectName: projName
                    ))
                }
            }

            return out.sorted {
                if abs($0.score - $1.score) > 1e-9 { return $0.score > $1.score }
                return $0.timestampMs > $1.timestampMs
            }
        }
    }

    /// Collapses message/attachment-level `SearchHit`s into chat-level `SearchResultItem`s purely in memory
    /// (zero extra SQLite work — avoids running hybrid search twice per keystroke!).
    static func summarizeSearchResults(from hits: [SearchHit]) -> [SearchResultItem] {
        var bestByChat: [String: SearchHit] = [:]
        var scoreSumByChat: [String: Double] = [:]
        for hit in hits {
            scoreSumByChat[hit.chatId, default: 0] += hit.score
            if let existing = bestByChat[hit.chatId] {
                if hit.score > existing.score {
                    bestByChat[hit.chatId] = hit
                }
            } else {
                bestByChat[hit.chatId] = hit
            }
        }
        return bestByChat.values
            .map { best in
                SearchResultItem(
                    chatId: best.chatId,
                    matchedNodeId: best.nodeId,
                    snippet: best.snippet,
                    matchSource: best.matchSource,
                    score: scoreSumByChat[best.chatId] ?? best.score,
                    matchedDateMs: best.timestampMs > 0 ? best.timestampMs : nil
                )
            }
            .sorted { $0.score > $1.score }
    }

    /// Fetches the immediate parent and first reply around a matched turn so users can peek context on short "What I said" hits.
    func fetchTurnContext(chatId: String, nodeId: String) -> (parent: MessageNode?, node: MessageNode?, firstReply: MessageNode?) {
        queue.sync {
            let map = (try? fetchNodeMapLocked(chatId: chatId)) ?? [:]
            guard let node = map[nodeId] else { return (nil, nil, nil) }
            let parent = node.parentId.flatMap { map[$0] }
            let reply = node.childrenIds.compactMap { map[$0] }.first
            return (parent, node, reply)
        }
    }

    func search(query: String, account: String? = nil, onlyWithFiles: Bool = false) -> [SearchResultItem] {
        var filter = SearchFilter()
        filter.account = account
        filter.onlyWithFiles = onlyWithFiles
        return search(query: query, filter: filter)
    }

    func search(query: String, filter: SearchFilter) -> [SearchResultItem] {
        Self.summarizeSearchResults(from: searchHits(query: query, filter: filter))
    }

    // MARK: - Persistent Saved Clips & Durable File Preservation + Transcription

    /// Preserves a durable SHA-256-deduplicated copy of an attached photo, PDF, or file under
    /// `_vault_files/clips/` and extracts/transcribes its text (PDFKit + scanned-PDF/photo Vision OCR + RTF/text)
    /// whenever text is present. Also backfills `attachments` & `messages_fts` for vault attachments.
    func preserveAndTranscribeFile(
        sourceURL: URL,
        existingAttachment: AttachmentRecord? = nil,
        highAccuracyOCR: Bool = true
    ) -> (preservedURL: URL?, transcribedText: String?, sha256: String?, mimeType: String?) {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            return (nil, existingAttachment?.extractedText, existingAttachment?.sha256, existingAttachment?.mimeType)
        }

        let name = existingAttachment?.name ?? sourceURL.lastPathComponent
        let category = AttachmentCategory.classify(name: name, kind: existingAttachment?.kind ?? "file", mimeType: existingAttachment?.mimeType)
        let sha = existingAttachment?.sha256 ?? Self.sha256File(at: sourceURL)

        // Ensure a durable offline copy inside `_vault_files/clips/` so clips never lose files moved/deleted elsewhere
        let clipsDir = backupRootURL
            .appendingPathComponent("_vault_files", isDirectory: true)
            .appendingPathComponent("clips", isDirectory: true)
        var preservedURL: URL = sourceURL
        do {
            try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
            let safeBase = Self.sanitizeClipFileName(name)
            let prefix = String((sha ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")).prefix(12))
            let destURL = clipsDir.appendingPathComponent("\(prefix)_\(safeBase)")
            if sourceURL.standardizedFileURL.path == destURL.standardizedFileURL.path {
                preservedURL = destURL
            } else if FileManager.default.fileExists(atPath: destURL.path) {
                preservedURL = destURL
            } else {
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
                preservedURL = destURL
            }
        } catch {
            preservedURL = sourceURL
        }

        // Reuse existing extracted text if present, otherwise run on-demand PDFKit / Vision OCR / text transcription
        let existingClean = existingAttachment?.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcribed: String?
        if !existingClean.isEmpty {
            transcribed = existingClean
        } else {
            transcribed = AttachmentTextExtractor.extractText(
                from: preservedURL,
                category: category,
                maxChars: 32_000,
                highAccuracyOCR: highAccuracyOCR
            )
        }

        // Backfill newly transcribed text into the Vault attachment record & FTS index for future searches
        if let att = existingAttachment,
           existingClean.isEmpty,
           let newlyTranscribed = transcribed,
           !newlyTranscribed.isEmpty {
            updateAttachmentState(attachmentId: att.id, extractedText: newlyTranscribed)
        }

        let mime = existingAttachment?.mimeType ?? Self.inferMimeType(for: name)
        return (preservedURL, transcribed, sha, mime)
    }

    private static func sanitizeClipFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- "))
        let cleaned = base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let out = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? "attached_file" : String(out.prefix(120))
    }

    private static func inferMimeType(for name: String) -> String {
        switch URL(fileURLWithPath: name).pathExtension.lowercased() {
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "gif": return "image/gif"
        case "txt", "md", "log": return "text/plain"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "rtf": return "application/rtf"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        default: return "application/octet-stream"
        }
    }

    func fetchAllClips() -> [SavedClip] {
        queue.sync {
            (try? fetchAllClipsLocked()) ?? []
        }
    }

    func fetchClip(id: String) -> SavedClip? {
        queue.sync {
            try? fetchClipByIdLocked(id)
        }
    }

    func saveClip(_ clip: SavedClip) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE;")
            do {
                let recipeJSON: String? = clip.queryRecipe
                    .flatMap { try? JSONEncoder().encode($0) }
                    .flatMap { String(data: $0, encoding: .utf8) }
                let tagsJSON = (try? String(data: JSONEncoder().encode(clip.tags), encoding: .utf8)) ?? "[]"
                let hiddenChatsJSON = (try? String(data: JSONEncoder().encode(clip.hiddenChatKeys), encoding: .utf8)) ?? "[]"
                let hiddenProjectsJSON = (try? String(data: JSONEncoder().encode(clip.hiddenZCodeProjects), encoding: .utf8)) ?? "[]"
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let created = clip.createdAtMs > 0 ? clip.createdAtMs : nowMs
                let updated = clip.updatedAtMs > 0 ? clip.updatedAtMs : nowMs

                try run("""
                    INSERT INTO saved_clips(
                        id, title, notes, clip_mode, query_recipe_json, default_prompt,
                        tags_json, is_pinned, created_at_ms, updated_at_ms,
                        show_chat_titles, show_zcode_project_names,
                        hidden_chat_keys_json, hidden_zcode_projects_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title,
                        notes = excluded.notes,
                        clip_mode = excluded.clip_mode,
                        query_recipe_json = excluded.query_recipe_json,
                        default_prompt = excluded.default_prompt,
                        tags_json = excluded.tags_json,
                        is_pinned = excluded.is_pinned,
                        updated_at_ms = excluded.updated_at_ms,
                        show_chat_titles = excluded.show_chat_titles,
                        show_zcode_project_names = excluded.show_zcode_project_names,
                        hidden_chat_keys_json = excluded.hidden_chat_keys_json,
                        hidden_zcode_projects_json = excluded.hidden_zcode_projects_json;
                    """, binds: [
                        clip.id, clip.title, clip.notes, clip.mode.rawValue, recipeJSON,
                        clip.defaultPrompt, tagsJSON, clip.isPinned ? 1 : 0, created, updated,
                        clip.showChatTitles ? 1 : 0, clip.showZCodeProjectNames ? 1 : 0,
                        hiddenChatsJSON, hiddenProjectsJSON
                    ])

                try run("DELETE FROM clip_items WHERE clip_id = ?;", binds: [clip.id])
                for (idx, item) in clip.items.enumerated() {
                    try insertClipItemLocked(item, clipId: clip.id, position: idx)
                }
                try exec("COMMIT;")
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    @discardableResult
    func appendItems(_ newItems: [ClipItem], toClipId clipId: String, mergingQuery: String? = nil) throws -> Int {
        try queue.sync {
            guard var clip = try fetchClipByIdLocked(clipId) else { return 0 }
            var existingKeys = Set(clip.items.map(\.dedupKey))
            var added = 0
            for var item in newItems {
                guard existingKeys.insert(item.dedupKey).inserted else { continue }
                item.clipId = clip.id
                item.position = clip.items.count
                clip.items.append(item)
                added += 1
            }
            if let q = mergingQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                if var recipe = clip.queryRecipe {
                    if !recipe.queries.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) {
                        recipe.queries.append(q)
                        clip.queryRecipe = recipe
                    }
                } else {
                    clip.queryRecipe = ClipQueryRecipe(queries: [q], filter: SearchFilter(), includeUserAttachments: true)
                }
            }
            guard added > 0 || mergingQuery != nil else { return 0 }
            clip.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

            try exec("BEGIN IMMEDIATE;")
            do {
                let recipeJSON: String? = clip.queryRecipe
                    .flatMap { try? JSONEncoder().encode($0) }
                    .flatMap { String(data: $0, encoding: .utf8) }
                try run("UPDATE saved_clips SET query_recipe_json = ?, updated_at_ms = ? WHERE id = ?;",
                        binds: [recipeJSON, clip.updatedAtMs, clip.id])
                try run("DELETE FROM clip_items WHERE clip_id = ?;", binds: [clip.id])
                for (idx, item) in clip.items.enumerated() {
                    try insertClipItemLocked(item, clipId: clip.id, position: idx)
                }
                try exec("COMMIT;")
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
            return added
        }
    }

    func updateClipMetadata(
        clipId: String,
        title: String? = nil,
        notes: String? = nil,
        defaultPrompt: String? = nil,
        isPinned: Bool? = nil,
        mode: ClipMode? = nil
    ) throws {
        try queue.sync {
            guard var clip = try fetchClipByIdLocked(clipId) else { return }
            if let title { clip.title = title }
            if let notes { clip.notes = notes }
            if let defaultPrompt { clip.defaultPrompt = defaultPrompt }
            if let isPinned { clip.isPinned = isPinned }
            if let mode { clip.mode = mode }
            clip.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            try run("""
                UPDATE saved_clips
                SET title = ?, notes = ?, default_prompt = ?, is_pinned = ?, clip_mode = ?, updated_at_ms = ?
                WHERE id = ?;
                """, binds: [
                    clip.title, clip.notes, clip.defaultPrompt,
                    clip.isPinned ? 1 : 0, clip.mode.rawValue, clip.updatedAtMs, clip.id
                ])
        }
    }

    func deleteClip(id: String) throws {
        try queue.sync {
            try run("DELETE FROM clip_items WHERE clip_id = ?;", binds: [id])
            try run("DELETE FROM clip_runs WHERE clip_id = ?;", binds: [id])
            try run("DELETE FROM saved_clips WHERE id = ?;", binds: [id])
        }
    }

    func recordClipRun(_ runRecord: ClipRunRecord) throws {
        try queue.sync {
            try run("""
                INSERT OR REPLACE INTO clip_runs(
                    id, clip_id, provider_kind, provider_badge, model_name, prompt_text, result_chat_id, ran_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """, binds: [
                    runRecord.id, runRecord.clipId, runRecord.providerKind, runRecord.providerBadge,
                    runRecord.modelName, runRecord.promptText, runRecord.resultChatId, runRecord.ranAtMs
                ])
            try run("UPDATE saved_clips SET updated_at_ms = ? WHERE id = ?;",
                    binds: [max(runRecord.ranAtMs, Int64(Date().timeIntervalSince1970 * 1000)), runRecord.clipId])
        }
    }

    func fetchClipRuns(clipId: String) -> [ClipRunRecord] {
        queue.sync {
            var stmt: OpaquePointer?
            let sql = """
                SELECT id, clip_id, provider_kind, provider_badge, model_name, prompt_text, result_chat_id, ran_at_ms
                FROM clip_runs WHERE clip_id = ? ORDER BY ran_at_ms DESC LIMIT 50;
                """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, clipId, -1, SQLITE_TRANSIENT)
            var list: [ClipRunRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                list.append(ClipRunRecord(
                    id: colString(stmt, 0),
                    clipId: colString(stmt, 1),
                    providerKind: colString(stmt, 2),
                    providerBadge: colString(stmt, 3),
                    modelName: colString(stmt, 4),
                    promptText: colString(stmt, 5),
                    resultChatId: colOptString(stmt, 6),
                    ranAtMs: sqlite3_column_int64(stmt, 7)
                ))
            }
            return list
        }
    }

    private func insertClipItemLocked(_ item: ClipItem, clipId: String, position: Int) throws {
        try run("""
            INSERT OR REPLACE INTO clip_items(
                id, clip_id, position, item_kind, chat_id, chat_title, node_id, role, speaker_label,
                timestamp_ms, source_query, match_source, language, original_text, edited_text,
                transcribed_text, attachment_id, attachment_name, attachment_mime, attachment_category,
                attachment_sha256, local_file_path, is_included,
                turn_index, is_direct_hit, topic_segment_id, prune_reason,
                source_kind, project_name
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """, binds: [
                item.id, clipId, position, item.kind.rawValue, item.chatId, item.chatTitle,
                item.nodeId, item.role, item.speakerLabel, item.timestampMs, item.sourceQuery,
                item.matchSource, item.language, item.originalText, item.editedText,
                item.transcribedText, item.attachmentId, item.attachmentName, item.attachmentMime,
                item.attachmentCategoryRaw, item.attachmentSha256, item.localFilePath,
                item.isIncluded ? 1 : 0,
                item.turnIndex, item.isDirectHit ? 1 : 0, item.topicSegmentId, item.pruneReason,
                item.sourceKind?.rawValue, item.projectName
            ])
    }

    private func fetchAllClipsLocked() throws -> [SavedClip] {
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, title, notes, clip_mode, query_recipe_json, default_prompt,
                   tags_json, is_pinned, created_at_ms, updated_at_ms,
                   show_chat_titles, show_zcode_project_names,
                   hidden_chat_keys_json, hidden_zcode_projects_json
            FROM saved_clips
            ORDER BY is_pinned DESC, updated_at_ms DESC;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var clips: [SavedClip] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var clip = readClipRow(stmt)
            clip.items = (try? fetchClipItemsLocked(clipId: clip.id)) ?? []
            clip.runCount = (try? scalarIntLocked("SELECT COUNT(*) FROM clip_runs WHERE clip_id = ?;", binds: [clip.id])) ?? 0
            clips.append(clip)
        }
        return clips
    }

    private func fetchClipByIdLocked(_ id: String) throws -> SavedClip? {
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, title, notes, clip_mode, query_recipe_json, default_prompt,
                   tags_json, is_pinned, created_at_ms, updated_at_ms,
                   show_chat_titles, show_zcode_project_names,
                   hidden_chat_keys_json, hidden_zcode_projects_json
            FROM saved_clips WHERE id = ? LIMIT 1;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        var clip = readClipRow(stmt)
        clip.items = (try? fetchClipItemsLocked(clipId: clip.id)) ?? []
        clip.runCount = (try? scalarIntLocked("SELECT COUNT(*) FROM clip_runs WHERE clip_id = ?;", binds: [clip.id])) ?? 0
        return clip
    }

    private func readClipRow(_ stmt: OpaquePointer?) -> SavedClip {
        let recipe = colOptString(stmt, 4).flatMap { try? JSONDecoder().decode(ClipQueryRecipe.self, from: Data($0.utf8)) }
        let tags = (try? JSONDecoder().decode([String].self, from: Data(colString(stmt, 6).utf8))) ?? []
        let hiddenChats = (try? JSONDecoder().decode([String].self, from: Data(colString(stmt, 12).utf8))) ?? []
        let hiddenProjects = (try? JSONDecoder().decode([String].self, from: Data(colString(stmt, 13).utf8))) ?? []
        return SavedClip(
            id: colString(stmt, 0),
            title: colString(stmt, 1),
            notes: colString(stmt, 2),
            mode: ClipMode(rawValue: colString(stmt, 3)) ?? .staticSnapshot,
            queryRecipe: recipe,
            defaultPrompt: colString(stmt, 5),
            tags: tags,
            isPinned: sqlite3_column_int(stmt, 7) != 0,
            createdAtMs: sqlite3_column_int64(stmt, 8),
            updatedAtMs: sqlite3_column_int64(stmt, 9),
            items: [],
            runCount: 0,
            showChatTitles: sqlite3_column_int(stmt, 10) != 0,
            showZCodeProjectNames: sqlite3_column_int(stmt, 11) != 0,
            hiddenChatKeys: hiddenChats,
            hiddenZCodeProjects: hiddenProjects
        )
    }

    private func fetchClipItemsLocked(clipId: String) throws -> [ClipItem] {
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, clip_id, position, item_kind, chat_id, chat_title, node_id, role, speaker_label,
                   timestamp_ms, source_query, match_source, language, original_text, edited_text,
                   transcribed_text, attachment_id, attachment_name, attachment_mime, attachment_category,
                   attachment_sha256, local_file_path, is_included,
                   turn_index, is_direct_hit, topic_segment_id, prune_reason,
                   source_kind, project_name
            FROM clip_items WHERE clip_id = ? ORDER BY position ASC;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, clipId, -1, SQLITE_TRANSIENT)
        var out: [ClipItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ClipItem(
                id: colString(stmt, 0),
                clipId: colString(stmt, 1),
                position: Int(sqlite3_column_int(stmt, 2)),
                kind: ClipItemKind(rawValue: colString(stmt, 3)) ?? .messageExcerpt,
                chatId: colOptString(stmt, 4),
                chatTitle: colString(stmt, 5),
                nodeId: colOptString(stmt, 6),
                role: colString(stmt, 7),
                speakerLabel: colString(stmt, 8),
                timestampMs: sqlite3_column_int64(stmt, 9),
                sourceQuery: colOptString(stmt, 10),
                matchSource: colOptString(stmt, 11),
                language: colString(stmt, 12),
                originalText: colString(stmt, 13),
                editedText: colString(stmt, 14),
                transcribedText: colString(stmt, 15),
                attachmentId: colOptString(stmt, 16),
                attachmentName: colOptString(stmt, 17),
                attachmentMime: colOptString(stmt, 18),
                attachmentCategoryRaw: colOptString(stmt, 19),
                attachmentSha256: colOptString(stmt, 20),
                localFilePath: colOptString(stmt, 21),
                isIncluded: sqlite3_column_int(stmt, 22) != 0,
                turnIndex: Int(sqlite3_column_int(stmt, 23)),
                isDirectHit: sqlite3_column_int(stmt, 24) != 0,
                topicSegmentId: Int(sqlite3_column_int(stmt, 25)),
                pruneReason: colOptString(stmt, 26),
                sourceKind: colOptString(stmt, 27).flatMap { SessionSourceKind(rawValue: $0) },
                projectName: colOptString(stmt, 28)
            ))
        }
        return out
    }

    private static func makeSafeFTSQuery(_ input: String) -> String? {
        let tokens = input
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.prefix(8).map { "\"\($0)\"*" }.joined(separator: " AND ")
    }

    // MARK: - Import Existing Dated Snapshots (Chronological -> Builds Revision History!)

    @discardableResult
    func importExistingBackupsIfNeeded(progress: (@Sendable (String) -> Void)? = nil) -> Int {
        guard FileManager.default.fileExists(atPath: backupRootURL.path) else { return 0 }
        let snapshotPattern = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2} \d{4}$"#)
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: backupRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        // Oldest snapshot first so revisions & diffs assemble chronologically!
        let snapshotDirs = dirs.filter { url in
            let name = url.lastPathComponent
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            return snapshotPattern?.firstMatch(in: name, range: range) != nil
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        var importedChats = 0
        for snapDir in snapshotDirs {
            let folderName = snapDir.lastPathComponent
            if isSnapshotImported(folderName) { continue }
            progress?("Indexing backup snapshot \(folderName)…")
            importedChats += importSingleSnapshotDirectory(snapDir, snapshotFolderName: folderName)
            markSnapshotImported(folderName)
        }
        return importedChats
    }

    func importSingleSnapshotDirectory(_ dir: URL, snapshotFolderName: String?) -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return 0
        }
        let capturedMs = Self.parseSnapshotDateMs(snapshotFolderName) ?? Int64(Date().timeIntervalSince1970 * 1000)
        var count = 0
        for file in files where file.pathExtension.lowercased() == "json" {
            let base = file.deletingPathExtension().lastPathComponent
            if base == "manifest" || base.hasPrefix("_") || base.lowercased() == "index" || base.lowercased() == "chat-urls" {
                continue
            }
            if importChatJSONFile(file, inSnapshotDir: dir, snapshotFolderName: snapshotFolderName, capturedAtMs: capturedMs) {
                count += 1
            }
        }
        return count
    }

    private func importChatJSONFile(_ file: URL, inSnapshotDir dir: URL, snapshotFolderName: String?, capturedAtMs: Int64) -> Bool {
        guard let data = try? Data(contentsOf: file),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = root["id"] as? String, !id.isEmpty else {
            return false
        }
        let title = (root["title"] as? String) ?? "(untitled)"
        let accountEmail = (root["account_email"] as? String) ?? ""
        let rawUpdated = (root["updated_at"] as? NSNumber)?.int64Value ?? 0
        let updatedMs = rawUpdated > 0 && rawUpdated < 1_000_000_000_000 ? rawUpdated * 1000 : rawUpdated
        let rawCreated = (root["created_at"] as? NSNumber)?.int64Value ?? 0
        let createdMs = rawCreated > 0 && rawCreated < 1_000_000_000_000 ? rawCreated * 1000 : rawCreated

        var nodes: [MessageNode] = []
        var activeLeafId: String? = root["active_leaf_id"] as? String

        // Case A: Full message-tree DAG present (Python schema OR zai-recovery/4 `tree` object)
        if let chatObj = (root["chat"] as? [String: Any]) ?? (root["tree_chat"] as? [String: Any]),
           let hist = chatObj["history"] as? [String: Any],
           let messagesDict = hist["messages"] as? [String: Any] {
            if activeLeafId == nil { activeLeafId = hist["currentId"] as? String }
            for (nodeId, val) in messagesDict {
                guard let m = val as? [String: Any] else { continue }
                let parsed = Self.parseRawTreeMessageNode(chatId: id, chatTitle: title, nodeId: nodeId, dict: m, snapshotDir: dir)
                nodes.append(parsed)
            }
        }
        // Case B: Linear `messages` array (`zai-recovery/2`, `zai-recovery/3`, `zai-recovery/4`)
        else if let msgArray = root["messages"] as? [[String: Any]], !msgArray.isEmpty {
            var prevNodeId: String? = nil
            for (idx, m) in msgArray.enumerated() {
                let nid = (m["id"] as? String) ?? "\(id)-seq-\(idx)"
                let role = ((m["role"] as? String) ?? "USER").uppercased()
                let text = (m["text"] as? String) ?? ""
                let think = (m["thinking"] as? String) ?? ""
                let tools = (m["tools"] as? String) ?? ""
                let stamp = (m["stamp"] as? String) ?? ""
                let tsMs = (m["timestamp_ms"] as? NSNumber)?.int64Value ?? Self.parseStampMs(stamp) ?? (updatedMs > 0 ? updatedMs + Int64(idx) : capturedAtMs)
                var toolRecords: [ToolCallRecord] = []
                if let tcArr = m["tool_calls"] as? [[String: Any]] {
                    for tc in tcArr {
                        if let fnName = tc["name"] as? String {
                            let argsStr = SafeJSON.stringifyFragment(tc["arguments"])
                            let resStr = SafeJSON.stringifyFragment(tc["results"])
                            toolRecords.append(ToolCallRecord(name: fnName, argumentsJSON: argsStr, resultsJSON: resStr))
                        }
                    }
                }
                var atts: [AttachmentRecord] = []
                if let attArr = m["attachments"] as? [[String: Any]] {
                    for (aIdx, a) in attArr.enumerated() {
                        let name = (a["name"] as? String) ?? "attachment-\(aIdx)"
                        let kind = (a["kind"] as? String) ?? "file"
                        let relPath = a["path"] as? String
                        let size = (a["size"] as? NSNumber)?.int64Value ?? 0
                        let missing = (a["missing"] as? Bool) ?? (relPath == nil)
                        let zFileId = a["file_id"] as? String
                        let sourceURL = a["source_url"] as? String
                        let mime = a["mime_type"] as? String
                        let attId = "\(id)|\(nid)|\(zFileId ?? name)|\(aIdx)"

                        var actualBytes: Int64 = 0
                        var sha: String? = a["sha256"] as? String
                        var extracted: String? = nil
                        var offline: AttachmentOfflineState = missing ? .missingOrCorrupt : .notDownloaded
                        if let relPath, !relPath.isEmpty {
                            let full = dir.appendingPathComponent(relPath).standardizedFileURL
                            if full.path.hasPrefix(dir.standardizedFileURL.path + "/"),
                               FileManager.default.fileExists(atPath: full.path) {
                                actualBytes = (try? FileManager.default.attributesOfItem(atPath: full.path)[.size] as? Int64) ?? size
                                if sha == nil { sha = Self.sha256File(at: full) }
                                offline = .verifiedOnMac
                                let cat = AttachmentCategory.classify(name: name, kind: kind, mimeType: mime)
                                extracted = AttachmentTextExtractor.extractText(from: full, category: cat)
                            } else {
                                offline = .missingOrCorrupt
                            }
                        }

                        atts.append(AttachmentRecord(
                            id: attId, chatId: id, chatTitle: title, messageNodeId: nid,
                            role: role, timestampMs: tsMs, zFileId: zFileId, sourceURL: sourceURL,
                            name: name, kind: kind, mimeType: mime,
                            declaredSize: size, actualSize: actualBytes, sha256: sha,
                            localRelativePath: relPath, absoluteOverridePath: nil,
                            onlineState: offline == .verifiedOnMac ? .available : (missing ? .expired : .unknown),
                            offlineState: offline, extractedText: extracted, lastError: nil
                        ))
                    }
                }
                let node = MessageNode(
                    chatId: id, nodeId: nid, parentId: prevNodeId, childrenIds: [],
                    role: role, timestampMs: tsMs, text: text, thinking: think,
                    toolsSummary: tools, toolCalls: toolRecords,
                    modelOrProvider: (m["model"] as? String) ?? (role == "USER" ? "You" : "Z.ai GLM"),
                    origin: .zaiSync,
                    contentHash: Self.sha256Hex("\(role)|\(text)|\(think)|\(tools)"),
                    attachments: atts
                )
                if !nodes.isEmpty {
                    nodes[nodes.count - 1].childrenIds = [nid]
                }
                nodes.append(node)
                prevNodeId = nid
            }
            activeLeafId = nodes.last?.nodeId
        }

        guard !nodes.isEmpty else { return false }
        _ = try? upsertSessionGraph(
            chatId: id, accountEmail: accountEmail, title: title,
            createdAtMs: createdMs, updatedAtMs: updatedMs, capturedAtMs: capturedAtMs,
            activeLeafId: activeLeafId, nodes: nodes, snapshotFolder: snapshotFolderName,
            onlineState: .synced
        )
        return true
    }

    static func parseRawTreeMessageNode(chatId: String, chatTitle: String, nodeId: String, dict m: [String: Any], snapshotDir: URL?) -> MessageNode {
        let role = ((m["role"] as? String) ?? "user").uppercased()
        let parentId = m["parentId"] as? String
        let children = (m["childrenIds"] as? [String]) ?? []
        let rawTs = (m["timestamp"] as? NSNumber)?.int64Value ?? 0
        let tsMs = rawTs > 0 && rawTs < 1_000_000_000_000 ? rawTs * 1000 : rawTs

        let detail = (m["content_detail"] as? [String: Any]) ?? (m["content_detail_v"] as? [String: Any])
        let blocks: [[String: Any]]? = {
            if let d = detail {
                if let b1 = d["content_blocks"] as? [[String: Any]] { return b1 }
                if let b2 = d["content_detail_v"] as? [[String: Any]] { return b2 }
            }
            if let b3 = m["content_blocks"] as? [[String: Any]] { return b3 }
            if let b4 = m["content_detail_v"] as? [[String: Any]] { return b4 }
            return nil
        }()

        var visParts: [String] = []
        var thinkParts: [String] = []
        var toolNames: [String] = []
        var toolRecords: [ToolCallRecord] = []
        var rawAtts: [(kind: String, url: String?, name: String?, size: Int64, fileId: String?, mime: String?)] = []

        if let blocks {
            for b in blocks {
                let bType = (b["type"] as? String) ?? ""
                let body = (b["text"] as? String) ?? (b["content"] as? String) ?? ""
                switch bType {
                case "text":
                    if !body.isEmpty { visParts.append(body) }
                case "reasoning", "thinking":
                    if !body.isEmpty { thinkParts.append(body) }
                case "tool_calls":
                    if let calls = b["content"] as? [[String: Any]] {
                        let resStr = SafeJSON.stringifyFragment(b["results"])
                        for c in calls {
                            if let fn = c["function"] as? [String: Any], let name = fn["name"] as? String, !name.isEmpty {
                                if !toolNames.contains(name) { toolNames.append(name) }
                                let argStr = SafeJSON.stringifyFragment(fn["arguments"])
                                toolRecords.append(ToolCallRecord(name: name, argumentsJSON: argStr, resultsJSON: resStr))
                            }
                        }
                    }
                case "image_url", "image":
                    let u = (b["url"] as? String) ?? ((b["image_url"] as? [String: Any])?["url"] as? String) ?? (b["image_url"] as? String)
                    rawAtts.append(("image", u, b["name"] as? String, 0, b["id"] as? String, nil))
                case "audio":
                    let u = (b["url"] as? String) ?? ((b["audio"] as? [String: Any])?["url"] as? String) ?? (b["audio"] as? String)
                    rawAtts.append(("audio", u, b["name"] as? String, 0, b["id"] as? String, nil))
                case "file", "document":
                    let u = (b["url"] as? String) ?? ((b["file"] as? [String: Any])?["url"] as? String) ?? (b["file"] as? String)
                    rawAtts.append(("file", u, (b["name"] as? String) ?? (b["filename"] as? String), 0, b["id"] as? String, nil))
                default:
                    if !body.isEmpty { visParts.append(body) }
                }
            }
        }

        var text = visParts.joined(separator: "\n\n")
        if text.isEmpty {
            text = (m["content"] as? String) ?? (detail?["content"] as? String) ?? ""
        }

        let filesSource = (detail?["files"] as? [[String: Any]]) ?? (m["files"] as? [[String: Any]]) ?? []
        for f in filesSource {
            let fileObj = f["file"] as? [String: Any]
            let metaObj = fileObj?["meta"] as? [String: Any]
            let fid = (f["id"] as? String) ?? (fileObj?["id"] as? String)
            var url = (f["url"] as? String) ?? (metaObj?["cdn_url"] as? String)
            if (url == nil || url?.isEmpty == true), let fid, !fid.isEmpty {
                let escaped = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fid
                url = "/api/v1/files/\(escaped)/content"
            }
            if let u = url, !u.isEmpty {
                var normalized = u
                if !normalized.lowercased().hasPrefix("http://") && !normalized.lowercased().hasPrefix("https://") {
                    normalized = "https://chat.z.ai/" + normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                }
                if normalized.contains("/api/v1/files/") && !normalized.hasSuffix("/content") {
                    normalized += "/content"
                }
                url = normalized
            }
            let rawKind = ((f["type"] as? String) ?? (f["media"] as? String) ?? "file").lowercased()
            let kind = rawKind == "image" ? "image" : (rawKind == "audio" ? "audio" : "file")
            let size = (f["size"] as? NSNumber)?.int64Value ?? (metaObj?["size"] as? NSNumber)?.int64Value ?? 0
            let name = (f["name"] as? String) ?? (f["filename"] as? String) ?? (fileObj?["filename"] as? String)
            let mime = metaObj?["content_type"] as? String
            rawAtts.append((kind, url, name, size, fid, mime))
        }

        let atts: [AttachmentRecord] = rawAtts.enumerated().map { (idx, item) in
            let safeName = item.name ?? "attachment-\(idx + 1)"
            let attId = "\(chatId)|\(nodeId)|\(item.fileId ?? safeName)|\(idx)"
            return AttachmentRecord(
                id: attId, chatId: chatId, chatTitle: chatTitle, messageNodeId: nodeId,
                role: role, timestampMs: tsMs, zFileId: item.fileId, sourceURL: item.url,
                name: safeName, kind: item.kind, mimeType: item.mime,
                declaredSize: item.size, actualSize: 0, sha256: nil,
                localRelativePath: nil, absoluteOverridePath: nil,
                onlineState: item.url != nil ? .available : .unknown,
                offlineState: .notDownloaded, extractedText: nil, lastError: nil
            )
        }

        let think = thinkParts.joined(separator: "\n\n")
        let tools = toolNames.joined(separator: "; ")
        let model = (detail?["model"] as? String) ?? (m["model"] as? String) ?? (role == "USER" ? "You" : "Z.ai GLM")
        return MessageNode(
            chatId: chatId, nodeId: nodeId, parentId: parentId, childrenIds: children,
            role: role, timestampMs: tsMs, text: text, thinking: think,
            toolsSummary: tools, toolCalls: toolRecords, modelOrProvider: model,
            origin: .zaiSync,
            contentHash: Self.sha256Hex("\(role)|\(text)|\(think)|\(tools)"),
            attachments: atts
        )
    }

    // MARK: - Private SQLite Helpers

    private func isSnapshotImported(_ folderName: String) -> Bool {
        queue.sync {
            ((try? scalarIntLocked("SELECT COUNT(*) FROM imported_snapshots WHERE folder_name = ?;", binds: [folderName])) ?? 0) > 0
        }
    }

    private func markSnapshotImported(_ folderName: String) {
        queue.sync {
            try? run("INSERT OR REPLACE INTO imported_snapshots(folder_name, imported_at_ms) VALUES(?, ?);",
                     binds: [folderName, Int64(Date().timeIntervalSince1970 * 1000)])
        }
    }

    private static func parseSnapshotDateMs(_ folderName: String?) -> Int64? {
        guard let folderName else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HHmm"
        return df.date(from: folderName).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    private static func parseStampMs(_ stamp: String) -> Int64? {
        guard !stamp.isEmpty else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df.date(from: stamp).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    /// Formats a clean human- & search-friendly summary of a ZCode task's project identity,
    /// workspace path, To-Do checklist, and Git diff summary for FTS5, semantic embeddings, and Clips.
    static func formatZCodeTaskMetaText(
        session: ChatSessionSummary,
        projectName: String?,
        gitRemote: String?
    ) -> String {
        var lines: [String] = []
        if let p = projectName, !p.isEmpty {
            lines.append("ZCode Project: \(p)")
        }
        lines.append("Task: \(session.title)")
        if let ws = session.workspacePath, !ws.isEmpty {
            let folder = URL(fileURLWithPath: ws).lastPathComponent
            lines.append("Workspace: \(folder) (\(ws))")
        }
        if let remote = gitRemote, !remote.isEmpty {
            lines.append("Git Remote: \(remote)")
        }
        if let grp = session.metadata.taskGroupTitle, !grp.isEmpty {
            lines.append("Task Group: \(grp)")
        }
        if let mode = session.metadata.zcodeMode, !mode.isEmpty {
            lines.append("Mode: \(mode)")
        }
        if let add = session.metadata.summaryAdditions, let del = session.metadata.summaryDeletions {
            let filesNote = session.metadata.summaryFiles.map { " across \($0) file(s)" } ?? ""
            lines.append("Git Summary: +\(add) / -\(del)\(filesNote)")
        }
        if !session.metadata.todos.isEmpty {
            lines.append("Task Checklist:")
            for td in session.metadata.todos {
                let mark = td.status == "completed" ? "[x]" : (td.status == "in_progress" ? "[~]" : "[ ]")
                lines.append("  \(mark) \(td.content) (\(td.priority))")
            }
        }
        if let diffs = session.metadata.summaryDiffs, !diffs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Changed Diffs:\n\(String(diffs.prefix(3_000)))")
        }
        return lines.joined(separator: "\n")
    }

    /// Fast check used during incremental `~/.zcode` auto-indexing to skip re-embedding tasks
    /// whose `updated_at_ms` hasn't advanced and whose `zcode_meta` FTS5 entry is already present.
    func hasCurrentIndexedZCodeSession(chatId: String, updatedAtMs: Int64, minAttachmentCount: Int = 0) -> Bool {
        queue.sync {
            guard let existing = (try? querySessionsLocked(
                "SELECT \(Self.sessionSelectColumns) FROM sessions WHERE id = ? LIMIT 1;",
                binds: [chatId]
            ))?.first else {
                return false
            }
            guard existing.sourceKind == .zcode,
                  existing.updatedAtMs >= updatedAtMs,
                  existing.savedAttachmentCount >= minAttachmentCount else {
                return false
            }
            let hasMeta = ((try? scalarIntLocked(
                "SELECT COUNT(*) FROM messages_fts WHERE chat_id = ? AND source_kind = 'zcode_meta';",
                binds: [chatId]
            )) ?? 0) > 0
            return hasMeta
        }
    }

    /// Backfills `zcode_meta` FTS5 + semantic entries for any already-imported ZCode tasks
    /// saved before project/checklist/tool search indexing was added.
    @discardableResult
    func reindexZCodeSessionsIfNeeded() -> Int {
        queue.sync {
            let zcodeSessions = (try? querySessionsLocked(
                "SELECT \(Self.sessionSelectColumns) FROM sessions WHERE source_kind = 'zcode';",
                binds: []
            )) ?? []
            guard !zcodeSessions.isEmpty else { return 0 }
            var reindexed = 0
            for s in zcodeSessions {
                let hasMeta = ((try? scalarIntLocked(
                    "SELECT COUNT(*) FROM messages_fts WHERE chat_id = ? AND source_kind = 'zcode_meta';",
                    binds: [s.id]
                )) ?? 0) > 0
                guard !hasMeta else { continue }
                let nodes = Array(((try? fetchNodeMapLocked(chatId: s.id)) ?? [:]).values)
                let atts = (try? fetchAttachmentsLocked(chatId: s.id)) ?? []
                if (try? rebuildSearchIndexForChatLocked(chatId: s.id, title: s.title, nodes: nodes, attachments: atts)) != nil {
                    reindexed += 1
                }
            }
            return reindexed
        }
    }

    private func fetchZCodeProjectNameMapLocked() -> [String: String] {
        var out: [String: String] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT project_id, name FROM zcode_projects;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                out[colString(stmt, 0)] = colString(stmt, 1)
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    private func fetchZCodeProjectDetailsLocked(projectId: String) -> (name: String, primaryRoot: String, gitRemote: String?)? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name, primary_root_path, git_remote FROM zcode_projects WHERE project_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (colString(stmt, 0), colString(stmt, 1), colOptString(stmt, 2))
    }

    private func rebuildSearchIndexForChatLocked(chatId: String, title: String, nodes: [MessageNode], attachments: [AttachmentRecord]) throws {
        embeddingCache = nil
        try run("DELETE FROM messages_fts WHERE chat_id = ?;", binds: [chatId])
        try run("DELETE FROM message_embeddings WHERE chat_id = ?;", binds: [chatId])

        let session = (try? querySessionsLocked("SELECT \(Self.sessionSelectColumns) FROM sessions WHERE id = ? LIMIT 1;", binds: [chatId]))?.first
        let projectDetails = session?.projectId.flatMap { fetchZCodeProjectDetailsLocked(projectId: $0) }
        let projectName = projectDetails?.name

        let titleBody = [title, projectName ?? "", session?.folderName ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        try run("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, '', 'title', ?, ?);",
                binds: [chatId, title, titleBody])

        if let titleVec = LocalSemanticEmbedder.embed(projectName.map { "\($0): \(title)" } ?? title) {
            try saveEmbeddingLocked(chunkId: "\(chatId)|title", chatId: chatId, nodeId: nil, timestampMs: session?.updatedAtMs ?? 0, snippet: title, vector: titleVec, role: "TITLE")
        }

        // Index rich ZCode Project, Workspace, Task Group, To-Do Checklist & Git Diff metadata into both FTS5 & Semantic Vectors
        if let session, session.sourceKind == .zcode {
            let metaText = Self.formatZCodeTaskMetaText(
                session: session,
                projectName: projectName,
                gitRemote: projectDetails?.gitRemote
            )
            let metaTitle = projectName.map { "ZCode · \($0) — \(title)" } ?? "ZCode — \(title)"
            try run("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, '', 'zcode_meta', ?, ?);",
                    binds: [chatId, metaTitle, metaText])
            if let metaVec = LocalSemanticEmbedder.embed(metaText) {
                let snip = String(metaText.replacingOccurrences(of: "\n", with: " ").prefix(180))
                try saveEmbeddingLocked(
                    chunkId: "\(chatId)|zcode_meta",
                    chatId: chatId,
                    nodeId: nil,
                    timestampMs: session.updatedAtMs,
                    snippet: snip,
                    vector: metaVec,
                    role: "ZCODE_META"
                )
            }
        }

        let totalNodes = nodes.count
        for (nodeIdx, node) in nodes.enumerated() {
            // Include compact tool names/outputs for ZCode & agent runs so tool findings are searchable too
            var toolFragments: [String] = []
            if !node.toolsSummary.isEmpty { toolFragments.append(node.toolsSummary) }
            for tc in node.toolCalls.prefix(8) {
                var part = tc.name
                if let args = tc.argumentsJSON, !args.isEmpty { part += " " + String(args.prefix(240)) }
                if let res = tc.resultsJSON, !res.isEmpty { part += " " + String(res.prefix(320)) }
                toolFragments.append(part)
            }
            let toolDigest = String(toolFragments.joined(separator: "\n").prefix(2_000))
            let ftsBody = [node.text, toolDigest]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            guard !ftsBody.isEmpty else { continue }

            try run("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, ?, 'message', ?, ?);",
                    binds: [chatId, node.nodeId, title, ftsBody])
            // Embed the turn's own text directly (chat title already has its own `|title` vector) so
            // short filler turns or off-topic tangents never inherit the chat title's semantic vector.
            // For massive >120-turn coding sessions, keep FTS5 100% complete and embed all user turns + opening/recent 120 assistant turns.
            let shouldEmbedNode = totalNodes <= 120 || node.isUser || nodeIdx < 20 || nodeIdx >= (totalNodes - 100)
            let embedCandidate = node.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16 ? node.text : ftsBody
            if shouldEmbedNode,
               embedCandidate.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16,
               let vec = LocalSemanticEmbedder.embed(embedCandidate) {
                let snip = String(embedCandidate.replacingOccurrences(of: "\n", with: " ").prefix(180))
                try saveEmbeddingLocked(chunkId: "\(chatId)|\(node.nodeId)", chatId: chatId, nodeId: node.nodeId, timestampMs: node.timestampMs, snippet: snip, vector: vec, role: node.role)
            }
        }

        for att in attachments {
            let extClean = att.extractedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let searchable = [att.name, projectName ?? "", extClean]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            try run("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, ?, 'attachment', ?, ?);",
                    binds: [chatId, att.messageNodeId, att.name, searchable])
            let embedSource = !extClean.isEmpty
                ? "\(att.name): \(extClean)"
                : "\(projectName ?? title) file \(att.name)"
            if let vec = LocalSemanticEmbedder.embed(embedSource) {
                let snip = !extClean.isEmpty
                    ? "\(att.name): " + String(extClean.replacingOccurrences(of: "\n", with: " ").prefix(140))
                    : "\(att.name) (\(att.category.rawValue))"
                try saveEmbeddingLocked(chunkId: "\(chatId)|att|\(att.id)", chatId: chatId, nodeId: att.messageNodeId, timestampMs: att.timestampMs, snippet: snip, vector: vec, role: "ATTACHMENT")
            }
        }
    }

    private func saveEmbeddingLocked(chunkId: String, chatId: String, nodeId: String?, timestampMs: Int64, snippet: String, vector: [Float], role: String = "") throws {
        embeddingCache = nil
        let data = vector.withUnsafeBufferPointer { Data(buffer: $0) }
        try run("""
            INSERT OR REPLACE INTO message_embeddings(chunk_id, chat_id, node_id, timestamp_ms, snippet, dim, vector, role)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?);
            """, binds: [chunkId, chatId, nodeId, timestampMs, snippet, vector.count, data, role])
    }

    private func saveNodeLocked(_ node: MessageNode, seqOrder: Int) throws {
        let childrenJSON = (try? String(data: JSONEncoder().encode(node.childrenIds), encoding: .utf8)) ?? "[]"
        let toolsJSON = (try? String(data: JSONEncoder().encode(node.toolCalls), encoding: .utf8)) ?? "[]"
        let provJSON: String? = node.provenance.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        try run("""
            INSERT INTO message_nodes(
                chat_id, node_id, parent_id, children_json, seq_order, role, timestamp_ms,
                text, thinking, tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(chat_id, node_id) DO UPDATE SET
                parent_id = COALESCE(excluded.parent_id, message_nodes.parent_id),
                children_json = excluded.children_json,
                role = excluded.role,
                timestamp_ms = CASE WHEN excluded.timestamp_ms > 0 THEN excluded.timestamp_ms ELSE message_nodes.timestamp_ms END,
                text = excluded.text,
                thinking = excluded.thinking,
                tools_summary = excluded.tools_summary,
                tool_calls_json = excluded.tool_calls_json,
                model_or_provider = excluded.model_or_provider,
                content_hash = excluded.content_hash,
                provenance_json = COALESCE(excluded.provenance_json, message_nodes.provenance_json);
            """, binds: [
                node.chatId, node.nodeId, node.parentId, childrenJSON, seqOrder, node.role, node.timestampMs,
                node.text, node.thinking, node.toolsSummary, toolsJSON, node.modelOrProvider, node.origin.rawValue, node.contentHash, provJSON
            ])
    }

    private func updateChildrenJSONLocked(chatId: String, nodeId: String, children: [String]) throws {
        let json = (try? String(data: JSONEncoder().encode(children), encoding: .utf8)) ?? "[]"
        try run("UPDATE message_nodes SET children_json = ? WHERE chat_id = ? AND node_id = ?;",
                binds: [json, chatId, nodeId])
    }

    private func saveAttachmentLocked(_ a: AttachmentRecord) throws {
        try run("""
            INSERT INTO attachments(
                id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path,
                abs_override_path, online_state, offline_state, extracted_text, last_error
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                chat_title = excluded.chat_title,
                z_file_id = COALESCE(excluded.z_file_id, attachments.z_file_id),
                source_url = COALESCE(excluded.source_url, attachments.source_url),
                mime_type = COALESCE(excluded.mime_type, attachments.mime_type),
                declared_size = CASE WHEN excluded.declared_size > 0 THEN excluded.declared_size ELSE attachments.declared_size END,
                actual_size = CASE WHEN excluded.actual_size > 0 THEN excluded.actual_size ELSE attachments.actual_size END,
                sha256 = COALESCE(excluded.sha256, attachments.sha256),
                local_rel_path = COALESCE(excluded.local_rel_path, attachments.local_rel_path),
                abs_override_path = COALESCE(excluded.abs_override_path, attachments.abs_override_path),
                online_state = excluded.online_state,
                offline_state = CASE
                    WHEN attachments.offline_state IN ('verified', 'healed', 'user_linked') AND excluded.offline_state = 'not_downloaded'
                    THEN attachments.offline_state
                    ELSE excluded.offline_state
                END,
                extracted_text = COALESCE(excluded.extracted_text, attachments.extracted_text),
                last_error = excluded.last_error;
            """, binds: [
                a.id, a.chatId, a.chatTitle, a.messageNodeId, a.role, a.timestampMs, a.zFileId, a.sourceURL,
                a.name, a.kind, a.mimeType, a.declaredSize, a.actualSize, a.sha256, a.localRelativePath,
                a.absoluteOverridePath, a.onlineState.rawValue, a.offlineState.rawValue, a.extractedText, a.lastError
            ])
    }

    private func refreshAttachmentCountsLocked(chatId: String) throws {
        let all = try fetchAttachmentsLocked(chatId: chatId)
        let saved = all.filter(\.isAvailableOffline).count
        let missing = all.count - saved
        let bytes = all.reduce(Int64(0)) { $0 + max($1.actualSize, $1.declaredSize) }
        try run("UPDATE sessions SET saved_att_count = ?, missing_att_count = ?, total_att_bytes = ? WHERE id = ?;",
                binds: [saved, missing, bytes, chatId])
    }

    private func fetchSessionLeafLocked(chatId: String) -> String? {
        var stmt: OpaquePointer?
        var out: String? = nil
        if sqlite3_prepare_v2(db, "SELECT active_leaf_id FROM sessions WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, chatId, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) {
                out = String(cString: c)
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - ZCode Projects & Managed Vault Attachment Storage

    func upsertZCodeProject(_ project: ZCodeProjectSummary, groupsJSON: String = "{}") {
        let rootsJSON = (try? String(data: JSONEncoder().encode(project.rootPaths), encoding: .utf8)) ?? "[]"
        queue.sync {
            try? run("""
                INSERT INTO zcode_projects(
                    project_id, name, position, is_pinned, primary_root_path,
                    roots_json, git_remote, groups_json, created_at_ms, updated_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(project_id) DO UPDATE SET
                    name = excluded.name,
                    position = excluded.position,
                    is_pinned = excluded.is_pinned,
                    primary_root_path = excluded.primary_root_path,
                    roots_json = excluded.roots_json,
                    git_remote = COALESCE(excluded.git_remote, zcode_projects.git_remote),
                    groups_json = CASE WHEN excluded.groups_json != '{}' THEN excluded.groups_json ELSE zcode_projects.groups_json END,
                    updated_at_ms = MAX(zcode_projects.updated_at_ms, excluded.updated_at_ms);
                """, binds: [
                    project.projectId, project.name, project.position, project.isPinned ? 1 : 0,
                    project.primaryRootPath, rootsJSON, project.gitRemote, groupsJSON,
                    project.createdAtMs, project.updatedAtMs
                ])
        }
    }

    func fetchZCodeProjects() -> [ZCodeProjectSummary] {
        queue.sync {
            var countsByProj: [String: Int] = [:]
            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT project_id, COUNT(*) FROM sessions WHERE source_kind = 'zcode' AND project_id IS NOT NULL AND project_id != '' GROUP BY project_id;", -1, &cStmt, nil) == SQLITE_OK {
                while sqlite3_step(cStmt) == SQLITE_ROW {
                    let pid = colString(cStmt, 0)
                    let cnt = Int(sqlite3_column_int(cStmt, 1))
                    countsByProj[pid] = cnt
                }
            }
            sqlite3_finalize(cStmt)

            var out: [ZCodeProjectSummary] = []
            var stmt: OpaquePointer?
            let sql = """
                SELECT project_id, name, position, is_pinned, primary_root_path, roots_json, git_remote, created_at_ms, updated_at_ms
                FROM zcode_projects
                ORDER BY is_pinned DESC, position ASC, name ASC;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let pid = colString(stmt, 0)
                    let name = colString(stmt, 1)
                    let pos = Int(sqlite3_column_int(stmt, 2))
                    let pinned = sqlite3_column_int(stmt, 3) != 0
                    let primary = colString(stmt, 4)
                    let rootsRaw = colString(stmt, 5)
                    let remote = colOptString(stmt, 6)
                    let created = sqlite3_column_int64(stmt, 7)
                    let updated = sqlite3_column_int64(stmt, 8)
                    let roots = (try? JSONDecoder().decode([String].self, from: Data(rootsRaw.utf8))) ?? (primary.isEmpty ? [] : [primary])
                    out.append(ZCodeProjectSummary(
                        projectId: pid, name: name, position: pos, isPinned: pinned,
                        primaryRootPath: primary, rootPaths: roots, gitRemote: remote,
                        taskCount: countsByProj[pid] ?? 0, createdAtMs: created, updatedAtMs: updated
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    func fetchZCodeProjectGroupsJSON(projectId: String) -> String {
        queue.sync {
            var stmt: OpaquePointer?
            var out = "{}"
            if sqlite3_prepare_v2(db, "SELECT groups_json FROM zcode_projects WHERE project_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, projectId, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    out = colString(stmt, 0)
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    /// Stores raw attachment bytes inside `backupRootURL/_vault_files/<subfolder>/` deduplicated by SHA-256.
    func storeManagedAttachmentData(
        _ data: Data,
        preferredName: String,
        subfolder: String = "imported"
    ) throws -> (relPath: String, absURL: URL, sha256: String, size: Int64) {
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let safeFile = preferredName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let leafName = "\(sha.prefix(12))_\(safeFile.isEmpty ? "attachment.bin" : safeFile)"
        let relPath = "\(subfolder)/\(leafName)"
        let vaultRoot = backupRootURL.appendingPathComponent("_vault_files", isDirectory: true)
        let targetURL = vaultRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: targetURL.path) {
            try data.write(to: targetURL, options: .atomic)
        }
        return (relPath, targetURL, sha, Int64(data.count))
    }

    func copyLocalFileIntoManagedVault(
        _ srcURL: URL,
        preferredName: String? = nil,
        subfolder: String = "imported"
    ) throws -> (relPath: String, absURL: URL, sha256: String, size: Int64) {
        let data = try Data(contentsOf: srcURL, options: .mappedIfSafe)
        return try storeManagedAttachmentData(
            data,
            preferredName: preferredName ?? srcURL.lastPathComponent,
            subfolder: subfolder
        )
    }

    private func fetchAllSessionsUnlocked(account: String?) -> [ChatSessionSummary] {
        var sql = "SELECT \(Self.sessionSelectColumns) FROM sessions"
        var binds: [Any?] = []
        if let account, !account.isEmpty {
            sql += " WHERE account_email = ?"
            binds.append(account)
        }
        return (try? querySessionsLocked(sql, binds: binds)) ?? []
    }

    private func querySessionsLocked(_ sql: String, binds: [Any?]) throws -> [ChatSessionSummary] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt: stmt, binds: binds)
        var list: [ChatSessionSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = colString(stmt, 0)
            let email = colString(stmt, 1)
            let title = colString(stmt, 2)
            let created = sqlite3_column_int64(stmt, 3)
            let updated = sqlite3_column_int64(stmt, 4)
            let synced = sqlite3_column_int64(stmt, 5)
            let leaf = colOptString(stmt, 6)
            let msgCount = Int(sqlite3_column_int(stmt, 7))
            let replyCount = Int(sqlite3_column_int(stmt, 8))
            let branches = Int(sqlite3_column_int(stmt, 9))
            let revCount = Int(sqlite3_column_int(stmt, 10))
            let savedAtt = Int(sqlite3_column_int(stmt, 11))
            let missAtt = Int(sqlite3_column_int(stmt, 12))
            let bytes = sqlite3_column_int64(stmt, 13)
            let pinned = sqlite3_column_int(stmt, 14) != 0
            let folder = colOptString(stmt, 15)
            let tagsJSON = colString(stmt, 16)
            let notes = colString(stmt, 17)
            let stateRaw = colString(stmt, 18)
            let snap = colOptString(stmt, 19)
            let sourceRaw = colString(stmt, 20)
            let projId = colOptString(stmt, 21)
            let wsPath = colOptString(stmt, 22)
            let metaRaw = colString(stmt, 23)
            let tags = (try? JSONDecoder().decode([String].self, from: Data(tagsJSON.utf8))) ?? []
            let meta = (try? JSONDecoder().decode(SessionExtraMetadata.self, from: Data(metaRaw.utf8))) ?? SessionExtraMetadata()
            list.append(ChatSessionSummary(
                id: id, accountEmail: email, title: title,
                createdAtMs: created, updatedAtMs: updated, lastSyncedAtMs: synced,
                activeLeafId: leaf, messageCount: msgCount, replyCount: replyCount,
                branchCount: branches, revisionCount: revCount,
                savedAttachmentCount: savedAtt, missingAttachmentCount: missAtt,
                totalAttachmentBytes: bytes, isPinned: pinned, folderName: folder,
                tags: tags, userNotes: notes,
                onlineState: SessionOnlineState(rawValue: stateRaw) ?? .synced,
                latestSnapshotFolder: snap,
                sourceKind: SessionSourceKind(rawValue: sourceRaw) ?? .zai,
                projectId: projId,
                workspacePath: wsPath,
                metadata: meta
            ))
        }
        return list
    }

    private func fetchNodesByIdsLocked(chatId: String, nodeIds: Set<String>) throws -> [String: MessageNode] {
        guard !nodeIds.isEmpty else { return [:] }
        var map: [String: MessageNode] = [:]
        let allIds = Array(nodeIds)
        var offset = 0
        while offset < allIds.count {
            let chunk = Array(allIds[offset..<min(offset + 400, allIds.count)])
            offset += chunk.count
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let sql = """
                SELECT node_id, parent_id, children_json, role, timestamp_ms, text, thinking,
                       tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
                FROM message_nodes WHERE chat_id = ? AND node_id IN (\(placeholders));
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, chatId, -1, SQLITE_TRANSIENT)
            for (i, nid) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 2), nid, -1, SQLITE_TRANSIENT)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let nid = colString(stmt, 0)
                let pid = colOptString(stmt, 1)
                let chJSON = colString(stmt, 2)
                let role = colString(stmt, 3)
                let ts = sqlite3_column_int64(stmt, 4)
                let text = colString(stmt, 5)
                let think = colString(stmt, 6)
                let tools = colString(stmt, 7)
                let tcJSON = colString(stmt, 8)
                let model = colString(stmt, 9)
                let originRaw = colString(stmt, 10)
                let hash = colString(stmt, 11)
                let provJSON = colOptString(stmt, 12)
                let children = (try? JSONDecoder().decode([String].self, from: Data(chJSON.utf8))) ?? []
                let calls = (try? JSONDecoder().decode([ToolCallRecord].self, from: Data(tcJSON.utf8))) ?? []
                let prov = provJSON.flatMap { try? JSONDecoder().decode(ResponseProvenance.self, from: Data($0.utf8)) }
                map[nid] = MessageNode(
                    chatId: chatId, nodeId: nid, parentId: pid, childrenIds: children,
                    role: role, timestampMs: ts, text: text, thinking: think,
                    toolsSummary: tools, toolCalls: calls, modelOrProvider: model,
                    origin: MessageOriginKind(rawValue: originRaw) ?? .zaiSync,
                    contentHash: hash, attachments: [], provenance: prov
                )
            }
        }
        return map
    }

    private func fetchNodeMapLocked(chatId: String) throws -> [String: MessageNode] {
        var stmt: OpaquePointer?
        let sql = """
            SELECT node_id, parent_id, children_json, role, timestamp_ms, text, thinking,
                   tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
            FROM message_nodes WHERE chat_id = ? ORDER BY seq_order ASC;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, chatId, -1, SQLITE_TRANSIENT)
        var map: [String: MessageNode] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let nid = colString(stmt, 0)
            let pid = colOptString(stmt, 1)
            let chJSON = colString(stmt, 2)
            let role = colString(stmt, 3)
            let ts = sqlite3_column_int64(stmt, 4)
            let text = colString(stmt, 5)
            let think = colString(stmt, 6)
            let tools = colString(stmt, 7)
            let tcJSON = colString(stmt, 8)
            let model = colString(stmt, 9)
            let originRaw = colString(stmt, 10)
            let hash = colString(stmt, 11)
            let provJSON = colOptString(stmt, 12)
            let children = (try? JSONDecoder().decode([String].self, from: Data(chJSON.utf8))) ?? []
            let calls = (try? JSONDecoder().decode([ToolCallRecord].self, from: Data(tcJSON.utf8))) ?? []
            let prov = provJSON.flatMap { try? JSONDecoder().decode(ResponseProvenance.self, from: Data($0.utf8)) }
            map[nid] = MessageNode(
                chatId: chatId, nodeId: nid, parentId: pid, childrenIds: children,
                role: role, timestampMs: ts, text: text, thinking: think,
                toolsSummary: tools, toolCalls: calls, modelOrProvider: model,
                origin: MessageOriginKind(rawValue: originRaw) ?? .zaiSync,
                contentHash: hash, attachments: [], provenance: prov
            )
        }
        return map
    }

    private func fetchRevisionsLocked(chatId: String) throws -> [ChatRevision] {
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, captured_at_ms, snapshot_folder, title, active_leaf_id,
                   active_nodes_json, message_count, saved_atts, missing_atts,
                   tree_hash, summary_line, events_json
            FROM chat_revisions WHERE chat_id = ? ORDER BY captured_at_ms DESC, id DESC;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, chatId, -1, SQLITE_TRANSIENT)
        var list: [ChatRevision] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let cap = sqlite3_column_int64(stmt, 1)
            let snap = colOptString(stmt, 2)
            let title = colString(stmt, 3)
            let leaf = colOptString(stmt, 4)
            let nodesJSON = colString(stmt, 5)
            let count = Int(sqlite3_column_int(stmt, 6))
            let saved = Int(sqlite3_column_int(stmt, 7))
            let miss = Int(sqlite3_column_int(stmt, 8))
            let hash = colString(stmt, 9)
            let summary = colString(stmt, 10)
            let evJSON = colString(stmt, 11)
            let activeIds = (try? JSONDecoder().decode([String].self, from: Data(nodesJSON.utf8))) ?? []
            let events = (try? JSONDecoder().decode([RevisionChangeEvent].self, from: Data(evJSON.utf8))) ?? []
            list.append(ChatRevision(
                id: id, chatId: chatId, capturedAtMs: cap, snapshotFolder: snap,
                title: title, activeLeafId: leaf, activeNodeIds: activeIds,
                messageCount: count, savedAttachments: saved, missingAttachments: miss,
                treeHash: hash, summaryLine: summary, events: events
            ))
        }
        return list
    }

    private func fetchAttachmentsLocked(chatId: String?) throws -> [AttachmentRecord] {
        var sql = """
            SELECT id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                   name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path,
                   abs_override_path, online_state, offline_state, extracted_text, last_error
            FROM attachments
            """
        var binds: [Any?] = []
        if let chatId {
            sql += " WHERE chat_id = ?"
            binds.append(chatId)
        }
        sql += " ORDER BY timestamp_ms DESC, name ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt: stmt, binds: binds)
        var out: [AttachmentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(readAttachmentRow(stmt))
        }
        return out
    }

    private func fetchAttachmentByIdLocked(_ id: String) throws -> AttachmentRecord? {
        let sql = """
            SELECT id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                   name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path,
                   abs_override_path, online_state, offline_state, extracted_text, last_error
            FROM attachments WHERE id = ? LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW ? readAttachmentRow(stmt) : nil
    }

    private func readAttachmentRow(_ stmt: OpaquePointer?) -> AttachmentRecord {
        AttachmentRecord(
            id: colString(stmt, 0),
            chatId: colString(stmt, 1),
            chatTitle: colString(stmt, 2),
            messageNodeId: colString(stmt, 3),
            role: colString(stmt, 4),
            timestampMs: sqlite3_column_int64(stmt, 5),
            zFileId: colOptString(stmt, 6),
            sourceURL: colOptString(stmt, 7),
            name: colString(stmt, 8),
            kind: colString(stmt, 9),
            mimeType: colOptString(stmt, 10),
            declaredSize: sqlite3_column_int64(stmt, 11),
            actualSize: sqlite3_column_int64(stmt, 12),
            sha256: colOptString(stmt, 13),
            localRelativePath: colOptString(stmt, 14),
            absoluteOverridePath: colOptString(stmt, 15),
            onlineState: AttachmentOnlineState(rawValue: colString(stmt, 16)) ?? .unknown,
            offlineState: AttachmentOfflineState(rawValue: colString(stmt, 17)) ?? .notDownloaded,
            extractedText: colOptString(stmt, 18),
            lastError: colOptString(stmt, 19)
        )
    }

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let text = errMsg.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(errMsg)
            throw NSError(domain: "VaultStore", code: 2, userInfo: [NSLocalizedDescriptionKey: text])
        }
    }

    private func run(_ sql: String, binds: [Any?]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "prepare failed"
            throw NSError(domain: "VaultStore", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt: stmt, binds: binds)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "step failed (\(rc))"
            throw NSError(domain: "VaultStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func scalarIntLocked(_ sql: String, binds: [Any?]) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt: stmt, binds: binds)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func bindAll(stmt: OpaquePointer?, binds: [Any?]) {
        for (idx, item) in binds.enumerated() {
            let pos = Int32(idx + 1)
            guard let item else {
                sqlite3_bind_null(stmt, pos)
                continue
            }
            switch item {
            case let s as String:
                sqlite3_bind_text(stmt, pos, s, -1, SQLITE_TRANSIENT)
            case let i as Int:
                sqlite3_bind_int64(stmt, pos, Int64(i))
            case let i64 as Int64:
                sqlite3_bind_int64(stmt, pos, i64)
            case let d as Double:
                sqlite3_bind_double(stmt, pos, d)
            case let data as Data:
                _ = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, pos, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
                }
            default:
                sqlite3_bind_text(stmt, pos, String(describing: item), -1, SQLITE_TRANSIENT)
            }
        }
    }

    private func colString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? ""
    }

    private func colOptString(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }
}
