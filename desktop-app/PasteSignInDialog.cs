// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Paste-sign-in dialog - the route that needs no permission at all. When the
// OS keeps the browser's data private (macOS: "access data from other
// apps"), the user can copy the sign-in out of their browser by hand and
// paste it here. The sign-in lives in memory for the session only: it is
// never written to disk, and it goes to chat.z.ai alone (auth is host-scoped)
// - exactly like a sign-in the app discovered itself.
//
// The steps are worded for the browser this computer opens web links with:
// the console is somewhere else in Safari (switched off until asked, and
// Option-Command-C once it is on) and in Firefox (Option-Command-K). Until
// 2026-12-25 every browser got the Chromium keys, which do nothing in Safari.

using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;

namespace ZaiChatRecovery.Desktop;

internal sealed class PasteSignInDialog : Window
{
    private readonly TextBox _token = new()
    {
        Watermark = "Paste the sign-in here",
        PasswordChar = '●',
        FontSize = Ui.Body,
        MinHeight = Ui.BtnH,
    };
    private readonly TaskCompletionSource<string?> _tcs = new();

    private PasteSignInDialog()
    {
        Title = "Paste your sign-in";
        Width = Math.Round(620 * Ui.Scale);
        MinWidth = 480;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        bool mac = OperatingSystem.IsMacOS();
        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 10 };
        sp.Children.Add(Ui.Txt("Nothing to change in settings - you copy the sign-in out of your browser yourself.", Ui.Body, Ui.Text));
        sp.Children.Add(Ui.Txt(Steps(SystemDefaultBrowser(), mac), Ui.Msg, Ui.Text));
        sp.Children.Add(_token);

        var go = Ui.Primary("Use this sign-in");
        var cancel = Ui.Secondary("Cancel");
        go.Click += (_, _) => { _tcs.TrySetResult(_token.Text); Close(); };
        cancel.Click += (_, _) => { _tcs.TrySetResult(null); Close(); };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row.Children.Add(go);
        row.Children.Add(cancel);
        sp.Children.Add(row);
        sp.Children.Add(Ui.Txt("Used for this session only - never saved, and sent to chat.z.ai only.", Ui.Meta, Ui.Muted));
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };
        Opened += (_, _) => _token.Focus();
    }

    /// <summary>The system's default browser by name ("Safari"), or null
    /// when the system does not say. Only used to word the steps.</summary>
    private static string? SystemDefaultBrowser() => SignInBrowser.SystemDefault(SignInBrowser.Installed()).Name;

    /// <summary>Steps 1 to the paste, for that browser. Static and pure, so
    /// the self-test checks the wording for browsers this machine does not
    /// have. An unknown browser gets the generic keys.</summary>
    internal static string Steps(string? defaultBrowser, bool mac)
    {
        string open = defaultBrowser switch
        {
            // Safari keeps its developer tools switched off until asked for
            "Safari" => "2. In Safari, open Settings > Advanced and switch on \"Show features for web developers\" (once).\n"
                        + "3. Press Option-Command-C. The console opens.",
            "Firefox" => mac ? "2. Press Option-Command-K. The console opens." : "2. Press F12 and choose Console.",
            // Chrome, Brave and Edge (and any other Chromium browser) open the console directly
            "Chrome" or "Brave" or "Edge" => mac ? "2. Press Option-Command-J. The console opens." : "2. Press F12 and choose Console.",
            _ => mac ? "2. Press Option-Command-I and choose Console." : "2. Press F12 and choose Console.",
        };
        int next = open.Contains('\n') ? 4 : 3;
        return "1. In your browser, open chat.z.ai and make sure you are signed in.\n"
               + open + "\n"
               + $"{next}. Type  copy(localStorage.token)  and press Return.\n"
               + $"{next + 1}. Paste it below.";
    }

    /// <summary>Returns the pasted text, or null if cancelled.</summary>
    public static async Task<string?> PickAsync(Window? owner)
    {
        var dlg = new PasteSignInDialog();
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
        return await dlg._tcs.Task;
    }
}
