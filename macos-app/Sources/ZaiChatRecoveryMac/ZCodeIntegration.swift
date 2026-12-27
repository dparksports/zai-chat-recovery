// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Bidirectional ZCode Project, Task, Subagent & Attachment Vault Integration.
// Compatible with `.zcodetransfer` (format: "zcode-export", formatVersion: 1),
// unpacked export folders, and live `~/.zcode` databases (using SQLite Online
// Backup API `sqlite3_backup_init` while ZCode is open + `file:...?immutable=1`
// fallback when ZCode quit without `-shm`).

import AppKit
import Compression
import CryptoKit
import Foundation
import SQLite3
import SwiftUI
import UniformTypeIdentifiers

private let ZCODE_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Pure-Swift In-Memory ZIP Archive Reader & Writer (Shared by .zcodetransfer & Google Takeout)

enum VaultZipArchive {
    struct Reader {
        struct EntryMeta {
            let method: UInt16
            let compressedRange: Range<Int>
            let uncompressedSize: Int
        }

        let data: Data
        let archiveName: String
        private(set) var rawEntries: [String: EntryMeta] = [:]

        init(data: Data, name: String) throws {
            self.data = data
            self.archiveName = name
            try parseCentralDirectory()
        }

        init(fileURL: URL) throws {
            let bytes = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            try self.init(data: bytes, name: fileURL.lastPathComponent)
        }

        func listRawEntries() -> [String] {
            rawEntries.keys.sorted()
        }

        /// Returns entries stripped of a single shared top-level directory if every entry lives under one folder
        /// (matches `ZCode Transfer YYYY-MM-DD.zcodetransfer` layout).
        func strippedTopFolderMap() -> [String: String] {
            let keys = Array(rawEntries.keys)
            guard !keys.isEmpty else { return [:] }
            let tops = Set(keys.map { $0.split(separator: "/").first.map(String.init) ?? $0 })
            if tops.count == 1, let top = tops.first, keys.allSatisfy({ $0.hasPrefix(top + "/") }) {
                var out: [String: String] = [:]
                for k in keys {
                    out[String(k.dropFirst(top.count + 1))] = k
                }
                return out
            }
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, $0) })
        }

        func extractRawEntry(_ rawName: String) throws -> Data {
            guard let meta = rawEntries[rawName] else {
                throw NSError(domain: "VaultZipArchive", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "Entry '\(rawName)' not found in \(archiveName)."
                ])
            }
            if meta.uncompressedSize == 0 { return Data() }
            let slice = data.subdata(in: meta.compressedRange)
            if meta.method == 0 {
                return slice
            }
            guard meta.method == 8 else {
                throw NSError(domain: "VaultZipArchive", code: 415, userInfo: [
                    NSLocalizedDescriptionKey: "Unsupported ZIP compression method (\(meta.method)) in \(archiveName)."
                ])
            }
            var output = Data(count: meta.uncompressedSize)
            let decoded = slice.withUnsafeBytes { srcPtr -> Int in
                output.withUnsafeMutableBytes { dstPtr -> Int in
                    guard let sBase = srcPtr.bindMemory(to: UInt8.self).baseAddress,
                          let dBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dBase, meta.uncompressedSize,
                        sBase, slice.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard decoded == meta.uncompressedSize else {
                throw NSError(domain: "VaultZipArchive", code: 422, userInfo: [
                    NSLocalizedDescriptionKey: "Corrupt compressed entry '\(rawName)' in \(archiveName)."
                ])
            }
            return output
        }

        private func u16(_ offset: Int) -> Int {
            Int(data[data.startIndex + offset]) | (Int(data[data.startIndex + offset + 1]) << 8)
        }

        private func u32(_ offset: Int) -> Int {
            var res = 0
            for b in 0..<4 {
                res |= Int(data[data.startIndex + offset + b]) << (8 * b)
            }
            return res
        }

        private mutating func parseCentralDirectory() throws {
            guard data.count >= 22 else {
                throw NSError(domain: "VaultZipArchive", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "\(archiveName) is too small to be a valid archive."
                ])
            }
            var eocd = -1
            let minPos = max(0, data.count - 22 - 65_535)
            var pos = data.count - 22
            while pos >= minPos {
                if u32(pos) == 0x0605_4B50 { eocd = pos; break }
                pos -= 1
            }
            guard eocd >= 0 else {
                throw NSError(domain: "VaultZipArchive", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "\(archiveName) is not a valid ZIP or transfer archive."
                ])
            }
            let count = u16(eocd + 10)
            var offset = u32(eocd + 16)
            for _ in 0..<count {
                guard offset + 46 <= data.count, u32(offset) == 0x0201_4B50 else { break }
                let method = UInt16(u16(offset + 10))
                let compSize = u32(offset + 20)
                let uncompSize = u32(offset + 24)
                let nameLen = u16(offset + 28)
                let extraLen = u16(offset + 30)
                let commentLen = u16(offset + 32)
                let localHeaderOffset = u32(offset + 42)
                guard offset + 46 + nameLen <= data.count else { break }
                let nameData = data.subdata(in: (data.startIndex + offset + 46)..<(data.startIndex + offset + 46 + nameLen))
                let rawName = String(decoding: nameData, as: UTF8.self)
                offset += 46 + nameLen + extraLen + commentLen

                if rawName.contains("\0") {
                    throw NSError(domain: "VaultZipArchive", code: 403, userInfo: [
                        NSLocalizedDescriptionKey: "Unsafe NUL path inside \(archiveName)."
                    ])
                }
                let cleanParts = rawName.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
                if cleanParts.contains("..") {
                    throw NSError(domain: "VaultZipArchive", code: 403, userInfo: [
                        NSLocalizedDescriptionKey: "Refused path traversal entry '\(rawName)' in \(archiveName)."
                    ])
                }
                if rawName.hasSuffix("/") { continue }
                guard localHeaderOffset + 30 <= data.count, u32(localHeaderOffset) == 0x0403_4B50 else { continue }
                let localNameLen = u16(localHeaderOffset + 26)
                let localExtraLen = u16(localHeaderOffset + 28)
                let dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen
                guard dataStart >= 0, dataStart + compSize <= data.count else { continue }
                rawEntries[rawName] = EntryMeta(
                    method: method,
                    compressedRange: (data.startIndex + dataStart)..<(data.startIndex + dataStart + compSize),
                    uncompressedSize: uncompSize
                )
            }
        }
    }

    struct Writer {
        private struct CentralEntry {
            let name: Data
            let method: UInt16
            let crc: UInt32
            let compSize: Int
            let uncompSize: Int
            let offset: Int
            let time: UInt16
            let date: UInt16
        }

        private var body: [UInt8] = []
        private var central: [CentralEntry] = []

        mutating func add(entryPath: String, data: Data, modifiedAt: Date = Date()) {
            let nameBytes = Array(entryPath.utf8)
            let plain = [UInt8](data)
            var method: UInt16 = 0
            var stored = plain
            if !plain.isEmpty {
                var compressed = [UInt8](repeating: 0, count: plain.count)
                let written = plain.withUnsafeBufferPointer { src -> Int in
                    compressed.withUnsafeMutableBufferPointer { dst -> Int in
                        guard let s = src.baseAddress, let d = dst.baseAddress else { return 0 }
                        return compression_encode_buffer(d, dst.count, s, src.count, nil, COMPRESSION_ZLIB)
                    }
                }
                if written > 0 && written < plain.count {
                    method = 8
                    stored = Array(compressed[0..<written])
                }
            }
            let crc = Self.crc32(plain)
            let (dosTime, dosDate) = Self.dosDateTime(modifiedAt)
            let offset = body.count

            body.append(contentsOf: Self.leBytes(0x0403_4B50, count: 4))
            body.append(contentsOf: Self.leBytes(20, count: 2))
            body.append(contentsOf: Self.leBytes(0x0800, count: 2))
            body.append(contentsOf: Self.leBytes(UInt64(method), count: 2))
            body.append(contentsOf: Self.leBytes(UInt64(dosTime), count: 2))
            body.append(contentsOf: Self.leBytes(UInt64(dosDate), count: 2))
            body.append(contentsOf: Self.leBytes(UInt64(crc), count: 4))
            body.append(contentsOf: Self.leBytes(UInt64(stored.count), count: 4))
            body.append(contentsOf: Self.leBytes(UInt64(plain.count), count: 4))
            body.append(contentsOf: Self.leBytes(UInt64(nameBytes.count), count: 2))
            body.append(contentsOf: Self.leBytes(0, count: 2))
            body.append(contentsOf: nameBytes)
            body.append(contentsOf: stored)

            central.append(CentralEntry(
                name: Data(nameBytes), method: method, crc: crc,
                compSize: stored.count, uncompSize: plain.count,
                offset: offset, time: dosTime, date: dosDate
            ))
        }

        func finish() -> Data {
            var out = Data(body)
            let centralStart = out.count
            for c in central {
                var rec: [UInt8] = []
                rec.append(contentsOf: Self.leBytes(0x0201_4B50, count: 4))
                rec.append(contentsOf: Self.leBytes(0x031E, count: 2))
                rec.append(contentsOf: Self.leBytes(20, count: 2))
                rec.append(contentsOf: Self.leBytes(0x0800, count: 2))
                rec.append(contentsOf: Self.leBytes(UInt64(c.method), count: 2))
                rec.append(contentsOf: Self.leBytes(UInt64(c.time), count: 2))
                rec.append(contentsOf: Self.leBytes(UInt64(c.date), count: 2))
                rec.append(contentsOf: Self.leBytes(UInt64(c.crc), count: 4))
                rec.append(contentsOf: Self.leBytes(UInt64(c.compSize), count: 4))
                rec.append(contentsOf: Self.leBytes(UInt64(c.uncompSize), count: 4))
                rec.append(contentsOf: Self.leBytes(UInt64(c.name.count), count: 2))
                rec.append(contentsOf: Self.leBytes(0, count: 2))
                rec.append(contentsOf: Self.leBytes(0, count: 2))
                rec.append(contentsOf: Self.leBytes(0, count: 2))
                rec.append(contentsOf: Self.leBytes(0, count: 2))
                rec.append(contentsOf: Self.leBytes(0, count: 4))
                rec.append(contentsOf: Self.leBytes(UInt64(c.offset), count: 4))
                rec.append(contentsOf: c.name)
                out.append(contentsOf: rec)
            }
            let centralSize = out.count - centralStart
            var eocd: [UInt8] = []
            eocd.append(contentsOf: Self.leBytes(0x0605_4B50, count: 4))
            eocd.append(contentsOf: Self.leBytes(0, count: 2))
            eocd.append(contentsOf: Self.leBytes(0, count: 2))
            eocd.append(contentsOf: Self.leBytes(UInt64(central.count), count: 2))
            eocd.append(contentsOf: Self.leBytes(UInt64(central.count), count: 2))
            eocd.append(contentsOf: Self.leBytes(UInt64(centralSize), count: 4))
            eocd.append(contentsOf: Self.leBytes(UInt64(centralStart), count: 4))
            eocd.append(contentsOf: Self.leBytes(0, count: 2))
            out.append(contentsOf: eocd)
            return out
        }

        private static func leBytes(_ val: UInt64, count: Int) -> [UInt8] {
            (0..<count).map { UInt8((val >> (8 * UInt64($0))) & 0xFF) }
        }

        private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
            let comps = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            let yr = max(1980, comps.year ?? 1980) - 1980
            let tm = UInt16(((comps.hour ?? 0) << 11) | ((comps.minute ?? 0) << 5) | ((comps.second ?? 0) >> 1))
            let dt = UInt16((yr << 9) | ((comps.month ?? 1) << 5) | (comps.day ?? 1))
            return (tm, dt)
        }

        private static let crcTable: [UInt32] = (0..<256).map { idx -> UInt32 in
            var c = UInt32(idx)
            for _ in 0..<8 { c = (c & 1) == 1 ? (c >> 1) ^ 0xEDB8_8320 : (c >> 1) }
            return c
        }

        private static func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes { crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
            return ~crc
        }
    }
}

// MARK: - Read-Only Live/Quit SQLite Snapshot Helper (Adapts `import-zcode/SQLite.swift`)

final class ZCodeReadOnlyDatabase {
    private var handle: OpaquePointer?
    let path: String

    init(path: String) throws {
        self.path = path
        let opened = try Self.openSafeReadOnly(path)
        self.handle = opened
        sqlite3_busy_timeout(opened, 5_000)
    }

    deinit { close() }

