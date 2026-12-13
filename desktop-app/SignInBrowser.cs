// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// The sign-in window - the permission-free way to get a sign-in.
//
// Reading the sign-in out of the browser's own storage needs an OS permission
// on current macOS, and that permission is tied to one exact build of an
// ad-hoc signed app (see TECHNICAL_NOTES §14). So instead of asking for the
// sign-in the browser already has, the app offers a Sign in button:
//
//   1. It starts a Chromium browser (Brave / Chrome / Edge / Chromium) with a
//      TEMPORARY profile at chat.z.ai - a normal, visible browser window.
//   2. The user signs in there, with the account whose chats they want.
//   3. The app reads localStorage.token from that page through the browser's
//      built-in automation channel (the same channel the developer console
//      uses) and closes the window.
//
// What keeps this honest:
//   - Nothing is read from the user's everyday browser profile. The channel
//     only exists for the temporary instance the app itself started.
//   - Only pages on chat.z.ai are evaluated, and only that one expression.
//   - The user's password is typed into chat.z.ai's own page in a real
//     browser - never into this app.
//   - The temporary profile is deleted afterwards, so no second copy of the
//     session is left on disk; the sign-in lives in memory for the session.
//   - --enable-automation is never passed: this is not a scripted browser.

using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal static class SignInBrowser
{
    public sealed record Browser(string Name, string ExePath, string? AppBundle);

    /// <summary>No usable sign-in / the site's own guest session / a real account.</summary>
    public enum TokenKind { None, Guest, Account }

    public sealed record Result(string? Token, string Message, bool WindowOpened);

    private const string ChatZai = "https://chat.z.ai/";
    /// <summary>What the app says when the sign-in window is gone.</summary>
    internal const string ClosedMessage = "The browser window was closed before you signed in.";
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(3) };

    /// <summary>Only the site's own pages are ever evaluated: https, and the
    /// host exactly chat.z.ai (where the sign-in lives) - not a look-alike,
    /// not a page that merely mentions it, not the login provider.</summary>
    public static bool IsChatZaiPage(string? url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var u)) return false;
        return u.Scheme == Uri.UriSchemeHttps && u.Host.Equals("chat.z.ai", StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>A sign-in is a JWT whose payload names an account. Before the
    /// user signs in, the site silently creates a guest session - which must
    /// NOT be mistaken for a sign-in (its empty chat list looks like total
    /// loss). Payload read locally; nothing is verified or sent anywhere.</summary>
    public static TokenKind Classify(string? token, out string email)
    {
        email = "";
        if (string.IsNullOrWhiteSpace(token) || token.Length < 20 || token.Count(c => c == '.') != 2)
            return TokenKind.None;
        try
        {
            var part = token.Split('.')[1].Replace('-', '+').Replace('_', '/');
            while (part.Length % 4 != 0) part += "=";
            using var doc = JsonDocument.Parse(Convert.FromBase64String(part));
            if (doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("email", out var e) && e.ValueKind == JsonValueKind.String)
                email = e.GetString() ?? "";
        }
        catch { return TokenKind.None; }
        return email.StartsWith("guest-", StringComparison.Ordinal) ? TokenKind.Guest : TokenKind.Account;
    }

    // ---- which browser ------------------------------------------------------

    /// <summary>UI smoke may pretend a browser is / is not installed, so both
    /// layouts get checked on one machine.</summary>
    internal static bool? SmokeAvailable;

    /// <summary>Can the sign-in window be offered on this machine at all? A
    /// handful of file-existence checks; nothing is started until Sign in.</summary>
    public static bool IsAvailable => SmokeAvailable ?? FindBrowser() is not null;

    /// <summary>The best Chromium browser to open the sign-in window in:
    /// the one this machine already uses, else the first one installed.</summary>
    public static Browser? FindBrowser()
    {
        var found = new List<Browser>();
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (OperatingSystem.IsMacOS())
        {
            foreach (var root in new[] { "/Applications", Path.Combine(home, "Applications") })
            {
                void Add(string name, string app, string exe)
                {
                    var bundle = Path.Combine(root, app);
                    var path = Path.Combine(bundle, "Contents", "MacOS", exe);
                    if (File.Exists(path)) found.Add(new Browser(name, path, bundle));
                }
                Add("Brave", "Brave Browser.app", "Brave Browser");
                Add("Chrome", "Google Chrome.app", "Google Chrome");
                Add("Edge", "Microsoft Edge.app", "Microsoft Edge");
                Add("Chromium", "Chromium.app", "Chromium");
            }
        }
        else if (OperatingSystem.IsWindows())
        {
            string pf = Environment.GetEnvironmentVariable("ProgramFiles") ?? "";
            string pf86 = Environment.GetEnvironmentVariable("ProgramFiles(x86)") ?? "";
            string la = Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "";
            void Add(string name, params string[] paths)
            {
                foreach (var p in paths)
                    if (p.Length > 0 && File.Exists(p)) { found.Add(new Browser(name, p, null)); return; }
            }
            Add("Chrome",
                Path.Combine(pf, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(pf86, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(la, "Google", "Chrome", "Application", "chrome.exe"));
            Add("Edge",
                Path.Combine(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
                Path.Combine(pf, "Microsoft", "Edge", "Application", "msedge.exe"));
            Add("Brave",
                Path.Combine(pf, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
                Path.Combine(pf86, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
                Path.Combine(la, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"));
        }
        else
        {
            foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "")
                         .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
                foreach (var (name, exe) in new[]
                         {
                             ("Brave", "brave-browser"), ("Brave", "brave"),
                             ("Chrome", "google-chrome"), ("Chrome", "google-chrome-stable"),
                             ("Edge", "microsoft-edge"), ("Edge", "microsoft-edge-stable"),
                             ("Chromium", "chromium"), ("Chromium", "chromium-browser"),
                         })
                {
                    var p = Path.Combine(dir, exe);
                    if (File.Exists(p) && !found.Any(f => f.Name == name)) found.Add(new Browser(name, p, null));
                }
        }
        if (found.Count == 0) return null;
        string? preferred = PreferredBrowserName(home);
        return found
            .OrderBy(f => f.Name == preferred ? 0 : 1)
            .ThenBy(f => f.Name switch { "Brave" => 0, "Chrome" => 1, "Edge" => 2, _ => 3 })
            .First();
    }

    /// <summary>Which of these browsers this machine uses day to day (its data
    /// folder exists - a plain existence check, nothing is read).</summary>
    private static string? PreferredBrowserName(string home)
    {
        var candidates = OperatingSystem.IsMacOS()
            ? new[]
            {
                ("Brave", Path.Combine(home, "Library", "Application Support", "BraveSoftware", "Brave-Browser")),
                ("Chrome", Path.Combine(home, "Library", "Application Support", "Google", "Chrome")),
                ("Edge", Path.Combine(home, "Library", "Application Support", "Microsoft Edge")),
            }
            : OperatingSystem.IsWindows()
                ? new[]
                {
                    ("Chrome", Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "", "Google", "Chrome")),
                    ("Edge", Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "", "Microsoft", "Edge")),
                    ("Brave", Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "", "BraveSoftware", "Brave-Browser")),
                }
                : new[]
                {
                    ("Brave", Path.Combine(home, ".config", "BraveSoftware", "Brave-Browser")),
                    ("Chrome", Path.Combine(home, ".config", "google-chrome")),
                    ("Edge", Path.Combine(home, ".config", "microsoft-edge")),
                };
        foreach (var (name, root) in candidates)
            if (root.Length > 0 && Directory.Exists(root)) return name;
        return null;
    }

    // ---- capture ------------------------------------------------------------

    /// <summary>Open the sign-in window and wait for the user to sign in.
    /// Returns the sign-in, or null with a plain reason (cancelled, window
    /// closed, nothing signed in yet). The browser is closed and the temporary
    /// profile deleted on every path, including cancellation and failure.
    /// <paramref name="onGuestSeen"/> is the self-test's hook to stand in for
    /// the user's login.</summary>
    public static async Task<Result> CaptureSignInAsync(Action<string> progress, CancellationToken ct, bool headless = false,
        TimeSpan? limit = null, Func<string, Task>? onGuestSeen = null, Action<string>? trace = null)
    {
        var browser = FindBrowser()
            ?? throw new InvalidOperationException("no supported browser was found (Brave, Chrome, Edge or Chromium).");
        var profile = Path.Combine(Path.GetTempPath(), "zai-signin-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(profile);
        trace?.Invoke("profile: " + profile);
        int port = FreePort();
        var args = new List<string>
        {
            $"--remote-debugging-port={port}",
            $"--user-data-dir={profile}",
            "--no-first-run",
            "--no-default-browser-check",
            "--window-size=1100,820",
        };
        if (headless)
        {
            args.Add("--headless=new");
            args.Add("--disable-gpu");
        }
        args.Add(ChatZai);
        Process? proc = null;
        int evals = 0, unreadable = 0;   // self-test trail: reads of the page
        try
        {
            proc = Launch(browser, args);
            var openDeadline = DateTime.UtcNow.AddSeconds(30);
            while (await GetJsonAsync($"http://127.0.0.1:{port}/json/version") is null)
            {
                ct.ThrowIfCancellationRequested();
                if (proc is { HasExited: true })
                    throw new InvalidOperationException($"{browser.Name} did not open a sign-in window (it closed right away).");
                if (DateTime.UtcNow > openDeadline)
                    throw new InvalidOperationException($"{browser.Name} did not open a sign-in window.");
                await Task.Delay(400, ct);
            }
            var openedAt = DateTime.UtcNow;
            trace?.Invoke($"channel up on 127.0.0.1:{port}");
            progress($"Waiting for you to sign in to chat.z.ai in the {browser.Name} window…");

            var deadline = openedAt + (limit ?? TimeSpan.FromMinutes(15));
            // two separate "gone" counts: passes without a channel, and passes
            // with a channel but no page. They must not reset each other.
            int gone = 0, empty = 0;
            string lastShape = "!";
            bool saidGuest = false, fronted = false, everSawPage = false, openedPage = false;
            while (DateTime.UtcNow < deadline)
            {
                ct.ThrowIfCancellationRequested();
                var targets = await GetJsonAsync($"http://127.0.0.1:{port}/json/list");
                if (targets is not JsonElement list || list.ValueKind != JsonValueKind.Array)
                {
                    // the channel is gone: the browser quit (Windows, Linux)
                    if (++gone >= 3)
                    {
                        trace?.Invoke("noticed: the browser quit (its channel is gone)");
                        return new Result(null, ClosedMessage, true);
                    }
                    await Task.Delay(700, ct);
                    continue;
                }
                gone = 0;
                var pages = list.EnumerateArray().Where(t => Str(t, "type") == "page").ToList();
                // what the browser has open, when it changes (the self-test's trail)
                string shape = string.Join(" | ", pages.Select(p =>
                {
                    string u = Str(p, "url") ?? "";
                    return u.Length > 60 ? u[..60] + "…" : u;
                }));
                if (shape != lastShape)
                {
                    lastShape = shape;
                    trace?.Invoke("pages: " + (shape.Length > 0 ? shape : "(none)"));
                }
                // On macOS a browser keeps running without windows, so a closed
                // window does NOT make the channel disappear - "no page left"
                // is what a closed window looks like there.
                if (pages.Count == 0)
                {
                    // counted on its own: this branch runs right after `gone`
                    // was reset, and a shared counter could never reach 3
                    if (++empty >= 3 && DateTime.UtcNow > openedAt.AddSeconds(5))
                    {
                        trace?.Invoke("noticed: no page left, so the window was closed");
                        return new Result(null, ClosedMessage, true);
                    }
                    await Task.Delay(700, ct);
                    continue;
                }
                empty = 0;
                bool sawPage = false;
                foreach (var target in pages)
                {
                    if (!IsChatZaiPage(Str(target, "url"))) continue;
                    var ws = Str(target, "webSocketDebuggerUrl");
                    if (ws is null) continue;
                    sawPage = true;
                    if (!fronted)
                    {
                        // once: put the sign-in page in front (a first-run
                        // welcome tab may have opened over it)
                        fronted = true;
                        trace?.Invoke("bringing the chat.z.ai page to the front: " + (await CallAsync(ws, "Page.bringToFront", "{}", ct) is null ? "no reply" : "ok"));
                    }
                    var token = await EvaluateAsync(ws, "localStorage.token || ''", ct);
                    if (trace is not null)
                    {
                        evals++;
                        if (token is null) unreadable++;
                    }
                    switch (Classify(token, out var email))
                    {
                        case TokenKind.Account:
                            progress($"Signed in as {email}.");
                            return new Result(token, "signed in", true);
                        case TokenKind.Guest when !saidGuest:
                            saidGuest = true;
                            everSawPage = true;
                            progress($"Waiting for you to sign in…  (the window starts as a guest - sign in there to continue)");
                            if (onGuestSeen is not null) await onGuestSeen(ws);
                            break;
                    }
                }
                if (!sawPage)
                {
                    // Only when chat.z.ai was never shown at all. A page that
                    // WAS there and is now somewhere else is the user mid
                    // sign-in (on the login provider's site) - left alone.
                    if (everSawPage || openedPage || DateTime.UtcNow < openedAt.AddSeconds(12)) { }
                    else
                    {
                        openedPage = true;
                        try { using var _ = await Http.PutAsync($"http://127.0.0.1:{port}/json/new?{ChatZai}", new StringContent("")); } catch { }
                    }
                }
                else everSawPage = true;
                await Task.Delay(1000, ct);
            }
            return new Result(null, "No sign-in yet.", true);
        }
        finally
        {
            trace?.Invoke($"page read {evals} time(s), {unreadable} unreadable");
            await CloseAsync(port, proc);
            bool removed = DeleteProfile(profile);
            trace?.Invoke(removed ? "profile removed" : "profile could NOT be removed");
        }
    }

    private static int FreePort()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    /// <summary>Starts the temporary browser instance. On macOS it goes through
    /// LaunchServices (`open`) so the window comes to the front as its own app;
    /// elsewhere the browser is started directly and can be stopped by handle.</summary>
    private static Process? Launch(Browser browser, List<string> args)
    {
        bool viaOpen = OperatingSystem.IsMacOS() && browser.AppBundle is not null;
        var psi = new ProcessStartInfo
        {
            // absolute: an app launched from Finder has a minimal PATH
            FileName = viaOpen ? "/usr/bin/open" : browser.ExePath,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
        };
        if (viaOpen)
        {
            psi.ArgumentList.Add("-n");   // a new instance, never the user's own
            psi.ArgumentList.Add("-a");
            psi.ArgumentList.Add(browser.AppBundle!);
            psi.ArgumentList.Add("--args");
        }
        foreach (var a in args) psi.ArgumentList.Add(a);
        var p = Process.Start(psi);
        if (p is null) return null;
        p.BeginOutputReadLine();   // drain: a full pipe would stall the browser
        p.BeginErrorReadLine();
        if (viaOpen)
        {
            // `open` returns as soon as the app is launched; a non-zero exit
            // here means the browser could not be started at all
            bool exited = p.WaitForExit(5000);
            int code = exited ? p.ExitCode : 0;
            p.Dispose();
            if (exited && code != 0)
                throw new InvalidOperationException($"{browser.Name} could not be opened.");
            return null;
        }
        return p;
    }

    /// <summary>Close the temporary instance through its own channel (never
    /// the user's everyday browser, which has no channel), then make sure the
    /// profile files are released before they are deleted.</summary>
    private static async Task CloseAsync(int port, Process? proc)
    {
        var versionUrl = $"http://127.0.0.1:{port}/json/version";
        try
        {
            if (await GetJsonAsync(versionUrl) is { } v
                && v.TryGetProperty("webSocketDebuggerUrl", out var ws) && ws.ValueKind == JsonValueKind.String)
                await SendAsync(ws.GetString()!, "{\"id\":1,\"method\":\"Browser.close\"}");
        }
        catch { }
        if (proc is not null)
        {
            try { if (!proc.WaitForExit(6000)) proc.Kill(entireProcessTree: true); }
            catch { }
            proc.Dispose();
        }
        for (int i = 0; i < 20 && await GetJsonAsync(versionUrl) is not null; i++)
            await Task.Delay(250);
    }

    private static bool DeleteProfile(string dir)
    {
        for (int i = 0; ; i++)
        {
            try
            {
                if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
                return true;
            }
            catch (Exception) when (i < 9) { Thread.Sleep(400); }
            catch { return false; }
        }
    }

    // ---- browser automation channel (what the developer console uses) ------

    private static async Task<JsonElement?> GetJsonAsync(string url)
    {
        try
        {
            using var resp = await Http.GetAsync(url);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
            return doc.RootElement.Clone();
        }
        catch { return null; }
    }

    /// <summary>One call to one page over the browser's automation channel
    /// (no Origin header: the browser only accepts console-style clients).
    /// Null whenever the page cannot be reached just now (mid-navigation,
    /// socket reset, error reply) - the caller simply tries again on its next
    /// pass.</summary>
    private static async Task<JsonElement?> CallAsync(string wsUrl, string method, string @params, CancellationToken ct)
    {
        try
        {
            using var ws = new ClientWebSocket();
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(8));
            await ws.ConnectAsync(new Uri(wsUrl), cts.Token);
            var message = JsonSerializer.Serialize(new
            {
                id = 1,
                method,
                @params = JsonDocument.Parse(@params).RootElement.Clone(),
            });
            await ws.SendAsync(Encoding.UTF8.GetBytes(message), WebSocketMessageType.Text, true, cts.Token);
            var buffer = new byte[16 * 1024];
            while (true)
            {
                using var received = new MemoryStream();
                WebSocketReceiveResult chunk;
                do
                {
                    chunk = await ws.ReceiveAsync(new ArraySegment<byte>(buffer), cts.Token);
                    if (chunk.MessageType == WebSocketMessageType.Close) return null;
                    received.Write(buffer, 0, chunk.Count);
                } while (!chunk.EndOfMessage);
                using var doc = JsonDocument.Parse(received.ToArray());
                var root = doc.RootElement;
                if (root.ValueKind == JsonValueKind.Object
                    && root.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.Number && id.GetInt32() == 1)
                    return root.Clone();   // the reply to this call (not an event)
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { return null; }
    }

    /// <summary>Evaluate one expression in the chat.z.ai page and return its
    /// string value - the same thing the developer console does with
    /// localStorage.token. The reply is {result:{result:{type,value}}} (a
    /// "remote object"); anything that is not a string - an exception while
    /// the document is still initializing, a non-string value - reads as
    /// "not available just now", and the caller tries again next pass.</summary>
    internal static async Task<string?> EvaluateAsync(string wsUrl, string expression, CancellationToken ct)
    {
        var reply = await CallAsync(wsUrl, "Runtime.evaluate",
            JsonSerializer.Serialize(new { expression, returnByValue = true }), ct);
        return reply is { ValueKind: JsonValueKind.Object } r
            && r.TryGetProperty("result", out var outer) && outer.ValueKind == JsonValueKind.Object
            && outer.TryGetProperty("result", out var remote) && remote.ValueKind == JsonValueKind.Object
            && remote.TryGetProperty("value", out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() : null;
    }

    private static async Task SendAsync(string wsUrl, string json)
    {
        try
        {
            using var ws = new ClientWebSocket();
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await ws.ConnectAsync(new Uri(wsUrl), cts.Token);
            await ws.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, cts.Token);
            await Task.Delay(300);   // the browser closes the socket on its way out
        }
        catch { }
    }

    private static string? Str(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : null;

    // ---- self-test ----------------------------------------------------------

    /// <summary>A syntactically valid sign-in for an address that does not
    /// exist. Used only by the self-test, and never sent to chat.z.ai.</summary>
    internal static string FakeToken(string email = "selftest@example.invalid")
    {
        static string Part(object o) => Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(o))
            .TrimEnd('=').Replace('+', '-').Replace('/', '_');
        return Part(new { alg = "none" }) + "." + Part(new { email }) + ".not-a-real-signature";
    }

    private static int ProfileCount() =>
        Directory.Exists(Path.GetTempPath())
            ? Directory.GetDirectories(Path.GetTempPath(), "zai-signin-*").Length : 0;

    /// <summary>Offline half (runs first, on every machine): the boundaries
    /// that keep the sign-in window honest - which pages may be read, and
    /// what counts as a sign-in.</summary>
    private static List<string> BoundaryProblems()
    {
        var problems = new List<string>();
        foreach (var (url, ok) in new (string?, bool)[]
                 {
                     ("https://chat.z.ai/", true), ("https://chat.z.ai/c/abc-123", true),
                     ("http://chat.z.ai/", false),                                  // not https
                     ("https://chat.z.ai.evil.example/", false),                    // look-alike host
                     ("https://evil.example/?next=https://chat.z.ai/", false),      // merely mentions it
                     ("https://z.ai/", false), ("https://accounts.google.com/", false),
                     ("about:blank", false), ("", false), (null, false),
                 })
            if (IsChatZaiPage(url) != ok) problems.Add($"page check wrong for '{url}'");
        if (Classify(null, out _) != TokenKind.None
            || Classify("", out _) != TokenKind.None
            || Classify("not-a-sign-in", out _) != TokenKind.None
            || Classify("a.b", out _) != TokenKind.None)
            problems.Add("junk was taken for a sign-in");
        if (Classify(FakeToken(), out var who) != TokenKind.Account || who != "selftest@example.invalid")
            problems.Add("an account sign-in was not recognized");
        if (Classify(FakeToken("guest-1234@guest.com"), out _) != TokenKind.Guest)
            problems.Add("a guest session was not recognized");
        return problems;
    }

    /// <summary>Runs the real machinery against a real browser: find it,
    /// start a temporary instance, read the real chat.z.ai page, correctly
    /// refuse its guest session, then (headless) stand in for the user's login
    /// and prove the transition is detected - and that the browser is closed
    /// and its temporary profile removed. `visible` opens a real window for a
    /// few seconds and only proves it opens and closes by itself.
    /// `closeWindow` stands in for the user closing the browser window before
    /// signing in: that must be noticed at once, not when the time runs out
    /// (headless and visible both, because on macOS a closed window leaves the
    /// browser running - see the capture loop).</summary>
    internal static async Task<string> SelfTestAsync(bool visible, bool closeWindow = false)
    {
        var sb = new StringBuilder();
        var problems = BoundaryProblems();
        sb.AppendLine("page and sign-in checks: " + (problems.Count == 0 ? "OK" : string.Join("; ", problems)));
        if (problems.Count > 0) return sb.AppendLine("result: FAILED").ToString();

        var browser = FindBrowser();
        if (browser is null)
            return sb.AppendLine("result: NO BROWSER - install Brave, Chrome, Edge or Chromium to run this test").ToString();
        sb.AppendLine($"browser: {browser.Name}" + (closeWindow ? $", window will be closed on purpose ({(visible ? "visible" : "headless")})" : ""));
        string fake = FakeToken();
        int guests = 0, injected = 0, closed = 0, profilesBefore = ProfileCount();
        string? profileDir = null, portText = null;
        // the close-window case gets a real budget, so "noticed at once" can
        // be told apart from "noticed when the time ran out"; the headless
        // standard case needs headroom for a slow site (2026-12-13: chat.z.ai
        // served its first readable load in 15-25s during a slow spell, which
        // false-failed the old 25s bound - users were never affected, their
        // real limit is 15 minutes)
        TimeSpan limit = closeWindow ? TimeSpan.FromSeconds(90)
            : visible ? TimeSpan.FromSeconds(6) : TimeSpan.FromSeconds(60);
        var watch = Stopwatch.StartNew();
        var r = await CaptureSignInAsync(
            s => sb.AppendLine("  " + s),
            CancellationToken.None,
            headless: !visible,
            limit,
            onGuestSeen: async ws =>
            {
                guests++;
                if (closeWindow)
                {
                    // stand in for the user closing the browser window
                    await CallAsync(ws, "Page.close", "{}", CancellationToken.None);
                    closed++;
                    return;
                }
                if (visible) return;
                await EvaluateAsync(ws, $"localStorage.token = {JsonSerializer.Serialize(fake)}; 'set'", CancellationToken.None);
                injected++;
            },
            trace: s =>
            {
                sb.AppendLine("  " + s);
                if (s.StartsWith("profile: ", StringComparison.Ordinal)) profileDir = s["profile: ".Length..];
                if (s.StartsWith("channel up on ", StringComparison.Ordinal)) portText = s["channel up on ".Length..];
            });
        sb.AppendLine(r.Token is null ? $"  captured: nothing ({r.Message}) after {watch.Elapsed.TotalSeconds:0.#}s"
            : $"  captured: {Classify(r.Token, out var who)} {who} after {watch.Elapsed.TotalSeconds:0.#}s");
        if (!r.WindowOpened) problems.Add("the browser never opened its channel");
        if (guests < 1) problems.Add("never read the real chat.z.ai page");
        if (closeWindow)
        {
            if (closed < 1) problems.Add("the window was never closed");
            if (r.Token is not null) problems.Add("a closed window still produced a sign-in");
            if (r.Message != ClosedMessage) problems.Add($"a closed window was reported as \"{r.Message}\" - it was not noticed");
            if (watch.Elapsed >= limit - TimeSpan.FromSeconds(5)) problems.Add("the closed window was only noticed when the time ran out");
        }
        else
        {
            if (!visible && r.Token != fake) problems.Add("did not detect the change from guest to signed in");
            if (!visible && injected < 1) problems.Add("the test value was never placed");
            if (visible && r.Token is not null) problems.Add("the visible run should not have captured anything");
        }
        if (portText is not null && await GetJsonAsync($"http://{portText}/json/version") is not null)
            problems.Add("the browser's channel is still open");
        if (profileDir is not null && Directory.Exists(profileDir)) problems.Add("the temporary profile was left behind");
        if (ProfileCount() != profilesBefore) problems.Add("a temporary profile was left behind");
        foreach (var p in problems) sb.AppendLine("  PROBLEM: " + p);
        sb.AppendLine(problems.Count == 0 ? "result: OK" : "result: FAILED");
        return sb.ToString();
    }
}
