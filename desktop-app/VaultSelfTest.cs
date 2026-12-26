// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Comprehensive cross-platform .NET 10 Vault self-test suite verifying feature
// parity with macOS 26+ across Windows 10/11 and Linux:
// 1. SQLite DAG branches, non-destructive follow-up & revision diffs
// 2. Calendar Time Travel (On This Day + Vault State As Of Day)
// 3. Hybrid FTS5 + PDF FlateDecode text + Semantic Vector Search
// 4. Cross-snapshot attachment self-healing lookup & zai-recovery/3 backup importer
// 5. Plain-language smart compression, code draft deduplication & fence parser
// 6. Cherry-pick basket, SkiaSharp multimodal photo/PDF prep, Second Opinion & [S#]/[F#]/[R1] provenance
// 7. SkiaSharp region crop, 90° rotate, red-box highlight & Phone QR generator.

using System.IO.Compression;
using System.Text;
using SkiaSharp;

namespace ZaiChatRecovery.Desktop;

internal static class VaultSelfTest
{
    public static (bool Ok, string Summary) RunInlineChecks()
    {
        var problems = new List<string>();
        var report = new List<string>();

        void Check(bool condition, string message)
        {
            if (!condition) problems.Add(message);
        }

        string tempRoot = Path.Combine(Path.GetTempPath(), "zai-dotnet-vault-selftest-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempRoot);

        try
        {
            string dbPath = Path.Combine(tempRoot, "vault", "library.sqlite");
            string backupsDir = Path.Combine(tempRoot, "Backups");
            Directory.CreateDirectory(backupsDir);

            using var vault = new VaultStore(dbPath, backupsDir);

            long oct14Ms = 1_791_990_000_000L; // 2026-10-14 15:00 UTC
            long dec13Ms = 1_797_184_800_000L; // 2026-12-13 18:00 UTC

            // 1. Offline attachment + DAG Revision 1 & Revision 2 (Title Rename + Branch Regeneration)
            string snap1Name = "2026-10-14 1500";
            string snap1Dir = Path.Combine(backupsDir, snap1Name);
            string relAtt = "attachments/chat-001/001_roof_quote.txt";
            string attFile = Path.Combine(snap1Dir, relAtt.Replace('/', Path.DirectorySeparatorChar));
            Directory.CreateDirectory(Path.GetDirectoryName(attFile)!);
            string quoteBody = "Contractor estimate: cedar shingle roof repair total $8,450 with 15-year warranty.";
            File.WriteAllText(attFile, quoteBody, Encoding.UTF8);
            long quoteBytes = new FileInfo(attFile).Length;
            string? extracted = AttachmentTextExtractor.ExtractText(attFile, AttachmentCategory.Document);

            var attRec = new AttachmentRecord
            {
                Id = "chat-001|u1|f-roof|0",
                ChatId = "chat-001",
                ChatTitle = "New Chat",
                MessageNodeId = "u1",
                Role = "USER",
                TimestampMs = oct14Ms,
                ZFileId = "f-roof",
                SourceUrl = "https://chat.z.ai/api/v1/files/f-roof/content",
                Name = "roof_quote.txt",
                Kind = "file",
                MimeType = "text/plain",
                DeclaredSize = quoteBytes,
                ActualSize = quoteBytes,
                Sha256 = VaultStore.Sha256File(attFile),
                LocalRelativePath = relAtt,
                OnlineState = AttachmentOnlineState.Available,
                OfflineState = AttachmentOfflineState.VerifiedOnDisk,
                ExtractedText = extracted
            };

            var u1 = new MessageNode
            {
                ChatId = "chat-001", NodeId = "u1", ParentId = null, ChildrenIds = new List<string> { "a1" },
                Role = "USER", TimestampMs = oct14Ms,
                Text = "Can you review this contractor quote and draft our pricing script?",
                ModelOrProvider = "You", Origin = MessageOriginKind.ZaiSync,
                ContentHash = VaultStore.Sha256Hex("u1-v1"),
                Attachments = new List<AttachmentRecord> { attRec }
            };
            var a1 = new MessageNode
            {
                ChatId = "chat-001", NodeId = "a1", ParentId = "u1", ChildrenIds = new List<string>(),
                Role = "ASSISTANT", TimestampMs = oct14Ms + 5000,
                Text = "Initial draft:\n```python\ndef compute_annual_discount(base_price, tier_rate):\n    subtotal = base_price * (1.0 - tier_rate)\n    return round(subtotal, 2)\n```",
                Thinking = "Thinking about discount formula...",
                ToolsSummary = "calculator",
                ToolCalls = new List<ToolCallRecord> { new("calculator", "{}", "8450") },
                ModelOrProvider = "glm-5", Origin = MessageOriginKind.ZaiSync,
                ContentHash = VaultStore.Sha256Hex("a1-v1")
            };

            var rev1 = vault.UpsertSessionGraph(
                "chat-001", "dan@example.invalid", "New Chat", oct14Ms, oct14Ms + 5000, oct14Ms + 10_000,
                "a1", new List<MessageNode> { u1, a1 }, snap1Name);
            Check(rev1 is not null, "initial revision was not created");

            // Revision 2: title renamed + a1 regenerated onto sibling branch a1_alt + u2 added
            var u1Forked = new MessageNode
            {
                ChatId = "chat-001", NodeId = "u1", ParentId = null, ChildrenIds = new List<string> { "a1", "a1_alt" },
                Role = "USER", TimestampMs = oct14Ms,
                Text = u1.Text, ModelOrProvider = "You", Origin = MessageOriginKind.ZaiSync,
                ContentHash = u1.ContentHash, Attachments = new List<AttachmentRecord> { attRec }
            };
            var a1Alt = new MessageNode
            {
                ChatId = "chat-001", NodeId = "a1_alt", ParentId = "u1", ChildrenIds = new List<string> { "u2" },
                Role = "ASSISTANT", TimestampMs = dec13Ms,
                Text = "Updated draft with tax:\n```python\ndef compute_annual_discount(base_price, tier_rate, tax_rate=0.08):\n    subtotal = base_price * (1.0 - tier_rate)\n    return round(subtotal * (1.0 + tax_rate), 2)\n```",
                Thinking = "Refining with tax_rate...", ModelOrProvider = "glm-5", Origin = MessageOriginKind.ZaiSync,
                ContentHash = VaultStore.Sha256Hex("a1-alt")
            };
            var u2 = new MessageNode
            {
                ChatId = "chat-001", NodeId = "u2", ParentId = "a1_alt", ChildrenIds = new List<string>(),
                Role = "USER", TimestampMs = dec13Ms + 2000,
                Text = "Should we lock in the 15-year warranty before winter?",
                ModelOrProvider = "You", Origin = MessageOriginKind.ZaiSync,
                ContentHash = VaultStore.Sha256Hex("u2")
            };

            var rev2 = vault.UpsertSessionGraph(
                "chat-001", "dan@example.invalid", "Home Roof & Discount Model", oct14Ms, dec13Ms + 2000, dec13Ms + 5000,
                "u2", new List<MessageNode> { u1Forked, a1Alt, u2 }, snap1Name);
            Check(rev2 is not null, "second revision was not created");
            var revsAfter2 = vault.FetchRevisions("chat-001");
            Check(revsAfter2.Count == 2, $"expected 2 revisions, got {revsAfter2.Count}");
            Check(revsAfter2[0].Events.Any(e => e.Kind == "title_renamed"), "title rename event missing in diff");
            Check(revsAfter2[0].Events.Any(e => e.Kind == "reply_regenerated"), "branch regeneration event missing in diff");

            var threadLatest = vault.FetchConversationThread("chat-001");
            Check(threadLatest.AllNodes.ContainsKey("a1") && threadLatest.AllNodes.ContainsKey("a1_alt"),
                "regeneration branch was lost from DAG");

            // Revision 3: Local follow-up exchange
            vault.AppendFollowUpExchange(
                "chat-001", null,
                "Summarize the warranty terms.",
                "The quote includes a 15-year warranty on cedar shingles for $8,450.",
                "Local (llama3.2)", MessageOriginKind.LocalFollowUp);
            Check(vault.FetchRevisions("chat-001").Count == 3, "follow-up did not append 3rd revision");
            report.Add("DAG branches, diffs & follow-ups: OK");

            // 2. Calendar Time Travel ("On This Day" + "Vault State As Of Day")
            var oct14DayStart = new DateTimeOffset(2026, 10, 14, 0, 0, 0, TimeSpan.Zero);
            var onOct14 = vault.TimeTravelSessions(oct14DayStart, TimeTravelMode.OnThisDay);
            Check(onOct14.Count == 1 && onOct14[0].JumpToNodeId == "u1", "On This Day lookup failed for Oct 14");

            var asOfOct14 = vault.TimeTravelSessions(oct14DayStart, TimeTravelMode.LibraryAsOfDay);
            Check(asOfOct14.Count == 1 && asOfOct14[0].Session.Title == "New Chat" && asOfOct14[0].Session.MessageCount == 2,
                $"Vault State As Of Oct 14 did not reconstruct original title & 2-message state (got {asOfOct14.FirstOrDefault().Session?.Title}, {asOfOct14.FirstOrDefault().Session?.MessageCount})");
            report.Add("calendar time travel: OK");

            // 3. Hybrid Search (Exact FTS5 + Inside Attachment Text + Semantic Meaning)
            var exactHit = vault.Search("8450 cedar shingle");
            Check(exactHit.FirstOrDefault()?.ChatId == "chat-001", "attachment text FTS5 search missed roof_quote.txt");

            var codeHit = vault.Search("compute_annual_discount");
            Check(codeHit.FirstOrDefault()?.ChatId == "chat-001", "code identifier FTS5 search missed chat-001");

            var semHit = vault.Search("roofing contractor price");
            Check(semHit.Any(h => h.ChatId == "chat-001"), "hybrid/semantic search missed chat-001");
            report.Add("hybrid FTS5 + semantic vector search: OK");

            // 4. Cross-Snapshot Self-Healing Lookup + zai-recovery/3 Importer (String/Null tool_calls)
            var heal = vault.FindExistingVerifiedAttachment("f-roof", "roof_quote.txt", quoteBytes);
            Check(heal is not null, "cross-snapshot attachment self-healing lookup missed verified copy");

            string importSnapDir = Path.Combine(backupsDir, "2026-12-20 0915");
            Directory.CreateDirectory(importSnapDir);
            string zaiV3Json = """
                {
                  "schema": "zai-recovery/3",
                  "id": "chat-import-v3",
                  "account_email": "dan@example.invalid",
                  "title": "Imported Tool-Call Backup",
                  "created_at": 1797750000000,
                  "updated_at": 1797750060000,
                  "messages": [
                    { "id": "im-u1", "role": "USER", "stamp": "2026-12-20 09:15", "text": "Search permit rules", "thinking": "", "tools": "" },
                    {
                      "id": "im-a1", "role": "ASSISTANT", "stamp": "2026-12-20 09:16", "text": "Checked city permit portal.",
                      "thinking": "Calling search tool", "tools": "web_search; calc",
                      "tool_calls": [
                        { "name": "web_search", "arguments": "{\"query\":\"solar permit\"}", "results": null },
                        { "name": "calc", "arguments": null, "results": 42 }
                      ]
                    }
                  ]
                }
                """;
            File.WriteAllText(Path.Combine(importSnapDir, "chat-import-v3.json"), zaiV3Json, Encoding.UTF8);
            int importedCount = vault.ImportExistingBackupsIfNeeded();
            Check(importedCount == 1, $"ImportExistingBackupsIfNeeded expected 1 imported chat, got {importedCount}");
            var importedCalls = vault.FetchConversationThread("chat-import-v3").Messages.LastOrDefault()?.ToolCalls ?? new();
            Check(importedCalls.Count == 2 && importedCalls[0].ArgumentsJson == "{\"query\":\"solar permit\"}" && importedCalls[0].ResultsJson is null,
                "imported zai-recovery/3 tool_calls mismatch");
            report.Add("self-healing & zai-recovery/3 importer: OK");

            // 5. Plain-Language Smart Compression & Near-Duplicate Code Draft Collapsing
            var compMsgs = new List<MessageNode> { u1, a1, a1Alt, u2 };
            var src = new ConversationCompactor.SourceChat("chat-001", "Home Roof & Discount Model", "2026-12-13", compMsgs);
            var opts = new CompactOptions { Level = CompactLevel.KeyTakeaways, CollapseOlderDrafts = true };
            var comp = ConversationCompactor.Compact(new List<ConversationCompactor.SourceChat> { src }, opts);
            Check(comp.CollapsedDraftCount == 1, $"expected 1 older revised code draft collapsed, got {comp.CollapsedDraftCount}");
            Check(comp.Markdown.Contains("tax_rate=0.08", StringComparison.Ordinal), "latest code version lost during compression");
            Check(comp.Markdown.Contains("15-year warranty before winter", StringComparison.Ordinal), "trailing unanswered question lost during compression");
            Check(comp.Markdown.Contains("roof_quote.txt", StringComparison.Ordinal), "attachment reference missing from compacted brief");

            var segs = ConversationCompactor.SplitMarkdownSegments("```python\nx = 1\n```\nPlain prose.");
            Check(segs.Count == 2 && segs[0].IsCode && !segs[1].IsCode, "leading code fence inverted segments");
            report.Add("smart compression & code dedup: OK");

            // 6. Cherry-Pick Basket, Multimodal Photo/PDF Prep, Second Opinion & [S#]/[F#]/[R1] Provenance
            string samplePhotoPath = Path.Combine(tempRoot, "sample_chart.png");
            using (var bmp = new SKBitmap(240, 160))
            {
                using var c = new SKCanvas(bmp);
                c.Clear(SKColors.RoyalBlue);
                using var img = SKImage.FromBitmap(bmp);
                using var d = img.Encode(SKEncodedImageFormat.Png, 100);
                File.WriteAllBytes(samplePhotoPath, d.ToArray());
            }

            string samplePdfPath = Path.Combine(tempRoot, "sample_invoice.pdf");
            WriteMinimalFlatePdf(samplePdfPath, "Invoice #2026-99 Total $4,200 Net-30");

            var prepPhoto = MultimodalPreparer.PrepareFile(samplePhotoPath);
            Check(prepPhoto?.Category == AttachmentCategory.Image && (prepPhoto.JpegBase64?.Length ?? 0) > 100,
                "multimodal photo prep failed to produce JPEG base64");

            var prepPdf = MultimodalPreparer.PrepareFile(samplePdfPath);
            Check(prepPdf?.MimeType == "application/pdf" && (prepPdf.PdfBase64?.Length ?? 0) > 50,
                "multimodal PDF prep failed to produce PDF base64");
            Check(prepPdf?.ExtractedText?.Contains("4,200", StringComparison.Ordinal) == true,
                $"PDF FlateDecode text extractor missed invoice text ({prepPdf?.ExtractedText ?? "null"})");

            var altReviewer = FollowUpService.SuggestReviewerProvider("glm-5", FollowUpProviderKind.ZaiApi);
            Check(altReviewer != FollowUpProviderKind.ZaiApi && altReviewer != FollowUpProviderKind.ZaiWeb,
                $"SuggestReviewerProvider did not pick an independent provider for glm-5: {altReviewer}");

            var basket = new List<CherryPickItem>
            {
                new()
                {
                    Id = "msg|chat-001|u1", Kind = CherryPickKind.MessageExcerpt,
                    ChatId = "chat-001", ChatTitle = "Home Roof & Discount Model", NodeId = "u1",
                    Role = "USER", Author = "You", EditableText = u1.Text
                },
                new()
                {
                    Id = "code|chat-001|a1_alt", Kind = CherryPickKind.CodeSnippet,
                    ChatId = "chat-001", ChatTitle = "Home Roof & Discount Model", NodeId = "a1_alt",
                    Language = "python", EditableText = "return round(subtotal, 2)"
                },
                new() { Id = "file|photo", Kind = CherryPickKind.LocalFile, LocalFilePath = samplePhotoPath },
                new() { Id = "file|pdf", Kind = CherryPickKind.LocalFile, LocalFilePath = samplePdfPath }
            };

            var assembled = CherryPickAssembler.Assemble(basket, vault);
            Check(assembled.PreparedFiles.Count == 2, "CherryPickAssembler missed prepared photo/PDF");
            Check(assembled.SourceRefs.Any(r => r.Tag == "S1" && r.OriginSpeaker == "You"), "missing [S1] speaker provenance");
            Check(assembled.SourceRefs.Any(r => r.Label == "sample_invoice.pdf"), "missing PDF [F#] provenance");

            string primaryAnswer = "Based on your roof quote [S1, F1], the total is $8,450, whereas sample_invoice.pdf shows a $4,200 Net-30 deposit [F2].";
            var primaryProv = ProvenanceAnalyzer.BuildProvenance("Z.ai (glm-4-plus)", primaryAnswer, assembled.SourceRefs);
            Check(primaryProv.Attributions.Count > 0 && primaryProv.Attributions[0].CitedTags.Contains("S1"),
                "ProvenanceAnalyzer failed to map inline [S1] citation");

            string reviewAnswer = "Reviewing Z.ai's answer [R1] against Invoice #2026-99 ($4,200 Net-30), $4,200 is 49.7% of $8,450 ($25 short of 50%).";
            var r1Ref = new ContextSourceRef("R1", "Reviewed AI Response", "Response by Z.ai (glm-4-plus)", "Z.ai (glm-4-plus)", null, null, null, primaryAnswer, null);
            var reviewRefs = new List<ContextSourceRef> { r1Ref };
            reviewRefs.AddRange(assembled.SourceRefs);
            var reviewProv = ProvenanceAnalyzer.BuildProvenance(
                "Claude (claude-sonnet-4-5)", reviewAnswer, reviewRefs, "Z.ai (glm-4-plus)", PeerReviewFocus.AccuracyAndBlindSpots.DisplayName());

            string synthId = vault.CreateCherryPickedSession(
                "Combined Roof & Invoice Check", assembled.ContextMarkdown,
                "Compare the $8,450 roof quote against the $4,200 invoice.",
                primaryAnswer, "Z.ai (glm-4-plus)", assembled.AttachmentRecords, primaryProv);
            vault.AppendFollowUpExchange(
                synthId, null, "Second opinion request:", reviewAnswer,
                "Claude (claude-sonnet-4-5) · Reviewing Z.ai (glm-4-plus)",
                MessageOriginKind.PeerReview, null, reviewProv);

            var synthThread = vault.FetchConversationThread(synthId);
            var persistedReplies = synthThread.Messages.Where(m => !m.IsUser).ToList();
            Check(persistedReplies.Count == 2
                  && persistedReplies[0].Provenance?.ProviderName == "Z.ai (glm-4-plus)"
                  && persistedReplies[1].Provenance?.ReviewedProvider == "Z.ai (glm-4-plus)",
                "SQLite round-trip lost ResponseProvenance on saved messages");
            Check(vault.Search("4200 Net-30").Any(h => h.ChatId == synthId),
                "PDF text attached to cherry-picked session was not indexed in FTS5 search");
            report.Add("cherry-pick, PDF/photo prep & [S#]/[F#]/[R1] provenance: OK");

            // 7. SkiaSharp Region Crop (50%x50%) + 90° Rotate + Red Highlight & Phone QR Pairing
            string rawScreenPath = Path.Combine(tempRoot, "raw_screen.png");
            using (var rawBmp = new SKBitmap(400, 300))
            {
                using var c = new SKCanvas(rawBmp);
                c.Clear(SKColors.White);
                using var img = SKImage.FromBitmap(rawBmp);
                using var d = img.Encode(SKEncodedImageFormat.Png, 100);
                File.WriteAllBytes(rawScreenPath, d.ToArray());
            }
            string editedScreenPath = Path.Combine(tempRoot, "edited_screen.png");
            ImageRegionEditor.RenderEditedImage(
                rawScreenPath,
                new NormalizedRect(0.0, 0.0, 0.5, 0.5),
                quarterTurnsClockwise: 1,
                flipHorizontal: false,
                new[] { new NormalizedRect(0.1, 0.1, 0.4, 0.4) },
                editedScreenPath);
            var dims = VaultCaptureStore.GetImageDimensions(editedScreenPath);
            Check(dims is { Width: 150, Height: 200 }, $"ImageRegionEditor crop+rotate expected 150x200, got {dims}");

            using var qrBmp = PhonePairingConfig.RenderPairingQrBitmap(new PhonePairingConfig().PairingUrlString);
            Check(qrBmp.Width == 260 && qrBmp.Height == 260, "Phone QR pairing bitmap failed to render");
            report.Add("screen/camera crop, red-highlight & QR pairing: OK");

            // 8. ZCode Live SQLite Online-Backup Import (Projects + Subagents + Todos + Secret Blocklist) & .zcodetransfer Round-Trip
            string zcodeRoot = Path.Combine(tempRoot, "dot-zcode");
            Directory.CreateDirectory(Path.Combine(zcodeRoot, "v2"));
            Directory.CreateDirectory(Path.Combine(zcodeRoot, "cli", "db"));
            string artDir = Path.Combine(zcodeRoot, "cli", "artifacts", "sess_t1");
            Directory.CreateDirectory(artDir);
            File.WriteAllText(Path.Combine(artDir, "webhook_spec.md"), "Architecture spec: idempotent payment webhook.");
            File.WriteAllText(Path.Combine(artDir, "credentials.json"), "{\"secret\":\"MUST_NEVER_IMPORT\"}");

            using (var idxConn = new Microsoft.Data.Sqlite.SqliteConnection($"Data Source={Path.Combine(zcodeRoot, "v2", "tasks-index.sqlite")};Pooling=False"))
            {
                idxConn.Open();
                using var cmd = idxConn.CreateCommand();
                cmd.CommandText = """
                    PRAGMA journal_mode = WAL;
                    CREATE TABLE projects (project_id TEXT PRIMARY KEY, host_id TEXT, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, created_at INTEGER, updated_at INTEGER);
                    CREATE TABLE project_roots (project_id TEXT, root_path TEXT, position INTEGER, is_primary INTEGER);
                    CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, workspace_identity TEXT, task_id TEXT, title TEXT, task_status TEXT, mode TEXT, model TEXT, created_at INTEGER, updated_at INTEGER, pinned INTEGER, archived INTEGER, deleted INTEGER, cli_deleted INTEGER, host_id TEXT, root_path TEXT, project_id TEXT, meta_json TEXT);
                    INSERT INTO projects VALUES ('p-shop', 'local', 'shop-api', 0, 1, 0, 1791990000000, 1797184800000);
                    INSERT INTO project_roots VALUES ('p-shop', '/tmp/shop-api', 0, 1);
                    INSERT INTO tasks VALUES ('/tmp/shop-api', '/tmp/shop-api', NULL, 'sess_t1', 'Webhook Idempotency Task', 'running', 'build', 'glm-5', 1791990000000, 1797184800000, 1, 0, 0, 0, 'local', '/tmp/shop-api', 'p-shop', '{}');
                    """;
                cmd.ExecuteNonQuery();
            }
            using (var cliConn = new Microsoft.Data.Sqlite.SqliteConnection($"Data Source={Path.Combine(zcodeRoot, "cli", "db", "db.sqlite")};Pooling=False"))
            {
                cliConn.Open();
                using var cmd = cliConn.CreateCommand();
                cmd.CommandText = """
                    PRAGMA journal_mode = WAL;
                    CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT, directory TEXT, title TEXT, version TEXT, time_created INTEGER, time_updated INTEGER);
                    CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                    CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                    CREATE TABLE todo (session_id TEXT, content TEXT, status TEXT, priority TEXT, position INTEGER, time_created INTEGER, time_updated INTEGER);
                    INSERT INTO session VALUES ('sess_t1', 'p-shop', NULL, 'sess_t1', '/tmp/shop-api', 'Webhook Idempotency Task', '1.0', 1791990000000, 1797184800000);
                    INSERT INTO session VALUES ('sess_sub_1', 'p-shop', 'sess_t1', 'sess_sub_1', '/tmp/shop-api', 'Audit Subagent', '1.0', 1791990001000, 1797184801000);
                    INSERT INTO message VALUES ('m1', 'sess_t1', 1791990000000, 1791990000000, '{"role":"user"}', 0);
                    INSERT INTO part VALUES ('p1', 'm1', 'sess_t1', 1791990000000, 1791990000000, '{"type":"text","text":"Design idempotent webhook"}', 0);
                    INSERT INTO message VALUES ('m2', 'sess_sub_1', 1791990002000, 1791990002000, '{"role":"assistant"}', 0);
                    INSERT INTO part VALUES ('p2', 'm2', 'sess_sub_1', 1791990002000, 1791990002000, '{"type":"text","text":"Subagent verified unique key."}', 0);
                    INSERT INTO todo VALUES ('sess_t1', 'Add unique key', 'completed', 'high', 0, 1791990000000, 1797184800000);
                    """;
                cmd.ExecuteNonQuery();
            }

            var zImp = ZCodeVaultManager.ImportFromLiveStore(zcodeRoot, vault);
            Check(zImp.ImportedProjects == 1 && zImp.ImportedTasks == 1 && zImp.ImportedSubagents == 1,
                $"ZCode live import counts unexpected: {zImp}");
            var zAtts = vault.FetchAttachments("zcode:sess_t1");
            Check(zAtts.Count == 1 && zAtts[0].Name == "webhook_spec.md",
                "ZCode artifact import or credentials.json blocklist failed");

            string zTransferPath = Path.Combine(tempRoot, "ZCode Transfer 2026-12-25.zcodetransfer");
            var zExp = ZCodeVaultManager.ExportVaultZCodeProjects(vault, zTransferPath, bundleAttachments: true);
            Check(zExp.ProjectCount == 1 && zExp.TaskCount == 1 && zExp.BundledAttachmentCount == 1,
                "ZCode .zcodetransfer export failed");

            using var vault2 = new VaultStore(Path.Combine(tempRoot, "v2.sqlite"), Path.Combine(tempRoot, "Backups2"));
            var zReimp = ZCodeVaultManager.ImportFromArchiveOrDirectory(zTransferPath, vault2);
            Check(zReimp.ImportedProjects == 1 && zReimp.ImportedTasks == 1 && zReimp.ImportedAttachments == 1,
                "ZCode .zcodetransfer roundtrip import failed");
            report.Add("ZCode import/export & secret blocklist: OK");

            // 9. Gemini Key Detector + Takeout .zip + Google AI Studio Sync + Concierge Safety & Calendar
            Check(GeminiVaultImporter.ExtractGeminiKey("copied AIzaSyD1234567890abcdefghijklmnopqrstuvwx here") == "AIzaSyD1234567890abcdefghijklmnopqrstuvwx",
                "Gemini key auto-detection regex failed");

            string takeoutZipPath = Path.Combine(tempRoot, "takeout-gemini.zip");
            using (var zfs = File.Create(takeoutZipPath))
            using (var za = new ZipArchive(zfs, ZipArchiveMode.Create))
            {
                var je = za.CreateEntry("Takeout/My Activity/Gemini Apps/MyActivity.json");
                using (var s = je.Open())
                    s.Write(Encoding.UTF8.GetBytes("[{\"title\":\"Prompted Compare LFP solar batteries\",\"time\":\"2026-11-05T14:20:00Z\",\"safeHtmlItem\":[{\"html\":\"<p>10-year warranty.</p>\"}],\"attachments\":[{\"name\":\"solar.txt\"}]}]"));
                var me = za.CreateEntry("Takeout/My Activity/Gemini Apps/solar.txt");
                using (var s = me.Open())
                    s.Write(Encoding.UTF8.GetBytes("Solar 6000 cycles"));
            }
            var gTakeout = GeminiVaultImporter.ImportTakeoutOrExport(takeoutZipPath, vault);
            Check(gTakeout.ImportedChats == 1 && gTakeout.ImportedAttachments == 1, "Gemini Takeout .zip import failed");

            string aiStudioDir = Path.Combine(tempRoot, "AIStudio");
            Directory.CreateDirectory(aiStudioDir);
            File.WriteAllText(Path.Combine(aiStudioDir, "Churn Study"), "{\"runSettings\":{\"model\":\"models/gemini-2.5-pro\"},\"chunkedPrompt\":{\"chunks\":[{\"role\":\"user\",\"text\":\"Analyze churn\"},{\"role\":\"model\",\"isThought\":true,\"text\":\"Checking cohorts\"},{\"role\":\"model\",\"text\":\"Churn dropped 38%.\"}]}}");
            var gStudio = GeminiVaultImporter.ImportAiStudioFolder(aiStudioDir, vault);
            Check(gStudio.ImportedChats == 1 && gStudio.ImportedMessages == 2, "Google AI Studio sync failed");

            var (_, redAct) = ConciergeBrain.Plan("Ask AI summarize deadlines", driveAppEnabled: true);
            Check(redAct?.SafetyTier == ConciergeSafetyTier.RedConfirmExternal, "Concierge Tier-3 gate failed");
            var (_, yestAct) = ConciergeBrain.Plan("Show chats from yesterday", driveAppEnabled: true);
            Check(yestAct?.Kind == ConciergeActionKind.TravelToDate && yestAct.TargetDate is not null, "Concierge yesterday calendar routing failed");
            report.Add("Gemini 2-option setup/3-way sync & Concierge: OK");
        }
        catch (Exception ex)
        {
            problems.Add($"exception: {ex.GetType().Name}: {ex.Message}");
        }
        finally
        {
            try { Directory.Delete(tempRoot, recursive: true); } catch { }
        }

        if (problems.Count == 0)
            return (true, "vault parity (" + string.Join("; ", report) + "): OK");
        return (false, "vault parity: FAILED (" + string.Join(" | ", problems) + ")");
    }

    private static void WriteMinimalFlatePdf(string path, string text)
    {
        byte[] contentBytes = Encoding.Latin1.GetBytes($"BT /F1 14 Tf 40 320 Td ({text}) Tj ET");
        byte[] compressed;
        using (var ms = new MemoryStream())
        {
            using (var zlib = new ZLibStream(ms, CompressionLevel.Optimal, leaveOpen: true))
                zlib.Write(contentBytes, 0, contentBytes.Length);
            compressed = ms.ToArray();
        }

        using var fs = File.Create(path);
        void WriteAscii(string s) => fs.Write(Encoding.Latin1.GetBytes(s));
        WriteAscii("%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        WriteAscii("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n");
        WriteAscii("3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 500 400] /Contents 4 0 R >> endobj\n");
        WriteAscii($"4 0 obj << /Length {compressed.Length} /Filter /FlateDecode >>\nstream\n");
        fs.Write(compressed, 0, compressed.Length);
        WriteAscii("\nendstream\nendobj\n%%EOF\n");
    }
}
