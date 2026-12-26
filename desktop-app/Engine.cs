// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Cross-platform recovery engine for chat.z.ai (Windows / macOS / Linux).
// Scans Chromium-family leveldb local storage, Firefox webappsstore.sqlite
// and Safari's WebKit store for the session JWT, then calls three read-only
// API endpoints and renders Markdown transcripts + lossless JSON + direct
// chat URLs.

using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace ZaiChatRecovery.Desktop;

internal sealed record TokenCandidate(string Token, string Email, string Where, long MtimeTicks, int Pos);

/// <summary>OS-aware discovery of browser local-storage locations.</summary>
internal static class BrowserMatrix
{
    /// <summary>All Chromium-family "Local Storage/leveldb" directories, any OS.
    /// Layout: Windows nests profiles under "User Data"; macOS/Linux put them
    /// directly under the browser root; snap Chromium lives under ~/snap.
    /// <paramref name="onBlocked"/> receives the browser's name when it is
    /// installed here but the OS refused to let us look inside. That is a
    /// permission problem, NOT "no sign-in": macOS keeps other apps' data
    /// private ("Operation not permitted" on the profile folder) and never
    /// says so unless we do.</summary>
    public static IEnumerable<(string leveldbDir, string label)> ChromiumLeveldbs(Action<string>? onBlocked = null)
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var roots = new List<(string root, string name, bool userDataLayer)>();
        if (OperatingSystem.IsWindows())
        {
            string la = Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "";
            if (la.Length > 0)
            {
                roots.Add((Path.Combine(la, "Google", "Chrome"), "Chrome", true));
                roots.Add((Path.Combine(la, "Google", "Chrome Beta"), "Chrome Beta", true));
                roots.Add((Path.Combine(la, "Microsoft", "Edge"), "Edge", true));
                roots.Add((Path.Combine(la, "BraveSoftware", "Brave-Browser"), "Brave", true));
            }
        }
        else if (OperatingSystem.IsMacOS())
        {
            string asp = Path.Combine(home, "Library", "Application Support");
            roots.Add((Path.Combine(asp, "Google", "Chrome"), "Chrome", false));
            roots.Add((Path.Combine(asp, "Microsoft Edge"), "Edge", false));
            roots.Add((Path.Combine(asp, "BraveSoftware", "Brave-Browser"), "Brave", false));
            roots.Add((Path.Combine(asp, "Chromium"), "Chromium", false));
        }
        else
        {
            string cfg = Path.Combine(home, ".config");
            roots.Add((Path.Combine(cfg, "google-chrome"), "Chrome", false));
            roots.Add((Path.Combine(cfg, "chromium"), "Chromium", false));
            roots.Add((Path.Combine(cfg, "microsoft-edge"), "Edge", false));
            roots.Add((Path.Combine(cfg, "BraveSoftware", "Brave-Browser"), "Brave", false));
            roots.Add((Path.Combine(home, "snap", "chromium", "common", "chromium"), "Chromium (snap)", false));
        }

        foreach (var (root, name, userDataLayer) in roots)
        {
            if (!Directory.Exists(root)) continue;
            var profileParent = userDataLayer ? Path.Combine(root, "User Data") : root;
            if (!Directory.Exists(profileParent)) continue;
            string[] profiles;
            try { profiles = Directory.GetDirectories(profileParent); }
            catch (UnauthorizedAccessException) { onBlocked?.Invoke(name); continue; }   // installed, but off-limits
            catch (Exception) { continue; }   // unreadable for another reason: skip it
            foreach (var prof in profiles)
            {
                var nm = Path.GetFileName(prof);
                if (userDataLayer && nm is "Crashpad" or "ShaderCache" or "GrShaderCache"
                        or "GraphiteDawnCache" or "System Profile" or "Guest Profile"
                        or "Temp" or "BrowserMetrics")
                    continue;
                var ldb = Path.Combine(prof, "Local Storage", "leveldb");
                if (Directory.Exists(ldb))
                    yield return (ldb, $"{name}/{nm}");
            }
        }
    }

    /// <summary>Firefox keeps site localStorage in webappsstore.sqlite (unencrypted).
    /// <paramref name="onBlocked"/>: the browser's name when it is installed
    /// here but the OS refused to let us list its profiles - reported, never
    /// thrown, exactly like <see cref="ChromiumLeveldbs"/>. Until v2026.12.25
    /// this listing had no guard, so on a Mac that keeps Firefox's data
    /// private the whole check died with "Access to the path ... is denied"
    /// instead of saying so (found by the release build's own --selftest, on
    /// the first day a Firefox existed on that Mac).
    /// <paramref name="profilesRoot"/>: where to look - the real one, unless
    /// the self-test points at a folder of its own.</summary>
    public static IEnumerable<(string sqlitePath, string label)> FirefoxStorage(Action<string>? onBlocked = null, string? profilesRoot = null)
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        profilesRoot ??= OperatingSystem.IsWindows()
            ? Path.Combine(Environment.GetEnvironmentVariable("APPDATA") ?? "", "Mozilla", "Firefox", "Profiles")
            : OperatingSystem.IsMacOS()
                ? Path.Combine(home, "Library", "Application Support", "Firefox", "Profiles")
                : Path.Combine(home, ".mozilla", "firefox");
        if (!Directory.Exists(profilesRoot)) yield break;
        string[] profiles;
        try { profiles = Directory.GetDirectories(profilesRoot); }
        catch (UnauthorizedAccessException) { onBlocked?.Invoke("Firefox"); yield break; }   // installed, but off-limits
        catch (Exception) { yield break; }   // unreadable for another reason: skip it
        foreach (var prof in profiles)
        {
            var db = Path.Combine(prof, "webappsstore.sqlite");
            if (File.Exists(db))
                yield return (db, $"Firefox/{Path.GetFileName(prof)}");
        }
    }

    /// <summary>Where a Mac keeps Safari's website data, newest layout first.
    /// Only the macOS of this machine has a folder that exists; the others are
    /// skipped without a word.</summary>
    private static IEnumerable<string> SafariRoots()
    {
        if (!OperatingSystem.IsMacOS()) yield break;
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        // Safari is sandboxed since macOS 14: everything lives in its container
        yield return Path.Combine(home, "Library", "Containers", "com.apple.Safari", "Data", "Library", "WebKit", "WebsiteData");
        // before that
        yield return Path.Combine(home, "Library", "WebKit", "com.apple.Safari", "WebsiteData");
        // and before that: one https_chat.z.ai_0.localstorage file per site
        yield return Path.Combine(home, "Library", "Safari", "LocalStorage");
    }

    /// <summary>The per-site file names of older WebKits ("https_chat.z.ai_0.localstorage"
    /// and its "-wal"). Exact host: the underscore after it is part of the name,
    /// so "chat.z.ai.example.com" is another site's file.</summary>
    private static bool IsLegacyChatZaiStore(string name) =>
        name.StartsWith("https_chat.z.ai_", StringComparison.Ordinal)
        && (name.EndsWith(".localstorage", StringComparison.Ordinal) || name.EndsWith(".localstorage-wal", StringComparison.Ordinal));

    /// <summary>One origin record at <paramref name="at"/> of an "origin"
    /// file: protocol and host, each a byte count then a flag byte, then the
    /// port - 00 for the default, 01 and two bytes for any other.</summary>
    private static bool TryReadOrigin(ReadOnlySpan<byte> b, int at, out string site, out int next)
    {
        site = "";
        next = at;
        if (at + 5 > b.Length || b[at] is 0 or > 16 || b[at + 1] != 0 || b[at + 2] != 0 || b[at + 3] != 0) return false;
        int p = at + 5, plen = b[at];
        if (p + plen + 5 > b.Length) return false;
        string protocol = Encoding.ASCII.GetString(b.Slice(p, plen));
        int h = p + plen;
        if (b[h] is 0 or > 255 || b[h + 1] != 0 || b[h + 2] != 0 || b[h + 3] != 0) return false;
        int s = h + 5, hlen = b[h];
        if (s + hlen + 1 > b.Length) return false;
        string host = Encoding.ASCII.GetString(b.Slice(s, hlen));
        int q = s + hlen;
        next = q + 1 + (b[q] == 1 ? 2 : 0);
        if (next > b.Length) return false;
        site = b[q] == 0 ? protocol + "://" + host : protocol + "://" + host + ":port";
        return true;
    }

    /// <summary>The "origin" file of a WebKit store folder names its site,
    /// twice - the page's own origin and its top-level site:
    /// 05 00 00 00 | 01 | https | 09 00 00 00 | 01 | chat.z.ai | 00
    /// Both records read from stores WebKit wrote on macOS 27.3.1 (2026-12-25),
    /// the second with a port. True only when BOTH are https://chat.z.ai on its
    /// default port: every store seen had two equal records, so which is the
    /// page's own is not known - and a store that names chat.z.ai only as
    /// another page's top-level site belongs to that other page. Its sign-in
    /// is not chat.z.ai's to send. (WebKit wrote no persistent store at all
    /// for a page storing inside another site's frame.)</summary>
    internal static bool NamesChatZai(ReadOnlySpan<byte> origin) =>
        TryReadOrigin(origin, 0, out string page, out int next)
        && TryReadOrigin(origin, next, out string top, out _)
        && page == "https://chat.z.ai" && top == "https://chat.z.ai";

    private static bool NamesChatZai(string originFile)
    {
        try
        {
            using var fs = new FileStream(originFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            Span<byte> buf = stackalloc byte[256];
            return NamesChatZai(buf[..fs.Read(buf)]);
        }
        catch { return false; }   // gone or unreadable: not a store we can use
    }

    /// <summary>Safari's chat.z.ai store, file by file (macOS only). WebKit
    /// keeps one SQLite file per site: since macOS 14 in a folder named by a
    /// hash under WebsiteData/Default, with an "origin" file naming the site;
    /// earlier systems named the file after the site itself. The newest rows
    /// live in the "-wal" sidecar, not in the main file - on the store this
    /// was read from, the main file held the empty table and the sidecar all
    /// 20 rows - so both are returned.
    /// Only chat.z.ai's store is ever opened: every other site's folder is a
    /// hash, and of it nothing is read but the few bytes that say which site
    /// it is. <paramref name="onBlocked"/> receives "Safari" when the OS
    /// refused to let us look - reported, never thrown, exactly like
    /// <see cref="FirefoxStorage"/>; macOS keeps Safari's data private to
    /// Full Disk Access, so on most Macs that is what happens until the user
    /// allows it. <paramref name="websiteDataRoot"/>: where to look - the real
    /// ones, unless the self-test points at a folder of its own.</summary>
    public static IEnumerable<(string path, string label)> SafariStorage(Action<string>? onBlocked = null, string? websiteDataRoot = null)
    {
        var stores = new List<(string path, string label)>();
        foreach (string root in websiteDataRoot is null ? SafariRoots() : new[] { websiteDataRoot })
        {
            if (!Directory.Exists(root)) continue;
            int seen = 0;
            void AddStore(string dir)
            {
                foreach (string sub in new[] { dir, Path.Combine(dir, "LocalStorage") })
                {
                    if (!Directory.Exists(sub)) continue;
                    foreach (string f in Directory.GetFiles(sub))
                    {
                        string n = Path.GetFileName(f);
                        if (n is "localstorage.sqlite3" or "localstorage.sqlite3-wal" || IsLegacyChatZaiStore(n))
                            stores.Add((f, "Safari/" + n));
                    }
                }
            }
            void Walk(string dir, int depth)
            {
                // a busy Safari holds thousands of site folders: bounded, and each one is asked only "is it chat.z.ai?"
                if (depth > 5 || seen > 20_000) return;
                string origin = Path.Combine(dir, "origin");
                if (File.Exists(origin))
                {
                    if (NamesChatZai(origin)) AddStore(dir);
                    return;   // a store folder: nothing of ours below it
                }
                string[] entries;
                try { entries = Directory.GetFileSystemEntries(dir); }
                catch (UnauthorizedAccessException) { onBlocked?.Invoke("Safari"); return; }   // installed, but off-limits
                catch (Exception) { return; }
                foreach (string entry in entries)
                {
                    if (++seen > 20_000) return;
                    if (Path.GetFileName(entry) != "LocalStorage" && Directory.Exists(entry))
                        Walk(entry, depth + 1);
                }
            }
            try
            {
                // older WebKit: the site's file sits next to "Default", or right here
                foreach (string dir in new[] { root, Path.Combine(root, "LocalStorage") })
                {
                    if (!Directory.Exists(dir)) continue;
                    foreach (string f in Directory.GetFiles(dir))
                        if (IsLegacyChatZaiStore(Path.GetFileName(f)))
                            stores.Add((f, "Safari/" + Path.GetFileName(f)));
                }
                string def = Path.Combine(root, "Default");
                if (Directory.Exists(def)) Walk(def, 0);
            }
            catch (UnauthorizedAccessException) { onBlocked?.Invoke("Safari"); }
            catch (Exception) { }
        }
        return stores;
    }
}

