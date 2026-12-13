// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Handoff-brief preview. The brief is built locally and shown in an editable
// box with its token estimate BEFORE anything is copied - prune first, then
// copy, or copy + open chat.z.ai. Saving writes a markdown file beside the
// user's other documents; the backup snapshots themselves stay untouched.

using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using System.Text;

namespace ZaiChatRecovery.Desktop;

internal sealed class BriefDialog : Window
{
    private readonly List<BriefBuilder.ChatSource> _sources;
    private readonly Func<Window, Task<List<BriefBuilder.ChatSource>>>? _addMore;
    private readonly ComboBox _depth = new() { MinWidth = 190 };
    private readonly TextBox _preview = new()
    {
        AcceptsReturn = true,
        TextWrapping = TextWrapping.Wrap,
        FontFamily = new FontFamily("Consolas, Menlo, monospace"),
        FontSize = 13,
    };
    private readonly TextBlock _stats = new() { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock _status = new() { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Accent), TextWrapping = TextWrapping.Wrap };

    public BriefDialog(List<BriefBuilder.ChatSource> sources,
        Func<Window, Task<List<BriefBuilder.ChatSource>>>? addMore = null)
    {
        _sources = sources;
        _addMore = addMore;
        Title = "Handoff brief — start a new chat with a few thousand tokens, not the whole transcript";
        Width = 940; Height = 780;
        MinWidth = 720; MinHeight = 520;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);

        _depth.ItemsSource = new[]
        {
            "Brief - lightest (my messages, final answer, code, files)",
            "Standard - + the most recent and code-bearing replies",
            "Full - everything (reference copy)",
        };
        _depth.SelectedIndex = 1;
        _depth.SelectionChanged += (_, _) => Rebuild();

        var copy = Ui.Primary("Copy");
        copy.Click += async (_, _) => await CopyAsync(openSite: false);
        var copyOpen = Ui.Secondary("Copy + open chat.z.ai");
        copyOpen.Click += async (_, _) => await CopyAsync(openSite: true);
        var save = Ui.Secondary("Save as file…");
        save.Click += async (_, _) => await SaveAsync();
        var close = Ui.Secondary("Close");
        close.Click += (_, _) => Close();
        copy.MinHeight = Ui.BtnHCompact;
        foreach (var b in new[] { copyOpen, save, close }) b.MinHeight = Ui.BtnHCompact;

        var head = Ui.Card();
        var headStack = new StackPanel { Spacing = 8 };
        headStack.Children.Add(Ui.Txt("Distilled locally - nothing was sent anywhere yet. Edit the text below freely: " +
            "whatever is in the box is exactly what gets copied.", Ui.Body, Ui.Text));
        var depthRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        depthRow.Children.Add(new TextBlock { Text = "Depth:", FontSize = Ui.Meta, VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Brush(Ui.Muted) });
        _depth.MinHeight = Ui.BtnHCompact;
        depthRow.Children.Add(_depth);
        headStack.Children.Add(depthRow);
        if (_addMore is not null)
        {
            var addMoreBtn = new Button { Content = "Add another chat…" };
            Ui.StyleQuiet(addMoreBtn);
            addMoreBtn.Click += async (_, _) => await AddMoreAsync();
            headStack.Children.Add(addMoreBtn);
        }
        headStack.Children.Add(_stats);
        head.Child = headStack;

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        actions.Children.Add(copy);
        actions.Children.Add(copyOpen);
        actions.Children.Add(save);
        actions.Children.Add(close);

        var root = new Grid { Margin = new Avalonia.Thickness(20), RowDefinitions = new("Auto,*,Auto,Auto") };
        root.Children.Add(head);
        Grid.SetRow(_preview, 1);
        _preview.Margin = new Avalonia.Thickness(0, 12, 0, 12);
        root.Children.Add(_preview);
        root.Children.Add(actions);
        Grid.SetRow(actions, 2);
        root.Children.Add(_status);
        Grid.SetRow(_status, 3);
        _status.Margin = new Avalonia.Thickness(0, 8, 0, 0);
        Content = root;

        Rebuild();
    }

    private BriefDepth CurrentDepth => _depth.SelectedIndex switch
    {
        0 => BriefDepth.Brief,
        2 => BriefDepth.Full,
        _ => BriefDepth.Standard,
    };

    private async Task AddMoreAsync()
    {
        if (_addMore is null) return;
        try
        {
            var more = await _addMore(this);
            if (more.Count > 0)
            {
                _sources.AddRange(more);
                Rebuild();
            }
            _status.Text = more.Count == 0
                ? "Nothing added."
                : $"{_sources.Count} chat{(_sources.Count == 1 ? "" : "s")} in this brief.";
        }
        catch (Exception ex) { _status.Text = "Could not add: " + ex.Message; }
    }

    private void Rebuild()
    {
        try
        {
            var text = BriefBuilder.Build(_sources, CurrentDepth);
            _preview.Text = text;
            var chats = _sources.Count == 1 ? _sources[0].Title : $"{_sources.Count} chats merged";
            _stats.Text = $"≈ {BriefBuilder.EstimateTokens(text):N0} tokens · {text.Length:N0} chars · {chats} · " +
                          "editable - prune anything you don't need before copying";
        }
        catch (Exception ex)
        {
            _stats.Text = Ui.PlainError(ex);
        }
    }

    private async Task CopyAsync(bool openSite)
    {
        try
        {
            var clipboard = TopLevel.GetTopLevel(this)?.Clipboard;
            if (clipboard is null)
            {
                _status.Text = "Clipboard is not available on this system.";
                return;
            }
            await clipboard.SetTextAsync(_preview.Text ?? "");
            if (openSite)
            {
                ReaderView.OpenUrl("https://chat.z.ai/");
                _status.Text = "Brief copied - chat.z.ai is opening. Paste it into a new chat and continue.";
            }
            else
            {
                _status.Text = "Brief copied to the clipboard.";
            }
        }
        catch (Exception ex) { _status.Text = "Could not copy: " + ex.Message; }
    }

    private async Task SaveAsync()
    {
        try
        {
            var storage = TopLevel.GetTopLevel(this)?.StorageProvider;
            if (storage is null)
            {
                _status.Text = "Saving is not available in this environment.";
                return;
            }
            var file = await storage.SaveFilePickerAsync(new FilePickerSaveOptions
            {
                Title = "Save handoff brief",
                SuggestedFileName = SuggestName(),
                FileTypeChoices = new List<FilePickerFileType> { new("Markdown") { Patterns = new[] { "*.md" } } },
            });
            if (file is null) return;
            await using var stream = await file.OpenWriteAsync();
            await using var writer = new StreamWriter(stream);
            await writer.WriteAsync(_preview.Text ?? "");
            _status.Text = "Saved. The dated backups stay untouched.";
        }
        catch (Exception ex) { _status.Text = "Could not save: " + ex.Message; }
    }

    private string SuggestName()
    {
        var slug = new StringBuilder("handoff-brief");
        foreach (var c in (_sources.Count > 0 ? _sources[0].Title : "chat").ToLowerInvariant())
        {
            if (char.IsLetterOrDigit(c)) slug.Append(c);
            else if (slug.Length > 0 && slug[^1] != '-') slug.Append('-');
            if (slug.Length >= 48) break;
        }
        var name = slug.ToString().TrimEnd('-');
        return (_sources.Count > 1 ? name + "-and-more" : name) + ".md";
    }
}
