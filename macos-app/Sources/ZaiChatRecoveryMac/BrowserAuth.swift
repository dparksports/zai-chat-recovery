// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Default-browser detection, Safari/Firefox/Chromium read-only token discovery,
// pure-Swift Snappy decompression, streamlined macOS Full Disk Access helper,
// and isolated-profile Chromium CDP + Firefox WebDriver BiDi sign-in channels.

import AppKit
import Darwin
import Foundation

// MARK: - Pure-Swift Snappy Decompressor (for Chromium LevelDB .ldb blocks)

enum SnappyReader {
    static func decompress(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var pos = 0
        var targetLen: UInt32 = 0
        var shift: UInt32 = 0

        while true {
            guard pos < bytes.count else { return nil }
            let b = bytes[pos]
            pos += 1
            targetLen |= UInt32(b & 0x7f) << shift
            if (b & 0x80) == 0 { break }
            shift += 7
            if shift > 28 { return nil }
        }
        guard targetLen <= 64 * 1024 * 1024 else { return nil }
        var out = [UInt8](repeating: 0, count: Int(targetLen))
        var o = 0

        while pos < bytes.count && o < out.count {
            let tag = bytes[pos]
            pos += 1
            switch tag & 0x03 {
            case 0: // literal
                var len = Int(tag >> 2) + 1
                if (tag >> 2) >= 60 {
                    let nb = Int(tag >> 2) - 59
                    guard pos + nb <= bytes.count else { return nil }
                    var v: UInt32 = 0
                    for i in 0..<nb {
                        v |= UInt32(bytes[pos + i]) << UInt32(8 * i)
                    }
                    pos += nb
                    len = Int(v) + 1
                }
                guard len >= 0, pos + len <= bytes.count, o + len <= out.count else { return nil }
                for i in 0..<len {
                    out[o + i] = bytes[pos + i]
                }
                pos += len
                o += len

            case 1: // copy with 1-byte offset
                guard pos < bytes.count else { return nil }
                let len = Int((tag >> 2) & 0x07) + 4
                let offset = (Int(tag >> 5) << 8) | Int(bytes[pos])
                pos += 1
                guard offset > 0, offset <= o else { return nil }
                for _ in 0..<len where o < out.count {
                    out[o] = out[o - offset]
                    o += 1
                }

            case 2: // copy with 2-byte offset
                guard pos + 2 <= bytes.count else { return nil }
                let len = Int(tag >> 2) + 1
                let offset = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8)
                pos += 2
                guard offset > 0, offset <= o else { return nil }
                for _ in 0..<len where o < out.count {
                    out[o] = out[o - offset]
                    o += 1
                }

            default: // copy with 4-byte offset
                guard pos + 4 <= bytes.count else { return nil }
                let len = Int(tag >> 2) + 1
                let offset = Int(bytes[pos])
                    | (Int(bytes[pos + 1]) << 8)
                    | (Int(bytes[pos + 2]) << 16)
                    | (Int(bytes[pos + 3]) << 24)
                pos += 4
                guard offset > 0, offset <= o else { return nil }
                for _ in 0..<len where o < out.count {
                    out[o] = out[o - offset]
                    o += 1
                }
            }
        }
        return o == out.count ? Data(out) : nil
    }

    private static func readVarint(_ bytes: [UInt8], from start: Int) -> (Int, Int)? {
        var pos = start
        var result = 0
        var shift = 0
        while pos < bytes.count {
            let b = bytes[pos]
            pos += 1
            result |= Int(b & 0x7f) << shift
            if (b & 0x80) == 0 { return (result, pos) }
            shift += 7
            if shift > 28 { return nil }
        }
        return nil
    }

    static func leveldbSnappyBlocks(in fileData: Data) -> [Data] {
        let bytes = [UInt8](fileData)
        guard bytes.count >= 48 else { return [] }
        let magic: [UInt8] = [0x57, 0xfb, 0x80, 0x8b, 0x24, 0x75, 0x47, 0xdb]
        for i in 0..<8 where bytes[bytes.count - 8 + i] != magic[i] {
            return []
        }

        var pos = bytes.count - 48
        guard let (_, p1) = readVarint(bytes, from: pos),
              let (_, p2) = readVarint(bytes, from: p1),
              let (ioff, p3) = readVarint(bytes, from: p2),
              let (isize, _) = readVarint(bytes, from: p3),
              ioff >= 0, isize > 0, ioff + isize + 5 <= bytes.count else {
            return []
        }
        pos = p3
        let indexType = bytes[ioff + isize]
        let rawIndexSlice = Data(bytes[ioff..<(ioff + isize)])
        guard let idxData = (indexType == 1 ? decompress(rawIndexSlice) : rawIndexSlice),
              idxData.count >= 8 else {
            return []
        }

        let idxBytes = [UInt8](idxData)
        let nRestarts = Int(idxBytes[idxBytes.count - 4])
            | (Int(idxBytes[idxBytes.count - 3]) << 8)
            | (Int(idxBytes[idxBytes.count - 2]) << 16)
            | (Int(idxBytes[idxBytes.count - 1]) << 24)
        let entriesEnd = idxBytes.count - 4 - 4 * nRestarts
        guard nRestarts >= 0, entriesEnd > 0, entriesEnd <= idxBytes.count else { return [] }

        var blocks: [Data] = []
        var p = 0
        while p < entriesEnd {
            guard let (shared, pA) = readVarint(idxBytes, from: p),
                  let (nonShared, pB) = readVarint(idxBytes, from: pA),
                  let (valLen, pC) = readVarint(idxBytes, from: pB),
                  shared <= 64, nonShared >= 0, valLen > 0,
                  pC + nonShared + valLen <= entriesEnd else {
                break
            }
            let q = pC + nonShared
            if let (hoff, q2) = readVarint(idxBytes, from: q),
               let (hsize, _) = readVarint(idxBytes, from: q2),
               hoff >= 0, hsize > 0, hoff + hsize + 5 <= bytes.count,
               bytes[hoff + hsize] == 1 {
                if let blk = decompress(Data(bytes[hoff..<(hoff + hsize)])), !blk.isEmpty {
                    blocks.append(blk)
                }
            }
            p = pC + nonShared + valLen
        }
        return blocks
    }
}

