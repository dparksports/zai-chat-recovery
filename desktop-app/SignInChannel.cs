// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// What the capture loop needs from the browser that hosts the sign-in
// window - and nothing more. Chromium browsers speak the DevTools protocol
// (one short socket per call to a page), Firefox speaks WebDriver BiDi (one
// socket for the whole session); the loop, its boundaries and its self-test
// are written once, against this.
//
// Two rules hold for every implementation:
//   - only the pages the loop hands back are ever touched, and only with the
//     one expression it asks for;
//   - nothing is ever started, read or ended except the instance this app
//     launched on its own temporary profile.

using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal enum Engine { Chromium, Firefox }

/// <summary>One page the browser has open, as far as the loop is concerned:
/// where it is, and how to reach it (a DevTools socket for Chromium, a BiDi
/// context id for Firefox).</summary>
internal sealed record SignInPage(string Url, string Handle);

internal interface ISignInChannel : IDisposable
{
    /// <summary>Start the browser on that profile, at that URL, and wait
    /// until it answers. Throws with a plain reason when it never does.</summary>
    Task StartAsync(string profile, string url, bool headless, Action<string>? trace, CancellationToken ct);

    /// <summary>Every top-level page open right now, or null when the browser
    /// itself is gone (its channel disappeared).</summary>
    Task<List<SignInPage>?> PagesAsync(CancellationToken ct);

    /// <summary>Put that page in front. False when it could not be done just
    /// now - the caller does not retry on purpose.</summary>
    Task<bool> FrontAsync(SignInPage page, CancellationToken ct);

    /// <summary>The string value of that expression in that page; null when it
    /// cannot be read just now (mid-navigation, an exception, not a string) -
    /// the caller simply tries again on its next pass.</summary>
    Task<string?> EvaluateAsync(SignInPage page, string expression, CancellationToken ct);

    /// <summary>Close that page. Only the self-test uses it, to stand in for
    /// the user closing the window.</summary>
    Task ClosePageAsync(SignInPage page, CancellationToken ct);

    /// <summary>Open that URL in a new tab - only when chat.z.ai was never
    /// shown at all.</summary>
    Task OpenAsync(string url, CancellationToken ct);

    /// <summary>End the browser: through its channel where that works, then
    /// make sure the process this app started is gone, so its temporary
    /// profile can be deleted.</summary>
    Task CloseAsync();
}

/// <summary>How a browser is started for the sign-in window, and how the one
/// this app started is told apart from every other process on the machine.</summary>
internal static class SignInLaunch
{
    /// <summary>Starts the browser with those arguments. On macOS it goes
    /// through LaunchServices (`open`) so the window comes to the front as its
    /// own app and so the browser is its own process, not this app's child:
    /// the returned process is then null (see <see cref="EndByProfileAsync"/>).
    /// Elsewhere the browser is started directly and can be stopped by handle.</summary>
    public static Process? Start(SignInBrowser.Browser browser, IEnumerable<string> args)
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

    /// <summary>Stop a browser by handle if it did not go by itself: a short
    /// grace period first, then the whole process tree.</summary>
    public static void End(Process? proc, int graceMs = 6000)
    {
        if (proc is null) return;
        try { if (!proc.WaitForExit(graceMs)) proc.Kill(entireProcessTree: true); }
        catch { }
        proc.Dispose();
    }

    /// <summary>The key that only the instance this app started carries: the
    /// name of its temporary profile, on its command line.</summary>
    public static string KeyOf(string profile) => Path.GetFileName(profile.TrimEnd('/', '\\'));

