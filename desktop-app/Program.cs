// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Z.ai Chat Recovery — desktop app (Windows / macOS / Linux, Avalonia).
// Flow for non-technical users: Check my chats (diagnosis) -> Save all my chats.
// Run with --selftest for a headless verification (%TEMP% or $TMPDIR/zai-selftest.txt).

using System.Text;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Documents;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using Avalonia.Styling;
using Avalonia.Themes.Fluent;

namespace ZaiChatRecovery.Desktop;

internal static class Program
{
    internal static string? ReaderPath;

    static Program()
    {
        // never fail silently: WinExe crashes leave no console behind
        AppDomain.CurrentDomain.UnhandledException += (_, e) => WriteCrash(e.ExceptionObject);
        TaskScheduler.UnobservedTaskException += (_, e) => { WriteCrash(e.Exception); e.SetObserved(); };
    }

    internal static bool UiSmokeMode;

    /// <summary>UI smoke variant that opens the real sign-in dialog (and with
    /// it a real browser window for a few seconds).</summary>
    internal static bool SignInDialogSmoke;

    /// <summary>Launched by the monthly schedule: show the backup nudge and
    /// wait. No request leaves this machine until the user presses a button.</summary>
    internal static bool BackupReminder;

    /// <summary>UI regression run: render every tab in several orders -
    /// users start everywhere, and the crash class this catches ("control
    /// already has a visual parent" on tab revisit) only shows on the second
    /// visit. Result lands in %TEMP%/zai-uismoke.txt.</summary>
    private static int UiSmoke(bool signInDialog = false)
    {
        UiSmokeMode = true;
        SignInDialogSmoke = signInDialog;
        try
        {
            BuildAvaloniaApp().StartWithClassicDesktopLifetime(Array.Empty<string>());
            return 0;
        }
        catch (Exception ex)
        {
            try { File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-uismoke.txt"), "EXCEPTION " + ex); } catch { }
            return 4;
        }
    }

    internal static void WriteCrash(object? ex) =>
        File.AppendAllText(Path.Combine(Path.GetTempPath(), "zai-recovery-crash.log"),
            $"[{DateTime.Now:O}] {ex}{Environment.NewLine}");

    /// <summary>The value after a flag that takes one (`--browser Firefox`),
    /// or null when the flag is absent or has no value.</summary>
    private static string? ArgAfter(string[] args, string flag)
    {
        for (int i = 0; i < args.Length - 1; i++)
            if (args[i].Equals(flag, StringComparison.OrdinalIgnoreCase) && !args[i + 1].StartsWith("--", StringComparison.Ordinal))
                return args[i + 1];
        return null;
    }

    [STAThread]
    public static int Main(string[] args)
    {
        if (args.Contains("--selftest", StringComparer.OrdinalIgnoreCase))
            return SelfTest.Run();
        if (args.Contains("--brief-selftest", StringComparer.OrdinalIgnoreCase))
            return BriefSelfTest.Run();   // offline: brief builder only, no token scan, no network
        if (args.Contains("--save-selftest", StringComparer.OrdinalIgnoreCase))
            return SaveSelfTest.Run();    // offline: the save path against the API's real shapes
        if (args.Contains("--check", StringComparer.OrdinalIgnoreCase))
            return CheckHeadless();       // a lone flag: the loop below only handles flags that take a value
        if (args.Contains("--save", StringComparer.OrdinalIgnoreCase))
            return SaveHeadless(
                dryRun: args.Contains("--dry-run", StringComparer.OrdinalIgnoreCase),
                noWindow: args.Contains("--no-window", StringComparer.OrdinalIgnoreCase));
        if (args.Contains("--ui-smoke", StringComparer.OrdinalIgnoreCase))
            return UiSmoke();
        if (args.Contains("--signin-selftest", StringComparer.OrdinalIgnoreCase))
            // starts a real browser (headless unless --visible) on a temporary
            // profile: the sign-in window's machinery, end to end minus the
            // login. --close-window stands in for the user closing the window.
            return SignInSelfTest.Run(visible: args.Contains("--visible", StringComparer.OrdinalIgnoreCase),
                closeWindow: args.Contains("--close-window", StringComparer.OrdinalIgnoreCase),
                browserName: ArgAfter(args, "--browser"));   // --browser <name>: test that one, not the pick
        if (args.Contains("--signin-dialog-smoke", StringComparer.OrdinalIgnoreCase))
            return UiSmoke(signInDialog: true);
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (args[i].Equals("--open-reader", StringComparison.OrdinalIgnoreCase))
                ReaderPath = args[i + 1];
            if (args[i].Equals("--fetch-attachments", StringComparison.OrdinalIgnoreCase))
                return FetchAttachmentsHeadless(args[i + 1]);
            if (args[i].Equals("--restore", StringComparison.OrdinalIgnoreCase))
                return RestoreHeadless(args[i + 1]);
            if (args[i].Equals("--verify", StringComparison.OrdinalIgnoreCase))
                return VerifyHeadless(args[i + 1]);
            if (args[i].Equals("--save-check", StringComparison.OrdinalIgnoreCase))
                return SaveSelfTest.Check(args[i + 1]);   // the real save path on ONE chat; counts only
            if (args[i].Equals("--manifest", StringComparison.OrdinalIgnoreCase))
            {
                Snapshots.WriteManifest(args[i + 1]);
                Console.Out.Write("manifest written");
                return 0;
            }
            if (args[i].Equals("--reopen-page", StringComparison.OrdinalIgnoreCase))
                return ReopenPageHeadless(args[i + 1]);
            if (args[i].Equals("--dedup", StringComparison.OrdinalIgnoreCase) && i + 2 < args.Length)
            {
                var (linked, saved) = Snapshots.Deduplicate(args[i + 1], args[i + 2]);
                Console.Out.Write($"linked {linked} files, {saved} bytes shared");
                return 0;
            }
        }
        // Monthly reminder (scheduled): open the window with a nudge. The old
        // --auto-backup flag did a headless backup here - schedules registered
        // before this change are honored with the same gentle behavior.
        if (args.Contains("--backup-reminder", StringComparer.OrdinalIgnoreCase)
            || args.Contains("--auto-backup", StringComparer.OrdinalIgnoreCase))
            BackupReminder = true;
        return BuildAvaloniaApp().StartWithClassicDesktopLifetime(args);
    }

    private static int VerifyHeadless(string root)
    {
        var r = Snapshots.VerifyAll(root);
        var report = Snapshots.PlainReport(r);
        WriteResult("zai-verify.txt", new StringBuilder(report + Environment.NewLine + string.Join(Environment.NewLine, r.Problems)));
        return r.FilesBad == 0 ? 0 : 4;
    }

    /// <summary>Build the reopen page for any backup folder (uniting every
    /// chat id across its sibling snapshots) without touching the snapshots:
    /// written to a temp file whose path is left in zai-reopenpage.txt.</summary>
    private static int ReopenPageHeadless(string folder)
    {
        try
        {
            var entries = ReopenPage.UnionFor(folder);
            var path = ReopenPage.WriteToTemp(Recovery.AccountEmail, entries);
            WriteResult("zai-reopenpage.txt", new StringBuilder(path + Environment.NewLine + $"{entries.Count} chats"));
            try { Console.Out.Write(path); } catch { /* WinExe may have no console */ }
            return 0;
        }
        catch (Exception ex)
        {
            WriteResult("zai-reopenpage.txt", new StringBuilder("EXCEPTION " + ex.Message));
            return 3;
        }
    }

    /// <summary>Headless run of the Recover tab's check - the exact code the
    /// button runs, with its outcome written to %TEMP%/zai-check.txt. It exists
    /// because a terminal is often EXEMPT from the OS's browser-data protection
    /// while a Finder-launched app is not: a bug report from the window needs
    /// this run the same way (launch the .app with --check), or the terminal
    /// "confirms" a fix that the user cannot see.</summary>
    private static int CheckHeadless()
    {
        var sb = new StringBuilder();
        try
        {
            var status = Recovery.QueryWebsiteNowAsync(s => sb.AppendLine(s)).GetAwaiter().GetResult();
            sb.AppendLine($"outcome: {Recovery.Outcome}");
            sb.AppendLine($"blocked browsers: {(Recovery.BlockedBrowsers.Count == 0 ? "none" : string.Join(", ", Recovery.BlockedBrowsers))}");
            sb.AppendLine($"terminal line: {Recovery.TerminalCommand()}");
            sb.AppendLine(status is null
                ? $"result: no sign-in - {Why(Recovery.Outcome)}"
                : $"result: OK, account={status.Email}, chats={status.ChatIds.Count}");
            if (status is null && RunningInTerminal()) sb.AppendLine(TerminalBlockedAdvice());
            WriteResult("zai-check.txt", sb);
            return status is null ? 2 : 0;
        }
        catch (Exception ex)
        {
            WriteResult("zai-check.txt", new StringBuilder("EXCEPTION " + ex.Message));
            return 3;
        }
    }

    /// <summary>Headless twin of "Save all my chats", meant for Terminal: the
    /// line the blocked screen hands out (`--save`). Since the sign-in window
    /// exists, this route no longer needs any permission: when the OS keeps
    /// the browsers' saved sign-ins from this run, a browser window opens
    /// right here and the save finishes itself after one sign-in (2026-12-13:
    /// the old message told users to allow the WRONG app for this context -
    /// a Terminal run is attributed to the terminal, not to this app - and
    /// pointed at the app's Sign in button, whose sign-in stays in that
    /// process and never reaches this one). `--dry-run` does everything but
    /// write; `--no-window` suppresses the fallback (tests, scripting).
    /// Discovery lines stream as they happen, not at the end.</summary>
    private static int SaveHeadless(bool dryRun, bool noWindow = false)
    {
        var sb = new StringBuilder();
        try
        {
            var status = Recovery.QueryWebsiteNowAsync(StreamLine(sb)).GetAwaiter().GetResult();
            if (status is null && WindowWorthOpening(Recovery.Outcome))
            {
                if (noWindow)
                {
                    var skip = "(sign-in window suppressed by --no-window)";
                    sb.AppendLine(skip); TryWrite(new StringBuilder(skip + Environment.NewLine));
                }
                else
                {
                    status = SignInFromTerminal(sb);
                }
            }
            if (status is null)
            {
                sb.AppendLine($"NOT SAVED - {Why(Recovery.Outcome)}");
                if (RunningInTerminal()) sb.AppendLine(TerminalBlockedAdvice());
                WriteResult("zai-save.txt", sb); TryWrite(sb); return 2;
            }
            if (status.ChatIds.Count == 0)
            {
                sb.AppendLine($"NOT SAVED - {status.Email} has no chats. Your chats may be under a different login.");
                WriteResult("zai-save.txt", sb); TryWrite(sb); return 2;
            }
            var prev = Snapshots.Latest();
            var outDir = Snapshots.NextSnapshotDir();
            if (dryRun)
            {
                sb.AppendLine($"DRY RUN - would save {status.ChatIds.Count} chats as {status.Email} to {outDir} (nothing was written)");
                WriteResult("zai-save.txt", sb); TryWrite(sb); return 0;
            }
            Directory.CreateDirectory(outDir);
            TryWrite(new StringBuilder($"Saving {status.ChatIds.Count} chats as {status.Email} to {outDir}\n"));
            // exactly what the window's Save button does
            var summary = Recovery.RecoverAllAsync(outDir, 0,
                s => sb.AppendLine(s),
                (i, total, title) =>
                {
                    TryWrite(new StringBuilder($"  saved {i} of {total}\n"));
                    return Task.CompletedTask;
                }).GetAwaiter().GetResult();
            Snapshots.Deduplicate(outDir, prev);
            Snapshots.WriteManifest(outDir);
            sb.Insert(0, $"SAVED: {summary.Done} chats ({summary.Failed} failed) as {status.Email}\n  folder: {outDir}\n");
            WriteResult("zai-save.txt", sb); TryWrite(sb);
            return summary.Done > 0 ? 0 : 4;
        }
        catch (Exception ex)
        {
            sb.Insert(0, $"NOT SAVED - {ex.Message}\n");
            WriteResult("zai-save.txt", sb); TryWrite(sb); return 3;
        }
    }

    private static void TryWrite(StringBuilder sb)
    {
        try { Console.Out.Write(sb.ToString()); Console.Out.Flush(); } catch { }
    }

    /// <summary>Log lines reach the terminal as they happen - the old build
    /// buffered them into the end-of-run dump, so "trying: …" arrived after
    /// "SAVED:" (seen in a real run on 2026-12-13).</summary>
    private static Action<string> StreamLine(StringBuilder sb) => s =>
    {
        sb.AppendLine(s);
        TryWrite(new StringBuilder(s + Environment.NewLine));
    };

    /// <summary>Is this run typed into a terminal? (TERM_PROGRAM is set by the
    /// common ones; SSH covers the rest that matter.) Drives whether the
    /// failure message names the app that actually owns the permission.</summary>
    private static bool RunningInTerminal() =>
        Environment.GetEnvironmentVariable("TERM_PROGRAM") is { Length: > 0 }
        || Environment.GetEnvironmentVariable("SSH_TTY") is { Length: > 0 };