// MARK: - Browser Discovery, Origin Boundary & JWT Classifier

enum BrowserAuth {
    static let chatZaiHome = URL(string: "https://chat.z.ai/")!

    /// Exact origin check: https and host == chat.z.ai (no subdomains, no lookalikes, no HTTP).
    static func isChatZaiURL(_ urlString: String?) -> Bool {
        guard let urlString, !urlString.isEmpty,
              let comps = URLComponents(string: urlString),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased() else {
            return false
        }
        guard scheme == "https" && host == "chat.z.ai" else { return false }
        if let port = comps.port, port != 443 { return false }
        return true
    }

    static func classifyToken(_ raw: String?) -> TokenClassification {
        guard var tok = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty else {
            return .invalid
        }
        tok = tok.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if tok.lowercased().hasPrefix("bearer ") {
            tok = String(tok.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        guard tok.count >= 20, !tok.contains(where: \.isWhitespace) else { return .invalid }
        let parts = tok.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .invalid }

        var payloadB64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payloadB64.count % 4 != 0 { payloadB64.append("=") }
        guard let data = Data(base64Encoded: payloadB64),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .invalid
        }
        let email = (json["email"] as? String) ?? ""
        let userId = (json["id"] as? String) ?? (json["sub"] as? String)
        if email.isEmpty && userId == nil { return .invalid }
        if email.hasPrefix("guest-") { return .guest(email: email) }
        return .account(email: email.isEmpty ? (userId ?? "account") : email, userId: userId)
    }

    static func cleanedToken(_ raw: String) -> String {
        var tok = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if tok.lowercased().hasPrefix("bearer ") {
            tok = String(tok.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return tok
    }

    static func systemDefaultBrowserBundleURL() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: chatZaiHome)
    }

    static func systemDefaultBrowserName() -> String {
        guard let url = systemDefaultBrowserBundleURL() else { return "Safari" }
        let raw = url.deletingPathExtension().lastPathComponent
        switch raw {
        case "Google Chrome": return "Chrome"
        case "Brave Browser": return "Brave"
        case "Microsoft Edge": return "Edge"
        default: return raw
        }
    }

