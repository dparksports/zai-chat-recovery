// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Cross-platform .NET 10 / Avalonia UI dialogs and controls for Windows 10/11 &
// Linux feature parity with macOS 26+:
// - ProvenanceAttributionControl ([S#], [F#], [R1] clickable source chips & claim breakdown)
// - CherryPickWorkbenchDialog (combine excerpts, code, photos, PDFs, screen & camera captures)
// - PeerReviewDialog ("Second Opinion" cross-provider critique saved in version history)
// - CompactChatDialog (plain-language page/percentage compression)
// - ImageCropMarkupDialog (interactive crop, 90° rotate, flip & red highlight callout boxes)
// - CameraCaptureDialog (multi-camera selector, 3s timer, un-mirrored text & filmstrip)
// - PhoneCompanionDialog (SkiaSharp QR pairing + PSTN voice bridge config).

using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;
using SkiaSharp;

namespace ZaiChatRecovery.Desktop;

// MARK: - Provider Color & Identity Helper

internal static class ProviderIdentityStyle
{
    public static string ShortName(string? raw)
    {
        var lower = (raw ?? "").ToLowerInvariant();
        if (lower.Contains("claude") || lower.Contains("anthropic")) return "Claude";
        if (lower.Contains("openai") || lower.Contains("gpt")) return "ChatGPT";
        if (lower.Contains("gemini")) return "Gemini";
        if (lower.Contains("local (") || lower.Contains("ollama")) return "Local Model";
        if (lower.Contains("glm") || lower.Contains("z.ai")) return "Z.ai GLM";
        return string.IsNullOrWhiteSpace(raw) ? "AI" : raw!;
    }

    public static Color TintColor(string? raw)
    {
        var lower = (raw ?? "").ToLowerInvariant();
        if (lower.Contains("claude") || lower.Contains("anthropic")) return Color.Parse("#D97706");
        if (lower.Contains("openai") || lower.Contains("gpt")) return Color.Parse("#0D9488");
        if (lower.Contains("gemini")) return Color.Parse("#2563EB");
        if (lower.Contains("local (") || lower.Contains("ollama")) return Color.Parse("#059669");
        return Color.Parse("#4F46E5");
    }

    public static Bitmap? SkBitmapToAvalonia(SKBitmap bmp)
    {
        try
        {
            using var img = SKImage.FromBitmap(bmp);
            using var data = img.Encode(SKEncodedImageFormat.Png, 100);
            using var ms = new MemoryStream(data.ToArray());
            return new Bitmap(ms);
        }
        catch
        {
            return null;
        }
    }
}

// MARK: - Provenance Attribution Card ([S#], [F#], [R1] Clickable Source Chips + Claim Breakdown)

internal sealed class ProvenanceAttributionControl : UserControl
{
    public ProvenanceAttributionControl(
        ResponseProvenance provenance,
        Action<string, string?>? onJumpToChat = null,
        Action<string>? onOpenFile = null)
    {
        var tint = ProviderIdentityStyle.TintColor(provenance.ProviderName);
        var card = new Border
        {
            Background = new SolidColorBrush(Color.Parse("#F8FAFC")),
            BorderBrush = new SolidColorBrush(tint, 0.35),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(10, 8),
            Margin = new Thickness(0, 6, 0, 0)
        };

        var stack = new StackPanel { Spacing = 6 };

        string headline = provenance.ReviewedProvider is { Length: > 0 } rev
            ? $"✓ {provenance.ProviderName} reviewed {rev}{(string.IsNullOrEmpty(provenance.ReviewFocus) ? "" : $" ({provenance.ReviewFocus})")} · using {provenance.Sources.Count} source piece{(provenance.Sources.Count == 1 ? "" : "s")}:"
            : $"🔗 Said by {provenance.ProviderName} · based on {provenance.Sources.Count} provided piece{(provenance.Sources.Count == 1 ? "" : "s")}:";

        stack.Children.Add(new TextBlock
        {
            Text = headline,
            FontSize = Ui.Small,
            FontWeight = FontWeight.SemiBold,
            Foreground = new SolidColorBrush(tint),
            TextWrapping = TextWrapping.Wrap
        });

        // Clickable Source Chips ([S1], [F1], [R1]...)
        var chipsPanel = new WrapPanel { Orientation = Orientation.Horizontal };
        var detailBox = new Border
        {
            Background = Brushes.White,
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8),
            IsVisible = false
        };

        foreach (var src in provenance.Sources)
        {
            var chipBtn = new Button
            {
                Content = $"[{src.Tag}] {src.Label} · {src.OriginSpeaker}",
                FontSize = Ui.Small,
                Padding = new Thickness(8, 3),
                Margin = new Thickness(0, 2, 6, 2),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(tint, 0.12),
                Foreground = new SolidColorBrush(tint)
            };
            ToolTip.SetTip(chipBtn, $"[{src.Tag}] {src.Kind}: {src.ExcerptPreview}");
            chipBtn.Click += (_, _) =>
            {
                var infoStack = new StackPanel { Spacing = 4 };
                infoStack.Children.Add(new TextBlock
                {
                    Text = $"[{src.Tag}] {src.Kind} — {src.Label} (Said / Provided by: {src.OriginSpeaker})",
                    FontSize = Ui.Small,
                    FontWeight = FontWeight.Bold
                });
                if (!string.IsNullOrWhiteSpace(src.ExcerptPreview))
                {
                    infoStack.Children.Add(new TextBlock
                    {
                        Text = src.ExcerptPreview,
                        FontSize = Ui.Small,
                        Foreground = Ui.Brush(Ui.Muted),
                        TextWrapping = TextWrapping.Wrap
                    });
                }
                var actionRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                if (!string.IsNullOrEmpty(src.SourceChatId) && onJumpToChat is not null)
                {
                    var jumpBtn = new Button { Content = "Jump to Source Chat", FontSize = Ui.Small, Padding = new Thickness(8, 3) };
                    jumpBtn.Click += (_, _) => onJumpToChat(src.SourceChatId!, src.SourceNodeId);
                    actionRow.Children.Add(jumpBtn);
                }
                if (!string.IsNullOrEmpty(src.LocalFilePath) && File.Exists(src.LocalFilePath) && onOpenFile is not null)
                {
                    var openBtn = new Button { Content = "Open File", FontSize = Ui.Small, Padding = new Thickness(8, 3) };
                    openBtn.Click += (_, _) => onOpenFile(src.LocalFilePath!);
                    actionRow.Children.Add(openBtn);
                }
                var closeBtn = new Button { Content = "Hide", FontSize = Ui.Small, Padding = new Thickness(8, 3) };
                closeBtn.Click += (_, _) => detailBox.IsVisible = false;
                actionRow.Children.Add(closeBtn);
                infoStack.Children.Add(actionRow);
                detailBox.Child = infoStack;
                detailBox.IsVisible = true;
            };
            chipsPanel.Children.Add(chipBtn);
        }
        stack.Children.Add(chipsPanel);
        stack.Children.Add(detailBox);

