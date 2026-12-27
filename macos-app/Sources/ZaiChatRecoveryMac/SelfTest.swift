// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Comprehensive offline self-test (`--selftest`) verifying every core invariant:
// 1. Origin & JWT boundaries + Snappy decompression
// 2. Safari WebKit store scanner (origin binary check, odd-byte UTF-16LE WAL, decoy isolation, permission guard)
// 3. Vault DAG preservation (alternate regeneration branches) + Revision Diffing ("what changed & when")
// 4. Calendar Time Travel ("On This Day" message timestamps AND "Vault State As Of Day" historical revisions)
// 5. Unified Hybrid Search (SQLite FTS5 keyword + PDF/attachment text + Apple NaturalLanguage/Accelerate semantic search)
// 6. Online/Offline Attachment Registry + Cross-Snapshot Self-Healing + Snapshot SHA-256 Manifest
// 7. Plain-Language Smart Compression + Near-Duplicate Revised Code Collapse + Multi-Chat Merge
// 8. macOS 26 Native AI & Speech framework readiness check

import AppKit
import CoreGraphics
import Darwin
import Foundation
import NaturalLanguage
import PDFKit
import Speech
import SQLite3
import SwiftUI

enum MacVaultSelfTest {
    private static func makeSyntheticJWT(email: String, userId: String = "u-123") -> String {
        func b64url(_ str: String) -> String {
            Data(str.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(b64url(#"{"alg":"HS256","typ":"JWT"}"#)).\(b64url(#"{"email":"\#(email)","id":"\#(userId)"}"#)).c2VsZnRlc3Qtc2lnbmF0dXJlLW5vdC1yZWFs"
    }

    private static func makeWebKitOriginBytes(proto: String, host: String, port: UInt16 = 0, topHost: String? = nil, topProto: String? = nil) -> Data {
        func part(_ s: String) -> [UInt8] {
            [UInt8(s.utf8.count), 0, 0, 0, 1] + Array(s.utf8)
        }
        let portBytes: [UInt8] = port == 0 ? [0] : [1, UInt8(port & 0xff), UInt8((port >> 8) & 0xff)]
        let first = part(proto) + part(host) + portBytes
        let second = part(topProto ?? proto) + part(topHost ?? host) + [0]
        return Data(first + second)
    }

    private static func utf16LEAtOddOffset(_ text: String, offset: Int) -> Data {
        let encoded = text.data(using: .utf16LittleEndian) ?? Data()
        var out = Data(repeating: 0, count: offset)
        out.append(encoded)
        return out
    }

    static func runAll() -> Int {
        var problems: [String] = []
        var report: [String] = []

        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { problems.append(message) }
        }

        // 1. Origin & JWT Boundary Tests + Host-Scoped Redirect Guard
        do {
            check(BrowserAuth.isChatZaiURL("https://chat.z.ai/"), "valid chat.z.ai root rejected")
            check(BrowserAuth.isChatZaiURL("https://chat.z.ai/c/123-abc"), "valid chat URL rejected")
            check(!BrowserAuth.isChatZaiURL("http://chat.z.ai/"), "plain http accepted")
            check(!BrowserAuth.isChatZaiURL("https://chat.z.ai.evil.example/"), "lookalike domain accepted")
            check(!BrowserAuth.isChatZaiURL("https://evil.example/?next=https://chat.z.ai/"), "query mention accepted")
            check(!BrowserAuth.isChatZaiURL("https://accounts.google.com/"), "IdP page accepted")

            let realTok = makeSyntheticJWT(email: "alice@example.invalid")
            let guestTok = makeSyntheticJWT(email: "guest-999@guest.com")
            check(BrowserAuth.classifyToken(realTok) == .account(email: "alice@example.invalid", userId: "u-123"), "account JWT misclassified")
            check(BrowserAuth.classifyToken("\"Bearer \(realTok)\"") == .account(email: "alice@example.invalid", userId: "u-123"), "quoted Bearer JWT not cleaned")
            check(BrowserAuth.classifyToken(guestTok) == .guest(email: "guest-999@guest.com"), "guest JWT not flagged")
            check(BrowserAuth.classifyToken("not-a-jwt") == .invalid, "garbage accepted as JWT")

            let zaiURL = URL(string: "https://chat.z.ai/api/v1/files/f1/content")!
            let cdnURL = URL(string: "https://cdn-media.example.net/f1.pdf")!
            let thirdHopURL = URL(string: "https://attacker.example.org/steal")!
            check(ZaiAPIClient.mayForwardAuth(current: zaiURL, previous: nil, previousWasAuthed: false), "auth denied to chat.z.ai")
            check(ZaiAPIClient.mayForwardAuth(current: cdnURL, previous: zaiURL, previousWasAuthed: true), "1-hop CDN redirect from z.ai lost auth")
            check(!ZaiAPIClient.mayForwardAuth(current: thirdHopURL, previous: cdnURL, previousWasAuthed: true), "auth leaked beyond 1st non-z.ai redirect hop!")

            // Snappy literal + copy roundtrip check
            let sampleSnappy = Data([10, 0x10, 65, 66, 67, 68, 69, 0x11, 0x05]) // len=10, literal "ABCDE", copy len=5 offset=5 -> "ABCDEABCDE"
            let decomp = SnappyReader.decompress(sampleSnappy).flatMap { String(data: $0, encoding: .utf8) }
            check(decomp == "ABCDEABCDE", "Snappy decompressor failed (\(decomp ?? "nil"))")

            report.append("1. boundaries, redirect guard & snappy: OK")
        }

        // 2. Safari WebKit Store + Odd-Byte UTF-16LE WAL + Decoy Isolation + Permission Guard
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("zai-mac-selftest-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        do {
            let safariDir = tempRoot.appendingPathComponent("safari-fixture", isDirectory: true)
            let defDir = safariDir.appendingPathComponent("Default", isDirectory: true)

            for (site, hash) in [("evil.example", "AAAA"), ("chat.z.ai.evil.com", "BBBB")] {
                let d = defDir.appendingPathComponent("\(hash)/\(hash)/LocalStorage", isDirectory: true)
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                try makeWebKitOriginBytes(proto: "https", host: site).write(to: d.deletingLastPathComponent().appendingPathComponent("origin"))
                try utf16LEAtOddOffset(makeSyntheticJWT(email: "decoy@\(site)"), offset: 33).write(to: d.appendingPathComponent("localstorage.sqlite3-wal"))
            }

            let ours = defDir.appendingPathComponent("HASH/HASH/LocalStorage", isDirectory: true)
            try FileManager.default.createDirectory(at: ours, withIntermediateDirectories: true)
            try makeWebKitOriginBytes(proto: "https", host: "chat.z.ai").write(to: ours.deletingLastPathComponent().appendingPathComponent("origin"))
            try Data(repeating: 0, count: 4096).write(to: ours.appendingPathComponent("localstorage.sqlite3"))
            try utf16LEAtOddOffset(makeSyntheticJWT(email: "safari-wal@example.invalid"), offset: 33).write(to: ours.appendingPathComponent("localstorage.sqlite3-wal"))

            var blocked: [String] = []
            let stores = LocalTokenScanner.safariStoreFiles(customRoot: safariDir) { blocked.append($0) }
            var emails: [String] = []
            for (u, lbl) in stores {
                let d = try Data(contentsOf: u)
                emails.append(contentsOf: LocalTokenScanner.scanDataForTokens(d, label: lbl, modifiedAt: Date()).map(\.email))
            }
            check(blocked.isEmpty, "unexpected blocked report on readable fixture")
            check(emails == ["safari-wal@example.invalid"], "Safari WAL odd-byte scan or decoy isolation failed: \(emails)")

            check(LocalTokenScanner.safariOriginFileNamesChatZai(makeWebKitOriginBytes(proto: "https", host: "chat.z.ai")), "valid origin rejected")
            check(!LocalTokenScanner.safariOriginFileNamesChatZai(makeWebKitOriginBytes(proto: "http", host: "chat.z.ai")), "http origin accepted")
            check(!LocalTokenScanner.safariOriginFileNamesChatZai(makeWebKitOriginBytes(proto: "https", host: "chat.z.ai", port: 8443)), "non-default port accepted")
            check(!LocalTokenScanner.safariOriginFileNamesChatZai(makeWebKitOriginBytes(proto: "https", host: "evil.com", topHost: "chat.z.ai")), "cross-site origin accepted")

            // Permission-denied folder must be reported, never thrown
            let lockedDir = defDir.appendingPathComponent("LOCKED", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
            chmod(lockedDir.path, 0)
            var lockedBlocked: [String] = []
            _ = LocalTokenScanner.safariStoreFiles(customRoot: safariDir) { if !lockedBlocked.contains($0) { lockedBlocked.append($0) } }
            chmod(lockedDir.path, S_IRWXU)
            check(lockedBlocked == ["Safari"], "unreadable Safari subfolder not reported as blocked: \(lockedBlocked)")

            report.append("2. safari store (odd-byte WAL + origin + permission guard): OK")
        } catch {
            problems.append("safari test threw: \(error.localizedDescription)")
        }

        // 3, 4, 5, 6 & 7: Vault DAG, Revision Diffs, Calendar Time Travel, Hybrid Search, Self-Healing & Compression
        do {
            let dbURL = tempRoot.appendingPathComponent("vault/library.sqlite")
            let backupsURL = tempRoot.appendingPathComponent("Backups", isDirectory: true)
            let vault = try VaultStore(dbURL: dbURL, backupRootURL: backupsURL)

            // Oct 14, 2026 15:00 UTC & Dec 13, 2026 18:00 UTC & Dec 25, 2026 20:00 UTC
            let oct14Ms: Int64 = 1_791_990_000_000
            let dec13Ms: Int64 = 1_797_184_800_000
            let dec25Ms: Int64 = 1_798_228_800_000

            // Write an offline attachment in Snapshot 1 so we can test extraction + cross-snapshot self-healing
            let snap1Name = "2026-10-14 1500"
            let snap1Dir = backupsURL.appendingPathComponent(snap1Name, isDirectory: true)
            let relAtt = "attachments/chat-001/001_roof_quote.txt"
            let attFile = snap1Dir.appendingPathComponent(relAtt)
            try FileManager.default.createDirectory(at: attFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let quoteBody = "Contractor estimate: cedar shingle roof repair total $8,450 with 15-year warranty."
            try quoteBody.write(to: attFile, atomically: true, encoding: .utf8)
            let quoteBytes = Int64(quoteBody.utf8.count)
            let extracted = AttachmentTextExtractor.extractText(from: attFile, category: .document)

            let attRec = AttachmentRecord(
                id: "chat-001|u1|f-roof|0", chatId: "chat-001", chatTitle: "New Chat",
                messageNodeId: "u1", role: "USER", timestampMs: oct14Ms,
                zFileId: "f-roof", sourceURL: "https://chat.z.ai/api/v1/files/f-roof/content",
                name: "roof_quote.txt", kind: "file", mimeType: "text/plain",
                declaredSize: quoteBytes, actualSize: quoteBytes,
                sha256: VaultStore.sha256File(at: attFile), localRelativePath: relAtt,
                absoluteOverridePath: nil, onlineState: .available, offlineState: .verifiedOnMac,
                extractedText: extracted, lastError: nil
            )

            // Revision 1 (Oct 14): initial 2-turn conversation
            let u1 = MessageNode(
                chatId: "chat-001", nodeId: "u1", parentId: nil, childrenIds: ["a1"],
                role: "USER", timestampMs: oct14Ms,
                text: "Can you review this contractor quote and draft our pricing script?",
                thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                origin: .zaiSync, contentHash: VaultStore.sha256Hex("u1-v1"), attachments: [attRec]
            )
            let a1 = MessageNode(
                chatId: "chat-001", nodeId: "a1", parentId: "u1", childrenIds: [],
                role: "ASSISTANT", timestampMs: oct14Ms + 5_000,
                text: "Initial draft:\n```python\ndef compute_annual_discount(base_price, tier_rate):\n    subtotal = base_price * (1.0 - tier_rate)\n    return round(subtotal, 2)\n```",
                thinking: "Thinking about discount formula...", toolsSummary: "calculator",
                toolCalls: [ToolCallRecord(name: "calculator", argumentsJSON: "{}", resultsJSON: "8450")],
                modelOrProvider: "glm-5", origin: .zaiSync, contentHash: VaultStore.sha256Hex("a1-v1"), attachments: []
            )

            let rev1 = try vault.upsertSessionGraph(
                chatId: "chat-001", accountEmail: "dan@example.invalid", title: "New Chat",
                createdAtMs: oct14Ms, updatedAtMs: oct14Ms + 5_000, capturedAtMs: oct14Ms + 10_000,
                activeLeafId: "a1", nodes: [u1, a1], snapshotFolder: snap1Name
            )
            check(rev1 != nil, "initial revision was not created")

            // Revision 2 (Dec 13): title renamed, a1 regenerated onto sibling branch a1_alt + u2/a2 added with revised code!
            var u1Forked = u1
            u1Forked.childrenIds = ["a1", "a1_alt"]
            let a1Alt = MessageNode(
                chatId: "chat-001", nodeId: "a1_alt", parentId: "u1", childrenIds: ["u2"],
                role: "ASSISTANT", timestampMs: dec13Ms,
                text: "Updated draft with tax:\n```python\ndef compute_annual_discount(base_price, tier_rate, tax_rate=0.08):\n    subtotal = base_price * (1.0 - tier_rate)\n    return round(subtotal * (1.0 + tax_rate), 2)\n```",
                thinking: "Refining the same function with tax_rate...", toolsSummary: "", toolCalls: [],
                modelOrProvider: "glm-5", origin: .zaiSync, contentHash: VaultStore.sha256Hex("a1-alt"), attachments: []
            )
            let u2 = MessageNode(
                chatId: "chat-001", nodeId: "u2", parentId: "a1_alt", childrenIds: [],
                role: "USER", timestampMs: dec13Ms + 2_000,
                text: "Should we lock in the 15-year warranty before winter?",
                thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                origin: .zaiSync, contentHash: VaultStore.sha256Hex("u2"), attachments: []
            )

            let rev2 = try vault.upsertSessionGraph(
                chatId: "chat-001", accountEmail: "dan@example.invalid", title: "Home Roof & Discount Model",
                createdAtMs: oct14Ms, updatedAtMs: dec13Ms + 2_000, capturedAtMs: dec13Ms + 5_000,
                activeLeafId: "u2", nodes: [u1Forked, a1Alt, u2], snapshotFolder: snap1Name
            )
            check(rev2 != nil, "second revision was not created")
            let revsAfter2 = vault.fetchRevisions(chatId: "chat-001")
            check(revsAfter2.count == 2, "expected 2 revisions, got \(revsAfter2.count)")
            check(revsAfter2[0].events.contains(where: { $0.kind == .titleRenamed }), "title rename event missing in diff")
            check(revsAfter2[0].events.contains(where: { $0.kind == .replyRegenerated }), "branch regeneration event missing in diff")

            // Verify abandoned branch `a1` is STILL preserved in DAG and switchable!
            let threadLatest = vault.fetchConversationThread(chatId: "chat-001")
            check(threadLatest.allNodes["a1"] != nil && threadLatest.allNodes["a1_alt"] != nil, "regeneration branch was lost from DAG")

            // Revision 3 (Dec 25): Local follow-up exchange appended non-destructively
            _ = try vault.appendFollowUpExchange(
                chatId: "chat-001", fromParentNodeId: nil,
                userPrompt: "Summarize the warranty terms.",
                assistantReply: "The quote includes a 15-year warranty on cedar shingles for $8,450.",
                providerBadge: "On-Device Mac AI", origin: .localFollowUp
            )
            check(vault.fetchRevisions(chatId: "chat-001").count == 3, "follow-up did not append 3rd revision")
            report.append("3. DAG branches, non-destructive follow-up & revision diffs: OK")

            // 4. Calendar Time Travel ("On This Day" + "Vault State As Of Day")
            let oct14Date = Date(timeIntervalSince1970: Double(oct14Ms) / 1000.0)
            var utcCal = Calendar(identifier: .gregorian)
            utcCal.timeZone = TimeZone(secondsFromGMT: 0)!

            let onOct14 = vault.timeTravelSessions(on: oct14Date, mode: .onThisDay, calendar: utcCal)
            check(onOct14.count == 1 && onOct14[0].jumpToNodeId == "u1", "On This Day lookup failed for Oct 14")

            let asOfOct14 = vault.timeTravelSessions(on: oct14Date, mode: .libraryAsOfDay, calendar: utcCal)
            check(asOfOct14.count == 1 && asOfOct14[0].session.title == "New Chat" && asOfOct14[0].session.messageCount == 2,
                  "Point-in-time Vault State As Of Oct 14 did not reconstruct original title & 2-message state (got \(asOfOct14.first?.session.title ?? "nil"), \(asOfOct14.first?.session.messageCount ?? -1))")
            report.append("4. calendar time travel (activity date + point-in-time state): OK")

            // 5. Hybrid Search (Exact FTS5 + Inside Attachment Text + Semantic Meaning)
            let exactHit = vault.search(query: "8450 cedar shingle")
            check(exactHit.first?.chatId == "chat-001", "attachment text FTS5 search missed roof_quote.txt")

            let codeHit = vault.search(query: "compute_annual_discount")
            check(codeHit.first?.chatId == "chat-001", "code identifier FTS5 search missed chat")

            // Semantic search query with zero lexical overlap ("house roofing repair cost" -> matches "cedar shingle" / "Home Roof")
            let semHit = vault.search(query: "roofing contractor price")
            check(semHit.contains(where: { $0.chatId == "chat-001" }), "hybrid/semantic search missed chat-001")
            report.append("5. hybrid FTS5 + attachment text + semantic vector search: OK")

            // 6. Attachment Lookup for Self-Healing + Snapshot SHA-256 Manifest Verification
            let healCandidate = vault.findExistingVerifiedAttachment(zFileId: "f-roof", name: "roof_quote.txt", declaredSize: quoteBytes)
            check(healCandidate != nil, "cross-snapshot attachment self-healing lookup missed verified copy")

            try SnapshotManifest.writeManifest(for: snap1Dir)
            let verOK = SnapshotManifest.verifyAll(root: backupsURL)
            check(verOK.filesOK == 1 && verOK.filesBad == 0, "snapshot SHA-256 manifest verification failed: \(verOK)")

            // 6b. Startup Snapshot Importer Regression Test (`zai-recovery/3` string tool arguments + NSNull results + nil Optionals)
            // Reproduces the exact `+[NSJSONSerialization dataWithJSONObject:options:error:]` Objective-C abort seen when
            // importing real desktop-app backups whose `tool_calls` store stringified `arguments` or `null` `results`.
            let importSnapDir = backupsURL.appendingPathComponent("2026-12-20 0915", isDirectory: true)
            try FileManager.default.createDirectory(at: importSnapDir, withIntermediateDirectories: true)
            let zaiV3JSON = #"""
            {
              "schema": "zai-recovery/3",
              "id": "chat-import-v3",
              "account_email": "dan@example.invalid",
              "title": "Imported Tool-Call Backup",
              "created_at": 1797750000000,
              "updated_at": 1797750060000,
              "messages": [
                {
                  "id": "im-u1",
                  "role": "USER",
                  "stamp": "2026-12-20 09:15",
                  "text": "Search permit rules",
                  "thinking": "",
                  "tools": ""
                },
                {
                  "id": "im-a1",
                  "role": "ASSISTANT",
                  "stamp": "2026-12-20 09:16",
                  "text": "Checked city permit portal.",
                  "thinking": "Calling search tool",
                  "tools": "web_search; calc",
                  "tool_calls": [
                    { "name": "web_search", "arguments": "{\"query\":\"solar permit\"}", "results": null },
                    { "name": "calc", "arguments": null, "results": 42 },
                    { "name": "json_tool", "arguments": { "city": "SF" }, "results": ["ok", true] }
                  ]
                }
              ]
            }
            """#
            try zaiV3JSON.write(to: importSnapDir.appendingPathComponent("chat-import-v3.json"), atomically: true, encoding: .utf8)

            let treeNullJSON = #"""
            {
              "id": "chat-import-tree",
              "title": "Imported Tree With Nulls",
              "updated_at": 1797750090,
              "chat": {
                "history": {
                  "currentId": null,
                  "messages": {
                    "tn-1": {
                      "id": "tn-1",
                      "role": "assistant",
                      "parentId": null,
                      "timestamp": 1797750090,
                      "content_blocks": [
                        {
                          "type": "tool_calls",
                          "results": null,
                          "content": [
                            { "type": "function", "function": { "name": "lookup", "arguments": null } },
                            { "type": "function", "function": { "name": "fetch", "arguments": "{\"id\":9}" } }
                          ]
                        },
                        { "type": "text", "content": "Tree import survived null & string tool fragments." }
                      ]
                    }
                  }
                }
              }
            }
            """#
            try treeNullJSON.write(to: importSnapDir.appendingPathComponent("chat-import-tree.json"), atomically: true, encoding: .utf8)

            // Verify SafeJSON also handles bridged Swift Optional<String>.none as Any & NaN without ObjC abort
            let nilOpt: String? = nil
            let trickyPayload: [String: Any] = ["opt": nilOpt as Any, "nan": Double.nan, "ok": "yes"]
            let trickyEncoded = try? SafeJSON.encode(trickyPayload)
            check(trickyEncoded != nil, "SafeJSON.encode failed to sanitize bridged Optional.none / Double.nan")

            let importDB = tempRoot.appendingPathComponent("vault/import-check.sqlite")
            let importVault = try VaultStore(dbURL: importDB, backupRootURL: backupsURL)
            let importedCount = importVault.importExistingBackupsIfNeeded()
            check(importedCount == 2, "importExistingBackupsIfNeeded expected 2 imported chats, got \(importedCount)")
            let importedV3Thread = importVault.fetchConversationThread(chatId: "chat-import-v3")
            let importedCalls = importedV3Thread.messages.last?.toolCalls ?? []
            check(importedCalls.count == 3
                  && importedCalls[0].argumentsJSON == #"{"query":"solar permit"}"#
                  && importedCalls[0].resultsJSON == nil
                  && importedCalls[1].resultsJSON == "42",
                  "imported zai-recovery/3 toolCalls mismatch: \(importedCalls)")

            report.append("6. cross-snapshot attachment healing, SHA-256 manifest & backup importer: OK")

            // 7. Plain-Language Smart Compression & Near-Duplicate Code Revision Collapsing
            // Build a conversation containing 2 revised versions of `compute_annual_discount` -> older draft must collapse!
            let compMessages = [u1, a1, a1Alt, u2]
            let src = ConversationCompactor.SourceChat(id: "chat-001", title: "Home Roof & Discount Model", updatedText: "2026-12-13", messages: compMessages)
            var opts = CompactOptions()
            opts.level = .keyTakeaways
            opts.collapseOlderDrafts = true
            let comp = ConversationCompactor.compact(sources: [src], options: opts)
            check(comp.collapsedDraftCount == 1, "expected 1 older revised code draft collapsed, got \(comp.collapsedDraftCount)")
            check(comp.markdown.contains("tax_rate=0.08"), "latest code version lost during compression")
            check(comp.markdown.contains("15-year warranty before winter"), "trailing unanswered question lost during compression")
            check(comp.markdown.contains("roof_quote.txt"), "attachment reference & excerpt missing from compacted brief")

            // Fence splitting regression check (leading fence must NOT invert prose & code!)
            let leadingFence = "```swift\nlet x = 1\n```\nPlain prose after code."
            let segs = ConversationCompactor.splitMarkdownSegments(leadingFence)
            check(segs.count == 2 && segs[0].isCode == true && segs[1].isCode == false,
                  "leading code fence inverted code vs prose segments!")
            report.append("7. smart compression, draft deduplication & fence parser: OK")

            _ = dec25Ms

            // 8. Cherry-Pick Basket, Real Multimodal Photo & PDF Preparation, and Cross-Provider Peer Review
            let samplePhotoURL = tempRoot.appendingPathComponent("sample_chart.png")
            let imgSize = NSSize(width: 240, height: 160)
            let nsImg = NSImage(size: imgSize)
            nsImg.lockFocus()
            NSColor.systemBlue.setFill()
            NSBezierPath(rect: NSRect(origin: .zero, size: imgSize)).fill()
            nsImg.unlockFocus()
            if let tiff = nsImg.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let pngData = rep.representation(using: .png, properties: [:]) {
                try pngData.write(to: samplePhotoURL)
            }

            let samplePDFURL = tempRoot.appendingPathComponent("sample_invoice.pdf")
            var mediaBox = CGRect(x: 0, y: 0, width: 500, height: 400)
            if let pdfCtx = CGContext(samplePDFURL as CFURL, mediaBox: &mediaBox, nil) {
                pdfCtx.beginPDFPage(nil)
                let gfx = NSGraphicsContext(cgContext: pdfCtx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = gfx
                let invoiceStr = "Invoice #2026-99 Total $4,200 Net-30" as NSString
                invoiceStr.draw(at: NSPoint(x: 40, y: 320), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 18),
                    .foregroundColor: NSColor.black
                ])
                NSGraphicsContext.restoreGraphicsState()
                pdfCtx.endPDFPage()
                pdfCtx.closePDF()
            }

            let prepPhoto = MultimodalAttachmentPreparer.prepareFile(at: samplePhotoURL)
            check(prepPhoto?.category == .image && (prepPhoto?.jpegBase64?.count ?? 0) > 100,
                  "multimodal photo preparation failed to produce JPEG base64")

            let prepPDF = MultimodalAttachmentPreparer.prepareFile(at: samplePDFURL)
            check(prepPDF?.mimeType == "application/pdf" && (prepPDF?.pdfBase64?.count ?? 0) > 100,
                  "multimodal PDF preparation failed to produce native PDF base64")
            check((prepPDF?.renderedPDFPageJPEGsBase64.count ?? 0) == 1,
                  "multimodal PDF preparation failed to render visual PDF page JPEG")
            check(prepPDF?.extractedText?.contains("4,200") == true,
                  "PDFKit text extraction missed invoice text (\(prepPDF?.extractedText ?? "nil"))")

            // Reviewer suggestion must pick a DIFFERENT provider than the original author
            let altFromGLM = FollowUpService.suggestReviewerProvider(for: "glm-5", preferred: .zaiAPI)
            check(altFromGLM != .zaiAPI && altFromGLM != .zaiWeb,
                  "suggestReviewerProvider did not pick an independent provider for glm-5: \(altFromGLM)")
            let altFromMac = FollowUpService.suggestReviewerProvider(for: "On-Device Mac AI", preferred: .appleLocal)
            check(altFromMac != .appleLocal,
                  "suggestReviewerProvider picked same On-Device Mac AI to review itself")

            // Assemble Cherry-Pick Basket across messages + code + PDF + photo, synthesize session, and attach Peer Review
            MainActor.assumeIsolated {
                let uiState = WorkspaceAppState(vault: vault)
                uiState.toggleMessageInBasket(u1, chatTitle: "Home Roof & Discount Model")
                uiState.addCodeSnippetToBasket(chatId: "chat-001", chatTitle: "Home Roof & Discount Model", nodeId: "a1_alt", language: "python", code: "return round(subtotal, 2)")
                uiState.addLocalFilesToBasket([samplePhotoURL, samplePDFURL])
                check(uiState.cherryPickBasket.count >= 4, "cherryPickBasket missing expected items (\(uiState.cherryPickBasket.count))")

                let assembled = CherryPickAssembler.assemble(items: uiState.cherryPickBasket, vault: vault)
                check(assembled.contextMarkdown.contains("Home Roof & Discount Model"), "assembled cherry-pick context lost source attribution")
                check(assembled.preparedFiles.count >= 2, "assembled cherry-pick missed prepared photo/PDF files")
                check(assembled.sourceRefs.contains(where: { $0.tag == "S1" && $0.originSpeaker == "You" }),
                      "assembled cherry-pick missing [S1] speaker provenance tag")
                check(assembled.sourceRefs.contains(where: { $0.kind == .pdf && $0.label == "sample_invoice.pdf" }),
                      "assembled cherry-pick missing PDF [F#] provenance ref")

                let primaryAnswer = "Based on your roof quote [S1, F1], the total is $8,450, whereas sample_invoice.pdf shows a $4,200 Net-30 deposit [F3]."
                let primaryProv = ProvenanceAnalyzer.buildProvenance(
                    providerBadge: "Z.ai (glm-4v-plus)",
                    replyText: primaryAnswer,
                    sources: assembled.sourceRefs
                )
                check(!primaryProv.attributions.isEmpty && primaryProv.attributions[0].citedTags.contains("S1"),
                      "ProvenanceAnalyzer failed to map inline [S1] citation to claim")

                let reviewAnswer = "Reviewing Z.ai's answer [R1] against Invoice #2026-99 ($4,200 Net-30), $4,200 is 49.7% of $8,450 ($25 short of 50%)."
                let r1Ref = ContextSourceRef(
                    tag: "R1", kind: .reviewedResponse, label: "Response by Z.ai (glm-4v-plus)",
                    originSpeaker: "Z.ai (glm-4v-plus)", sourceChatId: nil, sourceChatTitle: nil,
                    sourceNodeId: nil, excerptPreview: primaryAnswer, localFilePath: nil
                )
                let reviewProv = ProvenanceAnalyzer.buildProvenance(
                    providerBadge: "Claude (claude-sonnet-4-5)",
                    reviewedProvider: "Z.ai (glm-4v-plus)",
                    reviewFocus: PeerReviewFocus.accuracyAndBlindSpots.rawValue,
                    replyText: reviewAnswer,
                    sources: [r1Ref] + assembled.sourceRefs
                )
                check(reviewProv.reviewedProvider == "Z.ai (glm-4v-plus)" && reviewProv.attributions.first?.citedTags.contains("R1") == true,
                      "ProvenanceAnalyzer failed to map [R1] reviewed-provider attribution")

                if let synthId = try? vault.createCherryPickedSession(
                    title: "Combined Roof & Invoice Check",
                    assembledContextMarkdown: assembled.contextMarkdown,
                    userQuestion: "Compare the $8,450 roof quote against the $4,200 invoice.",
                    assistantReply: primaryAnswer,
                    providerBadge: "Z.ai (glm-4v-plus)",
                    attachments: assembled.attachmentRecords,
                    provenance: primaryProv
                ) {
                    _ = try? vault.appendFollowUpExchange(
                        chatId: synthId,
                        fromParentNodeId: nil,
                        userPrompt: "Second opinion request (Check Accuracy & Blind Spots):",
                        assistantReply: reviewAnswer,
                        providerBadge: "Claude (claude-sonnet-4-5) · Reviewing Z.ai (glm-4v-plus)",
                        origin: .peerReview,
                        provenance: reviewProv
                    )
                    let synthThread = vault.fetchConversationThread(chatId: synthId)
                    let persistedReplies = synthThread.messages.filter { !$0.isUser }
                    check(persistedReplies.count == 2
                          && persistedReplies[0].provenance?.providerName == "Z.ai (glm-4v-plus)"
                          && persistedReplies[1].provenance?.reviewedProvider == "Z.ai (glm-4v-plus)",
                          "SQLite round-trip lost ResponseProvenance on saved messages")

                    let synthRevs = vault.fetchRevisions(chatId: synthId)
                    check(synthRevs.count == 2 && synthRevs[0].events.contains(where: { $0.kind == .peerReviewAdded }),
                          "peer review did not record a peerReviewAdded revision")
                    let invoiceSearch = vault.search(query: "4200 Net-30")
                    check(invoiceSearch.contains(where: { $0.chatId == synthId }),
                          "PDF text attached to cherry-picked session was not indexed in FTS5 search")
                } else {
                    problems.append("createCherryPickedSession failed")
                }

                // 9. SwiftUI View Hosting & Navigation State Smoke Test (incl. Workbench & Peer Review Sheets!)
                uiState.reloadVaultMetadata()
                check(uiState.allSessions.count == 2, "WorkspaceAppState expected 2 sessions after cherry-pick save")

                for dest in [SidebarDestination.allChats, .pinned, .withFiles, .needsRepair, .allAttachmentsLibrary] {
                    uiState.sidebarSelection = dest
                    _ = uiState.displayedSessions
                }
                uiState.sidebarSelection = .allChats

                let host = NSHostingView(rootView: RootWorkspaceView(state: uiState).frame(width: 1200, height: 760))
                host.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
                host.layoutSubtreeIfNeeded()
                check(host.bounds.width == 1200 && host.bounds.height == 760, "RootWorkspaceView failed layout")

                let wbHost = NSHostingView(rootView: CherryPickWorkbenchSheet(state: uiState))
                wbHost.frame = NSRect(x: 0, y: 0, width: 920, height: 640)
                wbHost.layoutSubtreeIfNeeded()
                check(wbHost.bounds.width == 920 && wbHost.bounds.height == 640, "CherryPickWorkbenchSheet failed layout")

                let target = PeerReviewTarget(
                    chatId: "chat-001", chatTitle: "Home Roof & Discount Model",
                    questionNode: u1, assistantNode: a1Alt, relatedAttachments: [attRec]
                )
                let prHost = NSHostingView(rootView: PeerReviewSheet(state: uiState, target: target))
                prHost.frame = NSRect(x: 0, y: 0, width: 650, height: 560)
                prHost.layoutSubtreeIfNeeded()
                check(prHost.bounds.height == 560, "PeerReviewSheet failed layout")

                if let sess = uiState.allSessions.first {
                    let compactHost = NSHostingView(rootView: CompactConversationSheet(state: uiState, sessions: [sess]))
                    compactHost.frame = NSRect(x: 0, y: 0, width: 680, height: 420)
                    compactHost.layoutSubtreeIfNeeded()
                    check(compactHost.bounds.height == 420, "CompactConversationSheet failed layout")
                }

                let qrImg = QRCodeGenerator.makeQRImage(from: PhonePairingConfig.generateDefault().pairingURLString)
                check(qrImg != nil, "CoreImage QR pairing code generator returned nil")

                // 9b. Multi-Display Discovery, Multi-Camera Discovery, Region Crop/Markup & Blank Visual Query Session
                let displays = MacScreenCaptureService.connectedDisplays()
                if !displays.isEmpty {
                    check(displays[0].pixelWidth > 0 && displays[0].pixelHeight > 0 && !displays[0].name.isEmpty,
                          "connectedDisplays returned invalid dimensions/name: \(displays[0])")
                }
                let cameras = MacCameraController.discoverAllCameras()
                for cam in cameras {
                    check(!cam.id.isEmpty && !cam.name.isEmpty, "discovered camera had empty id/name")
                }

                // Create a 400x300 synthetic display screenshot, crop 50%x50% -> 200x150, rotate 90° -> 150x200, add red highlight
                let rawCapImg = NSImage(size: NSSize(width: 400, height: 300))
                rawCapImg.lockFocus()
                NSColor.white.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 400, height: 300)).fill()
                ("Display Alert E-409" as NSString).draw(at: NSPoint(x: 24, y: 220), withAttributes: [
                    .font: NSFont.boldSystemFont(ofSize: 22),
                    .foregroundColor: NSColor.black
                ])
                rawCapImg.unlockFocus()
                if let tiff = rawCapImg.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let rawCG = rep.cgImage,
                   let savedScreenURL = try? VaultCaptureStore.savePNG(rawCG, prefix: "Screen Selection", under: backupsURL) {
                    let editedURL = VaultCaptureStore.makeCaptureFileURL(prefix: "Edited Screen", ext: "png", under: backupsURL)
                    try? ImageRegionEditor.renderEditedImage(
                        sourceURL: savedScreenURL,
                        cropNormalizedTopLeft: CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5),
                        quarterTurnsClockwise: 1,
                        flipHorizontal: false,
                        highlightBoxesTopLeft: [CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4)],
                        outputURL: editedURL
                    )
                    let expectedW = rawCG.height / 2
                    let expectedH = rawCG.width / 2
                    let dims = VaultCaptureStore.imagePixelDimensions(at: editedURL)
                    check(dims?.width == expectedW && dims?.height == expectedH,
                          "ImageRegionEditor crop+rotate expected \(expectedW)x\(expectedH), got \(String(describing: dims))")

                    let cropHost = NSHostingView(rootView: ImageCropAndMarkupSheet(
                        sourceURL: savedScreenURL,
                        backupRoot: backupsURL,
                        onSaveEdited: { _ in }
                    ))
                    cropHost.frame = NSRect(x: 0, y: 0, width: 780, height: 560)
                    cropHost.layoutSubtreeIfNeeded()
                    check(cropHost.bounds.width == 780, "ImageCropAndMarkupSheet failed layout")

                    // Verify starting a brand-new visual query session with a captured screenshot
                    uiState.activeSessionId = nil
                    uiState.allSessions = []
                    uiState.attachCapturedMedia([savedScreenURL], to: .activeQueryComposer)
                    check(uiState.activeSessionId != nil && uiState.attachedFollowUpFiles.contains(savedScreenURL),
                          "attachCapturedMedia did not auto-create & attach to a fresh local visual query session")
                    if let visualChatId = uiState.activeSessionId,
                       let prep = MultimodalAttachmentPreparer.prepareFile(at: savedScreenURL) {
                        let att = AttachmentRecord(
                            id: "cap-1", chatId: visualChatId, chatTitle: "New Visual Query",
                            messageNodeId: "", role: "USER", timestampMs: dec25Ms,
                            zFileId: nil, sourceURL: nil, name: savedScreenURL.lastPathComponent,
                            kind: "image", mimeType: "image/jpeg", declaredSize: prep.fileSize,
                            actualSize: prep.fileSize, sha256: VaultStore.sha256File(at: savedScreenURL),
                            localRelativePath: nil, absoluteOverridePath: savedScreenURL.path,
                            onlineState: .localOnly, offlineState: .userLinked,
                            extractedText: prep.extractedText, lastError: nil
                        )
                        _ = try? vault.appendFollowUpExchange(
                            chatId: visualChatId,
                            fromParentNodeId: nil,
                            userPrompt: "What does error E-409 on my display mean?",
                            assistantReply: "Error E-409 [F1] indicates a transient sync conflict.",
                            providerBadge: "On-Device Mac AI",
                            extraAttachments: [att]
                        )
                        let updatedVisual = vault.fetchSession(id: visualChatId)
                        check(updatedVisual?.title == "What does error E-409 on my display mean?"
                              && updatedVisual?.savedAttachmentCount == 1,
                              "visual query session failed auto-title or attachment count: \(String(describing: updatedVisual))")
                    }
                } else {
                    problems.append("VaultCaptureStore.savePNG failed during selftest")
                }
            }
            report.append("8. cherry-pick basket, multimodal photo/PDF prep & peer-review revision: OK")
            report.append("9. SwiftUI workspace, workbench, screen/camera capture & crop smoke: OK")

            // 11. ZCode Live Store Import (Online Backup API + Subagents + Todos + Artifacts + Secret Blocklist) & .zcodetransfer Export/Re-Import
            let fakeZCodeRoot = tempRoot.appendingPathComponent("dot-zcode", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeZCodeRoot.appendingPathComponent("v2"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fakeZCodeRoot.appendingPathComponent("cli/db"), withIntermediateDirectories: true)
            let artDir = fakeZCodeRoot.appendingPathComponent("cli/artifacts/sess_t1", isDirectory: true)
            try FileManager.default.createDirectory(at: artDir, withIntermediateDirectories: true)
            try Data("Architecture spec: payment webhook idempotency key.".utf8).write(to: artDir.appendingPathComponent("webhook_spec.md"))
            // Plant a secret file that MUST be blocked by `isExcludedSecretPath`
            try Data("{\"secret\":\"TOP_SECRET_TOKEN\"}".utf8).write(to: artDir.appendingPathComponent("credentials.json"))

            let idxDBPath = fakeZCodeRoot.appendingPathComponent("v2/tasks-index.sqlite").path
            var idxHandle: OpaquePointer?
            if sqlite3_open_v2(idxDBPath, &idxHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let ih = idxHandle {
                _ = sqlite3_exec(ih, """
                    PRAGMA journal_mode = WAL;
                    CREATE TABLE projects (project_id TEXT PRIMARY KEY, host_id TEXT, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, created_at INTEGER, updated_at INTEGER);
                    CREATE TABLE project_roots (project_id TEXT, root_path TEXT, position INTEGER, is_primary INTEGER);
                    CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, workspace_identity TEXT, task_id TEXT, title TEXT, task_status TEXT, mode TEXT, model TEXT, created_at INTEGER, updated_at INTEGER, pinned INTEGER, archived INTEGER, deleted INTEGER, cli_deleted INTEGER, host_id TEXT, root_path TEXT, project_id TEXT, meta_json TEXT);
                    INSERT INTO projects VALUES ('p-shop', 'local', 'shop-api', 0, 1, 0, 1791990000000, 1797184800000);
                    INSERT INTO project_roots VALUES ('p-shop', '/tmp/shop-api', 0, 1);
                    INSERT INTO tasks VALUES ('/tmp/shop-api', '/tmp/shop-api', NULL, 'sess_t1', 'Webhook Idempotency Task', 'running', 'build', 'glm-5', 1791990000000, 1797184800000, 1, 0, 0, 0, 'local', '/tmp/shop-api', 'p-shop', '{}');
                    """, nil, nil, nil)
                sqlite3_close(ih)
            }

            let cliDBPath = fakeZCodeRoot.appendingPathComponent("cli/db/db.sqlite").path
            var cliHandle: OpaquePointer?
            if sqlite3_open_v2(cliDBPath, &cliHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let ch = cliHandle {
                _ = sqlite3_exec(ch, """
                    PRAGMA journal_mode = WAL;
                    CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT, directory TEXT, title TEXT, version TEXT, summary_additions INTEGER, summary_deletions INTEGER, summary_files INTEGER, summary_diffs TEXT, time_created INTEGER, time_updated INTEGER, time_deleted INTEGER);
                    CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                    CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                    CREATE TABLE todo (session_id TEXT, content TEXT, status TEXT, priority TEXT, position INTEGER, time_created INTEGER, time_updated INTEGER);
                    INSERT INTO session VALUES ('sess_t1', 'p-shop', NULL, 'sess_t1', '/tmp/shop-api', 'Webhook Idempotency Task', '1.0', 42, 7, 2, '+idempotency', 1791990000000, 1797184800000, NULL);
                    INSERT INTO session VALUES ('sess_sub_1', 'p-shop', 'sess_t1', 'sess_sub_1', '/tmp/shop-api', 'Audit Worker', '1.0', NULL, NULL, NULL, NULL, 1791990001000, 1797184801000, NULL);
                    INSERT INTO message VALUES ('m_u', 'sess_t1', 1791990000000, 1791990000000, '{"role":"user"}', 0);
                    INSERT INTO part VALUES ('p_u', 'm_u', 'sess_t1', 1791990000000, 1791990000000, '{"type":"text","text":"Design idempotent webhook handler"}', 0);
                    INSERT INTO message VALUES ('m_a', 'sess_t1', 1791990002000, 1791990002000, '{"role":"assistant","model":"glm-5"}', 1);
                    INSERT INTO part VALUES ('p_a', 'm_a', 'sess_t1', 1791990002000, 1791990002000, '{"type":"text","text":"Implemented SHA-256 event deduplication."}', 0);
                    INSERT INTO message VALUES ('m_sub', 'sess_sub_1', 1791990003000, 1791990003000, '{"role":"assistant"}', 0);
                    INSERT INTO part VALUES ('p_sub', 'm_sub', 'sess_sub_1', 1791990003000, 1791990003000, '{"type":"text","text":"Verified unique index on webhook_events."}', 0);
                    INSERT INTO todo VALUES ('sess_t1', 'Add unique constraint', 'completed', 'high', 0, 1791990000000, 1797184800000);
                    """, nil, nil, nil)
                sqlite3_close(ch)
            }

            let zImport = try ZCodeVaultManager.importFromLiveStore(dataRoot: fakeZCodeRoot, into: vault)
            check(zImport.importedProjects == 1 && zImport.importedTasks == 1 && zImport.importedSubagents == 1,
                  "ZCode live import counts unexpected: \(zImport)")
            let zAtts = vault.fetchAttachments(chatId: "zcode:sess_t1")
            check(zAtts.count == 1 && zAtts.first?.name == "webhook_spec.md",
                  "ZCode attachment import or secret blocklist failed: \(zAtts.map(\.name))")
            check(!vault.search(query: "idempotency").filter { $0.chatId == "zcode:sess_t1" }.isEmpty,
                  "ZCode imported artifact/message was not indexed in FTS5 search")

            // Round-trip export from Vault to `.zcodetransfer` and re-import into a fresh Vault!
            let transferFileURL = tempRoot.appendingPathComponent("ZCode Transfer 2026-12-25.zcodetransfer")
            let zExport = try ZCodeVaultManager.exportVaultZCodeProjects(from: vault, to: transferFileURL, bundleAttachments: true)
            check(zExport.projectCount == 1 && zExport.taskCount == 1 && zExport.bundledAttachmentCount == 1,
                  "ZCode .zcodetransfer export failed: \(zExport)")
            let vault2 = try VaultStore(
                dbURL: tempRoot.appendingPathComponent("vault2.sqlite"),
                backupRootURL: tempRoot.appendingPathComponent("Backups2", isDirectory: true)
            )
            let zReimport = try ZCodeVaultManager.importFromArchiveOrDirectory(at: transferFileURL, into: vault2)
            check(zReimport.importedProjects == 1 && zReimport.importedTasks == 1 && zReimport.importedAttachments == 1,
                  "ZCode .zcodetransfer roundtrip import failed: \(zReimport)")
            report.append("11. ZCode live SQLite online-backup import, subagents, todos, secret blocklist & .zcodetransfer export/import: OK")

            // 12. Gemini Key Auto-Detect + Takeout .zip + Google AI Studio Sync + Web Sync
            let sampleClip = "Copied key: AIzaSyD1234567890abcdefghijklmnopqrstuvwx from AI Studio"
            check(GeminiKeyHelper.extractGeminiKey(from: sampleClip) == "AIzaSyD1234567890abcdefghijklmnopqrstuvwx",
                  "GeminiKeyHelper failed to detect AIza key from clipboard string")

            var takeoutZip = VaultZipArchive.Writer()
            let takeoutJSON = """
            [
              {
                "header": "Gemini Apps",
                "title": "Prompted Compare solar battery warranties",
                "time": "2026-11-05T14:20:00.000Z",
                "safeHtmlItem": [{"html": "<p>LFP batteries typically carry a 10-year warranty.</p>"}],
                "attachments": [{"name": "solar_spec.txt"}]
              }
            ]
            """
            takeoutZip.add(entryPath: "Takeout/My Activity/Gemini Apps/MyActivity.json", data: Data(takeoutJSON.utf8))
            takeoutZip.add(entryPath: "Takeout/My Activity/Gemini Apps/solar_spec.txt", data: Data("Solar LFP 6000 cycles.".utf8))
            let takeoutZipURL = tempRoot.appendingPathComponent("takeout-gemini.zip")
            try takeoutZip.finish().write(to: takeoutZipURL)
            let gTakeout = try GeminiVaultImporter.importTakeoutOrExport(at: takeoutZipURL, into: vault)
            check(gTakeout.importedChats == 1 && gTakeout.importedAttachments == 1,
                  "Gemini Takeout .zip import failed: \(gTakeout)")

            let aiStudioDir = tempRoot.appendingPathComponent("Google AI Studio", isDirectory: true)
            try FileManager.default.createDirectory(at: aiStudioDir, withIntermediateDirectories: true)
            let aiStudioPrompt = """
            {
              "runSettings": {"model": "models/gemini-2.5-pro"},
              "chunkedPrompt": {
                "chunks": [
                  {"role": "user", "text": "Summarize quarterly churn drivers"},
                  {"role": "model", "isThought": true, "text": "Checking cohort retention tables..."},
                  {"role": "model", "text": "Annual plans reduced churn by 38%."}
                ]
              }
            }
            """
            try Data(aiStudioPrompt.utf8).write(to: aiStudioDir.appendingPathComponent("Quarterly Churn Analysis"))
            let gStudio = try GeminiVaultImporter.importAIStudioFolder(at: aiStudioDir, into: vault)
            check(gStudio.importedChats == 1 && gStudio.importedMessages == 2,
                  "Google AI Studio folder sync failed: \(gStudio)")

            let gWebId = try GeminiVaultImporter.saveWebSyncedThread(
                geminiThreadId: "abc123web",
                title: "Weekend Kyoto Itinerary",
                turns: [("USER", "Plan 2 days in Kyoto"), ("ASSISTANT", "Day 1: Fushimi Inari & Kiyomizu-dera.")],
                into: vault
            )
            check(gWebId == "gemini:abc123web", "Gemini live web thread save failed")
            report.append("12. Gemini 2-click key detector, Takeout .zip, AI Studio folder & live Web sync: OK")

            // 13. In-App Concierge (Guide Mode vs Drive App Mode + Tier-3 Confirmation Gate + 1-Click Undo) & Left-Panel Calendar UI
            MainActor.assumeIsolated {
                let st = WorkspaceAppState(vault: vault)
                let guideReply = ConciergeBrain.plan(userUtterance: "How do I use Gemini without an API key?", driveAppEnabled: false)
                check(guideReply.action == .openGeminiSetup, "Concierge failed to suggest Gemini setup")

                let redReply = ConciergeBrain.plan(userUtterance: "Ask AI summarize all deadlines", driveAppEnabled: true)
                check(redReply.action?.safetyTier == .redConfirmExternal, "Concierge external send must require Tier-3 confirmation")

                st.conciergeDriveEnabled = true
                let yestPlan = ConciergeBrain.plan(userUtterance: "Show chats from yesterday", driveAppEnabled: true)
                if let act = yestPlan.action {
                    st.executeConciergeAction(act)
                }
                check(st.timeTravelDate != nil && !st.conciergeUndoStack.isEmpty, "Concierge failed to drive left-panel Calendar date")
                st.undoLastConciergeAction()
                check(st.timeTravelDate == nil, "Concierge 1-click Undo failed to restore prior Calendar state")

                // Host RootWorkspaceView with new Left-Panel Calendar + ZCode Projects + Concierge
                let rootHost = NSHostingView(rootView: RootWorkspaceView(state: st))
                rootHost.frame = NSRect(x: 0, y: 0, width: 1220, height: 780)
                rootHost.layoutSubtreeIfNeeded()
                check(rootHost.bounds.width == 1220, "Updated RootWorkspaceView with left-panel Calendar failed layout")
            }
            report.append("13. In-app Concierge (Guide + Drive App + Tier-3 Gate + Undo) & Left-Panel Calendar: OK")

            // 14. Message-Level Search, "What I Said" Filter, Photo/PDF Transcription & Persistent Saved Clips
            do {
                // Generate a high-contrast PNG photo with text so real Vision OCR transcribes it
                let photoURL = backupsURL.appendingPathComponent("clip_receipt_photo.png")
                let photoImg = NSImage(size: NSSize(width: 900, height: 260))
                photoImg.lockFocus()
                NSColor.white.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 900, height: 260)).fill()
                ("RECEIPT 9042 TOTAL 675 DOLLARS" as NSString).draw(at: NSPoint(x: 40, y: 110), withAttributes: [
                    .font: NSFont.boldSystemFont(ofSize: 42),
                    .foregroundColor: NSColor.black
                ])
                photoImg.unlockFocus()
                if let tiff = photoImg.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let pngData = rep.representation(using: .png, properties: [:]) {
                    try pngData.write(to: photoURL)
                }

                // Generate a native-text PDF attachment
                let pdfURL = backupsURL.appendingPathComponent("solar_contract_8841.pdf")
                let pdfPageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
                if let ctx = CGContext(pdfURL as CFURL, mediaBox: nil, nil) {
                    var mediaBox = pdfPageRect
                    ctx.beginPage(mediaBox: &mediaBox)
                    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = nsCtx
                    ("Contract 8841: Solar panel array total $14,900 with 25-year output guarantee." as NSString).draw(
                        in: NSRect(x: 48, y: 660, width: 510, height: 90),
                        withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black]
                    )
                    NSGraphicsContext.restoreGraphicsState()
                    ctx.endPage()
                    ctx.closePDF()
                }

                // Generate a scanned (image-only) PDF to verify PDFKit -> Vision OCR fallback!
                let scannedPDFURL = backupsURL.appendingPathComponent("scanned_warranty_7712.pdf")
                let scanPageImg = NSImage(size: NSSize(width: 900, height: 260))
                scanPageImg.lockFocus()
                NSColor.white.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 900, height: 260)).fill()
                ("WARRANTY 7712 VALID 2036" as NSString).draw(at: NSPoint(x: 40, y: 110), withAttributes: [
                    .font: NSFont.boldSystemFont(ofSize: 44),
                    .foregroundColor: NSColor.black
                ])
                scanPageImg.unlockFocus()
                if let scanTiff = scanPageImg.tiffRepresentation,
                   let scanRep = NSBitmapImageRep(data: scanTiff),
                   let scanCG = scanRep.cgImage,
                   let pdfCtx = CGContext(scannedPDFURL as CFURL, mediaBox: nil, nil) {
                    var box = CGRect(x: 0, y: 0, width: 900, height: 260)
                    pdfCtx.beginPage(mediaBox: &box)
                    pdfCtx.draw(scanCG, in: box)
                    pdfCtx.endPage()
                    pdfCtx.closePDF()
                }

                let scannedOCR = AttachmentTextExtractor.extractText(from: scannedPDFURL, category: .document, highAccuracyOCR: true) ?? ""
                check(scannedOCR.contains("7712") || scannedOCR.uppercased().contains("WARRANTY"),
                      "Scanned image-only PDF Vision OCR fallback missed text: '\(scannedOCR)'")

                // Create a conversation with 2 separate USER turns mentioning "solar", 1 ASSISTANT reply mentioning "solar",
                // and BOTH the photo and native PDF attached to USER turns (initially with nil extractedText to test on-save transcription!)
                let cId = "chat-clip-solar"
                let clipPhotoAtt = AttachmentRecord(
                    id: "att-clip-photo", chatId: cId, chatTitle: "Solar Array Planning",
                    messageNodeId: "su1", role: "USER", timestampMs: dec25Ms + 1000,
                    zFileId: nil, sourceURL: nil, name: "clip_receipt_photo.png",
                    kind: "image", mimeType: "image/png",
                    declaredSize: 0, actualSize: 0, sha256: VaultStore.sha256File(at: photoURL),
                    localRelativePath: nil, absoluteOverridePath: photoURL.path,
                    onlineState: .localOnly, offlineState: .verifiedOnMac,
                    extractedText: nil, lastError: nil
                )
                let clipPDFAtt = AttachmentRecord(
                    id: "att-clip-pdf", chatId: cId, chatTitle: "Solar Array Planning",
                    messageNodeId: "su2", role: "USER", timestampMs: dec25Ms + 3000,
                    zFileId: nil, sourceURL: nil, name: "solar_contract_8841.pdf",
                    kind: "file", mimeType: "application/pdf",
                    declaredSize: 0, actualSize: 0, sha256: VaultStore.sha256File(at: pdfURL),
                    localRelativePath: nil, absoluteOverridePath: pdfURL.path,
                    onlineState: .localOnly, offlineState: .verifiedOnMac,
                    extractedText: nil, lastError: nil
                )
                let su1 = MessageNode(
                    chatId: cId, nodeId: "su1", parentId: nil, childrenIds: ["sa1"],
                    role: "USER", timestampMs: dec25Ms + 1000,
                    text: "Here is my solar deposit receipt photo; email me at alice@example.com with sk-secretkey1234567890abcdef and check /Users/alice/solar.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("su1"),
                    attachments: [clipPhotoAtt]
                )
                let sa1 = MessageNode(
                    chatId: cId, nodeId: "sa1", parentId: "su1", childrenIds: ["su2"],
                    role: "ASSISTANT", timestampMs: dec25Ms + 2000,
                    text: "Your solar deposit looks clear. Upload the solar contract PDF next.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "glm-5",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("sa1"),
                    attachments: []
                )
                let su2 = MessageNode(
                    chatId: cId, nodeId: "su2", parentId: "sa1", childrenIds: [],
                    role: "USER", timestampMs: dec25Ms + 3000,
                    text: "Attached the solar contract PDF — I want to keep total solar cost under $15k.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("su2"),
                    attachments: [clipPDFAtt]
                )
                try vault.upsertSessionGraph(
                    chatId: cId, accountEmail: "alice@example.invalid", title: "Solar Array Planning",
                    createdAtMs: dec25Ms + 1000, updatedAtMs: dec25Ms + 3000, capturedAtMs: dec25Ms + 3000,
                    activeLeafId: "su2", nodes: [su1, sa1, su2], snapshotFolder: nil, sourceKind: .zai
                )

                // Test message-level searchHits with speaker filtering
                var userOnlyFilter = SearchFilter()
                userOnlyFilter.speaker = .userOnly
                let userHits = vault.searchHits(query: "solar", filter: userOnlyFilter)
                let solarUserHits = userHits.filter { $0.chatId == cId }
                check(solarUserHits.count == 2 && solarUserHits.allSatisfy(\.isUserMessage),
                      "userOnly searchHits should return BOTH user messages from same chat (got \(solarUserHits.count))")

                var aiOnlyFilter = SearchFilter()
                aiOnlyFilter.speaker = .assistantOnly
                let aiHits = vault.searchHits(query: "solar", filter: aiOnlyFilter).filter { $0.chatId == cId }
                check(aiHits.count == 1 && !aiHits[0].isUserMessage,
                      "assistantOnly searchHits should return only the assistant reply (got \(aiHits.count))")

                let turnCtx = vault.fetchTurnContext(chatId: cId, nodeId: "su1")
                check(turnCtx.node?.nodeId == "su1" && turnCtx.firstReply?.nodeId == "sa1",
                      "fetchTurnContext failed to resolve surrounding reply")

                // Save found USER items + attached photo & PDF (with automatic transcription + durable copy!) as a persistent Clip
                var savedClipId = ""
                MainActor.assumeIsolated {
                    let clipState = WorkspaceAppState(vault: vault)
                    let created = clipState.createAndSaveClip(
                        title: "Solar Requirements & Proofs",
                        notes: "What I said about solar + receipts & contract",
                        defaultPrompt: "Summarize my solar constraints and verify totals from the attached photo and PDF.",
                        mode: .smartRefreshable,
                        hits: solarUserHits,
                        query: "solar",
                        filter: userOnlyFilter,
                        includeTurnAttachments: true
                    )
                    check(created != nil, "createAndSaveClip returned nil")
                    if let created {
                        savedClipId = created.id
                        check(created.userExcerptCount == 2, "Expected 2 user excerpts in clip, got \(created.userExcerptCount)")
                        check(created.fileCount == 2, "Expected 2 attached files (photo + PDF) in clip, got \(created.fileCount)")

                        // Verify durable file copy + PDF text + Photo Vision OCR transcription
                        let pdfItem = created.items.first(where: { $0.attachmentName == "solar_contract_8841.pdf" })
                        let photoItem = created.items.first(where: { $0.attachmentName == "clip_receipt_photo.png" })
                        check(pdfItem?.transcribedText.contains("14,900") == true,
                              "PDF text was not transcribed into saved clip item: '\(pdfItem?.transcribedText ?? "nil")'")
                        check(photoItem?.transcribedText.contains("9042") == true || photoItem?.transcribedText.contains("675") == true,
                              "Photo Vision OCR text was not transcribed into saved clip item: '\(photoItem?.transcribedText ?? "nil")'")
                        check(pdfItem?.localFilePath?.contains("_vault_files/clips/") == true && pdfItem?.fileURL != nil,
                              "Attached PDF was not preserved durably under _vault_files/clips/")
                        check(photoItem?.localFilePath?.contains("_vault_files/clips/") == true && photoItem?.fileURL != nil,
                              "Attached photo was not preserved durably under _vault_files/clips/")
                    }
                }

                // Verify SQLite round-trip reload (whole-chat capture preserves AI turn as unchecked pruned item + 4 included user/file items)
                let reloadedClip = vault.fetchClip(id: savedClipId)
                check(reloadedClip?.includedItems.count == 4 && reloadedClip?.prunedItemCount == 1 && reloadedClip?.transcribedFileCount == 2,
                      "SQLite round-trip lost clip items or transcribed text (included=\(reloadedClip?.includedItems.count ?? -1), pruned=\(reloadedClip?.prunedItemCount ?? -1), transcribed=\(reloadedClip?.transcribedFileCount ?? -1))")

                // Verify Privacy Scrubber + Multi-Format Export + Provider Assembly + Portable Folder Bundle
                if let rc = reloadedClip {
                    let scrubbedMD = ClipQueryFormatter.formatExportText(
                        clip: rc, format: .promptMarkdown, scrubPrivacy: true, onlyUserSaid: true, includeTranscribedFileText: true
                    )
                    check(!scrubbedMD.contains("alice@example.com") && !scrubbedMD.contains("sk-secretkey1234567890abcdef") && !scrubbedMD.contains("/Users/alice/"),
                          "ClipPrivacyScrubber failed to mask email/API key/local path")
                    check(scrubbedMD.contains("14,900") && (scrubbedMD.contains("9042") || scrubbedMD.contains("675")),
                          "Prompt Markdown export omitted transcribed PDF/photo text")

                    let plainTxt = ClipQueryFormatter.formatExportText(
                        clip: rc, format: .myWordsAndFileText, scrubPrivacy: false, onlyUserSaid: true, includeTranscribedFileText: true
                    )
                    check(plainTxt.contains("under $15k") && plainTxt.contains("14,900"),
                          "My Words + File Text export missing user words or file text")

                    let jsonTxt = ClipQueryFormatter.formatExportText(clip: rc, format: .structuredJSON)
                    check(jsonTxt.contains("vault-clip/1") && jsonTxt.contains("transcribed_text"),
                          "Structured JSON export missing schema or transcribed_text")

                    let assembledClip = ClipQueryFormatter.assembleForProvider(items: rc.items, vault: vault, scrubPrivacy: true, includeTranscribedFileText: true)
                    check(assembledClip.preparedFiles.count == 2 && assembledClip.contextMarkdown.contains("14,900"),
                          "ClipQueryFormatter.assembleForProvider missing multimodal files or inline transcribed text")

                    let exportParent = tempRoot.appendingPathComponent("clip-exports", isDirectory: true)
                    try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
                    let bundleDir = try ClipQueryFormatter.exportPortableBundle(clip: rc, toDirectory: exportParent, vault: vault, scrubPrivacy: true)
                    check(FileManager.default.fileExists(atPath: bundleDir.appendingPathComponent("clip-query.md").path)
                          && FileManager.default.fileExists(atPath: bundleDir.appendingPathComponent("clip.vaultclip.json").path)
                          && FileManager.default.fileExists(atPath: bundleDir.appendingPathComponent("files/solar_contract_8841.pdf").path)
                          && FileManager.default.fileExists(atPath: bundleDir.appendingPathComponent("files/clip_receipt_photo.png").path),
                          "Portable Clip bundle export missing expected Markdown, JSON, or copied photo/PDF files")

                    // Verify clip_runs persistence
                    let runRec = ClipRunRecord(
                        id: "run-test-1", clipId: rc.id, providerKind: FollowUpProviderKind.ollamaLocal.rawValue,
                        providerBadge: "Local Model", modelName: "llama3.2", promptText: "Check solar budget",
                        resultChatId: nil, ranAtMs: dec25Ms + 4000
                    )
                    try vault.recordClipRun(runRec)
                    check(vault.fetchClipRuns(clipId: rc.id).count == 1, "clip_runs persistence failed")

                    // Verify multi-search dedup append + Smart Refresh ("Check for New Matches")
                    let dedupAdded = try vault.appendItems(rc.items, toClipId: rc.id, mergingQuery: "solar")
                    check(dedupAdded == 0, "appendItems failed to deduplicate already-present items (added \(dedupAdded))")

                    // Import a brand-new matching user message and verify Smart Refresh finds ONLY it
                    let su3 = MessageNode(
                        chatId: "chat-clip-solar-2", nodeId: "su3", parentId: nil, childrenIds: [],
                        role: "USER", timestampMs: dec25Ms + 5000,
                        text: "Follow-up solar inverter decision: pick microinverters for shade tolerance.",
                        thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                        origin: .zaiSync, contentHash: VaultStore.sha256Hex("su3"), attachments: []
                    )
                    try vault.upsertSessionGraph(
                        chatId: "chat-clip-solar-2", accountEmail: "alice@example.invalid", title: "Solar Inverter Choice",
                        createdAtMs: dec25Ms + 5000, updatedAtMs: dec25Ms + 5000, capturedAtMs: dec25Ms + 5000,
                        activeLeafId: "su3", nodes: [su3], snapshotFolder: nil, sourceKind: .zai
                    )
                    let freshMatches = ClipBuilder.findNewMatches(for: rc, in: vault, zcodeDataRoot: nil)
                    check(freshMatches.contains(where: { $0.nodeId == "su3" })
                          && !freshMatches.contains(where: { $0.nodeId == "su1" || $0.nodeId == "su2" }),
                          "Smart Refresh should include su3 and exclude already-clipped su1/su2, got \(freshMatches.map(\.nodeId))")

                    // Verify ZCode Continuity (.zcode provider + .zcodetransfer seed archive round-trip)
                    let altFromZCode = FollowUpService.suggestReviewerProvider(for: "ZCode.app Handoff", preferred: .zcode)
                    check(altFromZCode != .zcode, "suggestReviewerProvider picked ZCode to review itself")
                    let zcodeProjDir = tempRoot.appendingPathComponent("zcode-target-proj", isDirectory: true)
                    try FileManager.default.createDirectory(at: zcodeProjDir, withIntermediateDirectories: true)
                    let seedProj = ZCodeProjectSummary(
                        projectId: "proj-solar-clip", name: "Solar Repo", position: 0, isPinned: false,
                        primaryRootPath: zcodeProjDir.path, rootPaths: [zcodeProjDir.path],
                        gitRemote: nil, taskCount: 0, createdAtMs: dec25Ms, updatedAtMs: dec25Ms
                    )
                    let seedArchiveURL = tempRoot.appendingPathComponent("clip-seed.zcodetransfer")
                    try ZCodeContinuityService.packageContextAsTransfer(
                        title: "Solar Clip Continuation",
                        promptAndContextMarkdown: assembledClip.contextMarkdown + "\n\nContinue implementing solar calculator.",
                        attachments: assembledClip.preparedFiles,
                        targetProject: seedProj,
                        toArchiveURL: seedArchiveURL
                    )
                    let zcodeSeedImport = try ZCodeVaultManager.importFromArchiveOrDirectory(at: seedArchiveURL, into: vault)
                    check(zcodeSeedImport.importedTasks == 1 && zcodeSeedImport.importedAttachments >= 1,
                          "ZCodeContinuityService .zcodetransfer seed archive round-trip failed: \(zcodeSeedImport)")

                    // Verify SwiftUI hosting & layout of all new Clip Saver views
                    MainActor.assumeIsolated {
                        let st2 = WorkspaceAppState(vault: vault)
                        st2.searchQuery = "solar"
                        st2.searchFilter = userOnlyFilter
                        st2.searchHits = solarUserHits
                        st2.sidebarSelection = .savedClip(rc.id)

                        let hitsHost = NSHostingView(rootView: SearchHitsColumnView(state: st2))
                        hitsHost.frame = NSRect(x: 0, y: 0, width: 340, height: 640)
                        hitsHost.layoutSubtreeIfNeeded()
                        check(hitsHost.bounds.width == 340, "SearchHitsColumnView failed layout")

                        let detailHost = NSHostingView(rootView: SavedClipDetailView(state: st2, clipId: rc.id))
                        detailHost.frame = NSRect(x: 0, y: 0, width: 880, height: 680)
                        detailHost.layoutSubtreeIfNeeded()
                        check(detailHost.bounds.width == 880, "SavedClipDetailView failed layout")

                        let saveHost = NSHostingView(rootView: SaveClipSheet(
                            state: st2,
                            source: .searchHits(hits: solarUserHits, query: "solar", filter: userOnlyFilter)
                        ))
                        saveHost.frame = NSRect(x: 0, y: 0, width: 540, height: 420)
                        saveHost.layoutSubtreeIfNeeded()
                        check(saveHost.bounds.width == 540, "SaveClipSheet failed layout")

                        let refreshHost = NSHostingView(rootView: SmartRefreshClipSheet(
                            state: st2, clip: rc, newHits: freshMatches, onAdded: {}
                        ))
                        refreshHost.frame = NSRect(x: 0, y: 0, width: 560, height: 420)
                        refreshHost.layoutSubtreeIfNeeded()
                        check(refreshHost.bounds.width == 560, "SmartRefreshClipSheet failed layout")

                        let fullRootHost = NSHostingView(rootView: RootWorkspaceView(state: st2))
                        fullRootHost.frame = NSRect(x: 0, y: 0, width: 1220, height: 780)
                        fullRootHost.layoutSubtreeIfNeeded()
                        check(fullRootHost.bounds.width == 1220, "RootWorkspaceView with active SavedClip failed layout")
                    }
                }
                report.append("14. Message-level search, 'What I Said' filter, Photo/PDF OCR transcription & Saved Clips: OK")
            }

            // 15. Whole-Conversation Canonical Ordering & On-Device Chatter Pruning (Reviewable OFF Checkmarks + Gap Markers)
            do {
                let pChatId = "chat-prune-order"
                let t0 = MessageNode(
                    chatId: pChatId, nodeId: "p0", parentId: nil, childrenIds: ["p1"],
                    role: "USER", timestampMs: dec25Ms + 10_000,
                    text: "Goal: plan our home battery backup project with a strict budget under $12,000.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p0"), attachments: []
                )
                let t1 = MessageNode(
                    chatId: pChatId, nodeId: "p1", parentId: "p0", childrenIds: ["p2"],
                    role: "USER", timestampMs: dec25Ms + 11_000,
                    text: "ok thanks!",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p1"), attachments: []
                )
                let t2 = MessageNode(
                    chatId: pChatId, nodeId: "p2", parentId: "p1", childrenIds: ["p3"],
                    role: "USER", timestampMs: dec25Ms + 12_000,
                    text: "Totally unrelated question: how do I boil spaghetti al dente with roasted garlic and parmesan cheese?",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p2"), attachments: []
                )
                let t3 = MessageNode(
                    chatId: pChatId, nodeId: "p3", parentId: "p2", childrenIds: ["p4"],
                    role: "ASSISTANT", timestampMs: dec25Ms + 13_000,
                    text: "Salt the boiling water generously, cook pasta 8 minutes, toss with garlic olive oil and parmesan.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "glm-5",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p3"), attachments: []
                )
                let t4 = MessageNode(
                    chatId: pChatId, nodeId: "p4", parentId: "p3", childrenIds: ["p5"],
                    role: "USER", timestampMs: dec25Ms + 14_000,
                    text: "Compare Powerwall and Enphase lithium battery storage pricing for our backup panel.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p4"), attachments: []
                )
                let t5 = MessageNode(
                    chatId: pChatId, nodeId: "p5", parentId: "p4", childrenIds: ["p6"],
                    role: "ASSISTANT", timestampMs: dec25Ms + 15_000,
                    text: "Powerwall 3 runs ~$11,500 installed; Enphase IQ 5P is modular around $10,800.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "glm-5",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p5"), attachments: []
                )
                let t6 = MessageNode(
                    chatId: pChatId, nodeId: "p6", parentId: "p5", childrenIds: ["p7"],
                    role: "USER", timestampMs: dec25Ms + 16_000,
                    text: "Actually make that 15% cheaper and prioritize whole-home transfer switch support.",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p6"), attachments: []
                )
                let t7 = MessageNode(
                    chatId: pChatId, nodeId: "p7", parentId: "p6", childrenIds: [],
                    role: "USER", timestampMs: dec25Ms + 17_000,
                    text: "great, sounds good",
                    thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                    origin: .zaiSync, contentHash: VaultStore.sha256Hex("p7"), attachments: []
                )

                try vault.upsertSessionGraph(
                    chatId: pChatId, accountEmail: "alice@example.invalid", title: "Battery Backup & Tangents",
                    createdAtMs: dec25Ms + 10_000, updatedAtMs: dec25Ms + 17_000, capturedAtMs: dec25Ms + 17_000,
                    activeLeafId: "p7", nodes: [t0, t1, t2, t3, t4, t5, t6, t7], snapshotFolder: nil, sourceKind: .zai
                )

                var f = SearchFilter()
                f.speaker = .all
                let hits = vault.searchHits(query: "Powerwall Enphase lithium battery", filter: f).filter { $0.chatId == pChatId }
                check(!hits.isEmpty, "Suite 15 expected search hits for Powerwall/Enphase battery")

                let prunedItems = ConversationChatterPruner.buildWholeConversationClipItems(
                    from: hits,
                    clipId: "clip-prune-test",
                    query: "Powerwall Enphase lithium battery",
                    preset: .topicFocused,
                    userSaidOnly: false,
                    includeTurnAttachments: true,
                    vault: vault
                )

                // 1. All 8 turns preserved in strict canonical order (0, 1, 2, ..., 7)
                let turnIndices = prunedItems.map(\.turnIndex)
                check(turnIndices == [0, 1, 2, 3, 4, 5, 6, 7],
                      "Whole-conversation capture broke canonical turn order: \(turnIndices)")

                // 2. Direct hit (p4), Opening Goal (p0), and Coreference Follow-up (p6) stay CHECKED (included)
                check(prunedItems[0].isIncluded, "Opening goal turn p0 should be rescued & checked")
                check(prunedItems[4].isIncluded && prunedItems[4].isDirectHit, "Direct hit turn p4 must be checked & marked isDirectHit")
                check(prunedItems[6].isIncluded, "Coreference correction turn p6 ('Actually make that 15% cheaper') should be rescued & checked")

                // 3. Filler (p1, p7) and Off-Topic Spaghetti Tangent (p2, p3) are UNCHECKED with clear pruneReason!
                check(!prunedItems[1].isIncluded && prunedItems[1].pruneReason == "Short ack / filler",
                      "Filler turn p1 should be unchecked as 'Short ack / filler' (got included=\(prunedItems[1].isIncluded), reason=\(prunedItems[1].pruneReason ?? "nil"))")
                check(!prunedItems[7].isIncluded && prunedItems[7].pruneReason == "Short ack / filler",
                      "Trailing filler turn p7 should be unchecked as 'Short ack / filler'")
                check(!prunedItems[2].isIncluded && prunedItems[2].pruneReason == "Off-topic tangent",
                      "Off-topic spaghetti turn p2 should be unchecked as 'Off-topic tangent' (got included=\(prunedItems[2].isIncluded), reason=\(prunedItems[2].pruneReason ?? "nil"), segs=\(prunedItems.map(\.topicSegmentId)))")

                // 4. SQLite round-trip preserves turnIndex, isDirectHit, topicSegmentId, pruneReason, and OFF checkmarks
                let pruneClip = SavedClip(
                    id: "clip-prune-test",
                    title: "Battery Backup Pruned Clip",
                    notes: "Reviewable pruned chat",
                    mode: .smartRefreshable,
                    queryRecipe: ClipQueryRecipe(queries: ["Powerwall Enphase lithium battery"], filter: f, includeUserAttachments: true, captureScope: .wholeConversationAutoPruned, prunePreset: .topicFocused),
                    defaultPrompt: "Recommend the best battery backup.",
                    tags: [],
                    isPinned: false,
                    createdAtMs: dec25Ms + 18_000,
                    updatedAtMs: dec25Ms + 18_000,
                    items: prunedItems,
                    runCount: 0
                )
                try vault.saveClip(pruneClip)
                let fetchedPruneClip = vault.fetchClip(id: "clip-prune-test")
                check(fetchedPruneClip?.items.count == 8
                      && fetchedPruneClip?.items[2].isIncluded == false
                      && fetchedPruneClip?.items[2].pruneReason == "Off-topic tangent"
                      && fetchedPruneClip?.items[4].turnIndex == 4
                      && fetchedPruneClip?.items[4].isDirectHit == true,
                      "SQLite round-trip lost pruning metadata or canonical turnIndex")

                // 5. Gap-marked LLM Markdown preserves canonical order, excludes unchecked chatter, and inserts omission markers
                if let fc = fetchedPruneClip {
                    let md = ClipQueryFormatter.formatExportText(clip: fc, format: .promptMarkdown)
                    check(!md.contains("spaghetti") && !md.contains("ok thanks!") && !md.contains("great, sounds good"),
                          "Gap-marked LLM export leaked unchecked pruned chatter into prompt")
                    check(md.contains("omitted") && md.contains("Turn 1") && md.contains("Turn 5"),
                          "Gap-marked LLM export missing canonical turn numbers or omission gap markers")
                    if let idx1 = md.range(of: "Turn 1")?.lowerBound,
                       let idx5 = md.range(of: "Turn 5")?.lowerBound,
                       let idx7 = md.range(of: "Turn 7")?.lowerBound {
                        check(idx1 < idx5 && idx5 < idx7, "LLM export did not preserve strict Turn 1 < Turn 5 < Turn 7 order")
                    } else {
                        problems.append("LLM export missing expected Turn 1 / Turn 5 / Turn 7 headers")
                    }

                    // 6. Switching presets non-destructively re-checks everything on KeepEverything and tightens on TightWindow
                    let allKept = ConversationChatterPruner.reapplyPrunePreset(.keepEverything, userSaidOnly: false, to: fc.items)
                    check(allKept.allSatisfy(\.isIncluded), "keepEverything preset failed to re-check all items")
                    let tight = ConversationChatterPruner.reapplyPrunePreset(.tightWindow, userSaidOnly: false, to: fc.items)
                    check(!tight[1].isIncluded && !tight[2].isIncluded && tight[4].isIncluded, "tightWindow preset failed")
                }
                report.append("15. Canonical turn ordering, whole-chat capture, on-device chatter pruning (OFF checkmarks) & gap-marked export: OK")

                // 16. In-Chat Keyword/Semantic Search, Sentence Highlighting & Auto-Search Jump from Saved Clip
                do {
                    let pruneThread = vault.fetchConversationThread(chatId: pChatId).messages
                    let exactAll = InChatSearchEngine.search(in: pruneThread, query: "Enphase", mode: .keywordOnly, speaker: .all)
                    check(exactAll.map(\.nodeId) == ["p4", "p5"],
                          "In-chat exact search should return [p4, p5] in canonical turn order, got \(exactAll.map(\.nodeId))")

                    let exactUser = InChatSearchEngine.search(in: pruneThread, query: "Enphase", mode: .keywordOnly, speaker: .userOnly)
                    check(exactUser.map(\.nodeId) == ["p4"],
                          "In-chat userOnly filter should return only [p4], got \(exactUser.map(\.nodeId))")

                    let semHits = InChatSearchEngine.search(in: pruneThread, query: "Italian pasta cooking recipe", mode: .semanticOnly, speaker: .all)
                    check(semHits.contains(where: { ($0.nodeId == "p2" || $0.nodeId == "p3") && $0.kind == .semanticSentence && !$0.matchedPhrase.isEmpty }),
                          "In-chat sentence-level semantic search missed spaghetti turns: \(semHits.map { "\($0.nodeId):\($0.kind.rawValue)" })")

                    let solarThread = vault.fetchConversationThread(chatId: "chat-clip-solar").messages
                    let attMatches = InChatSearchEngine.search(in: solarThread, query: "14,900", mode: .keywordOnly, speaker: .attachmentsOnly)
                    let foundPdfAtt = attMatches.contains(where: { $0.kind == .attachmentText && $0.matchedAttachmentId == "att-clip-pdf" })
                    check(foundPdfAtt, "In-chat attachment search missed transcribed PDF text (count=\(attMatches.count))")

                    // Verify AttributedString inline highlighting applies background colors for exact & semantic matches
                    let highlightedExact = InChatSearchEngine.highlightedAttributedString(
                        for: t4.text, query: "Enphase lithium", semanticSentence: nil, isFocusedBubble: true
                    )
                    let hasExactBg = highlightedExact.runs.contains { $0.backgroundColor != nil }
                    check(hasExactBg, "InChatSearchEngine.highlightedAttributedString applied no exact highlight background")

                    let semForT2 = semHits.first(where: { $0.nodeId == "p2" })?.matchedPhrase
                    let semForT3 = semHits.first(where: { $0.nodeId == "p3" })?.matchedPhrase
                    let semTargetText = semForT2 != nil ? t2.text : t3.text
                    let semTargetPhrase = semForT2 ?? semForT3 ?? t2.text
                    let highlightedSem = InChatSearchEngine.highlightedAttributedString(
                        for: semTargetText, query: "Italian noodles", semanticSentence: semTargetPhrase, isFocusedBubble: true
                    )
                    let hasSemBg = highlightedSem.runs.contains { $0.backgroundColor != nil }
                    check(hasSemBg, "InChatSearchEngine.highlightedAttributedString applied no semantic sentence highlight background")

                    // Verify anchorPhraseForJump selects trimmed phrase vs sourceQuery cleanly
                    if let fc = fetchedPruneClip, let hitItem = fc.items.first(where: { $0.nodeId == "p4" }) {
                        let anchorFromQuery = ClipBuilder.anchorPhraseForJump(item: hitItem)
                        check(anchorFromQuery.phrase == "Powerwall Enphase lithium battery" && anchorFromQuery.mode == .hybrid,
                              "anchorPhraseForJump failed to pick sourceQuery: \(anchorFromQuery)")

                        var trimmedItem = hitItem
                        trimmedItem.editedText = "Enphase lithium battery storage pricing"
                        let anchorFromTrim = ClipBuilder.anchorPhraseForJump(item: trimmedItem)
                        check(anchorFromTrim.phrase == "Enphase lithium battery storage pricing" && anchorFromTrim.mode == .keywordOnly,
                              "anchorPhraseForJump failed to prioritize trimmed user phrase: \(anchorFromTrim)")

                        // End-to-end jumpToChat from SavedClipDetailView -> auto-opens Find-in-Chat, focuses exact bubble & steps cleanly
                        MainActor.assumeIsolated {
                            let stJump = WorkspaceAppState(vault: vault)
                            stJump.sidebarSelection = .savedClip(fc.id)
                            stJump.jumpToChat(
                                chatId: pChatId,
                                nodeId: hitItem.nodeId,
                                autoSearchPhrase: anchorFromTrim.phrase,
                                matchMode: anchorFromTrim.mode,
                                originLabel: "From Clip"
                            )
                            check(stJump.sidebarSelection == .allChats, "jumpToChat did not leave .savedClip view")
                            check(stJump.activeSessionId == pChatId && stJump.showInChatSearchBar,
                                  "jumpToChat did not open source chat with Find-in-Chat bar active")
                            check(stJump.inChatSearchQuery == "Enphase lithium battery storage pricing"
                                  && stJump.focusedJumpNodeId == "p4"
                                  && stJump.pendingJumpTarget?.nodeId == "p4"
                                  && !stJump.inChatMatches.isEmpty,
                                  "jumpToChat failed to auto-search and focus exact turn p4 (matches=\(stJump.inChatMatches.count), focused=\(stJump.focusedJumpNodeId ?? "nil"))")

                            // Step across multiple in-chat matches cleanly
                            stJump.inChatSearchQuery = "Enphase"
                            stJump.performInChatSearch(preferringNodeId: "p4")
                            check(stJump.inChatMatches.count == 2 && stJump.activeInChatMatchIndex == 0,
                                  "in-chat search expected 2 matches starting at index 0")
                            stJump.stepInChatMatch(delta: 1)
                            check(stJump.activeInChatMatchIndex == 1 && stJump.focusedJumpNodeId == "p5",
                                  "stepInChatMatch(+1) failed to advance to p5")
                            stJump.stepInChatMatch(delta: -1)
                            check(stJump.activeInChatMatchIndex == 0 && stJump.focusedJumpNodeId == "p4",
                                  "stepInChatMatch(-1) failed to return to p4")

                            // Verify RootWorkspaceView renders Find-in-Chat bar + highlighted MessageBubbleView cleanly
                            let jumpHost = NSHostingView(rootView: RootWorkspaceView(state: stJump))
                            jumpHost.frame = NSRect(x: 0, y: 0, width: 1220, height: 780)
                            jumpHost.layoutSubtreeIfNeeded()
                            check(jumpHost.bounds.width == 1220, "RootWorkspaceView with active Find-in-Chat bar failed layout")
                        }
                    }
                    report.append("16. In-chat keyword/semantic search, sentence highlighting & auto-search jump from Clips: OK")
                }

                // 17. Full ZCode Search Domain (Projects, Tasks, Checklists, Tool Outputs, Exact Turn-Bound Attachments, Semantic Search, Project Filter & Clip Smart Refresh)
                do {
                    // Add a second ZCode project (`p-mobile`), turn-referenced artifact (`webhook_spec_v2.md`), and tool-call output to `fakeZCodeRoot`
                    try Data("Updated webhook retry contract with exponential backoff idempotency key.".utf8)
                        .write(to: artDir.appendingPathComponent("webhook_spec_v2.md"))
                    let artDir2 = fakeZCodeRoot.appendingPathComponent("cli/artifacts/sess_t2", isDirectory: true)
                    try FileManager.default.createDirectory(at: artDir2, withIntermediateDirectories: true)
                    try Data("iOS SwiftUI webhook push notification entitlement notes.".utf8)
                        .write(to: artDir2.appendingPathComponent("ios_push_notes.md"))

                    var ih2: OpaquePointer?
                    if sqlite3_open_v2(idxDBPath, &ih2, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let ih = ih2 {
                        _ = sqlite3_exec(ih, """
                            UPDATE tasks SET updated_at = 1797188000000 WHERE task_id = 'sess_t1';
                            INSERT OR REPLACE INTO projects VALUES ('p-mobile', 'local', 'mobile-ios', 1, 0, 0, 1791995000000, 1797189000000);
                            INSERT OR REPLACE INTO project_roots VALUES ('p-mobile', '/tmp/mobile-ios', 0, 1);
                            INSERT OR REPLACE INTO tasks VALUES ('/tmp/mobile-ios', '/tmp/mobile-ios', NULL, 'sess_t2', 'iOS Webhook Push Task', 'running', 'build', 'glm-5', 1791995000000, 1797189000000, 0, 0, 0, 0, 'local', '/tmp/mobile-ios', 'p-mobile', '{}');
                            """, nil, nil, nil)
                        sqlite3_close(ih)
                    }
                    var ch2: OpaquePointer?
                    if sqlite3_open_v2(cliDBPath, &ch2, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let ch = ch2 {
                        _ = sqlite3_exec(ch, """
                            UPDATE session SET time_updated = 1797188000000 WHERE id = 'sess_t1';
                            UPDATE part SET data = '{"type":"text","text":"Implemented SHA-256 event deduplication per zcode-artifact://sess_t1/webhook_spec_v2.md"}' WHERE id = 'p_a';
                            INSERT OR REPLACE INTO part VALUES ('p_a_tool', 'm_a', 'sess_t1', 1791990002500, 1797184802500, '{"type":"tool","tool":"bash","state":{"input":{"command":"pytest tests/webhook"},"output":"pytest_webhook_passed_99"}}', 1);
                            INSERT OR REPLACE INTO session VALUES ('sess_t2', 'p-mobile', NULL, 'sess_t2', '/tmp/mobile-ios', 'iOS Webhook Push Task', '1.0', 12, 3, 1, '+apns', 1791995000000, 1797189000000, NULL);
                            INSERT OR REPLACE INTO message VALUES ('m_mob_u', 'sess_t2', 1791995000000, 1791995000000, '{"role":"user"}', 0);
                            INSERT OR REPLACE INTO part VALUES ('p_mob_u', 'm_mob_u', 'sess_t2', 1791995000000, 1791995000000, '{"type":"text","text":"Configure iOS APNs webhook push alerts"}', 0);
                            INSERT OR REPLACE INTO todo VALUES ('sess_t2', 'Enable APNs background entitlement', 'pending', 'medium', 0, 1791995000000, 1797189000000);
                            """, nil, nil, nil)
                        sqlite3_close(ch)
                    }

                    // 1. Incremental fingerprint sync detects changes once, then returns nil when unchanged
                    check(ZCodeVaultManager.hasUnindexedLocalChanges(dataRoot: fakeZCodeRoot, for: vault),
                          "hasUnindexedLocalChanges should be true after updating fakeZCodeRoot")
                    let syncRes1 = ZCodeVaultManager.syncLocalStoreIfChanged(dataRoot: fakeZCodeRoot, into: vault)
                    check(syncRes1?.importedProjects == 2 && syncRes1?.importedTasks == 2,
                          "syncLocalStoreIfChanged expected 2 projects & 2 tasks, got \(String(describing: syncRes1))")
                    let syncRes2 = ZCodeVaultManager.syncLocalStoreIfChanged(dataRoot: fakeZCodeRoot, into: vault)
                    check(syncRes2 == nil && !ZCodeVaultManager.hasUnindexedLocalChanges(dataRoot: fakeZCodeRoot, for: vault),
                          "Second syncLocalStoreIfChanged should be a fast no-op when ~/.zcode is unchanged")

                    // 2. Exact turn binding of `zcode-artifact://sess_t1/webhook_spec_v2.md` -> Turn 2 (`m_a`)
                    let shopAtts = vault.fetchAttachments(chatId: "zcode:sess_t1")
                    let v2Att = shopAtts.first(where: { $0.name == "webhook_spec_v2.md" })
                    check(v2Att?.messageNodeId == "m_a",
                          "Referenced ZCode artifact webhook_spec_v2.md should bind to Turn 2 (m_a), got \(v2Att?.messageNodeId ?? "nil")")

                    // 3. Keyword search hits across Project Name, To-Do Checklist, Tool Output, and Attachment Content
                    let projHits = vault.searchHits(query: "shop-api", filter: SearchFilter(speaker: .all, mode: .keywordOnly))
                    check(projHits.contains(where: { $0.chatId == "zcode:sess_t1" && $0.sourceKind == .zcode && $0.projectName == "shop-api" }),
                          "Keyword search by ZCode project name 'shop-api' missed zcode:sess_t1")

                    let todoHits = vault.searchHits(query: "unique constraint", filter: SearchFilter(speaker: .all, mode: .keywordOnly))
                    let todoMetaHit = todoHits.first(where: { $0.chatId == "zcode:sess_t1" && $0.isZCodeMetaHit })
                    check(todoMetaHit != nil && todoMetaHit?.domainBadgeLabel == "ZCode · shop-api" && !(todoMetaHit?.turnAttachments.isEmpty ?? true),
                          "Keyword search by ZCode checklist 'unique constraint' missed zcode_meta hit or attachments")

                    let toolHits = vault.searchHits(query: "pytest_webhook_passed_99", filter: SearchFilter(speaker: .all, mode: .keywordOnly))
                    check(toolHits.contains(where: { $0.chatId == "zcode:sess_t1" && $0.nodeId == "m_a" }),
                          "Keyword search by ZCode tool output 'pytest_webhook_passed_99' missed Turn 2 (m_a)")

                    let attHits = vault.searchHits(query: "exponential backoff", filter: SearchFilter(speaker: .attachmentsOnly, mode: .keywordOnly))
                    check(attHits.contains(where: { $0.chatId == "zcode:sess_t1" && $0.isAttachmentHit && $0.sourceKind == .zcode && $0.projectName == "shop-api" }),
                          "Attachment keyword search missed ZCode webhook_spec_v2.md")

                    // 4. Semantic-only search discovers ZCode task by meaning
                    let zcodeSemHits = vault.searchHits(
                        query: "preventing duplicate payment callback deliveries",
                        filter: SearchFilter(speaker: .all, mode: .semanticOnly, sourceKinds: [.zcode])
                    )
                    check(zcodeSemHits.contains(where: { $0.chatId == "zcode:sess_t1" }),
                          "Semantic-only search in ZCode domain missed zcode:sess_t1")

                    // 5. Project-scoped SearchFilter excludes other ZCode projects & non-ZCode chats
                    let shopOnlyFilter = SearchFilter(speaker: .all, mode: .keywordOnly, sourceKinds: [.zcode], projectIds: ["p-shop"])
                    let shopScopedHits = vault.searchHits(query: "webhook", filter: shopOnlyFilter)
                    check(!shopScopedHits.isEmpty && shopScopedHits.allSatisfy { $0.sourceKind == .zcode && $0.projectId == "p-shop" },
                          "Project-scoped SearchFilter(p-shop) leaked non-p-shop hits: \(shopScopedHits.map { "\($0.chatId)/\($0.projectId ?? "nil")" })")

                    let mobileOnlyFilter = SearchFilter(speaker: .all, mode: .keywordOnly, sourceKinds: [.zcode], projectIds: ["p-mobile"])
                    let mobileScopedHits = vault.searchHits(query: "webhook", filter: mobileOnlyFilter)
                    check(!mobileScopedHits.isEmpty && mobileScopedHits.allSatisfy { $0.chatId == "zcode:sess_t2" && $0.projectName == "mobile-ios" },
                          "Project-scoped SearchFilter(p-mobile) failed: \(mobileScopedHits.map(\.chatId))")

                    // 6. Save ZCode Clip with checklist context & durable attachment preservation -> SQLite round-trip -> Prompt Markdown & JSON export
                    let zClipItems = ConversationChatterPruner.buildWholeConversationClipItems(
                        from: shopScopedHits,
                        clipId: "clip-zcode-shop",
                        query: "webhook",
                        preset: .topicFocused,
                        userSaidOnly: false,
                        includeTurnAttachments: true,
                        includeZCodeContext: true,
                        vault: vault
                    )
                    let zClip = SavedClip(
                        id: "clip-zcode-shop",
                        title: "Shop API Webhook Context",
                        notes: "Scoped to shop-api ZCode project",
                        mode: .smartRefreshable,
                        queryRecipe: ClipQueryRecipe(
                            queries: ["webhook"],
                            filter: shopOnlyFilter,
                            includeUserAttachments: true,
                            captureScope: .wholeConversationAutoPruned,
                            prunePreset: .topicFocused
                        ),
                        defaultPrompt: "Review our webhook idempotency & retry architecture.",
                        tags: ["zcode", "shop-api"],
                        isPinned: true,
                        createdAtMs: dec25Ms + 25_000,
                        updatedAtMs: dec25Ms + 25_000,
                        items: zClipItems,
                        runCount: 0
                    )
                    try vault.saveClip(zClip)
                    let reloadedZClip = vault.fetchClip(id: "clip-zcode-shop")
                    check(reloadedZClip != nil, "Failed to reload ZCode SavedClip from SQLite")
                    if let rzc = reloadedZClip {
                        let hasMetaNote = rzc.items.contains { $0.kind == .note && $0.role == "ZCODE_META" && $0.editedText.contains("Add unique constraint") }
                        let hasZCodeProvenance = rzc.items.allSatisfy { $0.sourceKind == .zcode && $0.projectName == "shop-api" }
                        let hasPreservedSpec = rzc.items.contains {
                            $0.isAttachment && $0.attachmentName == "webhook_spec_v2.md"
                                && ($0.localFilePath?.contains("_vault_files/clips/") ?? false)
                                && $0.transcribedText.contains("exponential backoff")
                        }
                        check(hasMetaNote, "ZCode SavedClip missing ZCODE_META checklist/project note")
                        check(hasZCodeProvenance, "ZCode SavedClip lost sourceKind/projectName across SQLite round-trip")
                        check(hasPreservedSpec, "ZCode SavedClip failed to durably preserve/transcribe webhook_spec_v2.md")

                        let zMD = ClipQueryFormatter.formatExportText(clip: rzc, format: .promptMarkdown)
                        check(zMD.contains("## ZCode Task 1 [shop-api]") && zMD.contains("Add unique constraint") && zMD.contains("webhook_spec_v2.md"),
                              "ClipQueryFormatter.formatExportText(promptMarkdown) missing ZCode Task header, checklist, or file")
                        let zJSON = ClipQueryFormatter.formatExportText(clip: rzc, format: .structuredJSON)
                        check(zJSON.contains("\"source_kind\" : \"zcode\"") && zJSON.contains("\"project_name\" : \"shop-api\"") && zJSON.contains("\"project_ids\""),
                              "ClipQueryFormatter.formatExportText(structuredJSON) missing ZCode provenance or project_ids recipe")

                        // 7. Smart Refresh discovers a newly created ZCode task in `fakeZCodeRoot` automatically!
                        var ih3: OpaquePointer?
                        if sqlite3_open_v2(idxDBPath, &ih3, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let ih = ih3 {
                            _ = sqlite3_exec(ih, """
                                INSERT OR REPLACE INTO tasks VALUES ('/tmp/shop-api', '/tmp/shop-api', NULL, 'sess_t3', 'Webhook Dead-Letter Queue', 'running', 'build', 'glm-5', 1791999000000, 1797195000000, 0, 0, 0, 0, 'local', '/tmp/shop-api', 'p-shop', '{}');
                                """, nil, nil, nil)
                            sqlite3_close(ih)
                        }
                        var ch3: OpaquePointer?
                        if sqlite3_open_v2(cliDBPath, &ch3, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let ch = ch3 {
                            _ = sqlite3_exec(ch, """
                                INSERT OR REPLACE INTO session VALUES ('sess_t3', 'p-shop', NULL, 'sess_t3', '/tmp/shop-api', 'Webhook Dead-Letter Queue', '1.0', 18, 2, 1, '+dlq', 1791999000000, 1797195000000, NULL);
                                INSERT OR REPLACE INTO message VALUES ('m_dlq_u', 'sess_t3', 1791999000000, 1791999000000, '{"role":"user"}', 0);
                                INSERT OR REPLACE INTO part VALUES ('p_dlq_u', 'm_dlq_u', 'sess_t3', 1791999000000, 1791999000000, '{"type":"text","text":"Add webhook dead-letter queue retry worker"}', 0);
                                """, nil, nil, nil)
                            sqlite3_close(ch)
                        }

                        let freshZCodeMatches = ClipBuilder.findNewMatches(for: rzc, in: vault, zcodeDataRoot: fakeZCodeRoot)
                        check(freshZCodeMatches.contains(where: { $0.chatId == "zcode:sess_t3" && $0.sourceKind == .zcode && $0.projectName == "shop-api" }),
                              "Smart Refresh findNewMatches missed newly created ZCode task sess_t3")
                        check(!freshZCodeMatches.contains(where: { $0.chatId == "zcode:sess_t1" }),
                              "Smart Refresh findNewMatches duplicated already-clipped sess_t1 items: \(freshZCodeMatches.map(\.id))")

                        // 8. SwiftUI hosting smoke for SearchHitsColumnView with ZCode Domain chips & SaveClipSheet with ZCode toggle
                        MainActor.assumeIsolated {
                            let zState = WorkspaceAppState(vault: vault)
                            zState.searchQuery = "webhook"
                            zState.searchFilter = shopOnlyFilter
                            zState.searchHits = shopScopedHits
                            let hitsHost = NSHostingView(rootView: SearchHitsColumnView(state: zState))
                            hitsHost.frame = NSRect(x: 0, y: 0, width: 340, height: 680)
                            hitsHost.layoutSubtreeIfNeeded()
                            check(hitsHost.bounds.width == 340, "SearchHitsColumnView with ZCode domain pills failed layout")

                            let saveSheetHost = NSHostingView(rootView: SaveClipSheet(
                                state: zState,
                                source: .searchHits(hits: shopScopedHits, query: "webhook", filter: shopOnlyFilter)
                            ))
                            saveSheetHost.frame = NSRect(x: 0, y: 0, width: 660, height: 670)
                            saveSheetHost.layoutSubtreeIfNeeded()
                            check(saveSheetHost.bounds.width == 660, "SaveClipSheet with ZCode context toggle failed layout")
                        }
                    }
                    report.append("17. Full ZCode search domain (projects, checklists, tools, turn-bound files, semantic, project filter) & Clip Smart Refresh: OK")
                }

                // 18. Search Bar Delay Repair: Embedding Cache Invalidation, Single-Pass Summary, Targeted Node Hydration & Latency Budget
                do {
                    // 1. Verify single-pass `summarizeSearchResults(from:)` matches `vault.search(query:filter:)`
                    let perfFilter = SearchFilter(speaker: .all, mode: .hybrid)
                    let perfHits = vault.searchHits(query: "webhook", filter: perfFilter)
                    let summarized = VaultStore.summarizeSearchResults(from: perfHits)
                    let direct = vault.search(query: "webhook", filter: perfFilter)
                    check(summarized.map(\.chatId) == direct.map(\.chatId) && !summarized.isEmpty,
                          "VaultStore.summarizeSearchResults diverged from vault.search: \(summarized.map(\.chatId)) vs \(direct.map(\.chatId))")

                    // 2. Verify 1-2 char Latin prefix search works cleanly via FTS5 without errors
                    let prefixHits = vault.searchHits(query: "we", filter: perfFilter)
                    check(prefixHits.contains(where: { $0.chatId == "zcode:sess_t1" }),
                          "2-char prefix query 'we' missed webhook chat")

                    // 3. Verify embedding cache invalidates immediately when a brand-new session is upserted
                    let cacheNode = MessageNode(
                        chatId: "chat-cache-invalidation", nodeId: "ci1", parentId: nil, childrenIds: [],
                        role: "USER", timestampMs: dec25Ms + 40_000,
                        text: "Comparing sourdough fermentation hydration ratios for crusty artisan bread baking.",
                        thinking: "", toolsSummary: "", toolCalls: [], modelOrProvider: "You",
                        origin: .zaiSync, contentHash: VaultStore.sha256Hex("ci1"), attachments: []
                    )
                    try vault.upsertSessionGraph(
                        chatId: "chat-cache-invalidation", accountEmail: "alice@example.invalid",
                        title: "Artisan Bread Hydration",
                        createdAtMs: dec25Ms + 40_000, updatedAtMs: dec25Ms + 40_000, capturedAtMs: dec25Ms + 40_000,
                        activeLeafId: "ci1", nodes: [cacheNode], snapshotFolder: nil, sourceKind: .zai
                    )
                    let postInsertSem = vault.searchHits(
                        query: "baking homemade loaf dough with yeast",
                        filter: SearchFilter(speaker: .all, mode: .semanticOnly)
                    )
                    check(postInsertSem.contains(where: { $0.chatId == "chat-cache-invalidation" }),
                          "Semantic embedding cache failed to invalidate after upsertSessionGraph")

                    // 4. Verify 20 consecutive cached hybrid searches complete fast (< 2.5s even in Debug)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    for q in ["w", "we", "web", "webh", "webho", "webhoo", "webhook", "solar", "battery", "baking",
                              "w", "we", "web", "webh", "webho", "webhoo", "webhook", "solar", "battery", "baking"] {
                        let h = vault.searchHits(query: q, filter: perfFilter)
                        _ = VaultStore.summarizeSearchResults(from: h)
                    }
                    let elapsedSec = CFAbsoluteTimeGetCurrent() - t0
                    check(elapsedSec < 2.5, "20 consecutive hybrid searches exceeded budget: \(String(format: "%.3f", elapsedSec))s")

                    // 5. Verify WorkspaceAppState caches activeSession & currentAttachments without main-thread SQLite stalls
                    MainActor.assumeIsolated {
                        let stFast = WorkspaceAppState(vault: vault)
                        stFast.selectSession("zcode:sess_t1")
                        check(stFast.activeSession?.id == "zcode:sess_t1" && !stFast.currentAttachments.isEmpty,
                              "WorkspaceAppState failed to cache activeSession & currentAttachments for zero-lock UI reads")
                        let hostFast = NSHostingView(rootView: RootWorkspaceView(state: stFast))
                        hostFast.frame = NSRect(x: 0, y: 0, width: 1220, height: 780)
                        hostFast.layoutSubtreeIfNeeded()
                        check(hostFast.bounds.width == 1220, "RootWorkspaceView failed layout after removing main-thread vault locks")
                    }
                    report.append("18. Search bar delay repair (debounced/cancelled tasks, embedding cache, single-pass summary, zero-lock UI): OK (\(String(format: "%.0f", elapsedSec * 1000))ms / 20 searches)")
                }

                // 19. Expandable Search List, Unwrapped Full Titles & O(1) Clipped-Title Display (Saved Clip Pills)
                do {
                    // Add a second Saved Clip sharing `zcode:sess_t1` so multi-clip title display is verified
                    let shopHits2 = vault.searchHits(
                        query: "webhook",
                        filter: SearchFilter(speaker: .all, mode: .keywordOnly, sourceKinds: [.zcode], projectIds: ["p-shop"])
                    )
                    let secondClipItems = ClipBuilder.itemsFromSearchHits(
                        shopHits2,
                        clipId: "clip-zcode-secondary",
                        query: "webhook",
                        includeTurnAttachments: true,
                        includeZCodeContext: true,
                        vault: vault
                    )
                    let secondClip = SavedClip(
                        id: "clip-zcode-secondary",
                        title: "Q4 Architecture & Webhook Idempotency Review",
                        notes: "Second clip containing the same ZCode webhook task",
                        mode: .staticSnapshot,
                        queryRecipe: nil,
                        defaultPrompt: "",
                        tags: [],
                        isPinned: false,
                        createdAtMs: dec25Ms + 45_000,
                        updatedAtMs: dec25Ms + 45_000,
                        items: secondClipItems,
                        runCount: 0
                    )
                    try vault.saveClip(secondClip)

                    MainActor.assumeIsolated {
                        let stExp = WorkspaceAppState(vault: vault)
                        stExp.searchQuery = "webhook"
                        stExp.searchFilter = SearchFilter(speaker: .all, mode: .keywordOnly, sourceKinds: [.zcode], projectIds: ["p-shop"])
                        stExp.searchHits = shopHits2
                        stExp.searchResults = VaultStore.summarizeSearchResults(from: shopHits2)
                        stExp.isSearchListExpanded = true
                        stExp.showFullTitlesInSearchList = true

                        // Verify O(1) clipped-title lookup finds BOTH Saved Clips (newest first) for zcode:sess_t1 hits & chat
                        let sess1ChatClips = stExp.clipsContaining(chatId: "zcode:sess_t1").map(\.title)
                        check(sess1ChatClips.contains("Q4 Architecture & Webhook Idempotency Review")
                              && sess1ChatClips.contains("Shop API Webhook Context")
                              && sess1ChatClips.first == "Q4 Architecture & Webhook Idempotency Review",
                              "clipsContaining(chatId:) failed to return both Saved Clip titles newest-first: \(sess1ChatClips)")

                        if let metaHit = shopHits2.first(where: { $0.chatId == "zcode:sess_t1" && $0.isZCodeMetaHit }) {
                            let metaClipTitles = stExp.clipsContaining(hit: metaHit).map(\.title)
                            check(metaClipTitles.count >= 2,
                                  "clipsContaining(hit:) for zcode_meta expected >= 2 clips, got \(metaClipTitles)")
                        } else {
                            problems.append("Suite 19 missing zcode_meta hit on zcode:sess_t1")
                        }

                        if let msgHit = shopHits2.first(where: { $0.chatId == "zcode:sess_t1" && $0.nodeId == "m_a" }) {
                            let msgClipTitles = stExp.clipsContaining(hit: msgHit).map(\.title)
                            check(msgClipTitles.contains("Q4 Architecture & Webhook Idempotency Review")
                                  && msgClipTitles.contains("Shop API Webhook Context"),
                                  "clipsContaining(hit:) for message node m_a missed expected Saved Clips: \(msgClipTitles)")
                        }

                        // Verify expanded middle column, SearchHitsColumnView, Chats view, and ExpandedSearchResultsSheet all layout cleanly
                        let expColumnHost = NSHostingView(rootView: SearchHitsColumnView(state: stExp))
                        expColumnHost.frame = NSRect(x: 0, y: 0, width: 580, height: 720)
                        expColumnHost.layoutSubtreeIfNeeded()
                        check(expColumnHost.bounds.width == 580, "Expanded SearchHitsColumnView failed layout")

                        let expSheetHost = NSHostingView(rootView: ExpandedSearchResultsSheet(state: stExp))
                        expSheetHost.frame = NSRect(x: 0, y: 0, width: 920, height: 680)
                        expSheetHost.layoutSubtreeIfNeeded()
                        check(expSheetHost.bounds.width == 920, "ExpandedSearchResultsSheet failed layout")

                        stExp.searchResultsShowFoundItems = false
                        let expWorkspaceHost = NSHostingView(rootView: RootWorkspaceView(state: stExp))
                        expWorkspaceHost.frame = NSRect(x: 0, y: 0, width: 1360, height: 820)
                        expWorkspaceHost.layoutSubtreeIfNeeded()
                        check(expWorkspaceHost.bounds.width == 1360, "Expanded RootWorkspaceView (Chats tab + Clip pills) failed layout")

                        // Restore default preference so test does not mutate user's UserDefaults permanently
                        stExp.isSearchListExpanded = false
                        stExp.showFullTitlesInSearchList = false
                    }
                    report.append("19. Expandable search list, unwrapped full titles & Saved Clip title pills (O(1) lookup + sheet): OK")
                }

                // 20. Clip Title Visibility Toggles (Chat Titles & ZCode Project Titles) + User Pruning by Chat Session Title or ZCode Project Title
                do {
                    // Build a mixed Clip spanning Z.ai + two ZCode projects (`shop-api` and `mobile-ios`)
                    let mixedHits = vault.searchHits(
                        query: "webhook",
                        filter: SearchFilter(speaker: .all, mode: .keywordOnly)
                    )
                    let mixedItems = ConversationChatterPruner.buildWholeConversationClipItems(
                        from: mixedHits,
                        clipId: "clip-title-prune-test",
                        query: "webhook",
                        preset: .keepEverything,
                        userSaidOnly: false,
                        includeTurnAttachments: true,
                        includeZCodeContext: true,
                        vault: vault
                    )
                    check(mixedItems.contains(where: { $0.projectName == "shop-api" })
                          && mixedItems.contains(where: { $0.projectName == "mobile-ios" }),
                          "Suite 20 expected mixed Clip items from both shop-api and mobile-ios ZCode projects")

                    // 1. Toggle visibility OFF for both chat titles and ZCode project names & verify SQLite round-trip
                    var titleToggleClip = SavedClip(
                        id: "clip-title-prune-test",
                        title: "Webhook Cross-Project Review",
                        notes: "",
                        mode: .staticSnapshot,
                        queryRecipe: nil,
                        defaultPrompt: "Summarize the webhook architecture.",
                        tags: [],
                        isPinned: false,
                        createdAtMs: dec25Ms + 50_000,
                        updatedAtMs: dec25Ms + 50_000,
                        items: mixedItems,
                        runCount: 0,
                        showChatTitles: false,
                        showZCodeProjectNames: false
                    )
                    try vault.saveClip(titleToggleClip)
                    let fetchedHidden = vault.fetchClip(id: "clip-title-prune-test")
                    check(fetchedHidden?.showChatTitles == false && fetchedHidden?.showZCodeProjectNames == false,
                          "SQLite round-trip lost showChatTitles / showZCodeProjectNames flags")

                    if let fh = fetchedHidden {
                        // 2. Verify formattedDisplayTitle / Subtitle hide chat & project titles when flags are false
                        if let zItem = fh.items.first(where: { $0.sourceKind == .zcode && $0.kind == .messageExcerpt }) {
                            let hiddenTitle = zItem.formattedDisplayTitle(showChatTitles: false, showZCodeProjectNames: false)
                            check(!hiddenTitle.contains(zItem.chatTitle) && !hiddenTitle.contains("shop-api") && !hiddenTitle.contains("mobile-ios"),
                                  "formattedDisplayTitle leaked hidden chat/project title: \(hiddenTitle)")
                        }

                        // 3. Verify Markdown, Plain Text, and JSON exports omit chat titles & ZCode project names
                        let hiddenMD = ClipQueryFormatter.formatExportText(clip: fh, format: .promptMarkdown)
                        check(!hiddenMD.contains("Webhook Idempotency Task")
                              && !hiddenMD.contains("iOS Webhook Push Task")
                              && !hiddenMD.contains("[shop-api]")
                              && !hiddenMD.contains("ZCode Project: shop-api"),
                              "Prompt Markdown export leaked hidden chat or ZCode project titles")
                        let hiddenPlain = ClipQueryFormatter.formatExportText(clip: fh, format: .myWordsAndFileText)
                        check(!hiddenPlain.contains("Webhook Idempotency Task") && !hiddenPlain.contains("[shop-api]"),
                              "Plain text export leaked hidden chat or ZCode project titles")
                        let hiddenJSON = ClipQueryFormatter.formatExportText(clip: fh, format: .structuredJSON)
                        check(!hiddenJSON.contains("\"chat_title\"") && !hiddenJSON.contains("\"project_name\""),
                              "Structured JSON export leaked hidden chat_title or project_name keys")
                    }

                    // 4. Verify user pruning by ZCode Project Title (`mobile-ios`) & by Chat Session Title (`Webhook Dead-Letter Queue`)
                    let distinctProjects = ConversationChatterPruner.distinctZCodeProjects(in: titleToggleClip.items)
                    check(distinctProjects.map(\.projectName).contains("mobile-ios") && distinctProjects.map(\.projectName).contains("shop-api"),
                          "distinctZCodeProjects missing expected projects: \(distinctProjects)")

                    titleToggleClip.items = ConversationChatterPruner.setZCodeProjectIncluded(false, projectName: "mobile-ios", in: titleToggleClip.items)
                    check(titleToggleClip.items.filter { $0.projectName == "mobile-ios" }.allSatisfy { !$0.isIncluded && ($0.pruneReason?.contains("mobile-ios") ?? false) },
                          "setZCodeProjectIncluded(false, mobile-ios) failed to prune mobile-ios items")
                    check(titleToggleClip.items.contains { $0.projectName == "shop-api" && $0.isIncluded },
                          "Pruning mobile-ios unexpectedly pruned shop-api items")

                    // Re-include mobile-ios cleanly
                    titleToggleClip.items = ConversationChatterPruner.setZCodeProjectIncluded(true, projectName: "mobile-ios", in: titleToggleClip.items)
                    check(titleToggleClip.items.filter { $0.projectName == "mobile-ios" }.allSatisfy { $0.isIncluded && $0.pruneReason == nil },
                          "setZCodeProjectIncluded(true, mobile-ios) failed to restore mobile-ios items")

                    // Prune by specific Chat Session Title (`Webhook Dead-Letter Queue`)
                    let distinctChats = ConversationChatterPruner.distinctChatSources(in: titleToggleClip.items)
                    if let dlq = distinctChats.first(where: { $0.title == "Webhook Dead-Letter Queue" }) {
                        titleToggleClip.items = ConversationChatterPruner.setChatSourceIncluded(false, forChatKey: dlq.chatKey, in: titleToggleClip.items)
                        check(titleToggleClip.items.filter { ($0.chatId ?? $0.chatTitle) == dlq.chatKey }.allSatisfy { !$0.isIncluded },
                              "setChatSourceIncluded(false) failed to prune Webhook Dead-Letter Queue")
                    } else {
                        problems.append("Suite 20 expected Webhook Dead-Letter Queue in distinctChatSources")
                    }

                    try vault.saveClip(titleToggleClip)

                    // 5. SwiftUI layout smoke test for SavedClipDetailView with hidden titles + source pruning
                    MainActor.assumeIsolated {
                        let stTitle = WorkspaceAppState(vault: vault)
                        let detailHost = NSHostingView(rootView: SavedClipDetailView(state: stTitle, clipId: "clip-title-prune-test"))
                        detailHost.frame = NSRect(x: 0, y: 0, width: 880, height: 700)
                        detailHost.layoutSubtreeIfNeeded()
                        check(detailHost.bounds.width == 880, "SavedClipDetailView with hidden titles/pruned sources failed layout")
                    }
                    report.append("20. Clip title visibility toggles (chat & ZCode project titles) + pruning by chat/project title: OK")
                }

                // 21. Flexible & Smart Vertical Dividers (Unclamped Column Width Estimator, Safe Clamping & Auto-Fit Requests)
                do {
                    let shortW = SmartColumnWidthEstimator.idealMiddleColumnWidth(
                        sessionTitles: ["Hi"],
                        hitTitles: [],
                        showingHits: false,
                        scale: 1.0
                    )
                    let longZCodeTitle = "ZCode Task sess_03667580-50f9-489b-980b-061bd9442dd4"
                    let longW = SmartColumnWidthEstimator.idealMiddleColumnWidth(
                        sessionTitles: [longZCodeTitle],
                        hitTitles: [],
                        showingHits: false,
                        scale: 1.0
                    )
                    let scaledW = SmartColumnWidthEstimator.idealMiddleColumnWidth(
                        sessionTitles: [longZCodeTitle],
                        hitTitles: [],
                        showingHits: false,
                        scale: 1.35
                    )
                    check(longW > shortW && longW >= 460 && longW <= 960,
                          "idealMiddleColumnWidth did not expand adequately for UUID ZCode title: short=\(shortW), long=\(longW)")
                    check(scaledW > longW,
                          "idealMiddleColumnWidth failed to scale with textScaleMultiplier: 1.0x=\(longW), 1.35x=\(scaledW)")

                    let sbW = SmartColumnWidthEstimator.idealSidebarWidth(
                        projectNames: ["very-long-zcode-microservice-project-name"],
                        clipTitles: ["Q4 Architecture & Webhook Idempotency Review"],
                        accountNames: [],
                        folderNames: [],
                        scale: 1.0
                    )
                    check(sbW >= 320 && sbW <= 620, "idealSidebarWidth out of expected range: \(sbW)")

                    let inspW = SmartColumnWidthEstimator.idealInspectorWidth(
                        attachmentNames: ["annual_tax_statement_and_solar_contract_2026_signed_copy.pdf"],
                        scale: 1.0
                    )
                    check(inspW >= 420 && inspW <= 760, "idealInspectorWidth out of expected range: \(inspW)")

                    let clipW = SmartColumnWidthEstimator.idealClipItemsWidth(
                        itemTitles: ["You · ZCode/shop-api · Webhook Idempotency Task"],
                        scale: 1.0
                    )
                    check(clipW >= 400 && clipW <= 860, "idealClipItemsWidth out of expected range: \(clipW)")

                    let clamped = SmartColumnWidthEstimator.clampedDividerPosition(
                        desiredPosition: 1200,
                        minPosition: 240,
                        maxPosition: 680
                    )
                    check(clamped == 680, "clampedDividerPosition failed to protect neighboring pane minimum: \(clamped)")

                    MainActor.assumeIsolated {
                        let stDiv = WorkspaceAppState(vault: vault)
                        stDiv.requestFitMainColumns(.allMainColumns)
                        check(stDiv.dividerFitRequest?.target == .allMainColumns,
                              "requestFitMainColumns did not publish SmartDividerFitRequest")
                        let hostDiv = NSHostingView(rootView: RootWorkspaceView(state: stDiv))
                        hostDiv.frame = NSRect(x: 0, y: 0, width: 1440, height: 860)
                        hostDiv.layoutSubtreeIfNeeded()
                        check(hostDiv.bounds.width == 1440, "RootWorkspaceView with MainSplitViewSmartController failed layout")
                    }
                    report.append("21. Flexible & smart vertical dividers (unclamped splits, auto-fit width estimator, safe clamps): OK")
                }

                // 22. Resizable Clip Excerpt Text Box & Full-Text Preservation (No Trimming + Bulk Restore Originals)
                do {
                    let shortText = "Short note."
                    let longText = Array(repeating: "Detailed service incident correspondence paragraph with timestamps and full verbatim history.", count: 25).joined(separator: "\n\n")
                    let font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
                    let shortH = ResizableTextEditorBox.idealHeight(for: shortText, width: 500, font: font, minHeight: 100, maxHeight: 760)
                    let longH = ResizableTextEditorBox.idealHeight(for: longText, width: 500, font: font, minHeight: 100, maxHeight: 760)
                    check(shortH == 100 && longH > 350 && longH <= 760,
                          "ResizableTextEditorBox.idealHeight unexpected: short=\(shortH), long=\(longH)")

                    var legacyTrimmed = ClipItem(
                        id: "trim-restore-1",
                        clipId: "clip-restore",
                        position: 0,
                        kind: .messageExcerpt,
                        chatId: "c1",
                        chatTitle: "Service Incident",
                        nodeId: "n1",
                        role: "USER",
                        speakerLabel: "You",
                        timestampMs: dec25Ms,
                        sourceQuery: nil,
                        matchSource: nil,
                        language: "",
                        originalText: longText,
                        editedText: String(longText.prefix(1200)) + "\n\n_(…trimmed 53 characters — original kept in Vault)_",
                        transcribedText: "",
                        attachmentId: nil,
                        attachmentName: nil,
                        attachmentMime: nil,
                        attachmentCategoryRaw: nil,
                        attachmentSha256: nil,
                        localFilePath: nil,
                        isIncluded: true
                    )
                    let restored = ClipBuilder.restoreOriginalTexts([legacyTrimmed])
                    check(restored.restoredCount == 1 && restored.items.first?.editedText == longText,
                          "ClipBuilder.restoreOriginalTexts failed to restore full untrimmed original text")
                    legacyTrimmed.editedText = longText
                    check(ClipBuilder.restoreOriginalTexts([legacyTrimmed]).restoredCount == 0,
                          "ClipBuilder.restoreOriginalTexts reported non-zero count for already-untrimmed item")

                    MainActor.assumeIsolated {
                        var h: CGFloat = 220
                        var txt = longText
                        let boxHost = NSHostingView(rootView: ResizableTextEditorBox(
                            text: Binding(get: { txt }, set: { txt = $0 }),
                            height: Binding(get: { h }, set: { h = $0 }),
                            font: .system(size: 12.5),
                            nsFont: font,
                            defaultsKey: "selftest_editor_h"
                        ))
                        boxHost.frame = NSRect(x: 0, y: 0, width: 520, height: 260)
                        boxHost.layoutSubtreeIfNeeded()
                        check(boxHost.bounds.width == 520, "ResizableTextEditorBox failed layout")
                    }
                    report.append("22. Resizable excerpt text box (drag + double-click fit) & no-trim full-text restore: OK")
                }

                // 23. Standalone Per-Clip Window (`SavedClipWindowView` + WindowGroup ID)
                do {
                    check(SavedClipWindowView.windowID == "saved-clip-window", "Unexpected SavedClipWindowView.windowID")
                    MainActor.assumeIsolated {
                        let stWin = WorkspaceAppState(vault: vault)
                        let winHost = NSHostingView(rootView: SavedClipWindowView(state: stWin, clipId: "clip-title-prune-test"))
                        winHost.frame = NSRect(x: 0, y: 0, width: 1080, height: 740)
                        winHost.layoutSubtreeIfNeeded()
                        check(winHost.bounds.width == 1080 && winHost.bounds.height == 740,
                              "SavedClipWindowView failed standalone window layout")
                    }
                    report.append("23. Standalone macOS window per Saved Clip (SavedClipWindowView): OK")
                }

                // 24. Clip Window Hide Toggles for Chat Conversation Title Groups & ZCode Project Title Groups
                do {
                    if var grpClip = vault.fetchClip(id: "clip-title-prune-test") {
                        grpClip.hiddenZCodeProjects = ["mobile-ios"]
                        grpClip.hiddenChatKeys = ["zcode:sess_t3"]
                        try vault.saveClip(grpClip)

                        let reloadedGrp = vault.fetchClip(id: "clip-title-prune-test")
                        check(reloadedGrp?.hiddenZCodeProjects == ["mobile-ios"]
                              && reloadedGrp?.hiddenChatKeys == ["zcode:sess_t3"],
                              "SQLite round-trip lost hiddenZCodeProjects / hiddenChatKeys")

                        // Verify SwiftUI layout of SavedClipWindowView with hidden groups in both By Chat & By ZCode Project modes
                        MainActor.assumeIsolated {
                            let stGrp = WorkspaceAppState(vault: vault)
                            UserDefaults.standard.set(ClipGroupByMode.byZCodeProject.rawValue, forKey: "clipGroupByMode_v1")
                            let projHost = NSHostingView(rootView: SavedClipWindowView(state: stGrp, clipId: "clip-title-prune-test"))
                            projHost.frame = NSRect(x: 0, y: 0, width: 1080, height: 740)
                            projHost.layoutSubtreeIfNeeded()
                            check(projHost.bounds.width == 1080, "SavedClipWindowView (byZCodeProject + hidden groups) failed layout")

                            UserDefaults.standard.set(ClipGroupByMode.byChat.rawValue, forKey: "clipGroupByMode_v1")
                            let chatHost = NSHostingView(rootView: SavedClipWindowView(state: stGrp, clipId: "clip-title-prune-test"))
                            chatHost.frame = NSRect(x: 0, y: 0, width: 1080, height: 740)
                            chatHost.layoutSubtreeIfNeeded()
                            check(chatHost.bounds.width == 1080, "SavedClipWindowView (byChat + hidden groups) failed layout")
                        }
                    } else {
                        problems.append("Suite 24 expected clip-title-prune-test in Vault")
                    }
                    report.append("24. Clip window hide toggles for Chat Conversation & ZCode Project title groups: OK")
                }

                // 25. Synthetic Agent-Harness Reminder Filter ("Only What I Said", Chatter Pruner, Search & ZCode Import)
                do {
                    let harnessNudge = "The user hasn't heard from you in a while. As you continue, keep them updated when there's something to tell — a finding, a change of plan, The TodoWrite tool hasn't been used recently. If you're working on tasks that would benefit from tracking progress, consider using the TodoWrite tool to track progress. Also consider cleaning up the todo list if has become stale and no longer matches what you are working on. Only use it if it's relevant to the current work. This is just a gentle reminder - ignore if not applicable"
                    check(AgentHarnessFilter.isPureHarnessReminder(harnessNudge),
                          "AgentHarnessFilter failed to classify ZCode harness reminder as pure harness reminder")

                    let realUserPrompt = "Please inspect our Tesla service invoice and compare the labor rate."
                    check(!AgentHarnessFilter.isPureHarnessReminder(realUserPrompt),
                          "AgentHarnessFilter falsely flagged a normal user prompt")

                    let mixedPrompt = "\(realUserPrompt)\n<system-reminder>The TodoWrite tool hasn't been used recently.</system-reminder>"
                    check(!AgentHarnessFilter.isPureHarnessReminder(mixedPrompt),
                          "AgentHarnessFilter falsely classified mixed real prompt + reminder as pure reminder")
                    check(AgentHarnessFilter.stripHarnessReminders(mixedPrompt) == realUserPrompt,
                          "AgentHarnessFilter.stripHarnessReminders did not cleanly preserve user prompt: \(AgentHarnessFilter.stripHarnessReminders(mixedPrompt))")

                    // ClipItem.isUserSaid immediately excludes harness reminders from "Only What I Said"
                    let nudgeItem = ClipItem(
                        id: "ci-nudge", clipId: "c-nudge", position: 0, kind: .messageExcerpt,
                        chatId: "chat-nudge", chatTitle: "ZCode Task", nodeId: "n1",
                        role: "USER", speakerLabel: "You", timestampMs: dec25Ms,
                        sourceQuery: nil, matchSource: nil, language: "",
                        originalText: harnessNudge, editedText: harnessNudge, transcribedText: "",
                        attachmentId: nil, attachmentName: nil, attachmentMime: nil,
                        attachmentCategoryRaw: nil, attachmentSha256: nil, localFilePath: nil,
                        isIncluded: true, turnIndex: 0
                    )
                    let realItem = ClipItem(
                        id: "ci-real", clipId: "c-nudge", position: 1, kind: .messageExcerpt,
                        chatId: "chat-nudge", chatTitle: "ZCode Task", nodeId: "n2",
                        role: "USER", speakerLabel: "You", timestampMs: dec25Ms + 1000,
                        sourceQuery: nil, matchSource: nil, language: "",
                        originalText: realUserPrompt, editedText: realUserPrompt, transcribedText: "",
                        attachmentId: nil, attachmentName: nil, attachmentMime: nil,
                        attachmentCategoryRaw: nil, attachmentSha256: nil, localFilePath: nil,
                        isIncluded: true, turnIndex: 1
                    )
                    check(!nudgeItem.isUserSaid && realItem.isUserSaid,
                          "ClipItem.isUserSaid failed to filter out harness reminder while keeping real user turn")

                    // Chatter pruner automatically unchecks harness reminders with "Agent system reminder"
                    let prunedNudge = ConversationChatterPruner.reapplyPrunePreset(.topicFocused, userSaidOnly: true, to: [nudgeItem, realItem])
                    check(!prunedNudge[0].isIncluded && prunedNudge[0].pruneReason == "Agent system reminder",
                          "ConversationChatterPruner failed to prune harness reminder: included=\(prunedNudge[0].isIncluded), reason=\(prunedNudge[0].pruneReason ?? "nil")")

                    // VaultStore search with speaker == .userOnly excludes harness reminders stored with role=USER
                    let nudgeNode = MessageNode(
                        chatId: "chat-harness-filter", nodeId: "hn1", parentId: nil, childrenIds: ["hn2"],
                        role: "USER", timestampMs: dec25Ms + 60_000,
                        text: harnessNudge, thinking: "", toolsSummary: "", toolCalls: [],
                        modelOrProvider: "You", origin: .zcodeImport, contentHash: VaultStore.sha256Hex("hn1"), attachments: []
                    )
                    let realNode = MessageNode(
                        chatId: "chat-harness-filter", nodeId: "hn2", parentId: "hn1", childrenIds: [],
                        role: "USER", timestampMs: dec25Ms + 61_000,
                        text: "TodoWrite tracking question: can we export our task checklist?",
                        thinking: "", toolsSummary: "", toolCalls: [],
                        modelOrProvider: "You", origin: .zcodeImport, contentHash: VaultStore.sha256Hex("hn2"), attachments: []
                    )
                    try vault.upsertSessionGraph(
                        chatId: "chat-harness-filter", accountEmail: "ZCode Local", title: "Harness Filter Test",
                        createdAtMs: dec25Ms + 60_000, updatedAtMs: dec25Ms + 61_000, capturedAtMs: dec25Ms + 61_000,
                        activeLeafId: "hn2", nodes: [nudgeNode, realNode], snapshotFolder: nil, sourceKind: .zcode
                    )
                    let userOnlyHits = vault.searchHits(
                        query: "TodoWrite",
                        filter: SearchFilter(speaker: .userOnly, mode: .keywordOnly)
                    ).filter { $0.chatId == "chat-harness-filter" }
                    check(userOnlyHits.map(\.nodeId) == ["hn2"],
                          "SearchSpeakerFilter.userOnly leaked harness reminder hn1: \(userOnlyHits.map(\.nodeId))")

                    report.append("25. Agent-harness reminder filter (Only What I Said, pruner, search & ZCode import): OK")
                }

                // 26. Selected-Only Export / Use Elsewhere & Save Only Selected Items as New Clip
                do {
                    if let sourceClip = vault.fetchClip(id: "clip-title-prune-test") {
                        // `clip-title-prune-test` has `hiddenZCodeProjects = ["mobile-ios"]` and `hiddenChatKeys = ["zcode:sess_t3"]`
                        let effAll = ClipBuilder.effectiveSelectedClip(from: sourceClip, itemFilter: .all)
                        check(!effAll.items.isEmpty
                              && effAll.items.allSatisfy(\.isIncluded)
                              && !effAll.items.contains(where: { $0.projectName == "mobile-ios" })
                              && !effAll.items.contains(where: { $0.chatId == "zcode:sess_t3" }),
                              "effectiveSelectedClip(.all) leaked unchecked items, hidden ZCode project, or hidden chat group")

                        let effUser = ClipBuilder.effectiveSelectedClip(from: sourceClip, itemFilter: .userSaidOnly)
                        check(effUser.items.allSatisfy { $0.isIncluded && $0.isUserSaid }
                              && !effUser.items.contains(where: { $0.projectName == "mobile-ios" }),
                              "effectiveSelectedClip(.userSaidOnly) leaked non-user or hidden items")

                        // Exported Markdown & JSON from effectiveSelectedClip contain zero hidden/unselected content or pruned-gap noise
                        let selMD = ClipQueryFormatter.formatExportText(clip: effAll, format: .promptMarkdown)
                        check(!selMD.contains("APNs") && !selMD.contains("dead-letter") && !selMD.contains("pruned turn"),
                              "formatExportText on effectiveSelectedClip leaked hidden groups or pruned-turn gap markers")

                        // Saving effectiveSelectedClip as a new Clip preserves original clip untouched
                        let newCleanId = "clip-selected-only-new"
                        let newClean = SavedClip(
                            id: newCleanId,
                            title: "Selected Only Clean Clip",
                            notes: "",
                            mode: .staticSnapshot,
                            queryRecipe: nil,
                            defaultPrompt: sourceClip.defaultPrompt,
                            tags: [],
                            isPinned: false,
                            createdAtMs: dec25Ms + 70_000,
                            updatedAtMs: dec25Ms + 70_000,
                            items: effAll.items.enumerated().map { (i, it) in
                                it.clonedForClip(newCleanId, position: i)
                            },
                            runCount: 0,
                            showChatTitles: sourceClip.showChatTitles,
                            showZCodeProjectNames: sourceClip.showZCodeProjectNames
                        )
                        try vault.saveClip(newClean)
                        let fetchedClean = vault.fetchClip(id: newCleanId)
                        let fetchedOrig = vault.fetchClip(id: "clip-title-prune-test")
                        check(fetchedClean?.items.count == effAll.items.count
                              && (fetchedOrig?.items.count ?? 0) > (fetchedClean?.items.count ?? 0),
                              "Saving selected-only as new Clip failed or mutated original Clip")
                    } else {
                        problems.append("Suite 26 expected clip-title-prune-test in Vault")
                    }
                    report.append("26. Selected-only Use Elsewhere / Export & Save Only Selected as New Clip: OK")
                }
            }
        } catch {
            problems.append("vault/search/compact test threw: \(error.localizedDescription)")
        }

        // 8. macOS 26 Native Frameworks Status
        let appleAI = FollowUpService.isAppleOnDeviceAIAvailable
        let speechOK = SpeechTranscriber.isAvailable
        let embOK = NLEmbedding.sentenceEmbedding(for: .english) != nil
        check(embOK, "Apple NLEmbedding English vector unavailable")
        report.append("10. macOS 26 native frameworks: FoundationModels=\(appleAI ? "available" : "unavailable"), SpeechTranscriber=\(speechOK), NLEmbedding=\(embOK)")

        var outLines: [String] = []
        for line in report {
            outLines.append("  \(line)")
        }
        let exitCode: Int
        if problems.isEmpty {
            outLines.append("result: OK")
            exitCode = 0
        } else {
            for p in problems {
                outLines.append("  PROBLEM: \(p)")
            }
            outLines.append("result: FAILED (\(problems.count) problem(s))")
            exitCode = 4
        }
        let fullText = outLines.joined(separator: "\n") + "\n"
        print(fullText, terminator: "")
        let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("zai-mac-selftest.txt")
        try? fullText.write(to: reportURL, atomically: true, encoding: .utf8)
        return exitCode
    }

    /// Dry-run verification (`--import-selftest`) that imports existing `Documents/Z.ai Backups`
    /// into a throwaway temporary SQLite database and deletes it afterwards, printing counts only.
    static func runLiveBackupDryImportCheck() -> Int {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("zai-import-dryrun-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let dbURL = tempDir.appendingPathComponent("dryrun.sqlite")
            let vault = try VaultStore(dbURL: dbURL, backupRootURL: VaultStore.defaultBackupRootURL)
            let importedEntries = vault.importExistingBackupsIfNeeded()
            let sessions = vault.fetchAllSessions()
            let attachments = vault.fetchAttachments()
            print("dry-run backup import: OK (\(importedEntries) snapshot chat file(s) -> \(sessions.count) unique session(s), \(attachments.count) attachment record(s))")
            return 0
        } catch {
            print("dry-run backup import: FAILED (\(error.localizedDescription))")
            return 4
        }
    }
}
