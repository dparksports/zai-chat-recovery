// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// In-app reader for recovered chats. Loads any backup folder (app or python
// CLI format) and renders each conversation as a chat transcript.
//
// Calm-screen rules (2026-12-13): THREE visible verbs - Open ↗, Brief, ⋯ -
// with everything rare inside the ⋯ menu; search covers titles AND message
// text without a mode switch; the how-to hint shows once (per machine) until
// the first success; missing attachments surface as one quiet strip with a
// single repair button instead of a whole tab.

using System.Text;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Layout;
using Avalonia.Media;

namespace ZaiChatRecovery.Desktop;

internal sealed class ReaderView : UserControl
{
    // look & type scale live in Ui (shared with the main window); hosted as
    // the main window's "My chats" tab, or inside ReaderWindow
    private string _dir;
    private readonly List<ChatSummary> _all;
    private readonly ListBox _list = new();
    private readonly TextBox _search = new() { Watermark = "Search chats…", FontSize = Ui.Body, MinHeight = 44 };
    private readonly TextBlock _chatTitle = new() { FontSize = Ui.Title, FontWeight = FontWeight.Bold, Foreground = Ui.Brush(Ui.Text), TextWrapping = TextWrapping.Wrap };
    private readonly Button _openWeb = new() { Content = "Open ↗", IsEnabled = false };
    private readonly Button _briefBtn = new() { Content = "Brief" };
    private readonly DropDownButton _moreBtn = new() { Content = "⋯" };
    private readonly TextBlock _status = new() { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock _head = new() { FontSize = Ui.H2, FontWeight = FontWeight.Bold, Foreground = Ui.Brush(Ui.Accent) };
    private List<MessageView> _currentViews = new();
    private readonly StackPanel _msgs = new() { Spacing = 10 };
    private readonly ScrollViewer _scroller = new();
    private bool _comboWired;
    private bool _snapsMulti;

    // attachment repair strip ("Photos & files" became this quiet strip)
    private readonly Border _attsStrip = new() { CornerRadius = new CornerRadius(10), Padding = new(14, 8), IsVisible = false };
    private readonly TextBlock _attsStripText = new() { FontSize = Ui.Meta, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush(Ui.Warn), VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _attsStripBtn = new() { Content = "Update from website" };
    private bool _attsBusy;
    // after "no saved sign-in this app may read" the strip's button becomes
    // Sign in (the sign-in window); it goes back to Update once one worked
    private bool _attsNeedsSignIn;
    // UI smoke hooks (nothing else uses them): the strip's no-sign-in state
    // and its click path, exercised without a browser and without the website
    internal Func<Task<bool>>? SignInOverride;
    internal int UpdatesStarted;

    // full-text search state: search IS text search - titles land instantly,
    // message text follows a beat later; a generation counter retires
    // superseded scans so a fast typist never sees stale results land
    private readonly Dictionary<string, List<MessageView>> _chatCache = new();
    private HashSet<string> _textMatch = new();
    private int _scanGen;

    public ReaderView(string folder)
    {
        _dir = folder;

        _all = BackupReader.ScanBackupFolder(folder);
        _scroller.Content = _msgs;

        _search.TextChanged += (_, _) => { RefreshList(); StartTextScan(); };

        _briefBtn.Click += async (_, _) => await BriefAsync();
        _attsStripBtn.Click += async (_, _) => await AttsStripClickedAsync();

        // click = read here; double-click = open this chat on chat.z.ai in the
        // default browser - no intermediate page needed
        _list.DoubleTapped += (_, _) =>
        {
            if (_current is { } cur)
                OpenChat(cur);
        };

        _openWeb.Click += (_, _) =>
        {
            if (_current is { } cur)
                OpenChat(cur);
        };

        // the ⋯ menu: everything that is not one of the two daily verbs
        var menu = new MenuFlyout();
        var pasteItem = new MenuItem { Header = "Continue by paste (full transcript)" };
        pasteItem.Click += async (_, _) => await PasteContinueAsync();
        var reopenItem = new MenuItem { Header = "Open chats in browser (all backups)" };
        reopenItem.Click += async (_, _) => await ReopenInBrowserAsync();
        var folderItem = new MenuItem { Header = "Open backup folder" };
        folderItem.Click += (_, _) => OpenBackupFolder();
        menu.Items.Add(pasteItem);
        menu.Items.Add(reopenItem);
        menu.Items.Add(folderItem);
        _moreBtn.Flyout = menu;

        _list.SelectionChanged += (_, _) =>
        {
            if (_list.SelectedItem is ChatSummary s) Show(s);
        };
        // items must BE ChatSummary objects (not pre-built panels) so that
        // SelectedItem pattern-matches in the handler above
        _list.ItemTemplate = new FuncDataTemplate<ChatSummary>((s, _) =>
        {
            var b = new StackPanel { Spacing = 2, Margin = new(4, 6, 4, 6) };
            b.Children.Add(new TextBlock
            {
                Text = s?.Title ?? "", FontSize = Ui.Msg, FontWeight = FontWeight.SemiBold,
                Foreground = Ui.Brush(Ui.Text), TextWrapping = TextWrapping.Wrap
            });
            // numbers, not sentences: "12 messages · date · ⚠ 1 missing"
            var meta = $"{s?.Messages ?? 0} messages · {s?.UpdatedText}";
            if (s is { MissingAtts: > 0 }) meta += $" · ⚠ {s.MissingAtts} missing";
            else if (s is { SavedAtts: > 0 }) meta += $" · {s.SavedAtts} files";
            if (s is not null && _textMatch.Contains(s.Id)) meta += " · text match";
            b.Children.Add(new TextBlock
            {
                Text = meta, FontSize = Ui.Meta,
                Foreground = Ui.Brush(Ui.Muted)
            });
            return b;
        });

        // time travel: if this folder is one of several dated snapshots, offer a date picker
        var parent = Path.GetDirectoryName(Path.GetFullPath(folder));
        var snaps = parent is null ? new List<string>() : Snapshots.List(parent);
        _snapsMulti = snaps.Count > 1;
        if (_snapsMulti)
        {
            var names = snaps.Select(Path.GetFileName).ToList()!;
            _snapCombo.ItemsSource = names;
            _snapCombo.SelectedItem = Path.GetFileName(Path.GetFullPath(folder));
            if (!_comboWired)
            {
                _comboWired = true;
                _snapCombo.SelectionChanged += (_, _) =>
                {
                    if (_snapCombo.SelectedItem is string name)
                    {
                        var dir = Path.Combine(parent!, name);
                        if (!string.Equals(Path.GetFullPath(dir), Path.GetFullPath(_dir), StringComparison.OrdinalIgnoreCase))
                            LoadFolder(dir);
                    }
                };
            }
        }

        RenderReader();
        RefreshList();
        if (_all.Count > 0) _list.SelectedIndex = 0;
    }

    private readonly Avalonia.Controls.ComboBox _snapCombo = new() { MinWidth = 170 };

    /// <summary>Compose the window; re-run when the text-size setting changes.
    /// Controls persist, so the selected chat, search text and message scroll
    /// survive a rebuild. Layout: one top stack (head, first-run hint, search,
    /// title+toolbar, repair strip), then the two-pane body, then one status
    /// fragment line.</summary>
    private void RenderReader()
    {
        // same re-parenting guard as the main window (see MainWindow.Render)
        foreach (var c in new Control[] { _head, _search, _list, _chatTitle, _openWeb,
                                          _briefBtn, _moreBtn, _snapCombo, _status, _scroller,
                                          _attsStrip, _attsStripText, _attsStripBtn })
            DetachHosted(c);

        _head.Text = $"Your chats ({_all.Count})";
        foreach (var b in new[] { _openWeb, _attsStripBtn })
        {
            b.FontSize = Ui.Meta;
            b.MinHeight = Ui.BtnHCompact;
            b.Padding = new(14, 6);
        }
        Ui.StyleAccentCompact(_briefBtn);
        _moreBtn.FontSize = Ui.Meta;
        _moreBtn.MinHeight = Ui.BtnHCompact;
        _moreBtn.MinWidth = 44;
        ToolTip.SetTip(_openWeb, "Open this chat on chat.z.ai");
        ToolTip.SetTip(_briefBtn, "Distill this chat (or several) into a handoff brief - start a new chat with a few thousand tokens instead of the whole transcript");
        ToolTip.SetTip(_moreBtn, "Paste the full transcript, open the chat index, open the backup folder");

        var top = new StackPanel { Spacing = 8 };

        top.Children.Add(_head);

        // the how-to hint explains ONCE - until the first success, then the
        // interface stands on its own (Settings can bring it back)
        if (!Tips.Seen)
            top.Children.Add(new TextBlock
            {
                Text = "Click to read · double-click to open on chat.z.ai · Brief starts a new chat with a few tokens",
                Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap, FontSize = Ui.Meta
            });

        top.Children.Add(_search);

        var titleHost = new ContentControl { Content = _chatTitle, HorizontalAlignment = HorizontalAlignment.Stretch };
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var b in new Control[] { _openWeb, _briefBtn, _moreBtn })
            b.VerticalAlignment = VerticalAlignment.Center;
        toolbar.Children.Add(titleHost);
        toolbar.Children.Add(_openWeb);
        toolbar.Children.Add(_briefBtn);
        toolbar.Children.Add(_moreBtn);
        if (_snapsMulti)
        {
            _snapCombo.FontSize = Ui.Meta;
            toolbar.Children.Add(_snapCombo);
            ToolTip.SetTip(_snapCombo, "Go back in time - every backup is kept");
        }
        top.Children.Add(toolbar);

        // repair strip: visible only while something is actually missing,
        // one verb, gone when done (the old Photos & files tab). Since
        // v2026.12.23 it has a second job: chats saved WITHOUT their replies
        // by the broken versions - "Update from website" fetches those whole.
        var missingTotal = _all.Sum(s => s.MissingAtts);
        var replyless = _all.Count(s => s.Replyless);
        if (missingTotal > 0 || replyless > 0)
        {
            _attsStrip.Background = Ui.Brush(Ui.InfoBg);
            var stripRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            _attsStripText.Text = RepairStripText(missingTotal, replyless);
            stripRow.Children.Add(_attsStripText);
            _attsStripBtn.VerticalAlignment = VerticalAlignment.Center;
            stripRow.Children.Add(_attsStripBtn);
            _attsStrip.Child = stripRow;
            _attsStrip.IsVisible = true;
            ToolTip.SetTip(_attsStripBtn, "Fetch what this backup is missing from the website");
            top.Children.Add(_attsStrip);
        }

        var left = new Border
        {
            Background = Ui.Brush(Ui.Panel),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1),
            CornerRadius = new CornerRadius(10), Padding = new(8),
            Child = _list
        };
        var right = new Border
        {
            Background = Ui.Brush(Ui.Panel),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1),
            CornerRadius = new CornerRadius(10), Padding = new(16),
            Child = _scroller
        };
        var listWidth = Math.Round(340 * Ui.Scale);
        var body = new Grid { ColumnDefinitions = new($"{listWidth}, *") };
        body.Children.Add(left);
        Grid.SetColumn(left, 0);
        body.Children.Add(right);
        Grid.SetColumn(right, 1);