    func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private static func openSafeReadOnly(_ path: String) throws -> OpaquePointer {
        let regular = try connectURI(path, immutable: false)
        if sqlite3_exec(regular, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) != SQLITE_CANTOPEN {
            return regular
        }
        sqlite3_close_v2(regular)
        // ZCode quit leaving a WAL-flagged database without `-shm`: open with `?immutable=1`.
        let imm = try connectURI(path, immutable: true)
        guard sqlite3_exec(imm, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(imm))
            sqlite3_close_v2(imm)
            throw NSError(domain: "ZCodeSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot read ZCode database \(path): \(msg)"])
        }
        return imm
    }

    private static func connectURI(_ path: String, immutable: Bool) throws -> OpaquePointer {
        let encoded = path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        let uri = immutable ? "file:\(encoded)?immutable=1" : path
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let opened = db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            if let db { sqlite3_close(db) }
            throw NSError(domain: "ZCodeSQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Cannot open \(path): \(msg)"])
        }
        _ = sqlite3_exec(opened, "PRAGMA query_only = ON;", nil, nil, nil)
        return opened
    }

    /// Snapshots a possibly-live WAL database using SQLite's Online Backup API (`sqlite3_backup_init`).
    static func snapshot(from sourcePath: String, to targetPath: String) throws {
        try FileManager.default.createDirectory(
            atPath: (targetPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let src = try ZCodeReadOnlyDatabase(path: sourcePath)
        defer { src.close() }
        var dstHandle: OpaquePointer?
        guard sqlite3_open_v2(targetPath, &dstHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let dst = dstHandle else {
            if let dstHandle { sqlite3_close(dstHandle) }
            throw NSError(domain: "ZCodeSQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create staging snapshot at \(targetPath)."])
        }
        guard let backup = sqlite3_backup_init(dst, "main", src.handle, "main") else {
            let msg = String(cString: sqlite3_errmsg(dst))
            sqlite3_close_v2(dst)
            throw NSError(domain: "ZCodeSQLite", code: 3, userInfo: [NSLocalizedDescriptionKey: "Backup init failed: \(msg)"])
        }
        let stepRc = sqlite3_backup_step(backup, -1)
        let finRc = sqlite3_backup_finish(backup)
        guard stepRc == SQLITE_DONE, finRc == SQLITE_OK else {
            sqlite3_close_v2(dst)
            throw NSError(domain: "ZCodeSQLite", code: 4, userInfo: [NSLocalizedDescriptionKey: "SQLite online backup incomplete (\(stepRc)/\(finRc))."])
        }
        _ = sqlite3_exec(dst, "PRAGMA journal_mode = DELETE;", nil, nil, nil)
        sqlite3_close_v2(dst)
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: targetPath + suffix) {
            try? FileManager.default.removeItem(atPath: targetPath + suffix)
        }
    }

    func tableExists(_ name: String) -> Bool {
        let rows = (try? query("SELECT 1 AS n FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;", binds: [name])) ?? []
        return !rows.isEmpty
    }

    func query(_ sql: String, binds: [String] = []) throws -> [[String: Any]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "prepare error"
            throw NSError(domain: "ZCodeSQLite", code: 5, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_finalize(prepared) }
        for (idx, val) in binds.enumerated() {
            sqlite3_bind_text(prepared, Int32(idx + 1), val, -1, ZCODE_SQLITE_TRANSIENT)
        }
        var out: [[String: Any]] = []
        let colCount = sqlite3_column_count(prepared)
        while true {
            let rc = sqlite3_step(prepared)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "step error"
                throw NSError(domain: "ZCodeSQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
            }
            var row: [String: Any] = [:]
            for c in 0..<colCount {
                let name = String(cString: sqlite3_column_name(prepared, c))
                switch sqlite3_column_type(prepared, c) {
                case SQLITE_INTEGER:
                    row[name] = sqlite3_column_int64(prepared, c)
                case SQLITE_FLOAT:
                    let d = sqlite3_column_double(prepared, c)
                    row[name] = d.isFinite ? d : NSNull()
                case SQLITE_TEXT:
                    row[name] = sqlite3_column_text(prepared, c).map { String(cString: $0) } ?? ""
                default:
                    row[name] = NSNull()
                }
            }
            out.append(row)
        }
        return out
    }
}

// MARK: - ZCode Store Discovery, Secret Blocklist & Import/Export Engine

struct ZCodeStoreSummary: Sendable {
    let dataRoot: URL
    let exists: Bool
    let projectCount: Int
    let taskCount: Int
    let sessionCount: Int
    let artifactFileCount: Int
    let zcodeAppearsRunning: Bool
}

struct ZCodeImportResult: Sendable {
    let importedProjects: Int
    let importedTasks: Int
    let importedSubagents: Int
    let importedAttachments: Int
    let warnings: [String]
}

struct ZCodeExportResult: Sendable {
    let outputURL: URL
    let projectCount: Int
    let taskCount: Int
    let bundledAttachmentCount: Int
    let warnings: [String]
}

enum ZCodeVaultManager {
    static let transferExtension = "zcodetransfer"

    /// Default `~/.zcode` or `$ZCODE_DATA_BASE_DIR/.zcode` matching `import-zcode/lib/stores.mjs`.
    static func defaultDataRootURL() -> URL {
        if let env = ProcessInfo.processInfo.environment["ZCODE_DATA_BASE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true).appendingPathComponent(".zcode", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zcode", isDirectory: true)
    }