internal sealed record AttachmentExtract(string Kind, string? Url, string? Name, long Size = 0);

/// <summary>Minimal LevelDB .ldb reader: footer -> index block -> per-block
/// Snappy decompression. Chrome compacts localStorage out of the raw-readable
/// .log into Snappy-compressed table blocks; without this, token discovery
/// goes blind once the login is older than the current .log and the app
/// wrongly reports "no sign-in". Pure managed, no dependencies.</summary>
internal static class Leveldb
{
    /// <summary>Raw-format Snappy decompression (the subset LevelDB uses).
    /// Returns null on any malformed input.</summary>
    internal static byte[]? SnappyDecompress(ReadOnlySpan<byte> d)
    {
        try
        {
            int pos = 0; uint length = 0; int shift = 0;
            while (true)
            {
                if (pos >= d.Length) return null;
                byte b = d[pos++];
                length |= (uint)((b & 0x7f) << shift);
                if ((b & 0x80) == 0) break;
                shift += 7;
                if (shift > 28) return null;
            }
            var result = new byte[length];
            int o = 0;
            while (pos < d.Length && o < length)
            {
                byte tag = d[pos++];
                switch (tag & 3)
                {
                    case 0: // literal
                    {
                        uint n = (uint)(tag >> 2) + 1;
                        if ((tag >> 2) >= 60)
                        {
                            int nb = (tag >> 2) - 59;
                            if (pos + nb > d.Length) return null;
                            uint v = 0;
                            for (int i = 0; i < nb; i++) v |= (uint)(d[pos + i] << (8 * i));
                            pos += nb;
                            n = v + 1;
                        }
                        if (n > (uint)(d.Length - pos) || (ulong)o + n > length) return null;
                        d.Slice(pos, (int)n).CopyTo(result.AsSpan(o));
                        pos += (int)n; o += (int)n;
                        break;
                    }
                    case 1: // copy, 1-byte offset
                    {
                        if (pos >= d.Length) return null;
                        int len = ((tag >> 2) & 7) + 4;
                        int off = ((tag >> 5) << 8) | d[pos++];
                        if (off <= 0 || off > o) return null;
                        for (int i = 0; i < len && o < length; i++, o++) result[o] = result[o - off];
                        break;
                    }
                    case 2: // copy, 2-byte offset
                    {
                        if (pos + 2 > d.Length) return null;
                        int len = (tag >> 2) + 1;
                        int off = d[pos] | (d[pos + 1] << 8); pos += 2;
                        if (off <= 0 || off > o) return null;
                        for (int i = 0; i < len && o < length; i++, o++) result[o] = result[o - off];
                        break;
                    }
                    default: // copy, 4-byte offset
                    {
                        if (pos + 4 > d.Length) return null;
                        int len = (tag >> 2) + 1;
                        int off = d[pos] | (d[pos + 1] << 8) | (d[pos + 2] << 16) | (d[pos + 3] << 24); pos += 4;
                        if (off <= 0 || off > o) return null;
                        for (int i = 0; i < len && o < length; i++, o++) result[o] = result[o - off];
                        break;
                    }
                }
            }
            return o == length ? result : null;
        }
        catch { return null; }
    }

    private static (int Value, int Pos) Varint(byte[] b, int pos)
    {
        int r = 0, s = 0;
        while (true)
        {
            if (pos >= b.Length) throw new IOException("varint past end");
            byte v = b[pos++];
            r |= (v & 0x7f) << s;
            if ((v & 0x80) == 0) return (r, pos);
            s += 7;
        }
    }

    /// <summary>Yield every Snappy-compressed data block of a .ldb table.</summary>
    internal static IEnumerable<byte[]> SnappyBlocks(string path)
    {
        var handles = new List<(int off, int size)>();
        byte[] data = Array.Empty<byte>();
        try
        {
            data = File.ReadAllBytes(path);
            if (data.Length < 48) yield break;
            var magic = new byte[] { 0x57, 0xfb, 0x80, 0x8b, 0x24, 0x75, 0x47, 0xdb };
            bool ok = true;
            for (int i = 0; i < 8; i++)
                if (data[data.Length - 8 + i] != magic[i]) { ok = false; break; }
            if (!ok) yield break;

            int pos = data.Length - 48;
            (_, pos) = Varint(data, pos);   // metaindex handle (unused)
            (_, pos) = Varint(data, pos);
            (int ioff, pos) = Varint(data, pos);
            (int isize, pos) = Varint(data, pos);
            if (ioff < 0 || isize <= 0 || ioff + isize + 5 > data.Length) yield break;
            byte itype = data[ioff + isize];
            byte[]? idx = itype == 1
                ? SnappyDecompress(new ReadOnlySpan<byte>(data, ioff, isize))
                : data[ioff..(ioff + isize)];
            if (idx is null || idx.Length < 8) yield break;

            int nRestarts = BitConverter.ToInt32(idx, idx.Length - 4);
            int entriesEnd = idx.Length - 4 - 4 * nRestarts;
            if (nRestarts < 0 || entriesEnd <= 0 || entriesEnd > idx.Length) yield break;

            int p = 0;
            while (p < entriesEnd)
            {
                (int shared, p) = Varint(idx, p);
                (int nonShared, p) = Varint(idx, p);
                (int valLen, p) = Varint(idx, p);
                if (shared > 64 || nonShared < 0 || valLen <= 0 || p + nonShared + valLen > entriesEnd) break;
                int q = p + nonShared;
                (int hoff, q) = Varint(idx, q);
                (int hsize, q) = Varint(idx, q);
                p += nonShared + valLen;
                if (hoff + hsize + 5 > data.Length) continue;
                if (data[hoff + hsize] == 1)   // 1 = Snappy; type-0 is visible to raw scans
                    handles.Add((hoff, hsize));
            }
        }
        catch { yield break; }
        // decompress from the same buffer the offsets were parsed against
        foreach (var (off, size) in handles)
        {
            var blk = SnappyDecompress(new ReadOnlySpan<byte>(data, off, size));
            if (blk is { Length: > 0 }) yield return blk;
        }
    }
}

internal sealed record AttachmentView(string Kind, string? Path, string Name, long Size, bool Missing);

internal sealed record BlockRender(string Vis, string Think, string Tools, List<AttachmentExtract> Attachments);

internal static class Recovery
{
    private const string Api = "https://chat.z.ai/api/v1";
    private const string Ua = "zai-chat-recovery/1.1 (desktop, read-only)";
    private static readonly Regex JwtRe = new(
        @"eyJhbGciOi[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}",
        RegexOptions.Compiled);

    // The CDN in front of the API emits 307s that downgrade https to http, and
    // .NET strips the Authorization header on cross-origin redirects — so we
    // follow redirects manually, re-attaching auth and forcing https each hop.
    // Auth is host-scoped: the Bearer token goes only to z.ai hosts, and to a
    // non-z.ai host only when z.ai itself redirected us there (one hop - the
    // CDN's same-site redirect). Attachment URLs come from chat content, so a
    // crafted or third-party URL must never receive the session credential.
    // z.ai is Open-WebUI-derived: file endpoints are same-origin chat.z.ai.
    private static readonly HttpClient Http = new(new HttpClientHandler { AllowAutoRedirect = false });

