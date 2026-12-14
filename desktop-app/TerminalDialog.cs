// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// "Run from Terminal instead" - for when the OS will not let THIS app read
// the browser's saved sign-in but Terminal may. The app never drives
// Terminal itself (that would be borrowing Terminal's permission behind the
// system's back): it shows ONE line for the user to paste. The line runs
// this same binary headless (`--save`), so the access happens under
// Terminal's own permission, with the output in front of the user.

using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;

namespace ZaiChatRecovery.Desktop;

internal sealed class TerminalDialog : Window
{
    private TerminalDialog()
    {
        Title = "Run from Terminal instead";
        Width = Math.Round(700 * Ui.Scale);
        MinWidth = 520;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        string command = Recovery.TerminalCommand();
        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 10 };
        sp.Children.Add(Ui.Txt("Terminal often has a permission this app does not. One line does the same as the Recover button - you run it, so you can see everything it does. If a browser window opens, that is the sign-in: nothing else to do.", Ui.Body, Ui.Text));
        sp.Children.Add(Ui.Txt(
            "1. Press \"Copy the line\", then \"Open Terminal\".\n"
            + "2. Paste it (Command-V) and press Return.\n"
            + "3. If a browser window opens, sign in to chat.z.ai there once - the save continues by itself.\n"
            + "4. If macOS asks Terminal for permission instead, choose Allow.", Ui.Msg, Ui.Text));
        sp.Children.Add(new Border
        {
            Background = Ui.Brush(Ui.Bg), BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1), CornerRadius = new CornerRadius(8), Padding = new(10, 8),
            Child = new TextBlock
            {
                Text = command, FontFamily = new FontFamily("Menlo, Consolas, monospace"),
                FontSize = Ui.Meta, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Text),
            },
        });
        sp.Children.Add(Ui.Txt("Chats are saved to Documents/Z.ai Backups. Reopen this app afterwards and they are under \"My chats\".", Ui.Meta, Ui.Muted));

        var status = new TextBlock { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Accent), TextWrapping = TextWrapping.Wrap };
        var copy = Ui.Primary("Copy the line");
        copy.Click += async (_, _) =>
        {
            var clipboard = TopLevel.GetTopLevel(this)?.Clipboard;
            if (clipboard is null)
            {
                status.Text = "Clipboard is not available - select the line above and copy it.";
                return;
            }
            await clipboard.SetTextAsync(command);
            status.Text = "Copied. Paste it into Terminal and press Return.";
        };
        var close = Ui.Secondary("Close");
        close.Click += (_, _) => Close();
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row.Children.Add(copy);
        if (OperatingSystem.IsMacOS())
        {
            // plain LaunchServices launch - no scripting of Terminal, no
            // command is sent anywhere until the user pastes it
            var openTerminal = Ui.Secondary("Open Terminal");
            openTerminal.Click += (_, _) =>
            {
                try
                {
                    var psi = new System.Diagnostics.ProcessStartInfo("/usr/bin/open");
                    psi.ArgumentList.Add("-a");
                    psi.ArgumentList.Add("Terminal");
                    System.Diagnostics.Process.Start(psi);
                }
                catch (Exception ex) { status.Text = "Could not open Terminal - it is in Applications > Utilities. " + ex.Message; }
            };
            row.Children.Add(openTerminal);
        }
        row.Children.Add(close);
        sp.Children.Add(row);
        sp.Children.Add(status);
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };
    }

    /// <summary>Shows the dialog. Nothing is run by the app itself.</summary>
    public static async Task ShowAsync(Window? owner)
    {
        var dlg = new TerminalDialog();
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }
}
