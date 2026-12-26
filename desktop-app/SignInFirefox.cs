// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Firefox over WebDriver BiDi. Firefox has no DevTools protocol any more
// (Mozilla took its CDP support out in Firefox 141), so this is one WebSocket
// for the whole session: list the open tabs, read the one expression in one
// of them, close the browser. Everything here was probed on Firefox 162.0.2
// / macOS 27.3.1 (TECHNICAL_NOTES §20); the two things that differ from
// Chromium are noted where they happen.

using System.Diagnostics;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal sealed class FirefoxSignIn : ISignInChannel
{
    private readonly SignInBrowser.Browser _browser;
    private Process? _proc;
    private ChannelSocket? _session;
    private string _profile = "";
    private int _port, _nextId;

    public FirefoxSignIn(SignInBrowser.Browser browser) => _browser = browser;

    public async Task StartAsync(string profile, string url, bool headless, Action<string>? trace, CancellationToken ct)
    {
        _profile = profile;
        _port = ChannelSocket.FreePort();
        var args = new List<string>
        {
            "--no-remote",   // a new instance that is nobody else's, never the user's own
            "--profile", profile,
            $"--remote-debugging-port={_port}",
        };
        if (headless) args.Add("--headless");
        args.Add(url);
        _proc = SignInLaunch.Start(_browser, args);
        var openDeadline = DateTime.UtcNow.AddSeconds(30);
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            _session = await OpenSessionAsync();
            if (_session is not null) break;
            if (_proc is { HasExited: true })
                throw new InvalidOperationException($"{_browser.Name} did not open a sign-in window (it closed right away).");
            if (DateTime.UtcNow > openDeadline)
                throw new InvalidOperationException($"{_browser.Name} did not open a sign-in window.");
            await Task.Delay(400, ct);
        }
        trace?.Invoke($"channel up on 127.0.0.1:{_port}");
    }

    /// <summary>The BiDi socket, with a session started on it. Null while
    /// Firefox is still starting (nothing listening yet) - the caller waits
    /// and asks again. Firefox 141+ answers ONLY here: /json/version and
    /// /json/list, the DevTools way in, are 404.</summary>
    private async Task<ChannelSocket?> OpenSessionAsync()
    {
        ChannelSocket? s = null;
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
            s = await ChannelSocket.ConnectAsync(new Uri($"ws://127.0.0.1:{_port}/session"), cts.Token);
            var reply = await s.CallAsync(1, JsonSerializer.Serialize(new { id = 1, method = "session.new", @params = new { capabilities = new { } } }), cts.Token);
            if (reply is { ValueKind: JsonValueKind.Object } r && Str(r, "type") == "success")
            {
                _nextId = 1;
                return s;
            }
        }
        catch { }
        s?.Dispose();
        return null;
    }

    public async Task<List<SignInPage>?> PagesAsync(CancellationToken ct)
    {
        var reply = await SendAsync("browsingContext.getTree", new { }, ct);
        if (reply is null) return null;   // the channel is gone (the browser quit)
        var pages = new List<SignInPage>();
        // top-level contexts are the tabs; their children are iframes
        if (reply.Value.TryGetProperty("result", out var r) && r.TryGetProperty("contexts", out var tree) && tree.ValueKind == JsonValueKind.Array)
            foreach (var c in tree.EnumerateArray())
                if (Str(c, "context") is { } id)
                    pages.Add(new SignInPage(Str(c, "url") ?? "", id));
        return pages;
    }

    public async Task<bool> FrontAsync(SignInPage page, CancellationToken ct) =>
        await SendAsync("browsingContext.activate", new { context = page.Handle }, ct) is not null;

    /// <summary>The reply is a Russian doll, like the DevTools one:
    /// {type:"success", result:{type:"success", realm, result:{type,value}}}
    /// - the outer type says the command went through, the inner type says
    /// the evaluation returned (or threw: "exception"), and the value sits
    /// one level further in. The first version read the value one level too
    /// high, so every read came back "unreadable"; the self-test caught it
    /// on its first run, with the replies printed.</summary>
    public async Task<string?> EvaluateAsync(SignInPage page, string expression, CancellationToken ct)
    {
        var reply = await SendAsync("script.evaluate",
            new { expression, target = new { context = page.Handle }, awaitPromise = false }, ct);
        return reply is { ValueKind: JsonValueKind.Object } r
            && r.TryGetProperty("result", out var evaluation) && Str(evaluation, "type") == "success"
            && evaluation.TryGetProperty("result", out var value) && Str(value, "type") == "string" ? Str(value, "value") : null;
    }

    public async Task ClosePageAsync(SignInPage page, CancellationToken ct) =>
        await SendAsync("browsingContext.close", new { context = page.Handle }, ct);

    public async Task OpenAsync(string url, CancellationToken ct)
    {
        var made = await SendAsync("browsingContext.create", new { type = "tab" }, ct);
        if (made is { ValueKind: JsonValueKind.Object } m
            && m.TryGetProperty("result", out var r) && Str(r, "context") is { } id)
            await SendAsync("browsingContext.navigate", new { context = id, url, wait = "interactive" }, ct);
    }

    /// <summary>The browser quits through its channel - what closing its last
    /// window does on Windows and Linux. The self-test's stand-in for the
    /// user closing the window: asked to close its last TAB, Firefox does
    /// nothing at all. Firefox quits on this within a second of the client
    /// hanging up (measured: 0.3 s on macOS 27.3 / Firefox 162), so the
    /// channel disappears and the capture loop reads "the browser quit".</summary>
    internal async Task QuitAsync() => await SendAsync("browser.close", new { }, CancellationToken.None);

    public async Task CloseAsync()
    {
        // the protocol's own way: browser.close. Firefox quits on it once the
        // client hangs up (measured: 0.3 s on macOS 27.3 / Firefox 162), so
        // the socket is dropped right after.
        try { await QuitAsync(); } catch { }
        _session?.Dispose();
        _session = null;
        // ... and make sure the process is gone, for the day browser.close
        // does not do it (a browser that stopped answering): by handle where
        // this app has one, else by the one thing only that instance carries
        // - the temporary profile's name. A safety net; with browser.close
        // working there is nothing left for it to end.
        if (_proc is not null)
        {
            SignInLaunch.End(_proc, graceMs: 2000);
            _proc = null;
        }
        else
            await SignInLaunch.EndByProfileAsync(SignInLaunch.KeyOf(_profile));
        for (int i = 0; i < 20 && await ChannelSocket.IsListeningAsync(_port); i++)
            await Task.Delay(250);
    }

    public void Dispose()
    {
        _session?.Dispose();
        _session = null;
    }

    /// <summary>One BiDi command on the session's socket. Null when the
    /// socket is gone, nothing came in time, or Firefox answered with an
    /// error - the caller reads all three as "not available just now".</summary>
    private async Task<JsonElement?> SendAsync(string method, object @params, CancellationToken ct)
    {
        var s = _session;
        if (s is null || !s.IsOpen) return null;
        int id = Interlocked.Increment(ref _nextId);
        var reply = await s.CallAsync(id, JsonSerializer.Serialize(new { id, method, @params }), ct);
        Remember(method, reply);
        return reply is { ValueKind: JsonValueKind.Object } r && Str(r, "type") != "error" ? r : null;
    }

    // the last few replies, for the self-test to print when a read keeps
    // failing: which command, and what came back (values redacted - a
    // successful read carries the sign-in itself)
    private static readonly Queue<string> Recent = new();
    internal static string RecentReplies => string.Join("  |  ", Recent);

    private static void Remember(string method, JsonElement? reply)
    {
        string text = method + " -> " + (reply is null ? "(no reply)"
            : System.Text.RegularExpressions.Regex.Replace(reply.Value.GetRawText(), "\"value\":\"[^\"]*\"", "\"value\":\"...\""));
        lock (Recent)
        {
            Recent.Enqueue(text.Length > 230 ? text[..230] + "…" : text);
            while (Recent.Count > 6) Recent.Dequeue();
        }
    }

    private static string? Str(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : null;
}