    static func installedBrowsers() -> [InstalledBrowser] {
        let defaultBundle = systemDefaultBrowserBundleURL()?.standardizedFileURL
        let roots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        let candidates: [(name: String, app: String, exe: String, engine: BrowserEngineKind)] = [
            ("Safari", "Safari.app", "Safari", .safari),
            ("Brave", "Brave Browser.app", "Brave Browser", .chromium),
            ("Chrome", "Google Chrome.app", "Google Chrome", .chromium),
            ("Arc", "Arc.app", "Arc", .chromium),
            ("Edge", "Microsoft Edge.app", "Microsoft Edge", .chromium),
            ("Vivaldi", "Vivaldi.app", "Vivaldi", .chromium),
            ("Chromium", "Chromium.app", "Chromium", .chromium),
            ("Firefox", "Firefox.app", "firefox", .firefox)
        ]

        var found: [InstalledBrowser] = []
        var seenNames = Set<String>()
        for root in roots {
            for c in candidates where !seenNames.contains(c.name) {
                let bundle = root.appendingPathComponent(c.app, isDirectory: true)
                let exe = bundle.appendingPathComponent("Contents/MacOS/\(c.exe)")
                if FileManager.default.fileExists(atPath: exe.path) {
                    seenNames.insert(c.name)
                    let isDefault = defaultBundle.map { $0.path.caseInsensitiveCompare(bundle.standardizedFileURL.path) == .orderedSame } ?? false
                    found.append(InstalledBrowser(
                        name: c.name,
                        executableURL: exe,
                        bundleURL: bundle,
                        engine: c.engine,
                        isSystemDefault: isDefault
                    ))
                }
            }
        }
        return found.sorted { a, b in
            if a.isSystemDefault != b.isSystemDefault { return a.isSystemDefault }
            return a.name < b.name
        }
    }

    static func consolePasteSteps(for browserName: String) -> [String] {
        switch browserName {
        case "Safari":
            return [
                "Open chat.z.ai in Safari and make sure you are signed in.",
                "In Safari's menu bar, open Settings → Advanced and check \"Show features for web developers\" (once).",
                "Press Option-Command-C (⌥⌘C) to open the Console.",
                "Click \"Copy Console Command\" below, paste it into Safari's Console, and press Return."
            ]
        case "Firefox":
            return [
                "Open chat.z.ai in Firefox and make sure you are signed in.",
                "Press Option-Command-K (⌥⌘K) to open the Console.",
                "Click \"Copy Console Command\" below, paste it into Firefox's Console, and press Return."
            ]
        default:
            return [
                "Open chat.z.ai in \(browserName) and make sure you are signed in.",
                "Press Option-Command-J (⌥⌘J) to open the Console.",
                "Click \"Copy Console Command\" below, paste it into the Console, and press Return."
            ]
        }
    }
}

// MARK: - Safari WebKit Store & Multi-Browser Local Token Scanner

