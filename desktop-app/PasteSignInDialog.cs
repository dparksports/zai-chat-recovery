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
        sp.Children.Add(Ui.Txt(
            "1. In your browser, open chat.z.ai and make sure you are signed in.\n"
            + $"2. Press {(mac ? "Option-Command-I" : "F12")} and choose Console.\n"
            + "3. Type  copy(localStorage.token)  and press Return.\n"
            + "4. Paste it below.", Ui.Msg, Ui.Text));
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

    /// <summary>Returns the pasted text, or null if cancelled.</summary>
    public static async Task<string?> PickAsync(Window? owner)
    {
        var dlg = new PasteSignInDialog();
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
        return await dlg._tcs.Task;
    }
}