        // Per-statement claim breakdown
        if (provenance.Attributions.Count > 0)
        {
            var claimList = new StackPanel { Spacing = 4 };
            foreach (var attr in provenance.Attributions)
            {
                var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                row.Children.Add(new TextBlock
                {
                    Text = string.Join(" ", attr.CitedTags.Select(t => $"[{t}]")),
                    FontSize = Ui.Small,
                    FontWeight = FontWeight.Bold,
                    Foreground = new SolidColorBrush(tint),
                    MinWidth = 42
                });
                row.Children.Add(new TextBlock
                {
                    Text = attr.StatementPreview,
                    FontSize = Ui.Small,
                    Foreground = Ui.Brush(Ui.Muted),
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 580
                });
                claimList.Children.Add(row);
            }
            stack.Children.Add(new Expander
            {
                Header = new TextBlock
                {
                    Text = $"What came from which piece ({provenance.Attributions.Count} grounded point{(provenance.Attributions.Count == 1 ? "" : "s")})",
                    FontSize = Ui.Small,
                    Foreground = Ui.Brush(Ui.Muted)
                },
                Content = claimList
            });
        }

        card.Child = stack;
        Content = card;
    }
}

// MARK: - Interactive Crop, Rotate, Flip & Red-Box Highlight Dialog

internal sealed class ImageCropMarkupDialog : Window
{
    private readonly string _sourcePath;
    private readonly string _backupRoot;
    private readonly Action<string> _onSaved;
    private readonly Image _previewImage = new() { Stretch = Stretch.Uniform, MaxHeight = 380 };
    private readonly TextBlock _statusText = new() { FontSize = Ui.Small, Foreground = Ui.Brush(Ui.Muted) };
    private NormalizedRect? _cropRect;
    private readonly List<NormalizedRect> _highlights = new();
    private int _quarterTurns;
    private bool _flipHorizontal;
    private bool _highlightMode;
    private Point? _dragStart;

    public ImageCropMarkupDialog(string sourcePath, string backupRoot, Action<string> onSaved)
    {
        _sourcePath = sourcePath;
        _backupRoot = backupRoot;
        _onSaved = onSaved;

        Title = "Crop, Rotate, or Highlight Capture";
        Width = 760;
        Height = 560;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var toolBtn = Ui.Secondary("Mode: Crop Portion");
        toolBtn.Click += (_, _) =>
        {
            _highlightMode = !_highlightMode;
            toolBtn.Content = _highlightMode ? "Mode: Red Highlight Box" : "Mode: Crop Portion";
        };

        var rotLeftBtn = Ui.Secondary("↺ Rotate Left");
        rotLeftBtn.Click += (_, _) => { _quarterTurns = (_quarterTurns + 3) % 4; RefreshPreview(); };

        var rotRightBtn = Ui.Secondary("↻ Rotate Right");
        rotRightBtn.Click += (_, _) => { _quarterTurns = (_quarterTurns + 1) % 4; RefreshPreview(); };

        var flipBtn = Ui.Secondary("⇄ Flip Horizontal");
        flipBtn.Click += (_, _) => { _flipHorizontal = !_flipHorizontal; RefreshPreview(); };

        var resetBtn = Ui.Secondary("Reset Edits");
        resetBtn.Click += (_, _) =>
        {
            _cropRect = null;
            _highlights.Clear();
            _quarterTurns = 0;
            _flipHorizontal = false;
            RefreshPreview();
        };

        var topBar = new WrapPanel { Orientation = Orientation.Horizontal };
        foreach (var b in new[] { toolBtn, rotLeftBtn, rotRightBtn, flipBtn, resetBtn })
        {
            b.Margin = new Thickness(0, 0, 8, 6);
            topBar.Children.Add(b);
        }

        // Interactive drag surface over the preview image
        var canvasBorder = new Border
        {
            Background = new SolidColorBrush(Color.Parse("#18181B")),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10),
            MinHeight = 360,
            Child = _previewImage
        };

        _previewImage.PointerPressed += (_, e) =>
        {
            _dragStart = e.GetPosition(_previewImage);
        };
        _previewImage.PointerReleased += (_, e) =>
        {
            if (_dragStart is not { } s) return;
            var end = e.GetPosition(_previewImage);
            _dragStart = null;
            double w = Math.Max(1.0, _previewImage.Bounds.Width);
            double h = Math.Max(1.0, _previewImage.Bounds.Height);
            double x1 = Math.Clamp(Math.Min(s.X, end.X) / w, 0.0, 1.0);
            double y1 = Math.Clamp(Math.Min(s.Y, end.Y) / h, 0.0, 1.0);
            double x2 = Math.Clamp(Math.Max(s.X, end.X) / w, 0.0, 1.0);
            double y2 = Math.Clamp(Math.Max(s.Y, end.Y) / h, 0.0, 1.0);
            if (x2 - x1 >= 0.02 && y2 - y1 >= 0.02)
            {
                var norm = new NormalizedRect(x1, y1, x2 - x1, y2 - y1);
                if (_highlightMode) _highlights.Add(norm);
                else _cropRect = norm;
                RefreshPreview();
            }
        };

        var saveBtn = Ui.Primary("Use Edited Capture");
        saveBtn.Click += (_, _) =>
        {
            try
            {
                var outPath = VaultCaptureStore.MakeCaptureFilePath("Edited Capture", "png", _backupRoot);
                ImageRegionEditor.RenderEditedImage(_sourcePath, _cropRect, _quarterTurns, _flipHorizontal, _highlights, outPath);
                _onSaved(outPath);
                Close();
            }
            catch (Exception ex)
            {
                _statusText.Text = "⚠ " + ex.Message;
            }
        };