        // Grid (not StackPanel) so the body gets bounded height - a StackPanel
        // gives infinite height, which makes the ScrollViewer size to content
        // instead of the pane, and scrolling silently stops working.
        var root = new Grid { Margin = new(20), RowDefinitions = new("Auto,*,Auto") };
        root.Children.Add(top);
        root.Children.Add(body);
        body.Margin = new(0, 10, 0, 0);
        Grid.SetRow(body, 1);
        root.Children.Add(_status);
        _status.Margin = new(0, 8, 0, 0);
        Grid.SetRow(_status, 2);
        Content = root;
    }

    private void LoadFolder(string dir)
    {
        _dir = dir;
        _all.Clear();
        _all.AddRange(BackupReader.ScanBackupFolder(dir));
        _head.Text = $"Your chats ({_all.Count})";
        RefreshList();
        if (_all.Count > 0) _list.SelectedIndex = 0;
        else _chatTitle.Text = "(nothing in this backup)";
        _current = null;
        _openWeb.IsEnabled = false;
        RenderReader();   // re-evaluate the repair strip for the new snapshot
    }

    private static void DetachHosted(Control c)
    {
        switch (c.Parent)
        {
            case Panel p: p.Children.Remove(c); break;
            case ContentControl cc: cc.Content = null; break;
            case Border b: b.Child = null; break;
            case Decorator d: d.Child = null; break;
        }
    }

    private ChatSummary? _current;

    private void RefreshList()
    {
        var q = (_search.Text ?? "").Trim();
        _list.ItemsSource = _all
            .Where(s => q.Length == 0
                     || s.Title.Contains(q, StringComparison.OrdinalIgnoreCase)
                     || _textMatch.Contains(s.Id))
            .ToList();
    }

    /// <summary>Search IS full-text: titles filter instantly, message text is
    /// scanned in the background for queries of 3+ characters and merged in
    /// with a "text match" mark. Transcript loads are cached for the session.</summary>
    private void StartTextScan()
    {
        var q = (_search.Text ?? "").Trim();
        if (q.Length < 3)
        {
            if (_textMatch.Count > 0)
            {
                _textMatch = new HashSet<string>();
                RefreshList();
            }
            return;
        }
        int gen = ++_scanGen;
        _status.Text = "⟳ searching text…";
        _ = Task.Run(() =>
        {
            var hits = new HashSet<string>();
            foreach (var s in _all)
            {
                if (!_chatCache.TryGetValue(s.JsonPath, out var views))
                {
                    views = BackupReader.LoadChat(s);
                    if (_chatCache.Count < 500) _chatCache[s.JsonPath] = views;
                }
                if (views.Any(v => v.Text.Contains(q, StringComparison.OrdinalIgnoreCase)
                                || v.Thinking.Contains(q, StringComparison.OrdinalIgnoreCase)))
                    hits.Add(s.Id);
            }
            return hits;
        }).ContinueWith(t =>
        {
            if (gen != _scanGen || t.IsFaulted) return;
            _textMatch = t.Result;
            RefreshList();
            _status.Text = _textMatch.Count == 0
                ? $"no text matches for \"{q}\""
                : $"✓ {_textMatch.Count} chat{(_textMatch.Count == 1 ? "" : "s")} match in text";
        }, TaskScheduler.FromCurrentSynchronizationContext());
    }

    private async Task BriefAsync()
    {
        if (_current is null)
        {
            _status.Text = "pick a chat first";
            return;
        }
        _briefBtn.IsEnabled = false;
        _status.Text = $"⟳ distilling \"{_current.Title}\"…";
        try
        {
            var sources = await Task.Run(() =>
            {
                var first = _current!;
                return new List<BriefBuilder.ChatSource> { ToSource(first) };
            });
            sources.RemoveAll(s => s.Messages.Count == 0);
            if (sources.Count == 0)
            {
                _status.Text = "⚠ no message content in this backup file";
                return;
            }
            var owner = TopLevel.GetTopLevel(this) as Window;
            var alreadyIn = sources.Select(s => s.Title).ToHashSet(StringComparer.Ordinal);
            var dlg = new BriefDialog(sources, owner2 => AddMoreSourcesAsync(owner2, alreadyIn));
            if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
            Tips.MarkSeen();
            _status.Text = "✓ brief ready - prune, then Copy";
        }
        catch (Exception ex)
        {
            _status.Text = "⚠ could not build the brief: " + ex.Message;
        }
        finally { _briefBtn.IsEnabled = true; }
    }

    /// <summary>Called by the brief dialog's "Add another chat…": pick from the
    /// same backup's other chats (this is where multi-chat merging lives now,
    /// instead of a list-wide selection mode). Chats already in the brief are
    /// filtered out of the picker.</summary>
    private async Task<List<BriefBuilder.ChatSource>> AddMoreSourcesAsync(Window owner, ISet<string> alreadyIn)
    {
        var picked = await AddChatsDialog.PickAsync(owner, _dir, alreadyIn);
        var sources = new List<BriefBuilder.ChatSource>();
        foreach (var s in picked)
        {
            var src = await Task.Run(() => ToSource(s));
            if (src.Messages.Count > 0) sources.Add(src);
        }
        return sources;
    }

    private static BriefBuilder.ChatSource ToSource(ChatSummary s) =>
        new(s.Title, s.UpdatedText, BackupReader.LoadChat(s));

    private void OpenChat(ChatSummary cur)
    {
        OpenUrl("https://chat.z.ai/c/" + cur.Id);
        Tips.MarkSeen();
    }

    private void OpenBackupFolder()
    {
        try
        {
            if (!Directory.Exists(_dir)) return;
            var psi = OperatingSystem.IsWindows()
                ? new System.Diagnostics.ProcessStartInfo("explorer.exe")
                : OperatingSystem.IsMacOS()
                    ? new System.Diagnostics.ProcessStartInfo("/usr/bin/open")
                    : new System.Diagnostics.ProcessStartInfo("xdg-open");
            // ArgumentList avoids whitespace splitting on paths like "Z.ai Backups/2026-12-13 2137"
            psi.ArgumentList.Add(_dir);
            System.Diagnostics.Process.Start(psi);
        }
        catch { }
    }

    /// <summary>What the repair strip says. Its own method so the UI smoke
    /// can check every combination with numbers.</summary>
    internal static string RepairStripText(int missing, int replyless) => (missing, replyless) switch
    {
        (_, 0) => missing == 1
            ? "1 file is missing - its link on the website expired."
            : $"{missing} files are missing - their links on the website expired.",
        (0, 1) => "This chat was saved without its replies - an earlier version could not read them.",
        (0, _) => $"{replyless} chats were saved without their replies - an earlier version could not read them.",
        _ => $"{replyless} chats were saved without their replies, and {missing} files are missing - an earlier version could not read them.",
    };

    /// <summary>Re-download missing attachments into the CURRENT backup, then
    /// re-stamp its integrity manifest so "Check my backups" stays green.
    /// Chats saved without their replies are fetched whole. (The repair half
    /// of the old Photos & files tab.)</summary>
    private async Task UpdateMissingFromWebsiteAsync()
    {
        UpdatesStarted++;   // UI smoke: proves whether a click got this far
        if (_attsBusy) return;
        var todo = _all.Where(s => s.MissingAtts > 0 || s.Replyless).ToList();
        if (todo.Count == 0) return;
        _attsBusy = true;
        _attsStripBtn.IsEnabled = false;
        try
        {
            if (Recovery.Token is null)
            {
                _attsStripText.Text = "⟳ looking for your saved sign-in…";
                var ok = false;
                int tried = 0;
                foreach (var c in await Task.Run(Recovery.FindTokenCandidates))
                {
                    if (c.Email.StartsWith("guest-", StringComparison.Ordinal)) continue;
                    if (++tried > 8) break;   // each try sends a token to chat.z.ai; cap like the CLI
                    if (await Task.Run(() => Recovery.TryUseTokenAsync(c.Token).GetAwaiter().GetResult())) { ok = true; break; }
                }
                if (!ok)
                {
                    ShowNoSignInOnStrip();
                    return;
                }
            }
            int files = 0, failed = 0;
            for (int i = 0; i < todo.Count; i++)
            {
                _attsStripText.Text = $"⟳ updating {i + 1} of {todo.Count} - {todo[i].Title}";
                try
                {
                    var (_, att, _) = await Task.Run(() =>
                        Recovery.RefetchChatAsync(todo[i].Id, todo[i].Title, _dir).GetAwaiter().GetResult());
                    files += att;
                }
                catch { failed++; }
                await Task.Delay(400);
            }
            // files in the newest backup changed: re-stamp its integrity list
            if (Path.GetDirectoryName(Path.GetFullPath(_dir)) is { } parent &&
                string.Equals(parent, Snapshots.Root, StringComparison.OrdinalIgnoreCase))
            {
                try { Snapshots.WriteManifest(_dir); } catch { }
            }
            var dirBefore = _dir;
            LoadFolder(dirBefore);   // refresh badges; strip disappears if nothing is missing left
            _status.Text = failed == 0
                ? $"✓ {files} files saved"
                : $"⚠ {files} files saved, {failed} chat{(failed == 1 ? "" : "s")} failed (the website may be busy - try again later)";
        }
        finally
        {
            _attsBusy = false;
            _attsStripBtn.IsEnabled = true;
        }
    }

    /// <summary>The strip's one button. Normally "Update from website"; after
    /// "no saved sign-in this app may read" it is Sign in, and that press
    /// opens the sign-in window instead.</summary>
    private async Task AttsStripClickedAsync()
    {
        if (_attsNeedsSignIn && !await SignInForReaderAsync()) return;   // cancelled or refused: stays on Sign in
        await UpdateMissingFromWebsiteAsync();
    }

    /// <summary>The same dead end the Recover screen used to have - a sentence,
    /// nothing to press. With a browser installed the button itself becomes
    /// Sign in. Its own method so the UI smoke can set the state up for real.</summary>
    private void ShowNoSignInOnStrip()
    {
        _attsNeedsSignIn = SignInBrowser.IsAvailable;
        _attsStripBtn.Content = _attsNeedsSignIn ? "Sign in" : "Update from website";
        _attsStripText.Text = _attsNeedsSignIn
            ? "⚠ no saved sign-in this app may read - press Sign in once"
            : "⚠ no working sign-in - log in to chat.z.ai in your browser, then try again";
    }

    // the three hooks the UI smoke uses for the above
    internal Task ClickAttsStripAsync() => AttsStripClickedAsync();
    internal Task AttsNoSignInAsync() { ShowNoSignInOnStrip(); return Task.CompletedTask; }
    internal string AttsStripProbe() => $"{_attsStripBtn.Content}|{_attsStripText.Text}";

    /// <summary>The sign-in window, from the reader: run it, and make the
    /// sign-in it read the one in use. False when the user cancelled, nothing
    /// was signed in, or chat.z.ai refused it - the strip then stays on
    /// Sign in, and nothing has changed.</summary>
    private async Task<bool> SignInForReaderAsync()
    {
        if (SignInOverride is not null) return await SignInOverride();
        var owner = TopLevel.GetTopLevel(this) as Window;
        var token = await SignInDialog.PickAsync(owner);
        if (string.IsNullOrWhiteSpace(token)) return false;
        bool ok = await Task.Run(() => Recovery.TryUseTokenAsync(token).GetAwaiter().GetResult());
        _attsStripText.Text = ok
            ? "⟳ signed in - updating from the website…"
            : "⚠ that sign-in wasn't accepted - press Sign in to try again";
        if (!ok) return false;
        _attsNeedsSignIn = false;
        _attsStripBtn.Content = "Update from website";
        return true;
    }

    private void Show(ChatSummary s)
    {
        _current = s;
        var views = BackupReader.LoadChat(s);
        _currentViews = views;
        _chatTitle.Text = s.Title + $"   ({views.Count} messages)";
        _openWeb.IsEnabled = true;
        _msgs.Children.Clear();
        if (views.Count == 0)
        {
            _msgs.Children.Add(new TextBlock
            {
                Text = "(No message content in this backup file.)",
                Foreground = Ui.Brush(Ui.Muted)
            });
        }
        foreach (var v in views)
            _msgs.Children.Add(Bubble(v));
        _scroller.Offset = Vector.Zero;
        _scroller.ScrollToEnd();
    }

    // UI smoke only: show one chat in the real reader and report how many
    // message bubbles it produced
    internal int ShowForSmoke(ChatSummary s)
    {
        Show(s);
        return _msgs.Children.Count;
    }

    private Control Bubble(MessageView v)
    {
        bool user = v.Role.Contains("USER", StringComparison.OrdinalIgnoreCase);
        var card = new Border
        {
            Background = Ui.Brush(user ? Ui.UserTint : Ui.Panel),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1),
            CornerRadius = new CornerRadius(12),
            Padding = new(14, 10),
            MaxWidth = 760,
            HorizontalAlignment = user ? HorizontalAlignment.Right : HorizontalAlignment.Left,
        };
        var inner = new StackPanel { Spacing = 6 };
        inner.Children.Add(new TextBlock
        {
            Text = v.Role + (v.Stamp.Length > 0 ? "  ·  " + v.Stamp : ""),
            FontSize = Ui.Meta, FontWeight = FontWeight.Bold,
            Foreground = Ui.Brush(user ? Ui.Accent : Ui.Muted)
        });
        if (v.Thinking.Length > 0)
        {
            var exp = new Expander
            {
                Header = new TextBlock { Text = "assistant's thinking", FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted) },
                Content = new TextBlock
                {
                    Text = v.Thinking.Length > 1200 ? v.Thinking[..1200] + "…" : v.Thinking,
                    FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap
                }
            };
            inner.Children.Add(exp);
        }
        foreach (var seg in SplitFences(v.Text))
        {
            if (seg.IsCode)
            {
                inner.Children.Add(new Border
                {
                    Background = Ui.Brush(Ui.Bg),
                    CornerRadius = new CornerRadius(8), Padding = new(10),
                    Child = new TextBlock
                    {
                        Text = seg.Text, FontSize = Ui.Meta, TextWrapping = TextWrapping.Wrap,
                        Foreground = Ui.Brush(Ui.Text)
                    }
                });
            }
            else if (seg.Text.Trim().Length > 0)
            {
                inner.Children.Add(new TextBlock
                {
                    Text = seg.Text, FontSize = Ui.Msg,
                    Foreground = Ui.Brush(Ui.Text), TextWrapping = TextWrapping.Wrap
                });
            }
        }
        if (v.Tools.Length > 0)
            inner.Children.Add(new TextBlock
            {
                Text = "🔧 used: " + v.Tools, FontSize = Ui.Meta,
                Foreground = Ui.Brush(Ui.Muted)
            });
        foreach (var a in v.Attachments)
        {
            if (a.Missing || a.Path is null)
                inner.Children.Add(new TextBlock
                {
                    Text = "(attachment not saved: " + a.Name + ")", FontSize = Ui.Meta,
                    Foreground = Ui.Brush(Ui.Muted), FontStyle = FontStyle.Italic
                });
            else
                inner.Children.Add(AttachmentCard(a));
        }
        card.Child = inner;
        return card;
    }

    private Control AttachmentCard(AttachmentView a)
    {
        var full = Path.Combine(_dir, a.Path!.Replace('/', Path.DirectorySeparatorChar));
        if (a.Kind == "image")
        {
            try
            {
                return new Image
                {
                    Source = new Avalonia.Media.Imaging.Bitmap(full),
                    MaxWidth = 380, Stretch = Stretch.Uniform,
                    HorizontalAlignment = HorizontalAlignment.Left,
                };
            }
            catch { /* fall through to file card */ }
        }
        var card = new Border
        {
            Background = Ui.Brush(Ui.Bg),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1), CornerRadius = new CornerRadius(8),
            Padding = new(10, 6), MaxWidth = 520,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row.Children.Add(new TextBlock
        {
            Text = (a.Kind == "audio" ? "🎵 " : "📄 ") + a.Name +
                   (a.Size > 0 ? $"  ({a.Size / 1024.0 / 1024.0:0.#} MB)" : ""),
            FontSize = Ui.Msg, VerticalAlignment = VerticalAlignment.Center,
            Foreground = Ui.Brush(Ui.Text)
        });
        var open = new Button { Content = "Open", Padding = new(12, 4), FontSize = Ui.Meta, MinHeight = Ui.BtnHCompact };
        open.Click += (_, _) => TryOpen(full, false);
        var show = new Button { Content = "Show in folder", Padding = new(12, 4), FontSize = Ui.Meta, MinHeight = Ui.BtnHCompact };
        show.Click += (_, _) => TryOpen(full, true);
        row.Children.Add(open);
        row.Children.Add(show);
        card.Child = row;
        return card;
    }

    private static void TryOpen(string full, bool reveal)
    {
        try
        {
            if (!File.Exists(full)) return;
            if (OperatingSystem.IsWindows())
            {
                System.Diagnostics.Process.Start("explorer.exe",
                    reveal ? $"/select,\"{full}\"" : $"\"{full}\"");
            }
            else if (OperatingSystem.IsMacOS())
            {
                // ArgumentList keeps spaces in "Z.ai Backups/<date>" intact
                var psi = new System.Diagnostics.ProcessStartInfo("/usr/bin/open");
                if (reveal) psi.ArgumentList.Add("-R");
                psi.ArgumentList.Add(full);
                System.Diagnostics.Process.Start(psi);
            }
            else
            {
                var psi = new System.Diagnostics.ProcessStartInfo("xdg-open");
                psi.ArgumentList.Add(reveal ? Path.GetDirectoryName(full) ?? full : full);
                System.Diagnostics.Process.Start(psi);
            }
        }
        catch { }
    }

    private readonly record struct Segment(string Text, bool IsCode);

    private static IEnumerable<Segment> SplitFences(string text)
    {
        var parts = text.Split("```", StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0 && text.Trim().Length > 0) yield return new Segment(text, false);
        // parts alternate text/code only if text starts outside a fence; treat odd indexes as code heuristically
        for (int i = 0; i < parts.Length; i++)
        {
            var p = parts[i];
            bool code = i % 2 == 1;
            if (code)
            {
                // drop the language token on the first code line
                var nl = p.IndexOf('\n');
                if (nl > 0 && p[..nl].Trim().Length < 20) p = p[(nl + 1)..];
            }
            if (p.Trim().Length > 0) yield return new Segment(p, code);
        }
    }

    private async Task PasteContinueAsync()
    {
        if (_current is not { } cur) return;
        try
        {
            var text = BuildPasteText(cur.Title, _currentViews);
            var clipboard = TopLevel.GetTopLevel(this)?.Clipboard;
            if (clipboard is null)
            {
                _status.Text = "⚠ clipboard not available";
                return;
            }
            await clipboard.SetTextAsync(text);
            OpenUrl("https://chat.z.ai/");
            Tips.MarkSeen();
            _status.Text = $"✓ transcript copied (~{text.Length / 4:N0} tokens) - Brief is the lighter path";
        }
        catch (Exception ex) { _status.Text = "⚠ could not copy: " + ex.Message; }
    }

    // The full-transcript paste path ("keep everything") - deliberately
    // uncapped; the token-optimized path is "Brief".
    internal static string BuildPasteText(string title, List<MessageView> views)
    {
        var sb = new StringBuilder();
        sb.AppendLine("Below is a saved conversation from my Z.ai chat history. Treat it as context and continue from where it left off.");
        sb.AppendLine();
        sb.AppendLine("# " + title);
        foreach (var v in views)
        {
            if (v.Text.Trim().Length == 0) continue;
            sb.AppendLine();
            sb.AppendLine(v.Role.Contains("USER", StringComparison.OrdinalIgnoreCase) ? "Me:" : "GLM:");
            sb.AppendLine(v.Text.Trim());
        }
        return sb.ToString();
    }

    private async Task ReopenInBrowserAsync()
    {
        _moreBtn.IsEnabled = false;
        try
        {
            _status.Text = "⟳ preparing your chat index…";
            // union across every dated snapshot, written to a temp copy - the
            // snapshots themselves stay untouched
            var path = await Task.Run(() =>
                ReopenPage.WriteToTemp(Recovery.AccountEmail, ReopenPage.UnionFor(_dir)));
            OpenUrl(path);
            Tips.MarkSeen();
            _status.Text = "✓ chat index opened in your browser - every chat on it still works";
        }
        catch (Exception ex) { _status.Text = "⚠ could not build the page: " + ex.Message; }
        finally { _moreBtn.IsEnabled = true; }
    }

    internal static void OpenUrl(string url)
    {
        try
        {
            // UseShellExecute opens URLs only on Windows; on Unix it execs the
            // URL as a program name and fails silently - use the OS opener.
            if (OperatingSystem.IsWindows())
            {
                var psi = new System.Diagnostics.ProcessStartInfo { FileName = url, UseShellExecute = true };
                System.Diagnostics.Process.Start(psi);
            }
            else if (OperatingSystem.IsMacOS())
            {
                var psi = new System.Diagnostics.ProcessStartInfo("/usr/bin/open");
                psi.ArgumentList.Add(url);
                System.Diagnostics.Process.Start(psi);
            }
            else
            {
                var psi = new System.Diagnostics.ProcessStartInfo("xdg-open");
                psi.ArgumentList.Add(url);
                System.Diagnostics.Process.Start(psi);
            }
        }
        catch { }
    }
}


