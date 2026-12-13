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

using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;

namespace ZaiChatRecovery.Desktop;

internal sealed class SignInDialog : Window
{
    private readonly CancellationTokenSource _cts = new();
    private readonly TaskCompletionSource<string?> _tcs = new();
    private readonly TextBlock _status = new()
    {
        FontSize = Ui.Body, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Accent),
    };
    private readonly Button _cancel = Ui.Secondary("Cancel");

    /// <summary>What the dialog is showing (the UI smoke reads it).</summary>
    internal string StatusText => _status.Text ?? "";

    private SignInDialog(string browserName)
    {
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
        sp.Children.Add(Ui.Txt(
            $"A {browserName} window just opened. Sign in there with the account whose chats you want.",
            Ui.BodyL, Ui.Text));
        sp.Children.Add(_status);
        sp.Children.Add(Ui.Txt(
            "Your password goes only into chat.z.ai's own page - never into this app. "
            + "The window closes by itself when you are done.", Ui.Meta, Ui.Muted));
        _cancel.HorizontalAlignment = HorizontalAlignment.Left;
        sp.Children.Add(_cancel);
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };

        _cancel.Click += (_, _) => Close(null);
        KeyDown += (_, e) => { if (e.Key == Key.Escape) Close(null); };
        // Cancel, Escape, the close button, success: every way out stops the
        // sign-in window and removes its temporary profile
        Closed += (_, _) => { _tcs.TrySetResult(null); _cts.Cancel(); };
        Opened += (_, _) => RunAsync();
    }

    private async void RunAsync()
    {
        SignInBrowser.Result result;
        try
        {
            result = await Task.Run(() => SignInBrowser.CaptureSignInAsync(
                s => Dispatcher.UIThread.Post(() => _status.Text = s), _cts.Token));
        }
        catch (OperationCanceledException) { result = new(null, "Cancelled.", false); }
        catch (Exception ex) { result = new(null, "The sign-in window could not be opened. " + ex.Message, false); }

        if (result.Token is { Length: > 0 })
        {
            _tcs.TrySetResult(result.Token);
            Close(result.Token);
            return;
        }
        _status.Text = result.Message;
        _cancel.Content = "Close";
    }

    /// <summary>Show the dialog and run the sign-in window. Returns the
    /// sign-in, or null when the user cancels or nothing was signed in.</summary>
    public static async Task<string?> PickAsync(Window? owner)
    {
        var dlg = new SignInDialog(SignInBrowser.FindBrowser()?.Name ?? "browser");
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
    /// that the browser went away and its temporary profile was removed.</summary>
    public static async Task<string> SmokeAsync(Window owner)
    {
        var dlg = new SignInDialog(SignInBrowser.FindBrowser()?.Name ?? "browser");
        DispatcherTimer.RunOnce(() => { try { dlg.Close(); } catch { } }, TimeSpan.FromSeconds(8));
        string? token = await dlg.ShowDialog<string?>(owner);
        return $"status=\"{dlg.StatusText}\" token={(token is null ? "none" : "CAPTURED - should not happen")}";
    }
}
