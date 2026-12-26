// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Cross-platform .NET 10 (Windows 10/11 & Linux) Parity Suite for:
//   1. Left-Panel Inline Month Calendar (`SidebarInlineCalendarControl`, placed directly below Search Bar)
//   2. Bidirectional ZCode Project, Task, Subagent & Attachment Import/Export (`ZCodeVaultManager` + `ZCodeHubDialog`)
//   3. Streamlined 2-Option Google Gemini Setup + All 3 Gemini Sync Paths (`GeminiKeyHelper`, `GeminiVaultImporter`, `GeminiHubDialog`)
//   4. In-App Vault Concierge ("Ask How to Use" + User-Enabled "Drive App for Me" Switch + Tier-3 Safety Gate + 1-Click Undo)

using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using Microsoft.Data.Sqlite;

namespace ZaiChatRecovery.Desktop;

// ============================================================================
// 1. Left-Panel Inline Calendar Control (Placed Directly Below Search Bar)
// ============================================================================

internal sealed class SidebarInlineCalendarControl : UserControl
{
    private DateOnly _displayedMonth = new(DateTime.Now.Year, DateTime.Now.Month, 1);
    private DateOnly? _selectedDay;
    private TimeTravelMode _mode = TimeTravelMode.OnThisDay;
    private bool _expanded = true;
    private HashSet<DateOnly> _activeDays = new();

    private readonly TextBlock _monthLabel = new() { FontSize = Ui.Small, FontWeight = FontWeight.Bold, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _allDaysBtn = new() { Content = "All Days", FontSize = 11, Padding = new Thickness(6, 2), MinHeight = 22, IsVisible = false };
    private readonly Button _modeOnDayBtn = new() { Content = "On Day", FontSize = 11, Padding = new Thickness(8, 2), MinHeight = 22 };
    private readonly Button _modeAsOfBtn = new() { Content = "Vault As-Of", FontSize = 11, Padding = new Thickness(8, 2), MinHeight = 22 };
    private readonly Grid _daysGrid = new() { ColumnDefinitions = new("*,*,*,*,*,*,*") };
    private readonly StackPanel _bodyStack = new() { Spacing = 4 };

    public event Action<DateOnly?, TimeTravelMode>? SelectionChanged;

    public DateOnly? SelectedDay => _selectedDay;
    public TimeTravelMode Mode => _mode;

    public SidebarInlineCalendarControl()
    {
        var collapseBtn = new Button { Content = "▾", FontSize = 11, Padding = new Thickness(4, 1), MinHeight = 20 };
        collapseBtn.Click += (_, _) =>
        {
            _expanded = !_expanded;
            collapseBtn.Content = _expanded ? "▾" : "▸";
            _bodyStack.IsVisible = _expanded;
        };

        var prevBtn = new Button { Content = "‹", FontSize = 12, Padding = new Thickness(6, 1), MinHeight = 20 };
        prevBtn.Click += (_, _) => { _displayedMonth = _displayedMonth.AddMonths(-1); RebuildGrid(); };

        var nextBtn = new Button { Content = "›", FontSize = 12, Padding = new Thickness(6, 1), MinHeight = 20 };
        nextBtn.Click += (_, _) => { _displayedMonth = _displayedMonth.AddMonths(1); RebuildGrid(); };

        _allDaysBtn.Click += (_, _) => SetDateAndMode(null, _mode, notify: true);

        _modeOnDayBtn.Click += (_, _) => SetDateAndMode(_selectedDay, TimeTravelMode.OnThisDay, notify: _selectedDay is not null);
        _modeAsOfBtn.Click += (_, _) => SetDateAndMode(_selectedDay, TimeTravelMode.LibraryAsOfDay, notify: _selectedDay is not null);

        var header = new Grid { ColumnDefinitions = new("Auto,*,Auto,Auto,Auto") };
        header.Children.Add(collapseBtn); Grid.SetColumn(collapseBtn, 0);
        _monthLabel.Margin = new Thickness(6, 0, 0, 0);
        header.Children.Add(_monthLabel); Grid.SetColumn(_monthLabel, 1);
        _allDaysBtn.Margin = new Thickness(0, 0, 4, 0);
        header.Children.Add(_allDaysBtn); Grid.SetColumn(_allDaysBtn, 2);
        header.Children.Add(prevBtn); Grid.SetColumn(prevBtn, 3);
        nextBtn.Margin = new Thickness(2, 0, 0, 0);
        header.Children.Add(nextBtn); Grid.SetColumn(nextBtn, 4);

        var modeRow = new Grid { ColumnDefinitions = new("*,*"), Margin = new Thickness(0, 2, 0, 2) };
        _modeOnDayBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        _modeAsOfBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        _modeAsOfBtn.Margin = new Thickness(4, 0, 0, 0);
        modeRow.Children.Add(_modeOnDayBtn); Grid.SetColumn(_modeOnDayBtn, 0);
        modeRow.Children.Add(_modeAsOfBtn); Grid.SetColumn(_modeAsOfBtn, 1);

        _bodyStack.Children.Add(modeRow);
        _bodyStack.Children.Add(_daysGrid);

        var outer = new StackPanel { Spacing = 4 };
        outer.Children.Add(header);
        outer.Children.Add(_bodyStack);

        Content = new Border
        {
            Background = Ui.Brush(Ui.Bg),
            BorderBrush = Ui.Brush(Ui.PanelBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 6),
            Child = outer
        };

        RebuildGrid();
    }

    public void RefreshActiveDays(HashSet<DateOnly> days)
    {
        _activeDays = days;
        RebuildGrid();
    }

    public void SetDateAndMode(DateOnly? day, TimeTravelMode mode, bool notify = false)
    {
        _selectedDay = day;
        _mode = mode;
        if (day is { } d)
            _displayedMonth = new DateOnly(d.Year, d.Month, 1);
        RebuildGrid();
        if (notify)
            SelectionChanged?.Invoke(_selectedDay, _mode);
    }

    private void RebuildGrid()
    {
        _monthLabel.Text = _displayedMonth.ToDateTime(TimeOnly.MinValue).ToString("MMM yyyy", CultureInfo.InvariantCulture);
        _allDaysBtn.IsVisible = _selectedDay is not null;

        _modeOnDayBtn.FontWeight = _mode == TimeTravelMode.OnThisDay ? FontWeight.Bold : FontWeight.Normal;
        _modeAsOfBtn.FontWeight = _mode == TimeTravelMode.LibraryAsOfDay ? FontWeight.Bold : FontWeight.Normal;

        _daysGrid.Children.Clear();
        _daysGrid.RowDefinitions.Clear();

        string[] dows = { "S", "M", "T", "W", "T", "F", "S" };
        int firstDow = (int)_displayedMonth.DayOfWeek;
        int daysInMonth = DateTime.DaysInMonth(_displayedMonth.Year, _displayedMonth.Month);
        int totalCells = firstDow + daysInMonth;
        int rows = 1 + (totalCells + 6) / 7;
        for (int r = 0; r < rows; r++)
            _daysGrid.RowDefinitions.Add(new RowDefinition(GridLength.Auto));

        for (int c = 0; c < 7; c++)
        {
            var hdr = new TextBlock
            {
                Text = dows[c],
                FontSize = 10,
                FontWeight = FontWeight.SemiBold,
                Foreground = Ui.Brush(Ui.Muted),
                HorizontalAlignment = HorizontalAlignment.Center
            };
            _daysGrid.Children.Add(hdr);
            Grid.SetRow(hdr, 0);
            Grid.SetColumn(hdr, c);
        }

        var today = DateOnly.FromDateTime(DateTime.Now);
        for (int dayNum = 1; dayNum <= daysInMonth; dayNum++)
        {
            var curDay = new DateOnly(_displayedMonth.Year, _displayedMonth.Month, dayNum);
            int idx = firstDow + dayNum - 1;
            int row = 1 + idx / 7;
            int col = idx % 7;

            bool isSel = _selectedDay == curDay;
            bool hasAct = _activeDays.Contains(curDay);
            bool isToday = curDay == today;

            var btn = new Button
            {
                Content = hasAct && !isSel ? $"{dayNum}•" : dayNum.ToString(CultureInfo.InvariantCulture),
                FontSize = 10.5,
                FontWeight = (isSel || hasAct || isToday) ? FontWeight.Bold : FontWeight.Normal,
                Padding = new Thickness(2, 2),
                MinHeight = 22,
                MinWidth = 28,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Center,
                Background = isSel ? Ui.Brush(Ui.Accent) : Brushes.Transparent,
                Foreground = isSel ? Brushes.White : (hasAct ? Ui.Brush(Ui.Text) : Ui.Brush(Ui.Muted))
            };
            btn.Click += (_, _) =>
            {
                DateOnly? next = _selectedDay == curDay ? null : curDay;
                SetDateAndMode(next, _mode, notify: true);
            };
            _daysGrid.Children.Add(btn);
            Grid.SetRow(btn, row);
            Grid.SetColumn(btn, col);
        }
    }
}

// ============================================================================
// 2. ZCode Bidirectional Project, Task, Subagent & Attachment Manager
// ============================================================================

internal sealed record ZCodeStoreInspection(
    string DataRoot,
    bool Exists,
    int ProjectCount,
    int TaskCount,
    int SessionCount,
    int ArtifactFileCount,
    bool AppearsRunning
);

internal sealed record ZCodeImportReport(
    int ImportedProjects,
    int ImportedTasks,
    int ImportedSubagents,
    int ImportedAttachments,
    List<string> Warnings
);

internal sealed record ZCodeExportReport(
    string OutputPath,
    int ProjectCount,
    int TaskCount,
    int BundledAttachmentCount
);

internal static class ZCodeVaultManager
{
    public const string TransferExtension = ".zcodetransfer";

    public static string DefaultDataRoot()
    {
        var env = Environment.GetEnvironmentVariable("ZCODE_DATA_BASE_DIR")?.Trim();
        var baseDir = !string.IsNullOrEmpty(env)
            ? env
            : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return Path.Combine(baseDir, ".zcode");
    }

    public static string SuggestedTransferFileName(DateTime? now = null) =>
        $"ZCode Transfer {(now ?? DateTime.Now):yyyy-MM-dd}{TransferExtension}";

    public static bool IsExcludedSecretPath(string pathOrName)
    {
        var norm = pathOrName.Replace('\\', '/').ToLowerInvariant();
        var file = Path.GetFileName(norm);
        if (file is "credentials.json" or "provider_config.json" or ".env" or "id_rsa" or "id_ed25519")
            return true;
        if (file.StartsWith(".env.", StringComparison.Ordinal)
            || (file.StartsWith("bot-", StringComparison.Ordinal) && file.EndsWith(".json", StringComparison.Ordinal))
            || file.EndsWith(".pem", StringComparison.Ordinal)
            || file.EndsWith(".p12", StringComparison.Ordinal)
            || file.EndsWith(".key", StringComparison.Ordinal))
            return true;

        var segs = norm.Split('/', StringSplitOptions.RemoveEmptyEntries);
        return segs.Contains("certs") || segs.Contains(".ssh") || segs.Contains("node_modules") || segs.Contains(".git");
    }