/// <summary>Standalone reader window (the --open-reader path); the main window
/// embeds the same view as its "My chats" tab.</summary>
internal sealed class ReaderWindow : Window
{
    public ReaderWindow(string folder)
    {
        Title = $"Your recovered chats — {Path.GetFileName(folder)}";
        Width = 1120; Height = 780;
        MinWidth = 900; MinHeight = 600;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Content = new ReaderView(folder);
    }
}


/// <summary>Chat picker for the brief dialog's "Add another chat…" - this is
/// where multi-chat briefs are assembled now (no list-wide selection mode).</summary>
internal sealed class AddChatsDialog : Window
{
    private readonly TaskCompletionSource<List<ChatSummary>> _tcs = new();
    private readonly ListBox _list = new() { SelectionMode = global::Avalonia.Controls.SelectionMode.Multiple };

    private AddChatsDialog(string folder, ISet<string> excludeTitles)
    {
        Title = "Add another chat to this brief";
        Width = 560; Height = 620;
        MinWidth = 460; MinHeight = 420;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var chats = BackupReader.ScanBackupFolder(folder)
            .Where(s => !excludeTitles.Contains(s.Title) && s.Messages > 0)
            .ToList();
        _list.ItemsSource = chats;
        _list.ItemTemplate = new FuncDataTemplate<ChatSummary>((s, _) =>
        {
            var b = new StackPanel { Spacing = 2, Margin = new(4, 6, 4, 6) };
            b.Children.Add(new TextBlock { Text = s?.Title ?? "", FontSize = Ui.Msg, FontWeight = FontWeight.SemiBold, TextWrapping = TextWrapping.Wrap });
            b.Children.Add(new TextBlock { Text = $"{s?.Messages ?? 0} messages · {s?.UpdatedText}", FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted) });
            return b;
        });