enum LocalTokenScanner {
    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"eyJhbGciOi[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}"#
    )

    /// Parses a single WebKit binary origin record:
    /// [4-byte LE protocol len][0x01][protocol ASCII][4-byte LE host len][0x01][host ASCII][port flag: 0x00 or 0x01 + 2-byte port]
    private static func readWebKitOriginRecord(_ bytes: [UInt8], at start: Int) -> (site: String, nextOffset: Int)? {
        guard start + 5 <= bytes.count else { return nil }
        let plen = Int(bytes[start])
        guard plen > 0, plen <= 16,
              bytes[start + 1] == 0, bytes[start + 2] == 0, bytes[start + 3] == 0,
              bytes[start + 4] == 1 else {
            return nil
        }
        let pStart = start + 5
        let hPos = pStart + plen
        guard hPos + 5 <= bytes.count else { return nil }
        let proto = String(decoding: bytes[pStart..<hPos], as: UTF8.self)

        let hlen = Int(bytes[hPos])
        guard hlen > 0, hlen <= 255,
              bytes[hPos + 1] == 0, bytes[hPos + 2] == 0, bytes[hPos + 3] == 0,
              bytes[hPos + 4] == 1 else {
            return nil
        }
        let sPos = hPos + 5
        let qPos = sPos + hlen
        guard qPos < bytes.count else { return nil }
        let host = String(decoding: bytes[sPos..<qPos], as: UTF8.self)
        let portFlag = bytes[qPos]
        let next = qPos + 1 + (portFlag == 1 ? 2 : 0)
        guard next <= bytes.count else { return nil }
        let site = portFlag == 0 ? "\(proto)://\(host)" : "\(proto)://\(host):port"
        return (site, next)
    }

    /// True iff BOTH origin records in WebKit's `origin` file equal `https://chat.z.ai` on default port.
    static func safariOriginFileNamesChatZai(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard let first = readWebKitOriginRecord(bytes, at: 0),
              let second = readWebKitOriginRecord(bytes, at: first.nextOffset) else {
            return false
        }
        return first.site == "https://chat.z.ai" && second.site == "https://chat.z.ai"
    }

    static func isLegacySafariChatZaiFile(_ name: String) -> Bool {
        name.hasPrefix("https_chat.z.ai_")
            && (name.hasSuffix(".localstorage") || name.hasSuffix(".localstorage-wal"))
    }

    /// Walks Safari's WebsiteData roots, opening ONLY chat.z.ai's store (main file + `-wal` sidecar).
    static func safariStoreFiles(customRoot: URL? = nil, onBlocked: (String) -> Void) -> [(url: URL, label: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots: [URL] = customRoot.map { [$0] } ?? [
            home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/WebKit/WebsiteData", isDirectory: true),
            home.appendingPathComponent("Library/WebKit/com.apple.Safari/WebsiteData", isDirectory: true),
            home.appendingPathComponent("Library/Safari/LocalStorage", isDirectory: true)
        ]

        var stores: [(URL, String)] = []
        let fm = FileManager.default

        func isPermissionDenied(_ error: Error) -> Bool {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError { return true }
            if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) { return true }
            if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
               under.domain == NSPOSIXErrorDomain && (under.code == Int(EPERM) || under.code == Int(EACCES)) {
                return true
            }
            return false
        }

        for root in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
            var seen = 0

            func collectStoreFiles(in dir: URL) {
                for sub in [dir, dir.appendingPathComponent("LocalStorage", isDirectory: true)] {
                    guard let files = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil) else { continue }
                    for f in files {
                        let n = f.lastPathComponent
                        if n == "localstorage.sqlite3" || n == "localstorage.sqlite3-wal" || isLegacySafariChatZaiFile(n) {
                            stores.append((f, "Safari/\(n)"))
                        }
                    }
                }
            }

            func walk(_ dir: URL, depth: Int) {
                if depth > 5 || seen > 20_000 { return }
                let originURL = dir.appendingPathComponent("origin")
                if fm.fileExists(atPath: originURL.path) {
                    if let originData = try? Data(contentsOf: originURL),
                       safariOriginFileNamesChatZai(originData) {
                        collectStoreFiles(in: dir)
                    }
                    return
                }
                let entries: [URL]
                do {
                    entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
                } catch {
                    if isPermissionDenied(error) { onBlocked("Safari") }
                    return
                }
                for entry in entries {
                    seen += 1
                    if seen > 20_000 { return }
                    if entry.lastPathComponent == "LocalStorage" { continue }
                    var subDir: ObjCBool = false
                    if fm.fileExists(atPath: entry.path, isDirectory: &subDir), subDir.boolValue {
                        walk(entry, depth: depth + 1)
                    }
                }
            }

            do {
                let rootEntries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                for f in rootEntries where isLegacySafariChatZaiFile(f.lastPathComponent) {
                    stores.append((f, "Safari/\(f.lastPathComponent)"))
                }
                let legacySub = root.appendingPathComponent("LocalStorage", isDirectory: true)
                if fm.fileExists(atPath: legacySub.path) {
                    let legFiles = try fm.contentsOfDirectory(at: legacySub, includingPropertiesForKeys: nil)
                    for f in legFiles where isLegacySafariChatZaiFile(f.lastPathComponent) {
                        stores.append((f, "Safari/\(f.lastPathComponent)"))
                    }
                }
                let def = root.appendingPathComponent("Default", isDirectory: true)
                if fm.fileExists(atPath: def.path) {
                    walk(def, depth: 0)
                }
            } catch {
                if isPermissionDenied(error) { onBlocked("Safari") }
            }
        }
        return stores
    }

    /// Scans raw bytes as ASCII + UTF-16LE starting at BOTH byte 0 and byte 1 (odd-byte SQLite WAL records).
    static func scanDataForTokens(_ data: Data, label: String, modifiedAt: Date, baseOffset: Int = 0) -> [DiscoveredToken] {
        guard !data.isEmpty else { return [] }
        var rawHits: [(offset: Int, token: String)] = []
        var seenPairs = Set<String>()

        func extractMatches(from text: String, addOffset: Int) {
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            for match in jwtRegex.matches(in: text, range: range) {
                let tok = ns.substring(with: match.range)
                let key = "\(addOffset + match.range.location)|\(tok)"
                if seenPairs.insert(key).inserted {
                    rawHits.append((addOffset + match.range.location, tok))
                }
            }
        }

        // Pass 1: ASCII / Latin1 lossless 1-byte-per-char view
        if let ascii = String(data: data, encoding: .isoLatin1) {
            extractMatches(from: ascii, addOffset: baseOffset)
        }

        // Pass 2 & 3: UTF-16LE from byte 0 AND byte 1 (essential for Safari & Firefox SQLite/WAL pages!)
        for start in [0, 1] where data.count > start + 40 {
            let evenLen = (data.count - start) & ~1
            guard evenLen > 0 else { continue }
            let slice = data.subdata(in: start..<(start + evenLen))
            if let u16 = String(data: slice, encoding: .utf16LittleEndian) {
                extractMatches(from: u16, addOffset: baseOffset + start)
            }
        }

        var out: [DiscoveredToken] = []
        for (off, tok) in rawHits {
            switch BrowserAuth.classifyToken(tok) {
            case .account(let email, let uid):
                out.append(DiscoveredToken(token: tok, email: email, userId: uid, sourceLabel: label, modifiedAt: modifiedAt, byteOffset: off))
            case .guest(let email):
                out.append(DiscoveredToken(token: tok, email: email, userId: nil, sourceLabel: label, modifiedAt: modifiedAt, byteOffset: off))
            case .invalid:
                break
            }
        }
        return out
    }

    static func scanAllBrowsers() -> (candidates: [DiscoveredToken], blockedBrowsers: [String]) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var blocked: [String] = []
        func noteBlocked(_ name: String) {
            if !blocked.contains(name) { blocked.append(name) }
        }
        func checkPermError(_ error: Error, browser: String) {
            let ns = error as NSError
            if (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError)
                || (ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES))) {
                noteBlocked(browser)
            }
        }

        var found: [DiscoveredToken] = []

        // 1. Safari
        for (url, label) in safariStoreFiles(onBlocked: noteBlocked) {
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                found.append(contentsOf: scanDataForTokens(data, label: label, modifiedAt: mtime))
            } catch {
                checkPermError(error, browser: "Safari")
            }
        }

        // 2. Chromium family (including Arc & Vivaldi!)
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let chromiumRoots: [(String, String)] = [
            ("Brave", "BraveSoftware/Brave-Browser"),
            ("Chrome", "Google/Chrome"),
            ("Arc", "Arc/User Data"),
            ("Edge", "Microsoft Edge"),
            ("Vivaldi", "Vivaldi"),
            ("Chromium", "Chromium")
        ]
        for (browserName, rel) in chromiumRoots {
            let root = appSupport.appendingPathComponent(rel, isDirectory: true)
            guard fm.fileExists(atPath: root.path) else { continue }
            let profiles: [URL]
            do {
                profiles = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            } catch {
                checkPermError(error, browser: browserName)
                continue
            }
            for prof in profiles {
                let ldbDir = prof.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
                guard fm.fileExists(atPath: ldbDir.path) else { continue }
                do {
                    let files = try fm.contentsOfDirectory(at: ldbDir, includingPropertiesForKeys: [.contentModificationDateKey])
                    for f in files {
                        let ext = f.pathExtension.lowercased()
                        guard ext == "ldb" || ext == "log" else { continue }
                        let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let data = try Data(contentsOf: f, options: .mappedIfSafe)
                        let lbl = "\(browserName)/\(prof.lastPathComponent)/\(f.lastPathComponent)"
                        found.append(contentsOf: scanDataForTokens(data, label: lbl, modifiedAt: mtime))
                        if ext == "ldb" {
                            for (bIdx, blk) in SnappyReader.leveldbSnappyBlocks(in: data).enumerated() {
                                found.append(contentsOf: scanDataForTokens(blk, label: lbl, modifiedAt: mtime, baseOffset: (bIdx + 1) * 1_000_000))
                            }
                        }
                    }
                } catch {
                    checkPermError(error, browser: browserName)
                }
            }
        }

        // 3. Firefox
        let fxRoot = appSupport.appendingPathComponent("Firefox/Profiles", isDirectory: true)
        if fm.fileExists(atPath: fxRoot.path) {
            do {
                let profiles = try fm.contentsOfDirectory(at: fxRoot, includingPropertiesForKeys: nil)
                for prof in profiles {
                    let sqlite = prof.appendingPathComponent("webappsstore.sqlite")
                    let wal = prof.appendingPathComponent("webappsstore.sqlite-wal")
                    for file in [sqlite, wal] where fm.fileExists(atPath: file.path) {
                        do {
                            let data = try Data(contentsOf: file, options: .mappedIfSafe)
                            let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                            found.append(contentsOf: scanDataForTokens(data, label: "Firefox/\(prof.lastPathComponent)", modifiedAt: mtime))
                        } catch {
                            checkPermError(error, browser: "Firefox")
                        }
                    }
                }
            } catch {
                checkPermError(error, browser: "Firefox")
            }
        }

        // Deduplicate by token string, preferring real accounts (non-guest), newest mtime, highest byte offset
        let sorted = found.sorted { a, b in
            let aGuest = a.email.hasPrefix("guest-")
            let bGuest = b.email.hasPrefix("guest-")
            if aGuest != bGuest { return !aGuest }
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            return a.byteOffset > b.byteOffset
        }
        var unique: [DiscoveredToken] = []
        var seenToks = Set<String>()
        for c in sorted where seenToks.insert(c.token).inserted {
            unique.append(c)
        }
        return (unique, blocked)
    }
}

