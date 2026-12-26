// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Sign-in window - what the app shows while it waits. The sign-in itself is
// read by SignInBrowser from a browser window the app opened; this dialog only
// says what to do there and what it is waiting for. The sign-in lives in
// memory for the session only: never written to disk, and sent to chat.z.ai
// alone (auth is host-scoped) - exactly like a sign-in the app discovered
// itself. Closing this dialog closes the browser window and removes its
// temporary profile.
//
// When more than one browser on this machine can host the window, the dialog
// says which one opened and offers the others under "Use a different browser":
// picking one trades the open window for that browser's, here and next time
// (2026-12-25 - until then it was Brave whenever Brave was installed).

using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;

namespace ZaiChatRecovery.Desktop;

internal sealed class SignInDialog : Window
{
    private CancellationTokenSource _cts = new();
    private readonly TaskCompletionSource<string?> _tcs = new();
    private readonly TextBlock _headline = Ui.Txt("", Ui.BodyL, Ui.Text);
    private readonly TextBlock _status = new()
    {
        FontSize = Ui.Body, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Accent),
    };
    private readonly Button _cancel = Ui.Secondary("Cancel");
    private readonly Button _pick = new() { Content = "Use a different browser", VerticalAlignment = VerticalAlignment.Center };

    /// <summary>The browser in use: a name the user picked, or null for the
    /// app's choice (this computer's default browser, else the first installed).</summary>
    private string? _browserName;
    /// <summary>The name of the window actually open right now.</summary>
    private string? _openName;
    private bool _running, _switching, _closed;

    /// <summary>What the dialog is showing (the UI smoke reads it).</summary>
    internal string StatusText => _status.Text ?? "";

    /// <summary>The browsers "Use a different browser" offers, in menu order.</summary>
    internal string[] Choices { get; private set; } = Array.Empty<string>();

    /// <summary>What was opened and how it ended, newest last (the UI smoke reads it).</summary>
    internal readonly List<string> Trail = new();

    /// <summary>True once a pick traded the open window for another browser's.</summary>
    internal bool Switched { get; private set; }

    /// <summary>Headline and status a few seconds after that trade.</summary>
    internal string AfterSwitch { get; private set; } = "";

    private SignInDialog(string? browserName)
    {
        _browserName = browserName;
        Title = "Sign in to chat.z.ai";
        Width = Math.Round(640 * Ui.Scale);
        MinWidth = 480;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 10 };
        sp.Children.Add(_headline);
        sp.Children.Add(_status);
        sp.Children.Add(Ui.Txt(
            "Your password goes only into chat.z.ai's own page - never into this app. "
            + "The window closes by itself when you are done.", Ui.Meta, Ui.Muted));
        _cancel.HorizontalAlignment = HorizontalAlignment.Left;
        var row = new Grid { ColumnDefinitions = new("*, Auto") };
        row.Children.Add(_cancel);
        // only when there is a choice to offer
        if (SignInBrowser.Installed().Count > 1)
        {
            Ui.StyleQuiet(_pick);
            ToolTip.SetTip(_pick, "The window can open in any of these browsers. Your pick is remembered.");
            row.Children.Add(_pick);
            Grid.SetColumn(_pick, 1);
        }
        sp.Children.Add(row);
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };

        _cancel.Click += (_, _) => Close(null);
        KeyDown += (_, e) => { if (e.Key == Key.Escape) Close(null); };
        // Cancel, Escape, the close button, success: every way out stops the
        // sign-in window and removes its temporary profile
        Closed += (_, _) => { _closed = true; _tcs.TrySetResult(null); _cts.Cancel(); };
        Opened += (_, _) => Begin();
    }

    /// <summary>Open the sign-in window of the browser in use and wait for
    /// it: what the dialog does when it opens, and again after a pick.</summary>
    private void Begin()
    {
        bool afterAPick = _switching;
        _switching = false;
        _cts = new CancellationTokenSource();
        _openName = _browserName ?? SignInBrowser.FindBrowser()?.Name ?? "browser";
        _headline.Text = $"A {_openName} window just opened. Sign in there with the account whose chats you want.";
        _status.Text = $"Opening the {_openName} window…";
        _cancel.Content = "Cancel";
        BuildMenu();
        if (_closed) return;   // closed while a pick was being traded: open nothing new
        if (afterAPick)
        {
            Switched = true;
            DispatcherTimer.RunOnce(() => AfterSwitch = $"{_headline.Text} | {_status.Text}", TimeSpan.FromSeconds(6));
        }
        RunAsync();
    }

    private async void RunAsync()
    {
        _running = true;
        SignInBrowser.Result result;
        string? name = _browserName;   // this run's browser, fixed here: a pick changes the field, not the run
        Trail.Add("open " + (_openName ?? "?"));
        try
        {
            result = await Task.Run(() => SignInBrowser.CaptureSignInAsync(
                s => Dispatcher.UIThread.Post(() => _status.Text = s), _cts.Token, browserName: name));
        }
        catch (OperationCanceledException) { result = new(null, "Cancelled.", false); }
        catch (Exception ex) { result = new(null, "The sign-in window could not be opened. " + ex.Message, false); }
        _running = false;
        Trail.Add($"{_openName}: {result.Message}");
        // a browser was picked while this ran: this run is not the answer.
        // Its window is already closed (the capture cleans up before it
        // returns), so the next one can open now - unless the dialog was
        // closed meanwhile (the pick, then Cancel at once): then Begin opens
        // nothing, and no window is left behind.
        if (_switching) { Begin(); return; }

        if (result.Token is { Length: > 0 })
        {
            _tcs.TrySetResult(result.Token);
            Close(result.Token);
            return;
        }
        _status.Text = result.Message;
        _cancel.Content = "Close";
    }

    /// <summary>The menu on "Use a different browser": every browser that can
    /// host the window, the one open now ticked; and the way back to
    /// automatic, once a pick is remembered.</summary>
    private void BuildMenu()
    {
        var installed = SignInBrowser.Installed().OrderBy(b => SignInBrowser.Rank(b.Name)).ToList();
        Choices = installed.Select(b => b.Name).ToArray();
        if (installed.Count < 2) return;
        var menu = new MenuFlyout { Placement = PlacementMode.Top };
        foreach (var b in installed)
        {
            string pick = b.Name;
            var item = new MenuItem { Header = (pick == _openName ? "✓  " : "") + pick };
            item.Click += (_, _) => SwitchTo(pick);
            menu.Items.Add(item);
        }
        if (SignInBrowser.Remembered() is not null)
        {
            var automatic = new MenuItem { Header = "Follow this computer's default browser" };
            automatic.Click += (_, _) => SwitchTo(null);
            menu.Items.Add(new Separator());
            menu.Items.Add(automatic);
        }
        _pick.Flyout = menu;
    }

    /// <summary>Trade the window that is open for that browser's - in this
    /// same dialog, so it stays one press - and remember the pick. Null means
    /// back to automatic.</summary>
    internal void SwitchTo(string? name)
    {
        string? resolved = name ?? SignInBrowser.FindBrowser()?.Name;
        SignInBrowser.Remember(name);
        if (resolved == _openName)
        {
            BuildMenu();   // same browser as the open window: only the ticks move
            return;
        }
        _browserName = name;
        _switching = true;
        if (_running) _cts.Cancel();   // ends the open capture; RunAsync then calls Begin()
        else Begin();
    }

    /// <summary>Show the dialog and run the sign-in window. Returns the
    /// sign-in, or null when the user cancels or nothing was signed in.</summary>
    public static async Task<string?> PickAsync(Window? owner)
    {
        var dlg = new SignInDialog(null);
        if (owner is null)
        {
            dlg.Show();
            return await dlg._tcs.Task;
        }
        return await dlg.ShowDialog<string?>(owner);
    }

    /// <summary>UI smoke of the real dialog against a real browser window:
    /// opens it, lets it get as far as the live status line, then closes it
    /// exactly as Cancel does. Returns what was on screen; the caller checks
    /// that the browser went away and its temporary profile removed. With
    /// `switchTo`, the pick menu's own action runs first: the open window is
    /// traded for that browser's, in the same dialog.</summary>
    public static async Task<string> SmokeAsync(Window owner, string? switchTo = null)
    {
        var dlg = new SignInDialog(null);
        if (switchTo is not null)
        {
            DispatcherTimer.RunOnce(() => { try { dlg.SwitchTo(switchTo); } catch { } }, TimeSpan.FromSeconds(7));
            DispatcherTimer.RunOnce(() => { try { dlg.Close(); } catch { } }, TimeSpan.FromSeconds(17));
        }
        else
            DispatcherTimer.RunOnce(() => { try { dlg.Close(); } catch { } }, TimeSpan.FromSeconds(8));
        string? token = await dlg.ShowDialog<string?>(owner);
        return $"status=\"{dlg.StatusText}\" token={(token is null ? "none" : "CAPTURED - should not happen")}"
             + $" choices=[{string.Join(",", dlg.Choices)}] trail=[{string.Join(" / ", dlg.Trail)}]"
             + (switchTo is null ? "" : $" switched={dlg.Switched} after-switch=\"{dlg.AfterSwitch}\"");
    }
}
