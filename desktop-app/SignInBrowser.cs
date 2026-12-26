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
//   1. It starts a browser (Brave, Chrome, Edge or Chromium; Firefox since
//      2026-12-25) with a TEMPORARY profile at chat.z.ai - a normal, visible
//      browser window.
//   2. The user signs in there, with the account whose chats they want.
//   3. The app reads localStorage.token from that page through the browser's
//      built-in automation channel (the same channel the developer console
//      uses) and closes the window.
//
// Which browser (2026-12-25): the one the user picked in the sign-in dialog
// last time; else the one this computer opens web links with, when that is
// one of ours; else the first one installed in a fixed order. Before that it
// was always Brave whenever Brave was installed, whatever the user used.
// HOW each browser is talked to is not this file's business: see
// SignInChannel.cs, SignInChromium.cs and SignInFirefox.cs.
//
// What keeps this honest:
//   - Nothing is read from the user's everyday browser profile. The channel
//     only exists for the temporary instance the app itself started.
//   - Only pages on chat.z.ai are evaluated, and only that one expression.
//   - The user's password is typed into chat.z.ai's own page in a real
//     browser - never into this app.
//   - The temporary profile is deleted afterwards, so no second copy of the
//     session is left on disk; the sign-in lives in memory for the session.
//   - --enable-automation is never passed to a Chromium browser: this is not
//     a scripted browser. Firefox has no such switch; its remote agent
//     always runs the browser in automation mode (the page sees
//     navigator.webdriver = true) - see TECHNICAL_NOTES §20.