// MARK: - Streamlined macOS Full Disk Access Helper

enum MacFullDiskAccessHelper {
    static var currentBundleURL: URL {
        Bundle.main.bundleURL.standardizedFileURL
    }

    static var isTranslocated: Bool {
        let path = ProcessInfo.processInfo.arguments.first ?? currentBundleURL.path
        return path.contains("/AppTranslocation/")
    }

    static var isInstalledInApplications: Bool {
        let path = currentBundleURL.path
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApps + "/")
    }

    /// Checks live whether Safari's WebsiteData container can be listed right now.
    static func canReadSafariContainer() -> Bool {
        let safariData = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/WebKit/WebsiteData", isDirectory: true)
        guard FileManager.default.fileExists(atPath: safariData.path) else {
            return true
        }
        return (try? FileManager.default.contentsOfDirectory(atPath: safariData.path)) != nil
    }

    /// Deep-links directly into Full Disk Access (`?Privacy_AllFiles`) rather than generic Privacy & Security!
    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openFilesAndFoldersSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    static func revealCurrentAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([currentBundleURL])
    }

    static func relaunchApp(resumeSafariScan: Bool = true) {
        let target = currentBundleURL.pathExtension == "app"
            ? currentBundleURL.path
            : "/Applications/ZaiChatRecovery.app"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var args = ["-n", target]
        if resumeSafariScan {
            args.append(contentsOf: ["--args", "--resume-safari-check"])
        }
        proc.arguments = args
        try? proc.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApplication.shared.terminate(nil)
        }
    }
}