    static func suggestedTransferFileName(date: Date = Date()) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return "ZCode Transfer \(df.string(from: date)).\(transferExtension)"
    }

    /// Strict secret exclusion boundary per `import-zcode/SPEC.md` + standard developer secret patterns.
    static func isExcludedSecretPath(_ pathOrName: String) -> Bool {
        let lower = pathOrName.replacingOccurrences(of: "\\", with: "/").lowercased()
        let name = (lower as NSString).lastPathComponent
        if name == "credentials.json" || name == "provider_config.json" || name == ".env" || name.hasPrefix(".env.") {
            return true
        }
        if name.hasPrefix("bot-") && name.hasSuffix(".json") { return true }
        if name == "id_rsa" || name == "id_ed25519" || name.hasSuffix(".pem") || name.hasSuffix(".p12") || name.hasSuffix(".key") {
            return true
        }
        let segments = lower.split(separator: "/")
        if segments.contains("certs") || segments.contains(".ssh") || segments.contains("node_modules") || segments.contains(".git") {
            return true
        }
        return false
    }

    static func isValidTaskID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 180 else { return false }
        return id.unicodeScalars.allSatisfy { ch in
            CharacterSet.alphanumerics.contains(ch) || ch == "_" || ch == "-" || ch == "."
        } && !id.contains("..")
    }

    static func workspaceHash(_ workspacePath: String, _ workspaceIdentity: String? = nil) -> String {
        let key = (workspaceIdentity?.isEmpty == false) ? workspaceIdentity! : workspacePath
        let hex = VaultStore.sha256Hex(key)
        return String(hex.prefix(12))
    }

    static func inspectLocalStore(at dataRoot: URL = defaultDataRootURL()) -> ZCodeStoreSummary {
        let fm = FileManager.default
        let indexDB = dataRoot.appendingPathComponent("v2/tasks-index.sqlite")
        let cliDB = dataRoot.appendingPathComponent("cli/db/db.sqlite")
        guard fm.fileExists(atPath: indexDB.path), fm.fileExists(atPath: cliDB.path) else {
            return ZCodeStoreSummary(dataRoot: dataRoot, exists: false, projectCount: 0, taskCount: 0, sessionCount: 0, artifactFileCount: 0, zcodeAppearsRunning: false)
        }

        let staging = fm.temporaryDirectory.appendingPathComponent("zcode-inspect-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        var pCount = 0
        var tCount = 0
        var sCount = 0
        do {
            let idxSnap = staging.appendingPathComponent("tasks-index.sqlite").path
            let cliSnap = staging.appendingPathComponent("db.sqlite").path
            try ZCodeReadOnlyDatabase.snapshot(from: indexDB.path, to: idxSnap)
            try ZCodeReadOnlyDatabase.snapshot(from: cliDB.path, to: cliSnap)
            let idx = try ZCodeReadOnlyDatabase(path: idxSnap)
            let cli = try ZCodeReadOnlyDatabase(path: cliSnap)
            defer { idx.close(); cli.close() }
            if idx.tableExists("projects") {
                pCount = Int((try? idx.query("SELECT COUNT(*) AS n FROM projects WHERE COALESCE(host_id, 'local') = 'local' AND deleted = 0;").first?["n"] as? Int64) ?? 0)
            }
            if idx.tableExists("tasks") {
                tCount = Int((try? idx.query("SELECT COUNT(*) AS n FROM tasks WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND COALESCE(host_id, '') IN ('', 'local');").first?["n"] as? Int64) ?? 0)
            }
            if cli.tableExists("session") {
                sCount = Int((try? cli.query("SELECT COUNT(*) AS n FROM session;").first?["n"] as? Int64) ?? 0)
            }
        } catch {
            // Fall back gracefully
        }

        var artifactFiles = 0
        for sub in ["cli/artifacts", "cli/exec", "cli/agents", "cli/sessions", "v2/sessions"] {
            let dir = dataRoot.appendingPathComponent(sub, isDirectory: true)
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for case let f as URL in enumerator {
                    if !isExcludedSecretPath(f.path), (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        artifactFiles += 1
                    }
                }
            }
        }
        let running = isZCodeRunning(dataRoot: dataRoot)
        return ZCodeStoreSummary(
            dataRoot: dataRoot, exists: true,
            projectCount: pCount, taskCount: tCount, sessionCount: sCount,
            artifactFileCount: artifactFiles, zcodeAppearsRunning: running
        )
    }

    static func isZCodeRunning(dataRoot: URL) -> Bool {
        let fm = FileManager.default
        for lockRel in ["v2/tasks-index.lock", "cli/db/db.lock", "zcode.lock"] {
            if fm.fileExists(atPath: dataRoot.appendingPathComponent(lockRel).path) {
                return true
            }
        }
        let runningApps = NSWorkspace.shared.runningApplications
        return runningApps.contains { app in
            let name = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            return name == "zcode" || bid.contains("zcode")
        }
    }

    // MARK: - Fast Incremental Auto-Indexing Fingerprint for Search Domain & Smart Refresh

    static func computeLocalStoreFingerprint(at dataRoot: URL = defaultDataRootURL()) -> String? {
        let fm = FileManager.default
        let idx = dataRoot.appendingPathComponent("v2/tasks-index.sqlite")
        let cli = dataRoot.appendingPathComponent("cli/db/db.sqlite")
        guard fm.fileExists(atPath: idx.path), fm.fileExists(atPath: cli.path) else { return nil }
        let watched = [
            idx,
            dataRoot.appendingPathComponent("v2/tasks-index.sqlite-wal"),
            cli,
            dataRoot.appendingPathComponent("cli/db/db.sqlite-wal"),
            dataRoot.appendingPathComponent("cli/artifacts"),
            dataRoot.appendingPathComponent("v2/sessions")
        ]
        var parts: [String] = []
        for u in watched {
            if let attr = try? fm.attributesOfItem(atPath: u.path) {
                let sz = (attr[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = (attr[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                parts.append("\(u.lastPathComponent):\(sz):\(Int64(mtime * 1000))")
            }
        }
        return parts.joined(separator: "|")
    }

    private static func fingerprintDefaultsKey(for vault: VaultStore, dataRoot: URL) -> String {
        let h = VaultStore.sha256Hex("\(vault.dbURL.standardizedFileURL.path)|\(dataRoot.standardizedFileURL.path)").prefix(16)
        return "zcodeAutoIndexFingerprint_\(h)"
    }

    static func hasUnindexedLocalChanges(dataRoot: URL = defaultDataRootURL(), for vault: VaultStore) -> Bool {
        guard let currentFP = computeLocalStoreFingerprint(at: dataRoot) else { return false }
        let key = fingerprintDefaultsKey(for: vault, dataRoot: dataRoot)
        let saved = UserDefaults.standard.string(forKey: key)
        return saved != currentFP
    }

    /// Safely checks whether local `~/.zcode` has changed since last sync; when changed (or `force == true`),
    /// incrementally imports all ZCode projects, tasks, subagents, checklists, and attachments into `vault`
    /// using SQLite's Online Backup API without locking a running ZCode instance.
    @discardableResult
    static func syncLocalStoreIfChanged(
        dataRoot: URL = defaultDataRootURL(),
        into vault: VaultStore,
        force: Bool = false
    ) -> ZCodeImportResult? {
        guard let currentFP = computeLocalStoreFingerprint(at: dataRoot) else { return nil }
        let key = fingerprintDefaultsKey(for: vault, dataRoot: dataRoot)
        if !force, UserDefaults.standard.string(forKey: key) == currentFP {
            _ = vault.reindexZCodeSessionsIfNeeded()
            return nil
        }
        do {
            let res = try importFromLiveStore(
                dataRoot: dataRoot,
                into: vault,
                includeOrphanSessions: true,
                snapshotWorkspaceDocsUnder25MB: true,
                skipUnchangedTasks: !force
            )
            UserDefaults.standard.set(currentFP, forKey: key)
            return res
        } catch {
            return nil
        }
    }

    // MARK: - 1. Import Live `~/.zcode` Directly Into Vault (Works Even While ZCode Is Open!)

    static func importFromLiveStore(
        dataRoot: URL = defaultDataRootURL(),
        into vault: VaultStore,
        includeOrphanSessions: Bool = true,
        snapshotWorkspaceDocsUnder25MB: Bool = true,
        skipUnchangedTasks: Bool = false
    ) throws -> ZCodeImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("zcode-live-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        // Build an in-memory staging export folder (reusing exact zcode-export layout + collecting live artifacts!)
        let exportFolder = staging.appendingPathComponent("archive", isDirectory: true)
        _ = try exportLiveStoreToDirectory(
            dataRoot: dataRoot,
            outDir: exportFolder,
            bundleAttachments: true,
            includeOrphanSessions: includeOrphanSessions,
            snapshotWorkspaceDocsUnder25MB: snapshotWorkspaceDocsUnder25MB
        )
        return try importFromArchiveOrDirectory(at: exportFolder, into: vault, skipUnchangedTasks: skipUnchangedTasks)
    }

    // MARK: - 2. Import `.zcodetransfer` Archive OR Unpacked Export Folder Into Vault

    static func importFromArchiveOrDirectory(
        at url: URL,
        into vault: VaultStore,
        skipUnchangedTasks: Bool = false
    ) throws -> ZCodeImportResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NSError(domain: "ZCodeVaultManager", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "ZCode path not found: \(url.path)"
            ])
        }

        // Abstract reader over either a directory or an in-memory `.zcodetransfer` ZIP
        let listFiles: () -> [String]
        let readBytes: (String) throws -> Data

        if isDir.boolValue {
            // Check if user selected `.zcode` live root directly!
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("v2/tasks-index.sqlite").path) {
                return try importFromLiveStore(dataRoot: url, into: vault)
            }
            let rootPath = url.standardizedFileURL.path
            listFiles = {
                var acc: [String] = []
                if let en = FileManager.default.enumerator(atPath: rootPath) {
                    while let rel = en.nextObject() as? String {
                        let full = (rootPath as NSString).appendingPathComponent(rel)
                        var d: ObjCBool = false
                        if FileManager.default.fileExists(atPath: full, isDirectory: &d), !d.boolValue {
                            acc.append(rel.replacingOccurrences(of: "\\", with: "/"))
                        }
                    }
                }
                return acc.sorted()
            }
            readBytes = { rel in
                let cleanRel = rel.replacingOccurrences(of: "\\", with: "/")
                guard !cleanRel.contains(".."), !cleanRel.contains("\0") else {
                    throw NSError(domain: "ZCodeVaultManager", code: 403, userInfo: [NSLocalizedDescriptionKey: "Unsafe archive path: \(rel)"])
                }
                return try Data(contentsOf: url.appendingPathComponent(cleanRel))
            }
        } else {
            let zip = try VaultZipArchive.Reader(fileURL: url)
            let strippedMap = zip.strippedTopFolderMap()
            listFiles = { strippedMap.keys.sorted() }
            readBytes = { rel in
                guard let raw = strippedMap[rel] else {
                    throw NSError(domain: "ZCodeVaultManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "Missing '\(rel)' in \(url.lastPathComponent)"])
                }
                return try zip.extractRawEntry(raw)
            }
        }

        // Verify `manifest.json` (`format == "zcode-export"`, `formatVersion == 1`, SHA-256 of all listed files)
        let manifestData = try readBytes("manifest.json")
        guard let manifest = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any],
              (manifest["format"] as? String) == "zcode-export" else {
            throw NSError(domain: "ZCodeVaultManager", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "\(url.lastPathComponent) is not a valid ZCode export or .zcodetransfer archive."
            ])
        }
        let warnings: [String] = (manifest["warnings"] as? [String]) ?? []
        if let filesDict = manifest["files"] as? [String: [String: Any]] {
            for (relPath, spec) in filesDict {
                if relPath.contains("..") || relPath.contains("\\") || relPath.contains("\0") {
                    throw NSError(domain: "ZCodeVaultManager", code: 403, userInfo: [NSLocalizedDescriptionKey: "Unsafe path in manifest: \(relPath)"])
                }
                let bytes = try readBytes(relPath)
                let actualSha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                if let expectedSha = spec["sha256"] as? String, expectedSha != actualSha {
                    throw NSError(domain: "ZCodeVaultManager", code: 422, userInfo: [
                        NSLocalizedDescriptionKey: "Integrity check failed for '\(relPath)' — SHA-256 mismatch."
                    ])
                }
            }
        }

        // Parse `projects.json`
        let projectsObj = ((try? JSONSerialization.jsonObject(with: try readBytes("projects.json"))) as? [String: Any]) ?? [:]
        let rawProjects = (projectsObj["projects"] as? [[String: Any]]) ?? []
        let rawRoots = (projectsObj["project_roots"] as? [[String: Any]]) ?? []
        let rootsMeta = (projectsObj["roots"] as? [String: [String: Any]]) ?? [:]
        let groupsObj = (projectsObj["groups"] as? [String: Any]) ?? [:]
        let groupsJSON = SafeJSON.stringifyFragment(groupsObj) ?? "{}"

        // Map task_id -> group title
        var groupTitleById: [String: String] = [:]
        for g in (groupsObj["task_groups"] as? [[String: Any]]) ?? [] {
            if let gid = g["group_id"] as? String, let title = g["title"] as? String {
                groupTitleById[gid] = title
            }
        }
        var taskGroupByTaskId: [String: (String, String)] = [:]
        for m in (groupsObj["task_group_members"] as? [[String: Any]]) ?? [] {
            if let tid = m["task_id"] as? String, let gid = m["group_id"] as? String {
                taskGroupByTaskId[tid] = (gid, groupTitleById[gid] ?? gid)
            }
        }

        var rootsByProject: [String: [(path: String, isPrimary: Bool, pos: Int)]] = [:]
        for r in rawRoots {
            guard let pid = r["project_id"] as? String, let rPath = r["root_path"] as? String else { continue }
            let prim = ((r["is_primary"] as? NSNumber)?.intValue ?? 0) != 0
            let pos = (r["position"] as? NSNumber)?.intValue ?? 0
            rootsByProject[pid, default: []].append((rPath, prim, pos))
        }

        var projectNameById: [String: String] = [:]
        var importedProjectCount = 0
        for p in rawProjects {
            guard let pid = p["project_id"] as? String, !pid.isEmpty else { continue }
            let name = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? pid
            let pos = (p["position"] as? NSNumber)?.intValue ?? importedProjectCount
            let pinned = ((p["pinned"] as? NSNumber)?.intValue ?? 0) != 0
            let created = Self.msTimestamp(p["created_at"])
            let updated = Self.msTimestamp(p["updated_at"])
            let orderedRoots = (rootsByProject[pid] ?? []).sorted { ($0.isPrimary ? 0 : 1, $0.pos) < ($1.isPrimary ? 0 : 1, $1.pos) }
            let primaryPath = orderedRoots.first?.path ?? ""
            let gitRemote = orderedRoots.compactMap { rootsMeta[$0.path]?["gitRemote"] as? String }.first
            projectNameById[pid] = name
            vault.upsertZCodeProject(
                ZCodeProjectSummary(
                    projectId: pid, name: name, position: pos, isPinned: pinned,
                    primaryRootPath: primaryPath, rootPaths: orderedRoots.map(\.path),
                    gitRemote: gitRemote, taskCount: 0,
                    createdAtMs: created, updatedAtMs: updated
                ),
                groupsJSON: groupsJSON
            )
            importedProjectCount += 1
        }

        // Index all bundled attachment files (`attachments/<task_id>/...` and `snapshots/<hash>/<task_id>.json`)
        let allArchiveFiles = listFiles()
        var bundledAttachmentsByTask: [String: [String]] = [:]
        for rel in allArchiveFiles where rel.hasPrefix("attachments/") && !isExcludedSecretPath(rel) {
            let parts = rel.split(separator: "/", maxSplits: 2)
            if parts.count == 3 {
                bundledAttachmentsByTask[String(parts[1]), default: []].append(rel)
            }
        }
        var snapshotFilesByTask: [String: [String]] = [:]
        for rel in allArchiveFiles where rel.hasPrefix("snapshots/") && rel.hasSuffix(".json") {
            let fileName = (rel as NSString).lastPathComponent
            let stem = fileName.replacingOccurrences(of: ".deleted.json", with: "").replacingOccurrences(of: ".json", with: "")
            snapshotFilesByTask[stem, default: []].append(rel)
        }

        // Parse `tasks.json`
        let tasksObj = ((try? JSONSerialization.jsonObject(with: try readBytes("tasks.json"))) as? [String: Any]) ?? [:]
        let rawTasks = (tasksObj["tasks"] as? [[String: Any]]) ?? []

        var importedTasks = 0
        var importedSubagents = 0
        var importedAttachments = 0
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        for t in rawTasks {
            guard let taskId = t["task_id"] as? String, isValidTaskID(taskId) else { continue }
            let vaultChatId = taskId.hasPrefix("zcode:") ? taskId : "zcode:\(taskId)"
            let rawTitle = ((t["title"] as? String) ?? (t["cli_title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "ZCode Task \(taskId)" : rawTitle
            let projId = (t["project_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let wsPath = (t["workspace_path"] as? String) ?? (t["root_path"] as? String)
            let createdMs = Self.msTimestamp(t["created_at"])
            let updatedMs = max(createdMs, Self.msTimestamp(t["updated_at"]))
            let bundledForTask = bundledAttachmentsByTask[taskId] ?? []
            if skipUnchangedTasks,
               vault.hasCurrentIndexedZCodeSession(
                chatId: vaultChatId,
                updatedAtMs: updatedMs > 0 ? updatedMs : nowMs,
                minAttachmentCount: bundledForTask.count
               ) {
                continue
            }
            let isPinned = ((t["pinned"] as? NSNumber)?.intValue ?? 0) != 0
            let mode = t["mode"] as? String
            let taskModel = t["model"] as? String
            let worktree = t["worktree_root"] as? String
            let folderLabel = projId.flatMap { projectNameById[$0] }.map { "ZCode · \($0)" } ?? "ZCode · Uncategorized"

            // Read `sessions/<taskId>.json` if transcripts were included
            let sessionTreeObj: [String: Any]? = {
                guard let sBytes = try? readBytes("sessions/\(taskId).json") else { return nil }
                return (try? JSONSerialization.jsonObject(with: sBytes)) as? [String: Any]
            }()

            let parsedSession = buildNodesFromZCodeSessionTree(
                vaultChatId: vaultChatId,
                chatTitle: title,
                taskId: taskId,
                fallbackCreatedMs: createdMs > 0 ? createdMs : nowMs,
                fallbackModel: taskModel ?? "ZCode Agent",
                sessionTree: sessionTreeObj,
                bundledAttachmentPaths: bundledAttachmentsByTask[taskId] ?? [],
                snapshotPaths: snapshotFilesByTask[taskId] ?? [],
                readArchiveBytes: readBytes,
                vault: vault
            )

            importedSubagents += parsedSession.subagentCount
            importedAttachments += parsedSession.savedAttachmentCount

            var extraMeta = parsedSession.metadata
            extraMeta.worktreeRoot = worktree ?? extraMeta.worktreeRoot
            extraMeta.zcodeMode = mode
            extraMeta.zcodeModel = taskModel
            if let grp = taskGroupByTaskId[taskId] {
                extraMeta.taskGroupId = grp.0
                extraMeta.taskGroupTitle = grp.1
            }

            _ = try vault.upsertSessionGraph(
                chatId: vaultChatId,
                accountEmail: "ZCode Local",
                title: title,
                createdAtMs: createdMs > 0 ? createdMs : nowMs,
                updatedAtMs: updatedMs > 0 ? updatedMs : nowMs,
                capturedAtMs: nowMs,
                activeLeafId: parsedSession.nodes.last?.nodeId,
                nodes: parsedSession.nodes,
                snapshotFolder: nil,
                onlineState: .offlineOnly,
                customChangeKind: .zcodeImported,
                customSummary: "Imported from ZCode (\(parsedSession.nodes.count) turns\(parsedSession.subagentCount > 0 ? ", \(parsedSession.subagentCount) subagent\(parsedSession.subagentCount == 1 ? "" : "s")" : ""))",
                sourceKind: .zcode,
                projectId: projId,
                workspacePath: wsPath,
                metadata: extraMeta,
                folderName: folderLabel
            )
            if isPinned {
                vault.updateSessionOrganization(chatId: vaultChatId, isPinned: true)
            }
            importedTasks += 1
        }

        return ZCodeImportResult(
            importedProjects: importedProjectCount,
            importedTasks: importedTasks,
            importedSubagents: importedSubagents,
            importedAttachments: importedAttachments,
            warnings: warnings
        )
    }

    // MARK: - Session Tree -> Vault MessageNode DAG + Attachments + Todos

    private struct ParsedSessionBundle {
        let nodes: [MessageNode]
        let metadata: SessionExtraMetadata
        let subagentCount: Int
        let savedAttachmentCount: Int
    }

    private static func buildNodesFromZCodeSessionTree(
        vaultChatId: String,
        chatTitle: String,
        taskId: String,
        fallbackCreatedMs: Int64,
        fallbackModel: String,
        sessionTree: [String: Any]?,
        bundledAttachmentPaths: [String],
        snapshotPaths: [String],
        readArchiveBytes: (String) throws -> Data,
        vault: VaultStore
    ) -> ParsedSessionBundle {
        var meta = SessionExtraMetadata()
        var nodes: [MessageNode] = []
        var totalSavedAtts = 0

        let sessions = (sessionTree?["session"] as? [[String: Any]]) ?? []
        let messages = (sessionTree?["message"] as? [[String: Any]]) ?? []
        let parts = (sessionTree?["part"] as? [[String: Any]]) ?? []
        let todos = (sessionTree?["todo"] as? [[String: Any]]) ?? []
        let inputs = (sessionTree?["session_input"] as? [[String: Any]]) ?? []

        let subagentSessions = sessions.filter { s in
            let sid = (s["id"] as? String) ?? ""
            let pid = (s["parent_id"] as? String) ?? ""
            return sid != taskId && !pid.isEmpty
        }
        meta.subagentCount = subagentSessions.count

        if let rootSess = sessions.first(where: { ($0["id"] as? String) == taskId }) ?? sessions.first {
            meta.summaryAdditions = (rootSess["summary_additions"] as? NSNumber)?.intValue
            meta.summaryDeletions = (rootSess["summary_deletions"] as? NSNumber)?.intValue
            meta.summaryFiles = (rootSess["summary_files"] as? NSNumber)?.intValue
            meta.summaryDiffs = rootSess["summary_diffs"] as? String
        }

        meta.todos = todos.enumerated().compactMap { (idx, row) -> ZCodeTodoItem? in
            guard let content = row["content"] as? String, !content.isEmpty else { return nil }
            let status = (row["status"] as? String) ?? "pending"
            let priority = (row["priority"] as? String) ?? "medium"
            let pos = (row["position"] as? NSNumber)?.intValue ?? idx
            return ZCodeTodoItem(content: content, status: status, priority: priority, position: pos)
        }.sorted { $0.position < $1.position }

        // Group parts by message_id in `(sequence, time_created, id)` order
        var partsByMessage: [String: [[String: Any]]] = [:]
        for p in parts {
            if let mid = p["message_id"] as? String {
                partsByMessage[mid, default: []].append(p)
            }
        }
        for mid in partsByMessage.keys {
            partsByMessage[mid]?.sort(by: sequenceSort)
        }

        // Group messages by session_id
        var messagesBySession: [String: [[String: Any]]] = [:]
        for m in messages {
            if let sid = m["session_id"] as? String {
                messagesBySession[sid, default: []].append(m)
            }
        }
        for sid in messagesBySession.keys {
            messagesBySession[sid]?.sort(by: sequenceSort)
        }

        // Convert root session messages
        let rootMsgs = messagesBySession[taskId] ?? (sessions.first.flatMap { s in (s["id"] as? String).flatMap { messagesBySession[$0] } } ?? [])
        var prevNodeId: String? = nil

        for (mIdx, mRow) in rootMsgs.enumerated() {
            let mid = (mRow["id"] as? String) ?? "msg-\(mIdx)"
            let ts = max(fallbackCreatedMs, msTimestamp(mRow["time_created"]))
            let mData = parseJSONDict(mRow["data"])
            let rawRole = ((mData["role"] as? String) ?? "assistant").uppercased()
            let role = rawRole.contains("USER") ? "USER" : "ASSISTANT"
            let modelBadge = (mData["model"] as? String) ?? (mData["provider"] as? String) ?? (role == "USER" ? "You" : fallbackModel)

            var proseSegments: [String] = []
            var syntheticReminderSegments: [String] = []
            var thinkingSegments: [String] = []
            var toolCalls: [ToolCallRecord] = []
            var inlineAttachments: [AttachmentRecord] = []

            if let directText = mData["content"] as? String, !directText.isEmpty {
                if role == "USER" && AgentHarnessFilter.isPureHarnessReminder(directText) {
                    syntheticReminderSegments.append(directText)
                } else {
                    proseSegments.append(role == "USER" ? AgentHarnessFilter.stripHarnessReminders(directText) : directText)
                }
            }

            for (pIdx, pRow) in (partsByMessage[mid] ?? []).enumerated() {
                let pData = parseJSONDict(pRow["data"])
                let pType = ((pData["type"] as? String) ?? "text").lowercased()
                let isSyntheticPart = ((pData["synthetic"] as? Bool) == true) || ((pData["ignored"] as? Bool) == true)
                if pType == "reasoning" || pType == "thinking" || pType == "thought" {
                    if let th = (pData["text"] as? String) ?? (pData["thinking"] as? String), !th.isEmpty {
                        thinkingSegments.append(th)
                    }
                } else if pType.contains("tool") {
                    let stateDict = pData["state"] as? [String: Any]
                    let tName = (pData["tool"] as? String)
                        ?? (pData["name"] as? String)
                        ?? (pData["toolName"] as? String)
                        ?? pType
                    let rawInput = pData["input"]
                        ?? pData["arguments"]
                        ?? pData["args"]
                        ?? stateDict?["input"]
                        ?? stateDict?["arguments"]
                    let rawOutput = pData["output"]
                        ?? pData["result"]
                        ?? pData["content"]
                        ?? stateDict?["output"]
                        ?? stateDict?["result"]
                        ?? stateDict?["error"]
                    let argsStr = SafeJSON.stringifyFragment(rawInput)
                    let resStr = SafeJSON.stringifyFragment(rawOutput)
                    toolCalls.append(ToolCallRecord(name: tName, argumentsJSON: argsStr, resultsJSON: resStr))
                } else if pType == "image" || pType == "file" || pType == "attachment" || pData["dataUrl"] != nil || pData["base64"] != nil {
                    if let att = materializeInlinePartAttachment(
                        pData: pData, chatId: vaultChatId, chatTitle: chatTitle,
                        nodeId: mid, role: role, ts: ts, idx: pIdx, vault: vault
                    ) {
                        inlineAttachments.append(att)
                        totalSavedAtts += 1
                    }
                } else {
                    if let txt = (pData["text"] as? String) ?? (pData["content"] as? String), !txt.isEmpty {
                        if role == "USER" && (isSyntheticPart || AgentHarnessFilter.isPureHarnessReminder(txt)) {
                            syntheticReminderSegments.append(txt)
                        } else if role == "USER" {
                            let stripped = AgentHarnessFilter.stripHarnessReminders(txt)
                            if !stripped.isEmpty {
                                proseSegments.append(stripped)
                            } else {
                                syntheticReminderSegments.append(txt)
                            }
                        } else {
                            proseSegments.append(txt)
                        }
                    }
                }
            }

            let effectiveRole: String
            let effectiveModel: String
            let joinedText: String
            let cleanProse = proseSegments.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if role == "USER" && cleanProse.isEmpty && !syntheticReminderSegments.isEmpty && inlineAttachments.isEmpty {
                effectiveRole = "SYSTEM"
                effectiveModel = "ZCode System Reminder"
                joinedText = syntheticReminderSegments.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                effectiveRole = role
                effectiveModel = role == "USER" ? "You" : "ZCode (\(modelBadge))"
                joinedText = cleanProse
            }
            let finalText = joinedText.isEmpty && !toolCalls.isEmpty
                ? "_(Executed \(toolCalls.count) tool step\(toolCalls.count == 1 ? "" : "s"): \(toolCalls.map(\.name).joined(separator: ", ")))_"
                : joinedText
            let thinkingText = thinkingSegments.joined(separator: "\n\n")
            let toolsSummary = toolCalls.map(\.name).joined(separator: ", ")

            let node = MessageNode(
                chatId: vaultChatId,
                nodeId: mid,
                parentId: prevNodeId,
                childrenIds: [],
                role: effectiveRole,
                timestampMs: ts + Int64(mIdx),
                text: finalText.isEmpty ? "(Empty turn)" : finalText,
                thinking: thinkingText,
                toolsSummary: toolsSummary,
                toolCalls: toolCalls,
                modelOrProvider: effectiveModel,
                origin: .zcodeImport,
                contentHash: VaultStore.sha256Hex("\(effectiveRole)|\(finalText)|\(thinkingText)|\(toolsSummary)"),
                attachments: inlineAttachments
            )
            if !nodes.isEmpty {
                nodes[nodes.count - 1].childrenIds = [mid]
            }
            nodes.append(node)
            prevNodeId = mid
        }

        // Append Subagent Threads as dedicated inspectable turns so zero subagent work is lost!
        for (subIdx, sub) in subagentSessions.enumerated() {
            guard let sid = sub["id"] as? String else { continue }
            let subTitle = (sub["title"] as? String) ?? sid
            let subMsgs = messagesBySession[sid] ?? []
            guard !subMsgs.isEmpty else { continue }
            var subLines: [String] = ["### Subagent Thread: \(subTitle) (`\(sid)`)"]
            for m in subMsgs {
                let mid = (m["id"] as? String) ?? ""
                let mData = parseJSONDict(m["data"])
                let r = ((mData["role"] as? String) ?? "assistant").uppercased()
                let pTexts = (partsByMessage[mid] ?? []).compactMap { pr -> String? in
                    let pd = parseJSONDict(pr["data"])
                    return (pd["text"] as? String) ?? (pd["content"] as? String)
                }
                let body = pTexts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    subLines.append("**\(r.contains("USER") ? "Prompt" : "Subagent"):**\n\(body)")
                }
            }
            let subNodeId = "subagent-\(sid)"
            let subText = subLines.joined(separator: "\n\n")
            let ts = max(fallbackCreatedMs, msTimestamp(sub["time_updated"])) + Int64(100 + subIdx)
            let subNode = MessageNode(
                chatId: vaultChatId, nodeId: subNodeId, parentId: prevNodeId, childrenIds: [],
                role: "ASSISTANT", timestampMs: ts, text: subText, thinking: "",
                toolsSummary: "subagent", toolCalls: [], modelOrProvider: "ZCode Subagent",
                origin: .zcodeImport, contentHash: VaultStore.sha256Hex(subText), attachments: []
            )
            if !nodes.isEmpty { nodes[nodes.count - 1].childrenIds = [subNodeId] }
            nodes.append(subNode)
            prevNodeId = subNodeId
        }

        // Fallback if task only had `session_input` or Claude snapshot JSON and 0 `message` rows
        if nodes.isEmpty {
            var recoveredText = ""
            if !inputs.isEmpty {
                let texts = inputs.compactMap { parseJSONDict($0["payload"])["text"] as? String }
                recoveredText = texts.joined(separator: "\n\n")
            }
            if recoveredText.isEmpty, let firstSnap = snapshotPaths.first,
               let snapBytes = try? readArchiveBytes(firstSnap),
               let snapStr = String(data: snapBytes.prefix(8_000), encoding: .utf8) {
                recoveredText = "Imported ZCode task snapshot (`\((firstSnap as NSString).lastPathComponent)`):\n```json\n\(snapStr)\n```"
            }
            if recoveredText.isEmpty {
                recoveredText = "Imported ZCode task **\(chatTitle)** (`\(taskId)`)."
            }
            let nId = "zcode-root-\(taskId)"
            nodes.append(MessageNode(
                chatId: vaultChatId, nodeId: nId, parentId: nil, childrenIds: [],
                role: "USER", timestampMs: fallbackCreatedMs, text: recoveredText,
                thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                origin: .zcodeImport, contentHash: VaultStore.sha256Hex(recoveredText), attachments: []
            ))
        }

        // Bind each bundled file (`attachments/<taskId>/...` + `snapshots/...`) to the exact turn or subagent
        // that referenced it (via `zcode-artifact://<sid>/<name>`, filename mentions, or subagent `<sid>`),
        // falling back to `nodes[0]` with `role = "ATTACHMENT"` for unreferenced task-level files so every
        // attachment stays discoverable under All, My Words + Files, and Files & OCR.
        var nodeIndexByFilename: [String: Int] = [:]
        for (nIdx, node) in nodes.enumerated() {
            let haystack = (node.text + "\n" + node.toolCalls.compactMap(\.argumentsJSON).joined(separator: "\n") + "\n" + node.toolCalls.compactMap(\.resultsJSON).joined(separator: "\n")).lowercased()
            for rel in (bundledAttachmentPaths + snapshotPaths) {
                let fname = (rel as NSString).lastPathComponent.lowercased()
                guard !fname.isEmpty, nodeIndexByFilename[fname] == nil else { continue }
                if haystack.contains(fname) {
                    nodeIndexByFilename[fname] = nIdx
                }
            }
        }

        for (idx, rel) in (bundledAttachmentPaths + snapshotPaths).enumerated() {
            guard !isExcludedSecretPath(rel), let bytes = try? readArchiveBytes(rel), !bytes.isEmpty else { continue }
            let rawFileName = (rel as NSString).lastPathComponent
            let lowerName = rawFileName.lowercased()
            let ownerIdx = nodeIndexByFilename[lowerName] ?? 0
            let ownerNode = nodes[ownerIdx]

            if let saved = try? vault.storeManagedAttachmentData(bytes, preferredName: rawFileName, subfolder: "zcode") {
                let cat = AttachmentCategory.classify(name: rawFileName, kind: "file", mimeType: nil)
                let extracted = AttachmentTextExtractor.extractText(
                    from: saved.absURL,
                    category: cat,
                    maxChars: 32_000,
                    highAccuracyOCR: true
                )
                let rec = AttachmentRecord(
                    id: "\(vaultChatId)|\(ownerNode.nodeId)|zcode-\(idx)|\(rawFileName)",
                    chatId: vaultChatId, chatTitle: chatTitle, messageNodeId: ownerNode.nodeId,
                    role: ownerIdx == 0 && nodeIndexByFilename[lowerName] == nil ? "ATTACHMENT" : ownerNode.role,
                    timestampMs: ownerNode.timestampMs,
                    zFileId: "zcode-\(saved.sha256.prefix(16))", sourceURL: nil,
                    name: rawFileName,
                    kind: cat == .image ? "image" : (cat == .audio ? "audio" : "file"),
                    mimeType: nil, declaredSize: saved.size, actualSize: saved.size,
                    sha256: saved.sha256, localRelativePath: saved.relPath,
                    absoluteOverridePath: saved.absURL.path,
                    onlineState: .localOnly, offlineState: .verifiedOnMac,
                    extractedText: extracted, lastError: nil
                )
                nodes[ownerIdx].attachments.append(rec)
                totalSavedAtts += 1
            }
        }

        return ParsedSessionBundle(
            nodes: nodes,
            metadata: meta,
            subagentCount: meta.subagentCount,
            savedAttachmentCount: totalSavedAtts
        )
    }

    private static func materializeInlinePartAttachment(
        pData: [String: Any],
        chatId: String,
        chatTitle: String,
        nodeId: String,
        role: String,
        ts: Int64,
        idx: Int,
        vault: VaultStore
    ) -> AttachmentRecord? {
        let fileName = (pData["name"] as? String) ?? (pData["filename"] as? String) ?? "zcode_part_\(idx).bin"
        guard !isExcludedSecretPath(fileName) else { return nil }
        let mime = (pData["mimeType"] as? String) ?? (pData["mediaType"] as? String)

        var rawData: Data? = nil
        if let b64 = (pData["base64"] as? String) ?? (pData["data"] as? String) {
            let stripped = b64.components(separatedBy: ";base64,").last ?? b64
            rawData = Data(base64Encoded: stripped, options: .ignoreUnknownCharacters)
        } else if let dataURL = pData["dataUrl"] as? String, let marker = dataURL.range(of: ";base64,") {
            let sub = String(dataURL[marker.upperBound...])
            rawData = Data(base64Encoded: sub, options: .ignoreUnknownCharacters)
        } else if let filePath = (pData["path"] as? String) ?? (pData["filePath"] as? String),
                  !isExcludedSecretPath(filePath),
                  FileManager.default.fileExists(atPath: filePath),
                  let sz = (try? FileManager.default.attributesOfItem(atPath: filePath)[.size] as? Int64),
                  sz > 0 && sz <= 40 * 1024 * 1024 {
            rawData = try? Data(contentsOf: URL(fileURLWithPath: filePath), options: .mappedIfSafe)
        }

        guard let bytes = rawData, !bytes.isEmpty,
              let saved = try? vault.storeManagedAttachmentData(bytes, preferredName: fileName, subfolder: "zcode") else {
            return nil
        }
        let cat = AttachmentCategory.classify(name: fileName, kind: "file", mimeType: mime)
        let extracted = AttachmentTextExtractor.extractText(
            from: saved.absURL,
            category: cat,
            maxChars: 32_000,
            highAccuracyOCR: true
        )
        return AttachmentRecord(
            id: "\(chatId)|\(nodeId)|inline-\(idx)|\(fileName)",
            chatId: chatId, chatTitle: chatTitle, messageNodeId: nodeId,
            role: role, timestampMs: ts,
            zFileId: "zcode-\(saved.sha256.prefix(16))", sourceURL: nil,
            name: fileName,
            kind: cat == .image ? "image" : (cat == .audio ? "audio" : "file"),
            mimeType: mime, declaredSize: saved.size, actualSize: saved.size,
            sha256: saved.sha256, localRelativePath: saved.relPath,
            absoluteOverridePath: saved.absURL.path,
            onlineState: .localOnly, offlineState: .verifiedOnMac,
            extractedText: extracted, lastError: nil
        )
    }

    // MARK: - 3. Export Live `~/.zcode` OR Vault ZCode Projects to `.zcodetransfer` / Folder

    static func exportLiveStore(
        dataRoot: URL = defaultDataRootURL(),
        to destination: URL,
        bundleAttachments: Bool = true,
        includeOrphanSessions: Bool = true,
        snapshotWorkspaceDocsUnder25MB: Bool = true
    ) throws -> ZCodeExportResult {
        let asSingleTransfer = destination.pathExtension.lowercased() == transferExtension
        if asSingleTransfer {
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-pack-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            let innerDir = staging.appendingPathComponent("export", isDirectory: true)
            let res = try exportLiveStoreToDirectory(
                dataRoot: dataRoot, outDir: innerDir,
                bundleAttachments: bundleAttachments,
                includeOrphanSessions: includeOrphanSessions,
                snapshotWorkspaceDocsUnder25MB: snapshotWorkspaceDocsUnder25MB
            )
            try packDirectoryIntoTransferFile(directory: innerDir, destination: destination)
            return ZCodeExportResult(
                outputURL: destination,
                projectCount: res.projectCount,
                taskCount: res.taskCount,
                bundledAttachmentCount: res.bundledAttachmentCount,
                warnings: res.warnings
            )
        } else {
            return try exportLiveStoreToDirectory(
                dataRoot: dataRoot, outDir: destination,
                bundleAttachments: bundleAttachments,
                includeOrphanSessions: includeOrphanSessions,
                snapshotWorkspaceDocsUnder25MB: snapshotWorkspaceDocsUnder25MB
            )
        }
    }

    /// Exports ZCode projects, tasks, transcripts, and attachments directly from `VaultStore` into a
    /// genuine `zcode-export` v1 `.zcodetransfer` archive or directory (works even without `~/.zcode` installed!).
    static func exportVaultZCodeProjects(
        from vault: VaultStore,
        onlyProjectId: String? = nil,
        to destination: URL,
        bundleAttachments: Bool = true
    ) throws -> ZCodeExportResult {
        let asSingleTransfer = destination.pathExtension.lowercased() == transferExtension
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-vault-export-\(UUID().uuidString)", isDirectory: true)
        defer { if asSingleTransfer { try? FileManager.default.removeItem(at: staging) } }
        let outDir = asSingleTransfer ? staging.appendingPathComponent("export", isDirectory: true) : destination
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var manifestFiles: [String: [String: Any]] = [:]
        func writeTracked(_ relPath: String, _ bytes: Data) throws {
            let target = outDir.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            manifestFiles[relPath] = ["sha256": sha, "bytes": bytes.count]
        }

        let allProjects = vault.fetchZCodeProjects().filter { onlyProjectId == nil || $0.projectId == onlyProjectId }
        let zcodeSessions = vault.fetchAllSessions().filter { s in
            s.sourceKind == .zcode && (onlyProjectId == nil || s.projectId == onlyProjectId)
        }

        var projectsArr: [[String: Any]] = []
        var rootsArr: [[String: Any]] = []
        var rootsInfo: [String: Any] = [:]
        for p in allProjects {
            projectsArr.append([
                "project_id": p.projectId,
                "host_id": "local",
                "name": p.name,
                "name_overridden": 1,
                "position": p.position,
                "pinned": p.isPinned ? 1 : 0,
                "deleted": 0,
                "created_at": p.createdAtMs,
                "updated_at": p.updatedAtMs
            ])
            for (idx, rPath) in p.rootPaths.enumerated() {
                rootsArr.append([
                    "project_id": p.projectId,
                    "root_path": rPath,
                    "position": idx,
                    "is_primary": idx == 0 ? 1 : 0
                ])
                rootsInfo[rPath] = [
                    "exists": FileManager.default.fileExists(atPath: rPath),
                    "gitRemote": (p.gitRemote as Any?) ?? NSNull()
                ]
            }
        }

        var tasksArr: [[String: Any]] = []
        var bundledAtts = 0
        for s in zcodeSessions {
            let rawTaskId = s.id.hasPrefix("zcode:") ? String(s.id.dropFirst("zcode:".count)) : s.id
            let safeTaskId = isValidTaskID(rawTaskId) ? rawTaskId : "sess_\(VaultStore.sha256Hex(s.id).prefix(16))"
            let ws = s.workspacePath ?? allProjects.first(where: { $0.projectId == s.projectId })?.primaryRootPath ?? "/workspace"

            tasksArr.append([
                "workspace_key": ws,
                "workspace_path": ws,
                "task_id": safeTaskId,
                "title": s.title,
                "mode": s.metadata.zcodeMode ?? "build",
                "model": (s.metadata.zcodeModel as Any?) ?? NSNull(),
                "created_at": s.createdAtMs,
                "updated_at": s.updatedAtMs,
                "pinned": s.isPinned ? 1 : 0,
                "archived": 0,
                "deleted": 0,
                "host_id": "local",
                "root_path": ws,
                "project_id": (s.projectId as Any?) ?? NSNull(),
                "handoff_pending": 0,
                "meta_json": "{\"workspacePath\":\(SafeJSON.stringifyFragment(ws) ?? "\"\"")}"
            ])

            let thread = vault.fetchConversationThread(chatId: s.id)
            var msgRows: [[String: Any]] = []
            var partRows: [[String: Any]] = []
            for (idx, m) in thread.messages.enumerated() {
                let mid = m.nodeId
                let roleLower = m.isUser ? "user" : "assistant"
                msgRows.append([
                    "id": mid,
                    "session_id": safeTaskId,
                    "time_created": m.timestampMs,
                    "time_updated": m.timestampMs,
                    "sequence": idx,
                    "data": SafeJSON.stringifyFragment(["role": roleLower, "id": mid]) ?? "{}"
                ])
                partRows.append([
                    "id": "\(mid)-p0",
                    "message_id": mid,
                    "session_id": safeTaskId,
                    "time_created": m.timestampMs,
                    "time_updated": m.timestampMs,
                    "sequence": 0,
                    "data": SafeJSON.stringifyFragment(["type": "text", "text": m.text]) ?? "{}"
                ])
            }
            let todoRows: [[String: Any]] = s.metadata.todos.map { td in
                [
                    "session_id": safeTaskId,
                    "content": td.content,
                    "status": td.status,
                    "priority": td.priority,
                    "position": td.position,
                    "time_created": s.createdAtMs,
                    "time_updated": s.updatedAtMs
                ]
            }
            let sessPayload: [String: Any] = [
                "taskId": safeTaskId,
                "session": [[
                    "id": safeTaskId,
                    "project_id": s.projectId ?? "default",
                    "slug": safeTaskId,
                    "directory": ws,
                    "path": ws,
                    "title": s.title,
                    "version": "2026.12",
                    "summary_additions": (s.metadata.summaryAdditions as Any?) ?? NSNull(),
                    "summary_deletions": (s.metadata.summaryDeletions as Any?) ?? NSNull(),
                    "summary_files": (s.metadata.summaryFiles as Any?) ?? NSNull(),
                    "summary_diffs": (s.metadata.summaryDiffs as Any?) ?? NSNull(),
                    "time_created": s.createdAtMs,
                    "time_updated": s.updatedAtMs,
                    "task_type": "interactive",
                    "title_source": "custom"
                ]],
                "message": msgRows,
                "part": partRows,
                "todo": todoRows,
                "session_entry": [],
                "session_input": [],
                "leftBehind": [:]
            ]
            try writeTracked("sessions/\(safeTaskId).json", try SafeJSON.encode(sessPayload))

            if bundleAttachments {
                for att in vault.fetchAttachments(chatId: s.id) {
                    if let fileURL = att.resolvedFileURL(backupRoot: vault.backupRootURL, snapshotFolder: s.latestSnapshotFolder),
                       !isExcludedSecretPath(fileURL.path),
                       let bytes = try? Data(contentsOf: fileURL, options: .mappedIfSafe) {
                        let cleanName = att.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
                        try writeTracked("attachments/\(safeTaskId)/\(cleanName)", bytes)
                        bundledAtts += 1
                    }
                }
            }
        }

        let projectsPayload: [String: Any] = [
            "projects": projectsArr,
            "project_roots": rootsArr,
            "roots": rootsInfo,
            "groups": ["task_groups": []]
        ]
        try writeTracked("projects.json", try SafeJSON.encode(projectsPayload, options: [.prettyPrinted, .sortedKeys]))
        try writeTracked("tasks.json", try SafeJSON.encode(["tasks": tasksArr], options: [.prettyPrinted, .sortedKeys]))

        let manifest: [String: Any] = [
            "format": "zcode-export",
            "formatVersion": 1,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "platform": "darwin",
            "options": ["transcripts": true, "automations": false, "attachments": bundleAttachments],
            "counts": [
                "projects": projectsArr.count,
                "roots": rootsArr.count,
                "tasks": tasksArr.count,
                "sessions": tasksArr.count,
                "attachments": bundledAtts
            ],
            "warnings": [],
            "files": manifestFiles
        ]
        let manifestBytes = try SafeJSON.encode(manifest, options: [.prettyPrinted, .sortedKeys])
        try manifestBytes.write(to: outDir.appendingPathComponent("manifest.json"), options: .atomic)

        if asSingleTransfer {
            try packDirectoryIntoTransferFile(directory: outDir, destination: destination)
        }
        return ZCodeExportResult(
            outputURL: destination,
            projectCount: projectsArr.count,
            taskCount: tasksArr.count,
            bundledAttachmentCount: bundledAtts,
            warnings: []
        )
    }

    private static func exportLiveStoreToDirectory(
        dataRoot: URL,
        outDir: URL,
        bundleAttachments: Bool,
        includeOrphanSessions: Bool,
        snapshotWorkspaceDocsUnder25MB: Bool
    ) throws -> ZCodeExportResult {
        let fm = FileManager.default
        let indexPath = dataRoot.appendingPathComponent("v2/tasks-index.sqlite").path
        let cliPath = dataRoot.appendingPathComponent("cli/db/db.sqlite").path
        guard fm.fileExists(atPath: indexPath), fm.fileExists(atPath: cliPath) else {
            throw NSError(domain: "ZCodeVaultManager", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "ZCode databases not found under \(dataRoot.path)."
            ])
        }

        let snapStage = fm.temporaryDirectory.appendingPathComponent("zcode-snap-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: snapStage) }
        let idxSnap = snapStage.appendingPathComponent("tasks-index.sqlite").path
        let cliSnap = snapStage.appendingPathComponent("db.sqlite").path
        try ZCodeReadOnlyDatabase.snapshot(from: indexPath, to: idxSnap)
        try ZCodeReadOnlyDatabase.snapshot(from: cliPath, to: cliSnap)

        let idx = try ZCodeReadOnlyDatabase(path: idxSnap)
        let cli = try ZCodeReadOnlyDatabase(path: cliSnap)
        defer { idx.close(); cli.close() }

        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        var manifestFiles: [String: [String: Any]] = [:]
        let warnings: [String] = []
        func writeTracked(_ relPath: String, _ bytes: Data) throws {
            let target = outDir.appendingPathComponent(relPath)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            manifestFiles[relPath] = ["sha256": sha, "bytes": bytes.count]
        }

        let projects = idx.tableExists("projects")
            ? (try idx.query("SELECT * FROM projects WHERE COALESCE(host_id, 'local') = 'local' AND deleted = 0 ORDER BY position, created_at, project_id;"))
            : []
        let validProjIds = Set(projects.compactMap { $0["project_id"] as? String })
        let allRoots = idx.tableExists("project_roots")
            ? (try idx.query("SELECT * FROM project_roots ORDER BY project_id, position;")).filter { validProjIds.contains(($0["project_id"] as? String) ?? "") }
            : []

        var rootsInfo: [String: Any] = [:]
        for rPath in Set(allRoots.compactMap { $0["root_path"] as? String }) {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: rPath, isDirectory: &isDir) && isDir.boolValue
            let remote = exists ? readGitOriginURL(at: rPath) : nil
            rootsInfo[rPath] = ["exists": exists, "gitRemote": (remote as Any?) ?? NSNull()]
        }

        let purgedIds: Set<String> = idx.tableExists("task_purge")
            ? Set((try idx.query("SELECT task_id FROM task_purge;")).compactMap { $0["task_id"] as? String })
            : []
        let cliPurgedIds: Set<String> = cli.tableExists("session_purge")
            ? Set((try cli.query("SELECT session_id FROM session_purge;")).compactMap { $0["session_id"] as? String })
            : []

        var tasks = idx.tableExists("tasks")
            ? (try idx.query("""
                SELECT * FROM tasks
                WHERE deleted = 0
                  AND COALESCE(host_id, '') IN ('', 'local')
                  AND COALESCE(cli_deleted, 0) = 0
                  AND COALESCE(workspace_identity, '') NOT LIKE 'remote:%'
                ORDER BY created_at, task_id;
                """)).filter { row in
                    guard let tid = row["task_id"] as? String, isValidTaskID(tid) else { return false }
                    return !purgedIds.contains(tid) && !cliPurgedIds.contains(tid)
                }
            : []

        let knownTaskIds = Set(tasks.compactMap { $0["task_id"] as? String })

        // Optionally adopt orphan CLI sessions (root sessions with no `tasks` row)
        if includeOrphanSessions && cli.tableExists("session") {
            let orphans = try cli.query("""
                SELECT * FROM session
                WHERE (parent_id IS NULL OR parent_id = '')
                  AND time_deleted IS NULL;
                """)
            for o in orphans {
                guard let sid = o["id"] as? String, isValidTaskID(sid), !knownTaskIds.contains(sid), !cliPurgedIds.contains(sid) else { continue }
                let dir = (o["directory"] as? String) ?? dataRoot.path
                tasks.append([
                    "workspace_key": dir,
                    "workspace_path": dir,
                    "task_id": sid,
                    "title": (o["title"] as? String) ?? sid,
                    "mode": "cli",
                    "created_at": o["time_created"] ?? Int64(0),
                    "updated_at": o["time_updated"] ?? Int64(0),
                    "pinned": 0,
                    "archived": 0,
                    "deleted": 0,
                    "host_id": "local",
                    "root_path": dir,
                    "project_id": NSNull(),
                    "handoff_pending": 0,
                    "meta_json": "{}"
                ])
            }
        }

        // Normalize detached projects & transient `running` status per `import-zcode/SPEC.md`
        for i in tasks.indices {
            if let pid = tasks[i]["project_id"] as? String, !validProjIds.contains(pid) {
                tasks[i]["project_id"] = NSNull()
            }
            if (tasks[i]["task_status"] as? String) == "running" {
                tasks[i]["task_status"] = NSNull()
            }
        }

        var groupsObj: [String: Any] = [
            "task_groups": idx.tableExists("task_groups") ? (try idx.query("SELECT * FROM task_groups ORDER BY created_at, group_id;")) : [],
            "task_group_members": idx.tableExists("task_group_members") ? (try idx.query("SELECT * FROM task_group_members;")) : []
        ]
        if idx.tableExists("task_group_view_node_orders") {
            groupsObj["task_group_view_node_orders"] = try idx.query("SELECT * FROM task_group_view_node_orders;")
        }

        // Export recursive session trees + collect attachments from all 5 ZCode locations!
        var bundledAttachmentCount = 0
        let sessionsV2Dir = dataRoot.appendingPathComponent("v2/sessions", isDirectory: true)

        for t in tasks {
            guard let tid = t["task_id"] as? String else { continue }
            var allSessionIdsForTask: [String] = [tid]

            if cli.tableExists("session") {
                let treeSessions = try cli.query("""
                    WITH RECURSIVE tree(id) AS (
                        SELECT id FROM session WHERE id = ?
                        UNION
                        SELECT session.id FROM session JOIN tree ON session.parent_id = tree.id
                    )
                    SELECT session.* FROM session JOIN tree ON tree.id = session.id;
                    """, binds: [tid])

                if !treeSessions.isEmpty {
                    allSessionIdsForTask = treeSessions.compactMap { $0["id"] as? String }
                    let placeholders = allSessionIdsForTask.map { _ in "?" }.joined(separator: ", ")
                    let msgs = cli.tableExists("message")
                        ? (try cli.query("SELECT * FROM message WHERE session_id IN (\(placeholders));", binds: allSessionIdsForTask))
                        : []
                    let prts = cli.tableExists("part")
                        ? (try cli.query("SELECT * FROM part WHERE session_id IN (\(placeholders));", binds: allSessionIdsForTask))
                        : []
                    let tds = cli.tableExists("todo")
                        ? (try cli.query("SELECT * FROM todo WHERE session_id IN (\(placeholders));", binds: allSessionIdsForTask))
                        : []
                    let entries = cli.tableExists("session_entry")
                        ? (try cli.query("SELECT * FROM session_entry WHERE session_id IN (\(placeholders));", binds: allSessionIdsForTask))
                        : []
                    let inputs = cli.tableExists("session_input")
                        ? (try cli.query("SELECT * FROM session_input WHERE session_id IN (\(placeholders));", binds: allSessionIdsForTask))
                        : []

                    let sessFileObj: [String: Any] = [
                        "taskId": tid,
                        "session": treeSessions,
                        "message": msgs,
                        "part": prts,
                        "todo": tds,
                        "session_entry": entries,
                        "session_input": inputs,
                        "leftBehind": [:]
                    ]
                    try writeTracked("sessions/\(tid).json", try SafeJSON.encode(sessFileObj))
                }
            }

            // Claude Code imported snapshots in `v2/sessions/<hash>/<tid>[.deleted].json`
            let wsPath = (t["workspace_path"] as? String) ?? ""
            let wsIdent = t["workspace_identity"] as? String
            let expectedHash = workspaceHash(wsPath, wsIdent)
            var candidateHashes = [expectedHash]
            if let existingHashes = try? fm.contentsOfDirectory(atPath: sessionsV2Dir.path) {
                for h in existingHashes where h != expectedHash { candidateHashes.append(h) }
            }
            for h in candidateHashes {
                var matchedHere = false
                for name in ["\(tid).json", "\(tid).deleted.json"] {
                    let snapFile = sessionsV2Dir.appendingPathComponent(h).appendingPathComponent(name)
                    if fm.fileExists(atPath: snapFile.path), let bytes = try? Data(contentsOf: snapFile) {
                        try writeTracked("snapshots/\(h)/\(name)", bytes)
                        matchedHere = true
                    }
                }
                if matchedHere { break }
            }

            // Collect per-session disk artifacts (`cli/{artifacts,exec,agents,sessions}/<sid>`) + referenced workspace docs!
            if bundleAttachments {
                var usedNames = Set<String>()
                func addBundledFile(_ fileURL: URL) throws {
                    guard !isExcludedSecretPath(fileURL.path),
                          let attr = try? fm.attributesOfItem(atPath: fileURL.path),
                          let sz = attr[.size] as? Int64,
                          sz > 0, sz <= 25 * 1024 * 1024,
                          let bytes = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return }
                    var base = fileURL.lastPathComponent.replacingOccurrences(of: "/", with: "_")
                    if !usedNames.insert(base.lowercased()).inserted {
                        base = "\(usedNames.count)_\(base)"
                    }
                    try writeTracked("attachments/\(tid)/\(base)", bytes)
                    bundledAttachmentCount += 1
                }

                for sid in allSessionIdsForTask {
                    for bucket in ["cli/artifacts", "cli/exec", "cli/agents", "cli/sessions"] {
                        let bucketDir = dataRoot.appendingPathComponent(bucket, isDirectory: true).appendingPathComponent(sid, isDirectory: true)
                        if let en = fm.enumerator(at: bucketDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                            for case let fileURL as URL in en {
                                if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                                    try addBundledFile(fileURL)
                                }
                            }
                        }
                    }
                }

                // Optional non-code referenced docs/images/PDFs from `meta_json.changeSummary.files`
                if snapshotWorkspaceDocsUnder25MB,
                   let metaStr = t["meta_json"] as? String,
                   let metaDict = (try? JSONSerialization.jsonObject(with: Data(metaStr.utf8))) as? [String: Any],
                   let changeSummary = metaDict["changeSummary"] as? [String: Any],
                   let files = changeSummary["files"] as? [[String: Any]] {
                    let docImageExts: Set<String> = ["pdf", "png", "jpg", "jpeg", "webp", "gif", "svg", "md", "txt", "csv", "xlsx", "docx"]
                    for fObj in files.prefix(20) {
                        if let fPath = fObj["path"] as? String {
                            let url = URL(fileURLWithPath: fPath)
                            if docImageExts.contains(url.pathExtension.lowercased()), fm.fileExists(atPath: url.path) {
                                try addBundledFile(url)
                            }
                        }
                    }
                }
            }
        }

        try writeTracked(
            "projects.json",
            try SafeJSON.encode(["projects": projects, "project_roots": allRoots, "roots": rootsInfo, "groups": groupsObj], options: [.prettyPrinted, .sortedKeys])
        )
        try writeTracked(
            "tasks.json",
            try SafeJSON.encode(["tasks": tasks], options: [.prettyPrinted, .sortedKeys])
        )

        let manifest: [String: Any] = [
            "format": "zcode-export",
            "formatVersion": 1,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "platform": "darwin",
            "dataRoot": dataRoot.path,
            "options": ["transcripts": true, "automations": false, "attachments": bundleAttachments],
            "counts": [
                "projects": projects.count,
                "roots": allRoots.count,
                "tasks": tasks.count,
                "attachments": bundledAttachmentCount
            ],
            "warnings": warnings,
            "files": manifestFiles
        ]
        try SafeJSON.encode(manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: outDir.appendingPathComponent("manifest.json"), options: .atomic)

        return ZCodeExportResult(
            outputURL: outDir,
            projectCount: projects.count,
            taskCount: tasks.count,
            bundledAttachmentCount: bundledAttachmentCount,
            warnings: warnings
        )
    }

    private static func packDirectoryIntoTransferFile(directory: URL, destination: URL) throws {
        let rootPath = directory.standardizedFileURL.path
        let topFolder = destination.deletingPathExtension().lastPathComponent
        var relPaths: [String] = []
        if let en = FileManager.default.enumerator(atPath: rootPath) {
            while let rel = en.nextObject() as? String {
                let full = (rootPath as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                    relPaths.append(rel.replacingOccurrences(of: "\\", with: "/"))
                }
            }
        }
        relPaths.sort()
        var writer = VaultZipArchive.Writer()
        for rel in relPaths {
            let fileURL = directory.appendingPathComponent(rel)
            let bytes = try Data(contentsOf: fileURL)
            let mod = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date) ?? Date()
            writer.add(entryPath: "\(topFolder)/\(rel)", data: bytes, modifiedAt: mod)
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writer.finish().write(to: destination, options: .atomic)
    }

    private static func readGitOriginURL(at repoPath: String) -> String? {
        let cfgPath = (repoPath as NSString).appendingPathComponent(".git/config")
        guard let text = try? String(contentsOfFile: cfgPath, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inOrigin = (line.lowercased() == "[remote \"origin\"]")
            } else if inOrigin, line.lowercased().hasPrefix("url") {
                if let eq = line.firstIndex(of: "=") {
                    let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { return val }
                }
            }
        }
        return nil
    }

    private static func parseJSONDict(_ raw: Any?) -> [String: Any] {
        if let d = raw as? [String: Any] { return d }
        if let s = raw as? String, let data = s.data(using: .utf8),
           let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return d
        }
        return [:]
    }

    private static func msTimestamp(_ raw: Any?) -> Int64 {
        guard let num = raw as? NSNumber else { return 0 }
        let v = num.int64Value
        if v <= 0 { return 0 }
        // ZCode timestamps in `tasks` and `session` are Unix ms, but handle seconds gracefully
        return v < 10_000_000_000 ? v * 1000 : v
    }

    private static func sequenceSort(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        let sa = (a["sequence"] as? NSNumber)?.int64Value ?? Int64.max
        let sb = (b["sequence"] as? NSNumber)?.int64Value ?? Int64.max
        if sa != sb { return sa < sb }
        let ta = msTimestamp(a["time_created"])
        let tb = msTimestamp(b["time_created"])
        if ta != tb { return ta < tb }
        let ia = (a["id"] as? String) ?? ""
        let ib = (b["id"] as? String) ?? ""
        return ia < ib
    }
}