        var add = Ui.Primary("Add");
        add.Click += (_, _) =>
        {
            _tcs.TrySetResult(_list.SelectedItems?.OfType<ChatSummary>().ToList() ?? new List<ChatSummary>());
            Close();
        };
        var cancel = Ui.Secondary("Cancel");
        cancel.Click += (_, _) => { _tcs.TrySetResult(new List<ChatSummary>()); Close(); };

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Margin = new(0, 12, 0, 0) };
        actions.Children.Add(add);
        actions.Children.Add(cancel);

        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 8 };
        sp.Children.Add(Ui.Txt("Cmd/Ctrl-click to pick several. They all merge into one brief.", Ui.Meta, Ui.Muted));
        var listHost = new Border { Child = _list };
        sp.Children.Add(listHost);
        sp.Children.Add(actions);
        card.Child = sp;
        Content = new Border { Margin = new(16), Child = card };
    }

    /// <summary>Returns the picked chats (possibly empty; null if no owner UI at all).</summary>
    public static async Task<List<ChatSummary>> PickAsync(Window owner, string folder, ISet<string> excludeTitles)
    {
        var dlg = new AddChatsDialog(folder, excludeTitles);
        if (owner is null) dlg.Show();
        else await dlg.ShowDialog(owner);
        return await dlg._tcs.Task;
    }
}