    public static bool IsValidTaskId(string id) =>
        !string.IsNullOrEmpty(id)
        && id.Length <= 180
        && !id.Contains("..", StringComparison.Ordinal)
        && id.All(c => char.IsLetterOrDigit(c) || c is '_' or '-' or '.');

    public static string WorkspaceHash(string workspacePath, string? workspaceIdentity = null)
    {
        var key = !string.IsNullOrEmpty(workspaceIdentity) ? workspaceIdentity! : workspacePath;
        return VaultStore.Sha256Hex(key)[..12];
    }

    /// <summary>Snapshots a possibly-open WAL SQLite DB via SQLite Online Backup API (`BackupDatabase`),
    /// with `immutable=1` fallback when ZCode quit without `-shm`.</summary>
    public static void SnapshotSqliteDatabase(string sourcePath, string targetPath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(targetPath))!);
        using var src = OpenReadOnlySafe(sourcePath);
        var dstCsb = new SqliteConnectionStringBuilder
        {
            DataSource = targetPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Pooling = false
        };
        using (var dst = new SqliteConnection(dstCsb.ToString()))
        {
            dst.Open();
            src.BackupDatabase(dst);
            using var cmd = dst.CreateCommand();
            cmd.CommandText = "PRAGMA journal_mode = DELETE;";
            cmd.ExecuteNonQuery();
        }
        foreach (var suf in new[] { "-wal", "-shm" })
        {
            if (File.Exists(targetPath + suf))
            {
                try { File.Delete(targetPath + suf); } catch { }
            }
        }
    }

    private static SqliteConnection OpenReadOnlySafe(string sourcePath)
    {
        var csb = new SqliteConnectionStringBuilder
        {
            DataSource = sourcePath,
            Mode = SqliteOpenMode.ReadOnly,
            Pooling = false
        };
        var conn = new SqliteConnection(csb.ToString());
        try
        {
            conn.Open();
            using var probe = conn.CreateCommand();
            probe.CommandText = "PRAGMA query_only = ON; SELECT count(*) FROM sqlite_master;";
            probe.ExecuteScalar();
            return conn;
        }
        catch
        {
            conn.Dispose();
            var uriPath = new Uri(Path.GetFullPath(sourcePath)).AbsoluteUri + "?immutable=1";
            var immConn = new SqliteConnection($"Data Source={uriPath};Mode=ReadOnly;Pooling=False");
            immConn.Open();
            using var probe = immConn.CreateCommand();
            probe.CommandText = "PRAGMA query_only = ON; SELECT count(*) FROM sqlite_master;";
            probe.ExecuteScalar();
            return immConn;
        }
    }

    public static ZCodeStoreInspection InspectLocalStore(string? dataRoot = null)
    {
        var root = dataRoot ?? DefaultDataRoot();
        var idxPath = Path.Combine(root, "v2", "tasks-index.sqlite");
        var cliPath = Path.Combine(root, "cli", "db", "db.sqlite");
        if (!File.Exists(idxPath) || !File.Exists(cliPath))
            return new ZCodeStoreInspection(root, false, 0, 0, 0, 0, false);

        var tempDir = Path.Combine(Path.GetTempPath(), "zcode-inspect-" + Guid.NewGuid().ToString("N")[..10]);
        int pCount = 0, tCount = 0, sCount = 0;
        try
        {
            var idxSnap = Path.Combine(tempDir, "tasks-index.sqlite");
            var cliSnap = Path.Combine(tempDir, "db.sqlite");
            SnapshotSqliteDatabase(idxPath, idxSnap);
            SnapshotSqliteDatabase(cliPath, cliSnap);
            using var idx = OpenReadOnlySafe(idxSnap);
            using var cli = OpenReadOnlySafe(cliSnap);
            if (TableExists(idx, "projects"))
                pCount = ScalarInt(idx, "SELECT COUNT(*) FROM projects WHERE COALESCE(host_id, 'local') = 'local' AND deleted = 0;");
            if (TableExists(idx, "tasks"))
                tCount = ScalarInt(idx, "SELECT COUNT(*) FROM tasks WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND COALESCE(host_id, '') IN ('', 'local');");
            if (TableExists(cli, "session"))
                sCount = ScalarInt(cli, "SELECT COUNT(*) FROM session;");
        }
        catch { }
        finally
        {
            try { if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true); } catch { }
        }

        int artFiles = 0;
        foreach (var sub in new[] { "cli/artifacts", "cli/exec", "cli/agents", "cli/sessions", "v2/sessions" })
        {
            var dir = Path.Combine(root, sub.Replace('/', Path.DirectorySeparatorChar));
            if (Directory.Exists(dir))
            {
                try
                {
                    artFiles += Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories)
                        .Count(f => !IsExcludedSecretPath(f));
                }
                catch { }
            }
        }
        bool running = File.Exists(Path.Combine(root, "v2", "tasks-index.lock"))
                    || File.Exists(Path.Combine(root, "cli", "db", "db.lock"));
        return new ZCodeStoreInspection(root, true, pCount, tCount, sCount, artFiles, running);
    }

    public static ZCodeImportReport ImportFromLiveStore(
        string dataRoot,
        VaultStore vault,
        bool includeOrphanSessions = true,
        bool snapshotWorkspaceDocs = true)
    {
        var tempStage = Path.Combine(Path.GetTempPath(), "zcode-live-" + Guid.NewGuid().ToString("N")[..12]);
        try
        {
            var archiveDir = Path.Combine(tempStage, "archive");
            ExportLiveStoreToDirectory(dataRoot, archiveDir, bundleAttachments: true, includeOrphanSessions, snapshotWorkspaceDocs);
            return ImportFromArchiveOrDirectory(archiveDir, vault);
        }
        finally
        {
            try { if (Directory.Exists(tempStage)) Directory.Delete(tempStage, recursive: true); } catch { }
        }
    }

    public static ZCodeImportReport ImportFromArchiveOrDirectory(string path, VaultStore vault)
    {
        if (Directory.Exists(path) && File.Exists(Path.Combine(path, "v2", "tasks-index.sqlite")))
            return ImportFromLiveStore(path, vault);

        Func<List<string>> listFiles;
        Func<string, byte[]> readBytes;
        ZipArchive? zip = null;

        try
        {
            if (Directory.Exists(path))
            {
                var fullRoot = Path.GetFullPath(path);
                listFiles = () => Directory.EnumerateFiles(fullRoot, "*", SearchOption.AllDirectories)
                    .Select(f => Path.GetRelativePath(fullRoot, f).Replace('\\', '/'))
                    .OrderBy(s => s, StringComparer.Ordinal)
                    .ToList();
                readBytes = rel =>
                {
                    var norm = rel.Replace('\\', '/');
                    if (norm.Contains("..", StringComparison.Ordinal) || norm.Contains('\0'))
                        throw new InvalidOperationException("Unsafe archive path: " + rel);
                    return File.ReadAllBytes(Path.Combine(fullRoot, norm.Replace('/', Path.DirectorySeparatorChar)));
                };
            }
            else if (File.Exists(path))
            {
                zip = ZipFile.OpenRead(path);
                var rawEntries = zip.Entries
                    .Where(e => !string.IsNullOrEmpty(e.Name))
                    .ToDictionary(e => e.FullName.Replace('\\', '/'), e => e, StringComparer.Ordinal);
                foreach (var k in rawEntries.Keys)
                {
                    if (k.Contains('\0') || k.Split('/').Contains(".."))
                        throw new InvalidOperationException("Refused unsafe path inside transfer archive: " + k);
                }

                // Strip common top-level directory (`ZCode Transfer YYYY-MM-DD/...`)
                var tops = rawEntries.Keys.Select(k => k.Split('/')[0]).Distinct(StringComparer.Ordinal).ToList();
                Dictionary<string, ZipArchiveEntry> map;
                if (tops.Count == 1 && rawEntries.Keys.All(k => k.StartsWith(tops[0] + "/", StringComparison.Ordinal)))
                {
                    int skip = tops[0].Length + 1;
                    map = rawEntries.ToDictionary(kv => kv.Key[skip..], kv => kv.Value, StringComparer.Ordinal);
                }
                else
                {
                    map = rawEntries;
                }

                listFiles = () => map.Keys.OrderBy(k => k, StringComparer.Ordinal).ToList();
                readBytes = rel =>
                {
                    if (!map.TryGetValue(rel, out var entry))
                        throw new FileNotFoundException($"Entry '{rel}' missing in {Path.GetFileName(path)}");
                    using var s = entry.Open();
                    using var ms = new MemoryStream();
                    s.CopyTo(ms);
                    return ms.ToArray();
                };
            }
            else
            {
                throw new FileNotFoundException("ZCode source not found: " + path);
            }

            // Validate `manifest.json`
            using var manifestDoc = JsonDocument.Parse(readBytes("manifest.json"));
            var mRoot = manifestDoc.RootElement;
            if (Recovery.Str(mRoot, "format") != "zcode-export")
                throw new InvalidOperationException("Not a valid ZCode export (manifest.json format != zcode-export).");

            if (mRoot.TryGetProperty("files", out var filesObj) && filesObj.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in filesObj.EnumerateObject())
                {
                    var bytes = readBytes(prop.Name);
                    var actualSha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
                    var expectedSha = Recovery.Str(prop.Value, "sha256");
                    if (!string.IsNullOrEmpty(expectedSha) && !string.Equals(actualSha, expectedSha, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException($"SHA-256 verification failed for '{prop.Name}'.");
                }
            }

            var warnings = new List<string>();
            using var projDoc = JsonDocument.Parse(readBytes("projects.json"));
            var pRoot = projDoc.RootElement;

            var rootsByProj = new Dictionary<string, List<(string Path, bool Primary, int Pos)>>(StringComparer.Ordinal);
            if (pRoot.TryGetProperty("project_roots", out var rootsArr) && rootsArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var r in rootsArr.EnumerateArray())
                {
                    string pid = Recovery.Str(r, "project_id") ?? "";
                    string rp = Recovery.Str(r, "root_path") ?? "";
                    if (pid.Length == 0 || rp.Length == 0) continue;
                    bool prim = (SafeJson.Long(r, "is_primary") ?? 0) != 0;
                    int pos = (int)(SafeJson.Long(r, "position") ?? 0);
                    if (!rootsByProj.TryGetValue(pid, out var rl)) rootsByProj[pid] = rl = new();
                    rl.Add((rp, prim, pos));
                }
            }

            var projNames = new Dictionary<string, string>(StringComparer.Ordinal);
            int projCount = 0;
            if (pRoot.TryGetProperty("projects", out var projsArr) && projsArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var p in projsArr.EnumerateArray())
                {
                    string pid = Recovery.Str(p, "project_id") ?? "";
                    if (pid.Length == 0) continue;
                    string name = Recovery.Str(p, "name") ?? pid;
                    var ordered = (rootsByProj.GetValueOrDefault(pid) ?? new())
                        .OrderBy(x => x.Primary ? 0 : 1).ThenBy(x => x.Pos).Select(x => x.Path).ToList();
                    projNames[pid] = name;
                    vault.UpsertZCodeProject(new ZCodeProjectSummary
                    {
                        ProjectId = pid,
                        Name = name,
                        Position = (int)(SafeJson.Long(p, "position") ?? projCount),
                        IsPinned = (SafeJson.Long(p, "pinned") ?? 0) != 0,
                        PrimaryRootPath = ordered.FirstOrDefault() ?? "",
                        RootPaths = ordered,
                        CreatedAtMs = NormalizeMs(SafeJson.Long(p, "created_at") ?? 0),
                        UpdatedAtMs = NormalizeMs(SafeJson.Long(p, "updated_at") ?? 0)
                    });
                    projCount++;
                }
            }

            var allFiles = listFiles();
            var bundledByTask = allFiles
                .Where(f => f.StartsWith("attachments/", StringComparison.Ordinal) && !IsExcludedSecretPath(f))
                .Select(f => (Parts: f.Split('/', 3), Full: f))
                .Where(x => x.Parts.Length == 3)
                .GroupBy(x => x.Parts[1], StringComparer.Ordinal)
                .ToDictionary(g => g.Key, g => g.Select(x => x.Full).ToList(), StringComparer.Ordinal);

            using var tasksDoc = JsonDocument.Parse(readBytes("tasks.json"));
            int taskCount = 0, subCount = 0, attCount = 0;
            long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

            if (tasksDoc.RootElement.TryGetProperty("tasks", out var tasksArr) && tasksArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var t in tasksArr.EnumerateArray())
                {
                    string tid = Recovery.Str(t, "task_id") ?? "";
                    if (!IsValidTaskId(tid)) continue;
                    string chatId = tid.StartsWith("zcode:", StringComparison.Ordinal) ? tid : "zcode:" + tid;
                    string title = Recovery.Str(t, "title") ?? $"ZCode Task {tid}";
                    if (string.IsNullOrWhiteSpace(title)) title = $"ZCode Task {tid}";
                    string? pid = Recovery.Str(t, "project_id");
                    if (string.IsNullOrWhiteSpace(pid)) pid = null;
                    string? ws = Recovery.Str(t, "workspace_path") ?? Recovery.Str(t, "root_path");
                    long crMs = NormalizeMs(SafeJson.Long(t, "created_at") ?? nowMs);
                    long upMs = Math.Max(crMs, NormalizeMs(SafeJson.Long(t, "updated_at") ?? crMs));
                    string folder = pid is not null && projNames.TryGetValue(pid, out var pn) ? $"ZCode · {pn}" : "ZCode · Uncategorized";

                    byte[]? sessBytes = null;
                    try { sessBytes = readBytes($"sessions/{tid}.json"); } catch { }

                    var parsed = ParseZCodeSession(chatId, title, tid, crMs, Recovery.Str(t, "model") ?? "ZCode Agent",
                        sessBytes, bundledByTask.GetValueOrDefault(tid) ?? new(), readBytes, vault);

                    subCount += parsed.Subagents;
                    attCount += parsed.SavedAtts;
                    parsed.Meta.ZCodeMode = Recovery.Str(t, "mode");
                    parsed.Meta.ZCodeModel = Recovery.Str(t, "model");

                    vault.UpsertSessionGraph(
                        chatId, "ZCode Local", title, crMs, upMs, nowMs,
                        parsed.Nodes.LastOrDefault()?.NodeId, parsed.Nodes, null,
                        SessionOnlineState.OfflineOnly, RevisionChangeKind.ZCodeImported,
                        $"Imported from ZCode ({parsed.Nodes.Count} turns)",
                        SessionSourceKind.ZCode, pid, ws, parsed.Meta, folder);
                    taskCount++;
                }
            }

            return new ZCodeImportReport(projCount, taskCount, subCount, attCount, warnings);
        }
        finally
        {
            zip?.Dispose();
        }
    }

    private static (List<MessageNode> Nodes, SessionExtraMetadata Meta, int Subagents, int SavedAtts) ParseZCodeSession(
        string chatId, string chatTitle, string taskId, long fallbackMs, string fallbackModel,
        byte[]? sessionBytes, List<string> bundledRelPaths, Func<string, byte[]> readBytes, VaultStore vault)
    {
        var meta = new SessionExtraMetadata();
        var nodes = new List<MessageNode>();
        int savedAtts = 0;

        if (sessionBytes is { Length: > 0 })
        {
            using var doc = JsonDocument.Parse(sessionBytes);
            var root = doc.RootElement;

            var sessions = root.TryGetProperty("session", out var sEl) && sEl.ValueKind == JsonValueKind.Array
                ? sEl.EnumerateArray().ToList() : new List<JsonElement>();
            var messages = root.TryGetProperty("message", out var mEl) && mEl.ValueKind == JsonValueKind.Array
                ? mEl.EnumerateArray().ToList() : new List<JsonElement>();
            var parts = root.TryGetProperty("part", out var pEl) && pEl.ValueKind == JsonValueKind.Array
                ? pEl.EnumerateArray().ToList() : new List<JsonElement>();
            var todos = root.TryGetProperty("todo", out var tdEl) && tdEl.ValueKind == JsonValueKind.Array
                ? tdEl.EnumerateArray().ToList() : new List<JsonElement>();

            var subSessions = sessions.Where(s =>
            {
                string sid = Recovery.Str(s, "id") ?? "";
                string par = Recovery.Str(s, "parent_id") ?? "";
                return sid != taskId && par.Length > 0;
            }).ToList();
            meta.SubagentCount = subSessions.Count;

            foreach (var td in todos)
            {
                string c = Recovery.Str(td, "content") ?? "";
                if (c.Length > 0)
                {
                    meta.Todos.Add(new ZCodeTodoItem(
                        c,
                        Recovery.Str(td, "status") ?? "pending",
                        Recovery.Str(td, "priority") ?? "medium",
                        (int)(SafeJson.Long(td, "position") ?? 0)));
                }
            }
            meta.Todos.Sort((a, b) => a.Position.CompareTo(b.Position));

            var partsByMsg = parts
                .GroupBy(p => Recovery.Str(p, "message_id") ?? "", StringComparer.Ordinal)
                .ToDictionary(g => g.Key, g => g.OrderBy(p => SafeJson.Long(p, "sequence") ?? long.MaxValue).ToList(), StringComparer.Ordinal);

            var msgsBySess = messages
                .GroupBy(m => Recovery.Str(m, "session_id") ?? "", StringComparer.Ordinal)
                .ToDictionary(g => g.Key, g => g.OrderBy(m => SafeJson.Long(m, "sequence") ?? long.MaxValue).ToList(), StringComparer.Ordinal);

            var rootMsgs = msgsBySess.GetValueOrDefault(taskId) ?? new List<JsonElement>();
            string? prevId = null;
            for (int i = 0; i < rootMsgs.Count; i++)
            {
                var m = rootMsgs[i];
                string mid = Recovery.Str(m, "id") ?? $"msg-{i}";
                long ts = Math.Max(fallbackMs, NormalizeMs(SafeJson.Long(m, "time_created") ?? fallbackMs));
                using var mDataDoc = ParseNestedJson(m, "data");
                var mData = mDataDoc.RootElement;
                string rawRole = (Recovery.Str(mData, "role") ?? "assistant").ToUpperInvariant();
                string role = rawRole.Contains("USER", StringComparison.Ordinal) ? "USER" : "ASSISTANT";
                string model = Recovery.Str(mData, "model") ?? (role == "USER" ? "You" : fallbackModel);

                var prose = new List<string>();
                var thinking = new List<string>();
                if (partsByMsg.TryGetValue(mid, out var mParts))
                {
                    foreach (var pr in mParts)
                    {
                        using var pDoc = ParseNestedJson(pr, "data");
                        var pd = pDoc.RootElement;
                        string pt = (Recovery.Str(pd, "type") ?? "text").ToLowerInvariant();
                        string txt = Recovery.Str(pd, "text") ?? Recovery.Str(pd, "content") ?? "";
                        if (pt is "reasoning" or "thinking" or "thought")
                        {
                            if (txt.Length > 0) thinking.Add(txt);
                        }
                        else if (txt.Length > 0)
                        {
                            prose.Add(txt);
                        }
                    }
                }
                string body = string.Join("\n\n", prose).Trim();
                if (body.Length == 0) body = "(Tool / step turn)";
                var node = new MessageNode
                {
                    ChatId = chatId, NodeId = mid, ParentId = prevId,
                    Role = role, TimestampMs = ts + i, Text = body,
                    Thinking = string.Join("\n\n", thinking),
                    ModelOrProvider = role == "USER" ? "You" : $"ZCode ({model})",
                    Origin = MessageOriginKind.ZCodeImport,
                    ContentHash = VaultStore.Sha256Hex($"{role}|{body}")
                };
                if (nodes.Count > 0) nodes[^1].ChildrenIds.Add(mid);
                nodes.Add(node);
                prevId = mid;
            }

            foreach (var sub in subSessions)
            {
                string sid = Recovery.Str(sub, "id") ?? "";
                if (!msgsBySess.TryGetValue(sid, out var sMsgs) || sMsgs.Count == 0) continue;
                var sb = new StringBuilder($"### Subagent Thread: {Recovery.Str(sub, "title") ?? sid} (`{sid}`)\n\n");
                foreach (var sm in sMsgs)
                {
                    string mid = Recovery.Str(sm, "id") ?? "";
                    if (partsByMsg.TryGetValue(mid, out var sps))
                    {
                        foreach (var sp in sps)
                        {
                            using var pDoc = ParseNestedJson(sp, "data");
                            var t = Recovery.Str(pDoc.RootElement, "text");
                            if (!string.IsNullOrWhiteSpace(t)) sb.AppendLine(t).AppendLine();
                        }
                    }
                }
                string subNodeId = "subagent-" + sid;
                string subBody = sb.ToString().Trim();
                var subNode = new MessageNode
                {
                    ChatId = chatId, NodeId = subNodeId, ParentId = prevId,
                    Role = "ASSISTANT", TimestampMs = fallbackMs + 500, Text = subBody,
                    ModelOrProvider = "ZCode Subagent", Origin = MessageOriginKind.ZCodeImport,
                    ContentHash = VaultStore.Sha256Hex(subBody)
                };
                if (nodes.Count > 0) nodes[^1].ChildrenIds.Add(subNodeId);
                nodes.Add(subNode);
                prevId = subNodeId;
            }
        }

        if (nodes.Count == 0)
        {
            nodes.Add(new MessageNode
            {
                ChatId = chatId, NodeId = "zcode-root-" + taskId,
                Role = "USER", TimestampMs = fallbackMs,
                Text = $"Imported ZCode task **{chatTitle}** (`{taskId}`).",
                ModelOrProvider = "You", Origin = MessageOriginKind.ZCodeImport,
                ContentHash = VaultStore.Sha256Hex(taskId)
            });
        }

        int idxAtt = 0;
        foreach (var rel in bundledRelPaths)
        {
            if (IsExcludedSecretPath(rel)) continue;
            byte[] bytes;
            try { bytes = readBytes(rel); } catch { continue; }
            if (bytes.Length == 0) continue;
            string name = Path.GetFileName(rel);
            var stored = vault.StoreManagedAttachmentData(bytes, name, "zcode");
            var cat = AttachmentRecord.Classify(name, "file", null);
            var extracted = AttachmentTextExtractor.ExtractText(stored.AbsPath, cat);
            nodes[0].Attachments.Add(new AttachmentRecord
            {
                Id = $"{chatId}|{nodes[0].NodeId}|zcode-{idxAtt++}|{name}",
                ChatId = chatId, ChatTitle = chatTitle, MessageNodeId = nodes[0].NodeId,
                Role = nodes[0].Role, TimestampMs = nodes[0].TimestampMs,
                ZFileId = "zcode-" + stored.Sha256[..16],
                Name = name, Kind = cat == AttachmentCategory.Image ? "image" : "file",
                DeclaredSize = stored.Size, ActualSize = stored.Size, Sha256 = stored.Sha256,
                LocalRelativePath = stored.RelPath, AbsoluteOverridePath = stored.AbsPath,
                OnlineState = AttachmentOnlineState.LocalOnly, OfflineState = AttachmentOfflineState.VerifiedOnDisk,
                ExtractedText = extracted
            });
            savedAtts++;
        }

        return (nodes, meta, meta.SubagentCount, savedAtts);
    }

    public static ZCodeExportReport ExportVaultZCodeProjects(
        VaultStore vault,
        string destinationPath,
        string? onlyProjectId = null,
        bool bundleAttachments = true)
    {
        bool asTransferZip = destinationPath.EndsWith(TransferExtension, StringComparison.OrdinalIgnoreCase);
        var staging = Path.Combine(Path.GetTempPath(), "zcode-exp-" + Guid.NewGuid().ToString("N")[..12]);
        var outDir = asTransferZip ? Path.Combine(staging, "export") : destinationPath;
        Directory.CreateDirectory(outDir);

        try
        {
            var manifestFiles = new JsonObject();
            void WriteTracked(string relPath, byte[] bytes)
            {
                var full = Path.Combine(outDir, relPath.Replace('/', Path.DirectorySeparatorChar));
                Directory.CreateDirectory(Path.GetDirectoryName(full)!);
                File.WriteAllBytes(full, bytes);
                manifestFiles[relPath] = new JsonObject
                {
                    ["sha256"] = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                    ["bytes"] = bytes.LongLength
                };
            }

            var projs = vault.FetchZCodeProjects()
                .Where(p => onlyProjectId is null || p.ProjectId == onlyProjectId)
                .ToList();
            var sessions = vault.FetchAllSessions()
                .Where(s => s.SourceKind == SessionSourceKind.ZCode && (onlyProjectId is null || s.ProjectId == onlyProjectId))
                .ToList();

            var projsJson = new JsonArray();
            var rootsJson = new JsonArray();
            foreach (var p in projs)
            {
                projsJson.Add(new JsonObject
                {
                    ["project_id"] = p.ProjectId, ["host_id"] = "local", ["name"] = p.Name,
                    ["position"] = p.Position, ["pinned"] = p.IsPinned ? 1 : 0, ["deleted"] = 0,
                    ["created_at"] = p.CreatedAtMs, ["updated_at"] = p.UpdatedAtMs
                });
                for (int i = 0; i < p.RootPaths.Count; i++)
                {
                    rootsJson.Add(new JsonObject
                    {
                        ["project_id"] = p.ProjectId, ["root_path"] = p.RootPaths[i],
                        ["position"] = i, ["is_primary"] = i == 0 ? 1 : 0
                    });
                }
            }

            var tasksJson = new JsonArray();
            int bundledCount = 0;
            foreach (var s in sessions)
            {
                string rawTid = s.Id.StartsWith("zcode:", StringComparison.Ordinal) ? s.Id[6..] : s.Id;
                string tid = IsValidTaskId(rawTid) ? rawTid : "sess_" + VaultStore.Sha256Hex(s.Id)[..16];
                string ws = s.WorkspacePath ?? "/workspace";

                tasksJson.Add(new JsonObject
                {
                    ["workspace_key"] = ws, ["workspace_path"] = ws, ["task_id"] = tid,
                    ["title"] = s.Title, ["mode"] = s.Metadata.ZCodeMode ?? "build",
                    ["created_at"] = s.CreatedAtMs, ["updated_at"] = s.UpdatedAtMs,
                    ["pinned"] = s.IsPinned ? 1 : 0, ["deleted"] = 0, ["host_id"] = "local",
                    ["root_path"] = ws, ["project_id"] = s.ProjectId, ["meta_json"] = "{}"
                });

                var thread = vault.FetchConversationThread(s.Id).Messages;
                var mArr = new JsonArray();
                var pArr = new JsonArray();
                for (int i = 0; i < thread.Count; i++)
                {
                    var m = thread[i];
                    mArr.Add(new JsonObject
                    {
                        ["id"] = m.NodeId, ["session_id"] = tid, ["sequence"] = i,
                        ["time_created"] = m.TimestampMs, ["time_updated"] = m.TimestampMs,
                        ["data"] = JsonSerializer.Serialize(new { role = m.IsUser ? "user" : "assistant", id = m.NodeId })
                    });
                    pArr.Add(new JsonObject
                    {
                        ["id"] = m.NodeId + "-p0", ["message_id"] = m.NodeId, ["session_id"] = tid, ["sequence"] = 0,
                        ["time_created"] = m.TimestampMs, ["time_updated"] = m.TimestampMs,
                        ["data"] = JsonSerializer.Serialize(new { type = "text", text = m.Text })
                    });
                }
                var sessFile = new JsonObject
                {
                    ["taskId"] = tid,
                    ["session"] = new JsonArray(new JsonObject
                    {
                        ["id"] = tid, ["project_id"] = s.ProjectId ?? "default", ["slug"] = tid,
                        ["directory"] = ws, ["title"] = s.Title, ["version"] = "2026.12",
                        ["time_created"] = s.CreatedAtMs, ["time_updated"] = s.UpdatedAtMs
                    }),
                    ["message"] = mArr,
                    ["part"] = pArr,
                    ["todo"] = new JsonArray()
                };
                WriteTracked($"sessions/{tid}.json", Encoding.UTF8.GetBytes(sessFile.ToJsonString()));

                if (bundleAttachments)
                {
                    foreach (var att in vault.FetchAttachments(s.Id))
                    {
                        if (att.ResolveFilePath(vault.BackupRootPath, s.LatestSnapshotFolder) is { } fPath
                            && !IsExcludedSecretPath(fPath) && File.Exists(fPath))
                        {
                            var safe = Path.GetFileName(att.Name);
                            WriteTracked($"attachments/{tid}/{safe}", File.ReadAllBytes(fPath));
                            bundledCount++;
                        }
                    }
                }
            }

            WriteTracked("projects.json", Encoding.UTF8.GetBytes(new JsonObject
            {
                ["projects"] = projsJson, ["project_roots"] = rootsJson, ["roots"] = new JsonObject(), ["groups"] = new JsonObject()
            }.ToJsonString(new JsonSerializerOptions { WriteIndented = true })));

            WriteTracked("tasks.json", Encoding.UTF8.GetBytes(new JsonObject { ["tasks"] = tasksJson }
                .ToJsonString(new JsonSerializerOptions { WriteIndented = true })));

            var manifest = new JsonObject
            {
                ["format"] = "zcode-export",
                ["formatVersion"] = 1,
                ["createdAt"] = DateTimeOffset.UtcNow.ToString("O"),
                ["counts"] = new JsonObject { ["projects"] = projs.Count, ["tasks"] = sessions.Count, ["attachments"] = bundledCount },
                ["files"] = manifestFiles
            };
            File.WriteAllBytes(Path.Combine(outDir, "manifest.json"),
                Encoding.UTF8.GetBytes(manifest.ToJsonString(new JsonSerializerOptions { WriteIndented = true })));

            if (asTransferZip)
                PackDirectoryToTransferZip(outDir, destinationPath);

            return new ZCodeExportReport(destinationPath, projs.Count, sessions.Count, bundledCount);
        }
        finally
        {
            if (asTransferZip)
            {
                try { if (Directory.Exists(staging)) Directory.Delete(staging, recursive: true); } catch { }
            }
        }
    }

    private static void ExportLiveStoreToDirectory(
        string dataRoot, string outDir, bool bundleAttachments, bool includeOrphanSessions, bool snapshotWorkspaceDocs)
    {
        var idxPath = Path.Combine(dataRoot, "v2", "tasks-index.sqlite");
        var cliPath = Path.Combine(dataRoot, "cli", "db", "db.sqlite");
        var tempSnap = Path.Combine(Path.GetTempPath(), "zcode-snap-" + Guid.NewGuid().ToString("N")[..10]);
        Directory.CreateDirectory(outDir);

        try
        {
            var idxSnap = Path.Combine(tempSnap, "tasks-index.sqlite");
            var cliSnap = Path.Combine(tempSnap, "db.sqlite");
            SnapshotSqliteDatabase(idxPath, idxSnap);
            SnapshotSqliteDatabase(cliPath, cliSnap);

            using var idx = OpenReadOnlySafe(idxSnap);
            using var cli = OpenReadOnlySafe(cliSnap);

            var manifestFiles = new JsonObject();
            void WriteTracked(string rel, byte[] bytes)
            {
                var full = Path.Combine(outDir, rel.Replace('/', Path.DirectorySeparatorChar));
                Directory.CreateDirectory(Path.GetDirectoryName(full)!);
                File.WriteAllBytes(full, bytes);
                manifestFiles[rel] = new JsonObject
                {
                    ["sha256"] = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                    ["bytes"] = bytes.LongLength
                };
            }

            var projs = TableExists(idx, "projects")
                ? QueryJsonObjects(idx, "SELECT * FROM projects WHERE COALESCE(host_id, 'local') = 'local' AND deleted = 0 ORDER BY position, created_at, project_id;")
                : new List<JsonObject>();
            var roots = TableExists(idx, "project_roots")
                ? QueryJsonObjects(idx, "SELECT * FROM project_roots ORDER BY project_id, position;")
                : new List<JsonObject>();

            var tasks = TableExists(idx, "tasks")
                ? QueryJsonObjects(idx, "SELECT * FROM tasks WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND COALESCE(host_id, '') IN ('', 'local') ORDER BY created_at, task_id;")
                : new List<JsonObject>();

            foreach (var t in tasks)
            {
                string tid = t["task_id"]?.GetValue<string>() ?? "";
                if (!IsValidTaskId(tid)) continue;
                var sessionIds = new List<string> { tid };

                if (TableExists(cli, "session"))
                {
                    var sessRows = QueryJsonObjects(cli, """
                        WITH RECURSIVE tree(id) AS (
                            SELECT id FROM session WHERE id = @tid
                            UNION
                            SELECT session.id FROM session JOIN tree ON session.parent_id = tree.id
                        )
                        SELECT session.* FROM session JOIN tree ON tree.id = session.id;
                        """, ("@tid", tid));

                    if (sessRows.Count > 0)
                    {
                        sessionIds = sessRows.Select(r => r["id"]?.GetValue<string>() ?? "").Where(s => s.Length > 0).ToList();
                        string inClause = string.Join(", ", sessionIds.Select((_, i) => $"@s{i}"));
                        var binds = sessionIds.Select((s, i) => ($"@s{i}", (object)s)).ToArray();

                        var msgs = TableExists(cli, "message") ? QueryJsonObjects(cli, $"SELECT * FROM message WHERE session_id IN ({inClause});", binds) : new();
                        var prts = TableExists(cli, "part") ? QueryJsonObjects(cli, $"SELECT * FROM part WHERE session_id IN ({inClause});", binds) : new();
                        var tds = TableExists(cli, "todo") ? QueryJsonObjects(cli, $"SELECT * FROM todo WHERE session_id IN ({inClause});", binds) : new();

                        var sessObj = new JsonObject
                        {
                            ["taskId"] = tid,
                            ["session"] = new JsonArray(sessRows.ToArray<JsonNode?>()),
                            ["message"] = new JsonArray(msgs.ToArray<JsonNode?>()),
                            ["part"] = new JsonArray(prts.ToArray<JsonNode?>()),
                            ["todo"] = new JsonArray(tds.ToArray<JsonNode?>())
                        };
                        WriteTracked($"sessions/{tid}.json", Encoding.UTF8.GetBytes(sessObj.ToJsonString()));
                    }
                }

                if (bundleAttachments)
                {
                    foreach (var sid in sessionIds)
                    {
                        foreach (var bucket in new[] { "cli/artifacts", "cli/exec", "cli/agents", "cli/sessions" })
                        {
                            var bDir = Path.Combine(dataRoot, bucket.Replace('/', Path.DirectorySeparatorChar), sid);
                            if (!Directory.Exists(bDir)) continue;
                            foreach (var f in Directory.EnumerateFiles(bDir, "*", SearchOption.AllDirectories))
                            {
                                if (IsExcludedSecretPath(f)) continue;
                                var fi = new FileInfo(f);
                                if (fi.Length > 0 && fi.Length <= 25 * 1024 * 1024)
                                    WriteTracked($"attachments/{tid}/{fi.Name}", File.ReadAllBytes(f));
                            }
                        }
                    }
                }
            }

            WriteTracked("projects.json", Encoding.UTF8.GetBytes(new JsonObject
            {
                ["projects"] = new JsonArray(projs.ToArray<JsonNode?>()),
                ["project_roots"] = new JsonArray(roots.ToArray<JsonNode?>()),
                ["roots"] = new JsonObject(),
                ["groups"] = new JsonObject()
            }.ToJsonString()));

            WriteTracked("tasks.json", Encoding.UTF8.GetBytes(new JsonObject
            {
                ["tasks"] = new JsonArray(tasks.ToArray<JsonNode?>())
            }.ToJsonString()));

            var manifest = new JsonObject
            {
                ["format"] = "zcode-export",
                ["formatVersion"] = 1,
                ["createdAt"] = DateTimeOffset.UtcNow.ToString("O"),
                ["files"] = manifestFiles
            };
            File.WriteAllBytes(Path.Combine(outDir, "manifest.json"), Encoding.UTF8.GetBytes(manifest.ToJsonString()));
        }
        finally
        {
            try { if (Directory.Exists(tempSnap)) Directory.Delete(tempSnap, recursive: true); } catch { }
        }
    }

    private static void PackDirectoryToTransferZip(string dir, string destZipPath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(destZipPath))!);
        if (File.Exists(destZipPath)) File.Delete(destZipPath);
        string topFolder = Path.GetFileNameWithoutExtension(destZipPath);
        using var fs = File.Create(destZipPath);
        using var zip = new ZipArchive(fs, ZipArchiveMode.Create);
        foreach (var file in Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories).OrderBy(s => s, StringComparer.Ordinal))
        {
            var rel = Path.GetRelativePath(dir, file).Replace('\\', '/');
            var entry = zip.CreateEntry($"{topFolder}/{rel}", CompressionLevel.Optimal);
            using var es = entry.Open();
            using var src = File.OpenRead(file);
            src.CopyTo(es);
        }
    }

    private static bool TableExists(SqliteConnection conn, string name) =>
        ScalarInt(conn, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = @n;", ("@n", name)) > 0;

    private static int ScalarInt(SqliteConnection conn, string sql, params (string, object)[] binds)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = sql;
        foreach (var (k, v) in binds) cmd.Parameters.AddWithValue(k, v);
        return Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
    }

    private static List<JsonObject> QueryJsonObjects(SqliteConnection conn, string sql, params (string, object)[] binds)
    {
        var outList = new List<JsonObject>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = sql;
        foreach (var (k, v) in binds) cmd.Parameters.AddWithValue(k, v);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            var obj = new JsonObject();
            for (int c = 0; c < r.FieldCount; c++)
            {
                string name = r.GetName(c);
                if (r.IsDBNull(c)) obj[name] = null;
                else
                {
                    var val = r.GetValue(c);
                    obj[name] = val switch
                    {
                        long l => l,
                        int i => i,
                        double d => double.IsFinite(d) ? d : null,
                        string s => s,
                        _ => val.ToString()
                    };
                }
            }
            outList.Add(obj);
        }
        return outList;
    }

    private static JsonDocument ParseNestedJson(JsonElement parent, string prop)
    {
        if (parent.ValueKind == JsonValueKind.Object && parent.TryGetProperty(prop, out var v))
        {
            if (v.ValueKind == JsonValueKind.String && v.GetString() is { Length: > 0 } s)
            {
                try { return JsonDocument.Parse(s); } catch { }
            }
            else if (v.ValueKind == JsonValueKind.Object)
            {
                return JsonDocument.Parse(v.GetRawText());
            }
        }
        return JsonDocument.Parse("{}");
    }

    private static long NormalizeMs(long raw) =>
        raw <= 0 ? 0 : (raw < 10_000_000_000L ? raw * 1000L : raw);
}