        var cancelBtn = Ui.Secondary("Cancel");
        cancelBtn.Click += (_, _) => Close();

        var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        footer.Children.Add(saveBtn);
        footer.Children.Add(cancelBtn);
        footer.Children.Add(_statusText);

        var root = new StackPanel { Spacing = 10, Margin = new Thickness(18) };
        root.Children.Add(new TextBlock
        {
            Text = "Drag across the image below to crop a specific portion or draw red callout boxes around what the AI should focus on.",
            FontSize = Ui.Meta,
            Foreground = Ui.Brush(Ui.Muted),
            TextWrapping = TextWrapping.Wrap
        });
        root.Children.Add(topBar);
        root.Children.Add(canvasBorder);
        root.Children.Add(footer);
        Content = root;

        RefreshPreview();
    }

    private void RefreshPreview()
    {
        try
        {
            using var src = SKBitmap.Decode(_sourcePath);
            if (src is null) return;
            using var edited = ImageRegionEditor.ApplyEdits(src, _cropRect, _quarterTurns, _flipHorizontal, _highlights);
            _previewImage.Source = ProviderIdentityStyle.SkBitmapToAvalonia(edited);
            _statusText.Text = $"{edited.Width}×{edited.Height} px"
                + (_cropRect is not null ? " · cropped" : "")
                + (_highlights.Count > 0 ? $" · {_highlights.Count} highlight(s)" : "");
        }
        catch (Exception ex)
        {
            _statusText.Text = ex.Message;
        }
    }
}

// MARK: - Multi-Camera Capture Studio Dialog

internal sealed class CameraCaptureDialog : Window
{
    private readonly string _backupRoot;
    private readonly Action<List<string>> _onUsePhotos;
    private readonly ComboBox _cameraCombo = new() { MinWidth = 280 };
    private readonly CheckBox _keepMirroredBox = new() { Content = "Keep saved photo mirrored (leave off for readable text)", IsChecked = false };
    private readonly StackPanel _shotsPanel = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
    private readonly TextBlock _status = new() { FontSize = Ui.Meta, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly List<CameraDeviceInfo> _cameras;
    private readonly List<string> _capturedPaths = new();

    public CameraCaptureDialog(string backupRoot, Action<List<string>> onUsePhotos)
    {
        _backupRoot = backupRoot;
        _onUsePhotos = onUsePhotos;
        _cameras = PlatformCameraController.DiscoverAllCameras();

        Title = "Capture Photo From Any Camera";
        Width = 680;
        Height = 460;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        _cameraCombo.ItemsSource = _cameras.Select(c => c.DisplayLabel).ToList();
        _cameraCombo.SelectedIndex = 0;

        var snapBtn = Ui.Primary("📸 Snap Photo Now");
        snapBtn.Click += async (_, _) => await SnapAsync(0);

        var timerBtn = Ui.Secondary("⏱ 3s Timer");
        timerBtn.Click += async (_, _) => await SnapAsync(3);

        var useBtn = Ui.Primary("Use Photo(s) in Query");
        useBtn.Click += (_, _) =>
        {
            if (_capturedPaths.Count > 0)
            {
                _onUsePhotos(_capturedPaths.ToList());
                Close();
            }
        };

        var cancelBtn = Ui.Secondary("Cancel");
        cancelBtn.Click += (_, _) => Close();

        var row1 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row1.Children.Add(new TextBlock { Text = "Camera:", VerticalAlignment = VerticalAlignment.Center });
        row1.Children.Add(_cameraCombo);

        var row2 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row2.Children.Add(snapBtn);
        row2.Children.Add(timerBtn);
        row2.Children.Add(useBtn);
        row2.Children.Add(cancelBtn);

        var card = Ui.Card();
        var sp = new StackPanel { Spacing = 12 };
        sp.Children.Add(new TextBlock
        {
            Text = "Capture from any connected webcam, USB camera, or document camera",
            FontSize = Ui.H2,
            FontWeight = FontWeight.Bold
        });
        sp.Children.Add(row1);
        sp.Children.Add(_keepMirroredBox);
        sp.Children.Add(row2);
        sp.Children.Add(_status);
        sp.Children.Add(new ScrollViewer
        {
            HorizontalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Auto,
            Content = _shotsPanel,
            MinHeight = 120
        });
        card.Child = sp;
        Content = new Border { Margin = new Thickness(18), Child = card };
    }

    private async Task SnapAsync(int delaySeconds)
    {
        if (delaySeconds > 0)
        {
            for (int s = delaySeconds; s >= 1; s--)
            {
                _status.Text = $"Capturing in {s}…";
                await Task.Delay(1000);
            }
        }
        _status.Text = "Capturing frame from camera…";
        var cam = _cameras[Math.Clamp(_cameraCombo.SelectedIndex, 0, _cameras.Count - 1)];
        var path = await PlatformCameraController.CapturePhotoFromCameraAsync(cam, _backupRoot, _keepMirroredBox.IsChecked == true);
        if (path is not null && File.Exists(path))
        {
            _capturedPaths.Add(path);
            _status.Text = $"✓ Saved {Path.GetFileName(path)} ({_capturedPaths.Count} photo{(_capturedPaths.Count == 1 ? "" : "s")} ready)";
            RebuildShotsStrip();
        }
        else
        {
            _status.Text = "⚠ Could not capture directly from camera — check camera connection or permissions.";
        }
    }

    private void RebuildShotsStrip()
    {
        _shotsPanel.Children.Clear();
        for (int i = 0; i < _capturedPaths.Count; i++)
        {
            int idx = i;
            string p = _capturedPaths[i];
            var box = new StackPanel { Spacing = 4, Width = 130 };
            try
            {
                box.Children.Add(new Image { Source = new Bitmap(p), Height = 80, Stretch = Stretch.UniformToFill });
            }
            catch { }
            var cropBtn = new Button { Content = "Crop / Mark", FontSize = Ui.Small, HorizontalAlignment = HorizontalAlignment.Stretch };
            cropBtn.Click += async (_, _) =>
            {
                var dlg = new ImageCropMarkupDialog(p, _backupRoot, edited =>
                {
                    _capturedPaths[idx] = edited;
                    RebuildShotsStrip();
                });
                await dlg.ShowDialog(this);
            };
            box.Children.Add(cropBtn);
            _shotsPanel.Children.Add(box);
        }
    }
}

// MARK: - Plain-Language Conversation Compression Dialog

internal sealed class CompactChatDialog : Window
{
    private readonly List<ConversationCompactor.SourceChat> _sources;
    private readonly CompactOptions _options = new();
    private readonly TextBlock _savingsHeader = new() { FontSize = Ui.BodyL, FontWeight = FontWeight.Bold, Foreground = Ui.Brush(Ui.Good) };
    private readonly TextBox _previewBox = new() { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, Height = 220, FontSize = Ui.Small };
    private readonly TextBlock _status = new() { FontSize = Ui.Small, Foreground = Ui.Brush(Ui.Accent) };

