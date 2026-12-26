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
using Avalonia.Platform.Storage;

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
    private readonly Button _cherryPickBtn = new() { Content = "Cherry-Pick" };
    private readonly Button _compactBtn = new() { Content = "Compact" };
    private readonly Button _phoneBtn = new() { Content = "Phone Voice" };
    private readonly Button _geminiBtn = new() { Content = "Gemini" };
    private readonly Button _zcodeBtn = new() { Content = "ZCode" };
    private readonly Button _conciergeBtn = new() { Content = "✨ Concierge" };
    private readonly DropDownButton _moreBtn = new() { Content = "⋯" };
    private readonly SidebarInlineCalendarControl _leftCalendar = new();
    private readonly ComboBox _sourceFilterCombo = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    private string _activeSourceFilter = "__all__";
    private bool _conciergeDriveEnabled;
    private readonly Stack<(string Desc, string Search, DateOnly? Day, TimeTravelMode Mode, string SrcFilter)> _conciergeUndo = new();
    private readonly TextBlock _status = new() { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock _head = new() { FontSize = Ui.H2, FontWeight = FontWeight.Bold, Foreground = Ui.Brush(Ui.Accent) };
    private List<MessageView> _currentViews = new();
    private readonly StackPanel _msgs = new() { Spacing = 10 };
    private readonly ScrollViewer _scroller = new();
    private readonly VaultStore _vault;
    private readonly List<CherryPickItem> _cherryPickBasket = new();
    private readonly List<string> _attachedComposerFiles = new();
    private readonly StackPanel _composerAttachmentsStrip = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    private readonly TextBox _composerInput = new() { Watermark = "Ask a follow-up, capture screen, or snap camera…", MinHeight = 36, AcceptsReturn = false };
    private readonly ComboBox _composerProviderCombo = new() { MinWidth = 180 };
    private readonly FollowUpProviderKind[] _allProviders = Enum.GetValues<FollowUpProviderKind>();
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
        var parentRoot = Path.GetDirectoryName(Path.GetFullPath(folder)) ?? folder;
        _vault = new VaultStore(backupRootPath: parentRoot);
        try { _vault.ImportSingleSnapshotDirectory(folder, Path.GetFileName(Path.GetFullPath(folder))); } catch { }

        _all = BackupReader.ScanBackupFolder(folder);
        _scroller.Content = _msgs;

        var savedSettings = LocalSecretVault.LoadSettings();
        _composerProviderCombo.ItemsSource = _allProviders.Select(p => p.DisplayName()).ToList();
        _composerProviderCombo.SelectedIndex = Math.Max(0, Array.IndexOf(_allProviders, savedSettings.PreferredProvider));
        _composerProviderCombo.SelectionChanged += (_, _) =>
        {
            var st = LocalSecretVault.LoadSettings();
            st.PreferredProvider = _allProviders[Math.Clamp(_composerProviderCombo.SelectedIndex, 0, _allProviders.Length - 1)];
            LocalSecretVault.SaveSettings(st);
        };

        _search.TextChanged += (_, _) => { RefreshList(); StartTextScan(); };

        _briefBtn.Click += async (_, _) => await BriefAsync();
        _cherryPickBtn.Click += async (_, _) => await OpenCherryPickWorkbenchAsync();
        _compactBtn.Click += async (_, _) => await OpenCompactDialogAsync();
        _phoneBtn.Click += async (_, _) =>
        {
            var owner = TopLevel.GetTopLevel(this) as Window;
            var dlg = new PhoneCompanionDialog();
            if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
        };
        _geminiBtn.Click += async (_, _) => await OpenGeminiHubAsync(null);
        _zcodeBtn.Click += async (_, _) => await OpenZCodeHubAsync();
        _conciergeBtn.Click += async (_, _) => await OpenConciergeAsync();

        _leftCalendar.RefreshActiveDays(_vault.ActiveDays());
        _leftCalendar.SelectionChanged += (_, _) => RefreshList();

        RebuildSourceFilterOptions();
        _sourceFilterCombo.SelectionChanged += (_, _) =>
        {
            if (_sourceFilterCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            {
                _activeSourceFilter = tag;
                RefreshList();
            }
        };

        MergeVaultOnlySessionsIntoAll();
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
        foreach (var c in new Control[] { _head, _search, _leftCalendar, _sourceFilterCombo, _list, _chatTitle, _openWeb,
                                          _briefBtn, _cherryPickBtn, _compactBtn, _phoneBtn,
                                          _geminiBtn, _zcodeBtn, _conciergeBtn,
                                          _moreBtn, _snapCombo, _status, _scroller,
                                          _attsStrip, _attsStripText, _attsStripBtn,
                                          _composerAttachmentsStrip, _composerInput, _composerProviderCombo })
            DetachHosted(c);

        _head.Text = $"Your chats ({_all.Count})";
        foreach (var b in new[] { _openWeb, _cherryPickBtn, _compactBtn, _phoneBtn, _geminiBtn, _zcodeBtn, _conciergeBtn, _attsStripBtn })
        {
            b.FontSize = Ui.Meta;
            b.MinHeight = Ui.BtnHCompact;
            b.Padding = new(12, 6);
        }
        Ui.StyleAccentCompact(_briefBtn);
        _moreBtn.FontSize = Ui.Meta;
        _moreBtn.MinHeight = Ui.BtnHCompact;
        _moreBtn.MinWidth = 44;
        ToolTip.SetTip(_openWeb, "Open this chat on chat.z.ai");
        ToolTip.SetTip(_briefBtn, "Distill this chat (or several) into a handoff brief - start a new chat with a few thousand tokens instead of the whole transcript");
        ToolTip.SetTip(_cherryPickBtn, "Combine hand-picked messages, code blocks, photos, PDFs, and screen/camera captures to ask any AI with Second Opinion & Provenance");
        ToolTip.SetTip(_compactBtn, "Shrink this conversation in plain pages & percentages while keeping all questions and latest code");
        ToolTip.SetTip(_phoneBtn, "Talk to your conversations from your phone (encrypted QR or dial-in call)");
        ToolTip.SetTip(_moreBtn, "Paste the full transcript, open the chat index, open the backup folder");

        var top = new StackPanel { Spacing = 8 };

        top.Children.Add(_head);

        // the how-to hint explains ONCE - until the first success, then the
        // interface stands on its own (Settings can bring it back)
        if (!Tips.Seen)
            top.Children.Add(new TextBlock
            {
                Text = "Click to read · Calendar below search travels to any day · 'Concierge' explains or drives the app · 'Gemini' & 'ZCode' sync/import",
                Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap, FontSize = Ui.Meta
            });

        var titleHost = new ContentControl { Content = _chatTitle, HorizontalAlignment = HorizontalAlignment.Stretch };
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var b in new Control[] { _conciergeBtn, _geminiBtn, _zcodeBtn, _openWeb, _cherryPickBtn, _compactBtn, _phoneBtn, _briefBtn, _moreBtn })
            b.VerticalAlignment = VerticalAlignment.Center;
        toolbar.Children.Add(titleHost);
        toolbar.Children.Add(_conciergeBtn);
        toolbar.Children.Add(_geminiBtn);
        toolbar.Children.Add(_zcodeBtn);
        toolbar.Children.Add(_openWeb);
        toolbar.Children.Add(_cherryPickBtn);
        toolbar.Children.Add(_compactBtn);
        toolbar.Children.Add(_phoneBtn);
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

        // Left Panel: Search Bar at top -> Calendar directly below Search Bar -> Source/ZCode Project Filter -> Chat List
        var leftGrid = new Grid { RowDefinitions = new("Auto,Auto,Auto,*") };
        leftGrid.Children.Add(_search); Grid.SetRow(_search, 0);
        _leftCalendar.Margin = new Thickness(0, 6, 0, 6);
        leftGrid.Children.Add(_leftCalendar); Grid.SetRow(_leftCalendar, 1);
        _sourceFilterCombo.Margin = new Thickness(0, 0, 0, 6);
        leftGrid.Children.Add(_sourceFilterCombo); Grid.SetRow(_sourceFilterCombo, 2);
        leftGrid.Children.Add(_list); Grid.SetRow(_list, 3);

        var left = new Border
        {
            Background = Ui.Brush(Ui.Panel),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1),
            CornerRadius = new CornerRadius(10), Padding = new(8),
            Child = leftGrid
        };
        var rightGrid = new Grid { RowDefinitions = new("*,Auto") };
        rightGrid.Children.Add(_scroller);
        Grid.SetRow(_scroller, 0);
        var composerBar = BuildComposerBar();
        rightGrid.Children.Add(composerBar);
        Grid.SetRow(composerBar, 1);

        var right = new Border
        {
            Background = Ui.Brush(Ui.Panel),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new(1),
            CornerRadius = new CornerRadius(10), Padding = new(16),
            Child = rightGrid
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
        try { _vault.ImportSingleSnapshotDirectory(dir, Path.GetFileName(Path.GetFullPath(dir))); } catch { }
        _all.Clear();
        _all.AddRange(BackupReader.ScanBackupFolder(dir));
        MergeVaultOnlySessionsIntoAll();
        _leftCalendar.RefreshActiveDays(_vault.ActiveDays());
        RebuildSourceFilterOptions();
        _head.Text = $"Your chats ({_all.Count})";
        RefreshList();
        if (_all.Count > 0) _list.SelectedIndex = 0;
        else _chatTitle.Text = "(nothing in this backup)";
        _current = null;
        _openWeb.IsEnabled = false;
        RenderReader();   // re-evaluate the repair strip for the new snapshot
    }

    private void MergeVaultOnlySessionsIntoAll()
    {
        var existingIds = _all.Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var vs in _vault.FetchAllSessions())
        {
            if (existingIds.Add(vs.Id))
            {
                string pfx = vs.SourceKind switch
                {
                    SessionSourceKind.Gemini => "[Gemini] ",
                    SessionSourceKind.ZCode => "[ZCode] ",
                    _ => ""
                };
                _all.Add(new ChatSummary(
                    vs.Id,
                    vs.Title.StartsWith("[", StringComparison.Ordinal) ? vs.Title : pfx + vs.Title,
                    vs.UpdatedText,
                    vs.MessageCount,
                    "",
                    vs.SavedAttachmentCount,
                    vs.MissingAttachmentCount,
                    Math.Max(1, vs.ReplyCount)));
            }
        }
    }

    private void RebuildSourceFilterOptions()
    {
        var items = new List<ComboBoxItem>
        {
            new() { Content = "All Sources & Projects", Tag = "__all__" },
            new() { Content = "Z.ai Conversations", Tag = "src:zai" },
            new() { Content = "Google Gemini Chats", Tag = "src:gemini" },
            new() { Content = "All ZCode Tasks", Tag = "src:zcode" }
        };
        foreach (var p in _vault.FetchZCodeProjects())
        {
            items.Add(new ComboBoxItem { Content = $"ZCode Project · {p.Name} ({p.TaskCount})", Tag = "proj:" + p.ProjectId });
        }
        _sourceFilterCombo.ItemsSource = items;
        var selIdx = items.FindIndex(i => (string?)i.Tag == _activeSourceFilter);
        _sourceFilterCombo.SelectedIndex = selIdx >= 0 ? selIdx : 0;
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
        HashSet<string>? dayFilterIds = null;
        if (_leftCalendar.SelectedDay is { } selDay)
        {
            var localStart = new DateTimeOffset(selDay.ToDateTime(TimeOnly.MinValue), TimeZoneInfo.Local.GetUtcOffset(DateTime.Now));
            dayFilterIds = _vault.TimeTravelSessions(localStart, _leftCalendar.Mode)
                .Select(h => h.Session.Id)
                .ToHashSet(StringComparer.Ordinal);
        }

        HashSet<string>? srcFilterIds = null;
        if (_activeSourceFilter != "__all__")
        {
            var vs = _vault.FetchAllSessions();
            if (_activeSourceFilter == "src:zai")
                srcFilterIds = vs.Where(s => s.SourceKind == SessionSourceKind.Zai).Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
            else if (_activeSourceFilter == "src:gemini")
                srcFilterIds = vs.Where(s => s.SourceKind == SessionSourceKind.Gemini).Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
            else if (_activeSourceFilter == "src:zcode")
                srcFilterIds = vs.Where(s => s.SourceKind == SessionSourceKind.ZCode).Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
            else if (_activeSourceFilter.StartsWith("proj:", StringComparison.Ordinal))
            {
                var pid = _activeSourceFilter[5..];
                srcFilterIds = vs.Where(s => s.SourceKind == SessionSourceKind.ZCode && s.ProjectId == pid).Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
            }
        }

        HashSet<string>? vaultSearchIds = q.Length >= 2
            ? _vault.Search(q).Select(h => h.ChatId).ToHashSet(StringComparer.Ordinal)
            : null;

        _list.ItemsSource = _all
            .Where(s => (dayFilterIds is null || dayFilterIds.Contains(s.Id))
                     && (srcFilterIds is null || srcFilterIds.Contains(s.Id))
                     && (q.Length == 0
                         || s.Title.Contains(q, StringComparison.OrdinalIgnoreCase)
                         || _textMatch.Contains(s.Id)
                         || (vaultSearchIds is not null && vaultSearchIds.Contains(s.Id))))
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
        var vaultThread = _vault.FetchConversationThread(s.Id);
        // Merge any local follow-ups / peer reviews stored in SQLite Vault beyond the static snapshot file
        var vaultNodes = vaultThread.Messages;
        _chatTitle.Text = s.Title + $"   ({Math.Max(views.Count, vaultNodes.Count)} messages)";
        _openWeb.IsEnabled = true;
        _msgs.Children.Clear();
        if (views.Count == 0 && vaultNodes.Count == 0)
        {
            _msgs.Children.Add(new TextBlock
            {
                Text = "(No message content in this backup file.)",
                Foreground = Ui.Brush(Ui.Muted)
            });
        }
        for (int i = 0; i < views.Count; i++)
        {
            var matchedNode = i < vaultNodes.Count ? vaultNodes[i] : null;
            _msgs.Children.Add(Bubble(views[i], i, matchedNode));
        }
        // Append any local follow-ups or peer-review turns added after the snapshot was imported
        for (int i = views.Count; i < vaultNodes.Count; i++)
        {
            var extraNode = vaultNodes[i];
            var syntheticView = new MessageView(
                extraNode.Role,
                extraNode.FormattedStamp,
                extraNode.Text,
                extraNode.Thinking,
                extraNode.ToolsSummary,
                new List<AttachmentView>());
            _msgs.Children.Add(Bubble(syntheticView, i, extraNode));
        }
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

    private Control Bubble(MessageView v, int msgIndex = 0, MessageNode? vaultNode = null)
    {
        bool user = v.Role.Contains("USER", StringComparison.OrdinalIgnoreCase);
        string speakerLabel = user ? "You" : (vaultNode?.ModelOrProvider ?? "Z.ai GLM");
        string nodeId = vaultNode?.NodeId ?? $"{_current?.Id ?? "chat"}-seq-{msgIndex}";
        string chatId = _current?.Id ?? "chat";
        string chatTitle = _current?.Title ?? "Conversation";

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

        // Header row: Speaker pill + Timestamp + Second Opinion + Cherry-Pick toggle
        var headerRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        headerRow.Children.Add(new TextBlock
        {
            Text = speakerLabel + (v.Stamp.Length > 0 ? "  ·  " + v.Stamp : ""),
            FontSize = Ui.Meta, FontWeight = FontWeight.Bold,
            VerticalAlignment = VerticalAlignment.Center,
            Foreground = user ? Ui.Brush(Ui.Accent) : new SolidColorBrush(ProviderIdentityStyle.TintColor(speakerLabel))
        });

        if (!user)
        {
            var reviewBtn = new Button
            {
                Content = "✓ Second Opinion",
                FontSize = Ui.Small,
                Padding = new Thickness(8, 2),
                MinHeight = 24
            };
            ToolTip.SetTip(reviewBtn, "Have another AI provider review, fact-check, or improve this response");
            reviewBtn.Click += async (_, _) =>
            {
                var owner = TopLevel.GetTopLevel(this) as Window;
                var aNode = vaultNode ?? new MessageNode
                {
                    ChatId = chatId, NodeId = nodeId, Role = "ASSISTANT",
                    TimestampMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    Text = v.Text, ModelOrProvider = speakerLabel, ContentHash = ""
                };
                var target = new PeerReviewTarget(chatId, chatTitle, null, aNode, _vault.FetchAttachments(chatId));
                var dlg = new PeerReviewDialog(_vault, target, _ =>
                {
                    if (_current is { } cur) Show(cur);
                });
                if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
            };
            headerRow.Children.Add(reviewBtn);
        }

        string pickId = $"msg|{chatId}|{nodeId}";
        bool isPicked = _cherryPickBasket.Any(b => b.Id == pickId);
        var pickBtn = new Button
        {
            Content = isPicked ? "✓ Picked" : "+ Pick",
            FontSize = Ui.Small,
            Padding = new Thickness(8, 2),
            MinHeight = 24
        };
        ToolTip.SetTip(pickBtn, "Add or remove this turn in your Cherry-Pick Basket to ask any AI");
        pickBtn.Click += (_, _) =>
        {
            if (_cherryPickBasket.RemoveAll(b => b.Id == pickId) == 0)
            {
                _cherryPickBasket.Add(new CherryPickItem
                {
                    Id = pickId,
                    Kind = CherryPickKind.MessageExcerpt,
                    ChatId = chatId,
                    ChatTitle = chatTitle,
                    NodeId = nodeId,
                    Role = v.Role,
                    Author = speakerLabel,
                    EditableText = v.Text
                });
            }
            UpdateCherryPickButtonBadge();
            if (_current is { } cur) Show(cur);
        };
        headerRow.Children.Add(pickBtn);
        inner.Children.Add(headerRow);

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
        foreach (var seg in ConversationCompactor.SplitMarkdownSegments(v.Text))
        {
            if (seg.IsCode)
            {
                var codeHeader = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                codeHeader.Children.Add(new TextBlock
                {
                    Text = string.IsNullOrEmpty(seg.Language) ? "code" : seg.Language,
                    FontSize = Ui.Small,
                    Foreground = Ui.Brush(Ui.Muted),
                    VerticalAlignment = VerticalAlignment.Center
                });
                var pickCodeBtn = new Button { Content = "+ Pick Code", FontSize = Ui.Small, Padding = new Thickness(6, 2) };
                pickCodeBtn.Click += (_, _) =>
                {
                    string cid = $"code|{chatId}|{nodeId}|{VaultStore.Sha256Hex(seg.Text)[..8]}";
                    if (_cherryPickBasket.All(b => b.Id != cid))
                    {
                        _cherryPickBasket.Add(new CherryPickItem
                        {
                            Id = cid,
                            Kind = CherryPickKind.CodeSnippet,
                            ChatId = chatId,
                            ChatTitle = chatTitle,
                            NodeId = nodeId,
                            Language = seg.Language,
                            EditableText = seg.Text
                        });
                        UpdateCherryPickButtonBadge();
                    }
                };
                codeHeader.Children.Add(pickCodeBtn);

                var codeStack = new StackPanel { Spacing = 4 };
                codeStack.Children.Add(codeHeader);
                codeStack.Children.Add(new SelectableTextBlock
                {
                    Text = seg.Text, FontSize = Ui.Meta, TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush(Ui.Text)
                });
                inner.Children.Add(new Border
                {
                    Background = Ui.Brush(Ui.Bg),
                    CornerRadius = new CornerRadius(8), Padding = new(10),
                    Child = codeStack
                });
            }
            else if (seg.Text.Trim().Length > 0)
            {
                inner.Children.Add(new SelectableTextBlock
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

        if (!user && vaultNode?.Provenance is { Sources.Count: > 0 } prov)
        {
            inner.Children.Add(new ProvenanceAttributionControl(prov,
                onJumpToChat: (targetChatId, _) =>
                {
                    var found = _all.FirstOrDefault(c => c.Id == targetChatId);
                    if (found is not null) _list.SelectedItem = found;
                },
                onOpenFile: path => TryOpen(path, false)));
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
        var pickAtt = new Button { Content = "+ Pick", Padding = new(10, 4), FontSize = Ui.Meta, MinHeight = Ui.BtnHCompact };
        pickAtt.Click += (_, _) =>
        {
            string id = "file|" + Path.GetFullPath(full);
            if (_cherryPickBasket.All(b => b.Id != id))
            {
                _cherryPickBasket.Add(new CherryPickItem
                {
                    Id = id,
                    Kind = CherryPickKind.LocalFile,
                    ChatId = _current?.Id ?? "",
                    ChatTitle = _current?.Title ?? "",
                    LocalFilePath = Path.GetFullPath(full)
                });
                UpdateCherryPickButtonBadge();
            }
        };
        row.Children.Add(open);
        row.Children.Add(show);
        row.Children.Add(pickAtt);
        card.Child = row;
        return card;
    }

    private void UpdateCherryPickButtonBadge()
    {
        _cherryPickBtn.Content = _cherryPickBasket.Count == 0
            ? "Cherry-Pick"
            : $"Picked ({_cherryPickBasket.Count})";
    }

    private Control BuildComposerBar()
    {
        var bar = new StackPanel { Spacing = 6, Margin = new Thickness(0, 10, 0, 0) };
        bar.Children.Add(new ScrollViewer
        {
            HorizontalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Auto,
            Content = _composerAttachmentsStrip
        });

        var addFileBtn = new Button { Content = "+", FontSize = Ui.Body, MinHeight = 36, Padding = new Thickness(10, 4) };
        ToolTip.SetTip(addFileBtn, "Attach photos, PDFs, or files from this computer");
        addFileBtn.Click += async (_, _) =>
        {
            var top = TopLevel.GetTopLevel(this);
            if (top is null) return;
            var picked = await top.StorageProvider.OpenFilePickerAsync(new Avalonia.Platform.Storage.FilePickerOpenOptions
            {
                Title = "Attach Photos, PDFs, or Files to Query",
                AllowMultiple = true
            });
            foreach (var f in picked)
            {
                if (f.TryGetLocalPath() is { Length: > 0 } lp && !_attachedComposerFiles.Contains(lp))
                    _attachedComposerFiles.Add(lp);
            }
            RebuildComposerAttachmentsStrip();
        };

        var screenBtn = new Button { Content = "📸 Screen", FontSize = Ui.Small, MinHeight = 36, Padding = new Thickness(10, 4) };
        ToolTip.SetTip(screenBtn, "Capture any portion of any display for your query");
        screenBtn.Click += async (_, _) =>
        {
            var owner = TopLevel.GetTopLevel(this) as Window;
            var path = await PlatformScreenCapture.CaptureInteractivePortionAsync(_vault.BackupRootPath, owner);
            if (path is not null && !_attachedComposerFiles.Contains(path))
            {
                _attachedComposerFiles.Add(path);
                RebuildComposerAttachmentsStrip();
                _status.Text = $"✓ Attached screen capture: {Path.GetFileName(path)}";
            }
        };

        var camBtn = new Button { Content = "📷 Camera", FontSize = Ui.Small, MinHeight = 36, Padding = new Thickness(10, 4) };
        ToolTip.SetTip(camBtn, "Capture photo from any connected camera");
        camBtn.Click += async (_, _) =>
        {
            var owner = TopLevel.GetTopLevel(this) as Window;
            var dlg = new CameraCaptureDialog(_vault.BackupRootPath, paths =>
            {
                foreach (var p in paths.Where(p => !_attachedComposerFiles.Contains(p)))
                    _attachedComposerFiles.Add(p);
                RebuildComposerAttachmentsStrip();
            });
            if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
        };

        var voiceBtn = new Button { Content = "🎙", FontSize = Ui.Body, MinHeight = 36, Padding = new Thickness(10, 4) };
        ToolTip.SetTip(voiceBtn, "Speak a follow-up question out loud and hear the reply");
        voiceBtn.Click += async (_, _) =>
        {
            _status.Text = "🎙 Listening… speak your question now";
            var spoken = await PlatformVoiceController.ListenSingleUtteranceAsync();
            if (!string.IsNullOrWhiteSpace(spoken))
            {
                _composerInput.Text = spoken;
                await SendComposerFollowUpAsync(isVoice: true);
            }
            else
            {
                _status.Text = "Type a question and press Send (or use Phone Voice for QR/call).";
            }
        };

        var sendBtn = new Button
        {
            Content = "↑ Ask",
            FontSize = Ui.Small,
            FontWeight = FontWeight.Bold,
            MinHeight = 36,
            Padding = new Thickness(12, 4),
            Background = Ui.Brush(Ui.Accent),
            Foreground = Brushes.White
        };
        sendBtn.Click += async (_, _) => await SendComposerFollowUpAsync(isVoice: false);

        var row = new Grid { ColumnDefinitions = new("Auto,Auto,Auto,*,Auto,Auto,Auto") };
        row.Children.Add(addFileBtn); Grid.SetColumn(addFileBtn, 0);
        screenBtn.Margin = new Thickness(4, 0, 0, 0);
        row.Children.Add(screenBtn); Grid.SetColumn(screenBtn, 1);
        camBtn.Margin = new Thickness(4, 0, 4, 0);
        row.Children.Add(camBtn); Grid.SetColumn(camBtn, 2);
        row.Children.Add(_composerInput); Grid.SetColumn(_composerInput, 3);
        _composerProviderCombo.Margin = new Thickness(4, 0, 4, 0);
        row.Children.Add(_composerProviderCombo); Grid.SetColumn(_composerProviderCombo, 4);
        row.Children.Add(voiceBtn); Grid.SetColumn(voiceBtn, 5);
        sendBtn.Margin = new Thickness(4, 0, 0, 0);
        row.Children.Add(sendBtn); Grid.SetColumn(sendBtn, 6);

        bar.Children.Add(row);
        return bar;
    }

    private void RebuildComposerAttachmentsStrip()
    {
        _composerAttachmentsStrip.Children.Clear();
        for (int i = 0; i < _attachedComposerFiles.Count; i++)
        {
            int idx = i;
            string p = _attachedComposerFiles[i];
            var chip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            chip.Children.Add(new TextBlock { Text = "📎 " + Path.GetFileName(p), FontSize = Ui.Small, VerticalAlignment = VerticalAlignment.Center });
            if (AttachmentRecord.Classify(p, "file", null) == AttachmentCategory.Image)
            {
                var cropBtn = new Button { Content = "Crop / Mark", FontSize = Ui.Small, Padding = new Thickness(6, 2) };
                cropBtn.Click += async (_, _) =>
                {
                    var owner = TopLevel.GetTopLevel(this) as Window;
                    var dlg = new ImageCropMarkupDialog(p, _vault.BackupRootPath, edited =>
                    {
                        _attachedComposerFiles[idx] = edited;
                        RebuildComposerAttachmentsStrip();
                    });
                    if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
                };
                chip.Children.Add(cropBtn);
            }
            var rmBtn = new Button { Content = "✕", FontSize = Ui.Small, Padding = new Thickness(4, 2) };
            rmBtn.Click += (_, _) =>
            {
                _attachedComposerFiles.RemoveAt(idx);
                RebuildComposerAttachmentsStrip();
            };
            chip.Children.Add(rmBtn);
            _composerAttachmentsStrip.Children.Add(chip);
        }
    }

    private async Task SendComposerFollowUpAsync(bool isVoice)
    {
        if (_current is not { } cur) return;
        string rawPrompt = (_composerInput.Text ?? "").Trim();
        if (rawPrompt.Length == 0 && _attachedComposerFiles.Count == 0) return;
        string prompt = rawPrompt.Length > 0
            ? rawPrompt
            : "Please examine the attached capture(s) carefully, explain what is shown, and help address any question, error, or detail visible.";
        _composerInput.Text = "";

        var provider = _allProviders[Math.Clamp(_composerProviderCombo.SelectedIndex, 0, _allProviders.Length - 1)];
        _status.Text = $"⟳ Asking {provider.BadgeName()}…";

        try
        {
            var prepared = new List<PreparedMultimodalAttachment>();
            var extraAtts = new List<AttachmentRecord>();
            long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            foreach (var fPath in _attachedComposerFiles)
            {
                if (MultimodalPreparer.PrepareFile(fPath) is { } prep)
                {
                    prepared.Add(prep);
                    extraAtts.Add(new AttachmentRecord
                    {
                        Id = Guid.NewGuid().ToString("N"),
                        ChatId = cur.Id,
                        ChatTitle = cur.Title,
                        MessageNodeId = "",
                        Role = "USER",
                        TimestampMs = nowMs,
                        Name = prep.FileName,
                        Kind = prep.Category == AttachmentCategory.Image ? "image" : "file",
                        MimeType = prep.MimeType,
                        DeclaredSize = prep.FileSize,
                        ActualSize = prep.FileSize,
                        Sha256 = VaultStore.Sha256File(fPath),
                        AbsoluteOverridePath = fPath,
                        OnlineState = AttachmentOnlineState.LocalOnly,
                        OfflineState = AttachmentOfflineState.UserLinked,
                        ExtractedText = prep.ExtractedText
                    });
                }
            }
            _attachedComposerFiles.Clear();
            RebuildComposerAttachmentsStrip();

            var thread = _vault.FetchConversationThread(cur.Id).Messages;
            if (thread.Count == 0)
            {
                thread = _currentViews.Select((mv, i) => new MessageNode
                {
                    ChatId = cur.Id, NodeId = $"{cur.Id}-seq-{i}",
                    Role = mv.Role, TimestampMs = nowMs + i,
                    Text = mv.Text, Thinking = mv.Thinking, ToolsSummary = mv.Tools,
                    ContentHash = VaultStore.Sha256Hex(mv.Text)
                }).ToList();
                _vault.UpsertSessionGraph(cur.Id, "", cur.Title, nowMs, nowMs, nowMs, thread.LastOrDefault()?.NodeId, thread, Path.GetFileName(_dir));
            }

            var outReply = await FollowUpService.AskFollowUpAsync(
                cur.Id, cur.Title, thread, prompt, provider, LocalSecretVault.LoadSettings(), prepared);

            if (!outReply.OpenedInBrowserOnly)
            {
                _vault.AppendFollowUpExchange(
                    cur.Id, null, prompt, outReply.ReplyText, outReply.ProviderBadge,
                    isVoice ? MessageOriginKind.VoiceTurn : MessageOriginKind.LocalFollowUp,
                    extraAtts, outReply.Provenance);
                Show(cur);
                if (isVoice) PlatformVoiceController.SpeakText(outReply.ReplyText);
            }
            _status.Text = $"✓ Answered by {outReply.ProviderBadge}";
        }
        catch (MissingGeminiKeyException)
        {
            _status.Text = "Opening 2-Click Google Gemini Setup / Signed-In Web Companion…";
            await OpenGeminiHubAsync(prompt);
        }
        catch (Exception ex)
        {
            _status.Text = "⚠ " + ex.Message;
        }
    }

    private async Task OpenGeminiHubAsync(string? pendingPrompt)
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        var dlg = new GeminiHubDialog(_vault, pendingPrompt, () =>
        {
            MergeVaultOnlySessionsIntoAll();
            _leftCalendar.RefreshActiveDays(_vault.ActiveDays());
            RebuildSourceFilterOptions();
            _head.Text = $"Your chats ({_all.Count})";
            RefreshList();
        });
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }

    private async Task OpenZCodeHubAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        var dlg = new ZCodeHubDialog(_vault, () =>
        {
            MergeVaultOnlySessionsIntoAll();
            _leftCalendar.RefreshActiveDays(_vault.ActiveDays());
            RebuildSourceFilterOptions();
            _head.Text = $"Your chats ({_all.Count})";
            RefreshList();
        });
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }

    private async Task OpenConciergeAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        var dlg = new ConciergeDialog(
            _conciergeDriveEnabled,
            on =>
            {
                _conciergeDriveEnabled = on;
                _conciergeBtn.Content = on ? "🛞 Concierge (ON)" : "✨ Concierge";
            },
            act => ExecuteConciergeAction(act),
            UndoLastConciergeAction,
            () => _conciergeUndo.Count > 0);
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
    }

    internal void ExecuteConciergeAction(ConciergePlannedAction act)
    {
        _conciergeUndo.Push((act.SummaryLabel, _search.Text ?? "", _leftCalendar.SelectedDay, _leftCalendar.Mode, _activeSourceFilter));
        switch (act.Kind)
        {
            case ConciergeActionKind.ShowAll:
                _search.Text = "";
                _activeSourceFilter = "__all__";
                _leftCalendar.SetDateAndMode(null, TimeTravelMode.OnThisDay, notify: true);
                break;
            case ConciergeActionKind.SearchVault:
                _search.Text = act.QueryOrPrompt ?? "";
                RefreshList();
                break;
            case ConciergeActionKind.TravelToDate:
                _leftCalendar.SetDateAndMode(act.TargetDate, act.TravelMode, notify: true);
                break;
            case ConciergeActionKind.ClearDateFilter:
                _leftCalendar.SetDateAndMode(null, _leftCalendar.Mode, notify: true);
                break;
            case ConciergeActionKind.OpenGeminiSetup or ConciergeActionKind.OpenGeminiSync:
                _ = OpenGeminiHubAsync(null);
                break;
            case ConciergeActionKind.OpenZCodeImport or ConciergeActionKind.OpenZCodeExport:
                _ = OpenZCodeHubAsync();
                break;
            case ConciergeActionKind.OpenCherryPickWorkbench or ConciergeActionKind.CherryPickRecent:
                _ = OpenCherryPickWorkbenchAsync();
                break;
            case ConciergeActionKind.OpenCompactChat:
                _ = OpenCompactDialogAsync();
                break;
            case ConciergeActionKind.SendFollowUpExternal:
                if (!string.IsNullOrWhiteSpace(act.QueryOrPrompt))
                {
                    _composerInput.Text = act.QueryOrPrompt;
                    _ = SendComposerFollowUpAsync(isVoice: false);
                }
                break;
        }
        _status.Text = $"✓ Concierge: {act.SummaryLabel}";
    }

    internal void UndoLastConciergeAction()
    {
        if (!_conciergeUndo.TryPop(out var prev)) return;
        _search.Text = prev.Search;
        _activeSourceFilter = prev.SrcFilter;
        _leftCalendar.SetDateAndMode(prev.Day, prev.Mode, notify: true);
        RefreshList();
        _status.Text = $"↶ Undid: {prev.Desc}";
    }

    private async Task OpenCherryPickWorkbenchAsync()
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        var dlg = new CherryPickWorkbenchDialog(_vault, _cherryPickBasket, _ =>
        {
            UpdateCherryPickButtonBadge();
            if (_current is { } cur) Show(cur);
        });
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
        UpdateCherryPickButtonBadge();
    }

    private async Task OpenCompactDialogAsync()
    {
        if (_current is not { } cur) return;
        var owner = TopLevel.GetTopLevel(this) as Window;
        var msgs = _vault.FetchConversationThread(cur.Id).Messages;
        if (msgs.Count == 0)
        {
            msgs = _currentViews.Select((mv, i) => new MessageNode
            {
                ChatId = cur.Id, NodeId = $"{cur.Id}-seq-{i}",
                Role = mv.Role, TimestampMs = 0, Text = mv.Text,
                Thinking = mv.Thinking, ToolsSummary = mv.Tools, ContentHash = ""
            }).ToList();
        }
        var src = new ConversationCompactor.SourceChat(cur.Id, cur.Title, cur.UpdatedText, msgs);
        var dlg = new CompactChatDialog(new List<ConversationCompactor.SourceChat> { src });
        if (owner is null) dlg.Show(); else await dlg.ShowDialog(owner);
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