// ============================================================================
// 3. Google Gemini 2-Option Setup & 3-Way Chat Sync Importer
// ============================================================================

internal sealed record GeminiImportReport(int ImportedChats, int ImportedMessages, int ImportedAttachments, string SourceLabel);

internal static class GeminiVaultImporter
{
    private static readonly Regex KeyRegex = new(@"\b(AIza[0-9A-Za-z\-_]{33,45})\b", RegexOptions.Compiled);

    public static string? ExtractGeminiKey(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var m = KeyRegex.Match(text);
        return m.Success ? m.Groups[1].Value : null;
    }

    public static List<string> DiscoverLocalAiStudioFolders()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var candidates = new[]
        {
            Path.Combine(home, "Google Drive", "My Drive", "Google AI Studio"),
            Path.Combine(home, "My Drive", "Google AI Studio"),
            @"G:\My Drive\Google AI Studio"
        };
        return candidates.Where(Directory.Exists).ToList();
    }

    public static GeminiImportReport ImportTakeoutOrExport(string path, VaultStore vault)
    {
        ZipArchive? zip = null;
        try
        {
            List<string> entries;
            Func<string, byte[]> readEntry;

            if (Directory.Exists(path))
            {
                var root = Path.GetFullPath(path);
                entries = Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
                    .Select(f => Path.GetRelativePath(root, f).Replace('\\', '/'))
                    .ToList();
                readEntry = rel => File.ReadAllBytes(Path.Combine(root, rel.Replace('/', Path.DirectorySeparatorChar)));
            }
            else if (File.Exists(path) && path.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
            {
                zip = ZipFile.OpenRead(path);
                var map = zip.Entries.Where(e => !string.IsNullOrEmpty(e.Name))
                    .ToDictionary(e => e.FullName.Replace('\\', '/'), e => e, StringComparer.Ordinal);
                entries = map.Keys.ToList();
                readEntry = rel =>
                {
                    using var s = map[rel].Open();
                    using var ms = new MemoryStream();
                    s.CopyTo(ms);
                    return ms.ToArray();
                };
            }
            else if (File.Exists(path))
            {
                entries = new List<string> { Path.GetFileName(path) };
                readEntry = _ => File.ReadAllBytes(path);
            }
            else
            {
                throw new FileNotFoundException("Gemini file not found: " + path);
            }

            var mediaByName = entries
                .Where(e => !e.EndsWith(".json", StringComparison.OrdinalIgnoreCase) && !e.EndsWith(".html", StringComparison.OrdinalIgnoreCase))
                .GroupBy(e => Path.GetFileName(e), StringComparer.OrdinalIgnoreCase)
                .ToDictionary(g => g.Key, g => g.First(), StringComparer.OrdinalIgnoreCase);

            int chats = 0, msgs = 0, atts = 0;
            foreach (var entry in entries)
            {
                var lower = entry.ToLowerInvariant();
                bool relevant = lower.Contains("gemini") || lower.Contains("bard") || entries.Count == 1;
                if (!relevant) continue;

                if (lower.EndsWith(".json", StringComparison.Ordinal))
                {
                    var r = ParseGeminiJson(readEntry(entry), Path.GetFileName(entry), mediaByName, readEntry, vault);
                    chats += r.ImportedChats; msgs += r.ImportedMessages; atts += r.ImportedAttachments;
                }
                else if (lower.EndsWith(".html", StringComparison.Ordinal) || lower.EndsWith(".htm", StringComparison.Ordinal))
                {
                    var html = Encoding.UTF8.GetString(readEntry(entry));
                    var r = ParseTakeoutHtml(html, mediaByName, readEntry, vault);
                    chats += r.ImportedChats; msgs += r.ImportedMessages; atts += r.ImportedAttachments;
                }
            }
            return new GeminiImportReport(chats, msgs, atts, Path.GetFileName(path));
        }
        finally
        {
            zip?.Dispose();
        }
    }

    public static GeminiImportReport ImportAiStudioFolder(string folderPath, VaultStore vault)
    {
        if (!Directory.Exists(folderPath))
            return new GeminiImportReport(0, 0, 0, folderPath);

        int chats = 0, msgs = 0, atts = 0;
        foreach (var file in Directory.EnumerateFiles(folderPath))
        {
            var name = Path.GetFileName(file);
            if (name.StartsWith(".", StringComparison.Ordinal)) continue;
            byte[] bytes;
            try { bytes = File.ReadAllBytes(file); } catch { continue; }
            if (bytes.Length == 0 || (bytes[0] != (byte)'{' && bytes[0] != (byte)'[')) continue;
            var r = ParseGeminiJson(bytes, name, new Dictionary<string, string>(), _ => Array.Empty<byte>(), vault);
            chats += r.ImportedChats; msgs += r.ImportedMessages; atts += r.ImportedAttachments;
        }
        return new GeminiImportReport(chats, msgs, atts, "Google AI Studio");
    }

    public static string? SaveWebSyncedThread(
        string threadId, string title, List<(string Role, string Text)> turns, VaultStore vault)
    {
        var valid = turns.Where(t => !string.IsNullOrWhiteSpace(t.Text)).ToList();
        if (valid.Count == 0) return null;
        string cid = string.IsNullOrWhiteSpace(threadId)
            ? "gemini:web-" + VaultStore.Sha256Hex(title + valid[0].Text)[..16]
            : (threadId.StartsWith("gemini:", StringComparison.Ordinal) ? threadId : "gemini:" + threadId);
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        var nodes = new List<MessageNode>();
        string? prev = null;
        for (int i = 0; i < valid.Count; i++)
        {
            bool isU = valid[i].Role.Contains("USER", StringComparison.OrdinalIgnoreCase);
            string nid = $"gw-{i}";
            if (nodes.Count > 0) nodes[^1].ChildrenIds.Add(nid);
            nodes.Add(new MessageNode
            {
                ChatId = cid, NodeId = nid, ParentId = prev,
                Role = isU ? "USER" : "ASSISTANT",
                TimestampMs = nowMs - (valid.Count - i) * 1000L,
                Text = valid[i].Text,
                ModelOrProvider = isU ? "You" : "Gemini Web",
                Origin = MessageOriginKind.GeminiSync,
                ContentHash = VaultStore.Sha256Hex($"{valid[i].Role}|{valid[i].Text}")
            });
            prev = nid;
        }

        var meta = new SessionExtraMetadata { GeminiOriginMethod = "web_sync" };
        vault.UpsertSessionGraph(
            cid, "Gemini Web", string.IsNullOrWhiteSpace(title) ? "Gemini Conversation" : title,
            nodes[0].TimestampMs, nowMs, nowMs, nodes[^1].NodeId, nodes, null,
            SessionOnlineState.Synced, RevisionChangeKind.GeminiSynced,
            $"Synced from Gemini Web ({nodes.Count} turns)",
            SessionSourceKind.Gemini, null, null, meta, "Google Gemini");
        return cid;
    }

    private static GeminiImportReport ParseGeminiJson(
        byte[] bytes, string fileHint, Dictionary<string, string> siblingMedia,
        Func<string, byte[]> readSibling, VaultStore vault)
    {
        using var doc = JsonDocument.Parse(bytes);
        var root = doc.RootElement;
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        // Format A: Google AI Studio `chunkedPrompt.chunks[]`
        if (root.ValueKind == JsonValueKind.Object
            && root.TryGetProperty("chunkedPrompt", out var cp)
            && cp.TryGetProperty("chunks", out var chunks) && chunks.ValueKind == JsonValueKind.Array)
        {
            string model = "Gemini (AI Studio)";
            if (root.TryGetProperty("runSettings", out var rs) && Recovery.Str(rs, "model") is { } m)
                model = m.Replace("models/", "", StringComparison.Ordinal);

            string title = Path.GetFileNameWithoutExtension(fileHint);
            string cid = "gemini:aistudio-" + VaultStore.Sha256Hex(fileHint)[..16];
            var nodes = new List<MessageNode>();
            string? prev = null;
            string thoughtBuf = "";
            int idx = 0;

            foreach (var ch in chunks.EnumerateArray())
            {
                bool isThought = ch.TryGetProperty("isThought", out var thEl) && thEl.ValueKind == JsonValueKind.True;
                string txt = Recovery.Str(ch, "text") ?? "";
                if (isThought)
                {
                    if (txt.Length > 0) thoughtBuf += (thoughtBuf.Length == 0 ? "" : "\n\n") + txt;
                    continue;
                }
                if (string.IsNullOrWhiteSpace(txt)) continue;
                bool isU = (Recovery.Str(ch, "role") ?? "user").Equals("user", StringComparison.OrdinalIgnoreCase);
                string nid = $"ais-{idx++}";
                if (nodes.Count > 0) nodes[^1].ChildrenIds.Add(nid);
                nodes.Add(new MessageNode
                {
                    ChatId = cid, NodeId = nid, ParentId = prev,
                    Role = isU ? "USER" : "ASSISTANT", TimestampMs = nowMs + idx,
                    Text = txt, Thinking = isU ? "" : thoughtBuf,
                    ModelOrProvider = isU ? "You" : $"Gemini ({model})",
                    Origin = MessageOriginKind.GeminiSync,
                    ContentHash = VaultStore.Sha256Hex(txt)
                });
                if (!isU) thoughtBuf = "";
                prev = nid;
            }
            if (nodes.Count == 0) return new GeminiImportReport(0, 0, 0, fileHint);
            vault.UpsertSessionGraph(
                cid, "Google AI Studio", title, nowMs, nowMs, nowMs, nodes[^1].NodeId, nodes, null,
                SessionOnlineState.OfflineOnly, RevisionChangeKind.GeminiSynced,
                $"Imported from Google AI Studio ({nodes.Count} turns)",
                SessionSourceKind.Gemini, null, null,
                new SessionExtraMetadata { GeminiOriginMethod = "ai_studio", ZCodeModel = model }, "Google AI Studio");
            return new GeminiImportReport(1, nodes.Count, 0, fileHint);
        }

        // Format B: Google Takeout `MyActivity.json` array
        if (root.ValueKind == JsonValueKind.Array)
        {
            int chats = 0, msgs = 0, atts = 0;
            foreach (var item in root.EnumerateArray())
            {
                string rawTitle = Recovery.Str(item, "title") ?? "";
                if (rawTitle.Length == 0) continue;
                string prompt = rawTitle.StartsWith("Prompted ", StringComparison.Ordinal) ? rawTitle[9..] : rawTitle;
                long tsMs = DateTimeOffset.TryParse(Recovery.Str(item, "time"), out var dto) ? dto.ToUnixTimeMilliseconds() : nowMs;

                string reply = "";
                if (item.TryGetProperty("safeHtmlItem", out var sh) && sh.ValueKind == JsonValueKind.Array && sh.GetArrayLength() > 0)
                    reply = StripHtml(Recovery.Str(sh[0], "html") ?? "");

                string cid = "gemini:takeout-" + VaultStore.Sha256Hex($"{tsMs}|{prompt}")[..16];
                var uAtts = new List<AttachmentRecord>();
                if (item.TryGetProperty("attachments", out var attArr) && attArr.ValueKind == JsonValueKind.Array)
                {
                    foreach (var a in attArr.EnumerateArray())
                    {
                        string mName = Path.GetFileName(Recovery.Str(a, "name") ?? Recovery.Str(a, "filePath") ?? "");
                        if (mName.Length > 0 && siblingMedia.TryGetValue(mName, out var rel))
                        {
                            var b = readSibling(rel);
                            var st = vault.StoreManagedAttachmentData(b, mName, "gemini");
                            var cat = AttachmentRecord.Classify(mName, "file", null);
                            uAtts.Add(new AttachmentRecord
                            {
                                Id = $"{cid}|u0|{mName}", ChatId = cid, ChatTitle = prompt, MessageNodeId = "u0",
                                Role = "USER", TimestampMs = tsMs, Name = mName,
                                Kind = cat == AttachmentCategory.Image ? "image" : "file",
                                DeclaredSize = st.Size, ActualSize = st.Size, Sha256 = st.Sha256,
                                LocalRelativePath = st.RelPath, AbsoluteOverridePath = st.AbsPath,
                                OnlineState = AttachmentOnlineState.LocalOnly, OfflineState = AttachmentOfflineState.VerifiedOnDisk,
                                ExtractedText = AttachmentTextExtractor.ExtractText(st.AbsPath, cat)
                            });
                            atts++;
                        }
                    }
                }

                var nodes = new List<MessageNode>
                {
                    new()
                    {
                        ChatId = cid, NodeId = "u0", Role = "USER", TimestampMs = tsMs, Text = prompt,
                        ModelOrProvider = "You", Origin = MessageOriginKind.GeminiSync,
                        ChildrenIds = reply.Length > 0 ? new List<string> { "a0" } : new List<string>(),
                        ContentHash = VaultStore.Sha256Hex(prompt), Attachments = uAtts
                    }
                };
                if (reply.Length > 0)
                {
                    nodes.Add(new MessageNode
                    {
                        ChatId = cid, NodeId = "a0", ParentId = "u0", Role = "ASSISTANT", TimestampMs = tsMs + 500,
                        Text = reply, ModelOrProvider = "Google Gemini", Origin = MessageOriginKind.GeminiSync,
                        ContentHash = VaultStore.Sha256Hex(reply)
                    });
                }

                string shortTitle = prompt.Length > 60 ? prompt[..60] + "…" : prompt;
                vault.UpsertSessionGraph(
                    cid, "Gemini Takeout", shortTitle, tsMs, tsMs, nowMs, nodes[^1].NodeId, nodes, null,
                    SessionOnlineState.OfflineOnly, RevisionChangeKind.GeminiSynced,
                    "Imported from Google Takeout", SessionSourceKind.Gemini, null, null,
                    new SessionExtraMetadata { GeminiOriginMethod = "takeout" }, "Google Gemini");
                chats++;
                msgs += nodes.Count;
            }
            return new GeminiImportReport(chats, msgs, atts, fileHint);
        }

        return new GeminiImportReport(0, 0, 0, fileHint);
    }

    private static GeminiImportReport ParseTakeoutHtml(
        string html, Dictionary<string, string> siblingMedia, Func<string, byte[]> readSibling, VaultStore vault)
    {
        var blocks = html.Split("outer-cell", StringSplitOptions.RemoveEmptyEntries);
        if (blocks.Length <= 1) return new GeminiImportReport(0, 0, 0, "HTML");
        var arr = new JsonArray();
        for (int i = 1; i < blocks.Length; i++)
        {
            var lines = StripHtml(blocks[i]).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).ToList();
            int pIdx = lines.FindIndex(l => l.StartsWith("Prompted ", StringComparison.Ordinal));
            if (pIdx < 0) continue;
            string reply = string.Join("\n", lines.Skip(pIdx + 1).Take(6));
            arr.Add(new JsonObject
            {
                ["title"] = lines[pIdx],
                ["safeHtmlItem"] = new JsonArray(new JsonObject { ["html"] = reply })
            });
        }
        return ParseGeminiJson(Encoding.UTF8.GetBytes(arr.ToJsonString()), "MyActivity.html", siblingMedia, readSibling, vault);
    }

    private static string StripHtml(string html)
    {
        var s = html.Replace("<br>", "\n", StringComparison.OrdinalIgnoreCase)
                    .Replace("<br/>", "\n", StringComparison.OrdinalIgnoreCase)
                    .Replace("</p>", "\n\n", StringComparison.OrdinalIgnoreCase);
        s = Regex.Replace(s, "<[^>]+>", "");
        return System.Net.WebUtility.HtmlDecode(s).Trim();
    }
}