    public CompactChatDialog(List<ConversationCompactor.SourceChat> sources)
    {
        _sources = sources;
        Title = sources.Count == 1 ? $"Compact \"{sources[0].Title}\"" : $"Compact & Merge {sources.Count} Conversations";
        Width = 680;
        Height = 560;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var levelCombo = new ComboBox
        {
            ItemsSource = new[] { "Quick Catch-Up (Fastest)", "Smart Balance (Recommended)", "Clean Full Copy" },
            SelectedIndex = 1,
            MinWidth = 260
        };
        levelCombo.SelectionChanged += (_, _) =>
        {
            _options.Level = levelCombo.SelectedIndex switch
            {
                0 => CompactLevel.KeyTakeaways,
                2 => CompactLevel.CleanFullCopy,
                _ => CompactLevel.SmartBalance
            };
            Recompute();
        };

        var keepQ = new CheckBox { Content = "Keep all my questions & instructions", IsChecked = true };
        var collapseDrafts = new CheckBox { Content = "Collapse older revised code & document drafts into latest version only", IsChecked = true };
        var openQs = new CheckBox { Content = "Highlight unanswered questions at the end", IsChecked = true };
        var attNotes = new CheckBox { Content = "Include attachment references & extracted file excerpts", IsChecked = true };

        foreach (var cb in new[] { keepQ, collapseDrafts, openQs, attNotes })
        {
            cb.IsCheckedChanged += (_, _) =>
            {
                _options.KeepAllUserQuestions = keepQ.IsChecked == true;
                _options.CollapseOlderDrafts = collapseDrafts.IsChecked == true;
                _options.IncludeUnansweredQuestions = openQs.IsChecked == true;
                _options.IncludeAttachmentNotes = attNotes.IsChecked == true;
                Recompute();
            };
        }

        var copyBtn = Ui.Primary("Copy Compacted Chat");
        copyBtn.Click += async (_, _) =>
        {
            if (Clipboard is not null)
            {
                await Clipboard.SetTextAsync(_previewBox.Text ?? "");
                _status.Text = "✓ Copied compacted conversation to clipboard.";
            }
        };

        var copyWebBtn = Ui.Secondary("Copy + Open chat.z.ai");
        copyWebBtn.Click += async (_, _) =>
        {
            if (Clipboard is not null)
                await Clipboard.SetTextAsync(_previewBox.Text ?? "");
            ReaderView.OpenUrl("https://chat.z.ai/");
            _status.Text = "✓ Copied and opened chat.z.ai — paste (Ctrl+V) into a new chat!";
        };

        var closeBtn = Ui.Secondary("Close");
        closeBtn.Click += (_, _) => Close();

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        actions.Children.Add(copyBtn);
        actions.Children.Add(copyWebBtn);
        actions.Children.Add(closeBtn);

        var sp = new StackPanel { Spacing = 10, Margin = new Thickness(18) };
        sp.Children.Add(_savingsHeader);
        sp.Children.Add(levelCombo);
        sp.Children.Add(keepQ);
        sp.Children.Add(collapseDrafts);
        sp.Children.Add(openQs);
        sp.Children.Add(attNotes);
        sp.Children.Add(_previewBox);
        sp.Children.Add(_status);
        sp.Children.Add(actions);
        Content = sp;

        Recompute();
    }