// MARK: - Isolated Browser Sign-In Window (Chromium CDP + Firefox WebDriver BiDi)

enum IsolatedBrowserSignIn {
    struct CaptureOutcome: Sendable {
        let token: String?
        let email: String?
        let message: String
    }

    private static func findFreeLoopbackPort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return Int.random(in: 49152...61000) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return Int.random(in: 49152...61000) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func captureSignIn(
        browser: InstalledBrowser,
        onStatus: @escaping @Sendable (String) -> Void
    ) async -> CaptureOutcome {
        let port = findFreeLoopbackPort()
        let profileKey = "zai-signin-" + UUID().uuidString.lowercased()
        let profileDir = FileManager.default.temporaryDirectory.appendingPathComponent(profileKey, isDirectory: true)
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        defer {
            cleanupTemporaryProfile(profileDir: profileDir, profileKey: profileKey)
        }

        do {
            try launchIsolatedBrowser(browser: browser, profileDir: profileDir, port: port)
        } catch {
            return CaptureOutcome(token: nil, email: nil, message: "Could not launch \(browser.name): \(error.localizedDescription)")
        }

        onStatus("Opening isolated \(browser.name) sign-in window…")

        switch browser.engine {
        case .firefox:
            return await pollFirefoxBiDi(browserName: browser.name, port: port, onStatus: onStatus)
        default:
            return await pollChromiumCDP(browserName: browser.name, port: port, onStatus: onStatus)
        }
    }