// ============================================================================
// 4. In-App Concierge Brain ("Ask How to Use" + User-Enabled "Drive App for Me")
// ============================================================================

internal enum ConciergeSafetyTier
{
    GreenReadNavigate,
    AmberReversible,
    RedConfirmExternal
}

internal enum ConciergeActionKind
{
    ShowAll,
    SearchVault,
    TravelToDate,
    ClearDateFilter,
    OpenGeminiSetup,
    OpenGeminiSync,
    OpenZCodeImport,
    OpenZCodeExport,
    CherryPickRecent,
    OpenCherryPickWorkbench,
    OpenCompactChat,
    CaptureScreenPortion,
    OpenCameraStudio,
    SendFollowUpExternal
}

internal sealed record ConciergePlannedAction(
    ConciergeActionKind Kind,
    string SummaryLabel,
    ConciergeSafetyTier SafetyTier,
    string? QueryOrPrompt = null,
    DateOnly? TargetDate = null,
    TimeTravelMode TravelMode = TimeTravelMode.OnThisDay,
    int TurnCount = 2
);

internal static class ConciergeBrain
{
    public static (string ReplyText, ConciergePlannedAction? Action) Plan(
        string utterance,
        bool driveAppEnabled,
        DateTime? nowOverride = null)
    {
        var trimmed = (utterance ?? "").Trim();
        var lower = trimmed.ToLowerInvariant();
        var now = nowOverride ?? DateTime.Now;
        bool isHow = lower.StartsWith("how ") || lower.StartsWith("where ") || lower.StartsWith("why ") || lower.Contains("how do i");

        if (lower.Contains("gemini") || lower.Contains("takeout") || lower.Contains("ai studio"))
        {
            bool sync = lower.Contains("sync") || lower.Contains("download") || lower.Contains("import") || lower.Contains("takeout");
            var act = new ConciergePlannedAction(
                sync ? ConciergeActionKind.OpenGeminiSync : ConciergeActionKind.OpenGeminiSetup,
                sync ? "Open Gemini Chat Sync (Web · Takeout · AI Studio)" : "Open 2-Click Gemini Setup & Web Companion",
                ConciergeSafetyTier.GreenReadNavigate);
            string msg = sync
                ? "Bring in all your Gemini chats via Live Web Sync, Google Takeout .zip, or Google AI Studio folder."
                : "Choose Option A (2-Click Free AI Studio Key — auto-detected from your clipboard!) or Option B (Signed-In Gemini Web — zero API key needed).";
            return (driveAppEnabled && !isHow ? $"Opening {act.SummaryLabel} now." : msg, act);
        }

        if (lower.Contains("zcode") || lower.Contains(".zcodetransfer"))
        {
            bool exp = lower.Contains("export") || lower.Contains("transfer");
            var act = new ConciergePlannedAction(
                exp ? ConciergeActionKind.OpenZCodeExport : ConciergeActionKind.OpenZCodeImport,
                exp ? "Open ZCode .zcodetransfer Exporter" : "Open ZCode Project & Attachment Importer",
                ConciergeSafetyTier.GreenReadNavigate);
            return (driveAppEnabled && !isHow ? $"Opening {act.SummaryLabel} now." : "Import or export ZCode projects, tasks, subagents, and attached files in 1 click.", act);
        }

        if (lower.Contains("yesterday"))
        {
            var yest = DateOnly.FromDateTime(now.AddDays(-1));
            var act = new ConciergePlannedAction(
                ConciergeActionKind.TravelToDate, "Calendar → Yesterday",
                ConciergeSafetyTier.GreenReadNavigate, TargetDate: yest);
            return (driveAppEnabled ? "Jumped the left-panel Calendar to Yesterday." : "Click Yesterday on the Calendar right below the search bar on the left panel.", act);
        }

        if (lower.Contains("clear date") || lower.Contains("all days") || lower.Contains("reset calendar"))
        {
            var act = new ConciergePlannedAction(ConciergeActionKind.ClearDateFilter, "Reset Calendar to All Days", ConciergeSafetyTier.GreenReadNavigate);
            return ("Resetting the left-panel Calendar to All Days.", act);
        }

        var isoMatch = Regex.Match(trimmed, @"\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b");
        if (isoMatch.Success && DateOnly.TryParse(isoMatch.Value, out var explicitDay))
        {
            var mode = lower.Contains("as of") ? TimeTravelMode.LibraryAsOfDay : TimeTravelMode.OnThisDay;
            var act = new ConciergePlannedAction(ConciergeActionKind.TravelToDate, $"Calendar → {explicitDay:yyyy-MM-dd}", ConciergeSafetyTier.GreenReadNavigate, TargetDate: explicitDay, TravelMode: mode);
            return ($"Set left-panel Calendar to {explicitDay:yyyy-MM-dd}.", act);
        }

        if (lower.Contains("cherry") || lower.Contains("pick "))
        {
            var act = new ConciergePlannedAction(ConciergeActionKind.CherryPickRecent, "Cherry-pick recent turns & open Workbench", ConciergeSafetyTier.AmberReversible, TurnCount: 2);
            return ("Picked recent turns into your Cherry-Pick Basket and opening Workbench.", act);
        }

        if (lower.Contains("compact") || lower.Contains("compress"))
            return ("Shrinks long conversations ~80–85% while keeping all questions and latest code.",
                new ConciergePlannedAction(ConciergeActionKind.OpenCompactChat, "Open Compact Chat", ConciergeSafetyTier.GreenReadNavigate));

        if (lower.Contains("screenshot") || lower.Contains("screen portion"))
            return ("Select any portion of your display to attach to your AI query.",
                new ConciergePlannedAction(ConciergeActionKind.CaptureScreenPortion, "Capture Screen Portion", ConciergeSafetyTier.AmberReversible));

        if (lower.Contains("camera") || lower.Contains("photo"))
            return ("Open Camera Studio to snap a photo for your query.",
                new ConciergePlannedAction(ConciergeActionKind.OpenCameraStudio, "Open Camera Studio", ConciergeSafetyTier.GreenReadNavigate));

        foreach (var pfx in new[] { "ask ai ", "send follow-up ", "ask: " })
        {
            if (lower.StartsWith(pfx, StringComparison.Ordinal))
            {
                string q = trimmed[pfx.Length..].Trim();
                if (q.Length > 0)
                    return ("Ready to ask your selected AI provider — please confirm before sending.",
                        new ConciergePlannedAction(ConciergeActionKind.SendFollowUpExternal, $"Ask AI: \"{q}\"", ConciergeSafetyTier.RedConfirmExternal, QueryOrPrompt: q));
            }
        }

        foreach (var pfx in new[] { "search for ", "search ", "find " })
        {
            if (lower.StartsWith(pfx, StringComparison.Ordinal))
            {
                string q = trimmed[pfx.Length..].Trim();
                if (q.Length > 0)
                    return ($"Searching your Vault for \"{q}\".",
                        new ConciergePlannedAction(ConciergeActionKind.SearchVault, $"Search \"{q}\"", ConciergeSafetyTier.GreenReadNavigate, QueryOrPrompt: q));
            }
        }

        return ("Ask me how any feature works, or switch ON 'Drive App for Me' and try: 'Show chats from yesterday', 'Set up Gemini', 'Import ZCode projects', or 'Cherry-pick the last 2 messages'.", null);
    }
}