    /// <summary>Every process whose command line carries that key. Nothing
    /// else on the machine has it - the name is a fresh guid - so this can
    /// only ever find the browser this app started on that profile.</summary>
    public static List<int> ProcessesCarrying(string key)
    {
        if (OperatingSystem.IsWindows()) return new List<int>();
        try
        {
            var psi = new ProcessStartInfo("/usr/bin/pgrep") { ArgumentList = { "-f", key }, RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true };
            using var p = Process.Start(psi);
            if (p is null) return new List<int>();
            string text = p.StandardOutput.ReadToEnd();
            if (!p.WaitForExit(3000)) { try { p.Kill(); } catch { } }
            return text.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => int.TryParse(l.Trim(), out var id) ? id : 0).Where(id => id > 0).ToList();
        }
        catch { return new List<int>(); }
    }

    [DllImport("libc")]
    private static extern int kill(int pid, int sig);

    /// <summary>End the processes that carry that key: a normal termination
    /// signal first (a browser shuts down in well under a second), then the
    /// forced one for whatever is left. Returns once they are gone - or were
    /// not found in the first place.</summary>
    public static async Task EndByProfileAsync(string key)
    {
        for (int round = 0; round < 2 && ProcessesCarrying(key).Count > 0; round++)
        {
            foreach (var pid in ProcessesCarrying(key))
                try { kill(pid, round == 0 ? 15 : 9); } catch { }
            for (int i = 0; i < 30 && ProcessesCarrying(key).Count > 0; i++)
                await Task.Delay(100);
        }
    }
}

/// <summary>A WebSocket to the browser's automation channel - what the
/// developer console uses. .NET's client sends no Origin header, which is
/// the only kind of client both browsers accept by default.</summary>
internal sealed class ChannelSocket : IDisposable
{
    private readonly ClientWebSocket _ws = new();
    public bool IsOpen => _ws.State == WebSocketState.Open;

    public static async Task<ChannelSocket> ConnectAsync(Uri uri, CancellationToken ct)
    {
        var s = new ChannelSocket();
        try { await s._ws.ConnectAsync(uri, ct); return s; }
        catch { s.Dispose(); throw; }
    }

    public Task SendAsync(string json, CancellationToken ct) =>
        _ws.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, ct);

    /// <summary>The next whole message, or null when the socket is gone
    /// (closed by the browser, reset, or nothing came in time). Null means
    /// "not available just now": the caller tries again on its next pass.</summary>
    public async Task<JsonElement?> ReceiveAsync(CancellationToken ct, TimeSpan? limit = null)
    {
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(limit ?? TimeSpan.FromSeconds(8));
            var buffer = new byte[16 * 1024];
            using var received = new MemoryStream();
            WebSocketReceiveResult chunk;
            do
            {
                chunk = await _ws.ReceiveAsync(new ArraySegment<byte>(buffer), cts.Token);
                if (chunk.MessageType == WebSocketMessageType.Close) return null;
                received.Write(buffer, 0, chunk.Count);
            } while (!chunk.EndOfMessage);
            using var doc = JsonDocument.Parse(received.ToArray());
            return doc.RootElement.Clone();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { return null; }
    }

    /// <summary>Send, then wait for the reply that carries that id - anything
    /// else that arrives first (an event) is skipped. Null when nothing came
    /// back in time or the socket is gone.</summary>
    public async Task<JsonElement?> CallAsync(int id, string json, CancellationToken ct, TimeSpan? limit = null)
    {
        if (!IsOpen) return null;
        try { await SendAsync(json, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { return null; }
        while (IsOpen)
        {
            var m = await ReceiveAsync(ct, limit);
            // the reply to this call (not an event: those carry no id)
            if (m is { ValueKind: JsonValueKind.Object } r
                && r.TryGetProperty("id", out var mid) && mid.ValueKind == JsonValueKind.Number && mid.GetInt32() == id)
                return r;
            if (m is null) return null;
        }
        return null;
    }

    public void Dispose() { try { _ws.Dispose(); } catch { } }

    /// <summary>A free loopback port, to ask the browser to listen on.</summary>
    public static int FreePort()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    /// <summary>Is anything still listening on that loopback port?</summary>
    public static async Task<bool> IsListeningAsync(int port)
    {
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(800));
            using var c = new TcpClient();
            await c.ConnectAsync(IPAddress.Loopback, port, cts.Token);
            return true;
        }
        catch { return false; }
    }
}