    private void Recompute()
    {
        var res = ConversationCompactor.Compact(_sources, _options);
        _savingsHeader.Text = res.PercentSaved > 0
            ? $"Shrunk by {res.PercentSaved}% · {res.OriginalPagesEstimate} page{(res.OriginalPagesEstimate == 1 ? "" : "s")} → {res.CompactedPagesEstimate} page{(res.CompactedPagesEstimate == 1 ? "" : "s")} (≈ {res.EstimatedTokens:N0} tokens)"
            : $"Clean Reference Copy · {res.CompactedPagesEstimate} page{(res.CompactedPagesEstimate == 1 ? "" : "s")} (≈ {res.EstimatedTokens:N0} tokens)";
        _previewBox.Text = res.Markdown;
    }
}

// MARK: - Cross-Provider Peer Review Dialog ("Second Opinion")

internal sealed class PeerReviewDialog : Window
{
    private readonly VaultStore _vault;
    private readonly PeerReviewTarget _target;
    private readonly Action<string> _onReviewSaved;
    private readonly ComboBox _providerCombo = new() { MinWidth = 240 };
    private readonly ComboBox _focusCombo = new() { MinWidth = 260 };
    private readonly TextBox _customBox = new() { Watermark = "Optional specific question for the reviewer AI…", MinHeight = 56, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap };
    private readonly CheckBox _includeAttsBox = new() { IsChecked = true };
    private readonly TextBlock _status = new() { FontSize = Ui.Small, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly List<string> _extraFiles = new();
    private readonly FollowUpProviderKind[] _providers = Enum.GetValues<FollowUpProviderKind>();
    private readonly PeerReviewFocus[] _focuses = Enum.GetValues<PeerReviewFocus>();

    public PeerReviewDialog(VaultStore vault, PeerReviewTarget target, Action<string> onReviewSaved)
    {
        _vault = vault;
        _target = target;
        _onReviewSaved = onReviewSaved;

        Title = "Get a Second Opinion from Another AI";
        Width = 650;
        Height = 520;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var settings = LocalSecretVault.LoadSettings();
        var suggested = FollowUpService.SuggestReviewerProvider(target.AssistantNode.ModelOrProvider, settings.PreferredProvider);

        _providerCombo.ItemsSource = _providers.Select(p => p.DisplayName()).ToList();
        _providerCombo.SelectedIndex = Math.Max(0, Array.IndexOf(_providers, suggested));

        _focusCombo.ItemsSource = _focuses.Select(f => f.DisplayName()).ToList();
        _focusCombo.SelectedIndex = 0;

        _includeAttsBox.Content = $"Include {target.RelatedAttachments.Count} conversation attachment(s) (photos, PDFs, files)";
        _includeAttsBox.IsVisible = target.RelatedAttachments.Count > 0;

        var screenBtn = Ui.Secondary("📸 Screen Portion");
        screenBtn.Click += async (_, _) =>
        {
            var p = await PlatformScreenCapture.CaptureInteractivePortionAsync(_vault.BackupRootPath, this);
            if (p is not null)
            {
                _extraFiles.Add(p);
                _status.Text = $"Attached screen capture ({_extraFiles.Count} extra file(s))";
            }
        };

        var camBtn = Ui.Secondary("📷 Camera…");
        camBtn.Click += async (_, _) =>
        {
            var dlg = new CameraCaptureDialog(_vault.BackupRootPath, urls =>
            {
                _extraFiles.AddRange(urls);
                _status.Text = $"Attached {_extraFiles.Count} capture/file(s)";
            });
            await dlg.ShowDialog(this);
        };

        var runBtn = Ui.Primary("✓ Run Second Opinion");
        runBtn.Click += async (_, _) => await ExecuteReviewAsync(runBtn);

        var cancelBtn = Ui.Secondary("Cancel");
        cancelBtn.Click += (_, _) => Close();

        var sp = new StackPanel { Spacing = 10, Margin = new Thickness(18) };
        sp.Children.Add(new TextBlock
        {
            Text = $"Reviewing response from {target.AssistantNode.ModelOrProvider} in \"{target.ChatTitle}\"",
            FontSize = Ui.BodyL,
            FontWeight = FontWeight.Bold,
            TextWrapping = TextWrapping.Wrap
        });
        sp.Children.Add(new Border
        {
            Background = Brushes.White,
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(10),
            Child = new TextBlock
            {
                Text = target.AssistantNode.Text.Length > 360 ? target.AssistantNode.Text[..360] + "…" : target.AssistantNode.Text,
                FontSize = Ui.Small,
                Foreground = Ui.Brush(Ui.Muted),
                TextWrapping = TextWrapping.Wrap
            }
        });

        var pRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        pRow.Children.Add(new TextBlock { Text = "Reviewer AI:", VerticalAlignment = VerticalAlignment.Center, MinWidth = 100 });
        pRow.Children.Add(_providerCombo);
        sp.Children.Add(pRow);

        var fRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        fRow.Children.Add(new TextBlock { Text = "Review Goal:", VerticalAlignment = VerticalAlignment.Center, MinWidth = 100 });
        fRow.Children.Add(_focusCombo);
        sp.Children.Add(fRow);

        sp.Children.Add(_customBox);
        if (target.RelatedAttachments.Count > 0)
            sp.Children.Add(_includeAttsBox);

        var capRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        capRow.Children.Add(screenBtn);
        capRow.Children.Add(camBtn);
        sp.Children.Add(capRow);

        sp.Children.Add(_status);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        actions.Children.Add(runBtn);
        actions.Children.Add(cancelBtn);
        sp.Children.Add(actions);

        Content = sp;
    }

    private async Task ExecuteReviewAsync(Button runBtn)
    {
        runBtn.IsEnabled = false;
        _status.Text = "⟳ Running independent Second Opinion…";
        try
        {
            var reviewer = _providers[Math.Clamp(_providerCombo.SelectedIndex, 0, _providers.Length - 1)];
            var focus = _focuses[Math.Clamp(_focusCombo.SelectedIndex, 0, _focuses.Length - 1)];
            var prepared = new List<PreparedMultimodalAttachment>();
            var extraRefs = new List<ContextSourceRef>();
            string? snap = _vault.FetchSession(_target.ChatId)?.LatestSnapshotFolder;

            if (_includeAttsBox.IsChecked == true)
            {
                foreach (var att in _target.RelatedAttachments.Take(6))
                {
                    if (att.ResolveFilePath(_vault.BackupRootPath, snap) is { } p
                        && MultimodalPreparer.PrepareFile(p, att.MimeType, att.ExtractedText) is { } prep)
                    {
                        prepared.Add(prep);
                        extraRefs.Add(new ContextSourceRef(
                            $"F{prepared.Count}", prep.Category == AttachmentCategory.Image ? "Photo" : "Attached File",
                            prep.FileName, _target.ChatTitle, _target.ChatId, _target.ChatTitle, att.MessageNodeId,
                            (prep.ExtractedText ?? "")[..Math.Min(260, (prep.ExtractedText ?? "").Length)], p));
                    }
                }
            }

            foreach (var fPath in _extraFiles)
            {
                if (MultimodalPreparer.PrepareFile(fPath) is { } prep)
                {
                    prepared.Add(prep);
                    extraRefs.Add(new ContextSourceRef(
                        $"F{prepared.Count}", prep.Category == AttachmentCategory.Image ? "Photo" : "Attached File",
                        prep.FileName, "Local Capture", null, null, null,
                        (prep.ExtractedText ?? "")[..Math.Min(260, (prep.ExtractedText ?? "").Length)], fPath));
                }
            }

            var outReply = await FollowUpService.ReviewResponseAsync(
                _target, reviewer, focus, _customBox.Text ?? "", prepared, extraRefs, LocalSecretVault.LoadSettings());

            if (!outReply.OpenedInBrowserOnly)
            {
                string promptSummary = $"Second opinion ({focus.DisplayName()}) on {_target.AssistantNode.ModelOrProvider}'s response"
                    + (string.IsNullOrWhiteSpace(_customBox.Text) ? "" : $": {_customBox.Text}");
                var saved = _vault.AppendFollowUpExchange(
                    _target.ChatId,
                    _target.AssistantNode.NodeId,
                    promptSummary,
                    outReply.ReplyText,
                    outReply.ProviderBadge,
                    MessageOriginKind.PeerReview,
                    null,
                    outReply.Provenance);
                _onReviewSaved(saved.AssistantNode.NodeId);
            }
            Close();
        }
        catch (Exception ex)
        {
            _status.Text = "⚠ " + ex.Message;
        }
        finally
        {
            runBtn.IsEnabled = true;
        }
    }
}

// MARK: - Cherry-Pick Workbench Dialog (Combine Pieces -> Ask Any AI -> Second Opinion -> Save to Vault)

internal sealed class CherryPickWorkbenchDialog : Window
{
    private readonly VaultStore _vault;
    private readonly List<CherryPickItem> _basket;
    private readonly Action<string> _onSavedSession;
    private readonly StackPanel _basketList = new() { Spacing = 6 };
    private readonly TextBox _trimEditor = new() { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, Height = 95, FontSize = Ui.Small, Watermark = "Select an item above to trim its excerpt or add a file note…" };
    private readonly ComboBox _primaryProviderCombo = new() { MinWidth = 220 };
    private readonly TextBox _questionBox = new() { Watermark = "Ask any question across these cherry-picked excerpts, photos & PDFs…", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 68 };
    private readonly TextBox _titleBox = new() { Text = "Cherry-Picked Synthesis", MinWidth = 220 };
    private readonly StackPanel _resultsPanel = new() { Spacing = 10 };
    private readonly TextBlock _status = new() { FontSize = Ui.Small, Foreground = Ui.Brush(Ui.Muted), TextWrapping = TextWrapping.Wrap };
    private readonly FollowUpProviderKind[] _providers = Enum.GetValues<FollowUpProviderKind>();