// ============================================================================
// 5. Native Avalonia Dialogs: GeminiHubDialog, ZCodeHubDialog, ConciergeDialog
// ============================================================================

internal sealed class GeminiHubDialog : Window
{
    private readonly DispatcherTimer _clipTimer;

    public GeminiHubDialog(VaultStore vault, string? pendingPrompt, Action onUpdated)
    {
        Title = "Google Gemini — 2-Click Setup, Signed-In Web & Chat Sync";
        Width = 680; Height = 590;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var status = Ui.Txt("", Ui.Meta, Ui.Accent);
        var keyBox = new TextBox
        {
            Text = LocalSecretVault.GetApiKey(FollowUpProviderKind.Gemini),
            Watermark = "AIzaSy… (auto-detected when you copy it from Google AI Studio!)",
            PasswordChar = '•'
        };

        void SaveKey(string candidate, bool auto)
        {
            LocalSecretVault.SaveApiKey(FollowUpProviderKind.Gemini, candidate.Trim());
            var st = LocalSecretVault.LoadSettings();
            st.PreferredProvider = FollowUpProviderKind.Gemini;
            LocalSecretVault.SaveSettings(st);
            status.Text = auto
                ? "✓ Auto-detected your Gemini API key from Clipboard and connected!"
                : "✓ Saved Google Gemini API key!";
            onUpdated();
        }

        _clipTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(750) };
        _clipTimer.Tick += async (_, _) =>
        {
            try
            {
                var txt = await (TopLevel.GetTopLevel(this)?.Clipboard?.GetTextAsync() ?? Task.FromResult<string?>(null));
                if (GeminiVaultImporter.ExtractGeminiKey(txt) is { } k
                    && k != keyBox.Text
                    && k != LocalSecretVault.GetApiKey(FollowUpProviderKind.Gemini))
                {
                    keyBox.Text = k;
                    SaveKey(k, auto: true);
                }
            }
            catch { }
        };
        _clipTimer.Start();
        Closed += (_, _) => _clipTimer.Stop();