    private static string TerminalName() => Environment.GetEnvironmentVariable("TERM_PROGRAM") switch
    {
        "Apple_Terminal" => "Terminal",
        "iTerm.app" => "iTerm2",
        "vscode" => "Visual Studio Code",
        "WarpTerminal" => "Warp",
        "ghostty" => "Ghostty",
        null or "" => "your terminal app",
        var t => t,
    };

    /// <summary>The permission an app gets is NOT the permission a Terminal
    /// run of this same binary has: macOS attributes a terminal-launched
    /// process to the terminal. Name it, and hand over the pane one-liner,
    /// so "allow it in Settings" can finally mean the right switch.</summary>
    private static string TerminalBlockedAdvice()
    {
        string t = TerminalName();
        return "This line runs under " + t + "'s permission, not this app's. To allow instead of signing in: "
             + "switch on " + t + " under System Settings > Privacy & Security > Full Disk Access, then run the line again. "
             + "(Granting ZaiChatRecovery itself only helps the app's own window - it does nothing for this line.) "
             + "Open the pane with:\n"
             + "  open \"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles\"";
    }

    /// <summary>Outcomes where a fresh sign-in actually solves the problem.
    /// Rate-limited and unreachable are different failures - a window would
    /// only sit there; try again instead.</summary>
    private static bool WindowWorthOpening(Recovery.CheckOutcome o) => o is
        Recovery.CheckOutcome.AccessBlocked or Recovery.CheckOutcome.NoWorkingSignIn or Recovery.CheckOutcome.NothingFound;

    /// <summary>The Terminal route finishing its own job: open the sign-in
    /// window right here, make its sign-in the one in use, and hand a status
    /// back to the save. Null with the honest reason when nothing was signed
    /// in - the caller then prints NOT SAVED plus, in a terminal, the advice
    /// naming the right app to allow.</summary>
    private static Recovery.WebsiteStatus? SignInFromTerminal(StringBuilder sb)
    {
        var open = "The OS would not let this run read the browsers' saved sign-in. Opening a browser window - sign in to chat.z.ai there once; the save continues by itself.";
        sb.AppendLine(open); TryWrite(new StringBuilder(open + Environment.NewLine));
        try
        {
            var r = SignInBrowser.CaptureSignInAsync(StreamLine(sb), CancellationToken.None).GetAwaiter().GetResult();
            if (r.Token is null)
            {
                sb.AppendLine("  " + r.Message);
                TryWrite(new StringBuilder("  " + r.Message + Environment.NewLine));
                return null;
            }
            return Recovery.UsePastedSignInAsync(r.Token, StreamLine(sb)).GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            var msg = "  could not open the sign-in window: " + ex.Message;
            sb.AppendLine(msg); TryWrite(new StringBuilder(msg + Environment.NewLine));
            return null;
        }
    }

    /// <summary>A failed check in one plain sentence, for the headless modes.</summary>
    private static string Why(Recovery.CheckOutcome o) => o switch
    {
        Recovery.CheckOutcome.AccessBlocked => $"the OS would not let it read {string.Join(", ", Recovery.BlockedBrowsers)}'s saved sign-in"
            + (OperatingSystem.IsMacOS() ? " - in the app, press Sign in (signs in through a browser window it opens; no permission needed), or allow it under System Settings > Privacy & Security > Files & Folders (or Full Disk Access) and try again" : ""),
        Recovery.CheckOutcome.RateLimited => "chat.z.ai is limiting check-ins - wait a minute",
        Recovery.CheckOutcome.Unreachable => "no answer from chat.z.ai - check the internet connection",
        Recovery.CheckOutcome.NoWorkingSignIn => $"the saved sign-ins for {string.Join(", ", Recovery.LastFoundEmails.Take(3))} no longer work - in the app press Sign in, or log in to chat.z.ai in the browser first",
        Recovery.CheckOutcome.PastedSignInRejected => "that sign-in was not accepted",
        _ => "no saved chat.z.ai sign-in found - in the app press Sign in, or log in to chat.z.ai in the browser first",
    };

    private static void WriteResult(string file, StringBuilder sb)
    {
        try { File.WriteAllText(Path.Combine(Path.GetTempPath(), file), sb.ToString()); } catch { }
    }

    private static string? FindWorkingToken()
    {
        int tried = 0;
        foreach (var c in Recovery.FindTokenCandidates())
        {
            if (c.Email.StartsWith("guest-", StringComparison.Ordinal)) continue;
            if (++tried > 8) break;   // each try sends a token to chat.z.ai; cap like the CLI
            if (Recovery.TryUseTokenAsync(c.Token).GetAwaiter().GetResult())
                return c.Token;
        }
        return null;
    }

    private static int RestoreHeadless(string jsonPath)
    {
        var sb = new StringBuilder();
        try
        {
            if (FindWorkingToken() is null)
            {
                sb.AppendLine("result: NO VALID TOKEN");
                File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-restore.txt"), sb.ToString());
                return 2;
            }
            var (newId, n) = Recovery.RestoreToAccountAsync(jsonPath).GetAwaiter().GetResult();
            sb.AppendLine($"result: OK, restored as chat {newId} ({n} messages)");
            File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-restore.txt"), sb.ToString());
            return 0;
        }
        catch (Exception ex)
        {
            sb.AppendLine("result: EXCEPTION " + ex.Message);
            File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-restore.txt"), sb.ToString());
            return 3;
        }
    }

    private static int FetchAttachmentsHeadless(string jsonPath)
    {
        var sb = new StringBuilder();
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(File.ReadAllText(jsonPath));
            var r = doc.RootElement;
            string id = r.TryGetProperty("id", out var idEl) && idEl.ValueKind == System.Text.Json.JsonValueKind.String
                ? idEl.GetString()! : Path.GetFileNameWithoutExtension(jsonPath);
            string title = r.TryGetProperty("title", out var tEl) && tEl.ValueKind == System.Text.Json.JsonValueKind.String
                ? tEl.GetString() ?? id : id;
            string dir = Path.GetDirectoryName(Path.GetFullPath(jsonPath)) ?? ".";
            sb.AppendLine($"chat: {title} ({id})");
            string? tok = null;
            int tried = 0;
            foreach (var c in Recovery.FindTokenCandidates())
            {
                if (c.Email.StartsWith("guest-", StringComparison.Ordinal)) continue;
                if (++tried > 8) break;   // each try sends a token to chat.z.ai; cap like the CLI
                if (Recovery.TryUseTokenAsync(c.Token).GetAwaiter().GetResult()) { tok = c.Token; break; }
            }
            if (tok is null)
            {
                sb.AppendLine("result: NO VALID TOKEN");
                File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-fetch.txt"), sb.ToString());
                return 2;
            }
            var (n, att, _) = Recovery.RefetchChatAsync(id, title, dir).GetAwaiter().GetResult();
            sb.AppendLine($"result: OK, {n} messages, {att} attachments saved");
            File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-fetch.txt"), sb.ToString());
            return 0;
        }
        catch (Exception ex)
        {
            sb.AppendLine("result: EXCEPTION " + ex.Message);
            File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-fetch.txt"), sb.ToString());
            return 3;
        }
    }

    public static AppBuilder BuildAvaloniaApp()
    {
        var b = AppBuilder.Configure<App>().UsePlatformDetect().LogToTrace();
        // Windows: pin Segoe UI (ships with every 10/11). macOS/Linux keep the
        // native system default (SF Pro / the distro's UI font) - overriding
        // there risks missing-family tofu for no visual gain.
        if (OperatingSystem.IsWindows())
            b = b.With(new Avalonia.Media.FontManagerOptions { DefaultFamilyName = "Segoe UI" });
        return b;
    }
}

internal sealed class App : Application
{
    public App()
    {
        // Shields Up look and feel, light: gray canvas, white cards, blue accent
        Styles.Add(new FluentTheme());
        RequestedThemeVariant = ThemeVariant.Light;
        Resources["SystemAccentColor"] = Color.Parse("#007AFF");
        Resources["SystemAccentColorLight1"] = Color.Parse("#4098FF");
        Resources["SystemAccentColorLight2"] = Color.Parse("#66AAFF");
        Resources["SystemAccentColorDark1"] = Color.Parse("#0062CC");
    }

    public override void Initialize() { }

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is Avalonia.Controls.ApplicationLifetimes.IClassicDesktopStyleApplicationLifetime desktop)
        {
            try
            {
                desktop.MainWindow = Program.ReaderPath is { Length: > 0 } p && Directory.Exists(p)
                    ? new ReaderWindow(p)
                    : new MainWindow();
                if (Program.UiSmokeMode && desktop.MainWindow is MainWindow mw)
                    mw.Loaded += (_, _) => _ = mw.RunUiSmokeAsync();
            }
            catch (Exception ex) { Program.WriteCrash(ex); throw; }
        }
        base.OnFrameworkInitializationCompleted();
    }
}

