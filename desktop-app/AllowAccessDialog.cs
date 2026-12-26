// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// "Allow access in Settings instead" - the other route past a macOS block,
// for people who would rather not sign in again. It is the long way round on
// purpose: the permission is tied to one exact build of an ad-hoc signed app,
// so it has to be granted again after every update, while the sign-in window
// works on every build. The app only explains the steps and opens the right
// Settings pane; the switches are the user's to flip (they need the password).

using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;

namespace ZaiChatRecovery.Desktop;

internal sealed class AllowAccessDialog : Window
{
    /// <param name="safariToo">Safari's saved sign-in is among the ones this
    /// Mac is keeping private: its data is released by Full Disk Access alone,
    /// so the steps point there from the start.</param>
    private AllowAccessDialog(Func<Task> openSettings, bool safariToo)
    {
        Title = "Allow access in Settings";
        Width = Math.Round(700 * Ui.Scale);
        MinWidth = 520;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        bool mac = OperatingSystem.IsMacOS();
        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 10 };
        sp.Children.Add(Ui.Txt("One-time, in System Settings. After that this app reads the sign-in your browser already has.", Ui.Body, Ui.Text));
        sp.Children.Add(Ui.Txt(mac
            ? "1. Move ZaiChatRecovery into the Applications folder (if it is still in Downloads).\n"
              + (safariToo
                  ? "2. Press \"Open Privacy & Security\". Under Full Disk Access, switch on ZaiChatRecovery - the only switch that releases Safari's data (and it covers the other browsers too).\n"
                  : "2. Press \"Open Privacy & Security\". Under Files & Folders, switch on ZaiChatRecovery. Not listed there? Add it under Full Disk Access instead.\n")
              + "3. Quit and reopen this app, then press Check again."
            : "1. Press \"Open privacy settings\" and let ZaiChatRecovery read files from other apps.\n"
              + "2. Press Check again.", Ui.Msg, Ui.Text));
        var status = new TextBlock { FontSize = Ui.Meta, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Accent) };
        var open = Ui.Primary(mac ? "Open Privacy & Security" : "Open privacy settings");
        open.Click += async (_, _) => { await openSettings(); status.Text = "Switched it on? Quit and reopen this app."; };
        var close = Ui.Secondary("Close");
        close.Click += (_, _) => Close();
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row.Children.Add(open);
        row.Children.Add(close);
        sp.Children.Add(row);
        sp.Children.Add(status);
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };
    }

    /// <summary><paramref name="openSettings"/> opens the OS privacy pane (the
    /// caller's existing helper, so there is exactly one place for the URL).</summary>
    public static async Task ShowAsync(Window? owner, Func<Task> openSettings, bool safariToo = false)
    {
        var dlg = new AllowAccessDialog(openSettings, safariToo);
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }
}