    private static func launchIsolatedBrowser(browser: InstalledBrowser, profileDir: URL, port: Int) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var args = ["-n", "-a", browser.bundleURL.path, "--args"]
        if browser.engine == .firefox {
            args += ["--no-remote", "--profile", profileDir.path, "--remote-debugging-port=\(port)", BrowserAuth.chatZaiHome.absoluteString]
        } else {
            args += [
                "--remote-debugging-port=\(port)",
                "--user-data-dir=\(profileDir.path)",
                "--no-first-run",
                "--no-default-browser-check",
                "--window-size=1100,820",
                BrowserAuth.chatZaiHome.absoluteString
            ]
        }
        proc.arguments = args
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "IsolatedBrowserSignIn", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(browser.name) failed to start."])
        }
    }

    private static func cleanupTemporaryProfile(profileDir: URL, profileKey: String) {
        terminateProfileProcesses(profileKey: profileKey)
        for _ in 0..<8 {
            if (try? FileManager.default.removeItem(at: profileDir)) != nil { break }
            usleep(250_000)
        }
    }

    private static func terminateProfileProcesses(profileKey: String) {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", profileKey]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        try? pgrep.run()
        pgrep.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let pids = out.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
        for pid in pids { kill(pid, SIGTERM) }
        if !pids.isEmpty { Thread.sleep(forTimeInterval: 0.4) }
    }

    // MARK: Chromium CDP Polling

    private static func pollChromiumCDP(browserName: String, port: Int, onStatus: @escaping @Sendable (String) -> Void) async -> CaptureOutcome {
        let session = URLSession(configuration: .ephemeral)
        let versionURL = URL(string: "http://127.0.0.1:\(port)/json/version")!
        let listURL = URL(string: "http://127.0.0.1:\(port)/json/list")!

        // Wait up to 25s for channel to come up
        let startDeadline = Date().addingTimeInterval(25)
        var connected = false
        while Date() < startDeadline {
            if Task.isCancelled { return CaptureOutcome(token: nil, email: nil, message: "Cancelled.") }
            if let (data, resp) = try? await session.data(from: versionURL),
               (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty {
                connected = true
                break
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        guard connected else {
            return CaptureOutcome(token: nil, email: nil, message: "\(browserName) did not open its sign-in channel.")
        }

        let openedAt = Date()
        onStatus("Waiting for you to sign in to chat.z.ai in \(browserName)…")
        var goneCount = 0
        var emptyCount = 0
        var notedGuest = false
        let deadline = openedAt.addingTimeInterval(15 * 60)

        while Date() < deadline {
            if Task.isCancelled {
                await closeChromiumBrowser(session: session, versionURL: versionURL)
                return CaptureOutcome(token: nil, email: nil, message: "Cancelled.")
            }
            guard let (data, resp) = try? await session.data(from: listURL),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                goneCount += 1
                if goneCount >= 3 {
                    return CaptureOutcome(token: nil, email: nil, message: "The browser window was closed before you signed in.")
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                continue
            }
            goneCount = 0

            let pages = arr.filter { ($0["type"] as? String) == "page" }
            if pages.isEmpty {
                emptyCount += 1
                if emptyCount >= 3 && Date().timeIntervalSince(openedAt) > 5 {
                    await closeChromiumBrowser(session: session, versionURL: versionURL)
                    return CaptureOutcome(token: nil, email: nil, message: "The browser window was closed before you signed in.")
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                continue
            }
            emptyCount = 0

            for page in pages {
                guard let pageURL = page["url"] as? String,
                      BrowserAuth.isChatZaiURL(pageURL),
                      let wsStr = page["webSocketDebuggerUrl"] as? String,
                      let wsURL = URL(string: wsStr) else {
                    continue
                }
                if let tok = await evaluateCDPLocalStorageToken(session: session, wsURL: wsURL) {
                    switch BrowserAuth.classifyToken(tok) {
                    case .account(let email, _):
                        onStatus("Signed in as \(email).")
                        await closeChromiumBrowser(session: session, versionURL: versionURL)
                        return CaptureOutcome(token: tok, email: email, message: "Signed in as \(email).")
                    case .guest where !notedGuest:
                        notedGuest = true
                        onStatus("Window opened as guest — click Log in inside \(browserName) to continue.")
                    default:
                        break
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 900_000_000)
        }
        await closeChromiumBrowser(session: session, versionURL: versionURL)
        return CaptureOutcome(token: nil, email: nil, message: "Timed out waiting for sign-in.")
    }

    private static func evaluateCDPLocalStorageToken(session: URLSession, wsURL: URL) async -> String? {
        let task = session.webSocketTask(with: wsURL)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let payload = #"{"id":1,"method":"Runtime.evaluate","params":{"expression":"localStorage.token || ''","returnByValue":true}}"#
        do {
            try await task.send(.string(payload))
            let msg = try await task.receive()
            guard case .string(let text) = msg,
                  let data = text.data(using: .utf8),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let outer = root["result"] as? [String: Any],
                  let remote = outer["result"] as? [String: Any],
                  let val = remote["value"] as? String else {
                return nil
            }
            return val
        } catch {
            return nil
        }
    }

    private static func closeChromiumBrowser(session: URLSession, versionURL: URL) async {
        guard let (data, _) = try? await session.data(from: versionURL),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let wsStr = json["webSocketDebuggerUrl"] as? String,
              let wsURL = URL(string: wsStr) else { return }
        let task = session.webSocketTask(with: wsURL)
        task.resume()
        try? await task.send(.string(#"{"id":1,"method":"Browser.close"}"#))
        try? await Task.sleep(nanoseconds: 250_000_000)
        task.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: Firefox WebDriver BiDi Polling

    private static func pollFirefoxBiDi(browserName: String, port: Int, onStatus: @escaping @Sendable (String) -> Void) async -> CaptureOutcome {
        let session = URLSession(configuration: .ephemeral)
        guard let wsURL = URL(string: "ws://127.0.0.1:\(port)/session") else {
            return CaptureOutcome(token: nil, email: nil, message: "Invalid loopback port.")
        }

        var wsTask: URLSessionWebSocketTask? = nil
        let openDeadline = Date().addingTimeInterval(25)
        while Date() < openDeadline {
            if Task.isCancelled { return CaptureOutcome(token: nil, email: nil, message: "Cancelled.") }
            let candidate = session.webSocketTask(with: wsURL)
            candidate.resume()
            if let reply = await bidiCall(task: candidate, id: 1, method: "session.new", params: ["capabilities": [:] as [String: Any]]),
               (reply["type"] as? String) == "success" {
                wsTask = candidate
                break
            }
            candidate.cancel(with: .goingAway, reason: nil)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        guard let task = wsTask else {
            return CaptureOutcome(token: nil, email: nil, message: "Firefox did not open its sign-in channel.")
        }
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let openedAt = Date()
        onStatus("Waiting for you to sign in to chat.z.ai in Firefox…")
        var nextId = 2
        var emptyCount = 0
        var notedGuest = false
        let deadline = openedAt.addingTimeInterval(15 * 60)

        while Date() < deadline {
            if Task.isCancelled {
                _ = await bidiCall(task: task, id: nextId, method: "browser.close", params: [:])
                return CaptureOutcome(token: nil, email: nil, message: "Cancelled.")
            }
            nextId += 1
            guard let treeReply = await bidiCall(task: task, id: nextId, method: "browsingContext.getTree", params: [:]) else {
                return CaptureOutcome(token: nil, email: nil, message: "The browser window was closed before you signed in.")
            }
            let contexts = ((treeReply["result"] as? [String: Any])?["contexts"] as? [[String: Any]]) ?? []
            if contexts.isEmpty {
                emptyCount += 1
                if emptyCount >= 3 && Date().timeIntervalSince(openedAt) > 5 {
                    _ = await bidiCall(task: task, id: nextId + 1, method: "browser.close", params: [:])
                    return CaptureOutcome(token: nil, email: nil, message: "The browser window was closed before you signed in.")
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                continue
            }
            emptyCount = 0

            for ctx in contexts {
                guard let urlStr = ctx["url"] as? String,
                      BrowserAuth.isChatZaiURL(urlStr),
                      let ctxId = ctx["context"] as? String else { continue }
                nextId += 1
                if let evalReply = await bidiCall(
                    task: task,
                    id: nextId,
                    method: "script.evaluate",
                    params: [
                        "expression": "localStorage.token || ''",
                        "target": ["context": ctxId],
                        "awaitPromise": false
                    ]
                ),
                   let evalRes = evalReply["result"] as? [String: Any],
                   (evalRes["type"] as? String) == "success",
                   let inner = evalRes["result"] as? [String: Any],
                   (inner["type"] as? String) == "string",
                   let tok = inner["value"] as? String {
                    switch BrowserAuth.classifyToken(tok) {
                    case .account(let email, _):
                        onStatus("Signed in as \(email).")
                        _ = await bidiCall(task: task, id: nextId + 1, method: "browser.close", params: [:])
                        return CaptureOutcome(token: tok, email: email, message: "Signed in as \(email).")
                    case .guest where !notedGuest:
                        notedGuest = true
                        onStatus("Window opened as guest — click Log in inside Firefox to continue.")
                    default:
                        break
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 900_000_000)
        }
        _ = await bidiCall(task: task, id: nextId + 1, method: "browser.close", params: [:])
        return CaptureOutcome(token: nil, email: nil, message: "Timed out waiting for sign-in.")
    }

    private static func bidiCall(task: URLSessionWebSocketTask, id: Int, method: String, params: [String: Any]) async -> [String: Any]? {
        let obj: [String: Any] = ["id": id, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return nil }
        do {
            try await task.send(.string(json))
            for _ in 0..<12 {
                let msg = try await task.receive()
                guard case .string(let text) = msg,
                      let rData = text.data(using: .utf8),
                      let dict = (try? JSONSerialization.jsonObject(with: rData)) as? [String: Any] else {
                    return nil
                }
                if (dict["id"] as? Int) == id { return dict }
            }
        } catch {
            return nil
        }
        return nil
    }
}
