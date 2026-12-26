// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// The Chromium family - Brave, Chrome, Edge, Chromium - over the DevTools
// protocol: an HTTP list of what is open, and one short-lived WebSocket per
// call to a page. This is the sign-in window as it has worked since
// v2026.12.19 (TECHNICAL_NOTES §15), moved behind ISignInChannel unchanged.

using System.Diagnostics;
using System.Text.Json;

namespace ZaiChatRecovery.Desktop;

internal sealed class ChromiumSignIn : ISignInChannel
{
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(3) };
    private readonly SignInBrowser.Browser _browser;
    private Process? _proc;
    private int _port;

    public ChromiumSignIn(SignInBrowser.Browser browser) => _browser = browser;

    public async Task StartAsync(string profile, string url, bool headless, Action<string>? trace, CancellationToken ct)
    {
        _port = ChannelSocket.FreePort();
        var args = new List<string>
        {
            $"--remote-debugging-port={_port}",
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
        args.Add(url);
        _proc = SignInLaunch.Start(_browser, args);
        var openDeadline = DateTime.UtcNow.AddSeconds(30);
        while (await GetJsonAsync($"http://127.0.0.1:{_port}/json/version") is null)
        {
            ct.ThrowIfCancellationRequested();
            if (_proc is { HasExited: true })
                throw new InvalidOperationException($"{_browser.Name} did not open a sign-in window (it closed right away).");
            if (DateTime.UtcNow > openDeadline)
                throw new InvalidOperationException($"{_browser.Name} did not open a sign-in window.");
            await Task.Delay(400, ct);
        }
        trace?.Invoke($"channel up on 127.0.0.1:{_port}");
    }

    public async Task<List<SignInPage>?> PagesAsync(CancellationToken ct)
    {
        var list = await GetJsonAsync($"http://127.0.0.1:{_port}/json/list");
        // not a list: the channel is gone (the browser quit)
        if (list is not JsonElement e || e.ValueKind != JsonValueKind.Array) return null;
        var pages = new List<SignInPage>();
        foreach (var t in e.EnumerateArray())
        {
            string? ws = Str(t, "webSocketDebuggerUrl");
            if (Str(t, "type") != "page" || ws is null) continue;
            pages.Add(new SignInPage(Str(t, "url") ?? "", ws));
        }
        return pages;
    }

    public async Task<bool> FrontAsync(SignInPage page, CancellationToken ct) =>
        await OnceAsync(page.Handle, JsonSerializer.Serialize(new { id = 1, method = "Page.bringToFront", @params = new { } }), ct) is not null;

    /// <summary>Evaluate one expression in that page and return its string
    /// value - the same thing the developer console does with
    /// localStorage.token. The reply is {result:{result:{type,value}}} (a
    /// "remote object"); anything that is not a string - an exception while
    /// the document is still initializing, a non-string value - reads as
    /// "not available just now", and the caller tries again next pass.</summary>
    public async Task<string?> EvaluateAsync(SignInPage page, string expression, CancellationToken ct)
    {
        var reply = await OnceAsync(page.Handle,
            JsonSerializer.Serialize(new { id = 1, method = "Runtime.evaluate", @params = new { expression, returnByValue = true } }), ct);
        return reply is { ValueKind: JsonValueKind.Object } r
            && r.TryGetProperty("result", out var outer) && outer.ValueKind == JsonValueKind.Object
            && outer.TryGetProperty("result", out var remote) && remote.ValueKind == JsonValueKind.Object
            && remote.TryGetProperty("value", out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() : null;
    }

    public async Task ClosePageAsync(SignInPage page, CancellationToken ct) =>
        await OnceAsync(page.Handle, JsonSerializer.Serialize(new { id = 1, method = "Page.close", @params = new { } }), ct);

    /// <summary>Chromium opens the URL when asked through its HTTP side
    /// (PUT /json/new?url). Only used when chat.z.ai was never shown at all.</summary>
    public async Task OpenAsync(string url, CancellationToken ct)
    {
        try { using var _ = await Http.PutAsync($"http://127.0.0.1:{_port}/json/new?{url}", new StringContent("")); }
        catch { }
    }

    /// <summary>Close the temporary instance through its own channel (never
    /// the user's everyday browser, which has no channel), then make sure the
    /// profile files are released before they are deleted.</summary>
    public async Task CloseAsync()
    {
        var versionUrl = $"http://127.0.0.1:{_port}/json/version";
        try
        {
            if (await GetJsonAsync(versionUrl) is { } v
                && v.TryGetProperty("webSocketDebuggerUrl", out var ws) && ws.ValueKind == JsonValueKind.String)
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                using var sock = await ChannelSocket.ConnectAsync(new Uri(ws.GetString()!), cts.Token);
                await sock.SendAsync("{\"id\":1,\"method\":\"Browser.close\"}", cts.Token);
                await Task.Delay(300);   // the browser closes the socket on its way out
            }
        }
        catch { }
        SignInLaunch.End(_proc);
        _proc = null;
        for (int i = 0; i < 20 && await GetJsonAsync(versionUrl) is not null; i++)
            await Task.Delay(250);
    }

    public void Dispose() { }

    /// <summary>One call to one page over the browser's automation channel.
    /// Null whenever the page cannot be reached just now (mid-navigation,
    /// socket reset, error reply) - the caller simply tries again on its next
    /// pass.</summary>
    private static async Task<JsonElement?> OnceAsync(string wsUrl, string json, CancellationToken ct)
    {
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(8));
            using var ws = await ChannelSocket.ConnectAsync(new Uri(wsUrl), cts.Token);
            return await ws.CallAsync(1, json, cts.Token);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { return null; }
    }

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

    private static string? Str(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : null;
}