    private CherryPickItem? _selectedItem;
    private string _primaryReply = "";
    private string _primaryBadge = "";
    private ResponseProvenance? _primaryProvenance;
    private string _reviewReply = "";
    private string _reviewBadge = "";
    private ResponseProvenance? _reviewProvenance;

    public CherryPickWorkbenchDialog(VaultStore vault, List<CherryPickItem> basket, Action<string> onSavedSession)
    {
        _vault = vault;
        _basket = basket;
        _onSavedSession = onSavedSession;

        Title = "Cherry-Pick Workbench — Combine Pieces, Ask Any AI & Get a Second Opinion";
        Width = 940;
        Height = 650;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var settings = LocalSecretVault.LoadSettings();
        _primaryProviderCombo.ItemsSource = _providers.Select(p => p.DisplayName()).ToList();
        _primaryProviderCombo.SelectedIndex = Math.Max(0, Array.IndexOf(_providers, settings.PreferredProvider));

        _trimEditor.TextChanged += (_, _) =>
        {
            if (_selectedItem is not null)
                _selectedItem.EditableText = _trimEditor.Text ?? "";
        };

        var screenBtn = Ui.Secondary("📸 Screen Portion");
        screenBtn.Click += async (_, _) =>
        {
            var p = await PlatformScreenCapture.CaptureInteractivePortionAsync(_vault.BackupRootPath, this);
            if (p is not null) AddLocalFiles(new[] { p });
        };

        var camBtn = Ui.Secondary("📷 Camera…");
        camBtn.Click += async (_, _) =>
        {
            var dlg = new CameraCaptureDialog(_vault.BackupRootPath, AddLocalFiles);
            await dlg.ShowDialog(this);
        };

        var fileBtn = Ui.Secondary("📎 Add Photos / PDFs / Files…");
        fileBtn.Click += async (_, _) =>
        {
            var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
            {
                Title = "Add Photos, PDFs, or Files to Cherry-Pick Basket",
                AllowMultiple = true
            });
            AddLocalFiles(files.Select(f => f.TryGetLocalPath()).Where(p => !string.IsNullOrEmpty(p)).Cast<string>());
        };

        var topBar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        topBar.Children.Add(screenBtn);
        topBar.Children.Add(camBtn);
        topBar.Children.Add(fileBtn);

        // Left Column: Picked Basket + Trim Editor
        var leftCol = new StackPanel { Spacing = 8 };
        leftCol.Children.Add(new TextBlock { Text = "1. Picked Context Pieces ([S#] & [F#])", FontWeight = FontWeight.Bold });
        leftCol.Children.Add(new ScrollViewer { Content = _basketList, Height = 320 });
        leftCol.Children.Add(new TextBlock { Text = "Trim excerpt or add note for selected piece:", FontSize = Ui.Small, Foreground = Ui.Brush(Ui.Muted) });
        leftCol.Children.Add(_trimEditor);

        // Right Column: Ask Primary AI + Second Opinion + Provenance
        var askBtn = Ui.Primary("Ask Selected AI");
        askBtn.Click += async (_, _) => await RunPrimaryAskAsync(askBtn);

        var saveVaultBtn = Ui.Primary("💾 Save to Vault as Conversation");
        saveVaultBtn.Click += (_, _) => SaveToVault();

        var rightCol = new StackPanel { Spacing = 10 };
        rightCol.Children.Add(new TextBlock { Text = "2. Ask Any Service Provider & Review With Another", FontWeight = FontWeight.Bold });

        var provRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        provRow.Children.Add(new TextBlock { Text = "Provider:", VerticalAlignment = VerticalAlignment.Center });
        provRow.Children.Add(_primaryProviderCombo);
        provRow.Children.Add(new TextBlock { Text = "Vault Title:", VerticalAlignment = VerticalAlignment.Center });
        provRow.Children.Add(_titleBox);
        rightCol.Children.Add(provRow);

        rightCol.Children.Add(_questionBox);

        var askRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        askRow.Children.Add(askBtn);
        askRow.Children.Add(saveVaultBtn);
        rightCol.Children.Add(askRow);
        rightCol.Children.Add(_status);
        rightCol.Children.Add(new ScrollViewer { Content = _resultsPanel, Height = 310 });

        var split = new Grid { ColumnDefinitions = new ColumnDefinitions("340, 16, *") };
        var leftCard = Ui.Card(); leftCard.Child = leftCol;
        var rightCard = Ui.Card(); rightCard.Child = rightCol;
        split.Children.Add(leftCard);
        Grid.SetColumn(leftCard, 0);
        split.Children.Add(rightCard);
        Grid.SetColumn(rightCard, 2);