internal sealed class MainWindow : Window
{
    // ---- the screen IS the state: one hero card, one reassurance, one action
    private readonly TextBlock _heroTitle = new() { FontSize = Ui.H1, FontWeight = FontWeight.Bold, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Text) };
    private readonly TextBlock _heroBody = new() { FontSize = Ui.BodyL, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Muted) };
    private readonly Button _primaryBtn = new() { Content = "Recover my chats" };
    private readonly Button _openBtn = new() { Content = "Open the folder" };
    private readonly Button _verifyBtn = new() { Content = "Check my backups" };
    private readonly Button _scaleBtn = new() { Content = "Text size: Normal" };
    private readonly CheckBox _autoBox = new() { Content = "Remind me on the first of each month", FontSize = Ui.Meta };
    private readonly ProgressBar _bar = new() { Height = 10, Minimum = 0, Maximum = 100, Value = 0, IsVisible = false };
    private readonly TextBlock _progressWords = new() { FontSize = Ui.Body, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Muted), IsVisible = false };
    private readonly TextBlock _folderLabel = new() { Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap, FontSize = Ui.Small };
    private readonly TextBlock _lastChecked = new() { Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap, FontSize = Ui.Small };
    private readonly TextBox _log = new() { IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, FontSize = Ui.Small, Height = 220 };
    private string? _backupDir;
    private string _outDir = "";
    private bool _busy;
    private Func<Task>? _primaryAction;
    // only some states need a second action / a quiet way out (see SetHero)
    private Func<Task>? _secondaryAction;
    private Func<Task>? _quietAction;
    private readonly Button _heroSecondBtn = new() { IsVisible = false };
    private readonly Button _heroQuietBtn = new() { IsVisible = false };
    private Func<Task>? _quiet2Action;
    private readonly Button _heroQuiet2Btn = new() { IsVisible = false };

    // The sign-in window needs a browser that can host it (SignInBrowser.
    // IsAvailable; nothing is started until Sign in is pressed).
    private static readonly bool BrowserInstalled = SignInBrowser.FindBrowser() is not null;   // the smoke's report
    private bool CanSignIn => SignInBrowser.IsAvailable;

    // did this launch follow an update? A small file in the app's own settings
    // folder remembers the previous version, so the blocked screen can name
    // the re-grant trap (each ad-hoc build needs its permission again, §14)
    // instead of leaving the user to rediscover it with every release
    private bool _updatedSinceLastRun;

    // Four tabs (2026-13 calm pass): Photos & files became the reader's repair
    // strip; Dos and don'ts became the rail's ? Help dialog.
    private enum Tab { Recover, Read, Backups, Settings }
    private ReaderView? _reader;
    private string? _readerDir;
    private readonly TextBlock _verifyOut = new() { FontSize = Ui.Body, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Text) };
    private bool _verifyRan;
    private Tab _tab = Tab.Recover;

    public MainWindow()
    {
        Title = "Z.ai Chat Recovery";
        Width = 900; Height = 780;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        MinWidth = 780; MinHeight = 640;

        _outDir = Snapshots.NextSnapshotDir();
        _folderLabel.Text = "Backups go to: " + Snapshots.Root + "  (a new dated folder each time — older ones are never touched)";

        _openBtn.IsEnabled = false;

        _primaryBtn.Click += async (_, _) => { if (_primaryAction is { } a && !_busy) await a(); };
        _heroSecondBtn.Click += async (_, _) => { if (_secondaryAction is { } a && !_busy) await a(); };
        _heroQuietBtn.Click += async (_, _) => { if (_quietAction is { } a && !_busy) await a(); };
        _heroQuiet2Btn.Click += async (_, _) => { if (_quiet2Action is { } a && !_busy) await a(); };
        _openBtn.Click += (_, _) => OpenFolder();
        _verifyBtn.Click += async (_, _) => await VerifyBackupsAsync();
        _scaleBtn.Click += (_, _) => { Ui.CycleScale(); Render(); };
        _autoBox.IsChecked = Scheduler.IsScheduled();
        _autoBox.IsCheckedChanged += (_, _) =>
        {
            var want = _autoBox.IsChecked == true;
            if (Scheduler.SetScheduled(want))
                Log(want ? "Monthly reminder scheduled (first of each month, 9 PM). The app opens with a nudge - nothing is sent to the website until you press a button."
                         : "Monthly reminder turned off.");
            else
            {
                _autoBox.IsChecked = !want;
                Log("Could not change the schedule on this system - the app can still remind you whenever you open it.");
            }
        };
        DetectExistingBackup();
        LoadLastChecked();
        CheckUpdatedSinceLastRun();
        SetWelcome();
        Render();
    }

    private void SetWelcome()
    {
        // One flow, one button: first run checks and saves; with a backup on
        // disk the same button becomes an on-demand "what's new up there?".
        // Verdict-first copy: the title IS the state; one line of detail.
        string title = Program.BackupReminder ? "Time for your monthly backup" : "Recover your chats";
        var body = "Checks your saved chat.z.ai sign-in and saves every chat here.";
        if (Program.BackupReminder)
            body = "A good moment to save your newest chats. " + body;
        if (_backupDir is not null)
            body = $"Backup \"{Path.GetFileName(_backupDir)}\" found. " + body;
        SetHero(title, body, Ui.Text,
            _backupDir is not null ? "Check the website now" : "Recover my chats", CheckAsync);
    }

    /// <summary>Set the hero card: the reassurance, the explanation, and the
    /// single next action - plus, only where a state genuinely needs it, one
    /// secondary action and one quiet link. Technical detail lives in the
    /// Settings tab.</summary>
    private void SetHero(string title, string body, Color titleColor, string primaryText, Func<Task>? primary,
        (string text, Func<Task> action)? secondary = null, (string text, Func<Task> action)? quiet = null,
        (string text, Func<Task> action)? quiet2 = null)
    {
        _heroTitle.Text = title;
        _heroTitle.Foreground = Ui.Brush(titleColor);
        _heroBody.Text = body;
        _heroBody.IsVisible = body.Length > 0;
        _primaryBtn.Content = primaryText;
        _primaryBtn.IsEnabled = primary is not null;
        _primaryAction = primary;
        _heroSecondBtn.Content = secondary?.text ?? "";
        _heroSecondBtn.IsVisible = secondary is not null;
        _secondaryAction = secondary?.action;
        _heroQuietBtn.Content = quiet?.text ?? "";
        _heroQuietBtn.IsVisible = quiet is not null;
        _quietAction = quiet?.action;
        _heroQuiet2Btn.Content = quiet2?.text ?? "";
        _heroQuiet2Btn.IsVisible = quiet2 is not null;
        _quiet2Action = quiet2?.action;
    }

    /// <summary>Compose the whole window: a left tab rail and the selected
    /// tab's page. Re-run on text-size changes - controls persist, so enabled
    /// states, text and scroll positions survive a rebuild.</summary>
    private void Render()
    {
        // Re-parenting a control that still sits in the outgoing (discarded)
        // tree throws "already has a visual parent" - Avalonia only detaches
        // the top of the old tree, so detach our persistent controls first.
        // Without this, any tab revisit crashed the app (found the hard way).
        foreach (var c in new Control[] { _heroTitle, _heroBody, _bar, _progressWords,
                                          _primaryBtn, _heroSecondBtn, _heroQuietBtn, _heroQuiet2Btn,
                                          _openBtn, _verifyBtn, _scaleBtn, _autoBox,
                                          _folderLabel, _log, _verifyOut, _lastChecked })
            DetachHosted(c);
        if (_reader is { } r) DetachHosted(r);

        _scaleBtn.Content = "Text size: " + Ui.ScaleName;
        Ui.StylePrimary(_primaryBtn);
        foreach (var b in new[] { _heroSecondBtn, _openBtn, _verifyBtn, _scaleBtn }) Ui.StyleSecondary(b);
        Ui.StyleQuiet(_heroQuietBtn);
        Ui.StyleQuiet(_heroQuiet2Btn);

        var side = new StackPanel { Spacing = 4 };
        var brand = Ui.SmallCaps("Z.AI CHAT RECOVERY");
        brand.Margin = new(10, 2, 8, 14);
        side.Children.Add(brand);
        side.Children.Add(TabButton("Recover", Tab.Recover));
        side.Children.Add(TabButton("My chats", Tab.Read));
        side.Children.Add(TabButton("Backups", Tab.Backups));
        side.Children.Add(TabButton("Settings", Tab.Settings));
        // reassurance lives one click away, not on the rail
        var help = new Button
        {
            Content = "?  Dos and don'ts",
            FontSize = Ui.Meta, MinHeight = Ui.BtnHCompact,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            Padding = new(14, 8), CornerRadius = new CornerRadius(10),
            BorderThickness = new(0), Background = Brushes.Transparent,
            Foreground = Ui.Brush(Ui.Muted),
        };
        ToolTip.SetTip(help, "Calm advice for the day the list looks empty again");
        help.Click += (_, _) => _ = ShowTipsAsync();
        side.Children.Add(new Spacer { Margin = new(0, 8, 0, 4) });
        side.Children.Add(help);

        var sideCard = Ui.Card();
        sideCard.Padding = new(10);
        sideCard.Margin = new(0, 0, 18, 0);
        sideCard.Child = side;

        Control page = _tab switch
        {
            Tab.Read => ReadTab(),
            Tab.Backups => BackupsTab(),
            Tab.Settings => SettingsTab(),
            _ => RecoverTab(),
        };

        var grid = new Grid { ColumnDefinitions = new("Auto, *"), Margin = new(28) };
        grid.Children.Add(sideCard);
        var scroll = new ScrollViewer { Content = page };
        grid.Children.Add(scroll);
        Grid.SetColumn(scroll, 1);
        Content = grid;
    }

    private async Task ShowTipsAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        var dlg = new TipsDialog();
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }

    /// <summary>Invisible layout spacer (keeps the rail's Help item pinned apart).</summary>
    private sealed class Spacer : Control { }

    private static void DetachHosted(Control c)
    {
        switch (c.Parent)
        {
            case Panel p: p.Children.Remove(c); break;
            case ContentControl cc: cc.Content = null; break;
            case Border b: b.Child = null; break;
            case Decorator d: d.Child = null; break;
        }
    }

    private Button TabButton(string label, Tab t)
    {
        var active = _tab == t;
        var b = new Button
        {
            Content = label, FontSize = Ui.Body, MinHeight = Ui.BtnH,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            Padding = new(14, 10), CornerRadius = new CornerRadius(10),
            BorderThickness = new(0),
            Background = active ? Ui.Brush(Ui.InfoBg) : Brushes.Transparent,
            Foreground = active ? Ui.Brush(Ui.Accent) : Ui.Brush(Ui.Text),
            FontWeight = active ? FontWeight.SemiBold : FontWeight.Normal,
        };
        b.Click += (_, _) =>
        {
            if (_tab == t) return;
            _tab = t;
            Render();
            if (t == Tab.Backups && !_verifyRan) _ = VerifyBackupsAsync();
        };
        return b;
    }

    private Control RecoverTab()
    {
        var hero = Ui.Card();
        var heroStack = new StackPanel { Spacing = 12 };
        heroStack.Children.Add(_heroTitle);
        heroStack.Children.Add(_heroBody);
        heroStack.Children.Add(new StackPanel { Spacing = 6, Children = { _bar, _progressWords } });
        // THE button. v2026.12.17 lost exactly this line and shipped a Recover
        // screen with nothing to press; --ui-smoke now fails without it.
        _primaryBtn.HorizontalAlignment = HorizontalAlignment.Left;
        heroStack.Children.Add(_primaryBtn);
        foreach (var b in new[] { _heroSecondBtn, _heroQuietBtn, _heroQuiet2Btn })
        {
            b.HorizontalAlignment = HorizontalAlignment.Left;
            heroStack.Children.Add(b);
        }
        _lastChecked.Opacity = 0.8;
        heroStack.Children.Add(_lastChecked);
        hero.Child = heroStack;

        // the 30-word privacy footer became a 5-word chip; the full sentence
        // rides along as its tooltip
        var chip = Ui.Chip("🛡  read-only · runs on this Mac", Ui.Good, Ui.InfoBg,
            tooltip: "Free and open source (Apache-2.0). Your saved sign-in never leaves this computer; " +
                     "requests go to chat.z.ai only, and only when you press a button.");
        chip.HorizontalAlignment = HorizontalAlignment.Left;

        var col = new StackPanel { Spacing = 16, MaxWidth = Math.Round(680 * Ui.Scale) };
        col.Children.Add(hero);
        col.Children.Add(chip);
        return col;
    }

    /// <summary>The reader, embedded as a tab page. Built once per backup
    /// folder so chat selection and scroll survive tab switches.</summary>
    private Control ReadTab()
    {
        var col = new StackPanel { MaxWidth = Math.Round(900 * Ui.Scale) };
        if (_backupDir is null)
        {
            var card = Ui.Card();
            card.Child = Ui.Txt("No backups on this computer yet. Recover your chats first - the reader will be ready here right after.", Ui.Body, Ui.Text);
            col.Children.Add(card);
            return col;
        }
        if (_reader is null || _readerDir != _backupDir)
        {
            _reader = new ReaderView(_backupDir);
            _readerDir = _backupDir;
        }
        col.Children.Add(_reader);
        return col;
    }

    private Control BackupsTab()
    {
        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 12 };
        sp.Children.Add(new TextBlock { Text = "Your backups", FontSize = Ui.H2, FontWeight = FontWeight.SemiBold });
        sp.Children.Add(Ui.Txt("Every file in every backup, verified. Nothing leaves this computer.", Ui.Meta, Ui.Muted));
        _verifyBtn.Content = _verifyRan ? "Check again" : "Check my backups";
        _verifyBtn.HorizontalAlignment = HorizontalAlignment.Left;
        sp.Children.Add(_verifyBtn);
        sp.Children.Add(_verifyOut);
        card.Child = sp;
        var col = new StackPanel { MaxWidth = Math.Round(680 * Ui.Scale) };
        col.Children.Add(card);
        return col;
    }

    internal async Task RunUiSmokeAsync()
    {
        string result;
        try
        {
            // the real sign-in dialog against a real browser window (opened,
            // then closed as Cancel does) - on its own flag: it needs a
            // browser and a few seconds, unlike the pure layout checks
            result = Program.SignInDialogSmoke ? await RunSignInDialogSmokeAsync() : await RunHeroSmokeAsync();
        }
        catch (Exception ex)
        {
            result = "EXCEPTION " + ex.GetType().Name + ": " + ex.Message;
        }
        try
        {
            File.WriteAllText(Path.Combine(Path.GetTempPath(),
                Program.SignInDialogSmoke ? "zai-signin-dialog-smoke.txt" : "zai-uismoke.txt"), result);
        }
        catch { }
        Environment.Exit(0);
    }

    /// <summary>Every hero state must OFFER the buttons it promises - with the
    /// right words. v2026.12.17 shipped a Recover screen with no button at all
    /// and the smoke still said OK, because it only checked that nothing threw.
    /// Each state is set up exactly as the real flow sets it up, the Recover
    /// tab is rendered, and every expected button is looked for by label (a
    /// wrong label means the wrong action is wired). Run once with and once
    /// without a browser, because the two layouts differ.</summary>
    private async Task<string> RunHeroSmokeAsync()
    {
        foreach (var t in new[] { Tab.Read, Tab.Recover, Tab.Settings,
                                  Tab.Backups, Tab.Read, Tab.Backups,
                                  Tab.Settings, Tab.Recover, Tab.Read })
        {
            _tab = t;
            Render();
            await Task.Delay(30);
        }
        _tab = Tab.Recover;
        var report = new List<string>();
        async Task Expect(string state, string primary, string? second = null, string? quiet = null, string? quiet2 = null)
        {
            await Task.Delay(300);
            var problems = new List<string>();
            // labels: exact text, or "a|b" when the wording depends on the machine
            void Want(string slot, Button b, string? labels, double minHeight)
            {
                string? shown = b.IsEffectivelyVisible ? b.Content?.ToString() ?? "" : null;
                if (labels is null && b.IsEffectivelyVisible) problems.Add($"{slot} should be hidden (shows '{shown}')");
                else if (labels is not null && !b.IsEffectivelyVisible) problems.Add($"{slot} '{labels}' is not shown");
                else if (labels is not null && !labels.Split('|').Contains(shown)) problems.Add($"{slot} shows '{shown}', expected '{labels}'");
                // a detached control still reports "visible" - its size is what gives it away
                else if (labels is not null && b.Bounds.Height == 0) problems.Add($"{slot} '{shown}' is not on screen");
                else if (labels is not null && b.Bounds.Height < minHeight) problems.Add($"{slot} '{shown}' is too small ({b.Bounds.Height:0}px)");
                if (labels is not null && !b.IsEffectivelyEnabled) problems.Add($"{slot} '{labels}' is disabled");
            }
            Want("primary", _primaryBtn, primary, 40);
            Want("secondary", _heroSecondBtn, second, 30);
            Want("quiet", _heroQuietBtn, quiet, 30);
            Want("quiet2", _heroQuiet2Btn, quiet2, 30);
            report.Add(problems.Count == 0
                ? $"{state}: ok [{primary} / {second ?? "-"} / {quiet ?? "-"} / {quiet2 ?? "-"}]"
                : $"{state}: MISSING {string.Join(", ", problems)}");
        }
        // with a browser: Sign in is the way forward
        SignInBrowser.SmokeAvailable = true;
        ShowAccessBlocked(); Render(); await Expect("blocked", "Sign in", "Check again", "Allow access in Settings instead", "Run from Terminal instead");
        ShowSignInNeeded(); Render(); await Expect("sign-in needed", "Sign in", "Check again");
        ShowPastedSignInRejected(); Render(); await Expect("pasted-rejected", "Sign in again", quiet: "Paste sign-in instead");
        await ShowStatusAsync(new Recovery.WebsiteStatus("smoke@example.invalid", new List<string>(), "", new List<string>()), manualSignIn: true);
        Render(); await Expect("no chats", "Use another account", quiet: "Check again");
        await ShowStatusAsync(new Recovery.WebsiteStatus("smoke@example.invalid", new List<string> { "a", "b" }, "", new List<string>()), manualSignIn: true);
        Render(); await Expect("has chats", "Save all my chats|Save again anyway", quiet: "Use another account");   // wording depends on this machine's backups
        // without one: the old layouts, unchanged
        SignInBrowser.SmokeAvailable = false;
        ShowAccessBlocked(); Render(); await Expect("blocked (no browser)", OperatingSystem.IsMacOS() ? "Open Privacy & Security" : "Open privacy settings", "Check again", "Paste sign-in instead", "Run from Terminal instead");
        ShowSignInNeeded(); Render(); await Expect("sign-in needed (no browser)", "Try again", quiet: "Paste sign-in instead");
        ShowPastedSignInRejected(); Render(); await Expect("pasted-rejected (no browser)", "Check again", quiet: "Paste sign-in again");
        SignInBrowser.SmokeAvailable = null;
        SetWelcome(); Render();
        string welcomePrimary = _backupDir is not null ? "Check the website now" : "Recover my chats";
        await Expect("welcome", welcomePrimary);

        // Whatever a check finds, the line under the hero must say that it
        // ran - and what it hit (2026-12-13: with a stale macOS grant, the
        // blocked screen re-rendered identically and the button read as dead).
        CheckedJustNow("still blocked by macOS"); Render();
        string stamp = _lastChecked.Text ?? "";
        report.Add(stamp.Contains("checked ", StringComparison.Ordinal) && stamp.Contains("still blocked", StringComparison.Ordinal)
            ? $"status line: ok [{stamp}]"
            : $"status line: MISSING '{stamp}'");
        // and the blocked screen must name the re-grant trap when this launch
        // followed an update - shown only then, not permanently
        _updatedSinceLastRun = true; ShowAccessBlocked(); Render();
        bool nudged = (_heroBody.Text ?? "").Contains("needs it again", StringComparison.Ordinal);
        _updatedSinceLastRun = false; ShowAccessBlocked(); Render();
        bool quiet = !(_heroBody.Text ?? "").Contains("needs it again", StringComparison.Ordinal);
        report.Add(nudged && quiet ? "update nudge: ok" : $"update nudge: MISSING (shown after update={nudged}, hidden otherwise={quiet})");

        // The verdict about an existing backup, with real numbers: a chat that
        // is in the backup WITHOUT its replies is not backed up.
        {
            var up = BackupVerdict("a@b", 60, 0, 0, "2026-12-13 1142");
            var thin = BackupVerdict("a@b", 60, 0, 59, "2026-12-13 1142");
            var one = BackupVerdict("a@b", 3, 0, 1, "x");
            var gaps = BackupVerdict("a@b", 60, 5, 40, "x");
            bool ok = up.UpToDate && up.PrimaryText == "Save again anyway"
                && !thin.UpToDate && thin.PrimaryText == "Save all my chats"
                && thin.Title.StartsWith("59 chats saved without their replies", StringComparison.Ordinal)
                && one.Title.StartsWith("1 chat saved without its replies", StringComparison.Ordinal)
                && gaps.Title.StartsWith("5 chats not saved yet", StringComparison.Ordinal)
                && gaps.Body.Contains("40", StringComparison.Ordinal) && gaps.PrimaryText == "Save all my chats";
            report.Add(ok ? "backup verdict: ok [up to date | 59 without replies | 1 without replies | 5 not saved]"
                : $"backup verdict: MISSING up='{up.Title}/{up.PrimaryText}' thin='{thin.Title}/{thin.PrimaryText}' one='{one.Title}' gaps='{gaps.Title}'");
        }
        {
            string both = ReaderView.RepairStripText(3, 2), files = ReaderView.RepairStripText(1, 0),
                   chats = ReaderView.RepairStripText(0, 4), oneChat = ReaderView.RepairStripText(0, 1);
            bool ok = both.Contains("2 chats were saved without their replies", StringComparison.Ordinal)
                && both.Contains("3 files are missing", StringComparison.Ordinal)
                && files == "1 file is missing - its link on the website expired."
                && chats.StartsWith("4 chats were saved without their replies", StringComparison.Ordinal)
                && oneChat.StartsWith("This chat was saved without its replies", StringComparison.Ordinal);
            report.Add(ok ? "repair strip: ok [files only | replies only | both | one chat]" : "repair strip: MISSING");
        }

        // The READER on a reply-complete backup. Until v2026.12.23 no such
        // backup existed: a reply with reasoning, a tool call or an
        // attachment had never once been displayed.
        string fixtureDir = "";
        try
        {
            // off the UI thread, exactly as the app runs a save: the writer
            // blocks on async work, and on the UI thread its continuations
            // would wait for the thread that is waiting for them (a hang -
            // the first version of this check did exactly that)
            var fx = await Task.Run(() => SaveSelfTest.WriteFixtures());
            fixtureDir = fx.Dir;
            var reader2 = new ReaderView(fx.Dir);
            var list2 = BackupReader.ScanBackupFolder(fx.Dir);
            int big = reader2.ShowForSmoke(list2.First(s => s.Messages == 4));      // reasoning + a tool call + two attachments
            int small = reader2.ShowForSmoke(list2.First(s => s.Messages == 2));
            int thin = reader2.ShowForSmoke(list2.First(s => s.Replyless));
            report.Add(big == 4 && small == 2 && thin == 1
                ? "reader shows replies: ok [4 bubbles (reasoning, tool call, files) | 2 | reply-less 1]"
                : $"reader shows replies: MISSING bubbles={big}/{small}/{thin}");
        }
        catch (Exception ex) { report.Add($"reader shows replies: EXCEPTION {ex.GetType().Name}: {ex.Message}"); }
        finally { try { if (fixtureDir.Length > 0) Directory.Delete(fixtureDir, recursive: true); } catch { } }

        // The reader's repair strip: after "no saved sign-in this app may
        // read" its button must BE Sign in, and that press must ask for a
        // sign-in - not start an update, and not be a dead end. An empty
        // folder, so the update itself has nothing to do and nothing is asked
        // of the browser or the website.
        var readerDir = Path.Combine(Path.GetTempPath(), "zai-smoke-reader-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(readerDir);
        try
        {
            var reader = new ReaderView(readerDir);
            foreach (bool installed in new[] { true, false })
            {
                SignInBrowser.SmokeAvailable = installed;
                await reader.AttsNoSignInAsync();
                int asked = 0, updatesBefore = reader.UpdatesStarted;
                reader.SignInOverride = () => { asked++; return Task.FromResult(true); };
                await reader.ClickAttsStripAsync();
                string probe = reader.AttsStripProbe();
                bool ok = installed
                    ? probe == "Sign in|⚠ no saved sign-in this app may read - press Sign in once"
                      && asked == 1 && reader.UpdatesStarted == updatesBefore + 1
                    : probe.StartsWith("Update from website|⚠ no working sign-in", StringComparison.Ordinal)
                      && asked == 0 && reader.UpdatesStarted == updatesBefore + 1;
                if (installed)
                {
                    // cancelled or refused: the strip stays on Sign in and NO update starts
                    reader.SignInOverride = () => Task.FromResult(false);
                    await reader.ClickAttsStripAsync();
                    ok &= reader.UpdatesStarted == updatesBefore + 1;
                }
                string name = "reader strip" + (installed ? "" : " (no browser)");
                report.Add(ok ? $"{name}: ok [{probe.Split('|')[0]}]"
                    : $"{name}: MISSING probe='{probe}' asked={asked} updates={reader.UpdatesStarted - updatesBefore}");
            }
        }
        finally
        {
            SignInBrowser.SmokeAvailable = null;
            try { Directory.Delete(readerDir, recursive: true); } catch { }
        }
        return (report.Any(r => r.Contains("MISSING")) ? "EXCEPTION hero buttons missing" : "OK") + " | "
            + $"browser on this machine: {BrowserInstalled} | " + string.Join(" | ", report);
    }

    /// <summary>The real sign-in dialog against a real browser window: opened,
    /// live status reached, closed as Cancel does - then the browser must be
    /// gone and its temporary profile removed. When more than one browser can
    /// host the window, the pick menu's own action runs while it is open: the
    /// window is traded for the other browser's, in the same dialog, and both
    /// windows must be gone afterwards.</summary>
    private async Task<string> RunSignInDialogSmokeAsync()
    {
        if (!BrowserInstalled) return "OK | no browser installed - skipped";
        // the second browser in menu order: trading the open window for it
        // exercises a real switch (the first is the one that opens by itself)
        var installed = SignInBrowser.Installed().OrderBy(b => SignInBrowser.Rank(b.Name)).Select(b => b.Name).ToList();
        string? other = installed.Count > 1 ? installed[1] : null;
        string? remembered = SignInBrowser.Remembered();   // a pick is remembered: not on the smoke's account
        int before = Directory.GetDirectories(Path.GetTempPath(), "zai-signin-*").Length;
        string shown;
        try { shown = await SignInDialog.SmokeAsync(this, other); }
        finally { SignInBrowser.Remember(remembered); }
        bool removed = false;
        for (int i = 0; i < 40 && !removed; i++)
        {
            await Task.Delay(500);
            removed = Directory.GetDirectories(Path.GetTempPath(), "zai-signin-*").Length <= before;
        }
        bool live = shown.Contains("Waiting for you to sign in", StringComparison.Ordinal) && shown.Contains("token=none", StringComparison.Ordinal);
        // a pick must really have opened the OTHER browser, and its window
        // must have reached a live "waiting for you" line
        bool picked = other is null
            || (shown.Contains("switched=True", StringComparison.Ordinal)
                && shown.Contains($"after-switch=\"A {other} window just opened.", StringComparison.Ordinal)
                && LiveAfterSwitch(shown));
        return (live && removed && picked ? "OK" : "EXCEPTION sign-in dialog") + " | " + shown + " | profile removed: " + removed;
    }

    /// <summary>Inside the after-switch quote: did the new window reach a
    /// live "waiting for you" line?</summary>
    private static bool LiveAfterSwitch(string shown)
    {
        int at = shown.IndexOf("after-switch=\"", StringComparison.Ordinal);
        if (at < 0) return false;
        string rest = shown[(at + "after-switch=\"".Length)..];
        int end = rest.IndexOf('"');
        return end >= 0 && rest[..end].Contains("Waiting for you to sign in", StringComparison.Ordinal);
    }

    /// <summary>The hero's primary button exactly as laid out right now.</summary>
    internal string HeroProbe()
    {
        var chain = new List<string>();
        for (Control? v = _primaryBtn; v is not null; v = v.Parent as Control) chain.Add($"{v.GetType().Name}[{v.Bounds.Width:0}x{v.Bounds.Height:0}{(v.IsVisible ? "" : ",hidden")}]");
        return $"text='{_primaryBtn.Content}' effectivelyVisible={_primaryBtn.IsEffectivelyVisible} enabled={_primaryBtn.IsEffectivelyEnabled} chain={string.Join(" < ", chain)}";
    }

    private Task OpenReaderTabAsync()
    {
        _tab = Tab.Read;
        Render();
        return Task.CompletedTask;
    }

    private Control SettingsTab()
    {
        var col = new StackPanel { Spacing = 16, MaxWidth = Math.Round(680 * Ui.Scale) };

        var s1 = Ui.Card();
        var sp1 = new StackPanel { Spacing = 16 };
        sp1.Children.Add(new TextBlock { Text = "Settings", FontSize = Ui.H2, FontWeight = FontWeight.SemiBold });
        var sizeRow = new StackPanel { Spacing = 6 };
        sizeRow.Children.Add(Ui.Txt("Text size", Ui.BodyL, Ui.Text));
        sizeRow.Children.Add(Ui.Txt("Normal, Large, or Largest - applied everywhere.", Ui.Meta, Ui.Muted));
        _scaleBtn.HorizontalAlignment = HorizontalAlignment.Left;
        sizeRow.Children.Add(_scaleBtn);
        sp1.Children.Add(sizeRow);
        var autoRow = new StackPanel { Spacing = 6 };
        autoRow.Children.Add(Ui.Txt("Monthly reminder", Ui.BodyL, Ui.Text));
        autoRow.Children.Add(Ui.Txt("Opens this app with a nudge on the 1st, 9 PM. Nothing is sent until you press a button.", Ui.Meta, Ui.Muted));
        _autoBox.Content = "Remind me";
        _autoBox.VerticalAlignment = VerticalAlignment.Center;
        ToolTip.SetTip(_autoBox, "A scheduled job opens the app on the first of each month - it never contacts the website on its own");
        autoRow.Children.Add(_autoBox);
        sp1.Children.Add(autoRow);
        var tipsRow = new StackPanel { Spacing = 6 };
        tipsRow.Children.Add(Ui.Txt("Hints", Ui.BodyL, Ui.Text));
        tipsRow.Children.Add(Ui.Txt("The reader shows how-to hints until your first success. Bring them back here.", Ui.Meta, Ui.Muted));
        var tipsAgain = new Button { Content = "Show tips again", HorizontalAlignment = HorizontalAlignment.Left };
        Ui.StyleQuiet(tipsAgain);
        tipsAgain.Click += (_, _) =>
        {
            Tips.Reset();
            Log("Hints will show again.");
        };
        tipsRow.Children.Add(tipsAgain);
        sp1.Children.Add(tipsRow);
        s1.Child = sp1;

        var aiCard = Ui.Card();
        var aiStack = new StackPanel { Spacing = 10 };
        aiStack.Children.Add(new TextBlock { Text = "AI Service Providers & Follow-Ups", FontSize = Ui.H2, FontWeight = FontWeight.SemiBold });
        aiStack.Children.Add(Ui.Txt("Configure local Ollama / Foundry Local or optional cloud API keys (stored encrypted via AES-256-GCM on this computer) for follow-up questions, Cherry-Pick Workbench, and Second-Opinion peer reviews.", Ui.Meta, Ui.Muted));

        var cfg = LocalSecretVault.LoadSettings();
        var ollamaUrlBox = new TextBox { Text = cfg.OllamaBaseUrl, Watermark = "Local Ollama URL (http://127.0.0.1:11434)" };
        var ollamaModelBox = new TextBox { Text = cfg.OllamaModel, Watermark = "Local Ollama model (e.g. llama3.2)" };
        var zaiKeyBox = new TextBox { Text = LocalSecretVault.GetApiKey(FollowUpProviderKind.ZaiApi), PasswordChar = '•', Watermark = "Optional Z.ai GLM API Key" };
        var claudeKeyBox = new TextBox { Text = LocalSecretVault.GetApiKey(FollowUpProviderKind.Anthropic), PasswordChar = '•', Watermark = "Optional Claude (Anthropic) API Key" };
        var openAiKeyBox = new TextBox { Text = LocalSecretVault.GetApiKey(FollowUpProviderKind.OpenAi), PasswordChar = '•', Watermark = "Optional ChatGPT (OpenAI) API Key" };
        var geminiKeyBox = new TextBox { Text = LocalSecretVault.GetApiKey(FollowUpProviderKind.Gemini), PasswordChar = '•', Watermark = "Optional Google Gemini API Key" };
        var saveAiBtn = Ui.Secondary("Save AI Provider Settings");
        saveAiBtn.HorizontalAlignment = HorizontalAlignment.Left;
        saveAiBtn.Click += (_, _) =>
        {
            var updated = LocalSecretVault.LoadSettings();
            updated.OllamaBaseUrl = (ollamaUrlBox.Text ?? "http://127.0.0.1:11434").Trim();
            updated.OllamaModel = (ollamaModelBox.Text ?? "llama3.2").Trim();
            LocalSecretVault.SaveSettings(updated);
            LocalSecretVault.SaveApiKey(FollowUpProviderKind.ZaiApi, zaiKeyBox.Text ?? "");
            LocalSecretVault.SaveApiKey(FollowUpProviderKind.Anthropic, claudeKeyBox.Text ?? "");
            LocalSecretVault.SaveApiKey(FollowUpProviderKind.OpenAi, openAiKeyBox.Text ?? "");
            LocalSecretVault.SaveApiKey(FollowUpProviderKind.Gemini, geminiKeyBox.Text ?? "");
            Log("Saved AI provider settings and encrypted API keys.");
        };

        aiStack.Children.Add(ollamaUrlBox);
        aiStack.Children.Add(ollamaModelBox);
        aiStack.Children.Add(zaiKeyBox);
        aiStack.Children.Add(claudeKeyBox);
        aiStack.Children.Add(openAiKeyBox);
        aiStack.Children.Add(geminiKeyBox);
        aiStack.Children.Add(saveAiBtn);
        aiCard.Child = aiStack;

        var s2 = Ui.Card();
        var sp2 = new StackPanel { Spacing = 8 };
        sp2.Children.Add(new TextBlock { Text = "Technical details", FontSize = Ui.H2, FontWeight = FontWeight.SemiBold });
        sp2.Children.Add(Ui.Txt("What the app did, in technical words. Nothing here ever leaves this computer.", Ui.Meta, Ui.Muted));
        sp2.Children.Add(_folderLabel);
        sp2.Children.Add(_log);
        _openBtn.HorizontalAlignment = HorizontalAlignment.Left;
        sp2.Children.Add(_openBtn);
        s2.Child = sp2;

        col.Children.Add(s1);
        col.Children.Add(aiCard);
        col.Children.Add(s2);
        return col;
    }

    private void Log(string s) => _log.Text += s + Environment.NewLine;

    /// <summary>The one place the app asks z.ai anything on its own initiative:
    /// never. This runs only from a button press, queries once, compares with
    /// the newest backup, and stamps when the website was last checked.</summary>
    private async Task CheckAsync()
    {
        if (_busy) return;
        _busy = true;
        SetHero("Checking…", "", Ui.Muted, "Checking…", null);
        // visible progress: the check paces its requests (and backs off when
        // the site limits it), so it can take a while - silence reads as dead
        _progressWords.IsVisible = true;
        _progressWords.Text = "checking saved sign-ins…";
        Log("Looking for a chat.z.ai sign-in in browser storage…");
        try
        {
            var status = await Task.Run(() => Recovery.QueryWebsiteNowAsync(
                s => Dispatcher.UIThread.Post(() => { Log(s); _progressWords.Text = s.Trim(); }))
                .GetAwaiter().GetResult());
            await FinishCheckAsync(status);
        }
        catch (Exception ex)
        {
            SetHero("Couldn't check just now", Ui.PlainError(ex), Ui.Bad, "Try again", CheckAsync);
            CheckedJustNow("error");
            Log("ERROR: " + ex.Message);
        }
        finally
        {
            _progressWords.IsVisible = false;
            _busy = false;
        }
    }

    /// <summary>The route that needs no permission at all: copy the sign-in
    /// out of the browser by hand and paste it. For anyone who cannot, or
    /// does not want to, change privacy settings.</summary>
    private async Task PasteSignInAsync()
    {
        if (_busy) return;
        var owner = TopLevel.GetTopLevel(this) as Window;
        var pasted = await PasteSignInDialog.PickAsync(owner);
        if (string.IsNullOrWhiteSpace(pasted) || _busy) return;
        _busy = true;
        SetHero("Checking the pasted sign-in…", "", Ui.Muted, "Checking…", null);
        try
        {
            var status = await Task.Run(() => Recovery.UsePastedSignInAsync(pasted).GetAwaiter().GetResult());
            await FinishCheckAsync(status, manualSignIn: true);
        }
        catch (Exception ex)
        {
            SetHero("Couldn't check just now", Ui.PlainError(ex), Ui.Bad, "Try again", CheckAsync);
            CheckedJustNow("error");
            Log("ERROR: " + ex.Message);
        }
        finally { _busy = false; }
    }

    /// <summary>The sign-in window: a browser window this app opens at
    /// chat.z.ai, the user signs in there once, and the app reads the sign-in
    /// itself (SignInBrowser). It needs no OS permission at all - which is why
    /// it is the primary way forward when the browser's saved sign-in is
    /// off-limits: that permission is tied to one exact build, this works on
    /// every build. The sign-in is used for this session only.</summary>
    private async Task SignInAsync()
    {
        if (_busy) return;
        var owner = TopLevel.GetTopLevel(this) as Window;
        var token = await SignInDialog.PickAsync(owner);
        if (string.IsNullOrWhiteSpace(token) || _busy) return;
        _busy = true;
        SetHero("Checking the sign-in…", "", Ui.Muted, "Checking…", null);
        try
        {
            var status = await Task.Run(() => Recovery.UsePastedSignInAsync(token).GetAwaiter().GetResult());
            await FinishCheckAsync(status, manualSignIn: true);
        }
        catch (Exception ex)
        {
            SetHero("Couldn't check just now", Ui.PlainError(ex), Ui.Bad, "Try again", SignInAsync);
            CheckedJustNow("error");
            Log("ERROR: " + ex.Message);
        }
        finally { _busy = false; }
    }

    /// <summary>The long way round for anyone who would rather not sign in
    /// again: the OS permission, explained step by step.</summary>
    private async Task AllowAccessInsteadAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        await AllowAccessDialog.ShowAsync(owner, OpenPrivacySettingsAsync, Recovery.BlockedBrowsers.Contains("Safari"));
    }

    /// <summary>Terminal often holds a permission this app does not. Rather
    /// than have the app drive Terminal itself - borrowing that permission
    /// behind the system's back - it hands the user ONE line to paste: this
    /// same binary, run by them, under Terminal's own permission, with the
    /// output in front of them. Nothing is run unless the user runs it.</summary>
    private async Task RunFromTerminalAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        await TerminalDialog.ShowAsync(owner);
    }

    /// <summary>Shared tail of every check path: a null status is explained by
    /// Recovery.Outcome - never collapsed into "sign in first" again - and a
    /// real status becomes the verdict hero. <paramref name="manualSignIn"/>:
    /// the user chose this account by signing in with it (pasted, or in the
    /// sign-in window), so no hints about other accounts or blocked browsers.</summary>
    private async Task FinishCheckAsync(Recovery.WebsiteStatus? status, bool manualSignIn = false)
    {
        if (status is null)
        {
            ShowWhyNoSignIn();
            return;
        }
        RememberChecked();
        await ShowStatusAsync(status, manualSignIn);
    }

    private void ShowWhyNoSignIn()
    {
        // whatever the outcome, say THAT a check ran and what it hit
        CheckedJustNow(OutcomeNote(Recovery.Outcome));
        switch (Recovery.Outcome)
        {
            case Recovery.CheckOutcome.AccessBlocked:
                ShowAccessBlocked();
                break;
            case Recovery.CheckOutcome.RateLimited:
                // a rate-limited check is NOT a sign-in problem: a 429 fails
                // validation exactly like an expired token
                SetHero("chat.z.ai is limiting check-ins",
                    "The site is getting too many requests from this computer, so the app backed off. Wait a minute, then press Try again.",
                    Ui.Warn, "Try again", CheckAsync);
                Log("Rate limited by chat.z.ai - stopped early.");
                break;
            case Recovery.CheckOutcome.Unreachable:
                // no answer from the site at all - nothing to do with the sign-in
                SetHero("Couldn't reach chat.z.ai",
                    "Check your internet connection, then press Try again.",
                    Ui.Bad, "Try again", CheckAsync);
                Log("No answer from chat.z.ai (timeout or no connection).");
                break;
            case Recovery.CheckOutcome.PastedSignInRejected:
                ShowPastedSignInRejected();
                break;
            default:
                // name what WAS found so "sign in first" doesn't read as
                // "your browser was invisible"
                ShowSignInNeeded();
                break;
        }
    }

    /// <summary>No saved sign-in that works. With a browser installed, the
    /// next step is one button: sign in once in a browser window this app
    /// opens. Without one (or for anyone who prefers it): log in in the
    /// browser, or paste the sign-in by hand.</summary>
    private void ShowSignInNeeded()
    {
        var found = Recovery.LastFoundEmails;
        bool expired = found.Count > 0;
        if (CanSignIn)
        {
            SetHero(expired ? "Sign in again" : "Sign in first",
                expired
                    ? $"The saved sign-in for {string.Join(", ", found.Take(3))} no longer works. Sign in once in a browser window this app opens - with the account whose chats you want."
                    : "Sign in once in a browser window this app opens - with the account whose chats you want.",
                Ui.Warn, "Sign in", SignInAsync, secondary: ("Check again", CheckAsync));
        }
        else
        {
            SetHero("Sign in first",
                expired
                    ? $"Found saved sign-ins for {string.Join(", ", found.Take(3))}, but none still work. Log in to chat.z.ai in your browser, then retry."
                    : "Log in to chat.z.ai in your browser, then retry.",
                Ui.Warn, "Try again", CheckAsync, quiet: ("Paste sign-in instead", PasteSignInAsync));
        }
        Log("No working sign-in. Sign in to chat.z.ai (the Sign in button opens a window for it), then check again.");
    }

    private void ShowPastedSignInRejected()
    {
        // also where a sign-in from the sign-in window ends up if chat.z.ai
        // refuses it - "Sign in again" is the right next step either way
        SetHero("That sign-in wasn't accepted",
            CanSignIn
                ? "chat.z.ai did not accept it. Sign in again in a browser window this app opens."
                : "chat.z.ai did not accept it. It may be incomplete or out of date. Sign in to chat.z.ai in your browser first, then copy it again.",
            Ui.Warn, CanSignIn ? "Sign in again" : "Check again", CanSignIn ? SignInAsync : CheckAsync,
            quiet: (CanSignIn ? "Paste sign-in instead" : "Paste sign-in again", PasteSignInAsync));
        Log("The sign-in was rejected by chat.z.ai.");
    }

    /// <summary>The honest version of what used to read "sign in first": the
    /// browser is installed here and its saved sign-in is simply off-limits to
    /// this app. macOS keeps other apps' data private and manages the
    /// exception under Privacy & Security → Files & Folders - its own
    /// wording: "tried to access your data from other apps and was blocked.
    /// You can manage this at any time in Files & Folders settings."
    /// (2026-12-13 incident: a terminal-run test is exempt, a Finder-launched
    /// app is not, so the block only ever showed up for the user.)
    /// Since the sign-in window exists it is the primary way forward: that
    /// permission is tied to one exact build of this (ad-hoc signed) app and
    /// has to be granted again after every update, while signing in once in a
    /// window the app opens works on every build. The Settings route stays,
    /// as the quiet alternative.</summary>
    private void ShowAccessBlocked()
    {
        bool mac = OperatingSystem.IsMacOS();
        string who = mac ? "This Mac" : "The system";
        string browsers = string.Join(", ", Recovery.BlockedBrowsers);
        string title = Recovery.BlockedBrowsers.Count == 1
            ? $"{who} is keeping {browsers}'s sign-in private"
            : $"{who} is keeping your browsers' sign-ins private";
        // Safari is the one browser whose data Files & Folders never releases
        string disk = Recovery.BlockedBrowsers.Contains("Safari")
            ? " Safari's data is released by Full Disk Access alone." : "";
        string log = $"The OS would not let the app read {browsers}'s saved sign-in (access blocked). On macOS: System Settings > Privacy & Security > Files & Folders (or Full Disk Access) > switch on ZaiChatRecovery, then relaunch." + disk;
        var found = Recovery.LastFoundEmails;
        string also = found.Count > 0
            ? $"\n\nAlso saved on this computer: {string.Join(", ", found.Take(3))} (no longer working)."
            : "";
        if (CanSignIn)
        {
            SetHero(title,
                "Nothing is wrong with your chats. "
                + (mac ? "macOS keeps browser data private from new apps, so this app cannot read the sign-in your browser already has."
                       : "The system would not let the app open your browser's data folder.")
                + " The simplest way forward: sign in once in a browser window this app opens - nothing to change in Settings."
                + (_updatedSinceLastRun
                    ? " Allowed access for an earlier version? Every update needs it again - or just press Sign in once, which never does."
                    : "")
                + also,
                Ui.Warn, "Sign in", SignInAsync,
                secondary: ("Check again", CheckAsync),
                quiet: ("Allow access in Settings instead", AllowAccessInsteadAsync),
                quiet2: ("Run from Terminal instead", RunFromTerminalAsync));
            Log(log + " Offered the sign-in window (needs no OS permission).");
            return;
        }
        string how = mac
            ? "1. Move ZaiChatRecovery into the Applications folder (if it is still in Downloads).\n"
              + (disk.Length > 0
                  ? "2. Press \"Open Privacy & Security\". Under Full Disk Access, switch on ZaiChatRecovery - the only switch that releases Safari's data (and it covers the other browsers too).\n"
                  : "2. Press \"Open Privacy & Security\". Under Files & Folders, switch on ZaiChatRecovery. Not listed there? Add it under Full Disk Access instead.\n")
              + "3. Quit and reopen this app, then press Check again."
            : "1. Press \"Open privacy settings\" and let ZaiChatRecovery read files from other apps.\n"
              + "2. Press Check again.";
        SetHero(title,
            "Nothing is wrong with your sign-in. "
            + (mac ? "macOS keeps browser data private from new apps - it is doing its job. Allow it once:"
                   : "The system would not let the app open your browser's data folder. Allow it once:")
            + "\n\n" + how
            + (_updatedSinceLastRun ? "\n\nAllowed access for an earlier version? It must be granted again after every update." : "")
            + also,
            Ui.Warn,
            mac ? "Open Privacy & Security" : "Open privacy settings", OpenPrivacySettingsAsync,
            secondary: ("Check again", CheckAsync),
            quiet: ("Paste sign-in instead", PasteSignInAsync),
            quiet2: ("Run from Terminal instead", RunFromTerminalAsync));
        Log(log);
    }

    /// <summary>Opens the OS privacy pane that holds the "data from other
    /// apps" switch. Only macOS has this protection in practice.</summary>
    private Task OpenPrivacySettingsAsync()
    {
        try
        {
            if (OperatingSystem.IsMacOS())
            {
                var psi = new System.Diagnostics.ProcessStartInfo("/usr/bin/open");
                psi.ArgumentList.Add("x-apple.systempreferences:com.apple.preference.security");
                System.Diagnostics.Process.Start(psi);
            }
            else if (OperatingSystem.IsWindows())
                System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("ms-settings:privacy") { UseShellExecute = true });
            else
                Log("Open your system's privacy settings and let ZaiChatRecovery read other apps' data.");
        }
        catch (Exception ex) { Log("Could not open privacy settings: " + ex.Message); }
        return Task.CompletedTask;
    }

    /// <summary>What the Recover screen concludes about an existing backup,
    /// from the numbers alone. Pure, so the UI smoke checks every verdict
    /// with real numbers instead of whatever backup this machine happens to
    /// have. A chat that is in the backup WITHOUT its replies counts as not
    /// backed up: every desktop save before v2026.12.23 stored prompts only.</summary>
    internal readonly record struct Verdict(string Title, string Body, string PrimaryText, bool UpToDate, string Note);

    internal static Verdict BackupVerdict(string email, int total, int missing, int replyless, string backupName)
    {
        static string Chats(int n) => n == 1 ? "chat" : "chats";
        if (missing == 0 && replyless == 0)
            return new Verdict("Backup is up to date", $"{total} chats · backup \"{backupName}\".", "Save again anyway", true,
                $"Backup \"{backupName}\" is up to date ({total} chats on the website).");
        if (missing == 0)
            return new Verdict($"{replyless} {Chats(replyless)} saved without {(replyless == 1 ? "its" : "their")} replies",
                $"Backup \"{backupName}\" holds only {(replyless == 1 ? "its prompt" : "their prompts")} - an earlier version could not read replies. "
                + "Save again to complete " + (replyless == 1 ? "it" : "them") + " (unchanged files are shared, so it costs almost no space).",
                "Save all my chats", false,
                $"Backup \"{backupName}\": {replyless} of {total} chats were saved without their replies by an earlier version - save again.");
        string extra = replyless > 0 ? $" {replyless} of the saved {Chats(replyless)} also lack their replies." : "";
        return new Verdict($"{missing} {Chats(missing)} not saved yet", $"On the website as {email}.{extra}", "Save all my chats", false,
            $"{missing} of {total} chats on the website are missing from backup \"{backupName}\"."
            + (replyless > 0 ? $" {replyless} saved chats have no replies (earlier version)." : ""));
    }

    /// <summary>The verdict hero for a working sign-in. Every variant offers
    /// "Use another account" (the sign-in window) when a browser is installed:
    /// on a machine with several accounts, the wrong-account case used to end
    /// in a sentence - "log in with that account, then check again" - with
    /// nothing to press. <paramref name="manualSignIn"/>: the user chose this
    /// account deliberately, so the other-account and blocked-browser hints
    /// stay out of the way.</summary>
    private async Task ShowStatusAsync(Recovery.WebsiteStatus status, bool manualSignIn = false)
    {
        // machines hold several browser accounts; the newest VALID one was
        // used. If another account is saved here too, say so - the user's
        // chats may live under it (names the wrong-account case instantly)
        string otherHint = !manualSignIn && status.OtherEmails.Count > 0
            ? $"\n\nAlso saved on this computer: {string.Join(", ", status.OtherEmails.Take(3))}."
            : "";
        // and a browser that is still off-limits, even though this sign-in worked
        string blockedHint = manualSignIn ? "" : BlockedHint();

        string title, body, primaryText;
        Color color;
        Func<Task> primary;
        bool primaryIsSignIn = false;
        string? quietText = null;
        if (status.ChatIds.Count == 0)
        {
            title = "This account has no chats";
            body = $"Signed in as {status.Email}. Your chats may be under a different login.";
            color = Ui.Warn;
            Log($"Signed in as {status.Email} (no chats visible).");
            if (CanSignIn)
            {
                // checking again would only find the same account again
                primaryText = "Use another account"; primary = SignInAsync; primaryIsSignIn = true;
                quietText = "Check again";
            }
            else { primaryText = "Try again"; primary = CheckAsync; }
        }
        else
        {
            var latest = Snapshots.Latest() ?? _backupDir;
            Dictionary<string, ChatSummary>? backedUp = null;
            if (latest is not null && Directory.Exists(latest))
                backedUp = await Task.Run(() => BackupReader.ScanBackupFolder(latest)
                    .GroupBy(s => s.Id).ToDictionary(g => g.Key, g => g.First(), StringComparer.Ordinal));

            if (backedUp is null)
            {
                title = $"Your {status.ChatIds.Count} chats are safe";
                body = $"On chat.z.ai as {status.Email}. Save a copy here.";
                color = Ui.Good; primaryText = "Save all my chats"; primary = SaveAsync;
                Log($"Signed in as {status.Email} ({status.ChatIds.Count} chats visible, no backup on this computer yet).");
            }
            else
            {
                string backupName = Path.GetFileName(latest!);   // non-null: backedUp branch returned otherwise
                int missing = status.ChatIds.Count(id => !backedUp.ContainsKey(id));
                // a chat that is in the backup but holds no reply was saved by a
                // version that could not read replies: it is NOT backed up
                int replyless = status.ChatIds.Count(id => backedUp.TryGetValue(id, out var s) && s.Replyless);
                var v = BackupVerdict(status.Email, status.ChatIds.Count, missing, replyless, backupName);
                title = v.Title; body = v.Body;
                color = replyless > 0 ? Ui.Warn : Ui.Good;
                primaryText = v.PrimaryText; primary = SaveAsync;
                Log(v.Note);
            }
        }
        if (!primaryIsSignIn && CanSignIn) quietText = "Use another account";
        Func<Task> quietAction = quietText == "Use another account" ? SignInAsync : CheckAsync;
        SetHero(title, body + otherHint + blockedHint, color, primaryText, primary,
            quiet: quietText is null ? null : (quietText, quietAction));
    }

    /// <summary>One quiet line when a browser is still off-limits although the
    /// check succeeded through another sign-in.</summary>
    private static string BlockedHint() => Recovery.BlockedBrowsers.Count == 0 ? ""
        : $"\n\n{(OperatingSystem.IsMacOS() ? "This Mac is" : "The system is")} keeping {string.Join(", ", Recovery.BlockedBrowsers)}'s sign-in private."
         + (OperatingSystem.IsMacOS() ? " Allow it under Privacy & Security → Files & Folders if your chats are there." : "");

    private async Task SaveAsync()
    {
        if (_busy) return;
        _busy = true;
        _bar.Value = 0; _bar.IsVisible = true;
        _progressWords.IsVisible = true; _progressWords.Text = "Starting…";
        SetHero("Saving…", "", Ui.Muted, "Saving…", null);
        var prev = Snapshots.Latest();
        _outDir = Snapshots.NextSnapshotDir();
        Directory.CreateDirectory(_outDir);
        try
        {
            var summary = await Recovery.RecoverAllAsync(_outDir, 0,
                s => Log(s),
                (i, total, title) =>
                {
                    Dispatcher.UIThread.Post(() =>
                    {
                        _bar.Maximum = total; _bar.Value = i;
                        _progressWords.Text = $"Saving chat {i} of {total} - {title}";
                        Log($"  saving chat {i} of {total}: {title}");
                    });
                    return Task.CompletedTask;
                });
            var (linked, savedMb) = Snapshots.Deduplicate(_outDir, prev);
            Snapshots.WriteManifest(_outDir);
            _openBtn.IsEnabled = true;
            _backupDir = _outDir;
            RememberBackup(_outDir);
            RememberChecked();   // a save queried the whole website just now
            string backupName = Path.GetFileName(_outDir);
            if (summary.Failed == 0)
                SetHero($"{summary.Done} chats saved",
                    $"Backup \"{backupName}\" - older backups untouched."
                    + (summary.Attachments > 0 ? $" {summary.Attachments} files saved with them." : ""),
                    Ui.Good, "Read my chats", OpenReaderTabAsync);
            else
                // a chat that failed has NO file in this backup: say so, never round up
                SetHero($"{summary.Done} of {summary.Done + summary.Failed} chats saved",
                    $"Backup \"{backupName}\". {summary.Failed} chat{(summary.Failed == 1 ? "" : "s")} could not be saved - the website was slow or busy. "
                    + "Save again to retry; what is saved stays saved.",
                    Ui.Warn, "Save again", SaveAsync, secondary: ("Read my chats", OpenReaderTabAsync));
            Log($"Done. {summary.Done} chats, {summary.Failed} failed. Backup folder: {_outDir}");
            if (prev is not null)
                Log($"  {linked} unchanged files shared with the previous backup (no extra space used).");
            Log("  Integrity manifest written (manifest.json).");
        }
        catch (Exception ex)
        {
            SetHero("Couldn't finish saving", Ui.PlainError(ex), Ui.Bad, "Try again", SaveAsync);
            Log("ERROR: " + ex.Message);
        }
        _bar.IsVisible = false; _progressWords.IsVisible = false;
        _busy = false;
    }

    private async Task VerifyBackupsAsync()
    {
        if (_backupDir is null)
        {
            _verifyOut.Text = "No backups on this computer yet.";
            _verifyOut.Foreground = Ui.Brush(Ui.Warn);
            return;
        }
        _verifyBtn.IsEnabled = false;
        _verifyOut.Text = "Checking every file…";
        _verifyOut.Foreground = Ui.Brush(Ui.Muted);
        try
        {
            var root = Snapshots.List(Path.GetDirectoryName(_backupDir)).Count > 0
                ? Path.GetDirectoryName(_backupDir)!
                : _backupDir;
            var result = await Task.Run(() => Snapshots.VerifyAll(root));
            _verifyRan = true;
            var good = result.FilesBad == 0;
            _verifyOut.Text = Snapshots.PlainReport(result);
            _verifyOut.Foreground = Ui.Brush(good ? Ui.Good : Ui.Bad);
            foreach (var p in result.Problems) Log("  " + p);
            Log($"Check finished: {result.FilesOk} files OK, {result.FilesBad} problems, {result.Snapshots} backup(s).");
        }
        catch (Exception ex)
        {
            _verifyOut.Text = Ui.PlainError(ex);
            _verifyOut.Foreground = Ui.Brush(Ui.Bad);
        }
        _verifyBtn.Content = "Check again";
        _verifyBtn.IsEnabled = true;
    }

    private void OpenFolder()
    {
        if (!Directory.Exists(_outDir)) return;
        try
        {
            var psi = OperatingSystem.IsWindows()
                ? new System.Diagnostics.ProcessStartInfo("explorer.exe")
                : OperatingSystem.IsMacOS()
                    ? new System.Diagnostics.ProcessStartInfo("/usr/bin/open")
                    : new System.Diagnostics.ProcessStartInfo("xdg-open");
            psi.ArgumentList.Add(_outDir);
            System.Diagnostics.Process.Start(psi);
        }
        catch (Exception ex) { Log("Could not open folder: " + ex.Message); }
    }

    private static string SettingsDir =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "ZaiChatRecovery");

    private static string LastBackupFile => Path.Combine(SettingsDir, "last-backup.txt");

    private static string LastCheckedFile => Path.Combine(SettingsDir, "last-checked.txt");

    /// <summary>The app asks the website only when the user presses a button -
    /// this stamp is how the user sees how old their knowledge is without the
    /// app ever refreshing on its own.</summary>
    private void RememberChecked()
    {
        var stamp = DateTime.Now.ToString("yyyy-MM-dd HH:mm");
        try { Directory.CreateDirectory(SettingsDir); File.WriteAllText(LastCheckedFile, stamp); } catch { }
        _lastChecked.Text = "checked " + stamp;
    }

    private static string LastVersionFile => Path.Combine(SettingsDir, "last-version.txt");

    /// <summary>Called once at startup: was the previous run a different
    /// version? (Also records this one, for the next comparison.)</summary>
    private void CheckUpdatedSinceLastRun()
    {
        try
        {
            var current = typeof(Program).Assembly.GetName().Version?.ToString(3) ?? "";
            var prev = File.Exists(LastVersionFile) ? File.ReadAllText(LastVersionFile).Trim() : "";
            _updatedSinceLastRun = prev.Length > 0 && prev != current;
            Directory.CreateDirectory(SettingsDir);
            File.WriteAllText(LastVersionFile, current);
        }
        catch { }
    }

    /// <summary>One short line under the hero, for a check that found
    /// something worth saying: that it JUST ran, and what it hit. Success
    /// keeps the plain persisted stamp (RememberChecked); every other outcome
    /// gets an honest word - so a re-check that ends on an unchanged screen is
    /// still visibly a check, never a dead button (2026-12-13: with a stale
    /// macOS grant the blocked screen re-rendered identically and the user
    /// read the button as broken).</summary>
    private void CheckedJustNow(string note)
    {
        _lastChecked.Text = $"checked {DateTime.Now:HH:mm} · {note}";
    }

    /// <summary>The outcome in the stamp's own short words.</summary>
    private static string OutcomeNote(Recovery.CheckOutcome o) => o switch
    {
        Recovery.CheckOutcome.AccessBlocked => "still blocked by macOS",
        Recovery.CheckOutcome.RateLimited => "the site is limiting check-ins",
        Recovery.CheckOutcome.Unreachable => "no answer from chat.z.ai",
        Recovery.CheckOutcome.NoWorkingSignIn => "no working sign-in found",
        Recovery.CheckOutcome.PastedSignInRejected => "sign-in not accepted",
        _ => "no saved sign-in found",
    };

    private void LoadLastChecked()
    {
        try
        {
            if (File.Exists(LastCheckedFile))
                _lastChecked.Text = "checked " + File.ReadAllText(LastCheckedFile).Trim();
        }
        catch { }
    }

    private static void RememberBackup(string dir)
    {
        try { Directory.CreateDirectory(SettingsDir); File.WriteAllText(LastBackupFile, dir); } catch { }
    }

    /// <summary>Find a backup made by a previous run: the newest dated snapshot
    /// under Z.ai Backups, the remembered one, or a legacy "Recovered chats"
    /// folder. Enables "Read my chats" and "Check my backups" at startup.</summary>
    private void DetectExistingBackup()
    {
        try
        {
            var latest = Snapshots.Latest();
            if (latest is not null)
            {
                _backupDir = latest;
                Log($"Found your backups: {Snapshots.Root} ({Path.GetFileName(latest)} is the newest)");
                return;
            }
            if (File.Exists(LastBackupFile))
            {
                var dir = File.ReadAllText(LastBackupFile).Trim();
                if (Directory.Exists(dir) && Directory.GetFiles(dir, "*.json").Length > 0)
                {
                    _backupDir = dir;
                    Log($"Found your earlier backup: {dir}");
                    return;
                }
            }
            var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "Recovered chats");
            if (Directory.Exists(root))
            {
                var newest = Directory.GetDirectories(root)
                    .Where(d => Directory.GetFiles(d, "*.json").Length > 0)
                    .OrderByDescending(d => Directory.GetLastWriteTimeUtc(d))
                    .FirstOrDefault();
                if (newest is { } n)
                {
                    _backupDir = n;
                    Log($"Found your earlier backup: {n}");
                }
            }
        }
        catch { }
    }

    private void OpenReader()
    {
        if (_backupDir is null || !Directory.Exists(_backupDir)) return;
        new ReaderWindow(_backupDir).Show(this);   // kept for --open-reader parity
    }
}