// MARK: - Native SwiftUI ZCode Import & Export Sheet

struct ZCodeHubSheet: View {
    @Bindable var state: WorkspaceAppState
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedTab: Int = 0
    @ViewState private var customDataRootPath: String = ZCodeVaultManager.defaultDataRootURL().path
    @ViewState private var storeSummary: ZCodeStoreSummary? = nil
    @ViewState private var includeOrphanSessions: Bool = true
    @ViewState private var snapshotWorkspaceDocs: Bool = true
    @ViewState private var bundleExportAttachments: Bool = true
    @ViewState private var exportSourceMode: Int = 0 // 0 = Vault ZCode Projects, 1 = Live ~/.zcode
    @ViewState private var selectedExportProjectId: String = "__all__"
    @ViewState private var isWorking: Bool = false
    @ViewState private var statusBanner: String? = nil
    @ViewState private var errorBanner: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("ZCode Projects, Tasks & Attachments", systemImage: "hammer.circle.fill")
                    .font(.title3.bold())
                Spacer()
                Picker("Mode", selection: $selectedTab) {
                    Text("Import into Vault").tag(0)
                    Text("Export (.zcodetransfer / Folder)").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 290)
            }

            Text("Bring in ZCode projects, task conversations, subagent threads, To-Do checklists, and attached artifacts — or pack them into a single `.zcodetransfer` file to move between computers.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if selectedTab == 0 {
                importPane
            } else {
                exportPane
            }

            if let ok = statusBanner {
                Label(ok, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = errorBanner {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear {
            refreshStoreInspection()
        }
    }

    private var importPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Option 1 — 1-Click Import from ZCode on This Mac (Safe While ZCode Is Open)") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("ZCode data folder (~/.zcode)", text: $customDataRootPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.showsHiddenFiles = true
                            if panel.runModal() == .OK, let url = panel.url {
                                customDataRootPath = url.path
                                refreshStoreInspection()
                            }
                        }
                        .controlSize(.small)
                        Button("Re-Check") { refreshStoreInspection() }
                            .controlSize(.small)
                    }

                    if let summary = storeSummary {
                        if summary.exists {
                            HStack(spacing: 12) {
                                Label("\(summary.projectCount) projects", systemImage: "folder.fill")
                                Label("\(summary.taskCount) tasks", systemImage: "checklist")
                                Label("\(summary.sessionCount) sessions", systemImage: "bubble.left.and.bubble.right")
                                Label("\(summary.artifactFileCount) artifact files", systemImage: "paperclip")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)

                            if summary.zcodeAppearsRunning {
                                Label("ZCode is currently open — online SQLite snapshot mode will read safely without locking ZCode.", systemImage: "checkmark.shield")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }
                        } else {
                            Text("No local `~/.zcode` database found at that path — you can import any `.zcodetransfer` file or export folder below.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("Also adopt standalone ZCode CLI sessions that have no sidebar task", isOn: $includeOrphanSessions)
                        .font(.caption)
                    Toggle("Copy referenced workspace docs, images & PDFs (≤ 25 MB) into Offline Vault", isOn: $snapshotWorkspaceDocs)
                        .font(.caption)
                    Toggle("Auto-index local ~/.zcode projects, tasks & attachments in Search & Clips", isOn: $state.autoIndexLocalZCode)
                        .font(.caption)

                    HStack {
                        Button {
                            runLiveImport()
                        } label: {
                            if isWorking {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Import from Local ZCode Now", systemImage: "square.and.arrow.down.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking || !(storeSummary?.exists ?? false))

                        Text("Strictly excludes credentials.json, provider_config.json, certs, and .env secrets.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(6)
            }

            GroupBox("Option 2 — Open `.zcodetransfer` File or Export Folder (From Another Computer)") {
                HStack(spacing: 10) {
                    Button {
                        pickTransferFileOrFolder(chooseDirectory: false)
                    } label: {
                        Label("Import `.zcodetransfer` File…", systemImage: "doc.zipper")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isWorking)

                    Button {
                        pickTransferFileOrFolder(chooseDirectory: true)
                    } label: {
                        Label("Import Export Folder…", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isWorking)

                    Spacer()
                }
                .padding(6)
            }
        }
    }

    private var exportPane: some View {
        let vaultProjects = state.vault.fetchZCodeProjects()
        let vaultZCodeChats = state.vault.fetchAllSessions().filter { $0.sourceKind == .zcode }

        return VStack(alignment: .leading, spacing: 12) {
            GroupBox("Export ZCode Projects, Tasks & Attached Files") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Source", selection: $exportSourceMode) {
                        Text("From Vault (\(vaultProjects.count) projects, \(vaultZCodeChats.count) tasks)").tag(0)
                        Text("Directly from Local `~/.zcode`").tag(1)
                    }
                    .pickerStyle(.radioGroup)

                    if exportSourceMode == 0 && !vaultProjects.isEmpty {
                        Picker("Project Scope", selection: $selectedExportProjectId) {
                            Text("All ZCode Projects in Vault").tag("__all__")
                            ForEach(vaultProjects) { p in
                                Text("\(p.name) (\(p.taskCount) tasks)").tag(p.projectId)
                            }
                        }
                    }

                    Toggle("Bundle attached artifacts, screenshots & PDFs inside the archive (SHA-256 verified)", isOn: $bundleExportAttachments)
                        .font(.caption)

                    HStack(spacing: 10) {
                        Button {
                            runExport(asSingleTransferFile: true)
                        } label: {
                            Label("Save `.zcodetransfer` File…", systemImage: "shippingbox.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking || (exportSourceMode == 0 && vaultZCodeChats.isEmpty) || (exportSourceMode == 1 && !(storeSummary?.exists ?? false)))

                        Button {
                            runExport(asSingleTransferFile: false)
                        } label: {
                            Label("Export to Folder…", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.bordered)
                        .disabled(isWorking || (exportSourceMode == 0 && vaultZCodeChats.isEmpty) || (exportSourceMode == 1 && !(storeSummary?.exists ?? false)))
                    }

                    Text("Produces a verified `zcode-export` v1 archive compatible with both ZCode Transfer and Z.ai Chat Vault on macOS, Windows, and Ubuntu.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }
        }
    }

    private func refreshStoreInspection() {
        let root = URL(fileURLWithPath: customDataRootPath)
        storeSummary = ZCodeVaultManager.inspectLocalStore(at: root)
        if !(storeSummary?.exists ?? false), state.vault.fetchAllSessions().contains(where: { $0.sourceKind == .zcode }) {
            exportSourceMode = 0
        } else if storeSummary?.exists == true && state.vault.fetchAllSessions().filter({ $0.sourceKind == .zcode }).isEmpty {
            exportSourceMode = 1
        }
    }

    private func runLiveImport() {
        isWorking = true
        statusBanner = nil
        errorBanner = nil
        let root = URL(fileURLWithPath: customDataRootPath)
        let includeOrphans = includeOrphanSessions
        let snapDocs = snapshotWorkspaceDocs
        let vault = state.vault
        Task.detached(priority: .userInitiated) {
            do {
                let res = try ZCodeVaultManager.importFromLiveStore(
                    dataRoot: root, into: vault,
                    includeOrphanSessions: includeOrphans,
                    snapshotWorkspaceDocsUnder25MB: snapDocs
                )
                await MainActor.run {
                    state.reloadVaultMetadata()
                    statusBanner = "Imported \(res.importedProjects) ZCode project(s), \(res.importedTasks) task(s), \(res.importedSubagents) subagent thread(s), and \(res.importedAttachments) attached file(s)."
                    state.syncStatusText = statusBanner ?? ""
                    isWorking = false
                }
            } catch {
                await MainActor.run {
                    errorBanner = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }

    private func pickTransferFileOrFolder(chooseDirectory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !chooseDirectory
        panel.canChooseDirectories = chooseDirectory
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isWorking = true
        statusBanner = nil
        errorBanner = nil
        let vault = state.vault
        Task.detached(priority: .userInitiated) {
            do {
                let res = try ZCodeVaultManager.importFromArchiveOrDirectory(at: url, into: vault)
                await MainActor.run {
                    state.reloadVaultMetadata()
                    statusBanner = "Imported \(res.importedProjects) project(s), \(res.importedTasks) task(s), and \(res.importedAttachments) attachment(s) from \(url.lastPathComponent)."
                    state.syncStatusText = statusBanner ?? ""
                    isWorking = false
                }
            } catch {
                await MainActor.run {
                    errorBanner = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }

    private func runExport(asSingleTransferFile: Bool) {
        let destURL: URL?
        if asSingleTransferFile {
            let save = NSSavePanel()
            save.nameFieldStringValue = ZCodeVaultManager.suggestedTransferFileName()
            destURL = save.runModal() == .OK ? save.url : nil
        } else {
            let open = NSOpenPanel()
            open.canChooseDirectories = true
            open.canChooseFiles = false
            open.canCreateDirectories = true
            open.prompt = "Export Here"
            destURL = open.runModal() == .OK ? open.url?.appendingPathComponent("zcode-export-\(Int(Date().timeIntervalSince1970))", isDirectory: true) : nil
        }
        guard let target = destURL else { return }

        isWorking = true
        statusBanner = nil
        errorBanner = nil
        let mode = exportSourceMode
        let projScope = selectedExportProjectId == "__all__" ? nil : selectedExportProjectId
        let bundle = bundleExportAttachments
        let root = URL(fileURLWithPath: customDataRootPath)
        let vault = state.vault

        Task.detached(priority: .userInitiated) {
            do {
                let res: ZCodeExportResult
                if mode == 1 {
                    res = try ZCodeVaultManager.exportLiveStore(dataRoot: root, to: target, bundleAttachments: bundle)
                } else {
                    res = try ZCodeVaultManager.exportVaultZCodeProjects(from: vault, onlyProjectId: projScope, to: target, bundleAttachments: bundle)
                }
                await MainActor.run {
                    statusBanner = "Saved \(res.projectCount) project(s), \(res.taskCount) task(s), and \(res.bundledAttachmentCount) file(s) to \(res.outputURL.lastPathComponent)."
                    NSWorkspace.shared.activateFileViewerSelecting([res.outputURL])
                    isWorking = false
                }
            } catch {
                await MainActor.run {
                    errorBanner = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }
}

// MARK: - ZCode Continuity Service (Continue Any Saved Clip or Selection in ZCode)

enum ZCodeContinuityService {
    struct HandoffOutcome: Sendable {
        let summaryMessage: String
        let stagingFolderURL: URL
        let transferArchiveURL: URL
        let launchedZCodeApp: Bool
        let usedCLI: Bool
        let cliReplyText: String?
    }

    static func installedZCodeAppURL() -> URL? {
        let standard = URL(fileURLWithPath: "/Applications/ZCode.app")
        if FileManager.default.fileExists(atPath: standard.path) {
            return standard
        }
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/ZCode.app")
        if FileManager.default.fileExists(atPath: userApps.path) {
            return userApps
        }
        return nil
    }

    static func findZCodeCLI() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = [
            "/opt/homebrew/bin/zcode",
            "/usr/local/bin/zcode",
            "\(home)/.local/bin/zcode",
            "\(home)/.zcode/bin/zcode",
            "/Applications/ZCode.app/Contents/Resources/cli/zcode",
            "/Applications/ZCode.app/Contents/MacOS/zcode-cli"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/zcode")
            }
        }
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Packages a prompt, context markdown, and attached files (photos, PDFs, docs) into a
    /// valid `zcode-export` v1 `.zcodetransfer` archive that ZCode can import as a seeded task.
    @discardableResult
    static func packageContextAsTransfer(
        title: String,
        promptAndContextMarkdown: String,
        attachments: [PreparedMultimodalAttachment],
        targetProject: ZCodeProjectSummary?,
        toArchiveURL archiveURL: URL
    ) throws -> URL {
        let fm = FileManager.default
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let taskId = "clip_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        let msgId = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        let partId = "prt_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        let projId = targetProject?.projectId ?? "proj_vault_handoff"
        let projName = targetProject?.name ?? "Vault Continuity"
        let rootPath = (targetProject?.primaryRootPath.isEmpty == false)
            ? targetProject!.primaryRootPath
            : archiveURL.deletingLastPathComponent().path

        let stageDir = fm.temporaryDirectory.appendingPathComponent("zcode-handoff-\(UUID().uuidString.lowercased())", isDirectory: true)
        let bundleRoot = stageDir.appendingPathComponent("zcode-export", isDirectory: true)
        defer { try? fm.removeItem(at: stageDir) }
        try fm.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        var manifestFiles: [String: [String: Any]] = [:]
        func writeTracked(_ relPath: String, _ bytes: Data) throws {
            let target = bundleRoot.appendingPathComponent(relPath)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            manifestFiles[relPath] = ["sha256": sha, "bytes": bytes.count]
        }

        // Copy attached files (photos, PDFs, docs) into `sessions/<taskId>/files/`
        var sessionFiles: [[String: Any]] = []
        var usedNames = Set<String>()
        for (idx, att) in attachments.enumerated() where fm.fileExists(atPath: att.fileURL.path) {
            guard let bytes = try? Data(contentsOf: att.fileURL) else { continue }
            var fname = att.fileName
            if !usedNames.insert(fname).inserted {
                let stem = URL(fileURLWithPath: fname).deletingPathExtension().lastPathComponent
                let ext = URL(fileURLWithPath: fname).pathExtension
                fname = ext.isEmpty ? "\(stem)_\(idx + 1)" : "\(stem)_\(idx + 1).\(ext)"
            }
            let rel = "attachments/\(taskId)/\(fname)"
            try writeTracked(rel, bytes)
            sessionFiles.append([
                "name": fname,
                "path": rel,
                "mimeType": att.mimeType,
                "bytes": bytes.count
            ])
        }

        let projectObj: [String: Any] = [
            "project_id": projId,
            "name": projName,
            "position": 0,
            "is_pinned": false,
            "primary_root_path": rootPath,
            "roots": [rootPath],
            "git_remote": (targetProject?.gitRemote as Any?) ?? NSNull(),
            "created_at": nowMs,
            "updated_at": nowMs
        ]

        let taskObj: [String: Any] = [
            "task_id": taskId,
            "project_id": projId,
            "title": title.isEmpty ? "Continued From Vault Clip" : title,
            "mode": "v2",
            "workspace_path": rootPath,
            "root_path": rootPath,
            "created_at": nowMs,
            "updated_at": nowMs,
            "pinned": 0,
            "archived": 0,
            "deleted": 0,
            "host_id": "local",
            "meta_json": "{}"
        ]

        let messageRow: [String: Any] = [
            "id": msgId,
            "session_id": taskId,
            "role": "user",
            "time_created": nowMs,
            "data": [
                "role": "user",
                "time": ["created": nowMs]
            ]
        ]
        let partRow: [String: Any] = [
            "id": partId,
            "message_id": msgId,
            "session_id": taskId,
            "time_created": nowMs,
            "data": [
                "type": "text",
                "text": promptAndContextMarkdown
            ]
        ]
        let sessionBundle: [String: Any] = [
            "taskId": taskId,
            "sessionIds": [taskId],
            "sessions": [[
                "id": taskId,
                "title": title,
                "directory": rootPath,
                "time_created": nowMs,
                "time_updated": nowMs
            ]],
            "messages": [messageRow],
            "parts": [partRow],
            "todos": [],
            "entries": [],
            "inputs": [],
            "files": sessionFiles
        ]
        let sessionBytes = try SafeJSON.encode(sessionBundle, options: [.prettyPrinted, .sortedKeys])
        try writeTracked("sessions/\(taskId).json", sessionBytes)

        let projectsPayload: [String: Any] = [
            "projects": [projectObj],
            "project_roots": [[
                "project_id": projId,
                "root_path": rootPath,
                "position": 0
            ]],
            "roots": [:],
            "groups": [:]
        ]
        let projectsBytes = try SafeJSON.encode(projectsPayload, options: [.prettyPrinted, .sortedKeys])
        try writeTracked("projects.json", projectsBytes)
        let tasksPayload: [String: Any] = ["tasks": [taskObj]]
        let tasksBytes = try SafeJSON.encode(tasksPayload, options: [.prettyPrinted, .sortedKeys])
        try writeTracked("tasks.json", tasksBytes)

        let manifest: [String: Any] = [
            "format": "zcode-export",
            "formatVersion": 1,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "sourceApp": "ZaiChatRecoveryMac",
            "projectCount": 1,
            "taskCount": 1,
            "bundledAttachmentCount": sessionFiles.count,
            "files": manifestFiles
        ]
        let manifestBytes = try SafeJSON.encode(manifest, options: [.prettyPrinted, .sortedKeys])
        try manifestBytes.write(to: bundleRoot.appendingPathComponent("manifest.json"), options: .atomic)

        var writer = VaultZipArchive.Writer()
        let rootStdPath = bundleRoot.standardizedFileURL.path
        let topFolder = archiveURL.deletingPathExtension().lastPathComponent
        var relPaths: [String] = []
        if let en = fm.enumerator(atPath: rootStdPath) {
            while let rel = en.nextObject() as? String {
                let full = (rootStdPath as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                    relPaths.append(rel.replacingOccurrences(of: "\\", with: "/"))
                }
            }
        }
        relPaths.sort()
        for rel in relPaths {
            let fileURL = bundleRoot.appendingPathComponent(rel)
            let data = try Data(contentsOf: fileURL)
            writer.add(entryPath: "\(topFolder)/\(rel)", data: data)
        }
        try fm.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writer.finish().write(to: archiveURL, options: .atomic)
        return archiveURL
    }

    /// Continues a discussion with ZCode:
    /// 1. If a headless `zcode` CLI binary is available, executes it in the target project directory.
    /// 2. Otherwise stages `clip-prompt.md`, copies attached files + `.zcodetransfer` seed archive,
    ///    copies the prompt to the clipboard, and launches `/Applications/ZCode.app`.
    static func continueInZCode(
        title: String,
        systemContext: String,
        userPrompt: String,
        attachments: [PreparedMultimodalAttachment],
        targetProject: ZCodeProjectSummary?,
        backupRoot: URL
    ) async throws -> HandoffOutcome {
        let fm = FileManager.default
        let handoffId = String(UUID().uuidString.prefix(8).lowercased())
        let handoffDir: URL = {
            if let root = targetProject?.primaryRootPath, !root.isEmpty, fm.fileExists(atPath: root) {
                return URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(".zcode-clip-context", isDirectory: true)
                    .appendingPathComponent(handoffId, isDirectory: true)
            }
            return backupRoot
                .appendingPathComponent("_vault_files", isDirectory: true)
                .appendingPathComponent("zcode-handoffs", isDirectory: true)
                .appendingPathComponent(handoffId, isDirectory: true)
        }()
        try fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        // Stage attached files (photos, PDFs, docs) locally so ZCode can read them by path
        var stagedFileRefs: [String] = []
        for att in attachments where fm.fileExists(atPath: att.fileURL.path) {
            let dest = handoffDir.appendingPathComponent(att.fileName)
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            try? fm.copyItem(at: att.fileURL, to: dest)
            stagedFileRefs.append("- `\(dest.path)` (\(att.category.rawValue))")
        }

        var combinedPrompt = "\(systemContext)\n\n"
        if !stagedFileRefs.isEmpty {
            combinedPrompt += "### Staged Attached Files (Readable on Disk)\n\(stagedFileRefs.joined(separator: "\n"))\n\n"
        }
        combinedPrompt += "---\n\n### Question / Task\n\(userPrompt)"

        let promptFileURL = handoffDir.appendingPathComponent("clip-prompt.md")
        try Data(combinedPrompt.utf8).write(to: promptFileURL, options: .atomic)

        let transferURL = handoffDir.appendingPathComponent("Vault-Clip-\(handoffId).zcodetransfer")
        try packageContextAsTransfer(
            title: title,
            promptAndContextMarkdown: combinedPrompt,
            attachments: attachments,
            targetProject: targetProject,
            toArchiveURL: transferURL
        )

        // 1. Try headless ZCode CLI if installed
        if let cliURL = findZCodeCLI() {
            let workDir = (targetProject?.primaryRootPath.isEmpty == false && fm.fileExists(atPath: targetProject!.primaryRootPath))
                ? URL(fileURLWithPath: targetProject!.primaryRootPath, isDirectory: true)
                : handoffDir
            if let reply = try? runCLI(cliURL: cliURL, workDir: workDir, prompt: combinedPrompt), !reply.isEmpty {
                return HandoffOutcome(
                    summaryMessage: reply,
                    stagingFolderURL: handoffDir,
                    transferArchiveURL: transferURL,
                    launchedZCodeApp: false,
                    usedCLI: true,
                    cliReplyText: reply
                )
            }
        }

        // 2. Desktop handoff to ZCode.app (clipboard + staged files + .zcodetransfer seed)
        let appURL = installedZCodeAppURL()
        let finalPrompt = combinedPrompt
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(finalPrompt, forType: .string)
            if !attachments.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting([transferURL, promptFileURL])
            }
            if let appURL {
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            } else if let schemeURL = URL(string: "zcode://") {
                NSWorkspace.shared.open(schemeURL)
            }
        }

        let projLabel = targetProject.map { " in project \"\($0.name)\"" } ?? ""
        let fileNote = attachments.isEmpty ? "" : " Staged \(attachments.count) attached file(s) and `\(transferURL.lastPathComponent)`."
        let appNote = appURL != nil
            ? "Copied your Clip + transcribed file text to the clipboard and opened ZCode.app\(projLabel). Press ⌘V in ZCode to continue, then click \"Sync ZCode Reply Back\" when done!\(fileNote)"
            : "Copied your Clip + transcribed file text to the clipboard and saved `\(transferURL.lastPathComponent)`.\(fileNote)"

        return HandoffOutcome(
            summaryMessage: appNote,
            stagingFolderURL: handoffDir,
            transferArchiveURL: transferURL,
            launchedZCodeApp: appURL != nil,
            usedCLI: false,
            cliReplyText: nil
        )
    }

    private static func runCLI(cliURL: URL, workDir: URL, prompt: String) throws -> String {
        let proc = Process()
        proc.executableURL = cliURL
        proc.currentDirectoryURL = workDir
        proc.arguments = ["run", prompt]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard proc.terminationStatus == 0, !out.isEmpty else {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "ZCodeContinuityService", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: err.isEmpty ? "ZCode CLI exited with code \(proc.terminationStatus)" : err
            ])
        }
        return out
    }

    /// Pulls the latest ZCode tasks into the Vault and returns the newest ZCode session matching the optional project & timestamp.
    static func syncLatestReply(
        into vault: VaultStore,
        sinceMs: Int64,
        preferredProjectId: String? = nil
    ) -> (importedTasks: Int, latestSession: ChatSessionSummary?) {
        let res = (try? ZCodeVaultManager.importFromLiveStore(into: vault))
        let zcodeSessions = vault.fetchAllSessions().filter { $0.sourceKind == .zcode }
        let matching = zcodeSessions.first { sess in
            if let pid = preferredProjectId, !pid.isEmpty, sess.projectId != pid { return false }
            return sess.updatedAtMs >= sinceMs
        } ?? zcodeSessions.first
        return (res?.importedTasks ?? 0, matching)
    }
}