        var closeBtn = Ui.Secondary("Close");
        closeBtn.Click += (_, _) => Close();

        var root = new StackPanel { Spacing = 10, Margin = new Thickness(16) };
        root.Children.Add(topBar);
        root.Children.Add(split);
        root.Children.Add(closeBtn);
        Content = root;

        RebuildBasketList();
    }

    private void AddLocalFiles(IEnumerable<string> paths)
    {
        foreach (var p in paths)
        {
            string full = Path.GetFullPath(p);
            string id = "file|" + full;
            if (_basket.Any(b => b.Id == id)) continue;
            _basket.Add(new CherryPickItem
            {
                Id = id,
                Kind = CherryPickKind.LocalFile,
                LocalFilePath = full
            });
        }
        RebuildBasketList();
    }

    private void RebuildBasketList()
    {
        _basketList.Children.Clear();
        if (_basket.Count == 0)
        {
            _basketList.Children.Add(new TextBlock
            {
                Text = "Nothing picked yet — click '+ Pick' on any message, code block, or file in your chats, or add Screen/Camera/Files above.",
                FontSize = Ui.Small,
                Foreground = Ui.Brush(Ui.Muted),
                TextWrapping = TextWrapping.Wrap
            });
            return;
        }

        int sCount = 0, fCount = 0;
        for (int i = 0; i < _basket.Count; i++)
        {
            int idx = i;
            var item = _basket[i];
            string tag = item.IsAttachment ? $"F{++fCount}" : $"S{++sCount}";

            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            var cb = new CheckBox { IsChecked = item.IsIncluded };
            cb.IsCheckedChanged += (_, _) => item.IsIncluded = cb.IsChecked == true;
            row.Children.Add(cb);

            var selectBtn = new Button
            {
                Content = $"[{tag}] {item.Title}",
                FontSize = Ui.Small,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Width = 185
            };
            selectBtn.Click += (_, _) =>
            {
                _selectedItem = item;
                _trimEditor.Text = item.EditableText;
            };
            row.Children.Add(selectBtn);

            if (item.IsAttachment && item.LocalFilePath is { } lp && File.Exists(lp)
                && AttachmentRecord.Classify(lp, "file", null) == AttachmentCategory.Image)
            {
                var cropBtn = new Button { Content = "Crop", FontSize = Ui.Small, Padding = new Thickness(6, 2) };
                cropBtn.Click += async (_, _) =>
                {
                    var dlg = new ImageCropMarkupDialog(lp, _vault.BackupRootPath, edited =>
                    {
                        item.LocalFilePath = edited;
                        RebuildBasketList();
                    });
                    await dlg.ShowDialog(this);
                };
                row.Children.Add(cropBtn);
            }

            var delBtn = new Button { Content = "✕", FontSize = Ui.Small, Padding = new Thickness(6, 2) };
            delBtn.Click += (_, _) =>
            {
                _basket.RemoveAt(idx);
                RebuildBasketList();
            };
            row.Children.Add(delBtn);

            _basketList.Children.Add(row);
        }
    }

    private async Task RunPrimaryAskAsync(Button askBtn)
    {
        var q = (_questionBox.Text ?? "").Trim();
        if (q.Length == 0)
        {
            _status.Text = "Type a question first.";
            return;
        }
        askBtn.IsEnabled = false;
        _status.Text = "⟳ Querying selected provider with cherry-picked context…";
        try
        {
            var provider = _providers[Math.Clamp(_primaryProviderCombo.SelectedIndex, 0, _providers.Length - 1)];
            var assembled = CherryPickAssembler.Assemble(_basket, _vault);
            var outReply = await FollowUpService.AskCherryPickedAsync(
                assembled.ContextMarkdown, assembled.PreparedFiles, assembled.SourceRefs, q, provider, LocalSecretVault.LoadSettings());

            _primaryReply = outReply.ReplyText;
            _primaryBadge = outReply.ProviderBadge;
            _primaryProvenance = outReply.Provenance;
            _reviewReply = "";
            _reviewProvenance = null;
            _status.Text = $"✓ Answered by {_primaryBadge}";
            RebuildResultsPanel();
        }
        catch (Exception ex)
        {
            _status.Text = "⚠ " + ex.Message;
        }
        finally
        {
            askBtn.IsEnabled = true;
        }
    }

    private void RebuildResultsPanel()
    {
        _resultsPanel.Children.Clear();
        if (string.IsNullOrEmpty(_primaryReply)) return;

        var primaryCard = new Border
        {
            Background = Brushes.White,
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12)
        };
        var pStack = new StackPanel { Spacing = 8 };
        pStack.Children.Add(new TextBlock
        {
            Text = $"Response from {_primaryBadge}",
            FontWeight = FontWeight.Bold,
            Foreground = new SolidColorBrush(ProviderIdentityStyle.TintColor(_primaryBadge))
        });
        pStack.Children.Add(new SelectableTextBlock
        {
            Text = _primaryReply,
            FontSize = Ui.Body,
            TextWrapping = TextWrapping.Wrap
        });
        if (_primaryProvenance is { Sources.Count: > 0 })
            pStack.Children.Add(new ProvenanceAttributionControl(_primaryProvenance));

        // Inline Second Opinion Controls
        var reviewerCombo = new ComboBox
        {
            ItemsSource = _providers.Select(p => p.DisplayName()).ToList(),
            MinWidth = 200
        };
        var suggested = FollowUpService.SuggestReviewerProvider(_primaryBadge, LocalSecretVault.LoadSettings().PreferredProvider);
        reviewerCombo.SelectedIndex = Math.Max(0, Array.IndexOf(_providers, suggested));