using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal static class SignInBrowser
{
    public sealed record Browser(string Name, string ExePath, string? AppBundle, Engine Engine);

    /// <summary>No usable sign-in / the site's own guest session / a real account.</summary>
    public enum TokenKind { None, Guest, Account }

    public sealed record Result(string? Token, string Message, bool WindowOpened);

    internal const string ChatZai = "https://chat.z.ai/";
    /// <summary>What the app says when the sign-in window is gone.</summary>
    internal const string ClosedMessage = "The browser window was closed before you signed in.";

    /// <summary>Browsers that can host the sign-in window, for messages.</summary>
    internal const string Supported = "Brave, Chrome, Edge, Chromium or Firefox";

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
    public static bool IsAvailable => SmokeAvailable ?? Installed().Count > 0;

    /// <summary>Every browser that can host the sign-in window and is
    /// installed here. Existence checks only. In the order they are looked
    /// for, which is not the order they are chosen in (see <see cref="Choose"/>).</summary>
    public static List<Browser> Installed()
    {
        var found = new List<Browser>();
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (OperatingSystem.IsMacOS())
        {
            foreach (var root in new[] { "/Applications", Path.Combine(home, "Applications") })
            {
                void Add(string name, string app, string exe, Engine engine = Engine.Chromium)
                {
                    var bundle = Path.Combine(root, app);
                    var path = Path.Combine(bundle, "Contents", "MacOS", exe);
                    if (File.Exists(path)) found.Add(new Browser(name, path, bundle, engine));
                }
                Add("Brave", "Brave Browser.app", "Brave Browser");
                Add("Chrome", "Google Chrome.app", "Google Chrome");
                Add("Edge", "Microsoft Edge.app", "Microsoft Edge");
                Add("Chromium", "Chromium.app", "Chromium");
                Add("Firefox", "Firefox.app", "firefox", Engine.Firefox);
            }
        }
        else if (OperatingSystem.IsWindows())
        {
            string pf = Environment.GetEnvironmentVariable("ProgramFiles") ?? "";
            string pf86 = Environment.GetEnvironmentVariable("ProgramFiles(x86)") ?? "";
            string la = Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "";
            void Add(string name, Engine engine, params string[] paths)
            {
                foreach (var p in paths)
                    if (p.Length > 0 && File.Exists(p)) { found.Add(new Browser(name, p, null, engine)); return; }
            }
            Add("Chrome", Engine.Chromium,
                Path.Combine(pf, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(pf86, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(la, "Google", "Chrome", "Application", "chrome.exe"));
            Add("Edge", Engine.Chromium,
                Path.Combine(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
                Path.Combine(pf, "Microsoft", "Edge", "Application", "msedge.exe"));
            Add("Brave", Engine.Chromium,
                Path.Combine(pf, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
                Path.Combine(pf86, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
                Path.Combine(la, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"));
            // Firefox installs per user by default: LOCALAPPDATA is the common one
            Add("Firefox", Engine.Firefox,
                Path.Combine(la, "Mozilla Firefox", "firefox.exe"),
                Path.Combine(pf, "Mozilla Firefox", "firefox.exe"),
                Path.Combine(pf86, "Mozilla Firefox", "firefox.exe"));
        }
        else
        {
            foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "")
                         .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
                foreach (var (name, exe, engine) in new[]
                         {
                             ("Brave", "brave-browser", Engine.Chromium), ("Brave", "brave", Engine.Chromium),
                             ("Chrome", "google-chrome", Engine.Chromium), ("Chrome", "google-chrome-stable", Engine.Chromium),
                             ("Edge", "microsoft-edge", Engine.Chromium), ("Edge", "microsoft-edge-stable", Engine.Chromium),
                             ("Chromium", "chromium", Engine.Chromium), ("Chromium", "chromium-browser", Engine.Chromium),
                             ("Firefox", "firefox", Engine.Firefox), ("Firefox", "firefox-esr", Engine.Firefox),
                         })
                {
                    var p = Path.Combine(dir, exe);
                    if (File.Exists(p) && !found.Any(f => f.Name == name)) found.Add(new Browser(name, p, null, engine));
                }
        }
        return found;
    }

    /// <summary>Fixed order, for when nothing else says: Brave, Chrome, Edge,
    /// Chromium - and Firefox last, the newcomer.</summary>
    internal static int Rank(string name) => name switch
    {
        "Brave" => 0, "Chrome" => 1, "Edge" => 2, "Chromium" => 3, "Firefox" => 4, _ => 5,
    };

    /// <summary>The browser for the sign-in window, as a pure choice over
    /// what is installed - so the self-test can check every rule with pretend
    /// browsers: the one the user picked last time, else the system's default
    /// browser when that is one of ours, else a fixed order.</summary>
    internal static Browser? Choose(IReadOnlyList<Browser> installed, string? picked, Browser? systemDefault)
    {
        if (installed.Count == 0) return null;
        if (picked is not null && installed.FirstOrDefault(b => string.Equals(b.Name, picked, StringComparison.OrdinalIgnoreCase)) is { } chosen)
            return chosen;
        if (systemDefault is not null && installed.Contains(systemDefault)) return systemDefault;
        return installed.OrderBy(b => Rank(b.Name)).ThenBy(b => b.Name, StringComparer.Ordinal).First();
    }

    /// <summary>The browser the sign-in window opens in: `wanted` when a name
    /// is given (the dialog's picker, the self-test), else the choice above.</summary>
    public static Browser? FindBrowser(string? wanted = null)
    {
        var installed = Installed();
        if (wanted is not null)
            return installed.FirstOrDefault(b => string.Equals(b.Name, wanted, StringComparison.OrdinalIgnoreCase));
        return Choose(installed, Remembered(), SystemDefault(installed).Ours);
    }

    /// <summary>The system's default browser - the one that opens web links.
    /// Which of ours it is (null when it is not one: Safari on a Mac, most
    /// often) and its plain name either way, so the paste-sign-in steps can
    /// be worded for it. One OS call - LaunchServices on macOS, the https
    /// file association on Windows, xdg-mime on Linux. Null when the system
    /// does not say.</summary>
    internal static (Browser? Ours, string? Name) SystemDefault(List<Browser> installed)
    {
        if (OperatingSystem.IsMacOS())
        {
            string? app = MacDefaultBrowserApp();
            if (app is null) return (null, null);
            var ours = installed.FirstOrDefault(b => b.AppBundle is not null && SamePath(app, b.AppBundle));
            // "Safari" rather than "Safari.app", whatever it is
            string name = Path.GetFileName(app.TrimEnd('/'));
            return (ours, name.EndsWith(".app", StringComparison.OrdinalIgnoreCase) ? name[..^4] : name);
        }
        if (OperatingSystem.IsWindows())
        {
            string? exe = WindowsDefaultBrowserExe();
            if (exe is null) return (null, null);
            var ours = installed.FirstOrDefault(b => SamePath(exe, b.ExePath));
            return (ours, ours?.Name);
        }
        string? id = LinuxDefaultBrowserId();
        if (id is null) return (null, null);
        var mine = installed.FirstOrDefault(b => IsDesktopIdFor(id, b.Name));
        return (mine, mine?.Name);
    }

    private static bool SamePath(string a, string b) =>
        string.Equals(a.TrimEnd('/', '\\'), b.TrimEnd('/', '\\'), StringComparison.OrdinalIgnoreCase);

    /// <summary>Does that desktop id (what xdg-mime answers: "firefox.desktop",
    /// "google-chrome.desktop", a snap's "firefox_firefox.desktop") name that
    /// browser? "chromium" is checked before "chrome" on purpose.</summary>
    internal static bool IsDesktopIdFor(string id, string browser) => browser switch
    {
        "Firefox" => id.Contains("firefox", StringComparison.OrdinalIgnoreCase),
        "Chromium" => id.Contains("chromium", StringComparison.OrdinalIgnoreCase),
        "Chrome" => id.Contains("chrome", StringComparison.OrdinalIgnoreCase),
        "Brave" => id.Contains("brave", StringComparison.OrdinalIgnoreCase),
        "Edge" => id.Contains("edge", StringComparison.OrdinalIgnoreCase),
        _ => false,
    };

    private const string CF = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    private const uint Utf8 = 0x08000100;   // kCFStringEncodingUTF8

    [DllImport(CF)] private static extern IntPtr CFStringCreateWithCString(IntPtr allocator, string value, uint encoding);
    [DllImport(CF)] private static extern IntPtr CFURLCreateWithString(IntPtr allocator, IntPtr url, IntPtr baseUrl);
    [DllImport("/System/Library/Frameworks/CoreServices.framework/CoreServices")]
    private static extern IntPtr LSCopyDefaultApplicationURLForURL(IntPtr url, uint roles, out IntPtr error);
    [DllImport(CF)] private static extern IntPtr CFURLCopyFileSystemPath(IntPtr url, nint style);
    [DllImport(CF)] private static extern nint CFStringGetLength(IntPtr s);
    [DllImport(CF)] private static extern byte CFStringGetCString(IntPtr s, IntPtr buffer, nint size, uint encoding);
    [DllImport(CF)] private static extern void CFRelease(IntPtr cf);

    /// <summary>The app LaunchServices opens web links with
    /// (/Applications/Safari.app), or null. Asked of the system itself, so
    /// it is right whatever the user set - and this app reads no file of
    /// anyone's to learn it.</summary>
    private static string? MacDefaultBrowserApp()
    {
        IntPtr str = IntPtr.Zero, url = IntPtr.Zero, err = IntPtr.Zero, app = IntPtr.Zero, path = IntPtr.Zero, buf = IntPtr.Zero;
        try
        {
            str = CFStringCreateWithCString(IntPtr.Zero, "https://", Utf8);
            url = CFURLCreateWithString(IntPtr.Zero, str, IntPtr.Zero);
            app = LSCopyDefaultApplicationURLForURL(url, 0xFFFFFFFF, out err);   // kLSRolesAll
            if (app == IntPtr.Zero) return null;
            path = CFURLCopyFileSystemPath(app, 0);   // kCFURLPOSIXPathStyle
            nint size = CFStringGetLength(path) * 4 + 1;   // UTF-8: at most four bytes a character
            buf = Marshal.AllocHGlobal(size);
            return CFStringGetCString(path, buf, size, Utf8) != 0 ? Marshal.PtrToStringUTF8(buf) : null;
        }
        catch { return null; }
        finally
        {
            if (buf != IntPtr.Zero) try { Marshal.FreeHGlobal(buf); } catch { }
            foreach (var cf in new[] { path, app, err, url, str })
                if (cf != IntPtr.Zero) try { CFRelease(cf); } catch { }
        }
    }

    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    private static extern int AssocQueryString(uint flags, uint kind, string assoc, string? extra, StringBuilder? output, ref uint size);

    /// <summary>The program that opens web links (the https association's
    /// executable), or null. By inspection only: no Windows machine was at
    /// hand for this release.</summary>
    private static string? WindowsDefaultBrowserExe()
    {
        try
        {
            uint size = 0;
            AssocQueryString(0, 2, "https", null, null, ref size);   // ASSOCF_NONE, ASSOCSTR_EXECUTABLE: how long?
            if (size == 0 || size > 1024) return null;
            var sb = new StringBuilder((int)size + 1);
            uint capacity = (uint)sb.Capacity;
            return AssocQueryString(0, 2, "https", null, sb, ref capacity) == 0 ? sb.ToString() : null;
        }
        catch { return null; }
    }

    /// <summary>What xdg says opens https ("firefox.desktop"), or null. By
    /// inspection only: no Linux machine was at hand for this release.</summary>
    private static string? LinuxDefaultBrowserId()
    {
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo("/usr/bin/xdg-mime")
            {
                ArgumentList = { "query", "default", "x-scheme-handler/https" },
                RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true,
            };
            using var p = System.Diagnostics.Process.Start(psi);
            if (p is null) return null;
            string id = p.StandardOutput.ReadToEnd().Trim();
            if (!p.WaitForExit(3000)) { try { p.Kill(); } catch { } }
            return id.Length == 0 ? null : id;
        }
        catch { return null; }
    }

    // ---- the browser the user picked ----------------------------------------

    private static string SettingsDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "ZaiChatRecovery");

    private static string ChoiceFile => Path.Combine(SettingsDir, "sign-in-browser.txt");

    /// <summary>The browser the user picked under "Use a different browser"
    /// in the sign-in dialog, if any. Only ever a name this app wrote.</summary>
    internal static string? Remembered()
    {
        try { return File.Exists(ChoiceFile) ? File.ReadAllText(ChoiceFile).Trim() : null; }
        catch { return null; }
    }

    /// <summary>Remember that pick for next time; null forgets it (back to
    /// following the system's default browser).</summary>
    internal static void Remember(string? name)
    {
        try
        {
            if (name is null) { File.Delete(ChoiceFile); return; }
            Directory.CreateDirectory(SettingsDir);
            File.WriteAllText(ChoiceFile, name);
        }
        catch { }
    }

    // ---- capture ------------------------------------------------------------

    /// <summary>Where the temporary profile lives: the temp folder - except
    /// for a snap Firefox (Ubuntu's default), whose confinement cannot see
    /// /tmp. Its profile has to sit under its own folder in the home
    /// directory. By inspection only for the snap case.</summary>
    internal static string ProfileRoot(Browser browser) =>
        browser.Engine == Engine.Firefox && OperatingSystem.IsLinux() && browser.ExePath.Contains("/snap/", StringComparison.Ordinal)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "snap", "firefox", "common")
            : Path.GetTempPath();

    /// <summary>Open the sign-in window and wait for the user to sign in.
    /// Returns the sign-in, or null with a plain reason (cancelled, window
    /// closed, nothing signed in yet). The browser is closed and the temporary
    /// profile deleted on every path, including cancellation and failure.
    /// <paramref name="onGuestSeen"/> is the self-test's hook to stand in for
    /// the user's login. <paramref name="browserName"/>: a named browser (the
    /// picker), else the app's choice.</summary>
    public static async Task<Result> CaptureSignInAsync(Action<string> progress, CancellationToken ct, bool headless = false,
        TimeSpan? limit = null, Func<ISignInChannel, SignInPage, Task>? onGuestSeen = null, Action<string>? trace = null,
        string? browserName = null)
    {
        var browser = FindBrowser(browserName)
            ?? throw new InvalidOperationException(browserName is null
                ? $"no supported browser was found ({Supported})."
                : $"{browserName} could not be found on this computer ({Supported} can open the sign-in window).");
        var profile = Path.Combine(ProfileRoot(browser), "zai-signin-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(profile);
        trace?.Invoke("profile: " + profile);
        ISignInChannel? channel = null;
        int evals = 0, unreadable = 0;   // self-test trail: reads of the page
        try
        {
            channel = browser.Engine == Engine.Firefox ? new FirefoxSignIn(browser) : new ChromiumSignIn(browser);
            await channel.StartAsync(profile, ChatZai, headless, trace, ct);
            var openedAt = DateTime.UtcNow;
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
                var targets = await channel.PagesAsync(ct);
                if (targets is null)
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
                var pages = targets;
                // what the browser has open, when it changes (the self-test's trail)
                string shape = string.Join(" | ", pages.Select(p =>
                {
                    string u = p.Url;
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
                foreach (var page in pages)
                {
                    if (!IsChatZaiPage(page.Url)) continue;
                    sawPage = true;
                    if (!fronted)
                    {
                        // once: put the sign-in page in front (a first-run
                        // welcome tab may have opened over it)
                        fronted = true;
                        trace?.Invoke("bringing the chat.z.ai page to the front: " + (await channel.FrontAsync(page, ct) ? "ok" : "no reply"));
                    }
                    var token = await channel.EvaluateAsync(page, "localStorage.token || ''", ct);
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
                            progress("Waiting for you to sign in…  (the window starts as a guest - sign in there to continue)");
                            if (onGuestSeen is not null) await onGuestSeen(channel, page);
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
                        try { await channel.OpenAsync(ChatZai, ct); } catch { }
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
            if (channel is not null)
            {
                try { await channel.CloseAsync(); } catch { }
                channel.Dispose();
            }
            bool removed = DeleteProfile(profile);
            trace?.Invoke(removed ? "profile removed" : "profile could NOT be removed");
        }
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
        new[] { Path.GetTempPath(), Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "snap", "firefox", "common") }
            .Where(Directory.Exists).Sum(root => Directory.GetDirectories(root, "zai-signin-*").Length);

    /// <summary>Offline half (runs first, on every machine): the boundaries
    /// that keep the sign-in window honest - which pages may be read, what
    /// counts as a sign-in, how the browser is chosen, and that the paste
    /// steps name the right keys for the browser someone actually has.</summary>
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

        // which browser, with pretend ones: Safari is the system's default
        // here without being one of ours (a Mac's usual state)
        var brave = new Browser("Brave", "/b", null, Engine.Chromium);
        var chrome = new Browser("Chrome", "/c", null, Engine.Chromium);
        var firefox = new Browser("Firefox", "/f", null, Engine.Firefox);
        var two = new List<Browser> { firefox, brave };
        if (Choose(two, null, null)?.Name != "Brave") problems.Add("with nothing to go on, the fixed order did not apply");
        if (Choose(two, "Firefox", brave)?.Name != "Firefox") problems.Add("a picked browser lost to the default");
        if (Choose(two, "Opera", firefox)?.Name != "Firefox") problems.Add("a pick that is no longer installed did not fall back");
        if (Choose(two, null, firefox)?.Name != "Firefox") problems.Add("the system's default browser was not followed");
        if (Choose(new List<Browser> { brave, chrome }, null, chrome)?.Name != "Chrome") problems.Add("Chrome lost to Brave although it is the default");
        if (Choose(new List<Browser> { firefox }, null, null)?.Name != "Firefox") problems.Add("a machine with only Firefox got no browser");
        if (Choose(new List<Browser>(), null, null) is not null) problems.Add("nothing installed still produced a browser");
        if (!IsDesktopIdFor("firefox_firefox.desktop", "Firefox") || IsDesktopIdFor("firefox_firefox.desktop", "Brave")
            || !IsDesktopIdFor("google-chrome.desktop", "Chrome") || IsDesktopIdFor("google-chrome.desktop", "Chromium")
            || !IsDesktopIdFor("chromium_chromium.desktop", "Chromium") || IsDesktopIdFor("org.gnome.Epiphany.desktop", "Firefox"))
            problems.Add("a Linux desktop id named the wrong browser");
        foreach (var (browser, mac, keys, wrong) in new (string?, bool, string[], string[])[]
                 {
                     ("Safari", true, new[] { "Show features for web developers", "Option-Command-C" }, new[] { "F12" }),
                     ("Firefox", true, new[] { "Option-Command-K" }, new[] { "F12", "Option-Command-I" }),
                     ("Firefox", false, new[] { "F12" }, new[] { "Option-Command" }),
                     (null, true, new[] { "Option-Command-I" }, new[] { "Safari" }),
                 })
        {
            string steps = PasteSignInDialog.Steps(browser, mac);
            if (keys.Any(k => !steps.Contains(k, StringComparison.Ordinal)) || wrong.Any(w => steps.Contains(w, StringComparison.Ordinal)))
                problems.Add($"paste steps for {(browser ?? "an unknown browser")} on {(mac ? "mac" : "windows")} do not fit it");
        }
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
    /// browser running - see the capture loop).
    /// `browserName`: one named browser (the self-test runs once per browser:
    /// `--signin-selftest --browser Firefox`); else the app's choice.
    /// For Firefox, "closed the window" is stood in for by the browser
    /// quitting: Firefox does nothing at all when asked through its channel
    /// to close its last tab.</summary>
    internal static async Task<string> SelfTestAsync(bool visible, bool closeWindow = false, string? browserName = null)
    {
        var sb = new StringBuilder();
        var problems = BoundaryProblems();
        sb.AppendLine("page, sign-in and browser-choice checks: " + (problems.Count == 0 ? "OK" : string.Join("; ", problems)));
        if (problems.Count > 0) return sb.AppendLine("result: FAILED").ToString();

        var browser = FindBrowser(browserName);
        if (browser is null)
            return sb.AppendLine(browserName is null
                ? $"result: NO BROWSER - install one of these to run this test: {Supported}"
                : $"result: NO BROWSER - {browserName} is not installed on this computer").ToString();
        sb.AppendLine($"browser: {browser.Name} ({browser.Engine})"
            + (closeWindow ? $", window will be closed on purpose ({(visible ? "visible" : "headless")})" : ""));
        // what the system says opens web links - the first rule of the choice
        // above, and on a Mac usually Safari: not one of ours
        var dflt = SystemDefault(Installed());
        sb.AppendLine($"default browser: {dflt.Name ?? "not named by the system"}"
            + (dflt.Ours is null ? " (cannot host the sign-in window)" : " (one of ours)"));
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
            onGuestSeen: async (channel, page) =>
            {
                guests++;
                if (closeWindow)
                {
                    // stand in for the user closing the browser window
                    if (channel is FirefoxSignIn fx) await fx.QuitAsync();
                    else await channel.ClosePageAsync(page, CancellationToken.None);
                    closed++;
                    return;
                }
                if (visible) return;
                await channel.EvaluateAsync(page, $"localStorage.token = {JsonSerializer.Serialize(fake)}; 'set'", CancellationToken.None);
                injected++;
            },
            trace: s =>
            {
                sb.AppendLine("  " + s);
                if (s.StartsWith("profile: ", StringComparison.Ordinal)) profileDir = s["profile: ".Length..];
                if (s.StartsWith("channel up on ", StringComparison.Ordinal)) portText = s["channel up on ".Length..];
            },
            browserName: browser.Name);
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
        if (portText is not null && int.TryParse(portText[(portText.LastIndexOf(':') + 1)..], out var port)
            && await ChannelSocket.IsListeningAsync(port))
            problems.Add("the browser's channel is still open");
        if (profileDir is not null && Directory.Exists(profileDir)) problems.Add("the temporary profile was left behind");
        if (ProfileCount() != profilesBefore) problems.Add("a temporary profile was left behind");
        // nothing of the browser may outlive the test - Firefox included,
        // which the app ends when browser.close does not do it
        if (browser.Engine == Engine.Firefox && profileDir is not null
            && SignInLaunch.ProcessesCarrying(SignInLaunch.KeyOf(profileDir)).Count > 0)
            problems.Add("the browser process was left behind");
        if (problems.Count > 0 && browser.Engine == Engine.Firefox)
            sb.AppendLine("  last replies from Firefox: " + FirefoxSignIn.RecentReplies);
        foreach (var p in problems) sb.AppendLine("  PROBLEM: " + p);
        sb.AppendLine(problems.Count == 0 ? "result: OK" : "result: FAILED");
        return sb.ToString();
    }
}