    private static bool IsZaiHost(Uri u) =>
        u.Host.Equals("chat.z.ai", StringComparison.OrdinalIgnoreCase)
        || u.Host.EndsWith(".z.ai", StringComparison.OrdinalIgnoreCase);

    /// <summary>Whether this hop may carry the Bearer token: z.ai hosts always;
    /// elsewhere only if the previous hop was a z.ai host that redirected us here.</summary>
    private static bool MaySendAuth(Uri current, Uri? previous, bool previousAuthed) =>
        IsZaiHost(current) || (previousAuthed && previous is not null && IsZaiHost(previous));

    public static string? Token { get; private set; }
    public static string? AccountEmail { get; private set; }
    public static string LastAuthError { get; private set; } = "";

    /// <summary>Restore a backed-up chat into the z.ai account as a NEW chat
    /// (POST /chats/import - the only write this app can ever perform, and only
    /// behind an explicit user confirmation). Returns the new chat id.</summary>
    public static async Task<(string newId, int messages)> RestoreToAccountAsync(string jsonPath)
    {
        if (Token is null) throw new InvalidOperationException("no valid sign-in");
        using var doc = JsonDocument.Parse(File.ReadAllText(jsonPath));
        var r = doc.RootElement;
        JsonObject payload;
        int count;
        if (r.TryGetProperty("chat", out var chatEl) && chatEl.ValueKind == JsonValueKind.Object)
        {
            // python-schema backup: pass the whole object through (it contains the tree)
            payload = JsonNode.Parse(r.GetRawText())!.AsObject();
            count = chatEl.TryGetProperty("history", out var h)
                    && h.TryGetProperty("messages", out var ms) && ms.ValueKind == JsonValueKind.Object
                ? ms.EnumerateObject().Count() : 0;
        }
        else if (r.TryGetProperty("messages", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            // enriched v2 backup: synthesize an Open WebUI message tree from the linear list
            var tree = new JsonObject();
            var ids = new List<string>();
            foreach (var m in arr.EnumerateArray())
            {
                string mid = Guid.NewGuid().ToString();
                ids.Add(mid);
                tree[mid] = new JsonObject
                {
                    ["id"] = mid,
                    ["parentId"] = null as string,
                    ["childrenIds"] = new JsonArray(),
                    ["role"] = m.TryGetProperty("role", out var ro) && ro.ValueKind == JsonValueKind.String
                        ? ro.GetString() : "user",
                    ["content"] = m.TryGetProperty("text", out var tx) && tx.ValueKind == JsonValueKind.String
                        ? tx.GetString() : "",
                    ["timestamp"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                };
            }
            for (int i = 0; i < ids.Count; i++)
            {
                var node = tree[ids[i]]!.AsObject();
                if (i > 0) node["parentId"] = ids[i - 1];
                if (i < ids.Count - 1) node["childrenIds"] = new JsonArray(ids[i + 1]);
            }
            payload = new JsonObject
            {
                ["title"] = r.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String
                    ? t.GetString() : "Recovered chat",
                ["chat"] = new JsonObject
                {
                    ["history"] = new JsonObject { ["messages"] = tree },
                },
            };
            count = ids.Count;
        }
        else throw new InvalidOperationException("unrecognized backup format");

        var raw = await ApiSendAsync(HttpMethod.Post, "/chats/import", payload.ToJsonString(), Token!);
        using var resp = JsonDocument.Parse(raw);
        string newId = resp.RootElement.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
            ? idEl.GetString()! : "";
        if (newId.Length == 0) throw new HttpRequestException("import response did not include a chat id");
        return (newId, count);
    }

    // ---- token discovery ---------------------------------------------------

    private static string? JwtEmail(string tok)
    {
        try
        {
            var part = tok.Split('.')[1];
            var s = part.Replace('-', '+').Replace('_', '/');
            while (s.Length % 4 != 0) s += "=";
            using var doc = JsonDocument.Parse(Convert.FromBase64String(s));
            return doc.RootElement.TryGetProperty("email", out var e) && e.ValueKind == JsonValueKind.String
                ? e.GetString() : null;
        }
        catch { return null; }
    }

    private static byte[] ReadAllSharing(string path)
    {
        // Chrome keeps a live write handle on the current .log; FileShare.ReadWrite
        // lets us read it anyway (a no-op on macOS/Linux).
        using var fs = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete);
        using var ms = new MemoryStream();
        fs.CopyTo(ms);
        return ms.ToArray();
    }

    /// <summary>Byte scan for sign-ins: plain text, and UTF-16 from byte 0 and
    /// from byte 1. The second start is not a nicety: SQLite puts text wherever
    /// a page has room, and in a Safari store WebKit wrote on 2026-12-25 the
    /// sign-in sat on an odd byte - a scan that starts at byte 0 only read
    /// garbage there and found nothing (verified on the real file).</summary>
    internal static void ScanFile(byte[] data, string where, long mtime, int posBase, List<TokenCandidate> found)
    {
        var hits = new HashSet<(int, string)>();
        foreach (Match m in JwtRe.Matches(Encoding.ASCII.GetString(data)))
            hits.Add((posBase + m.Index, m.Value));
        foreach (int start in new[] { 0, 1 })
        {
            int length = (data.Length - start) & ~1;   // whole characters only
            if (length <= 0) continue;
            foreach (Match m in JwtRe.Matches(Encoding.Unicode.GetString(data, start, length)))
                hits.Add((posBase + start + m.Index, m.Value));
        }
        foreach (var (pos, tok) in hits)
        {
            var email = JwtEmail(tok) ?? "unknown";
            if (email == "unknown") continue;
            found.Add(new TokenCandidate(tok, email, where, mtime, pos));
        }
    }

    public static List<TokenCandidate> FindTokenCandidates()
    {
        var found = new List<TokenCandidate>();
        BlockedBrowsers = new();
        // An off-limits browser must be REMEMBERED, not just skipped: a silent
        // skip made the scan report zero sign-ins, and the app then told the
        // user to sign in - for a problem only a macOS setting could fix.
        void Block(string browser)
        {
            if (!BlockedBrowsers.Contains(browser)) BlockedBrowsers.Add(browser);
        }
        foreach (var (leveldb, label) in BrowserMatrix.ChromiumLeveldbs(Block))
        {
            string[] files;
            try { files = Directory.GetFiles(leveldb); }
            catch (UnauthorizedAccessException) { Block(label.Split('/')[0]); continue; }   // installed, but off-limits
            catch (Exception) { continue; }   // locked or mid-rewrite: skip this profile
            foreach (var f in files)
            {
                var name = Path.GetFileName(f);
                bool isLdb = name.EndsWith(".ldb", StringComparison.OrdinalIgnoreCase);
                if (!isLdb && !name.EndsWith(".log", StringComparison.OrdinalIgnoreCase)) continue;
                long mtime = new FileInfo(f).LastWriteTimeUtc.Ticks;
                // catch-all, not just IOException: an unreadable file (macOS
                // TCC surfaces as UnauthorizedAccessException) must never sink
                // the whole scan and turn "check" into a generic error
                try { ScanFile(ReadAllSharing(f), $"{label}/{name}", mtime, 0, found); }
                catch (Exception) { }
                if (!isLdb) continue;
                // compacted records live in Snappy-compressed table blocks
                int bi = 0;
                try
                {
                    foreach (var blk in Leveldb.SnappyBlocks(f))
                        ScanFile(blk, $"{label}/{name}", mtime, ++bi * 1_000_000, found);
                }
                catch (Exception) { }
            }
        }
        foreach (var (sqlite, label) in BrowserMatrix.FirefoxStorage(Block))
        {
            try { ScanFile(ReadAllSharing(sqlite), label, new FileInfo(sqlite).LastWriteTimeUtc.Ticks, 0, found); }
            // an off-limits store is UnauthorizedAccessException, which the old
            // IOException-only catch let escape into a whole-check failure
            catch (UnauthorizedAccessException) { Block(label.Split('/')[0]); }
            catch (Exception) { }
        }
        // Safari: its chat.z.ai store, main file and "-wal" sidecar. Read as
        // bytes and never opened with SQLite - a reader cannot checkpoint the
        // sidecar or change anything in Safari's store.
        foreach (var (path, label) in BrowserMatrix.SafariStorage(Block))
        {
            try { ScanFile(ReadAllSharing(path), label, new FileInfo(path).LastWriteTimeUtc.Ticks, 0, found); }
            catch (UnauthorizedAccessException) { Block("Safari"); }
            catch (Exception) { }
        }
        // best first: real (non-guest) identities, newest file, highest offset
        return found
            .OrderBy(c => c.Email.StartsWith("guest-"))
            .ThenByDescending(c => c.MtimeTicks)
            .ThenByDescending(c => c.Pos)
            .GroupBy(c => c.Token)
            .Select(g => g.First())
            .ToList();
    }

    // ---- api ---------------------------------------------------------------

    private static async Task<string> ApiSendAsync(HttpMethod method, string path, string? jsonBody, string token)
    {
        Uri url = new(Api + path);
        Uri? previous = null;
        bool authed = IsZaiHost(url);
        // The CDN rate-limits rapid check-ins (a button press fires several
        // calls; repeated presses compound). Honor 429 with a real backoff -
        // each button press may hit it, and "wait and retry" beats failing.
        for (int attempt = 1; attempt <= 3; attempt++)
        {
            for (int hop = 0; hop < 6; hop++)
            {
                using var req = new HttpRequestMessage(method, url);
                if (MaySendAuth(url, previous, authed))
                    req.Headers.Authorization = new("Bearer", token);
                req.Headers.TryAddWithoutValidation("User-Agent", Ua);
                req.Headers.Accept.ParseAdd("application/json");
                if (jsonBody is not null)
                    req.Content = new StringContent(jsonBody, Encoding.UTF8, "application/json");
                // a stalled connection must not park the window for minutes
                // (downloads keep the client's own, longer default)
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                using var resp = await Http.SendAsync(req, cts.Token);
                if ((int)resp.StatusCode is 301 or 302 or 303 or 307 or 308)
                {
                    var loc = resp.Headers.Location;
                    if (loc is null)
                        throw new HttpRequestException($"redirect without Location ({(int)resp.StatusCode})");
                    var next = loc.IsAbsoluteUri ? loc : new Uri(new Uri(Api), loc);
                    if (next.Scheme == "http")
                        next = new UriBuilder(next) { Scheme = "https", Port = 443 }.Uri;
                    previous = url;
                    authed = MaySendAuth(next, url, authed);
                    url = next;
                    continue;
                }
                if ((int)resp.StatusCode == 429 && attempt < 3)
                {
                    // the server's Retry-After is a suggestion, not a license to
                    // hang the window: an uncapped wait once sat on "Checking…"
                    // for minutes, which is exactly how a button reads as dead
                    var wait = resp.Headers.RetryAfter?.Delta ?? TimeSpan.FromSeconds(4 * attempt);
                    if (wait > TimeSpan.FromSeconds(10)) wait = TimeSpan.FromSeconds(10);
                    else if (wait < TimeSpan.FromSeconds(2)) wait = TimeSpan.FromSeconds(2);
                    await Task.Delay(wait);
                    break;   // rebuild request from scratch, same url
                }
                if (!resp.IsSuccessStatusCode)
                    throw new HttpRequestException($"HTTP {(int)resp.StatusCode} {resp.ReasonPhrase} at {url}");
                return await resp.Content.ReadAsStringAsync();
            }
        }
        throw new HttpRequestException("too many redirects or repeated rate limiting");
    }

    public static async Task<bool> TryUseTokenAsync(string token)
    {
        try
        {
            await ApiSendAsync(HttpMethod.Get, "/chats/?page=1&size=1", null, token);
            Token = token;
            AccountEmail = JwtEmail(token) ?? "(unknown)";
            LastAuthError = "";
            return true;
        }
        catch (Exception ex)
        {
            LastAuthError = $"{ex.GetType().Name}: {ex.Message}";
            return false;
        }
    }

    public static async Task<List<JsonElement>> ListAllChatsAsync()
    {
        var chats = new List<JsonElement>();
        for (int page = 1; page <= 50; page++)
        {
            var raw = await ApiSendAsync(HttpMethod.Get, $"/chats/?page={page}&size=100", null, Token!);
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            if (root.ValueKind == JsonValueKind.Object &&
                (root.TryGetProperty("items", out var items) || root.TryGetProperty("data", out items)))
                root = items;
            if (root.ValueKind != JsonValueKind.Array || root.GetArrayLength() == 0) break;
            foreach (var c in root.EnumerateArray())
                chats.Add(JsonSerializer.Deserialize<JsonElement>(c.GetRawText()));
            if (root.GetArrayLength() < 100) break;
        }
        return chats;
    }

    public sealed record WebsiteStatus(string Email, List<string> ChatIds, string NewestUpdated, List<string> OtherEmails);

    /// <summary>Distinct non-guest emails seen in the last discovery scan, even
    /// expired ones. Machines routinely hold several browser accounts; the app
    /// uses the newest VALID session, and this list is how the UI surfaces
    /// "your chats may live under one of these other accounts" (2026-12-13
    /// incident: Brave held two accounts, newest valid one wasn't the user's).</summary>
    public static List<string> LastFoundEmails { get; private set; } = new();

    /// <summary>Browsers installed on this machine whose saved sign-ins the OS
    /// refused to let this app read (filled by FindTokenCandidates).</summary>
    public static List<string> BlockedBrowsers { get; private set; } = new();

    /// <summary>How the last check ended. The UI switches on this instead of
    /// treating every null as "sign in first" - that collapse hid a macOS
    /// permission block behind a sign-in message for five releases.</summary>
    public enum CheckOutcome { Ok, AccessBlocked, RateLimited, Unreachable, NoWorkingSignIn, NothingFound, PastedSignInRejected }

    public static CheckOutcome Outcome { get; private set; } = CheckOutcome.NothingFound;

    /// <summary>One on-demand query: find a working sign-in in browser storage,
    /// ask the website for the chat list, return just enough to compare with
    /// the newest backup. The only caller is a button press - the app never
    /// runs this on its own. Null means "read Outcome".
    /// Validation is capped at 8 non-guest candidates: each try sends that
    /// token to chat.z.ai, and leveldb holds JWTs from unrelated sites too -
    /// validating the whole list would ship other sites' tokens there.</summary>
    public static async Task<WebsiteStatus?> QueryWebsiteNowAsync(Action<string>? log = null)
    {
        var all = FindTokenCandidates();
        LastFoundEmails = all.Select(c => c.Email)
            .Where(e => !e.StartsWith("guest-", StringComparison.Ordinal))
            .Distinct(StringComparer.Ordinal)
            .ToList();
        // A browser we were not allowed to read outranks "sign in first": the
        // working sign-in may well be the one behind that door.
        CheckOutcome Failed() => BlockedBrowsers.Count > 0 ? CheckOutcome.AccessBlocked
            : all.Count > 0 ? CheckOutcome.NoWorkingSignIn : CheckOutcome.NothingFound;
        if (all.Count == 0)
        {
            Outcome = Failed();
            return null;
        }
        int tried = 0;
        foreach (var c in all)
        {
            if (c.Email.StartsWith("guest-", StringComparison.Ordinal))
            {
                log?.Invoke("  skipping a guest sign-in - guest mode has its own, empty chat list");
                continue;
            }
            if (tried >= 8)
            {
                log?.Invoke("  stopped after 8 sign-in attempts - log in to chat.z.ai fresh and try again");
                break;
            }
            tried++;
            log?.Invoke($"  trying: {c.Email}  ({c.Where})");
            if (!await TryUseTokenAsync(c.Token))
            {
                if (LastAuthError.Contains("429"))
                {
                    // one limiter trip means more tries right now only make it
                    // worse - stop early and let the UI say "wait a minute"
                    Outcome = CheckOutcome.RateLimited;
                    log?.Invoke("  the site is limiting check-ins - stopping early");
                    return null;
                }
                if (!LastAuthError.StartsWith("HttpRequestException: HTTP ", StringComparison.Ordinal))
                {
                    // not an answer from the site at all (timeout, no
                    // connection, DNS): every other candidate hits the same
                    // wall, and this is NOT "your sign-in expired"
                    Outcome = CheckOutcome.Unreachable;
                    log?.Invoke("  couldn't reach chat.z.ai - stopping early");
                    return null;
                }
                // gentle pacing: repeated presses + immediate retries are what
                // trips the site's rate limiter in the first place
                await Task.Delay(1200);
                continue;
            }
            log?.Invoke($"Signed in as {AccountEmail}.");
            Outcome = CheckOutcome.Ok;
            return await WebsiteStatusForCurrentSignInAsync();
        }
        Outcome = Failed();
        return null;
    }

    /// <summary>Use a sign-in the app did not find in browser storage: pasted
    /// by hand (chat.z.ai -> developer console ->
    /// <c>copy(localStorage.token)</c>), or read from the sign-in window
    /// (SignInBrowser). It lives in memory for this session only - never
    /// written to disk - and goes to chat.z.ai alone (auth is host-scoped),
    /// exactly like a discovered one.</summary>
    public static async Task<WebsiteStatus?> UsePastedSignInAsync(string pasted, Action<string>? log = null)
    {
        Outcome = CheckOutcome.PastedSignInRejected;
        var token = pasted.Trim().Trim('"', '\'').Trim();
        if (token.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase)) token = token["Bearer ".Length..].Trim();
        if (token.Length < 20 || token.Any(char.IsWhiteSpace)) return null;
        if (!await TryUseTokenAsync(token))
        {
            if (LastAuthError.Contains("429")) Outcome = CheckOutcome.RateLimited;
            else if (!LastAuthError.StartsWith("HttpRequestException: HTTP ", StringComparison.Ordinal)) Outcome = CheckOutcome.Unreachable;
            return null;
        }
        log?.Invoke($"Using that sign-in as {AccountEmail}.");
        Outcome = CheckOutcome.Ok;
        return await WebsiteStatusForCurrentSignInAsync();
    }

