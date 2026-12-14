// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Save-path self-test - offline, and the test whose absence cost the most.
//
// Until 2026-12-13 nothing ever ran the save path against realistically
// shaped data. The desktop port stored each batch reply under a name the API
// does not use and handed the whole object to a reader that expected the
// block ARRAY inside it; it found nothing, and dropped every assistant
// reply. 59 chats were reported "saved" - as 59 lone prompts, with no
// answers, no thinking, no tool calls, no attachments.
//
// This feeds the REAL parse-and-write code synthetic replies whose key names
// are copied verbatim from the API (captured 2026-12-13), then reads the
// result back through the REAL reader. Network steps are stood in for; every
// other line is the one that runs on a real save. Nothing here is sent
// anywhere. Report lands in %TEMP%/zai-save-selftest.txt.

using System.Text;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal static class SaveSelfTest
{
    private const string ChatA = "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa";
    private const string ChatB = "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb";
    private const string ChatL = "llllllll-3333-4333-8333-llllllllllll";
    private const string ChatR = "rrrrrrrr-4444-4444-8444-rrrrrrrrrrrr";
    private const string ChatC = "cccccccc-5555-4555-8555-cccccccccccc";
    private const string ChatD = "dddddddd-6666-4666-8666-dddddddddddd";
    private const string U1 = "10000000-0000-4000-8000-000000000001";
    private const string A1 = "20000000-0000-4000-8000-000000000001";
    private const string U2 = "10000000-0000-4000-8000-000000000002";
    private const string A2 = "20000000-0000-4000-8000-000000000002";
    private const string U3 = "10000000-0000-4000-8000-000000000003";
    private const string U3Alt = "10000000-0000-4000-8000-0000000000a3";
    private const string A3 = "20000000-0000-4000-8000-000000000003";
    private const string E1 = "20000000-0000-4000-8000-0000000000e1";
    private const string L1 = "20000000-0000-4000-8000-000000000011";
    private const string U4 = "10000000-0000-4000-8000-000000000004";
    private const string D1 = "10000000-0000-4000-8000-0000000000d1";
    private const string D2 = "20000000-0000-4000-8000-0000000000d2";
    private const string D3 = "10000000-0000-4000-8000-0000000000d3";
    private const string D4 = "20000000-0000-4000-8000-0000000000d4";
    private const string DDead1 = "10000000-0000-4000-8000-000000000dd1";
    private const string DDead2 = "20000000-0000-4000-8000-000000000dd2";

    /// <summary>What the fixtures produced, for the checks in Run().</summary>
    internal sealed record Fixtures(string Dir, List<string> Downloaded, string MdA,
        int NA, int NB, int AttB, int NL, int NC, int AttC, int ND, int AttD);

    /// <summary>The synthetic chats, written through the REAL save path into a
    /// temporary folder. The UI smoke renders them in the real reader as well:
    /// until v2026.12.23 no backup with a reply had ever existed to show.</summary>
    internal static Fixtures WriteFixtures()
    {
        string dir = Path.Combine(Path.GetTempPath(), "zai-save-selftest-" + Guid.NewGuid().ToString("N"));
        var downloaded = new List<string>();
        var prevBatch = Recovery.BatchOverride;
        var prevDownload = Recovery.DownloadOverride;
        try
        {
            Directory.CreateDirectory(dir);

            // ---- GET /chats/{id}: a tree. Only the FIRST prompt carries its
            // text on the node; replies and later prompts do not.
            var detailA = Json(
                """
                {"id":"__A__","title":"Single turn","updated_at":1795626397,"chat":{"id":"__A__","history":{"messages":{
                "__U1__":{"id":"__U1__","parentId":null,"childrenIds":["__A1__"],"role":"user","content":"PROMPT-A","models":["m"],"timestamp":1795626363000},
                "__A1__":{"id":"__A1__","parentId":"__U1__","childrenIds":[],"role":"assistant","timestamp":1795626397000}}}}}
                """
                .Replace("__A__", ChatA).Replace("__U1__", U1).Replace("__A1__", A1));
            var detailB = Json(
                """
                {"id":"__B__","title":"Tools and files","updated_at":1795626400,"chat":{"id":"__B__","history":{"messages":{
                "__U2__":{"id":"__U2__","parentId":null,"childrenIds":["__A2__"],"role":"user","content":"PROMPT-B-1","timestamp":1795626363000},
                "__A2__":{"id":"__A2__","parentId":"__U2__","childrenIds":["__U3__"],"role":"assistant","timestamp":1795626364000},
                "__U3__":{"id":"__U3__","parentId":"__A2__","childrenIds":["__A3__"],"role":"user","timestamp":1795626365000},
                "__A3__":{"id":"__A3__","parentId":"__U3__","childrenIds":["__U3ALT__","__E1__"],"role":"assistant","timestamp":1795626366000},
                "__U3ALT__":{"id":"__U3ALT__","parentId":"__A3__","childrenIds":[],"role":"user","timestamp":1795626365500},
                "__E1__":{"id":"__E1__","parentId":"__A3__","childrenIds":[],"role":"assistant","timestamp":1795626367000}}}}}
                """
                .Replace("__B__", ChatB).Replace("__U2__", U2).Replace("__A2__", A2).Replace("__U3__", U3)
                .Replace("__A3__", A3).Replace("__U3ALT__", U3Alt).Replace("__E1__", E1));
            // the shape the port ASSUMED the API had: a bare block array on the node
            var detailL = Json(
                """
                {"id":"__L__","title":"Legacy shape","updated_at":1795626400,"chat":{"id":"__L__","history":{"messages":{
                "__L1__":{"id":"__L1__","parentId":null,"childrenIds":[],"role":"assistant","timestamp":1795626363000,
                          "content_detail_v":[{"type":"text","content":"LEGACY-ANSWER"}]}}}}}
                """
                .Replace("__L__", ChatL).Replace("__L1__", L1));

            // ---- POST /chats/{id}/messages/batch: data[id] is a full message
            // object - content (prompts) | content_blocks (replies) | files
            var batches = new Dictionary<string, Dictionary<string, JsonElement>>(StringComparer.Ordinal);
            batches[ChatA] = new()
            {
                [U1] = Json("""{"id":"__U1__","role":"user","content":"PROMPT-A","content_blocks":null,"files":null,"parentId":null,"timestamp":1795626363000}"""
                    .Replace("__U1__", U1)),
                [A1] = Json(
                    """
                    {"id":"__A1__","role":"assistant","content":null,"model":"glm-5","parentId":"__U1__","timestamp":1795626363000,
                     "content_blocks":[{"type":"reasoning","content":"THINK-A","started_at":1795626365},
                                       {"type":"text","content":"ANSWER-A\n\n```python\nprint(1)\n```","phase":"answer"}],
                     "files":null}
                    """
                    .Replace("__A1__", A1).Replace("__U1__", U1)),
            };
            batches[ChatB] = new()
            {
                [U2] = Json(
                    """
                    {"id":"__U2__","role":"user","content":"PROMPT-B-1","content_blocks":null,"parentId":null,"timestamp":1795626363000,
                     "files":[{"id":"f1","itemId":"f1","name":"spec.pdf","size":95889,"status":"uploaded","type":"doc","url":"/api/v1/files/f1",
                               "file":{"filename":"spec.pdf","meta":{"content_type":"application/pdf","name":"spec.pdf","size":95889,"cdn_url":"https://z-cdn-media.example/f1.pdf?sig=1"}}}]}
                    """
                    .Replace("__U2__", U2)),
                [A2] = Json(
                    """
                    {"id":"__A2__","role":"assistant","content":null,"parentId":"__U2__","timestamp":1795626364000,"files":null,
                     "content_blocks":[{"type":"tool_calls","started_at":1,"ended_at":2,
                                        "content":[{"id":"call_1","type":"function","function":{"name":"search","arguments":"{\"query\":\"x\"}"}}],
                                        "results":[{"hits":3}]},
                                       {"type":"text","content":"ANSWER-B-1","phase":"answer"}]}
                    """
                    .Replace("__A2__", A2).Replace("__U2__", U2)),
                [U3] = Json(
                    """
                    {"id":"__U3__","role":"user","content":"PROMPT-B-2","content_blocks":null,"parentId":"__A2__","timestamp":1795626365000,
                     "files":[{"id":"f2","itemId":"f2","name":"chart.png","size":1234,"status":"uploaded","type":"image","url":"/api/v1/files/f2"}]}
                    """
                    .Replace("__U3__", U3).Replace("__A2__", A2)),
                [A3] = Json(
                    """
                    {"id":"__A3__","role":"assistant","content":null,"parentId":"__U3__","timestamp":1795626366000,"files":null,
                     "content_blocks":[{"type":"text","content":"ANSWER-B-2","phase":"answer"}]}
                    """
                    .Replace("__A3__", A3).Replace("__U3__", U3)),
                // an assistant turn with nothing in it (failed/empty generation): must not appear
                [E1] = Json("""{"id":"__E1__","role":"assistant","content":null,"content_blocks":null,"files":null}""".Replace("__E1__", E1)),
            };
            batches[ChatL] = new();   // the legacy shape carries everything on the node: nothing to fetch
            // the third chat has an attachment the website no longer serves at its
            // stated size: it must come out MISSING, never stored as "saved"
            batches[ChatC] = new()
            {
                [U4] = Json(
                    """
                    {"id":"__U4__","role":"user","content":"PROMPT-C","content_blocks":null,"files":[{"id":"f9","name":"gone.zip","size":5000,"type":"file","url":"/api/v1/files/f9"}]}
                    """
                    .Replace("__U4__", U4)),
            };
            var detailC = Json(
                """
                {"id":"__C__","title":"Expired file","updated_at":1795626400,"chat":{"id":"__C__","history":{"messages":{
                "__U4__":{"id":"__U4__","parentId":null,"childrenIds":[],"role":"user","content":"PROMPT-C","timestamp":1795626363000}}}}}
                """
                .Replace("__C__", ChatC).Replace("__U4__", U4));
            // the fourth chat mirrors two live findings from the 60-chat save
            // (TECHNICAL_NOTES §19): (1) an active branch named by currentId
            // that is NOT the last child in JSON order (without currentId, 34
            // of 62 messages were silently dropped on a real chat); (2) an
            // uploaded file (.zip/.HEIC shape) that carries `id` only - no
            // `url` and no `cdn_url` - still served at /api/v1/files/{id}/content.
            var detailD = Json(
                """
                {"id":"__D__","title":"Active branch and id-only file","created_at":1795626300,"updated_at":1795626500,"chat":{"id":"__D__","history":{"currentId":"__D4__","messages":{
                "__D1__":{"id":"__D1__","parentId":null,"childrenIds":["__D2__","__DDEAD1__"],"role":"user","content":"PROMPT-D-1","timestamp":1795626363000},
                "__D2__":{"id":"__D2__","parentId":"__D1__","childrenIds":["__D3__"],"role":"assistant","timestamp":1795626364000},
                "__D3__":{"id":"__D3__","parentId":"__D2__","childrenIds":["__D4__"],"role":"user","timestamp":1795626365000},
                "__D4__":{"id":"__D4__","parentId":"__D3__","childrenIds":[],"role":"assistant","timestamp":1795626366000},
                "__DDEAD1__":{"id":"__DDEAD1__","parentId":"__D1__","childrenIds":["__DDEAD2__"],"role":"assistant","timestamp":1795626364500},
                "__DDEAD2__":{"id":"__DDEAD2__","parentId":"__DDEAD1__","childrenIds":[],"role":"user","timestamp":1795626365500}}}}}
                """
                .Replace("__D__", ChatD).Replace("__D1__", D1).Replace("__D2__", D2)
                .Replace("__D3__", D3).Replace("__D4__", D4)
                .Replace("__DDEAD1__", DDead1).Replace("__DDEAD2__", DDead2));
            batches[ChatD] = new()
            {
                [D1] = Json(
                    """
                    {"id":"__D1__","role":"user","content":"PROMPT-D-1","content_blocks":null,"parentId":null,"timestamp":1795626363000,
                     "files":[{"id":"f-id-only","itemId":"f-id-only","name":"archive.zip","size":2048,"status":"uploaded","type":"file","media":"file",
                               "file":{"id":"f-id-only","filename":"archive.zip","meta":{"content_type":"application/zip","name":"archive.zip","size":2048}}}]}
                    """
                    .Replace("__D1__", D1)),
                [D2] = Json("""{"id":"__D2__","role":"assistant","content":null,"content_blocks":[{"type":"text","content":"ANSWER-D-1"}],"files":null}""".Replace("__D2__", D2)),
                [D3] = Json("""{"id":"__D3__","role":"user","content":"PROMPT-D-2-ACTIVE","content_blocks":null,"files":null}""".Replace("__D3__", D3)),
                [D4] = Json("""{"id":"__D4__","role":"assistant","content":null,"content_blocks":[{"type":"text","content":"ANSWER-D-2-ACTIVE"}],"files":null}""".Replace("__D4__", D4)),
                [DDead1] = Json("""{"id":"__DDEAD1__","role":"assistant","content":null,"content_blocks":[{"type":"text","content":"DEAD-BRANCH-REPLY"}],"files":null}""".Replace("__DDEAD1__", DDead1)),
                [DDead2] = Json("""{"id":"__DDEAD2__","role":"user","content":"DEAD-BRANCH-PROMPT","content_blocks":null,"files":null}""".Replace("__DDEAD2__", DDead2)),
            };
            Recovery.BatchOverride = (chatId, ids) => Task.FromResult(
                ids.Where(batches[chatId].ContainsKey).ToDictionary(k => k, k => batches[chatId][k], StringComparer.Ordinal));
            // stands in for the website: /files/{id}/content serves the file at
            // its stated size; /files/{id} serves its ~600-byte JSON record
            Recovery.DownloadOverride = url =>
            {
                downloaded.Add(url);
                var bytes = Encoding.UTF8.GetBytes("BYTES-FOR:" + Path.GetFileName(url));
                if (url.EndsWith("/content", StringComparison.Ordinal) && url.Contains("/f1/"))
                    bytes = new byte[95889];
                if (url.EndsWith("/content", StringComparison.Ordinal) && url.Contains("/f2/"))
                    bytes = new byte[1234];
                if (url.EndsWith("/content", StringComparison.Ordinal) && url.Contains("/f9/"))
                    bytes = new byte[671];   // what an expired link really returns
                if (url.EndsWith("/content", StringComparison.Ordinal) && url.Contains("/f-id-only/"))
                    bytes = new byte[2048];
                return Task.FromResult(bytes);
            };

            // ---- the real save path
            var (mdA, nA, _) = Recovery.RenderChatAsync(Meta(ChatA, "Single turn"), detailA, dir).GetAwaiter().GetResult();
            var (mdB, nB, attB) = Recovery.RenderChatAsync(Meta(ChatB, "Tools and files"), detailB, dir).GetAwaiter().GetResult();
            var (_, nL, _) = Recovery.RenderChatAsync(Meta(ChatL, "Legacy shape"), detailL, dir).GetAwaiter().GetResult();
            var (_, nC, attC) = Recovery.RenderChatAsync(Meta(ChatC, "Expired file"), detailC, dir).GetAwaiter().GetResult();
            var (_, nD, attD) = Recovery.RenderChatAsync(Meta(ChatD, "Active branch and id-only file"), detailD, dir).GetAwaiter().GetResult();
            // a backup made by the broken version, exactly like the ones on the user's disk
            File.WriteAllText(Path.Combine(dir, ChatR + ".json"),
                """
                {"schema":"zai-recovery/2","id":"__R__","title":"Saved by the broken version","updated_at":1795626400,
                 "messages":[{"role":"USER","stamp":"2026-11-24 20:06","text":"only the prompt","thinking":"","tools":""}]}
                """
                .Replace("__R__", ChatR));

            return new Fixtures(dir, downloaded, mdA, nA, nB, attB, nL, nC, attC, nD, attD);
        }
        finally
        {
            Recovery.BatchOverride = prevBatch;
            Recovery.DownloadOverride = prevDownload;
        }
    }

    public static int Run()
    {
        var sb = new StringBuilder();
        var problems = new List<string>();
        Fixtures? fx = null;
        try
        {
            fx = WriteFixtures();
            string dir = fx.Dir;                    // the folder to remove afterwards
            var downloaded = fx.Downloaded;
            string mdA = fx.MdA;
            int nA = fx.NA, nB = fx.NB, attB = fx.AttB, nL = fx.NL, nC = fx.NC, attC = fx.AttC, nD = fx.ND, attD = fx.AttD;

            // ---- read back through the real reader
            var all = BackupReader.ScanBackupFolder(dir);
            var sumA = all.FirstOrDefault(s => s.Id == ChatA);
            var sumB = all.FirstOrDefault(s => s.Id == ChatB);
            var sumL = all.FirstOrDefault(s => s.Id == ChatL);
            var sumR = all.FirstOrDefault(s => s.Id == ChatR);
            var sumC = all.FirstOrDefault(s => s.Id == ChatC);
            var sumD = all.FirstOrDefault(s => s.Id == ChatD);
            var chatA = BackupReader.LoadChat(sumA!);
            var chatB = BackupReader.LoadChat(sumB!);
            var chatL = BackupReader.LoadChat(sumL!);
            var chatD = BackupReader.LoadChat(sumD!);

            sb.AppendLine($"single turn     : {nA} messages written, {chatA.Count} read back  [{string.Join(", ", chatA.Select(m => m.Role))}]");
            if (nA != 2 || chatA.Count != 2) problems.Add($"a prompt + reply chat came out as {nA} message(s) - the reply is being dropped");
            if (chatA.Count == 2 && !chatA[1].Text.Contains("ANSWER-A", StringComparison.Ordinal))
                problems.Add("the assistant's answer is missing from the transcript");
            if (chatA.Count == 2 && !chatA[1].Thinking.Contains("THINK-A", StringComparison.Ordinal))
                problems.Add("the assistant's reasoning is missing from the transcript");
            if (chatA.Count == 2 && chatA[0].Role != "USER") problems.Add("message order is wrong (reply before prompt)");
            if (!File.ReadAllText(Path.Combine(dir, mdA)).Contains("ANSWER-A", StringComparison.Ordinal))
                problems.Add("the readable .md transcript lacks the answer");

            sb.AppendLine($"tools and files : {nB} messages written, {chatB.Count} read back, {attB} attachments");
            if (nB != 4 || chatB.Count != 4) problems.Add($"a 4-message chat came out as {nB} message(s)");
            if (chatB.Count == 4 && !chatB[1].Tools.Contains("search", StringComparison.Ordinal))
                problems.Add("tool calls are missing");
            if (chatB.Count(m => m.Text.Contains("PROMPT-B", StringComparison.Ordinal)) != 2)
                problems.Add("a later prompt is missing (only the first prompt lives on the tree node)");
            var atts = chatB.SelectMany(m => m.Attachments).ToList();
            if (atts.Count != 2 || atts.Any(a => a.Missing))
                problems.Add($"attachments: expected 2 saved, got {atts.Count} ({atts.Count(a => a.Missing)} missing)");
            if (!atts.Any(a => a.Name == "spec.pdf") || !atts.Any(a => a.Name == "chart.png"))
                problems.Add("attachment names are wrong");
            foreach (var a in atts.Where(a => a.Path is not null))
                if (!File.Exists(Path.Combine(dir, a.Path!)))
                    problems.Add("attachment file was not written: " + a.Name);
            if (sumB is not null && (sumB.SavedAtts != 2 || sumB.MissingAtts != 0))
                problems.Add($"the folder scan sees {sumB.SavedAtts} saved / {sumB.MissingAtts} missing attachments (expected 2 / 0)");
            if (downloaded.Count != 4
                || !downloaded.Contains("https://chat.z.ai/api/v1/files/f1/content")
                || !downloaded.Contains("https://chat.z.ai/api/v1/files/f2/content")
                || !downloaded.Contains("https://chat.z.ai/api/v1/files/f9/content")
                || !downloaded.Contains("https://chat.z.ai/api/v1/files/f-id-only/content"))
                problems.Add("attachments must be fetched from the file's /content address on chat.z.ai (including url-less id-only files): " + string.Join(" ", downloaded));
            var attB1 = chatB.Count > 0 ? chatB[0].Attachments.FirstOrDefault() : null;
            if (attB1 is not null && attB1.Size != 95889)
                problems.Add($"the stored attachment is {attB1.Size:N0} bytes, the website says 95,889");
            using (var doc = JsonDocument.Parse(File.ReadAllText(sumB!.JsonPath)))
            {
                var msgs = doc.RootElement.GetProperty("messages");
                if (msgs.GetArrayLength() >= 2
                    && (!msgs[1].TryGetProperty("tool_calls", out var tc) || tc.GetArrayLength() != 1
                        || Recovery.Str(tc[0], "name") != "search" || !tc[0].TryGetProperty("results", out _)))
                    problems.Add("tool calls are not kept in full (name, arguments, results)");
                if (Recovery.Str(doc.RootElement, "schema") != "zai-recovery/3")
                    problems.Add("unexpected schema: " + Recovery.Str(doc.RootElement, "schema"));
            }

            sb.AppendLine($"legacy shape    : {nL} message(s), {chatL.Count} read back");
            if (nL != 1 || chatL.Count != 1 || !chatL[0].Text.Contains("LEGACY-ANSWER", StringComparison.Ordinal))
                problems.Add("a bare block array on the node no longer parses");

            sb.AppendLine($"reply-less backup recognized: {sumR?.Replyless}; complete one: {sumA?.Replyless}");
            if (sumR is not { Replyless: true }) problems.Add("a backup with only prompts is not recognized as reply-less");
            if (sumA is not { Replyless: false }) problems.Add("a complete backup is wrongly flagged reply-less");

            sb.AppendLine($"wrong-size file : {nC} message(s), {attC} attachments saved, {sumC?.MissingAtts} missing");
            if (nC != 1 || attC != 0 || sumC is not { MissingAtts: 1, SavedAtts: 0 })
                problems.Add("a download that is not the file (wrong size) must come out MISSING, not saved");
            if (Directory.Exists(Path.Combine(dir, "attachments", ChatC[..8])) && Directory.GetFiles(Path.Combine(dir, "attachments", ChatC[..8]), "*", SearchOption.AllDirectories).Length > 0)
                problems.Add("a wrong-size download was written to disk");

            sb.AppendLine($"active branch   : {nD} message(s), {chatD.Count} read back, {attD} attachments saved, {sumD?.MissingAtts} missing");
            if (nD != 4 || chatD.Count != 4 || !chatD.Any(m => m.Text.Contains("ANSWER-D-2-ACTIVE", StringComparison.Ordinal))
                || chatD.Any(m => m.Text.Contains("DEAD-BRANCH", StringComparison.Ordinal)))
                problems.Add($"currentId active branch was not followed (got {nD} messages instead of 4 on active branch)");
            if (attD != 1 || sumD is not { SavedAtts: 1, MissingAtts: 0 })
                problems.Add($"url-less attachment (id only) was not saved (got {attD} saved, {sumD?.MissingAtts} missing)");
            var refMeta = Recovery.BuildMetaFromDetail(ChatD, "fallback",
                Json("""{"id":"__D__","title":"From detail","created_at":1795626300,"updated_at":1795626500}""".Replace("__D__", ChatD)));
            if ((long?)refMeta["updated_at"] != 1795626500 || (long?)refMeta["created_at"] != 1795626300
                || (string?)refMeta["title"] != "From detail")
                problems.Add("RefetchChatAsync metadata builder dropped created_at/updated_at/title from detail");
        }
        catch (Exception ex) { problems.Add("EXCEPTION " + ex.Message); }
        finally
        {
            if (fx is not null)
                try { Directory.Delete(fx.Dir, recursive: true); } catch { problems.Add("temporary folder was left behind"); }
        }
        foreach (var p in problems) sb.AppendLine("  PROBLEM: " + p);
        sb.AppendLine(problems.Count == 0 ? "result: OK" : "result: FAILED");
        try { File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-save-selftest.txt"), sb.ToString()); } catch { }
        try { Console.Out.Write(sb.ToString()); } catch { /* WinExe may have no console */ }
        return problems.Count == 0 ? 0 : 4;
    }

    /// <summary>Live check of the real save path on ONE real chat - for bug
    /// reports like "my chat shows only a few sentences". Runs exactly what
    /// Save does for that chat (fetch, parse, write, download attachments)
    /// into a temporary folder, reports COUNTS only - never a word of the
    /// chat - and deletes the folder again. Report: %TEMP%/zai-save-check.txt.</summary>
    public static int Check(string idPrefix)
    {
        var sb = new StringBuilder();
        string dir = Path.Combine(Path.GetTempPath(), "zai-save-check-" + Guid.NewGuid().ToString("N"));
        int code = 4;
        try
        {
            Directory.CreateDirectory(dir);   // RenderChatAsync writes into it (a chat without attachments creates nothing)
            var status = Recovery.QueryWebsiteNowAsync(_ => { }).GetAwaiter().GetResult();
            if (status is null)
            {
                sb.AppendLine($"NO SIGN-IN - outcome {Recovery.Outcome}. Run this from Terminal (or the app's sign-in window) first.");
                code = 2;
            }
            else
            {
                var chats = Recovery.ListAllChatsAsync().GetAwaiter().GetResult();
                var hit = chats.FirstOrDefault(c => (Recovery.Str(c, "id") ?? "")
                    .StartsWith(idPrefix, StringComparison.OrdinalIgnoreCase));
                if (hit.ValueKind == JsonValueKind.Undefined || Recovery.Str(hit, "id") is not { } id)
                {
                    sb.AppendLine($"no chat on {status.Email} starts with '{idPrefix}' ({chats.Count} chats).");
                    code = 2;
                }
                else
                {
                    var detail = Recovery.GetChatDetailAsync(id).GetAwaiter().GetResult();
                    int treeNodes = 0;
                    if (detail.TryGetProperty("chat", out var ch) && ch.TryGetProperty("history", out var h)
                        && h.TryGetProperty("messages", out var ms) && ms.ValueKind == JsonValueKind.Object)
                        treeNodes = ms.EnumerateObject().Count();
                    var (_, n, att) = Recovery.RenderChatAsync(hit, detail, dir).GetAwaiter().GetResult();
                    var sum = BackupReader.ScanBackupFolder(dir).First(s => s.Id == id);
                    var views = BackupReader.LoadChat(sum);
                    var byRole = views.GroupBy(v => v.Role).ToDictionary(g => g.Key, g => g.Count());
                    string schema = "(none)";
                    using (var doc = JsonDocument.Parse(File.ReadAllText(sum.JsonPath)))
                        schema = Recovery.Str(doc.RootElement, "schema") ?? "(none)";
                    // a chat without attachments has no such folder - nothing to list then
                    string attDir = Path.Combine(dir, "attachments");
                    var files = Directory.Exists(attDir)
                        ? Directory.GetFiles(attDir, "*", SearchOption.AllDirectories) : Array.Empty<string>();
                    sb.AppendLine($"chat {id[..8]}: {treeNodes} nodes in the website's tree, {n} messages written, {views.Count} read back by the reader");
                    sb.AppendLine($"  by role: {string.Join(", ", byRole.OrderByDescending(kv => kv.Value).Select(kv => $"{kv.Value} {kv.Key}"))}");
                    sb.AppendLine($"  text {views.Sum(v => v.Text.Length):N0} chars · thinking {views.Sum(v => v.Thinking.Length):N0} chars · "
                        + $"replies using tools: {views.Count(v => v.Tools.Length > 0)}");
                    long declared = views.SelectMany(v => v.Attachments).Where(a => !a.Missing).Sum(a => a.Size);
                    sb.AppendLine($"  attachments: {att} downloaded ({files.Length} files, {files.Sum(f => new FileInfo(f).Length):N0} bytes; "
                        + $"the website declares {declared:N0} for them), {sum.MissingAtts} missing");
                    sb.AppendLine($"  saved format: {schema} · reply-less: {sum.Replyless}");
                    code = views.Any(v => v.Role == "ASSISTANT") ? 0 : 4;
                }
            }
        }
        // the type is the diagnosis; the message may quote a path that contains the chat's title
        catch (Exception ex) { sb.AppendLine("FAILED " + ex.GetType().Name + ": " + System.Text.RegularExpressions.Regex.Replace(ex.Message, "'[^']*'", "'…'")); code = 3; }
        finally
        {
            bool left = false;
            try { Directory.Delete(dir, recursive: true); left = Directory.Exists(dir); } catch { left = true; }
            sb.AppendLine(left ? "  (temporary folder could NOT be removed)" : "  (temporary folder removed - nothing kept)");
        }
        try { File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-save-check.txt"), sb.ToString()); } catch { }
        try { Console.Out.Write(sb.ToString()); } catch { /* WinExe may have no console */ }
        return code;
    }

    private static JsonElement Json(string text) => JsonDocument.Parse(text).RootElement.Clone();

    private static JsonElement Meta(string id, string title) =>
        JsonDocument.Parse($"{{\"id\":\"{id}\",\"title\":\"{title}\",\"updated_at\":1795626397}}").RootElement.Clone();
}