        var openStudioBtn = Ui.Primary("Option A · Open Google AI Studio (Free 2-Click Key)");
        openStudioBtn.Click += (_, _) => ReaderView.OpenUrl("https://aistudio.google.com/apikey");

        var saveKeyBtn = Ui.Secondary("Save Key");
        saveKeyBtn.Click += (_, _) => { if (!string.IsNullOrWhiteSpace(keyBox.Text)) SaveKey(keyBox.Text!, auto: false); };

        var webNoKeyBtn = Ui.Primary("Option B · Use Signed-In Gemini Web (Zero API Key Needed)");
        webNoKeyBtn.Click += async (_, _) =>
        {
            var st = LocalSecretVault.LoadSettings();
            st.PreferredProvider = FollowUpProviderKind.GeminiWeb;
            LocalSecretVault.SaveSettings(st);
            if (!string.IsNullOrWhiteSpace(pendingPrompt) && TopLevel.GetTopLevel(this)?.Clipboard is { } cb)
                await cb.SetTextAsync(pendingPrompt);
            ReaderView.OpenUrl("https://gemini.google.com/app");
            status.Text = "✓ Opened gemini.google.com/app (prompt copied — press Ctrl+V there, then paste reply below to save to Vault!).";
            onUpdated();
        };

        var webReplyBox = new TextBox { Watermark = "Optional: paste Gemini Web's reply here to save into your offline Vault with provenance…", AcceptsReturn = true, MinHeight = 64 };
        var captureWebBtn = Ui.Secondary("Save Pasted Gemini Web Reply to Vault");
        captureWebBtn.Click += (_, _) =>
        {
            if (string.IsNullOrWhiteSpace(webReplyBox.Text)) return;
            GeminiVaultImporter.SaveWebSyncedThread(
                "", pendingPrompt is { Length: > 0 } p ? (p.Length > 50 ? p[..50] : p) : "Gemini Web Chat",
                new List<(string, string)> { ("USER", pendingPrompt ?? "Question"), ("ASSISTANT", webReplyBox.Text.Trim()) },
                vault);
            webReplyBox.Text = "";
            status.Text = "✓ Saved Gemini Web conversation into your offline Vault!";
            onUpdated();
        };