        var revBtn = Ui.Secondary("✓ Get Second Opinion on This Reply");
        revBtn.Click += async (_, _) =>
        {
            revBtn.IsEnabled = false;
            _status.Text = "⟳ Running Second Opinion peer review…";
            try
            {
                var reviewer = _providers[Math.Clamp(reviewerCombo.SelectedIndex, 0, _providers.Length - 1)];
                var assembled = CherryPickAssembler.Assemble(_basket, _vault);
                long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                var synQ = new MessageNode
                {
                    ChatId = "workbench", NodeId = "wq", Role = "USER", TimestampMs = nowMs,
                    Text = $"{_questionBox.Text}\n\n{assembled.ContextMarkdown}", ContentHash = ""
                };
                var synA = new MessageNode
                {
                    ChatId = "workbench", NodeId = "wa", ParentId = "wq", Role = "ASSISTANT", TimestampMs = nowMs + 1,
                    Text = _primaryReply, ModelOrProvider = _primaryBadge, ContentHash = ""
                };
                var target = new PeerReviewTarget("workbench", _titleBox.Text ?? "Synthesis", synQ, synA, assembled.AttachmentRecords);
                var revOut = await FollowUpService.ReviewResponseAsync(
                    target, reviewer, PeerReviewFocus.AccuracyAndBlindSpots, "",
                    assembled.PreparedFiles, assembled.SourceRefs, LocalSecretVault.LoadSettings());
                _reviewReply = revOut.ReplyText;
                _reviewBadge = revOut.ProviderBadge;
                _reviewProvenance = revOut.Provenance;
                _status.Text = $"✓ Second opinion ready ({_reviewBadge})";
                RebuildResultsPanel();
            }
            catch (Exception ex)
            {
                _status.Text = "⚠ " + ex.Message;
            }
            finally
            {
                revBtn.IsEnabled = true;
            }
        };

        var revRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        revRow.Children.Add(reviewerCombo);
        revRow.Children.Add(revBtn);
        pStack.Children.Add(revRow);

        primaryCard.Child = pStack;
        _resultsPanel.Children.Add(primaryCard);

        if (!string.IsNullOrEmpty(_reviewReply))
        {
            var revCard = new Border
            {
                Background = Brushes.White,
                BorderBrush = Ui.Brush(Ui.PanelBorder),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(12)
            };
            var rStack = new StackPanel { Spacing = 8 };
            rStack.Children.Add(new TextBlock
            {
                Text = $"Second Opinion — {_reviewBadge}",
                FontWeight = FontWeight.Bold,
                Foreground = new SolidColorBrush(ProviderIdentityStyle.TintColor(_reviewBadge))
            });
            rStack.Children.Add(new SelectableTextBlock
            {
                Text = _reviewReply,
                FontSize = Ui.Body,
                TextWrapping = TextWrapping.Wrap
            });
            if (_reviewProvenance is { Sources.Count: > 0 })
                rStack.Children.Add(new ProvenanceAttributionControl(_reviewProvenance));
            revCard.Child = rStack;
            _resultsPanel.Children.Add(revCard);
        }
    }

    private void SaveToVault()
    {
        if (string.IsNullOrEmpty(_primaryReply))
        {
            _status.Text = "Ask a question first before saving.";
            return;
        }
        var assembled = CherryPickAssembler.Assemble(_basket, _vault);
        string title = string.IsNullOrWhiteSpace(_titleBox.Text) ? "Cherry-Picked Synthesis" : _titleBox.Text!.Trim();
        string newId = _vault.CreateCherryPickedSession(
            title, assembled.ContextMarkdown, _questionBox.Text ?? "", _primaryReply,
            _primaryBadge, assembled.AttachmentRecords, _primaryProvenance);

        if (!string.IsNullOrEmpty(_reviewReply))
        {
            _vault.AppendFollowUpExchange(
                newId, null, $"Second opinion request on {_primaryBadge}'s response:",
                _reviewReply, _reviewBadge, MessageOriginKind.PeerReview, null, _reviewProvenance);
        }

        _onSavedSession(newId);
        Close();
    }
}

// MARK: - Phone Companion QR & PSTN Bridge Dialog

internal sealed class PhoneCompanionDialog : Window
{
    public PhoneCompanionDialog()
    {
        Title = "Talk From Your Phone — Encrypted Wi-Fi / Tailscale QR & Optional Phone Call";
        Width = 620;
        Height = 520;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var cfg = new PhonePairingConfig();
        using var qrSkia = PhonePairingConfig.RenderPairingQrBitmap(cfg.PairingUrlString, 220);
        var qrImg = new Image
        {
            Source = ProviderIdentityStyle.SkBitmapToAvalonia(qrSkia),
            Width = 200,
            Height = 200,
            HorizontalAlignment = HorizontalAlignment.Center
        };

        var pstnBox = new TextBox { Watermark = "Optional Twilio / Telnyx number (e.g. +1 415 555 0199)" };
        var allowBox = new TextBox { Watermark = "Allowed Caller-ID number(s)" };
        var pinBox = new TextBox { Text = cfg.SpokenPin, Watermark = "4-digit spoken PIN" };

        var closeBtn = Ui.Primary("Done");
        closeBtn.Click += (_, _) => Close();

        var sp = new StackPanel { Spacing = 10, Margin = new Thickness(20) };
        sp.Children.Add(new TextBlock
        {
            Text = "1. Free Encrypted Companion (Wi-Fi or Tailscale)",
            FontSize = Ui.BodyL,
            FontWeight = FontWeight.Bold
        });
        sp.Children.Add(new TextBlock
        {
            Text = $"Scan with your phone camera to talk directly to this computer ({cfg.LanHost}:{cfg.Port}) with zero cloud fees:",
            FontSize = Ui.Small,
            Foreground = Ui.Brush(Ui.Muted),
            TextWrapping = TextWrapping.Wrap
        });
        sp.Children.Add(qrImg);
        sp.Children.Add(new SelectableTextBlock
        {
            Text = cfg.PairingUrlString,
            FontSize = Ui.Small,
            Foreground = Ui.Brush(Ui.Accent),
            HorizontalAlignment = HorizontalAlignment.Center
        });

        sp.Children.Add(new TextBlock
        {
            Text = "2. Optional Real Phone Call (Dial-In PSTN Bridge)",
            FontSize = Ui.BodyL,
            FontWeight = FontWeight.Bold,
            Margin = new Thickness(0, 8, 0, 0)
        });
        sp.Children.Add(pstnBox);
        sp.Children.Add(allowBox);
        sp.Children.Add(pinBox);
        sp.Children.Add(closeBtn);

        Content = sp;
    }
}