    /// <summary>The one line a user can paste into Terminal to run this app
    /// headless - for when Terminal holds a permission this app does not. Uses
    /// the real install location: a translocated (randomized) path would be
    /// stale by the next launch.</summary>
    public static string TerminalCommand()
    {
        var exe = Environment.ProcessPath ?? "";
        if (exe.Length == 0 || exe.Contains("AppTranslocation", StringComparison.Ordinal))
            exe = OperatingSystem.IsMacOS()
                ? "/Applications/ZaiChatRecovery.app/Contents/MacOS/ZaiChatRecovery"
                : OperatingSystem.IsWindows()
                    ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "ZaiChatRecovery", "ZaiChatRecovery.exe")
                    : exe;
        return $"\"{exe}\" --save";
    }

    private static async Task<WebsiteStatus> WebsiteStatusForCurrentSignInAsync()
    {
        var chats = await ListAllChatsAsync();
        long newest = 0;
        foreach (var ch in chats)
            if (ch.TryGetProperty("updated_at", out var u) && u.ValueKind == JsonValueKind.Number
                    && u.GetInt64() > newest)
                newest = u.GetInt64();
        return new WebsiteStatus(AccountEmail ?? "(unknown)",
            chats.Select(c => c.GetProperty("id").GetString() ?? "").ToList(), PtTimeMs(newest),
            LastFoundEmails
                .Where(e => !string.Equals(e, AccountEmail, StringComparison.OrdinalIgnoreCase))
                .ToList());
    }

    public static async Task<JsonElement> GetChatDetailAsync(string id)
    {
        var raw = await ApiSendAsync(HttpMethod.Get, $"/chats/{id}", null, Token!);
        using var doc = JsonDocument.Parse(raw);
        return JsonSerializer.Deserialize<JsonElement>(doc.RootElement.GetRawText());
    }

    public static async Task<Dictionary<string, JsonElement>> GetMessagesBatchAsync(string id, IEnumerable<string> msgIds)
    {
        var result = new Dictionary<string, JsonElement>();
        var ids = msgIds.ToList();
        for (int i = 0; i < ids.Count; i += 100)
        {
            var body = JsonSerializer.Serialize(new { ids = ids.GetRange(i, Math.Min(100, ids.Count - i)) });
            var raw = await ApiSendAsync(HttpMethod.Post, $"/chats/{id}/messages/batch", body, Token!);
            using var doc = JsonDocument.Parse(raw);
            if (doc.RootElement.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object)
                foreach (var prop in data.EnumerateObject())
                    result[prop.Name] = JsonSerializer.Deserialize<JsonElement>(prop.Value.GetRawText());
            await Task.Delay(400);
        }
        return result;
    }

    // ---- rendering ---------------------------------------------------------

    private static string PtTime(long? unixSeconds)
    {
        if (unixSeconds is null or 0) return "";
        try
        {
            var tz = TimeZoneInfo.FindSystemTimeZoneById(
                OperatingSystem.IsWindows() ? "Pacific Standard Time" : "America/Los_Angeles");
            return TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(unixSeconds.Value), tz)
                .ToString("yyyy-MM-dd HH:mm");
        }
        catch { return DateTimeOffset.FromUnixTimeSeconds(unixSeconds.Value).UtcDateTime.ToString("yyyy-MM-dd HH:mm"); }
    }

    internal static string PtTimeMs(long v) => v == 0 ? "" : PtTime(v > 1_000_000_000_000 ? v / 1000 : v);

    internal sealed record Row(string Role, string Stamp, string Text, string Think, string Tools,
        List<AttachmentExtract> Attachments)
    {
        public List<AttachmentView> Saved { get; } = new();
        /// <summary>Tool calls in full (name, arguments, results) - the
        /// reader shows names only; this keeps the "lossless copy" honest.</summary>
        public JsonNode? ToolDetail { get; set; }
    }

    // self-test hooks (nothing else uses them): stand-ins for the two network
    // steps of a save, so the parse-and-write path can be exercised offline
    // against the API's real shapes (--save-selftest)
    internal static Func<string, IEnumerable<string>, Task<Dictionary<string, JsonElement>>>? BatchOverride;
    internal static Func<string, Task<byte[]>>? DownloadOverride;

    internal static BlockRender RenderBlocks(JsonElement? blocks)
    {
        var vis = new List<string>();
        var think = new List<string>();
        var tools = new List<string>();
        var atts = new List<AttachmentExtract>();
        if (blocks is { ValueKind: JsonValueKind.Array } arr)
            foreach (var b in arr.EnumerateArray())
            {
                if (b.ValueKind != JsonValueKind.Object) continue;
                string type = Str(b, "type") ?? "";
                string? body = Str(b, "text") ?? Str(b, "content");
                switch (type)
                {
                    case "text":
                        if (!string.IsNullOrEmpty(body)) vis.Add(body!);
                        break;
                    case "reasoning":
                    case "thinking":
                        if (!string.IsNullOrEmpty(body)) think.Add(body!);
                        break;
                    case "tool_calls":
                        if (b.TryGetProperty("content", out var tc) && tc.ValueKind == JsonValueKind.Array)
                            foreach (var call in tc.EnumerateArray())
                            {
                                var fn = call.TryGetProperty("function", out var f) ? Str(f, "name") : null;
                                if (fn is { Length: > 0 }) tools.Add(fn);
                            }
                        break;
                    case "image_url":
                    case "image":
                        atts.Add(new("image", UrlOf(b, "image_url") ?? UrlOf(b, "url"), Str(b, "name")));
                        break;
                    case "file":
                    case "document":
                        atts.Add(new("file", UrlOf(b, "file") ?? UrlOf(b, "url"), Str(b, "name") ?? Str(b, "filename")));
                        break;
                    case "audio":
                        atts.Add(new("audio", UrlOf(b, "audio") ?? UrlOf(b, "url"), Str(b, "name")));
                        break;
                    default:
                        if (!string.IsNullOrEmpty(body)) vis.Add(body!);
                        break;
                }
            }
        return new BlockRender(string.Join("\n\n", vis), string.Join("\n\n", think),
            string.Join("; ", tools.Distinct()), atts);

        static string? UrlOf(JsonElement b, string key)
        {
            if (!b.TryGetProperty(key, out var v)) return null;
            if (v.ValueKind == JsonValueKind.String) return v.GetString();
            if (v.ValueKind == JsonValueKind.Object && v.TryGetProperty("url", out var u) && u.ValueKind == JsonValueKind.String)
                return u.GetString();
            return null;
        }
    }

    /// <summary>Everything one message is made of, read from where the API
    /// actually keeps it. The batch reply for a message is a full message
    /// object: <c>content</c> (prompts), <c>content_blocks</c> (replies: text,
    /// reasoning, tool_calls) and <c>files</c> (attachments, as site-relative
    /// URLs). The desktop port looked for the block array under a name the API
    /// does not use, inside that object - found nothing, and dropped every
    /// assistant reply: 59 chats were reported "saved" as 59 lone prompts
    /// (2026-12-13). A bare block array on the node is still accepted: that is
    /// the shape the port had assumed.</summary>
    internal sealed record MessageParts(string Text, string Think, string Tools, JsonNode? ToolDetail,
        List<AttachmentExtract> Attachments);

    internal static MessageParts ReadMessage(JsonElement node)
    {
        JsonElement? detail = null;
        foreach (var holder in new[] { "content_detail", "content_detail_v" })
            if (node.TryGetProperty(holder, out var h) && h.ValueKind == JsonValueKind.Object) { detail = h; break; }
        var blocks = ContentBlocks(node, detail);
        var br = RenderBlocks(blocks);
        string text = br.Vis;
        if (text.Length == 0)
            text = Str(node, "content") ?? (detail is { } d ? Str(d, "content") : null) ?? "";
        var atts = new List<AttachmentExtract>(br.Attachments);
        var files = detail is { } dd ? FilesOf(dd) : new List<AttachmentExtract>();
        if (files.Count == 0) files = FilesOf(node);
        atts.AddRange(files);
        return new MessageParts(text, br.Think, br.Tools, ToolDetailOf(blocks), atts);
    }

    /// <summary>The block array, wherever a version of the API has put it.</summary>
    private static JsonElement? ContentBlocks(JsonElement node, JsonElement? detail)
    {
        if (detail is { } d)
        {
            if (d.TryGetProperty("content_blocks", out var b1) && b1.ValueKind == JsonValueKind.Array) return b1;
            if (d.TryGetProperty("content_detail_v", out var b2) && b2.ValueKind == JsonValueKind.Array) return b2;
        }
        if (node.TryGetProperty("content_blocks", out var b3) && b3.ValueKind == JsonValueKind.Array) return b3;
        if (node.TryGetProperty("content_detail_v", out var b4) && b4.ValueKind == JsonValueKind.Array) return b4;
        return null;
    }

    /// <summary>Attachments of one message, from the batch reply's `files`:
    /// type doc / file / image / audio, a name, and a URL RELATIVE to the site
    /// (/api/v1/files/…). Resolved here, so the downloader only ever sees an
    /// absolute z.ai URL and the host-scoped auth rule stays simple.</summary>
    /// <summary>http(s), and nothing else. A site path like /api/v1/… parses
    /// as a *file* URI on .NET ("absolute", IsFile) - so "is it absolute?" is
    /// the wrong question to ask of a URL that may be relative.</summary>
    private static bool IsHttpUrl(string s) =>
        Uri.TryCreate(s, UriKind.Absolute, out var u) && (u.Scheme == Uri.UriSchemeHttp || u.Scheme == Uri.UriSchemeHttps);

    private static List<AttachmentExtract> FilesOf(JsonElement detail)
    {
        var list = new List<AttachmentExtract>();
        if (!detail.TryGetProperty("files", out var files) || files.ValueKind != JsonValueKind.Array) return list;
        foreach (var f in files.EnumerateArray())
        {
            if (f.ValueKind != JsonValueKind.Object) continue;
            JsonElement? fileObj = f.TryGetProperty("file", out var fo) && fo.ValueKind == JsonValueKind.Object ? fo : null;
            JsonElement? metaObj = fileObj is { } fo2 && fo2.TryGetProperty("meta", out var mo) && mo.ValueKind == JsonValueKind.Object ? mo : null;
            string? url = Str(f, "url");
            if (string.IsNullOrEmpty(url) && metaObj is { } m2)
                url = Str(m2, "cdn_url");
            // Some uploaded files (.zip, .HEIC) arrive with no `url` and no
            // `cdn_url`, only an `id` - the website still serves the file at
            // `/api/v1/files/{id}/content` (verified live on 4 of 4 real files).
            if (string.IsNullOrEmpty(url))
            {
                string? fid = Str(f, "id") ?? (fileObj is { } fo3 ? Str(fo3, "id") : null);
                if (!string.IsNullOrEmpty(fid))
                    url = $"/api/v1/files/{Uri.EscapeDataString(fid)}/content";
            }
            // site-relative and already rooted at /api/v1: resolve against the
            // ORIGIN, not against the API base (…/api/v1/api/v1/…)
            if (!string.IsNullOrEmpty(url) && !IsHttpUrl(url))
                url = new Uri(Api).GetLeftPart(UriPartial.Authority) + "/" + url.TrimStart('/');
            // `/api/v1/files/{id}` serves the file's JSON RECORD (~600 bytes) -
            // the file itself is one segment further. Found the hard way: the
            // first real save stored eight such records as "8 attachments".
            if (url is not null && url.Contains("/api/v1/files/", StringComparison.Ordinal)
                && !url.EndsWith("/content", StringComparison.Ordinal))
                url += "/content";
            string kind = (Str(f, "type") ?? Str(f, "media") ?? "file").ToLowerInvariant() switch
            {
                "image" => "image",
                "audio" => "audio",
                _ => "file",
            };
            long size = f.TryGetProperty("size", out var sz) && sz.ValueKind == JsonValueKind.Number ? sz.GetInt64()
                : metaObj is { } m3 && m3.TryGetProperty("size", out var msz) && msz.ValueKind == JsonValueKind.Number ? msz.GetInt64()
                : 0;
            list.Add(new AttachmentExtract(kind, url,
                Str(f, "name") ?? Str(f, "filename") ?? (fileObj is { } fo4 ? Str(fo4, "filename") : null), size));
        }
        return list;
    }

    /// <summary>Tool calls in full: name, arguments, and what the tool
    /// returned. The transcript shows names only ("tools used: search"); the
    /// results a reply was built on are context worth keeping.</summary>
    private static JsonNode? ToolDetailOf(JsonElement? blocks)
    {
        if (blocks is not { ValueKind: JsonValueKind.Array } arr) return null;
        JsonArray? calls = null;
        foreach (var b in arr.EnumerateArray())
        {
            if (Str(b, "type") != "tool_calls" || !b.TryGetProperty("content", out var content)
                || content.ValueKind != JsonValueKind.Array)
                continue;
            foreach (var call in content.EnumerateArray())
            {
                if (!call.TryGetProperty("function", out var fn) || fn.ValueKind != JsonValueKind.Object) continue;
                string? name = Str(fn, "name");
                if (name is null) continue;
                calls ??= new JsonArray();
                var o = new JsonObject { ["name"] = name };
                if (fn.TryGetProperty("arguments", out var args)) o["arguments"] = JsonNode.Parse(args.GetRawText());
                if (b.TryGetProperty("results", out var results)) o["results"] = JsonNode.Parse(results.GetRawText());
                calls.Add(o);
            }
        }
        return calls;
    }

    internal static string? Str(JsonElement o, string k) =>
        o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static string ExtensionOf(string source, string kind)
    {
        // A plain file name is a RELATIVE uri, and GetComponents refuses those
        // (it threw on the first real attachment this path ever saw).
        string path = Uri.TryCreate(source, UriKind.Absolute, out var absolute)
            ? absolute.GetComponents(UriComponents.Path, UriFormat.Unescaped)
            : source;
        var ext = Path.GetExtension(path);
        if (string.IsNullOrEmpty(ext))
            ext = kind switch { "image" => ".png", "audio" => ".mp3", _ => ".bin" };
        return ext.Length > 1 && ext.Length <= 6 ? ext : ".bin";
    }

    internal static List<string> Linearize(Dictionary<string, JsonElement> messages, string? currentId = null)
    {
        // When the website names its active leaf (chat.history.currentId), walk
        // backward via parentId and reverse: that is the exact branch shown on
        // chat.z.ai. Walking children[^1] in JSON object order followed an
        // abandoned side branch on a real 65-node chat (28 of 62 messages).
        if (!string.IsNullOrEmpty(currentId) && messages.ContainsKey(currentId))
        {
            var chain = new List<string>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            string? cur = currentId;
            while (cur is not null && messages.ContainsKey(cur) && seen.Add(cur))
            {
                chain.Add(cur);
                var m = messages[cur];
                cur = m.TryGetProperty("parentId", out var p) && p.ValueKind == JsonValueKind.String
                    ? p.GetString() : null;
                if (string.IsNullOrEmpty(cur)) break;
            }
            chain.Reverse();
            return chain;
        }
        var children = new Dictionary<string, List<string>>(); // "" = no parent
        foreach (var (k, m) in messages)
        {
            string parent = m.TryGetProperty("parentId", out var p) && p.ValueKind == JsonValueKind.String
                ? p.GetString() ?? "" : "";
            if (!children.TryGetValue(parent, out var list)) children[parent] = list = new();
            list.Add(k);
        }
        // Iterative root->leaf walk (recursion would overflow ~1000-message
        // chats, which is precisely the heavy-user case this tool serves).
        var order = new List<string>();
        if (children.TryGetValue("", out var roots) && roots.Count > 0)
        {
            foreach (var r in roots.Where(messages.ContainsKey))
            {
                string? node = r;
                while (node is not null && messages.ContainsKey(node))
                {
                    order.Add(node);
                    var kids = children.TryGetValue(node, out var k2) && k2.Count > 0 ? k2 : null;
                    node = kids is null ? null : kids[^1];
                    // a parent cycle in corrupt data would loop forever; a valid
                    // walk can never exceed the message count
                    if (order.Count > messages.Count) break;
                }
            }
        }
        else
        {
            order.AddRange(messages.Keys);
        }
        return order;
    }

    private static string SafeName(string title) =>
        string.Join("_", (title.Length > 50 ? title[..50] : title).Split(Path.GetInvalidFileNameChars())).Trim();

    public static async Task<(string file, int messages, int attachments)> RenderChatAsync(JsonElement meta, JsonElement detail, string outDir)
    {
        string id = meta.GetProperty("id").GetString()!;
        string title = meta.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() ?? "untitled" : "untitled";

        var messages = new Dictionary<string, JsonElement>();
        string? currentId = null;
        if (detail.TryGetProperty("chat", out var chat) && chat.TryGetProperty("history", out var hist))
        {
            currentId = Str(hist, "currentId");
            if (hist.TryGetProperty("messages", out var messagesEl) && messagesEl.ValueKind == JsonValueKind.Object)
                foreach (var p in messagesEl.EnumerateObject())
                    messages[p.Name] = JsonSerializer.Deserialize<JsonElement>(p.Value.GetRawText());
        }

        var content = BatchOverride is not null
            ? await BatchOverride(id, messages.Keys)
            : await GetMessagesBatchAsync(id, messages.Keys);
        foreach (var (k, cm) in content)
        {
            if (!messages.TryGetValue(k, out var node)) continue;
            using var ms = new MemoryStream();
            using (var jw = new Utf8JsonWriter(ms))
            {
                jw.WriteStartObject();
                foreach (var prop in node.EnumerateObject()) prop.WriteTo(jw);
                jw.WritePropertyName("content_detail");   // the API's own name for it (the Python CLI uses the same)
                cm.WriteTo(jw);
                jw.WriteEndObject();
            }
            messages[k] = JsonSerializer.Deserialize<JsonElement>(ms.ToArray());
        }

        var order = Linearize(messages, currentId);
        string fname = $"{SafeName(title)}__{id[..8]}.md";
        int n = 0;
        var rows = new List<Row>();
        foreach (var k in order)
        {
            if (!messages.TryGetValue(k, out var m)) continue;
            string role = m.TryGetProperty("role", out var r2) && r2.ValueKind == JsonValueKind.String ? r2.GetString() ?? "?" : "?";
            var parts = ReadMessage(m);
            if (parts.Text.Length == 0 && parts.Think.Length == 0 && parts.Tools.Length == 0 && parts.Attachments.Count == 0) continue;
            n++;
            string stamp = m.TryGetProperty("timestamp", out var ts) && ts.ValueKind == JsonValueKind.Number ? PtTimeMs(ts.GetInt64()) : "";
            rows.Add(new Row(role.ToUpperInvariant(), stamp, parts.Text, parts.Think, parts.Tools, parts.Attachments)
            {
                ToolDetail = parts.ToolDetail,
            });
        }

        // download attachments now, while the session sign-in is alive
        int attCount = 0;
        var attDir = Path.Combine("attachments", id[..8]);
        int seq = 0;
        foreach (var row in rows)
        {
            foreach (var a in row.Attachments)
            {
                seq++;
                var ext = ExtensionOf(a.Name ?? a.Url ?? "", a.Kind);
                var fileName = SafeName(a.Name ?? $"attachment{ext}");
                if (!Path.HasExtension(fileName)) fileName += ext;
                if (string.IsNullOrWhiteSpace(fileName)) fileName = $"attachment{ext}";
                if (a.Url is null)
                {
                    row.Saved.Add(new AttachmentView(a.Kind, null, fileName, 0, true));
                    continue;
                }
                try
                {
                    var rel = $"{attDir.Replace('\\', '/')}/{seq:000}_{fileName}";
                    var bytes = DownloadOverride is not null
                        ? await DownloadOverride(a.Url)
                        : await ApiDownloadAsync(a.Url, Token!);
                    if (bytes.Length == 0 || bytes.Length > 200L * 1024 * 1024)
                        throw new HttpRequestException("empty or oversized download");
                    // The website states each file's size. A body of another
                    // length is not the file - and must never be stored as if
                    // it were: it goes down as missing, to be fetched again.
                    if (a.Size > 0 && bytes.Length != a.Size)
                        throw new HttpRequestException($"download is {bytes.Length:N0} bytes, the website says {a.Size:N0}");
                    Directory.CreateDirectory(Path.Combine(outDir, attDir));
                    await File.WriteAllBytesAsync(Path.Combine(outDir, rel.Replace('/', Path.DirectorySeparatorChar)), bytes);
                    row.Saved.Add(new AttachmentView(a.Kind, rel, fileName, bytes.Length, false));
                    attCount++;
                }
                catch (Exception)
                {
                    row.Saved.Add(new AttachmentView(a.Kind, null, fileName, 0, true));
                }
                await Task.Delay(200);
            }
        }

        // markdown
        var sb = new StringBuilder();
        sb.AppendLine($"# {title}").AppendLine();
        sb.AppendLine($"- id: {id}");
        sb.AppendLine($"- direct url: https://chat.z.ai/c/{id}");
        sb.AppendLine($"- created: {PtTimeMs(meta.TryGetProperty("created_at", out var ca) ? ca.GetInt64() : 0)}");
        sb.AppendLine($"- updated: {PtTimeMs(meta.TryGetProperty("updated_at", out var ua2) ? ua2.GetInt64() : 0)}");
        sb.AppendLine().AppendLine("---").AppendLine();
        foreach (var row in rows)
        {
            sb.AppendLine($"## {row.Role}{(row.Stamp.Length > 0 ? "  (" + row.Stamp + ")" : "")}").AppendLine();
            if (row.Think.Length > 0)
                sb.AppendLine($"<details><summary>thinking</summary>\n\n{row.Think[..Math.Min(4000, row.Think.Length)]}\n\n</details>").AppendLine();
            if (row.Tools.Length > 0)
                sb.AppendLine($"> tools used: {row.Tools}").AppendLine();
            if (row.Text.Length > 0) sb.AppendLine(row.Text).AppendLine();
            foreach (var a in row.Saved)
            {
                if (a.Missing)
                    sb.AppendLine($"_(attachment could not be saved: {a.Name})_").AppendLine();
                else if (a.Kind == "image")
                    sb.AppendLine($"![{a.Name}]({a.Path?.Replace(" ", "%20")})").AppendLine();
                else
                    sb.AppendLine($"[{a.Name}]({a.Path?.Replace(" ", "%20")})").AppendLine();
            }
        }
        await File.WriteAllTextAsync(Path.Combine(outDir, fname), sb.ToString());

        // enriched <id>.json: full ordered transcript, structured for the reader
        var arr = new JsonArray();
        foreach (var row in rows)
        {
            var o = new JsonObject
            {
                ["role"] = row.Role,
                ["stamp"] = row.Stamp,
                ["text"] = row.Text,
                ["thinking"] = row.Think,
                ["tools"] = row.Tools,
            };
            if (row.ToolDetail is not null) o["tool_calls"] = row.ToolDetail;
            if (row.Saved.Count > 0)
            {
                var aa = new JsonArray();
                foreach (var a in row.Saved)
                    aa.Add(new JsonObject
                    {
                        ["kind"] = a.Kind, ["path"] = a.Path, ["name"] = a.Name,
                        ["size"] = a.Size, ["missing"] = a.Missing,
                    });
                o["attachments"] = aa;
            }
            arr.Add(o);
        }
        await File.WriteAllTextAsync(Path.Combine(outDir, $"{id}.json"),
            new JsonObject
            {
                ["schema"] = "zai-recovery/3",
                ["id"] = id,
                ["title"] = title,
                ["updated_at"] = meta.TryGetProperty("updated_at", out var ua3) && ua3.ValueKind == JsonValueKind.Number ? ua3.GetInt64() : 0,
                ["messages"] = arr,
            }.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));

        return (fname, n, attCount);
    }

    /// <summary>Re-fetch one chat from the API and rewrite its backup files in place
    /// (transcript + attachments). Used by the reader's "Fetch attachments".
    /// Refuses to overwrite an existing backup when the API returns no message
    /// content (rate-limited or degraded responses must never destroy data).</summary>
    /// <summary>Keep the chat's created_at / updated_at when re-fetching a
    /// single chat (the reader's "Update from website"). Without these, a
    /// repaired chat landed with updated_at=0 and sank to the bottom of the list.</summary>
    internal static JsonObject BuildMetaFromDetail(string chatId, string fallbackTitle, JsonElement detail)
    {
        var meta = new JsonObject
        {
            ["id"] = chatId,
            ["title"] = Str(detail, "title") ?? fallbackTitle,
        };
        if (detail.TryGetProperty("created_at", out var ca) && ca.ValueKind == JsonValueKind.Number)
            meta["created_at"] = ca.GetInt64();
        if (detail.TryGetProperty("updated_at", out var ua) && ua.ValueKind == JsonValueKind.Number)
            meta["updated_at"] = ua.GetInt64();
        return meta;
    }

    public static async Task<(int messages, int attachments, string title)> RefetchChatAsync(string chatId, string title, string outDir)
    {
        var detail = await GetChatDetailAsync(chatId);
        var meta = BuildMetaFromDetail(chatId, title, detail);
        using var doc = JsonDocument.Parse(meta.ToJsonString());
        var treeIds = new List<string>();
        if (detail.TryGetProperty("chat", out var ch) && ch.TryGetProperty("history", out var h)
            && h.TryGetProperty("messages", out var ms) && ms.ValueKind == JsonValueKind.Object)
            treeIds = ms.EnumerateObject().Select(p => p.Name).ToList();
        if (treeIds.Count > 0)
        {
            var probe = await GetMessagesBatchAsync(chatId, treeIds);
            if (probe.Count == 0)
                throw new HttpRequestException("the API returned no message content (possibly rate-limited) - existing backup left untouched");
        }
        var (_, n, att) = await RenderChatAsync(doc.RootElement.Clone(), detail, outDir);
        return (n, att, Str(doc.RootElement, "title") ?? title);
    }

    public static async Task<byte[]> ApiDownloadAsync(string url, string token)
    {
        for (int attempt = 1; attempt <= 3; attempt++)
        {
            Uri u = new(url, UriKind.Absolute);
            Uri? previous = null;
            bool authed = IsZaiHost(u);
            bool retry = false;
            for (int hop = 0; hop < 6; hop++)
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, u);
                if (MaySendAuth(u, previous, authed))
                    req.Headers.Authorization = new("Bearer", token);
                req.Headers.TryAddWithoutValidation("User-Agent", Ua);
                using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead);
                if ((int)resp.StatusCode is 301 or 302 or 303 or 307 or 308)
                {
                    var loc = resp.Headers.Location;
                    if (loc is null) break;
                    var next = loc.IsAbsoluteUri ? loc : new Uri(u, loc);
                    if (next.Scheme == "http") next = new UriBuilder(next) { Scheme = "https", Port = 443 }.Uri;
                    previous = u;
                    authed = MaySendAuth(next, u, authed);
                    u = next;
                    continue;
                }
                if ((int)resp.StatusCode == 429 && attempt < 3)
                {
                    var wait = resp.Headers.RetryAfter?.Delta ?? TimeSpan.FromSeconds(4 * attempt);
                    if (wait > TimeSpan.FromSeconds(10)) wait = TimeSpan.FromSeconds(10);
                    else if (wait < TimeSpan.FromSeconds(2)) wait = TimeSpan.FromSeconds(2);
                    await Task.Delay(wait);
                    retry = true;
                    break;
                }
                resp.EnsureSuccessStatusCode();
                return await resp.Content.ReadAsByteArrayAsync();
            }
            if (!retry) break;
        }
        throw new HttpRequestException("download failed (redirect loop or repeated rate limiting)");
    }

    /// <summary>Does the chat's message tree hold anything at all?</summary>
    private static bool HasTreeNodes(JsonElement detail) =>
        detail.TryGetProperty("chat", out var ch) && ch.TryGetProperty("history", out var h)
        && h.TryGetProperty("messages", out var ms) && ms.ValueKind == JsonValueKind.Object && ms.EnumerateObject().Any();

    public sealed record RecoverySummary(int Done, int Failed, string OutDir, string MostRecentTitle, int Attachments);

    public static async Task<RecoverySummary> RecoverAllAsync(string outDir, int limit,
        Action<string> log, Func<int, int, string, Task> progress)
    {
        Directory.CreateDirectory(outDir);
        var chats = await ListAllChatsAsync();
        var sorted = chats.OrderByDescending(c => c.TryGetProperty("updated_at", out var u) ? u.GetInt64() : 0).ToList();
        if (limit > 0) sorted = sorted.Take(limit).ToList();
        log($"Found {sorted.Count} conversations.");
        var indexLines = new List<string>();
        var urlLines = new List<string>();
        var pageEntries = new List<ReopenPage.Entry>();
        int done = 0, failed = 0, i = 0, totalAtt = 0;
        string mostRecent = "";
        foreach (var c in sorted)
        {
            i++;
            string id = c.GetProperty("id").GetString()!;
            string title = c.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() ?? "untitled" : "untitled";
            if (mostRecent.Length == 0) mostRecent = title;
            string upd = PtTimeMs(c.TryGetProperty("updated_at", out var u) ? u.GetInt64() : 0);
            try
            {
                var detail = await GetChatDetailAsync(id);
                var (fname, n, nAtt) = await RenderChatAsync(c, detail, outDir);
                // messages on the website but nothing written = a degraded
                // reply (rate limit, timeout): that chat is NOT saved, and
                // must not be counted as saved
                if (n == 0 && HasTreeNodes(detail))
                    throw new HttpRequestException("no message content came back (possibly rate-limited)");
                done++;
                totalAtt += nAtt;
                indexLines.Add($"- [{title}]({fname}) - {n} messages, updated {upd}");
                urlLines.Add($"| {i} | {title} | {upd} | https://chat.z.ai/c/{id} |");
                pageEntries.Add(new ReopenPage.Entry(id, title, upd, $"{n} messages", null));
                await progress(i, sorted.Count, title + (nAtt > 0 ? $" ({nAtt} attachments)" : ""));
            }
            catch (Exception ex)
            {
                failed++;
                log($"FAILED {id[..8]}: {ex.Message}");
                // still reopenable on the website, so it still belongs on the page
                pageEntries.Add(new ReopenPage.Entry(id, title, upd, null, null));
            }
            await Task.Delay(400);
        }
        await File.WriteAllTextAsync(Path.Combine(outDir, "INDEX.md"),
            $"# Recovered z.ai conversations ({done} chats)\n\nAccount: {AccountEmail}\n\n" + string.Join("\n", indexLines) + "\n");
        await File.WriteAllTextAsync(Path.Combine(outDir, "chat-urls.md"),
            "# Direct chat URLs\n\n| # | Title | Updated | URL |\n|---|---|---|---|\n" + string.Join("\n", urlLines) + "\n");
        await File.WriteAllTextAsync(Path.Combine(outDir, "reopen-chats.html"),
            ReopenPage.Build(AccountEmail, pageEntries));
        log("Wrote reopen-chats.html - the one-click page that reopens every chat on the website.");
        return new RecoverySummary(done, failed, outDir, mostRecent, totalAtt);
    }
}

