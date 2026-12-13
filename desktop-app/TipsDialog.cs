// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Help (?): the DO/DON'T reassurance card, on demand. Was a full tab; now it
// opens from the rail's ? button so the calm path never competes with it.

using Avalonia.Controls;
using Avalonia.Controls.Documents;
using Avalonia.Layout;
using Avalonia.Media;

namespace ZaiChatRecovery.Desktop;

internal sealed class TipsDialog : Window
{
    public TipsDialog()
    {
        Title = "Dos and don'ts";
        SizeToContent = SizeToContent.Height;
        Width = Math.Round(560 * Ui.Scale);
        CanResize = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 10 };
        sp.Children.Add(new TextBlock
        {
            Text = "Your chats are almost never gone.",
            FontSize = Ui.H2, FontWeight = FontWeight.SemiBold,
            Foreground = Ui.Brush(Ui.Text), TextWrapping = TextWrapping.Wrap
        });
        sp.Children.Add(Ui.Txt("If the z.ai chat list ever looks empty, these habits keep a scare from becoming a loss.", Ui.Msg, Ui.Muted));
        bool? lastGood = null;
        foreach (var (good, tip) in Tips.List)
        {
            if (lastGood != good)
            {
                sp.Children.Add(new TextBlock
                {
                    Text = good ? "DO" : "DON'T",
                    FontSize = Ui.Body, FontWeight = FontWeight.Bold, Margin = new(0, 8, 0, 0),
                    Foreground = Ui.Brush(good ? Ui.Good : Ui.Bad)
                });
                lastGood = good;
            }
            var tb = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = Ui.Msg, Margin = new(6, 0, 0, 0) };
            tb.Inlines.Add(new Run { Text = good ? "✓  " : "✗  ", FontSize = Ui.Body, FontWeight = FontWeight.Bold, Foreground = Ui.Brush(good ? Ui.Good : Ui.Bad) });
            tb.Inlines.Add(new Run { Text = tip, Foreground = Ui.Brush(Ui.Text) });
            sp.Children.Add(tb);
        }
        var close = Ui.Secondary("Close");
        close.HorizontalAlignment = HorizontalAlignment.Left;
        close.Margin = new(0, 14, 0, 0);
        close.Click += (_, _) => Close();
        sp.Children.Add(close);
        card.Child = sp;
        Content = new Border { Margin = new(18), Child = card };
    }
}