        var takeoutUrlBtn = Ui.Secondary("1. Open Google Takeout");
        takeoutUrlBtn.Click += (_, _) => ReaderView.OpenUrl("https://takeout.google.com/");

        var importTakeoutBtn = Ui.Primary("2. Import Takeout .zip / HTML / JSON…");
        importTakeoutBtn.Click += async (_, _) =>
        {
            var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions { Title = "Select Google Takeout .zip or Gemini JSON/HTML" });
            if (files.Count > 0 && files[0].TryGetLocalPath() is { } p)
            {
                var r = await Task.Run(() => GeminiVaultImporter.ImportTakeoutOrExport(p, vault));
                status.Text = $"✓ Imported {r.ImportedChats} Gemini chat(s), {r.ImportedMessages} turn(s), {r.ImportedAttachments} attachment(s).";
                onUpdated();
            }
        };

        var syncAiStudioBtn = Ui.Secondary("3. Sync Google AI Studio Folder…");
        syncAiStudioBtn.Click += async (_, _) =>
        {
            var auto = GeminiVaultImporter.DiscoverLocalAiStudioFolders().FirstOrDefault();
            string? target = auto;
            if (target is null)
            {
                var dirs = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Select My Drive/Google AI Studio Folder" });
                target = dirs.FirstOrDefault()?.TryGetLocalPath();
            }
            if (target is not null)
            {
                var r = await Task.Run(() => GeminiVaultImporter.ImportAiStudioFolder(target, vault));
                status.Text = $"✓ Synced {r.ImportedChats} Google AI Studio session(s) ({r.ImportedMessages} turns).";
                onUpdated();
            }
        };

        var sp = new StackPanel { Spacing = 10, Margin = new Thickness(20) };
        sp.Children.Add(Ui.Txt("Google Gemini — Setup & Chat Sync", Ui.H2, Ui.Text, bold: true));
        sp.Children.Add(Ui.Txt("Option A auto-detects a free AI Studio key from your clipboard; Option B uses your signed-in Gemini Web account with no key.", Ui.Meta, Ui.Muted));
        sp.Children.Add(openStudioBtn);
        var keyRow = new Grid { ColumnDefinitions = new("*,Auto") };
        keyRow.Children.Add(keyBox); Grid.SetColumn(keyBox, 0);
        saveKeyBtn.Margin = new Thickness(6, 0, 0, 0);
        keyRow.Children.Add(saveKeyBtn); Grid.SetColumn(saveKeyBtn, 1);
        sp.Children.Add(keyRow);
        sp.Children.Add(webNoKeyBtn);
        sp.Children.Add(webReplyBox);
        sp.Children.Add(captureWebBtn);
        sp.Children.Add(Ui.Txt("Download All Gemini Chat History Into Offline Vault:", Ui.Meta, Ui.Text, bold: true));
        var syncRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        syncRow.Children.Add(takeoutUrlBtn);
        syncRow.Children.Add(importTakeoutBtn);
        syncRow.Children.Add(syncAiStudioBtn);
        sp.Children.Add(syncRow);
        sp.Children.Add(status);

        Content = new ScrollViewer { Content = sp };
    }
}