// ---------------------------------------------------------------------------
// headless self-test
// ---------------------------------------------------------------------------

internal static class SelfTest
{
    public static int Run()
    {
        var sb = new StringBuilder();
        // Force the native graphics library to load — this is exactly what fails
        // at first launch when native-lib resolution breaks (SkiaSharp crash).
        try
        {
            _ = SkiaSharp.SKImageInfo.Empty;
            sb.AppendLine("skia native init: OK");
        }
        catch (Exception ex)
        {
            sb.AppendLine($"skia native init: FAILED {ex.GetType().Name}: {ex.Message}");
            Write(sb); return 4;
        }
        // A browser folder the OS keeps private must be REPORTED, never thrown.
        // Until v2026.12.25 Firefox's profile listing had no guard, and the whole
        // check died with "Access to the path ... is denied" (the release build's
        // own --selftest caught it). Reproduced here with a folder of our own
        // that nobody may list - so it fails on every OS, not just a Mac with
        // a hidden Firefox.
        {
            var blocked = new List<string>();
            string dir = Path.Combine(Path.GetTempPath(), "zai-selftest-nolist-" + Guid.NewGuid().ToString("N"));
            string verdict;
            try
            {
                Directory.CreateDirectory(dir);
                if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(dir, UnixFileMode.None);
                int found = BrowserMatrix.FirefoxStorage(blocked.Add, dir).Count();
                found += BrowserMatrix.SafariStorage(blocked.Add, dir).Count();
                // Windows has no file mode to remove here: there the check is only "nothing thrown"
                bool ok = found == 0 && (OperatingSystem.IsWindows() || blocked.SequenceEqual(new[] { "Firefox", "Safari" }));
                verdict = ok
                    ? "OK (a browser folder the OS keeps private is reported, not thrown)"
                    : $"FAILED (found {found}, reported blocked: [{string.Join(", ", blocked)}])";
                // and one level down: Safari's root can be listed while a folder
                // inside it cannot - that must be reported too, from the walk
                if (ok && !OperatingSystem.IsWindows())
                {
                    File.SetUnixFileMode(dir, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                    string locked = Path.Combine(dir, "Default", "locked");
                    Directory.CreateDirectory(locked);
                    File.SetUnixFileMode(locked, UnixFileMode.None);
                    var inside = new List<string>();
                    int foundInside = BrowserMatrix.SafariStorage(inside.Add, dir).Count();
                    File.SetUnixFileMode(locked, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                    if (foundInside != 0 || !inside.SequenceEqual(new[] { "Safari" }))
                        verdict = $"FAILED (a folder inside Safari's store that the OS keeps private: found {foundInside}, reported blocked: [{string.Join(", ", inside)}])";
                    else
                        verdict = "OK (a browser folder the OS keeps private is reported, not thrown - at the top and one level down)";
                }
            }
            catch (Exception ex) { verdict = $"FAILED ({ex.GetType().Name}: {ex.Message})"; }
            finally { try { Directory.Delete(dir, true); } catch { } }
            sb.AppendLine("discovery guards: " + verdict);
            if (!verdict.StartsWith("OK", StringComparison.Ordinal)) { Write(sb); return 4; }
        }
        // Safari's store, built the way WebKit built a real one on 2026-12-25
        // (macOS 27.3.1): under WebsiteData/Default a folder named by a hash,
        // an "origin" file naming the site, and every row in the "-wal" sidecar
        // as UTF-16 text that starts on an ODD byte. The scan as it was (UTF-16
        // from byte 0 only) found nothing in that real file; here that is a
        // missing sign-in, so this fails. Three look-alike sites sit next to
        // it: their stores must never be opened, decoy sign-ins included.
        {
            string verdict;
            string dir = Path.Combine(Path.GetTempPath(), "zai-selftest-safari-" + Guid.NewGuid().ToString("N"));
            try
            {
                string def = Path.Combine(dir, "Default");
                foreach (var (site, hash) in new[] { ("evil.example", "AAAA"), ("notchat.z.ai", "BBBB"), ("chat.z.ai.example.com", "CCCC") })
                {
                    string other = Path.Combine(def, hash, hash);
                    Directory.CreateDirectory(Path.Combine(other, "LocalStorage"));
                    File.WriteAllBytes(Path.Combine(other, "origin"), OriginFile("https", site));
                    File.WriteAllBytes(Path.Combine(other, "LocalStorage", "localstorage.sqlite3-wal"), Utf16At(FixtureToken("decoy@" + site), 33));
                }
                string ours = Path.Combine(def, "HASH", "HASH");   // ours: an empty main file, the rows in the sidecar
                Directory.CreateDirectory(Path.Combine(ours, "LocalStorage"));
                File.WriteAllBytes(Path.Combine(def, "salt"), new byte[8]);
                File.WriteAllBytes(Path.Combine(ours, "origin"), OriginFile("https", "chat.z.ai"));
                File.WriteAllBytes(Path.Combine(ours, "LocalStorage", "localstorage.sqlite3"), new byte[4096]);
                File.WriteAllBytes(Path.Combine(ours, "LocalStorage", "localstorage.sqlite3-wal"), Utf16At(FixtureToken("safari-wal@example.invalid"), 33));
                // and the layout of older systems, where the file is named after the site
                Directory.CreateDirectory(Path.Combine(dir, "LocalStorage"));
                File.WriteAllBytes(Path.Combine(dir, "LocalStorage", "https_chat.z.ai_0.localstorage"),
                    Encoding.ASCII.GetBytes("token" + FixtureToken("safari-old@example.invalid") + "\0next"));
                File.WriteAllBytes(Path.Combine(dir, "LocalStorage", "https_chat.z.ai.example.com_0.localstorage"),
                    Encoding.ASCII.GetBytes(FixtureToken("decoy@legacy")));

                var blocked = new List<string>();
                var emails = new List<string>();
                var names = new List<string>();
                foreach (var (path, label) in BrowserMatrix.SafariStorage(blocked.Add, dir))
                {
                    names.Add(label);
                    var found = new List<TokenCandidate>();
                    Recovery.ScanFile(File.ReadAllBytes(path), label, 0, 0, found);
                    emails.AddRange(found.Select(c => c.Email));
                }
                string[] wantNames = { "Safari/https_chat.z.ai_0.localstorage", "Safari/localstorage.sqlite3", "Safari/localstorage.sqlite3-wal" };
                string[] wantMails = { "safari-old@example.invalid", "safari-wal@example.invalid" };
                if (blocked.Count > 0) throw new InvalidOperationException("reported blocked on a folder of our own: " + string.Join(", ", blocked));
                if (!names.OrderBy(n => n, StringComparer.Ordinal).SequenceEqual(wantNames))
                    throw new InvalidOperationException("wrong store files: [" + string.Join(", ", names) + "]");
                if (!emails.OrderBy(e => e, StringComparer.Ordinal).SequenceEqual(wantMails))
                    throw new InvalidOperationException("wrong sign-ins found: [" + string.Join(", ", emails) + "]");
                // the origin check on its own, for names this machine will never have
                if (!BrowserMatrix.NamesChatZai(OriginFile("https", "chat.z.ai"))) throw new InvalidOperationException("chat.z.ai's origin file not recognised");
                if (BrowserMatrix.NamesChatZai(OriginFile("https", "chat.z.ai", 8765))) throw new InvalidOperationException("a non-default port passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("https", "sub.chat.z.ai"))) throw new InvalidOperationException("a subdomain passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("http", "chat.z.ai"))) throw new InvalidOperationException("a plain-http origin passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("http", "chat.z.ai", 0, "chat.z.ai", "https"))) throw new InvalidOperationException("a plain-http page under an https top-level site passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("https", "chat.z.ai", 0, "chat.z.ai", "http"))) throw new InvalidOperationException("an https page under a plain-http top-level site passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("https", "evil.example", 0, "chat.z.ai"))) throw new InvalidOperationException("chat.z.ai as ANOTHER site's top-level site passed");
                if (BrowserMatrix.NamesChatZai(OriginFile("https", "chat.z.ai", 0, "other.example"))) throw new InvalidOperationException("chat.z.ai under another site's top-level site passed (not scanned until a store like that is seen on disk)");
                if (BrowserMatrix.NamesChatZai(new byte[] { 5, 0, 0, 0, 1, 9, 0, 0, 0, 1 })) throw new InvalidOperationException("a truncated origin file passed");
                verdict = "OK (Safari's chat.z.ai store found by its origin file, sidecar rows on an odd byte included; look-alike sites never opened)";
            }
            catch (Exception ex) { verdict = $"FAILED ({ex.GetType().Name}: {ex.Message})"; }
            finally { try { Directory.Delete(dir, true); } catch { } }
            sb.AppendLine("safari store: " + verdict);
            if (!verdict.StartsWith("OK", StringComparison.Ordinal)) { Write(sb); return 4; }
        }
        // Vault feature-parity self-test (SQLite DAG, diffs, Calendar Time Travel,
        // Hybrid FTS5 + Semantic Search, Compression, Cherry-Pick + [S#]/[F#]/[R1]
        // Provenance, SkiaSharp Crop/Rotate/Red-Highlight & Phone QR Pairing)
        {
            var (vaultOk, vaultLine) = VaultSelfTest.RunInlineChecks();
            sb.AppendLine(vaultLine);
            if (!vaultOk) { Write(sb); return 4; }
        }
        try
        {
            var cands = Recovery.FindTokenCandidates();
            sb.AppendLine($"token candidates: {cands.Count}");
            if (Recovery.BlockedBrowsers.Count > 0)
                sb.AppendLine($"ACCESS BLOCKED by the OS for: {string.Join(", ", Recovery.BlockedBrowsers)}. "
                    + "On macOS: System Settings > Privacy & Security > Files & Folders (or Full Disk Access) > switch on ZaiChatRecovery, then relaunch."
                    + (Recovery.BlockedBrowsers.Contains("Safari") ? " Safari's data: Full Disk Access alone." : ""));
            string? working = null;
            foreach (var c in cands.Take(8))
            {
                sb.AppendLine($"  candidate: {c.Email} ({c.Where})");
                if (c.Email.StartsWith("guest-")) continue;
                if (working is null && Recovery.TryUseTokenAsync(c.Token).GetAwaiter().GetResult())
                    working = c.Token;
            }
            if (working is null && cands.Count > 0 && Recovery.TryUseTokenAsync(cands[0].Token).GetAwaiter().GetResult())
                working = cands[0].Token;
            if (working is null)
            {
                sb.AppendLine(Recovery.BlockedBrowsers.Count > 0
                    ? "result: NO VALID TOKEN - outcome AccessBlocked (the OS would not let the app read the browser's saved sign-in)"
                    : $"result: NO VALID TOKEN - outcome {Recovery.Outcome} (last error: {Recovery.LastAuthError})");
                Write(sb); return 2;
            }
            var chats = Recovery.ListAllChatsAsync().GetAwaiter().GetResult();
            sb.AppendLine($"result: OK, account={Recovery.AccountEmail}, chats={chats.Count}");
            Write(sb); return 0;
        }
        catch (Exception ex)
        {
            sb.AppendLine($"result: EXCEPTION {ex.Message}");
            Write(sb); return 3;
        }
    }

    private static void Write(StringBuilder sb)
    {
        string dir = Path.GetTempPath();
        File.WriteAllText(Path.Combine(dir, "zai-selftest.txt"), sb.ToString());
        try { Console.Out.Write(sb.ToString()); } catch { /* WinExe may have no console */ }
    }

    /// <summary>An "origin" file as WebKit writes it: length, a flag byte, the
    /// protocol, length, the flag, the host, the port (0 = the default) - once
    /// for the page's own origin and once for its top-level site.</summary>
    private static byte[] OriginFile(string protocol, string host, int port = 0, string? topHost = null, string? topProtocol = null)
    {
        static byte[] Part(string s) => new[] { (byte)s.Length, (byte)0, (byte)0, (byte)0, (byte)1 }.Concat(Encoding.ASCII.GetBytes(s)).ToArray();
        // the port as WebKit writes it: 00 for the default, 01 and two bytes for any other
        byte[] Port = port == 0 ? new byte[] { 0 } : new byte[] { 1, (byte)port, (byte)(port >> 8) };
        byte[] one = Part(protocol).Concat(Part(host)).Concat(Port).ToArray();
        return one.Concat(topHost is null ? one : Part(topProtocol ?? protocol).Concat(Part(topHost)).Concat(new byte[] { 0 })).ToArray();
    }

    /// <summary><paramref name="text"/> as UTF-16LE, starting at byte
    /// <paramref name="at"/> of an otherwise empty file.</summary>
    private static byte[] Utf16At(string text, int at)
    {
        var b = new byte[at + Encoding.Unicode.GetByteCount(text)];
        Encoding.Unicode.GetBytes(text, 0, text.Length, b, at);
        return b;
    }

    /// <summary>A sign-in shaped like a real one, for files of our own: the
    /// pattern the scan looks for, with an email claim, and valid nowhere.</summary>
    private static string FixtureToken(string email)
    {
        static string Part(string json) => Convert.ToBase64String(Encoding.UTF8.GetBytes(json)).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        return Part("{\"alg\":\"HS256\",\"typ\":\"JWT\"}") + "."
             + Part("{\"email\":\"" + email + "\",\"id\":\"0\"}") + ".c2VsZnRlc3Qtc2lnbmF0dXJlLW5vdC1yZWFs";
    }
}

// ---------------------------------------------------------------------------
// sign-in window self-test - the real machinery against a real browser
// ---------------------------------------------------------------------------

internal static class SignInSelfTest
{
    /// <summary>Headless (or `--visible`): start a temporary browser instance
    /// on chat.z.ai, read the real page, refuse its guest session, stand in
    /// for the user's login, and prove the app notices - then prove the
    /// browser is closed and its temporary profile removed. With
    /// `closeWindow`, stand in for the user closing the window instead, and
    /// require that it is noticed at once. `browserName` names the browser to
    /// test; null takes the app's pick. Nothing here is sent to chat.z.ai
    /// and nothing of the user's everyday browser is touched. Report lands in
    /// %TEMP%/zai-signin-selftest.txt.</summary>
    public static int Run(bool visible, bool closeWindow = false, string? browserName = null)
    {
        string report;
        try { report = SignInBrowser.SelfTestAsync(visible, closeWindow, browserName).GetAwaiter().GetResult(); }
        catch (Exception ex) { report = "result: EXCEPTION " + ex.Message; }
        try { File.WriteAllText(Path.Combine(Path.GetTempPath(), "zai-signin-selftest.txt"), report); } catch { }
        try { Console.Out.Write(report); } catch { /* WinExe may have no console */ }
        return report.Contains("result: OK") ? 0 : report.Contains("NO BROWSER") ? 2 : 4;
    }
}

// ---------------------------------------------------------------------------
// headless brief-builder test - pure offline, safe to run anywhere
// ---------------------------------------------------------------------------

internal static class BriefSelfTest
{
    /// <summary>Synthetic 401-message chat through every brief depth. Checks
    /// the token contract: the brief is smaller than the transcript, user
    /// intent and open questions survive, the final answer and code fences are
    /// present, the attachment manifest flags missing files, and multi-chat
    /// merges keep every source chat.</summary>
    public static int Run()
    {
        var sb = new StringBuilder();
        try
        {
            // Realistic long chat: code fences in roughly 1 of 5 assistant
            // replies (all-fence chats make Standard ≈ transcript by design -
            // nothing but thinking and empty replies is droppable there; that
            // is what Brief depth is for).
            var msgs = new List<MessageView>();
            for (int i = 0; i < 400; i++)
            {
                bool user = i % 2 == 0;
                string text = user
                    ? $"question {i}: how do I scale the importer?"
                    : $"answer {i}. " + string.Join(" ", Enumerable.Range(0, 30).Select(k => $"the importer handles batch {i}-{k} with retries.")) +
                      (i % 10 == 1 ? $"\n```python\ndef step_{i}():\n    return {i}\n```" : "");
                msgs.Add(new MessageView(
                    user ? "USER" : "ASSISTANT",
                    $"2026-10-0{i % 10} 12:3{i % 10}",
                    text,
                    user ? "" : "deliberating about step " + i,
                    "", new List<AttachmentView>()));
            }
            msgs.Add(new MessageView("USER", "2026-10-10 09:00", "Can you also model the annual discount?", "", "",
                new List<AttachmentView>
                {
                    new("file", "attachments/a1b2c3d4/001_model.xlsx", "model.xlsx", 2_200_000, false),
                    new("image", null, "chart.png", 0, true),
                }));
            var src = new BriefBuilder.ChatSource("Q4 pricing redesign", "2026-10-10 09:00", msgs);
            int transcriptTokens = BriefBuilder.EstimateTokens(
                string.Join("", msgs.Select(m => m.Text + m.Thinking)));

            foreach (var (depth, name) in new[] { (BriefDepth.Brief, "brief"), (BriefDepth.Standard, "standard"), (BriefDepth.Full, "full") })
            {
                var text = BriefBuilder.Build(new[] { src }, depth);
                int tokens = BriefBuilder.EstimateTokens(text);
                sb.AppendLine($"{name}: {text.Length:N0} chars, ~{tokens:N0} tokens (transcript ~{transcriptTokens:N0})");
                if (depth != BriefDepth.Full && tokens >= transcriptTokens)
                    throw new InvalidOperationException($"{name} depth is not lighter than the transcript");
                if (depth == BriefDepth.Brief && tokens >= transcriptTokens / 2)
                    throw new InvalidOperationException($"brief depth is not at least 2x lighter ({tokens} vs {transcriptTokens})");
                if (!text.Contains("annual discount"))
                    throw new InvalidOperationException("user intent / open question lost at " + name);
                if (!text.Contains("no reply yet"))
                    throw new InvalidOperationException("open-threads section missing at " + name);
                if (depth != BriefDepth.Full && !text.Contains("answer 399"))
                    throw new InvalidOperationException("final answer content missing at " + name);
                if (depth == BriefDepth.Brief && !text.Contains("def step_391"))
                    throw new InvalidOperationException("code in play (latest fences) missing at brief depth");
                if (depth == BriefDepth.Brief && !text.Contains("model.xlsx"))
                    throw new InvalidOperationException("attachment manifest missing at brief depth");
                if (depth == BriefDepth.Brief && !text.Contains("missing"))
                    throw new InvalidOperationException("missing-file flag missing at brief depth");
                if (depth == BriefDepth.Brief && !text.Contains("most recent of"))
                    throw new InvalidOperationException("fence-budget disclosure missing at brief depth");
            }

            var two = BriefBuilder.Build(new[]
            {
                src,
                new BriefBuilder.ChatSource("Second chat", "2026-10-11 10:00", msgs.Take(4).ToList()),
            }, BriefDepth.Brief);
            if (!two.Contains("Second chat")) throw new InvalidOperationException("multi-chat merge lost a chat");
            if (!two.Contains("chat |")) throw new InvalidOperationException("multi-chat manifest lacks the chat column");
            sb.AppendLine("multi-chat merge: OK");
            sb.AppendLine("result: OK");
            Write(sb); return 0;
        }
        catch (Exception ex)
        {
            sb.AppendLine($"result: FAILED {ex.Message}");
            Write(sb); return 4;
        }
    }

    private static void Write(StringBuilder sb)
    {
        string dir = Path.GetTempPath();
        File.WriteAllText(Path.Combine(dir, "zai-brief-selftest.txt"), sb.ToString());
        try { Console.Out.Write(sb.ToString()); } catch { /* WinExe may have no console */ }
    }
}