// ---------------------------------------------------------------------------
// backup reader - loads ANY existing backup folder (app or python CLI format)
// ---------------------------------------------------------------------------

internal sealed record ChatSummary(string Id, string Title, string UpdatedText, int Messages, string JsonPath,
    int SavedAtts = 0, int MissingAtts = 0, int Replies = 0)
{
    /// <summary>Messages but not one assistant reply: a backup made by a
    /// version that could not read replies (every desktop save before
    /// v2026.12.23 - see SaveSelfTest). Such a chat needs saving again.</summary>
    public bool Replyless => Messages > 0 && Replies == 0;
}

internal sealed record MessageView(string Role, string Stamp, string Text, string Thinking, string Tools,
    List<AttachmentView> Attachments);

internal static class BackupReader
{
    /// <summary>Scan a backup folder for chat JSONs (skips index files).</summary>
    public static List<ChatSummary> ScanBackupFolder(string dir)
    {
        var list = new List<ChatSummary>();
        foreach (var f in Directory.GetFiles(dir, "*.json"))
        {
            var name = Path.GetFileName(f);
            if (name.StartsWith("_") || name.StartsWith("INDEX", StringComparison.OrdinalIgnoreCase)
                                     || name.StartsWith("chat-urls", StringComparison.OrdinalIgnoreCase))
                continue;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(f));
                var r = doc.RootElement;
                if (r.ValueKind != JsonValueKind.Object || !r.TryGetProperty("id", out _))
                    continue;
                string id = r.GetProperty("id").GetString() ?? Path.GetFileNameWithoutExtension(f);
                string title = r.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String
                    ? t.GetString() ?? "(untitled)" : "(untitled)";
                long upd = r.TryGetProperty("updated_at", out var u) && u.ValueKind == JsonValueKind.Number
                    ? u.GetInt64() : 0;
                int count = 0;
                int savedAtts = 0, missingAtts = 0, replies = 0;
                if (r.TryGetProperty("messages", out var ms))
                {
                    if (ms.ValueKind == JsonValueKind.Array)
                    {
                        count = ms.GetArrayLength();
                        // attachment health rides along with the same parse -
                        // python-schema backups have no records and read as zero
                        foreach (var m in ms.EnumerateArray())
                        {
                            if (Recovery.Str(m, "role") is { } role && role.Equals("ASSISTANT", StringComparison.OrdinalIgnoreCase)) replies++;
                            if (m.TryGetProperty("attachments", out var aa) && aa.ValueKind == JsonValueKind.Array)
                                foreach (var a in aa.EnumerateArray())
                                    if (a.TryGetProperty("missing", out var mi) && mi.ValueKind == JsonValueKind.True) missingAtts++;
                                    else savedAtts++;
                        }
                    }
                    else if (ms.ValueKind == JsonValueKind.Object) count = ms.EnumerateObject().Count();
                }
                else if (r.TryGetProperty("chat", out var ch) && ch.TryGetProperty("history", out var h)
                         && h.TryGetProperty("messages", out var m2) && m2.ValueKind == JsonValueKind.Object)
                {
                    count = m2.EnumerateObject().Count();
                    // the tree holds every branch, incl. abandoned ones; count
                    // replies on the branch the reader will show
                    var tree = new Dictionary<string, JsonElement>();
                    foreach (var p in m2.EnumerateObject()) tree[p.Name] = p.Value.Clone();
                    foreach (var k in Recovery.Linearize(tree, Recovery.Str(h, "currentId")))
                        if (tree.TryGetValue(k, out var node) && Recovery.Str(node, "role") is { } role
                            && role.Equals("assistant", StringComparison.OrdinalIgnoreCase)) replies++;
                }
                list.Add(new ChatSummary(id, title, Recovery.PtTimeMs(upd), count, f, savedAtts, missingAtts, replies));
            }
            catch (Exception) { /* not one of ours */ }
        }
        return list.OrderByDescending(s => s.UpdatedText).ToList();
    }

    /// <summary>Load one chat's transcript: new schema, python schema, or md fallback.</summary>
    public static List<MessageView> LoadChat(ChatSummary s)
    {
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(s.JsonPath));
            var r = doc.RootElement;
            if (r.TryGetProperty("messages", out var ms) && ms.ValueKind == JsonValueKind.Array)
            {
                var views = new List<MessageView>();
                foreach (var m in ms.EnumerateArray())
                {
                    string role = m.TryGetProperty("role", out var ro) ? ro.GetString() ?? "" : "";
                    string stamp = m.TryGetProperty("stamp", out var st) ? st.GetString() ?? "" : "";
                    string text = m.TryGetProperty("text", out var tx) ? tx.GetString() ?? "" : "";
                    string think = m.TryGetProperty("thinking", out var th) ? th.GetString() ?? "" : "";
                    string tools = m.TryGetProperty("tools", out var tl) ? tl.GetString() ?? "" : "";
                    var atts = new List<AttachmentView>();
                    if (m.TryGetProperty("attachments", out var aa) && aa.ValueKind == JsonValueKind.Array)
                        foreach (var a in aa.EnumerateArray())
                            atts.Add(new AttachmentView(
                                Recovery.Str(a, "kind") ?? "file",
                                Recovery.Str(a, "path"),
                                Recovery.Str(a, "name") ?? "attachment",
                                a.TryGetProperty("size", out var sz) && sz.ValueKind == JsonValueKind.Number ? sz.GetInt64() : 0,
                                a.TryGetProperty("missing", out var mi) && mi.ValueKind == JsonValueKind.True));
                    if (text.Length == 0 && think.Length == 0 && atts.Count == 0) continue;
                    views.Add(new MessageView(role, stamp, text, think, tools, atts));
                }
                if (views.Count > 0) return views;
            }
            if (r.TryGetProperty("chat", out var chat) && chat.TryGetProperty("history", out var hist)
                && hist.TryGetProperty("messages", out var tree) && tree.ValueKind == JsonValueKind.Object)
            {
                var messages = new Dictionary<string, JsonElement>();
                foreach (var p in tree.EnumerateObject())
                    messages[p.Name] = JsonSerializer.Deserialize<JsonElement>(p.Value.GetRawText());
                var views = new List<MessageView>();
                foreach (var k in Recovery.Linearize(messages, Recovery.Str(hist, "currentId")))
                {
                    if (!messages.TryGetValue(k, out var m)) continue;
                    string role = m.TryGetProperty("role", out var ro) ? (ro.GetString() ?? "?").ToUpperInvariant() : "?";
                    string stamp = m.TryGetProperty("timestamp", out var ts) && ts.ValueKind == JsonValueKind.Number ? Recovery.PtTimeMs(ts.GetInt64()) : "";
                    // one reader for both formats: later prompts live only in
                    // the batch reply, not on the node
                    var parts = Recovery.ReadMessage(m);
                    var atts = parts.Attachments
                        .Select(a => new AttachmentView(a.Kind, null, a.Name ?? "attachment", 0, true))
                        .ToList();
                    if (parts.Text.Length == 0 && parts.Think.Length == 0 && atts.Count == 0) continue;
                    views.Add(new MessageView(role, stamp, parts.Text, parts.Think, parts.Tools, atts));
                }
                if (views.Count > 0) return views;
            }
        }
        catch (Exception) { }
        // fall back to the markdown twin (our own format, trivially parseable)
        var md = FindMdFor(Path.GetDirectoryName(s.JsonPath) ?? ".", s.Id);
        return md is null ? new List<MessageView>() : ParseMdFile(md);
    }

    private static string? FindMdFor(string dir, string id)
    {
        var byId = Directory.GetFiles(dir, "*" + id[..Math.Min(8, id.Length)] + "*.md");
        return byId.FirstOrDefault();
    }

    /// <summary>Parse our own markdown transcript format back into message views.</summary>
    public static List<MessageView> ParseMdFile(string path)
    {
        var views = new List<MessageView>();
        var dir = Path.GetDirectoryName(path) ?? ".";
        string? role = null, stamp = null, tools = "";
        var body = new StringBuilder();
        var think = new StringBuilder();
        var atts = new List<AttachmentView>();
        bool inThink = false;
        foreach (var rawLine in File.ReadAllLines(path))
        {
            var line = rawLine.TrimEnd();
            if (line.StartsWith("## "))
            {
                Flush();
                var header = line[3..].Trim();
                int paren = header.IndexOf("  (", StringComparison.Ordinal);
                if (paren > 0)
                {
                    stamp = header[(paren + 3)..].TrimEnd(')');
                    role = header[..paren].Trim();
                }
                else { role = header; stamp = ""; }
                body.Clear(); think.Clear(); atts.Clear(); tools = "";
                continue;
            }
            if (line.StartsWith("> tools used: ", StringComparison.OrdinalIgnoreCase))
            {
                tools = line["> tools used: ".Length..].Trim();
                continue;
            }
            var link = TryAttachmentLink(line);
            if (link is { } a)
            {
                bool exists = File.Exists(Path.Combine(dir, a.Path?.Replace('/', Path.DirectorySeparatorChar) ?? ""));
                atts.Add(new AttachmentView(a.Kind, a.Path, a.Name, 0, !exists));
                continue;
            }
            if (line.StartsWith("<details>", StringComparison.OrdinalIgnoreCase)) { inThink = true; continue; }
            if (line.StartsWith("</details>", StringComparison.OrdinalIgnoreCase)) { inThink = false; continue; }
            if (inThink && line.StartsWith("<summary>", StringComparison.OrdinalIgnoreCase)) continue;
            if (inThink) think.AppendLine(line);
            else if (role is not null) body.AppendLine(line);
        }
        Flush();
        return views;

        void Flush()
        {
            if (role is not null && (body.Length > 0 || think.Length > 0 || atts.Count > 0))
                views.Add(new MessageView(role, stamp ?? "", body.ToString().Trim(), think.ToString().Trim(), tools, atts.ToList()));
        }

        static (string Kind, string Path, string Name)? TryAttachmentLink(string line)
        {
            var m = System.Text.RegularExpressions.Regex.Match(line,
                @"^(!?)\[([^\]]*)\]\((attachments/[^)\s]+)\)\s*$");
            if (!m.Success) return null;
            return (m.Groups[1].Value == "!" ? "image" : "file",
                    Uri.UnescapeDataString(m.Groups[3].Value),
                    m.Groups[2].Value.Length > 0 ? m.Groups[2].Value : "attachment");
        }
    }
}