internal sealed class ZCodeHubDialog : Window
{
    public ZCodeHubDialog(VaultStore vault, Action onUpdated)
    {
        Title = "ZCode Projects, Tasks & Attached Files — Import & Export";
        Width = 650; Height = 470;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var inspection = ZCodeVaultManager.InspectLocalStore();
        var status = Ui.Txt(
            inspection.Exists
                ? $"Detected ~/.zcode: {inspection.ProjectCount} projects · {inspection.TaskCount} tasks · {inspection.ArtifactFileCount} artifact files"
                : "No local ~/.zcode detected yet — you can import any .zcodetransfer file or export folder below.",
            Ui.Meta, Ui.Muted);

        var liveImportBtn = Ui.Primary("1-Click Import from Local ~/.zcode (Safe While ZCode Is Open)");
        liveImportBtn.IsEnabled = inspection.Exists;
        liveImportBtn.Click += async (_, _) =>
        {
            var r = await Task.Run(() => ZCodeVaultManager.ImportFromLiveStore(inspection.DataRoot, vault));
            status.Text = $"✓ Imported {r.ImportedProjects} project(s), {r.ImportedTasks} task(s), {r.ImportedSubagents} subagent(s), {r.ImportedAttachments} attachment(s).";
            onUpdated();
        };

        var fileImportBtn = Ui.Secondary("Import .zcodetransfer File…");
        fileImportBtn.Click += async (_, _) =>
        {
            var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions { Title = "Select .zcodetransfer Archive" });
            if (files.Count > 0 && files[0].TryGetLocalPath() is { } p)
            {
                var r = await Task.Run(() => ZCodeVaultManager.ImportFromArchiveOrDirectory(p, vault));
                status.Text = $"✓ Imported {r.ImportedProjects} project(s), {r.ImportedTasks} task(s), {r.ImportedAttachments} attachment(s).";
                onUpdated();
            }
        };

        var folderImportBtn = Ui.Secondary("Import ZCode Export Folder…");
        folderImportBtn.Click += async (_, _) =>
        {
            var dirs = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Select ZCode Export Folder" });
            if (dirs.Count > 0 && dirs[0].TryGetLocalPath() is { } p)
            {
                var r = await Task.Run(() => ZCodeVaultManager.ImportFromArchiveOrDirectory(p, vault));
                status.Text = $"✓ Imported {r.ImportedProjects} project(s), {r.ImportedTasks} task(s), {r.ImportedAttachments} attachment(s).";
                onUpdated();
            }
        };

        var exportTransferBtn = Ui.Primary("Export Vault ZCode Projects to .zcodetransfer File…");
        exportTransferBtn.Click += async (_, _) =>
        {
            var save = await StorageProvider.SaveFilePickerAsync(new FilePickerSaveOptions
            {
                Title = "Save ZCode Transfer File",
                SuggestedFileName = ZCodeVaultManager.SuggestedTransferFileName()
            });
            if (save?.TryGetLocalPath() is { } outPath)
            {
                var r = await Task.Run(() => ZCodeVaultManager.ExportVaultZCodeProjects(vault, outPath, bundleAttachments: true));
                status.Text = $"✓ Saved {r.ProjectCount} project(s), {r.TaskCount} task(s), and {r.BundledAttachmentCount} file(s) to {Path.GetFileName(r.OutputPath)}.";
            }
        };

        var sp = new StackPanel { Spacing = 12, Margin = new Thickness(20) };
        sp.Children.Add(Ui.Txt("ZCode Projects, Tasks, Subagents & Attached Files", Ui.H2, Ui.Text, bold: true));
        sp.Children.Add(status);
        sp.Children.Add(liveImportBtn);
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row.Children.Add(fileImportBtn);
        row.Children.Add(folderImportBtn);
        sp.Children.Add(row);
        sp.Children.Add(Ui.Txt("Portable Single-File Export (Compatible with ZCode Transfer):", Ui.Meta, Ui.Text, bold: true));
        sp.Children.Add(exportTransferBtn);
        sp.Children.Add(Ui.Txt("Strictly excludes credentials.json, provider_config.json, certs, and .env secrets.", Ui.Small, Ui.Muted));
        Content = sp;
    }
}

internal sealed class ConciergeDialog : Window
{
    public ConciergeDialog(
        bool initialDriveEnabled,
        Action<bool> setDriveEnabled,
        Action<ConciergePlannedAction> runAction,
        Action onUndo,
        Func<bool> canUndo)
    {
        Title = "Vault Concierge — Ask How to Use or Let Concierge Drive App for You";
        Width = 640; Height = 520;
        Background = Ui.Brush(Ui.Bg);
        Ui.TrySetIcon(this);
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        bool driveOn = initialDriveEnabled;
        ConciergePlannedAction? pendingRed = null;

        var driveToggle = new CheckBox
        {
            Content = "Drive App for Me (operate app features on my behalf with 1-click Undo)",
            IsChecked = driveOn,
            FontWeight = FontWeight.Bold
        };
        var undoBtn = Ui.Secondary("↶ Undo Last Action");
        undoBtn.IsEnabled = canUndo();
        undoBtn.Click += (_, _) => { onUndo(); undoBtn.IsEnabled = canUndo(); };

        driveToggle.IsCheckedChanged += (_, _) =>
        {
            driveOn = driveToggle.IsChecked == true;
            setDriveEnabled(driveOn);
        };

        var logStack = new StackPanel { Spacing = 8 };
        var confirmRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, IsVisible = false };
        var confirmLabel = Ui.Txt("", Ui.Meta, Ui.Warn, bold: true);
        var confirmBtn = Ui.Primary("Confirm & Run");
        confirmBtn.Click += (_, _) =>
        {
            if (pendingRed is { } act)
            {
                pendingRed = null;
                confirmRow.IsVisible = false;
                runAction(act);
                undoBtn.IsEnabled = canUndo();
            }
        };
        confirmRow.Children.Add(confirmLabel);
        confirmRow.Children.Add(confirmBtn);

        void Submit(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return;
            logStack.Children.Add(Ui.Txt("You: " + text, Ui.Meta, Ui.Accent, bold: true));
            var (reply, act) = ConciergeBrain.Plan(text, driveOn);
            logStack.Children.Add(Ui.Txt("Concierge: " + reply, Ui.Body, Ui.Text));

            if (act is not null)
            {
                if (driveOn && act.SafetyTier != ConciergeSafetyTier.RedConfirmExternal)
                {
                    runAction(act);
                    undoBtn.IsEnabled = canUndo();
                    logStack.Children.Add(Ui.Txt($"✓ Executed: {act.SummaryLabel}", Ui.Small, Ui.Accent));
                }
                else if (act.SafetyTier == ConciergeSafetyTier.RedConfirmExternal)
                {
                    pendingRed = act;
                    confirmLabel.Text = $"Confirm external send: {act.SummaryLabel}?";
                    confirmRow.IsVisible = true;
                }
                else
                {
                    var showBtn = Ui.Secondary($"Show Me: {act.SummaryLabel} →");
                    showBtn.Click += (_, _) => { runAction(act); undoBtn.IsEnabled = canUndo(); };
                    logStack.Children.Add(showBtn);
                }
            }
        }

        var chips = new WrapPanel { Orientation = Orientation.Horizontal };
        foreach (var ex in new[] { "Show chats from yesterday", "Set up Google Gemini", "Sync Gemini chats", "Import ZCode projects", "Cherry-pick recent turns" })
        {
            var b = new Button { Content = ex, FontSize = Ui.Small, Margin = new Thickness(0, 0, 6, 6), Padding = new Thickness(8, 3) };
            b.Click += (_, _) => Submit(ex);
            chips.Children.Add(b);
        }

        var input = new TextBox { Watermark = "Ask how any feature works, or tell Concierge what to do…" };
        var askBtn = Ui.Primary("Ask / Run");
        askBtn.Click += (_, _) => { var q = input.Text ?? ""; input.Text = ""; Submit(q); };

        var sp = new Grid { RowDefinitions = new("Auto,Auto,*,Auto,Auto"), Margin = new Thickness(18) };
        var topRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        topRow.Children.Add(driveToggle);
        topRow.Children.Add(undoBtn);
        sp.Children.Add(topRow); Grid.SetRow(topRow, 0);
        chips.Margin = new Thickness(0, 8, 0, 8);
        sp.Children.Add(chips); Grid.SetRow(chips, 1);
        var scroller = new ScrollViewer { Content = logStack };
        sp.Children.Add(scroller); Grid.SetRow(scroller, 2);
        sp.Children.Add(confirmRow); Grid.SetRow(confirmRow, 3);

        var bottom = new Grid { ColumnDefinitions = new("*,Auto"), Margin = new Thickness(0, 8, 0, 0) };
        bottom.Children.Add(input); Grid.SetColumn(input, 0);
        askBtn.Margin = new Thickness(6, 0, 0, 0);
        bottom.Children.Add(askBtn); Grid.SetColumn(askBtn, 1);
        sp.Children.Add(bottom); Grid.SetRow(bottom, 4);

        Content = sp;
    }
}
