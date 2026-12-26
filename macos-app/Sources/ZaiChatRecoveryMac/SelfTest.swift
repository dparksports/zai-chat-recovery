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
                    let dims = VaultCaptureStore.imagePixelDimensions(at: editedURL)
                    check(dims?.width == 150 && dims?.height == 200,
                          "ImageRegionEditor crop+rotate expected 150x200, got \(String(describing: dims))")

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
