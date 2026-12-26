// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Host-scoped Z.ai read-only API client, incremental sync engine, cross-snapshot
// attachment self-healing, targeted single-file retry, hardlink deduplication,
// and SHA-256 snapshot manifest verification.

import CryptoKit
import Darwin
import Foundation

// MARK: - Host-Scoped HTTP Client (Preserves Auth Across 1-Hop .z.ai Redirects Only)

final class ZaiAPIClient: NSObject, URLSessionTaskDelegate, Sendable {
    static let apiBase = "https://chat.z.ai/api/v1"
    static let userAgent = "zai-chat-recovery/2.0 (macOS-native, read-only)"

    static func isZaiHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "chat.z.ai" || host.hasSuffix(".z.ai")
    }

    static func mayForwardAuth(current: URL, previous: URL?, previousWasAuthed: Bool) -> Bool {
        if isZaiHost(current) { return true }
        if previousWasAuthed, let previous, isZaiHost(previous) { return true }
        return false
    }

    // Disable automatic redirects so we enforce HTTPS upgrade & host-scoped auth per hop.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    private func makeSession(timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout * 2, 120)
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    func requestData(
        method: String = "GET",
        url initialURL: URL,
        jsonBody: Data? = nil,
        token: String,
        timeout: TimeInterval = 30
    ) async throws -> Data {
        let session = makeSession(timeout: timeout)
        defer { session.finishTasksAndInvalidate() }

        for attempt in 1...3 {
            var currentURL = initialURL
            var previousURL: URL? = nil
            var authed = Self.isZaiHost(currentURL)
            var shouldRetry429 = false

            for _ in 0..<6 {
                try Task.checkCancellation()
                var req = URLRequest(url: currentURL)
                req.httpMethod = method
                req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                if jsonBody != nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    req.httpBody = jsonBody
                }
                if Self.mayForwardAuth(current: currentURL, previous: previousURL, previousWasAuthed: authed) {
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                }

                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }

                if [301, 302, 303, 307, 308].contains(http.statusCode) {
                    guard let loc = http.value(forHTTPHeaderField: "Location"),
                          var next = URL(string: loc, relativeTo: currentURL)?.absoluteURL else {
                        throw NSError(domain: "ZaiAPIClient", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "Redirect without Location header"])
                    }
                    if next.scheme?.lowercased() == "http",
                       var comps = URLComponents(url: next, resolvingAgainstBaseURL: true) {
                        comps.scheme = "https"
                        comps.port = 443
                        if let upgraded = comps.url { next = upgraded }
                    }
                    authed = Self.mayForwardAuth(current: next, previous: currentURL, previousWasAuthed: authed)
                    previousURL = currentURL
                    currentURL = next
                    continue
                }

                if http.statusCode == 429 && attempt < 3 {
                    let retryHeader = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    let waitSec = min(10.0, max(2.0, retryHeader ?? Double(4 * attempt)))
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    shouldRetry429 = true
                    break
                }

                guard (200..<300).contains(http.statusCode) else {
                    throw NSError(
                        domain: "ZaiAPIClient",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) from \(currentURL.host ?? "z.ai")"]
                    )
                }
                return data
            }
            if !shouldRetry429 { break }
        }
        throw NSError(domain: "ZaiAPIClient", code: 429,
                      userInfo: [NSLocalizedDescriptionKey: "chat.z.ai is rate-limiting requests right now. Wait a minute and try again."])
    }

    func validateToken(_ token: String) async -> (valid: Bool, email: String?, error: String?) {
        guard case .account(let email, _) = BrowserAuth.classifyToken(token) else {
            return (false, nil, "Token is missing or belongs to a guest session.")
        }
        do {
            let url = URL(string: "\(Self.apiBase)/chats/?page=1&size=1")!
            _ = try await requestData(url: url, token: token, timeout: 20)
            return (true, email, nil)
        } catch {
            return (false, email, error.localizedDescription)
        }
    }

    func listAllChats(token: String) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...500 {
            try Task.checkCancellation()
            let url = URL(string: "\(Self.apiBase)/chats/?page=\(page)&size=100")!
            let data = try await requestData(url: url, token: token)
            let parsed = try JSONSerialization.jsonObject(with: data)
            let items: [[String: Any]]
            if let arr = parsed as? [[String: Any]] {
                items = arr
            } else if let dict = parsed as? [String: Any],
                      let arr = (dict["items"] as? [[String: Any]]) ?? (dict["data"] as? [[String: Any]]) {
                items = arr
            } else {
                break
            }
            if items.isEmpty { break }
            all.append(contentsOf: items)
            if items.count < 100 { break }
        }
        return all
    }

    func fetchChatDetail(chatId: String, token: String) async throws -> [String: Any] {
        let escaped = chatId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatId
        let url = URL(string: "\(Self.apiBase)/chats/\(escaped)")!
        let data = try await requestData(url: url, token: token)
        guard let dict = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw NSError(domain: "ZaiAPIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Malformed chat detail JSON"])
        }
        return dict
    }

    func fetchMessagesBatch(chatId: String, nodeIds: [String], token: String) async throws -> [String: [String: Any]] {
        guard !nodeIds.isEmpty else { return [:] }
        let escaped = chatId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatId
        let url = URL(string: "\(Self.apiBase)/chats/\(escaped)/messages/batch")!
        var out: [String: [String: Any]] = [:]
        var idx = 0
        while idx < nodeIds.count {
            try Task.checkCancellation()
            let end = min(idx + 100, nodeIds.count)
            let chunk = Array(nodeIds[idx..<end])
            let body = try JSONSerialization.data(withJSONObject: ["ids": chunk])
            let raw = try await requestData(method: "POST", url: url, jsonBody: body, token: token)
            if let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
               let dataDict = root["data"] as? [String: [String: Any]] {
                for (k, v) in dataDict { out[k] = v }
            }
            idx = end
            if idx < nodeIds.count {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        return out
    }
}

// MARK: - Snapshot Manifest & Hardlink Deduplicator

enum SnapshotManifest {
    struct VerifySummary: Sendable {
        let snapshotCount: Int
        let filesOK: Int
        let filesBad: Int
        let problems: [String]
    }

    static func nextSnapshotFolderName(now: Date = Date()) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HHmm"
        return df.string(from: now)
    }

    static func listSnapshotDirectories(root: URL) -> [URL] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let re = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2} \d{4}$"#)
        return dirs.filter { u in
            guard (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            let n = u.lastPathComponent
            return re?.firstMatch(in: n, range: NSRange(n.startIndex..<n.endIndex, in: n)) != nil
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Creates a POSIX hardlink (`link(existing, dest)`), falling back to `copyItem`.
    @discardableResult
    static func hardlinkOrCopy(from existing: URL, to dest: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        if link(existing.path, dest.path) == 0 {
            return true
        }
        return (try? fm.copyItem(at: existing, to: dest)) != nil
    }

    static func deduplicate(snapshotDir: URL, previousSnapshotDir: URL?) -> (linkedFiles: Int, savedBytes: Int64) {
        guard let prev = previousSnapshotDir,
              FileManager.default.fileExists(atPath: prev.path),
              let enumerator = FileManager.default.enumerator(at: snapshotDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return (0, 0)
        }
        var linked = 0
        var saved: Int64 = 0
        let snapPrefix = snapshotDir.standardizedFileURL.path + "/"
        for case let fileURL as URL in enumerator {
            let std = fileURL.standardizedFileURL
            guard std.lastPathComponent != "manifest.json",
                  (try? std.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  std.path.hasPrefix(snapPrefix) else { continue }
            let rel = String(std.path.dropFirst(snapPrefix.count))
            let prevFile = prev.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: prevFile.path),
                  let szA = (try? std.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                  let szB = (try? prevFile.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                  szA == szB,
                  VaultStore.sha256File(at: std) == VaultStore.sha256File(at: prevFile) else {
                continue
            }
            try? FileManager.default.removeItem(at: std)
            if link(prevFile.path, std.path) == 0 {
                linked += 1
                saved += Int64(szA)
            } else {
                try? FileManager.default.copyItem(at: prevFile, to: std)
            }
        }
        return (linked, saved)
    }

    static func writeManifest(for snapshotDir: URL) throws {
        var filesMap: [String: String] = [:]
        let snapPrefix = snapshotDir.standardizedFileURL.path + "/"
        if let enumerator = FileManager.default.enumerator(at: snapshotDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                let std = fileURL.standardizedFileURL
                let name = std.lastPathComponent.lowercased()
                guard name != "manifest.json", name != "reopen-chats.html",
                      (try? std.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      std.path.hasPrefix(snapPrefix),
                      let hash = VaultStore.sha256File(at: std) else { continue }
                let rel = String(std.path.dropFirst(snapPrefix.count))
                filesMap[rel] = hash
            }
        }
        let iso = ISO8601DateFormatter().string(from: Date())
        let payload: [String: Any] = [
            "generated": iso,
            "files": filesMap
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: snapshotDir.appendingPathComponent("manifest.json"), options: .atomic)
    }

    static func verifyAll(root: URL) -> VerifySummary {
        let snaps = listSnapshotDirectories(root: root).reversed()
        var ok = 0
        var bad = 0
        var problems: [String] = []
        for snap in snaps {
            let name = snap.lastPathComponent
            let manifestURL = snap.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else {
                problems.append("\(name): no manifest.json (older backup)")
                continue
            }
            guard let data = try? Data(contentsOf: manifestURL),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let files = json["files"] as? [String: String] else {
                bad += 1
                problems.append("\(name): unreadable manifest.json")
                continue
            }
            for (rel, expectedHash) in files.sorted(by: { $0.key < $1.key }) {
                let target = snap.appendingPathComponent(rel).standardizedFileURL
                guard target.path.hasPrefix(snap.standardizedFileURL.path + "/"),
                      FileManager.default.fileExists(atPath: target.path) else {
                    bad += 1
                    problems.append("\(name): missing \(rel)")
                    continue
                }
                if VaultStore.sha256File(at: target) == expectedHash.lowercased() {
                    ok += 1
                } else {
                    bad += 1
                    problems.append("\(name): modified or damaged \(rel)")
                }
            }
        }
        return VerifySummary(snapshotCount: snaps.count, filesOK: ok, filesBad: bad, problems: problems)
    }
}

// MARK: - Incremental Sync & Attachment Self-Healing Engine

final class ZaiSyncEngine: Sendable {
    let vault: VaultStore
    let api: ZaiAPIClient

    struct SyncOutcome: Sendable {
        let accountEmail: String
        let totalRemoteChats: Int
        let syncedUpdatedChats: Int
        let skippedUnchangedChats: Int
        let failedChats: Int
        let newlyDownloadedAttachments: Int
        let autoHealedAttachments: Int
        let snapshotFolderName: String
    }

    init(vault: VaultStore, api: ZaiAPIClient = ZaiAPIClient()) {
        self.vault = vault
        self.api = api
    }

    /// Runs an incremental, read-only sync against chat.z.ai, writing a complete dated snapshot
    /// (hardlinking unchanged chats in O(1) without hitting `/chats/{id}`) and recording exact revisions.
    func syncAccount(
        token: String,
        accountEmail: String,
        forceFullRefresh: Bool = false,
        onProgress: @escaping @Sendable (Int, Int, String) -> Void
    ) async throws -> SyncOutcome {
        let remoteList = try await api.listAllChats(token: token)
        let sortedMeta = remoteList.sorted { a, b in
            let ua = (a["updated_at"] as? NSNumber)?.int64Value ?? 0
            let ub = (b["updated_at"] as? NSNumber)?.int64Value ?? 0
            return ua > ub
        }

        let previousSnap = SnapshotManifest.listSnapshotDirectories(root: vault.backupRootURL).first
        let snapName = SnapshotManifest.nextSnapshotFolderName()
        let snapDir = vault.backupRootURL.appendingPathComponent(snapName, isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)

        var updatedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var downloadedAtts = 0
        var healedAtts = 0
        var liveIds = Set<String>()

        for (index, meta) in sortedMeta.enumerated() {
            try Task.checkCancellation()
            guard let id = meta["id"] as? String, !id.isEmpty else { continue }
            liveIds.insert(id)
            let title = (meta["title"] as? String) ?? "untitled"
            let rawUpd = (meta["updated_at"] as? NSNumber)?.int64Value ?? 0
            let remoteUpdatedMs = rawUpd > 0 && rawUpd < 1_000_000_000_000 ? rawUpd * 1000 : rawUpd

            // Fast-path: reuse unchanged chat if already complete in Vault + previous snapshot
            if !forceFullRefresh,
               let existing = vault.fetchSession(id: id),
               existing.updatedAtMs >= remoteUpdatedMs,
               !existing.isReplyless,
               existing.missingAttachmentCount == 0,
               let prevDir = previousSnap,
               reuseChatFilesFromPreviousSnapshot(chatId: id, from: prevDir, to: snapDir) {
                skippedCount += 1
                onProgress(index + 1, sortedMeta.count, "Up to date: \(title)")
                continue
            }

            onProgress(index + 1, sortedMeta.count, "Syncing \(index + 1) of \(sortedMeta.count): \(title)")
            do {
                let res = try await syncSingleChat(
                    chatId: id,
                    meta: meta,
                    accountEmail: accountEmail,
                    token: token,
                    intoSnapshotDir: snapDir,
                    snapshotFolderName: snapName
                )
                updatedCount += 1
                downloadedAtts += res.downloaded
                healedAtts += res.healed
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedCount += 1
            }
        }

        vault.markSessionsDeletedUpstream(accountEmail: accountEmail, liveChatIds: liveIds)
        _ = SnapshotManifest.deduplicate(snapshotDir: snapDir, previousSnapshotDir: previousSnap)
        try? SnapshotManifest.writeManifest(for: snapDir)

        return SyncOutcome(
            accountEmail: accountEmail,
            totalRemoteChats: sortedMeta.count,
            syncedUpdatedChats: updatedCount,
            skippedUnchangedChats: skippedCount,
            failedChats: failedCount,
            newlyDownloadedAttachments: downloadedAtts,
            autoHealedAttachments: healedAtts,
            snapshotFolderName: snapName
        )
    }

    /// Syncs or repairs a single conversation (full DAG + attachments + cross-snapshot self-healing).
    @discardableResult
    func syncSingleChat(
        chatId: String,
        meta: [String: Any]?,
        accountEmail: String,
        token: String,
        intoSnapshotDir snapDir: URL,
        snapshotFolderName: String
    ) async throws -> (messages: Int, downloaded: Int, healed: Int) {
        let detail = try await api.fetchChatDetail(chatId: chatId, token: token)
        let title = (detail["title"] as? String) ?? (meta?["title"] as? String) ?? "untitled"
        let rawCreated = (detail["created_at"] as? NSNumber)?.int64Value ?? (meta?["created_at"] as? NSNumber)?.int64Value ?? 0
        let rawUpdated = (detail["updated_at"] as? NSNumber)?.int64Value ?? (meta?["updated_at"] as? NSNumber)?.int64Value ?? 0
        let createdMs = rawCreated > 0 && rawCreated < 1_000_000_000_000 ? rawCreated * 1000 : rawCreated
        let updatedMs = rawUpdated > 0 && rawUpdated < 1_000_000_000_000 ? rawUpdated * 1000 : rawUpdated

        var rawTreeMessages: [String: [String: Any]] = [:]
        var currentLeafId: String? = nil
        if let chatObj = detail["chat"] as? [String: Any],
           let hist = chatObj["history"] as? [String: Any] {
            currentLeafId = hist["currentId"] as? String
            if let mDict = hist["messages"] as? [String: [String: Any]] {
                rawTreeMessages = mDict
            }
        }

        let nodeIds = Array(rawTreeMessages.keys)
        let batch = try await api.fetchMessagesBatch(chatId: chatId, nodeIds: nodeIds, token: token)
        if !nodeIds.isEmpty && batch.isEmpty {
            throw NSError(domain: "ZaiSyncEngine", code: 503,
                          userInfo: [NSLocalizedDescriptionKey: "API returned empty message batch (rate-limited) — leaving existing backup untouched."])
        }

        for (nid, contentDetail) in batch {
            if var node = rawTreeMessages[nid] {
                node["content_detail"] = contentDetail
                rawTreeMessages[nid] = node
            }
        }

        var parsedNodes: [String: MessageNode] = [:]
        for (nid, mDict) in rawTreeMessages {
            parsedNodes[nid] = VaultStore.parseRawTreeMessageNode(
                chatId: chatId,
                chatTitle: title,
                nodeId: nid,
                dict: mDict,
                snapshotDir: snapDir
            )
        }

        // Download or auto-heal attachments across the parsed nodes
        var downloaded = 0
        var healed = 0
        var seq = 0
        let chatPrefix = String(chatId.prefix(8))
        let relAttFolder = "attachments/\(chatPrefix)"

        let activeOrder = VaultStore.linearizeActiveBranch(nodes: parsedNodes, activeLeafId: currentLeafId).map(\.nodeId)
        let remainingIds = parsedNodes.keys.filter { !activeOrder.contains($0) }.sorted()

        for nid in (activeOrder + remainingIds) {
            guard var node = parsedNodes[nid], !node.attachments.isEmpty else { continue }
            var updatedAtts: [AttachmentRecord] = []
            for var att in node.attachments {
                try Task.checkCancellation()
                seq += 1
                let safeFile = Self.safeFilename(att.name, fallbackKind: att.kind, sourceURL: att.sourceURL)
                let relPath = "\(relAttFolder)/\(String(format: "%03d", seq))_\(safeFile)"
                let destURL = snapDir.appendingPathComponent(relPath)

                // 1. Check if we ALREADY have a verified local copy in any earlier snapshot (0 network bytes + heals expired links!)
                if let existingCopy = vault.findExistingVerifiedAttachment(zFileId: att.zFileId, name: att.name, declaredSize: att.declaredSize),
                   let existingFileURL = existingCopy.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: vault.fetchSession(id: existingCopy.chatId)?.latestSnapshotFolder),
                   SnapshotManifest.hardlinkOrCopy(from: existingFileURL, to: destURL) {
                    let size = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? existingCopy.actualSize
                    att.localRelativePath = relPath
                    att.actualSize = size
                    att.sha256 = existingCopy.sha256 ?? VaultStore.sha256File(at: destURL)
                    att.offlineState = .verifiedOnMac
                    att.onlineState = .available
                    att.extractedText = existingCopy.extractedText ?? AttachmentTextExtractor.extractText(from: destURL, category: att.category)
                    updatedAtts.append(att)
                    continue
                }

                // 2. Otherwise download from Z.ai with size + SHA-256 check
                guard let urlStr = att.sourceURL, let downloadURL = URL(string: urlStr) else {
                    att.offlineState = .missingOrCorrupt
                    att.onlineState = .unknown
                    updatedAtts.append(att)
                    continue
                }

                do {
                    let bytes = try await api.requestData(url: downloadURL, token: token, timeout: 90)
                    guard !bytes.isEmpty, bytes.count <= 200 * 1024 * 1024 else {
                        throw NSError(domain: "ZaiSyncEngine", code: 422, userInfo: [NSLocalizedDescriptionKey: "Empty or oversized file"])
                    }
                    if att.declaredSize > 0 && Int64(bytes.count) != att.declaredSize {
                        throw NSError(domain: "ZaiSyncEngine", code: 410,
                                      userInfo: [NSLocalizedDescriptionKey: "Size mismatch (\(bytes.count) vs \(att.declaredSize) bytes — link expired)"])
                    }
                    try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: destURL, options: .atomic)
                    att.localRelativePath = relPath
                    att.actualSize = Int64(bytes.count)
                    att.sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    att.offlineState = .verifiedOnMac
                    att.onlineState = .available
                    att.extractedText = AttachmentTextExtractor.extractText(from: destURL, category: att.category)
                    att.lastError = nil
                    downloaded += 1
                } catch {
                    // Self-heal attempt if network failed or link expired!
                    if let fallback = findAnyMatchingFileInBackups(fileName: safeFile, expectedSize: att.declaredSize),
                       SnapshotManifest.hardlinkOrCopy(from: fallback, to: destURL) {
                        att.localRelativePath = relPath
                        att.actualSize = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? att.declaredSize
                        att.sha256 = VaultStore.sha256File(at: destURL)
                        att.offlineState = .healedFromSnapshot
                        att.onlineState = .expired
                        att.extractedText = AttachmentTextExtractor.extractText(from: destURL, category: att.category)
                        healed += 1
                    } else {
                        att.offlineState = .missingOrCorrupt
                        att.onlineState = .expired
                        att.lastError = error.localizedDescription
                    }
                }
                updatedAtts.append(att)
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            node.attachments = updatedAtts
            parsedNodes[nid] = node
        }

        let activeChain = VaultStore.linearizeActiveBranch(nodes: parsedNodes, activeLeafId: currentLeafId)
        try writePortableSnapshotFiles(
            chatId: chatId,
            accountEmail: accountEmail,
            title: title,
            createdMs: createdMs,
            updatedMs: updatedMs,
            activeLeafId: currentLeafId,
            activeChain: activeChain,
            rawTreeMessages: rawTreeMessages,
            intoSnapshotDir: snapDir
        )

        _ = try vault.upsertSessionGraph(
            chatId: chatId,
            accountEmail: accountEmail,
            title: title,
            createdAtMs: createdMs,
            updatedAtMs: updatedMs,
            activeLeafId: currentLeafId,
            nodes: Array(parsedNodes.values),
            snapshotFolder: snapshotFolderName,
            onlineState: .synced
        )

        return (activeChain.count, downloaded, healed)
    }

    /// Targeted single-attachment retry without re-downloading the whole conversation!
    func retrySingleAttachment(_ attachment: AttachmentRecord, token: String) async throws -> AttachmentRecord {
        let urlStr: String? = {
            if let s = attachment.sourceURL, !s.isEmpty { return s }
            if let fid = attachment.zFileId, !fid.isEmpty {
                let esc = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fid
                return "\(ZaiAPIClient.apiBase)/files/\(esc)/content"
            }
            return nil
        }()
        guard let urlStr, let downloadURL = URL(string: urlStr) else {
            throw NSError(domain: "ZaiSyncEngine", code: 400, userInfo: [NSLocalizedDescriptionKey: "No online URL or file ID recorded for this attachment."])
        }

        let bytes = try await api.requestData(url: downloadURL, token: token, timeout: 90)
        if attachment.declaredSize > 0 && Int64(bytes.count) != attachment.declaredSize {
            vault.updateAttachmentState(
                attachmentId: attachment.id,
                onlineState: .expired,
                offlineState: .missingOrCorrupt,
                lastError: "Website link expired (received \(bytes.count) bytes instead of \(attachment.declaredSize))."
            )
            throw NSError(domain: "ZaiSyncEngine", code: 410,
                          userInfo: [NSLocalizedDescriptionKey: "The file link on chat.z.ai has expired. You can still link a local copy from Finder."])
        }

        let session = vault.fetchSession(id: attachment.chatId)
        let safeFile = Self.safeFilename(attachment.name, fallbackKind: attachment.kind, sourceURL: urlStr)
        let rel = attachment.localRelativePath ?? "attachments/\(attachment.chatId.prefix(8))/retry_\(safeFile)"
        let targetDir: URL
        if let snap = session?.latestSnapshotFolder {
            targetDir = vault.backupRootURL.appendingPathComponent(snap, isDirectory: true)
        } else {
            targetDir = vault.backupRootURL.appendingPathComponent("_vault_files", isDirectory: true)
        }
        let dest = targetDir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: dest, options: .atomic)
        if session?.latestSnapshotFolder != nil {
            try? SnapshotManifest.writeManifest(for: targetDir)
        }

        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let extracted = AttachmentTextExtractor.extractText(from: dest, category: attachment.category)
        vault.updateAttachmentState(
            attachmentId: attachment.id,
            localRelPath: rel,
            actualSize: Int64(bytes.count),
            sha256: sha,
            onlineState: .available,
            offlineState: .verifiedOnMac,
            extractedText: extracted,
            lastError: .some(nil)
        )
        return vault.fetchAttachments(chatId: attachment.chatId).first(where: { $0.id == attachment.id }) ?? attachment
    }

    // MARK: - Portable Snapshot Writer (`zai-recovery/4` + Markdown)

    private func writePortableSnapshotFiles(
        chatId: String,
        accountEmail: String,
        title: String,
        createdMs: Int64,
        updatedMs: Int64,
        activeLeafId: String?,
        activeChain: [MessageNode],
        rawTreeMessages: [String: [String: Any]],
        intoSnapshotDir snapDir: URL
    ) throws {
        let localFmt = DateFormatter()
        localFmt.dateFormat = "yyyy-MM-dd HH:mm"

        // 1. Readable Markdown twin
        var md = "# \(title)\n\n"
        md += "- id: \(chatId)\n"
        md += "- account: \(accountEmail)\n"
        md += "- direct url: https://chat.z.ai/c/\(chatId)\n"
        if createdMs > 0 { md += "- created: \(localFmt.string(from: Date(timeIntervalSince1970: Double(createdMs) / 1000.0)))\n" }
        if updatedMs > 0 { md += "- updated: \(localFmt.string(from: Date(timeIntervalSince1970: Double(updatedMs) / 1000.0)))\n" }
        md += "\n---\n\n"

        var jsonMessages: [[String: Any]] = []
        for node in activeChain {
            let stamp = node.timestampMs > 0 ? localFmt.string(from: Date(timeIntervalSince1970: Double(node.timestampMs) / 1000.0)) : ""
            md += "## \(node.role)\(stamp.isEmpty ? "" : "  (\(stamp))")\n\n"
            if !node.thinking.isEmpty {
                md += "<details><summary>thinking</summary>\n\n\(node.thinking.prefix(4000))\n\n</details>\n\n"
            }
            if !node.toolsSummary.isEmpty {
                md += "> tools used: \(node.toolsSummary)\n\n"
            }
            if !node.text.isEmpty {
                md += "\(node.text)\n\n"
            }
            var attJSON: [[String: Any]] = []
            for a in node.attachments {
                if a.isAvailableOffline, let rel = a.localRelativePath {
                    let esc = rel.replacingOccurrences(of: " ", with: "%20")
                    md += a.kind == "image" ? "![\(a.name)](\(esc))\n\n" : "[\(a.name)](\(esc))\n\n"
                } else {
                    md += "_(attachment could not be saved: \(a.name))_\n\n"
                }
                var ao: [String: Any] = [
                    "kind": a.kind,
                    "name": a.name,
                    "size": max(a.actualSize, a.declaredSize),
                    "missing": !a.isAvailableOffline
                ]
                if let p = a.localRelativePath { ao["path"] = p }
                if let fid = a.zFileId { ao["file_id"] = fid }
                if let su = a.sourceURL { ao["source_url"] = su }
                if let mime = a.mimeType { ao["mime_type"] = mime }
                if let sha = a.sha256 { ao["sha256"] = sha }
                attJSON.append(ao)
            }

            var mo: [String: Any] = [
                "id": node.nodeId,
                "role": node.role,
                "stamp": stamp,
                "timestamp_ms": node.timestampMs,
                "text": node.text,
                "thinking": node.thinking,
                "tools": node.toolsSummary,
                "model": node.modelOrProvider
            ]
            if !attJSON.isEmpty { mo["attachments"] = attJSON }
            jsonMessages.append(mo)
        }

        let mdFileName = "\(Self.safeTitlePrefix(title))__\(chatId.prefix(8)).md"
        try md.write(to: snapDir.appendingPathComponent(mdFileName), atomically: true, encoding: .utf8)

        // 2. Portable `zai-recovery/4` JSON (readable by desktop-app, Python CLI, AND preserves full tree!)
        var rootJSON: [String: Any] = [
            "schema": "zai-recovery/4",
            "id": chatId,
            "account_email": accountEmail,
            "title": title,
            "created_at": createdMs,
            "updated_at": updatedMs,
            "messages": jsonMessages
        ]
        if let activeLeafId { rootJSON["active_leaf_id"] = activeLeafId }
        if !rawTreeMessages.isEmpty {
            rootJSON["tree_chat"] = [
                "history": [
                    "currentId": activeLeafId as Any,
                    "messages": rawTreeMessages
                ]
            ]
        }
        let jsonData = try JSONSerialization.data(withJSONObject: rootJSON, options: [.prettyPrinted, .sortedKeys])
        try jsonData.write(to: snapDir.appendingPathComponent("\(chatId).json"), options: .atomic)
    }

    private func reuseChatFilesFromPreviousSnapshot(chatId: String, from prevDir: URL, to newDir: URL) -> Bool {
        let jsonSrc = prevDir.appendingPathComponent("\(chatId).json")
        guard FileManager.default.fileExists(atPath: jsonSrc.path) else { return false }
        guard SnapshotManifest.hardlinkOrCopy(from: jsonSrc, to: newDir.appendingPathComponent("\(chatId).json")) else {
            return false
        }
        let prefix8 = String(chatId.prefix(8))
        if let files = try? FileManager.default.contentsOfDirectory(at: prevDir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "md" && f.lastPathComponent.contains("__\(prefix8)") {
                SnapshotManifest.hardlinkOrCopy(from: f, to: newDir.appendingPathComponent(f.lastPathComponent))
            }
        }
        let prevAttDir = prevDir.appendingPathComponent("attachments/\(prefix8)", isDirectory: true)
        if FileManager.default.fileExists(atPath: prevAttDir.path),
           let attFiles = try? FileManager.default.contentsOfDirectory(at: prevAttDir, includingPropertiesForKeys: nil) {
            for af in attFiles {
                let dst = newDir.appendingPathComponent("attachments/\(prefix8)/\(af.lastPathComponent)")
                SnapshotManifest.hardlinkOrCopy(from: af, to: dst)
            }
        }
        return true
    }

    private func findAnyMatchingFileInBackups(fileName: String, expectedSize: Int64) -> URL? {
        for snap in SnapshotManifest.listSnapshotDirectories(root: vault.backupRootURL) {
            let attRoot = snap.appendingPathComponent("attachments", isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(at: attRoot, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent.hasSuffix(fileName) else { continue }
                if expectedSize > 0 {
                    let sz = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if sz == expectedSize { return fileURL }
                } else {
                    return fileURL
                }
            }
        }
        return nil
    }

    static func safeTitlePrefix(_ title: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>.\0\n\r\t")
        let trimmed = String(title.prefix(48))
        let cleaned = trimmed.components(separatedBy: disallowed).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "chat" : cleaned
    }

    static func safeFilename(_ rawName: String, fallbackKind: String, sourceURL: String?) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>\0\n\r\t")
        var cleaned = rawName.components(separatedBy: disallowed).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = "attachment"
        }
        if (cleaned as NSString).pathExtension.isEmpty {
            let urlExt = sourceURL.flatMap { URL(string: $0)?.pathExtension }.flatMap { $0.isEmpty || $0 == "content" ? nil : ".\($0)" }
            let ext = urlExt ?? (fallbackKind == "image" ? ".png" : (fallbackKind == "audio" ? ".mp3" : ".bin"))
            cleaned += ext
        }
        return String(cleaned.prefix(90))
    }
}
