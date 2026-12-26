// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Cross-platform .NET 10 SQLite Vault Engine (Windows 10/11 & Linux) with schema
// and feature parity to macos-app/Sources/ZaiChatRecoveryMac/VaultStore.swift:
// - Full message-tree DAG (`message_nodes`) + `provenance_json`
// - Per-session revision logs & visual diffs (`chat_revisions`: what changed & when)
// - Calendar Time Travel (`On This Day` activity + `Vault State As Of Day` point-in-time)
// - Online/Offline Attachment Registry + Cross-Snapshot Self-Healing
// - Built-in PDF FlateDecode text extractor + image/text indexing
// - Hybrid Keyword (`FTS5` BM25) + On-Device Semantic/N-Gram Vector Search (RRF fusion)
// - Exception-safe JSON importer (`SafeJson`) for `zai-recovery/2`, `/3`, `/4` & tree backups.

using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;

namespace ZaiChatRecovery.Desktop;

// MARK: - Domain Models (Shared Schema with macOS 26+ VaultStore)

internal enum SessionOnlineState
{
    Synced,
    UpdatedOnline,
    OfflineOnly,
    LocalExtended
}

internal enum SessionSourceKind
{
    Zai,
    Gemini,
    ZCode,
    Local
}

internal enum MessageOriginKind
{
    ZaiSync,
    GeminiSync,
    ZCodeImport,
    LocalFollowUp,
    VoiceTurn,
    PhoneCall,
    PeerReview,
    CherryPickSynthesis
}

internal enum RevisionChangeKind
{
    InitialImport,
    MessagesAdded,
    MessageEdited,
    ReplyRegenerated,
    TitleRenamed,
    AttachmentSaved,
    AttachmentHealed,
    AttachmentExpired,
    DeletedOnWebsite,
    LocalFollowUpAdded,
    PeerReviewAdded,
    VoiceConversationAdded,
    GeminiSynced,
    ZCodeImported
}

internal enum TimeTravelMode
{
    OnThisDay,
    LibraryAsOfDay
}

internal enum AttachmentOnlineState
{
    Available,
    Expired,
    Unknown,
    LocalOnly
}

internal enum AttachmentOfflineState
{
    VerifiedOnDisk,
    NotDownloaded,
    MissingOrCorrupt,
    HealedFromSnapshot,
    UserLinked
}

internal enum AttachmentCategory
{
    All,
    Image,
    Document,
    Spreadsheet,
    Code,
    Audio,
    Archive,
    Other
}

internal enum SearchMatchSource
{
    KeywordTitle,
    KeywordMessage,
    AttachmentText,
    SemanticMeaning,
    HybridBoth
}

internal enum ContextSourceKind
{
    ConversationSection,
    CodeSnippet,
    Photo,
    Pdf,
    File,
    ReviewedResponse
}

internal sealed record ToolCallRecord(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("argumentsJSON")] string? ArgumentsJson,
    [property: JsonPropertyName("resultsJSON")] string? ResultsJson
);

internal sealed record ContextSourceRef(
    [property: JsonPropertyName("tag")] string Tag,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("label")] string Label,
    [property: JsonPropertyName("originSpeaker")] string OriginSpeaker,
    [property: JsonPropertyName("sourceChatId")] string? SourceChatId,
    [property: JsonPropertyName("sourceChatTitle")] string? SourceChatTitle,
    [property: JsonPropertyName("sourceNodeId")] string? SourceNodeId,
    [property: JsonPropertyName("excerptPreview")] string ExcerptPreview,
    [property: JsonPropertyName("localFilePath")] string? LocalFilePath
);

internal sealed record ClaimAttribution(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("statementPreview")] string StatementPreview,
    [property: JsonPropertyName("citedTags")] List<string> CitedTags
);

internal sealed record ResponseProvenance(
    [property: JsonPropertyName("providerName")] string ProviderName,
    [property: JsonPropertyName("reviewedProvider")] string? ReviewedProvider,
    [property: JsonPropertyName("reviewFocus")] string? ReviewFocus,
    [property: JsonPropertyName("sources")] List<ContextSourceRef> Sources,
    [property: JsonPropertyName("attributions")] List<ClaimAttribution> Attributions
);

internal sealed record RevisionChangeEvent(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("nodeId")] string? NodeId,
    [property: JsonPropertyName("previousText")] string? PreviousText,
    [property: JsonPropertyName("summary")] string Summary
);

internal sealed record ChatRevision(
    long Id,
    string ChatId,
    long CapturedAtMs,
    string? SnapshotFolder,
    string Title,
    string? ActiveLeafId,
    List<string> ActiveNodeIds,
    int MessageCount,
    int SavedAttachments,
    int MissingAttachments,
    string TreeHash,
    string SummaryLine,
    List<RevisionChangeEvent> Events
)
{
    public DateTimeOffset CapturedDate => DateTimeOffset.FromUnixTimeMilliseconds(Math.Max(0, CapturedAtMs)).ToLocalTime();
}

internal sealed record TurnDiffBadge(
    string Kind, // "unchanged" | "added" | "edited" | "branch"
    string? PreviousText = null,
    int SiblingIndex = 1,
    int SiblingTotal = 1,
    List<string>? SiblingIds = null
);

internal sealed class AttachmentRecord
{
    public required string Id { get; init; }
    public required string ChatId { get; init; }
    public string ChatTitle { get; set; } = "";
    public required string MessageNodeId { get; init; }
    public string Role { get; init; } = "USER";
    public long TimestampMs { get; init; }
    public string? ZFileId { get; init; }
    public string? SourceUrl { get; init; }
    public required string Name { get; init; }
    public string Kind { get; init; } = "file";
    public string? MimeType { get; init; }
    public long DeclaredSize { get; init; }
    public long ActualSize { get; set; }
    public string? Sha256 { get; set; }
    public string? LocalRelativePath { get; set; }
    public string? AbsoluteOverridePath { get; set; }
    public AttachmentOnlineState OnlineState { get; set; } = AttachmentOnlineState.Unknown;
    public AttachmentOfflineState OfflineState { get; set; } = AttachmentOfflineState.NotDownloaded;
    public string? ExtractedText { get; set; }
    public string? LastError { get; set; }

    public AttachmentCategory Category => Classify(Name, Kind, MimeType);

    public bool IsAvailableOffline =>
        OfflineState is AttachmentOfflineState.VerifiedOnDisk
                     or AttachmentOfflineState.HealedFromSnapshot
                     or AttachmentOfflineState.UserLinked;

    public string? ResolveFilePath(string backupRoot, string? snapshotFolder)
    {
        if (!string.IsNullOrWhiteSpace(AbsoluteOverridePath) && File.Exists(AbsoluteOverridePath))
            return Path.GetFullPath(AbsoluteOverridePath);
        if (!string.IsNullOrWhiteSpace(LocalRelativePath))
        {
            if (!string.IsNullOrWhiteSpace(snapshotFolder))
            {
                var snapDir = Path.GetFullPath(Path.Combine(backupRoot, snapshotFolder));
                var full = Path.GetFullPath(Path.Combine(snapDir, LocalRelativePath.Replace('/', Path.DirectorySeparatorChar)));
                if (full.StartsWith(snapDir + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) && File.Exists(full))
                    return full;
            }
            var vaultRoot = Path.GetFullPath(Path.Combine(backupRoot, "_vault_files"));
            var vaultFull = Path.GetFullPath(Path.Combine(vaultRoot, LocalRelativePath.Replace('/', Path.DirectorySeparatorChar)));
            if (vaultFull.StartsWith(vaultRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) && File.Exists(vaultFull))
                return vaultFull;
        }
        return null;
    }

    public static AttachmentCategory Classify(string name, string kind, string? mime)
    {
        var ext = Path.GetExtension(name).TrimStart('.').ToLowerInvariant();
        var k = kind.ToLowerInvariant();
        var m = (mime ?? "").ToLowerInvariant();
        if (k == "image" || m.StartsWith("image/", StringComparison.Ordinal)
            || ext is "png" or "jpg" or "jpeg" or "gif" or "webp" or "heic" or "bmp" or "svg")
            return AttachmentCategory.Image;
        if (k == "audio" || m.StartsWith("audio/", StringComparison.Ordinal)
            || ext is "mp3" or "wav" or "m4a" or "ogg" or "flac" or "aac")
            return AttachmentCategory.Audio;
        if (ext is "xlsx" or "xls" or "csv" or "tsv" or "numbers" || m.Contains("spreadsheet"))
            return AttachmentCategory.Spreadsheet;
        if (ext is "pdf" or "doc" or "docx" or "txt" or "md" or "rtf" or "pptx" or "ppt" || m.Contains("pdf"))
            return AttachmentCategory.Document;
        if (ext is "py" or "cs" or "swift" or "js" or "ts" or "json" or "yaml" or "yml" or "xml" or "html" or "css" or "rs" or "go" or "cpp" or "c" or "h" or "sql" or "sh")
            return AttachmentCategory.Code;
        if (ext is "zip" or "tar" or "gz" or "7z" or "rar")
            return AttachmentCategory.Archive;
        return AttachmentCategory.Other;
    }
}

internal sealed class MessageNode
{
    public required string ChatId { get; init; }
    public required string NodeId { get; init; }
    public string? ParentId { get; set; }
    public List<string> ChildrenIds { get; set; } = new();
    public required string Role { get; init; }
    public long TimestampMs { get; init; }
    public required string Text { get; init; }
    public string Thinking { get; init; } = "";
    public string ToolsSummary { get; init; } = "";
    public List<ToolCallRecord> ToolCalls { get; init; } = new();
    public string ModelOrProvider { get; init; } = "Z.ai GLM";
    public MessageOriginKind Origin { get; init; } = MessageOriginKind.ZaiSync;
    public required string ContentHash { get; init; }
    public List<AttachmentRecord> Attachments { get; set; } = new();
    public ResponseProvenance? Provenance { get; set; }

    public bool IsUser => Role.Contains("USER", StringComparison.OrdinalIgnoreCase);

    public string FormattedStamp =>
        TimestampMs > 0
            ? DateTimeOffset.FromUnixTimeMilliseconds(TimestampMs).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
            : "";
}

internal sealed record ZCodeTodoItem(
    [property: JsonPropertyName("content")] string Content,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("priority")] string Priority,
    [property: JsonPropertyName("position")] int Position
);

internal sealed class SessionExtraMetadata
{
    [JsonPropertyName("todos")] public List<ZCodeTodoItem> Todos { get; set; } = new();
    [JsonPropertyName("summaryAdditions")] public int? SummaryAdditions { get; set; }
    [JsonPropertyName("summaryDeletions")] public int? SummaryDeletions { get; set; }
    [JsonPropertyName("summaryFiles")] public int? SummaryFiles { get; set; }
    [JsonPropertyName("summaryDiffs")] public string? SummaryDiffs { get; set; }
    [JsonPropertyName("worktreeRoot")] public string? WorktreeRoot { get; set; }
    [JsonPropertyName("subagentCount")] public int SubagentCount { get; set; }
    [JsonPropertyName("taskGroupId")] public string? TaskGroupId { get; set; }
    [JsonPropertyName("taskGroupTitle")] public string? TaskGroupTitle { get; set; }
    [JsonPropertyName("zcodeMode")] public string? ZCodeMode { get; set; }
    [JsonPropertyName("zcodeModel")] public string? ZCodeModel { get; set; }
    [JsonPropertyName("geminiOriginMethod")] public string? GeminiOriginMethod { get; set; }
}

internal sealed class ZCodeProjectSummary
{
    public required string ProjectId { get; init; }
    public required string Name { get; set; }
    public int Position { get; set; }
    public bool IsPinned { get; set; }
    public string PrimaryRootPath { get; set; } = "";
    public List<string> RootPaths { get; set; } = new();
    public string? GitRemote { get; set; }
    public int TaskCount { get; set; }
    public long CreatedAtMs { get; set; }
    public long UpdatedAtMs { get; set; }
}

internal sealed class ChatSessionSummary
{
    public required string Id { get; init; }
    public string AccountEmail { get; set; } = "";
    public required string Title { get; set; }
    public long CreatedAtMs { get; set; }
    public long UpdatedAtMs { get; set; }
    public long LastSyncedAtMs { get; set; }
    public string? ActiveLeafId { get; set; }
    public int MessageCount { get; set; }
    public int ReplyCount { get; set; }
    public int BranchCount { get; set; } = 1;
    public int RevisionCount { get; set; } = 1;
    public int SavedAttachmentCount { get; set; }
    public int MissingAttachmentCount { get; set; }
    public long TotalAttachmentBytes { get; set; }
    public bool IsPinned { get; set; }
    public string? FolderName { get; set; }
    public List<string> Tags { get; set; } = new();
    public string UserNotes { get; set; } = "";
    public SessionOnlineState OnlineState { get; set; } = SessionOnlineState.Synced;
    public string? LatestSnapshotFolder { get; set; }
    public SessionSourceKind SourceKind { get; set; } = SessionSourceKind.Zai;
    public string? ProjectId { get; set; }
    public string? WorkspacePath { get; set; }
    public SessionExtraMetadata Metadata { get; set; } = new();

    public bool IsReplyless => MessageCount > 0 && ReplyCount == 0;

    public string UpdatedText =>
        UpdatedAtMs > 0
            ? DateTimeOffset.FromUnixTimeMilliseconds(UpdatedAtMs).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
            : "unknown";
}

internal sealed record SearchResultItem(
    string ChatId,
    string? MatchedNodeId,
    string Snippet,
    SearchMatchSource MatchSource,
    double Score,
    long MatchedDateMs
)
{
    public string BadgeText => MatchSource switch
    {
        SearchMatchSource.KeywordTitle => "Title Match",
        SearchMatchSource.KeywordMessage => "Exact Match",
        SearchMatchSource.AttachmentText => "Inside File",
        SearchMatchSource.SemanticMeaning => "Meaning Match",
        SearchMatchSource.HybridBoth => "Exact + Meaning",
        _ => "Match"
    };
}

// MARK: - Safe JSON Fragment & Object Helper (Prevents Null/String/NaN Crashes)

internal static class SafeJson
{
    public static string? StringifyFragment(JsonElement el)
    {
        return el.ValueKind switch
        {
            JsonValueKind.Undefined or JsonValueKind.Null => null,
            JsonValueKind.String => el.GetString(),
            JsonValueKind.True => "true",
            JsonValueKind.False => "false",
            JsonValueKind.Number => el.GetRawText(),
            _ => el.GetRawText()
        };
    }

    public static string? StringifyProperty(JsonElement parent, string propName)
    {
        if (parent.ValueKind != JsonValueKind.Object) return null;
        return parent.TryGetProperty(propName, out var v) ? StringifyFragment(v) : null;
    }

    public static long? Long(JsonElement parent, string propName)
    {
        if (parent.ValueKind != JsonValueKind.Object || !parent.TryGetProperty(propName, out var v))
            return null;
        if (v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out long l))
            return l;
        if (v.ValueKind == JsonValueKind.Number && v.TryGetDouble(out double d) && double.IsFinite(d))
            return (long)d;
        return null;
    }
}

// MARK: - Built-in Zero-Dependency PDF Text & Attachment Text Extractor

internal static partial class AttachmentTextExtractor
{
    private static readonly HashSet<string> ReadableExts = new(StringComparer.OrdinalIgnoreCase)
    {
        "txt", "md", "csv", "tsv", "json", "yaml", "yml", "xml", "html",
        "py", "swift", "js", "ts", "cs", "rs", "go", "java", "c", "cpp", "h", "sql", "sh", "log"
    };

    public static string? ExtractText(string path, AttachmentCategory category, int maxChars = 16_000)
    {
        try
        {
            if (!File.Exists(path)) return null;
            var info = new FileInfo(path);
            if (info.Length <= 0) return null;
            var ext = info.Extension.TrimStart('.').ToLowerInvariant();

            if (ext == "pdf")
            {
                if (info.Length > 60L * 1024 * 1024) return null;
                return ExtractPdfText(path, maxChars);
            }

            if (ReadableExts.Contains(ext) && info.Length <= 2_000_000)
            {
                var raw = File.ReadAllText(path);
                if (raw.Length > maxChars) raw = raw[..maxChars];
                var trimmed = raw.Trim();
                return trimmed.Length == 0 ? null : trimmed;
            }
        }
        catch { }
        return null;
    }

    /// <summary>Extracts readable text from PDF streams (both uncompressed and
    /// FlateDecode-compressed `BT ... ET` blocks, `(...) Tj` and `[...] TJ`
    /// arrays). Works 100% offline on Windows, Linux, and macOS with zero
    /// native dependencies.</summary>
    public static string? ExtractPdfText(string pdfPath, int maxChars = 24_000)
    {
        try
        {
            var bytes = File.ReadAllBytes(pdfPath);
            var sb = new StringBuilder();
            var latin1 = Encoding.Latin1.GetString(bytes);

            // Inspect each stream ... endstream block
            int pos = 0;
            while (pos < latin1.Length && sb.Length < maxChars)
            {
                int sIdx = latin1.IndexOf("stream", pos, StringComparison.Ordinal);
                if (sIdx < 0) break;
                int eIdx = latin1.IndexOf("endstream", sIdx + 6, StringComparison.Ordinal);
                if (eIdx < 0) break;

                int dataStart = sIdx + 6;
                if (dataStart < bytes.Length && bytes[dataStart] == '\r') dataStart++;
                if (dataStart < bytes.Length && bytes[dataStart] == '\n') dataStart++;
                int dataLen = Math.Max(0, eIdx - dataStart);

                if (dataLen > 0 && dataLen <= 16 * 1024 * 1024)
                {
                    string? decodedStream = TryDecodePdfStream(bytes, dataStart, dataLen);
                    if (!string.IsNullOrEmpty(decodedStream))
                        ExtractPdfTextOperators(decodedStream, sb, maxChars);
                }
                pos = eIdx + 9;
            }

            if (sb.Length == 0)
                ExtractPdfTextOperators(latin1, sb, maxChars);

            var result = sb.ToString().Trim();
            return result.Length == 0 ? null : result;
        }
        catch
        {
            return null;
        }
    }

    private static string? TryDecodePdfStream(byte[] fileBytes, int offset, int length)
    {
        // Try ZLib (RFC 1950) first, then raw Deflate, then plain Latin1 if it contains BT/Tj
        try
        {
            using var ms = new MemoryStream(fileBytes, offset, length, writable: false);
            using var zlib = new ZLibStream(ms, CompressionMode.Decompress);
            using var outMs = new MemoryStream();
            zlib.CopyTo(outMs);
            return Encoding.Latin1.GetString(outMs.ToArray());
        }
        catch { }

        try
        {
            using var ms = new MemoryStream(fileBytes, offset, length, writable: false);
            using var deflate = new DeflateStream(ms, CompressionMode.Decompress);
            using var outMs = new MemoryStream();
            deflate.CopyTo(outMs);
            return Encoding.Latin1.GetString(outMs.ToArray());
        }
        catch { }

        var raw = Encoding.Latin1.GetString(fileBytes, offset, Math.Min(length, 256_000));
        return raw.Contains("Tj", StringComparison.Ordinal) || raw.Contains("TJ", StringComparison.Ordinal) ? raw : null;
    }

    private static void ExtractPdfTextOperators(string content, StringBuilder sb, int maxChars)
    {
        // Match PDF literal strings `(...)` inside text blocks
        int i = 0;
        while (i < content.Length && sb.Length < maxChars)
        {
            int bt = content.IndexOf("BT", i, StringComparison.Ordinal);
            if (bt < 0) break;
            int et = content.IndexOf("ET", bt + 2, StringComparison.Ordinal);
            if (et < 0) et = content.Length;

            int p = bt + 2;
            while (p < et && sb.Length < maxChars)
            {
                if (content[p] == '(')
                {
                    p++;
                    var token = new StringBuilder();
                    int depth = 1;
                    while (p < et && depth > 0)
                    {
                        char c = content[p++];
                        if (c == '\\' && p < et)
                        {
                            char esc = content[p++];
                            token.Append(esc switch
                            {
                                'n' => '\n',
                                'r' => '\r',
                                't' => '\t',
                                '(' => '(',
                                ')' => ')',
                                '\\' => '\\',
                                _ => esc
                            });
                        }
                        else if (c == '(') { depth++; token.Append(c); }
                        else if (c == ')')
                        {
                            depth--;
                            if (depth > 0) token.Append(c);
                        }
                        else token.Append(c);
                    }
                    var str = token.ToString();
                    if (str.Any(ch => char.IsLetterOrDigit(ch)))
                    {
                        if (sb.Length > 0 && !char.IsWhiteSpace(sb[^1])) sb.Append(' ');
                        sb.Append(str);
                    }
                }
                else
                {
                    p++;
                }
            }
            if (sb.Length > 0 && sb[^1] != '\n') sb.Append('\n');
            i = et + 2;
        }
    }
}

// MARK: - On-Device Semantic Feature-Hashing & Synonym Vector Embedder (SIMD Accelerated)

internal static class LocalSemanticEmbedder
{
    public const int VectorDim = 256;

    // Curated domain synonym clusters so semantic queries like "roofing contractor price"
    // strongly match "cedar shingle roof repair $8,450" even with zero exact word overlap!
    private static readonly (string Canonical, string[] Synonyms)[] ConceptClusters =
    {
        ("concept_roof_home", new[] { "roof", "roofing", "shingle", "shingles", "cedar", "gutter", "attic", "siding", "house", "home", "leak", "rafter" }),
        ("concept_cost_price", new[] { "price", "pricing", "cost", "quote", "estimate", "invoice", "bill", "total", "payment", "deposit", "fee", "charge", "budget", "discount", "subtotal", "dollar", "usd" }),
        ("concept_contractor_work", new[] { "contractor", "repair", "install", "builder", "vendor", "warranty", "service", "labor", "inspection", "maintenance" }),
        ("concept_tax_finance", new[] { "tax", "taxes", "irs", "deduction", "accounting", "audit", "expense", "revenue", "salary", "payroll", "receipt" }),
        ("concept_code_software", new[] { "code", "function", "method", "script", "bug", "error", "exception", "crash", "compile", "build", "python", "swift", "csharp", "database", "sqlite", "query" }),
        ("concept_medical_health", new[] { "doctor", "medical", "clinic", "hospital", "symptom", "prescription", "insurance", "claim", "denial", "appeal", "patient" }),
        ("concept_travel_trip", new[] { "flight", "hotel", "itinerary", "booking", "airline", "vacation", "trip", "passport", "ticket", "luggage" }),
        ("concept_legal_contract", new[] { "contract", "agreement", "clause", "lawyer", "legal", "liability", "terms", "policy", "foia", "cpra", "notice" }),
    };

    private static readonly Dictionary<string, string> WordToConcept = BuildConceptMap();

    private static Dictionary<string, string> BuildConceptMap()
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var (canon, syns) in ConceptClusters)
            foreach (var s in syns)
                map[s] = canon;
        return map;
    }

    public static float[]? Embed(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var cleaned = text.Replace("```", " ").Replace('\n', ' ').Trim().ToLowerInvariant();
        if (cleaned.Length < 4) return null;
        if (cleaned.Length > 2000) cleaned = cleaned[..2000];

        var vec = new float[VectorDim];
        var words = Regex.Matches(cleaned, @"[a-z0-9]{2,}")
            .Select(m => m.Value)
            .ToList();
        if (words.Count == 0) return null;

        foreach (var w in words)
        {
            string stem = StemWord(w);
            AccumulateFeature(vec, "w:" + stem, 1.4f);

            if (WordToConcept.TryGetValue(w, out var concept) || WordToConcept.TryGetValue(stem, out concept))
                AccumulateFeature(vec, "c:" + concept, 2.8f);

            // Character 3-grams for fuzzy/morphological resilience
            if (w.Length >= 4)
            {
                for (int i = 0; i <= w.Length - 3; i++)
                    AccumulateFeature(vec, "g:" + w.Substring(i, 3), 0.35f);
            }
        }

        float normSq = 0f;
        for (int i = 0; i < vec.Length; i++)
            normSq += vec[i] * vec[i];
        if (normSq <= 1e-8f) return null;
        float invNorm = 1.0f / MathF.Sqrt(normSq);
        for (int i = 0; i < vec.Length; i++)
            vec[i] *= invNorm;
        return vec;
    }

    public static float CosineSimilarity(ReadOnlySpan<float> a, ReadOnlySpan<float> b)
    {
        if (a.Length != b.Length || a.Length == 0) return 0f;
        float dot = 0f;
        for (int i = 0; i < a.Length; i++)
            dot += a[i] * b[i];
        return dot;
    }

    public static byte[] ToBytes(float[] vec)
    {
        var bytes = new byte[vec.Length * sizeof(float)];
        Buffer.BlockCopy(vec, 0, bytes, 0, bytes.Length);
        return bytes;
    }

    public static float[] FromBytes(byte[] bytes)
    {
        var vec = new float[bytes.Length / sizeof(float)];
        Buffer.BlockCopy(bytes, 0, vec, 0, bytes.Length);
        return vec;
    }

    private static string StemWord(string w)
    {
        if (w.Length > 5 && w.EndsWith("ing", StringComparison.Ordinal)) return w[..^3];
        if (w.Length > 4 && w.EndsWith("ed", StringComparison.Ordinal)) return w[..^2];
        if (w.Length > 4 && w.EndsWith("es", StringComparison.Ordinal)) return w[..^2];
        if (w.Length > 3 && w.EndsWith("s", StringComparison.Ordinal)) return w[..^1];
        return w;
    }

    private static void AccumulateFeature(float[] vec, string feature, float weight)
    {
        uint h = 2166136261u;
        foreach (char c in feature)
            h = (h ^ c) * 16777619u;
        int idx = (int)(h % (uint)VectorDim);
        float sign = ((h >> 16) & 1u) == 0 ? 1.0f : -1.0f;
        vec[idx] += sign * weight;
    }
}

// MARK: - SQLite VaultStore (Identical Table & Column Schema to macOS 26+ VaultStore)

internal sealed class VaultStore : IDisposable
{
    public string DbPath { get; }
    public string BackupRootPath { get; }
    private readonly object _gate = new();
    private readonly SqliteConnection _conn;

    public static string DefaultBackupRootPath => Snapshots.Root;

    public static string DefaultDatabasePath
    {
        get
        {
            var appData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(appData))
                appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");
            return Path.Combine(appData, "ZaiChatRecovery", "library.sqlite");
        }
    }

    public VaultStore(string? dbPath = null, string? backupRootPath = null)
    {
        DbPath = dbPath ?? DefaultDatabasePath;
        BackupRootPath = backupRootPath ?? DefaultBackupRootPath;
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(DbPath))!);
        var csb = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Pooling = false
        };
        _conn = new SqliteConnection(csb.ToString());
        _conn.Open();
        Migrate();
    }

    public void Dispose()
    {
        lock (_gate)
        {
            try { _conn.Dispose(); } catch { }
        }
    }

    private const string SessionSelectColumns = """
        id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
        active_leaf_id, message_count, reply_count, branch_count, revision_count,
        saved_att_count, missing_att_count, total_att_bytes, is_pinned, folder_name,
        tags_json, user_notes, online_state, latest_snapshot_folder,
        source_kind, project_id, workspace_path, metadata_json
        """;

    private void Migrate()
    {
        lock (_gate)
        {
            ExecuteNonQuery("""
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;
                PRAGMA foreign_keys = ON;

                CREATE TABLE IF NOT EXISTS accounts (
                    email TEXT PRIMARY KEY,
                    user_id TEXT,
                    last_checked_ms INTEGER NOT NULL DEFAULT 0,
                    chat_count INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS folders (
                    name TEXT PRIMARY KEY,
                    created_at_ms INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS imported_snapshots (
                    folder_name TEXT PRIMARY KEY,
                    imported_at_ms INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS sessions (
                    id TEXT PRIMARY KEY,
                    account_email TEXT NOT NULL DEFAULT '',
                    title TEXT NOT NULL,
                    created_at_ms INTEGER NOT NULL DEFAULT 0,
                    updated_at_ms INTEGER NOT NULL DEFAULT 0,
                    last_synced_at_ms INTEGER NOT NULL DEFAULT 0,
                    active_leaf_id TEXT,
                    message_count INTEGER NOT NULL DEFAULT 0,
                    reply_count INTEGER NOT NULL DEFAULT 0,
                    branch_count INTEGER NOT NULL DEFAULT 1,
                    revision_count INTEGER NOT NULL DEFAULT 0,
                    saved_att_count INTEGER NOT NULL DEFAULT 0,
                    missing_att_count INTEGER NOT NULL DEFAULT 0,
                    total_att_bytes INTEGER NOT NULL DEFAULT 0,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    folder_name TEXT,
                    tags_json TEXT NOT NULL DEFAULT '[]',
                    user_notes TEXT NOT NULL DEFAULT '',
                    online_state TEXT NOT NULL DEFAULT 'synced',
                    latest_snapshot_folder TEXT
                );

                CREATE TABLE IF NOT EXISTS message_nodes (
                    chat_id TEXT NOT NULL,
                    node_id TEXT NOT NULL,
                    parent_id TEXT,
                    children_json TEXT NOT NULL DEFAULT '[]',
                    seq_order INTEGER NOT NULL DEFAULT 0,
                    role TEXT NOT NULL,
                    timestamp_ms INTEGER NOT NULL DEFAULT 0,
                    text TEXT NOT NULL DEFAULT '',
                    thinking TEXT NOT NULL DEFAULT '',
                    tools_summary TEXT NOT NULL DEFAULT '',
                    tool_calls_json TEXT NOT NULL DEFAULT '[]',
                    model_or_provider TEXT NOT NULL DEFAULT '',
                    origin TEXT NOT NULL DEFAULT 'zai_sync',
                    content_hash TEXT NOT NULL DEFAULT '',
                    provenance_json TEXT,
                    PRIMARY KEY (chat_id, node_id)
                );
                CREATE INDEX IF NOT EXISTS idx_nodes_chat ON message_nodes(chat_id, seq_order);
                CREATE INDEX IF NOT EXISTS idx_nodes_timestamp ON message_nodes(timestamp_ms);

                CREATE TABLE IF NOT EXISTS chat_revisions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    chat_id TEXT NOT NULL,
                    captured_at_ms INTEGER NOT NULL,
                    snapshot_folder TEXT,
                    title TEXT NOT NULL,
                    active_leaf_id TEXT,
                    active_nodes_json TEXT NOT NULL,
                    message_count INTEGER NOT NULL,
                    saved_atts INTEGER NOT NULL,
                    missing_atts INTEGER NOT NULL,
                    tree_hash TEXT NOT NULL,
                    summary_line TEXT NOT NULL,
                    events_json TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_revisions_chat ON chat_revisions(chat_id, captured_at_ms DESC);
                CREATE INDEX IF NOT EXISTS idx_revisions_time ON chat_revisions(captured_at_ms);

                CREATE TABLE IF NOT EXISTS attachments (
                    id TEXT PRIMARY KEY,
                    chat_id TEXT NOT NULL,
                    chat_title TEXT NOT NULL DEFAULT '',
                    message_node_id TEXT NOT NULL,
                    role TEXT NOT NULL DEFAULT 'USER',
                    timestamp_ms INTEGER NOT NULL DEFAULT 0,
                    z_file_id TEXT,
                    source_url TEXT,
                    name TEXT NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'file',
                    mime_type TEXT,
                    declared_size INTEGER NOT NULL DEFAULT 0,
                    actual_size INTEGER NOT NULL DEFAULT 0,
                    sha256 TEXT,
                    local_rel_path TEXT,
                    abs_override_path TEXT,
                    online_state TEXT NOT NULL DEFAULT 'unknown',
                    offline_state TEXT NOT NULL DEFAULT 'not_downloaded',
                    extracted_text TEXT,
                    last_error TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_att_chat ON attachments(chat_id);
                CREATE INDEX IF NOT EXISTS idx_att_sha ON attachments(sha256);
                CREATE INDEX IF NOT EXISTS idx_att_file_id ON attachments(z_file_id);

                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    chat_id UNINDEXED,
                    node_id UNINDEXED,
                    source_kind UNINDEXED,
                    title,
                    body,
                    tokenize = 'unicode61 remove_diacritics 2'
                );

                CREATE TABLE IF NOT EXISTS message_embeddings (
                    chunk_id TEXT PRIMARY KEY,
                    chat_id TEXT NOT NULL,
                    node_id TEXT,
                    timestamp_ms INTEGER NOT NULL DEFAULT 0,
                    snippet TEXT NOT NULL,
                    dim INTEGER NOT NULL,
                    vector BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_emb_chat ON message_embeddings(chat_id);

                CREATE TABLE IF NOT EXISTS zcode_projects (
                    project_id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    position INTEGER NOT NULL DEFAULT 0,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    primary_root_path TEXT NOT NULL DEFAULT '',
                    roots_json TEXT NOT NULL DEFAULT '[]',
                    git_remote TEXT,
                    groups_json TEXT NOT NULL DEFAULT '{}',
                    created_at_ms INTEGER NOT NULL DEFAULT 0,
                    updated_at_ms INTEGER NOT NULL DEFAULT 0
                );
                """);

            try { ExecuteNonQuery("ALTER TABLE message_nodes ADD COLUMN provenance_json TEXT;"); } catch { }
            try { ExecuteNonQuery("ALTER TABLE sessions ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'zai';"); } catch { }
            try { ExecuteNonQuery("ALTER TABLE sessions ADD COLUMN project_id TEXT;"); } catch { }
            try { ExecuteNonQuery("ALTER TABLE sessions ADD COLUMN workspace_path TEXT;"); } catch { }
            try { ExecuteNonQuery("ALTER TABLE sessions ADD COLUMN metadata_json TEXT NOT NULL DEFAULT '{}';"); } catch { }
        }
    }

    public static string Sha256Hex(string input) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(input))).ToLowerInvariant();

    public static string? Sha256File(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            using var fs = File.OpenRead(path);
            return Convert.ToHexString(SHA256.HashData(fs)).ToLowerInvariant();
        }
        catch { return null; }
    }

    // MARK: - DAG Active Branch Linearization

    public static List<MessageNode> LinearizeActiveBranch(Dictionary<string, MessageNode> nodes, string? activeLeafId)
    {
        if (!string.IsNullOrEmpty(activeLeafId) && nodes.ContainsKey(activeLeafId))
        {
            var chain = new List<MessageNode>();
            var visited = new HashSet<string>(StringComparer.Ordinal);
            string? cursor = activeLeafId;
            while (!string.IsNullOrEmpty(cursor) && nodes.TryGetValue(cursor, out var node) && visited.Add(cursor))
            {
                chain.Add(node);
                cursor = !string.IsNullOrEmpty(node.ParentId) ? node.ParentId : null;
            }
            chain.Reverse();
            return chain;
        }

        var byParent = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        foreach (var (id, node) in nodes)
        {
            var p = node.ParentId ?? "";
            if (!byParent.TryGetValue(p, out var list))
                byParent[p] = list = new List<string>();
            list.Add(id);
        }
        foreach (var list in byParent.Values)
        {
            list.Sort((a, b) =>
            {
                long ta = nodes[a].TimestampMs;
                long tb = nodes[b].TimestampMs;
                return ta == tb ? string.CompareOrdinal(a, b) : ta.CompareTo(tb);
            });
        }

        if (byParent.TryGetValue("", out var roots) && roots.Count > 0)
        {
            var ordered = new List<MessageNode>();
            var visited = new HashSet<string>(StringComparer.Ordinal);
            foreach (var r in roots)
            {
                string? cur = r;
                while (!string.IsNullOrEmpty(cur) && nodes.TryGetValue(cur, out var node) && visited.Add(cur))
                {
                    ordered.Add(node);
                    cur = byParent.TryGetValue(cur, out var kids) && kids.Count > 0 ? kids[^1] : null;
                    if (ordered.Count > nodes.Count) break;
                }
            }
            return ordered;
        }

        return nodes.Values.OrderBy(n => n.TimestampMs).ToList();
    }

    // MARK: - Upsert Session Graph + Compute Revision Diffs + Rebuild Search Index

    public ChatRevision? UpsertSessionGraph(
        string chatId,
        string accountEmail,
        string title,
        long createdAtMs,
        long updatedAtMs,
        long capturedAtMs,
        string? activeLeafId,
        List<MessageNode> nodes,
        string? snapshotFolder,
        SessionOnlineState onlineState = SessionOnlineState.Synced,
        RevisionChangeKind? customChangeKind = null,
        string? customSummary = null,
        SessionSourceKind? sourceKind = null,
        string? projectId = null,
        string? workspacePath = null,
        SessionExtraMetadata? metadata = null,
        string? folderName = null)
    {
        lock (_gate)
        {
            using var tx = _conn.BeginTransaction();
            try
            {
                if (!string.IsNullOrWhiteSpace(accountEmail))
                {
                    ExecuteParams("""
                        INSERT INTO accounts(email, last_checked_ms) VALUES(@e, @t)
                        ON CONFLICT(email) DO UPDATE SET last_checked_ms=excluded.last_checked_ms;
                        """, ("@e", accountEmail), ("@t", capturedAtMs));
                }

                var previousNodes = FetchNodeMapLocked(chatId);
                var previousLatestRev = FetchRevisionsLocked(chatId).FirstOrDefault();

                var mergedMap = new Dictionary<string, MessageNode>(previousNodes, StringComparer.Ordinal);
                for (int idx = 0; idx < nodes.Count; idx++)
                {
                    var incoming = nodes[idx];
                    if (mergedMap.TryGetValue(incoming.NodeId, out var prev))
                    {
                        var combined = new List<string>(prev.ChildrenIds);
                        foreach (var ch in incoming.ChildrenIds)
                            if (!combined.Contains(ch))
                                combined.Add(ch);
                        incoming.ChildrenIds = combined;
                    }
                    mergedMap[incoming.NodeId] = incoming;
                    SaveNodeLocked(incoming, idx);
                    foreach (var att in incoming.Attachments)
                    {
                        att.ChatTitle = title;
                        SaveAttachmentLocked(att);
                    }
                }

                // Ensure parent -> children links are consistent in the DAG
                foreach (var node in mergedMap.Values)
                {
                    if (!string.IsNullOrEmpty(node.ParentId)
                        && mergedMap.TryGetValue(node.ParentId, out var parent)
                        && !parent.ChildrenIds.Contains(node.NodeId))
                    {
                        parent.ChildrenIds.Add(node.NodeId);
                        UpdateChildrenJsonLocked(chatId, parent.NodeId, parent.ChildrenIds);
                    }
                }

                string? resolvedLeaf = (!string.IsNullOrEmpty(activeLeafId) && mergedMap.ContainsKey(activeLeafId))
                    ? activeLeafId
                    : mergedMap.Values.OrderByDescending(n => n.TimestampMs).FirstOrDefault()?.NodeId;

                var activeChain = LinearizeActiveBranch(mergedMap, resolvedLeaf);
                var activeIds = activeChain.Select(n => n.NodeId).ToList();
                var allChatAtts = FetchAttachmentsLocked(chatId);
                var activeIdSet = activeIds.ToHashSet(StringComparer.Ordinal);
                var activeAtts = allChatAtts.Where(a => activeIdSet.Contains(a.MessageNodeId)).ToList();

                int savedAtts = activeAtts.Count(a => a.IsAvailableOffline);
                int missingAtts = activeAtts.Count - savedAtts;
                long totalBytes = activeAtts.Sum(a => Math.Max(a.ActualSize, a.DeclaredSize));
                int replyCount = activeChain.Count(n => !n.IsUser);
                int branchForks = Math.Max(1, mergedMap.Values.Count(n => n.ChildrenIds.Count > 1) + 1);

                var sigParts = new List<string> { title, resolvedLeaf ?? "" };
                sigParts.AddRange(activeChain.Select(n => $"{n.NodeId}:{n.ContentHash}"));
                sigParts.AddRange(activeAtts.Select(a => $"{a.Id}:{a.OfflineState}:{a.OnlineState}"));
                string treeHash = Sha256Hex(string.Join("|", sigParts));

                ChatRevision? createdRev = null;
                if (previousLatestRev?.TreeHash != treeHash)
                {
                    var (events, summaryLine) = BuildRevisionDiff(
                        previousLatestRev, previousNodes, title, activeChain, activeAtts, customChangeKind, customSummary);
                    string activeJson = JsonSerializer.Serialize(activeIds);
                    string eventsJson = JsonSerializer.Serialize(events);

                    ExecuteParams("""
                        INSERT INTO chat_revisions(
                            chat_id, captured_at_ms, snapshot_folder, title, active_leaf_id,
                            active_nodes_json, message_count, saved_atts, missing_atts,
                            tree_hash, summary_line, events_json
                        ) VALUES (@cid, @cap, @snap, @title, @leaf, @anodes, @mc, @sa, @ma, @th, @sum, @ev);
                        """,
                        ("@cid", chatId), ("@cap", capturedAtMs), ("@snap", (object?)snapshotFolder ?? DBNull.Value),
                        ("@title", title), ("@leaf", (object?)resolvedLeaf ?? DBNull.Value),
                        ("@anodes", activeJson), ("@mc", activeChain.Count),
                        ("@sa", savedAtts), ("@ma", missingAtts),
                        ("@th", treeHash), ("@sum", summaryLine), ("@ev", eventsJson));

                    long revId = ScalarLongLocked("SELECT last_insert_rowid();");
                    createdRev = new ChatRevision(
                        revId, chatId, capturedAtMs, snapshotFolder, title, resolvedLeaf,
                        activeIds, activeChain.Count, savedAtts, missingAtts, treeHash, summaryLine, events);
                }

                int revCount = (int)ScalarLongLocked("SELECT COUNT(*) FROM chat_revisions WHERE chat_id = @cid;", ("@cid", chatId));
                bool hasLocal = mergedMap.Values.Any(n => n.Origin != MessageOriginKind.ZaiSync);
                var effectiveState = (hasLocal && onlineState == SessionOnlineState.Synced)
                    ? SessionOnlineState.LocalExtended
                    : onlineState;
                long effectiveCreated = createdAtMs > 0 ? createdAtMs : (activeChain.FirstOrDefault()?.TimestampMs ?? updatedAtMs);
                long effectiveUpdated = Math.Max(updatedAtMs, activeChain.LastOrDefault()?.TimestampMs ?? 0);
                string? metaJson = metadata is null ? null : JsonSerializer.Serialize(metadata);
                string? srcStr = sourceKind is { } sk ? ToDbSourceKind(sk) : null;

                ExecuteParams("""
                    INSERT INTO sessions(
                        id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                        active_leaf_id, message_count, reply_count, branch_count, revision_count,
                        saved_att_count, missing_att_count, total_att_bytes, online_state, latest_snapshot_folder,
                        source_kind, project_id, workspace_path, metadata_json, folder_name
                    ) VALUES (@id, @em, @title, @cr, @up, @sync, @leaf, @mc, @rc, @bc, @revc, @sa, @ma, @bytes, @st, @snap, COALESCE(@src, 'zai'), @pid, @ws, COALESCE(@meta, '{}'), @fn)
                    ON CONFLICT(id) DO UPDATE SET
                        account_email = CASE WHEN excluded.account_email != '' THEN excluded.account_email ELSE sessions.account_email END,
                        title = excluded.title,
                        created_at_ms = CASE WHEN sessions.created_at_ms = 0 THEN excluded.created_at_ms ELSE MIN(sessions.created_at_ms, excluded.created_at_ms) END,
                        updated_at_ms = MAX(sessions.updated_at_ms, excluded.updated_at_ms),
                        last_synced_at_ms = MAX(sessions.last_synced_at_ms, excluded.last_synced_at_ms),
                        active_leaf_id = excluded.active_leaf_id,
                        message_count = excluded.message_count,
                        reply_count = excluded.reply_count,
                        branch_count = excluded.branch_count,
                        revision_count = excluded.revision_count,
                        saved_att_count = excluded.saved_att_count,
                        missing_att_count = excluded.missing_att_count,
                        total_att_bytes = excluded.total_att_bytes,
                        online_state = excluded.online_state,
                        latest_snapshot_folder = COALESCE(excluded.latest_snapshot_folder, sessions.latest_snapshot_folder),
                        source_kind = CASE WHEN @src IS NOT NULL THEN excluded.source_kind ELSE sessions.source_kind END,
                        project_id = COALESCE(excluded.project_id, sessions.project_id),
                        workspace_path = COALESCE(excluded.workspace_path, sessions.workspace_path),
                        metadata_json = CASE WHEN @meta IS NOT NULL THEN excluded.metadata_json ELSE sessions.metadata_json END,
                        folder_name = COALESCE(excluded.folder_name, sessions.folder_name);
                    """,
                    ("@id", chatId), ("@em", accountEmail), ("@title", title),
                    ("@cr", effectiveCreated), ("@up", effectiveUpdated), ("@sync", capturedAtMs),
                    ("@leaf", (object?)resolvedLeaf ?? DBNull.Value),
                    ("@mc", activeChain.Count), ("@rc", replyCount), ("@bc", branchForks), ("@revc", revCount),
                    ("@sa", savedAtts), ("@ma", missingAtts), ("@bytes", totalBytes),
                    ("@st", ToDbOnlineState(effectiveState)),
                    ("@snap", (object?)snapshotFolder ?? DBNull.Value),
                    ("@src", (object?)srcStr ?? DBNull.Value),
                    ("@pid", (object?)projectId ?? DBNull.Value),
                    ("@ws", (object?)workspacePath ?? DBNull.Value),
                    ("@meta", (object?)metaJson ?? DBNull.Value),
                    ("@fn", (object?)folderName ?? DBNull.Value));

                RebuildSearchIndexForChatLocked(chatId, title, mergedMap.Values.ToList(), allChatAtts);

                tx.Commit();
                return createdRev;
            }
            catch
            {
                try { tx.Rollback(); } catch { }
                throw;
            }
        }
    }

    private static (List<RevisionChangeEvent> Events, string SummaryLine) BuildRevisionDiff(
        ChatRevision? prev,
        Dictionary<string, MessageNode> previousNodes,
        string newTitle,
        List<MessageNode> newActiveChain,
        List<AttachmentRecord> attachments,
        RevisionChangeKind? customKind,
        string? customSummary)
    {
        if (customKind is { } ck && !string.IsNullOrWhiteSpace(customSummary))
        {
            return (new List<RevisionChangeEvent>
            {
                new(ToDbChangeKind(ck), newActiveChain.LastOrDefault()?.NodeId, null, customSummary)
            }, customSummary);
        }

        if (prev is null)
        {
            string fileNote = attachments.Count == 0
                ? ""
                : $" · {attachments.Count(a => a.IsAvailableOffline)} file{(attachments.Count == 1 ? "" : "s")}";
            string line = $"First saved ({newActiveChain.Count} message{(newActiveChain.Count == 1 ? "" : "s")}{fileNote})";
            return (new List<RevisionChangeEvent>
            {
                new(ToDbChangeKind(RevisionChangeKind.InitialImport), null, null, line)
            }, line);
        }

        var events = new List<RevisionChangeEvent>();
        var fragments = new List<string>();

        if (!string.Equals(prev.Title, newTitle, StringComparison.Ordinal))
        {
            string msg = $"Renamed from \"{prev.Title}\" to \"{newTitle}\"";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.TitleRenamed), null, prev.Title, msg));
            fragments.Add("title renamed");
        }

        var prevSet = prev.ActiveNodeIds.ToHashSet(StringComparer.Ordinal);
        var addedNodes = newActiveChain.Where(n => !prevSet.Contains(n.NodeId)).ToList();
        int editedCount = 0;

        foreach (var node in newActiveChain.Where(n => prevSet.Contains(n.NodeId)))
        {
            if (previousNodes.TryGetValue(node.NodeId, out var oldNode)
                && !string.Equals(oldNode.ContentHash, node.ContentHash, StringComparison.Ordinal))
            {
                editedCount++;
                events.Add(new(ToDbChangeKind(RevisionChangeKind.MessageEdited), node.NodeId, oldNode.Text,
                    $"Edited {(node.IsUser ? "question" : "reply")}"));
            }
        }

        var newIdSet = newActiveChain.Select(n => n.NodeId).ToHashSet(StringComparer.Ordinal);
        var droppedFromActive = prev.ActiveNodeIds.Where(id => !newIdSet.Contains(id)).ToList();
        if (droppedFromActive.Count > 0 && addedNodes.Count > 0)
        {
            string msg = $"Switched/regenerated branch (+{addedNodes.Count} turn{(addedNodes.Count == 1 ? "" : "s")}, {droppedFromActive.Count} earlier kept in history)";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.ReplyRegenerated), addedNodes[0].NodeId, null, msg));
            fragments.Add("regenerated reply");
        }
        else if (addedNodes.Count > 0)
        {
            string msg = $"+{addedNodes.Count} new message{(addedNodes.Count == 1 ? "" : "s")}";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.MessagesAdded), addedNodes[0].NodeId, null, msg));
            fragments.Add(msg);
        }

        if (editedCount > 0)
            fragments.Add($"{editedCount} edited");

        int savedNow = attachments.Count(a => a.IsAvailableOffline);
        int healedNow = attachments.Count(a => a.OfflineState == AttachmentOfflineState.HealedFromSnapshot);
        int missingNow = attachments.Count - savedNow;

        if (healedNow > 0)
        {
            string msg = $"{healedNow} file{(healedNow == 1 ? "" : "s")} auto-healed from earlier backup";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.AttachmentHealed), null, null, msg));
            fragments.Add(msg);
        }
        else if (savedNow > prev.SavedAttachments)
        {
            int delta = savedNow - prev.SavedAttachments;
            string msg = $"+{delta} file{(delta == 1 ? "" : "s")} saved offline";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.AttachmentSaved), null, null, msg));
            fragments.Add(msg);
        }

        if (missingNow > prev.MissingAttachments)
        {
            int delta = missingNow - prev.MissingAttachments;
            string msg = $"{delta} file link{(delta == 1 ? "" : "s")} expired online";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.AttachmentExpired), null, null, msg));
            fragments.Add(msg);
        }

        if (fragments.Count == 0)
        {
            string fallback = $"Updated metadata ({newActiveChain.Count} messages)";
            events.Add(new(ToDbChangeKind(RevisionChangeKind.MessagesAdded), null, null, fallback));
            return (events, fallback);
        }

        return (events, string.Join(" · ", fragments));
    }

    // MARK: - Follow-Ups, Cherry-Picked Sessions & Branch Switching

    public (MessageNode UserNode, MessageNode AssistantNode, ChatRevision? Revision) AppendFollowUpExchange(
        string chatId,
        string? fromParentNodeId,
        string userPrompt,
        string assistantReply,
        string providerBadge,
        MessageOriginKind origin = MessageOriginKind.LocalFollowUp,
        List<AttachmentRecord>? extraAttachments = null,
        ResponseProvenance? provenance = null)
    {
        var session = FetchSession(chatId)
            ?? throw new InvalidOperationException($"Conversation '{chatId}' not found.");
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string? rawParent = fromParentNodeId ?? session.ActiveLeafId;
        string? parentId = !string.IsNullOrEmpty(rawParent) ? rawParent : null;
        string uId = "local-u-" + Guid.NewGuid().ToString("N")[..12];
        string aId = "local-a-" + Guid.NewGuid().ToString("N")[..12];

        string effectiveTitle = session.Title;
        if (session.MessageCount == 0 && session.Title.StartsWith("New Visual Query", StringComparison.Ordinal))
        {
            var firstLine = userPrompt.Split('\n').Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0) ?? "";
            if (firstLine.Length > 0)
                effectiveTitle = firstLine.Length > 56 ? firstLine[..56] + "…" : firstLine;
        }

        var uAtts = new List<AttachmentRecord>();
        if (extraAttachments is not null)
        {
            for (int i = 0; i < extraAttachments.Count; i++)
            {
                var a = extraAttachments[i];
                uAtts.Add(new AttachmentRecord
                {
                    Id = $"{chatId}|{uId}|{a.Name}|{i}",
                    ChatId = chatId,
                    ChatTitle = effectiveTitle,
                    MessageNodeId = uId,
                    Role = "USER",
                    TimestampMs = nowMs,
                    Name = a.Name,
                    Kind = a.Kind,
                    MimeType = a.MimeType,
                    DeclaredSize = a.DeclaredSize,
                    ActualSize = a.ActualSize,
                    Sha256 = a.Sha256,
                    LocalRelativePath = a.LocalRelativePath,
                    AbsoluteOverridePath = a.AbsoluteOverridePath,
                    OnlineState = AttachmentOnlineState.LocalOnly,
                    OfflineState = AttachmentOfflineState.UserLinked,
                    ExtractedText = a.ExtractedText
                });
            }
        }

        var uNode = new MessageNode
        {
            ChatId = chatId,
            NodeId = uId,
            ParentId = parentId,
            ChildrenIds = new List<string> { aId },
            Role = "USER",
            TimestampMs = nowMs,
            Text = userPrompt,
            ModelOrProvider = "You",
            Origin = origin,
            ContentHash = Sha256Hex("USER|" + userPrompt),
            Attachments = uAtts
        };

        var aNode = new MessageNode
        {
            ChatId = chatId,
            NodeId = aId,
            ParentId = uId,
            ChildrenIds = new List<string>(),
            Role = "ASSISTANT",
            TimestampMs = nowMs + 1,
            Text = assistantReply,
            ModelOrProvider = providerBadge,
            Origin = origin,
            ContentHash = Sha256Hex("ASSISTANT|" + assistantReply),
            Provenance = provenance
        };

        var changeKind = origin switch
        {
            MessageOriginKind.VoiceTurn or MessageOriginKind.PhoneCall => RevisionChangeKind.VoiceConversationAdded,
            MessageOriginKind.PeerReview => RevisionChangeKind.PeerReviewAdded,
            _ => RevisionChangeKind.LocalFollowUpAdded
        };

        var summary = origin switch
        {
            MessageOriginKind.VoiceTurn or MessageOriginKind.PhoneCall => $"Voice conversation turn ({providerBadge})",
            MessageOriginKind.PeerReview => $"Second-opinion review by {providerBadge}",
            MessageOriginKind.CherryPickSynthesis => $"Cherry-picked synthesis by {providerBadge}",
            _ => $"Follow-up answered by {providerBadge}"
        };

        var rev = UpsertSessionGraph(
            chatId, session.AccountEmail, effectiveTitle, session.CreatedAtMs, nowMs + 1, nowMs + 1,
            aId, new List<MessageNode> { uNode, aNode }, session.LatestSnapshotFolder,
            SessionOnlineState.LocalExtended, changeKind, summary);

        return (uNode, aNode, rev);
    }

    public string CreateCherryPickedSession(
        string title,
        string assembledContextMarkdown,
        string userQuestion,
        string assistantReply,
        string providerBadge,
        List<AttachmentRecord> attachments,
        ResponseProvenance? provenance = null)
    {
        string chatId = "cherry-" + Guid.NewGuid().ToString("N")[..16];
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string uId = "u-" + Guid.NewGuid().ToString("N")[..12];
        string aId = "a-" + Guid.NewGuid().ToString("N")[..12];

        string promptBody = $"{userQuestion}\n\n---\n{assembledContextMarkdown}";
        var boundAtts = attachments.Select((a, idx) => new AttachmentRecord
        {
            Id = $"{chatId}|{uId}|{a.Name}|{idx}",
            ChatId = chatId,
            ChatTitle = title,
            MessageNodeId = uId,
            Role = "USER",
            TimestampMs = nowMs,
            ZFileId = a.ZFileId,
            SourceUrl = a.SourceUrl,
            Name = a.Name,
            Kind = a.Kind,
            MimeType = a.MimeType,
            DeclaredSize = a.DeclaredSize,
            ActualSize = a.ActualSize,
            Sha256 = a.Sha256,
            LocalRelativePath = a.LocalRelativePath,
            AbsoluteOverridePath = a.AbsoluteOverridePath,
            OnlineState = a.OnlineState,
            OfflineState = a.OfflineState,
            ExtractedText = a.ExtractedText
        }).ToList();

        var uNode = new MessageNode
        {
            ChatId = chatId,
            NodeId = uId,
            ParentId = null,
            ChildrenIds = new List<string> { aId },
            Role = "USER",
            TimestampMs = nowMs,
            Text = promptBody,
            ModelOrProvider = "You (Cherry-Picked)",
            Origin = MessageOriginKind.CherryPickSynthesis,
            ContentHash = Sha256Hex("USER|" + promptBody),
            Attachments = boundAtts
        };

        var aNode = new MessageNode
        {
            ChatId = chatId,
            NodeId = aId,
            ParentId = uId,
            ChildrenIds = new List<string>(),
            Role = "ASSISTANT",
            TimestampMs = nowMs + 1,
            Text = assistantReply,
            ModelOrProvider = providerBadge,
            Origin = MessageOriginKind.CherryPickSynthesis,
            ContentHash = Sha256Hex("ASSISTANT|" + assistantReply),
            Provenance = provenance
        };

        UpsertSessionGraph(
            chatId, "", title, nowMs, nowMs + 1, nowMs + 1, aId,
            new List<MessageNode> { uNode, aNode }, null,
            SessionOnlineState.LocalExtended, RevisionChangeKind.LocalFollowUpAdded,
            $"Created from cherry-picked excerpts ({providerBadge})");

        return chatId;
    }

    public string CreateEmptyLocalSession(string title = "New Visual Query")
    {
        string chatId = "local-" + Guid.NewGuid().ToString("N")[..16];
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string cleanTitle = string.IsNullOrWhiteSpace(title) ? "New Visual Query" : title.Trim();
        lock (_gate)
        {
            ExecuteParams("""
                INSERT INTO sessions(
                    id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                    active_leaf_id, message_count, reply_count, branch_count, revision_count,
                    saved_att_count, missing_att_count, total_att_bytes, is_pinned, folder_name,
                    tags_json, user_notes, online_state, latest_snapshot_folder
                ) VALUES(@id, '', @title, @now, @now, 0, NULL, 0, 0, 1, 0, 0, 0, 0, 0, NULL, '[]', '', 'local_extended', NULL);
                """, ("@id", chatId), ("@title", cleanTitle), ("@now", nowMs));
        }
        return chatId;
    }

    public void SwitchActiveBranch(string chatId, string targetNodeId)
    {
        lock (_gate)
        {
            var map = FetchNodeMapLocked(chatId);
            if (!map.ContainsKey(targetNodeId)) return;
            string leaf = targetNodeId;
            var seen = new HashSet<string>(StringComparer.Ordinal) { leaf };
            while (map.TryGetValue(leaf, out var cur)
                   && cur.ChildrenIds.Count > 0
                   && map.ContainsKey(cur.ChildrenIds[^1])
                   && seen.Add(cur.ChildrenIds[^1]))
            {
                leaf = cur.ChildrenIds[^1];
            }
            var chain = LinearizeActiveBranch(map, leaf);
            int replies = chain.Count(n => !n.IsUser);
            ExecuteParams("UPDATE sessions SET active_leaf_id = @leaf, message_count = @mc, reply_count = @rc WHERE id = @cid;",
                ("@leaf", leaf), ("@mc", chain.Count), ("@rc", replies), ("@cid", chatId));
        }
    }

    // MARK: - Queries: Sessions, Messages, Revisions, Diffs, Time Travel

    public List<ChatSessionSummary> FetchAllSessions()
    {
        lock (_gate)
        {
            return QuerySessionsLocked($"""
                SELECT {SessionSelectColumns}
                FROM sessions
                ORDER BY is_pinned DESC, updated_at_ms DESC, title ASC;
                """);
        }
    }

    public ChatSessionSummary? FetchSession(string id)
    {
        lock (_gate)
        {
            return QuerySessionsLocked($"""
                SELECT {SessionSelectColumns}
                FROM sessions WHERE id = @id LIMIT 1;
                """, ("@id", id)).FirstOrDefault();
        }
    }

    public (List<MessageNode> Messages, Dictionary<string, MessageNode> AllNodes) FetchConversationThread(string chatId, ChatRevision? revision = null)
    {
        lock (_gate)
        {
            var map = FetchNodeMapLocked(chatId);
            var atts = FetchAttachmentsLocked(chatId);
            var attByNode = atts.GroupBy(a => a.MessageNodeId).ToDictionary(g => g.Key, g => g.ToList(), StringComparer.Ordinal);
            foreach (var (nid, node) in map)
            {
                if (attByNode.TryGetValue(nid, out var nodeAtts))
                    node.Attachments = nodeAtts;
            }
            if (revision is not null && revision.ActiveNodeIds.Count > 0)
            {
                var revMsgs = revision.ActiveNodeIds.Where(map.ContainsKey).Select(id => map[id]).ToList();
                if (revMsgs.Count > 0) return (revMsgs, map);
            }
            string? leaf = FetchSessionLeafLocked(chatId);
            var active = LinearizeActiveBranch(map, leaf);
            return (active, map);
        }
    }

    public List<ChatRevision> FetchRevisions(string chatId)
    {
        lock (_gate) { return FetchRevisionsLocked(chatId); }
    }

    public Dictionary<string, TurnDiffBadge> DiffBadges(string chatId, ChatRevision revision, Dictionary<string, MessageNode> allNodes)
    {
        var revs = FetchRevisions(chatId);
        int idx = revs.FindIndex(r => r.Id == revision.Id);
        var result = new Dictionary<string, TurnDiffBadge>(StringComparer.Ordinal);
        if (idx < 0) return result;

        foreach (var nodeId in revision.ActiveNodeIds)
        {
            if (allNodes.TryGetValue(nodeId, out var node)
                && !string.IsNullOrEmpty(node.ParentId)
                && allNodes.TryGetValue(node.ParentId, out var parent)
                && parent.ChildrenIds.Count > 1)
            {
                int pos = parent.ChildrenIds.IndexOf(nodeId);
                if (pos >= 0)
                    result[nodeId] = new TurnDiffBadge("branch", null, pos + 1, parent.ChildrenIds.Count, parent.ChildrenIds);
            }
        }

        if (idx + 1 < revs.Count)
        {
            var older = revs[idx + 1];
            var olderSet = older.ActiveNodeIds.ToHashSet(StringComparer.Ordinal);
            var editedMap = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var ev in revision.Events)
            {
                if (ev.Kind == ToDbChangeKind(RevisionChangeKind.MessageEdited)
                    && !string.IsNullOrEmpty(ev.NodeId)
                    && ev.PreviousText is not null)
                {
                    editedMap.TryAdd(ev.NodeId, ev.PreviousText);
                }
            }
            foreach (var nodeId in revision.ActiveNodeIds)
            {
                if (editedMap.TryGetValue(nodeId, out var prevText))
                    result[nodeId] = new TurnDiffBadge("edited", prevText);
                else if (!olderSet.Contains(nodeId))
                    result[nodeId] = new TurnDiffBadge("added");
            }
        }

        return result;
    }

    public List<(ChatSessionSummary Session, string? JumpToNodeId, ChatRevision? RevisionAtDay)> TimeTravelSessions(
        DateTimeOffset dayStartUtcOrLocal,
        TimeTravelMode mode)
    {
        long startMs = dayStartUtcOrLocal.ToUnixTimeMilliseconds();
        long endMs = dayStartUtcOrLocal.AddDays(1).ToUnixTimeMilliseconds();

        lock (_gate)
        {
            var allSessions = QuerySessionsLocked($"SELECT {SessionSelectColumns} FROM sessions;");

            if (mode == TimeTravelMode.OnThisDay)
            {
                var matchedNodeByChat = new Dictionary<string, string>(StringComparer.Ordinal);
                using (var cmd = _conn.CreateCommand())
                {
                    cmd.CommandText = """
                        SELECT chat_id, node_id FROM message_nodes
                        WHERE timestamp_ms >= @s AND timestamp_ms < @e
                        ORDER BY timestamp_ms ASC;
                        """;
                    cmd.Parameters.AddWithValue("@s", startMs);
                    cmd.Parameters.AddWithValue("@e", endMs);
                    using var r = cmd.ExecuteReader();
                    while (r.Read())
                    {
                        string cid = r.GetString(0);
                        string nid = r.GetString(1);
                        matchedNodeByChat.TryAdd(cid, nid);
                    }
                }

                var hits = new List<(ChatSessionSummary, string?, ChatRevision?)>();
                foreach (var s in allSessions)
                {
                    if (matchedNodeByChat.TryGetValue(s.Id, out var nid))
                        hits.Add((s, nid, null));
                    else if ((s.CreatedAtMs >= startMs && s.CreatedAtMs < endMs) || (s.UpdatedAtMs >= startMs && s.UpdatedAtMs < endMs))
                        hits.Add((s, null, null));
                }
                return hits.OrderByDescending(h => h.Item1.UpdatedAtMs).ToList();
            }
            else
            {
                var hits = new List<(ChatSessionSummary, string?, ChatRevision?)>();
                foreach (var s in allSessions)
                {
                    var revs = FetchRevisionsLocked(s.Id);
                    var asOf = revs.FirstOrDefault(r => r.CapturedAtMs < endMs);
                    if (asOf is not null)
                    {
                        s.Title = asOf.Title;
                        s.MessageCount = asOf.MessageCount;
                        s.SavedAttachmentCount = asOf.SavedAttachments;
                        s.MissingAttachmentCount = asOf.MissingAttachments;
                        s.LatestSnapshotFolder = asOf.SnapshotFolder ?? s.LatestSnapshotFolder;
                        hits.Add((s, asOf.ActiveNodeIds.LastOrDefault(), asOf));
                    }
                    else if (s.CreatedAtMs > 0 && s.CreatedAtMs < endMs)
                    {
                        hits.Add((s, null, null));
                    }
                }
                return hits.OrderByDescending(h => h.Item1.UpdatedAtMs).ToList();
            }
        }
    }

    public HashSet<DateOnly> ActiveDays()
    {
        var days = new HashSet<DateOnly>();
        lock (_gate)
        {
            foreach (var sql in new[]
            {
                "SELECT timestamp_ms FROM message_nodes WHERE timestamp_ms > 0;",
                "SELECT captured_at_ms FROM chat_revisions WHERE captured_at_ms > 0;"
            })
            {
                using var cmd = _conn.CreateCommand();
                cmd.CommandText = sql;
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    long ms = r.GetInt64(0);
                    if (ms > 0)
                    {
                        var dt = DateTimeOffset.FromUnixTimeMilliseconds(ms).ToLocalTime();
                        days.Add(DateOnly.FromDateTime(dt.DateTime));
                    }
                }
            }
        }
        return days;
    }

    public void UpsertZCodeProject(ZCodeProjectSummary proj, string groupsJson = "{}")
    {
        string rootsJson = JsonSerializer.Serialize(proj.RootPaths);
        lock (_gate)
        {
            ExecuteParams("""
                INSERT INTO zcode_projects(
                    project_id, name, position, is_pinned, primary_root_path,
                    roots_json, git_remote, groups_json, created_at_ms, updated_at_ms
                ) VALUES (@id, @name, @pos, @pin, @prim, @roots, @git, @grp, @cr, @up)
                ON CONFLICT(project_id) DO UPDATE SET
                    name = excluded.name,
                    position = excluded.position,
                    is_pinned = excluded.is_pinned,
                    primary_root_path = excluded.primary_root_path,
                    roots_json = excluded.roots_json,
                    git_remote = COALESCE(excluded.git_remote, zcode_projects.git_remote),
                    updated_at_ms = MAX(zcode_projects.updated_at_ms, excluded.updated_at_ms);
                """,
                ("@id", proj.ProjectId), ("@name", proj.Name), ("@pos", proj.Position),
                ("@pin", proj.IsPinned ? 1 : 0), ("@prim", proj.PrimaryRootPath),
                ("@roots", rootsJson), ("@git", (object?)proj.GitRemote ?? DBNull.Value),
                ("@grp", groupsJson), ("@cr", proj.CreatedAtMs), ("@up", proj.UpdatedAtMs));
        }
    }

    public List<ZCodeProjectSummary> FetchZCodeProjects()
    {
        lock (_gate)
        {
            var counts = new Dictionary<string, int>(StringComparer.Ordinal);
            using (var cCmd = _conn.CreateCommand())
            {
                cCmd.CommandText = "SELECT project_id, COUNT(*) FROM sessions WHERE source_kind = 'zcode' AND project_id IS NOT NULL AND project_id != '' GROUP BY project_id;";
                using var cr = cCmd.ExecuteReader();
                while (cr.Read())
                    counts[cr.GetString(0)] = cr.GetInt32(1);
            }

            var list = new List<ZCodeProjectSummary>();
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                SELECT project_id, name, position, is_pinned, primary_root_path, roots_json, git_remote, created_at_ms, updated_at_ms
                FROM zcode_projects
                ORDER BY is_pinned DESC, position ASC, name ASC;
                """;
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                string pid = r.GetString(0);
                var roots = TryDeserialize<List<string>>(r.GetString(5)) ?? new List<string>();
                list.Add(new ZCodeProjectSummary
                {
                    ProjectId = pid,
                    Name = r.GetString(1),
                    Position = r.GetInt32(2),
                    IsPinned = r.GetInt32(3) != 0,
                    PrimaryRootPath = r.GetString(4),
                    RootPaths = roots,
                    GitRemote = r.IsDBNull(6) ? null : r.GetString(6),
                    TaskCount = counts.GetValueOrDefault(pid, 0),
                    CreatedAtMs = r.GetInt64(7),
                    UpdatedAtMs = r.GetInt64(8)
                });
            }
            return list;
        }
    }

    public (string RelPath, string AbsPath, string Sha256, long Size) StoreManagedAttachmentData(
        byte[] bytes,
        string preferredName,
        string subfolder = "imported")
    {
        string sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
        string safeName = preferredName.Replace('/', '_').Replace('\\', '_').Replace("..", "_").Trim();
        if (safeName.Length == 0) safeName = "attachment.bin";
        string leaf = $"{sha[..12]}_{safeName}";
        string rel = $"{subfolder}/{leaf}";
        string abs = Path.Combine(BackupRootPath, "_vault_files", subfolder, leaf);
        Directory.CreateDirectory(Path.GetDirectoryName(abs)!);
        if (!File.Exists(abs))
            File.WriteAllBytes(abs, bytes);
        return (rel, abs, sha, bytes.LongLength);
    }

    public List<AttachmentRecord> FetchAttachments(string? chatId = null)
    {
        lock (_gate) { return FetchAttachmentsLocked(chatId); }
    }

    public AttachmentRecord? FindExistingVerifiedAttachment(string? zFileId, string name, long declaredSize)
    {
        lock (_gate)
        {
            var all = FetchAttachmentsLocked(null)
                .Where(a => a.IsAvailableOffline)
                .ToList();
            if (!string.IsNullOrEmpty(zFileId))
            {
                var byId = all.FirstOrDefault(a => a.ZFileId == zFileId);
                if (byId is not null) return byId;
            }
            return all.FirstOrDefault(a =>
                string.Equals(a.Name, name, StringComparison.OrdinalIgnoreCase)
                && (declaredSize <= 0 || a.ActualSize == declaredSize || a.DeclaredSize == declaredSize));
        }
    }

    public void UpdateAttachmentState(
        string attachmentId,
        string? absOverridePath,
        long actualSize,
        string? sha256,
        AttachmentOfflineState offlineState,
        string? extractedText)
    {
        lock (_gate)
        {
            ExecuteParams("""
                UPDATE attachments
                SET abs_override_path = @abs, actual_size = @sz, sha256 = @sha,
                    offline_state = @off, extracted_text = COALESCE(@ext, extracted_text)
                WHERE id = @id;
                """,
                ("@abs", (object?)absOverridePath ?? DBNull.Value),
                ("@sz", actualSize),
                ("@sha", (object?)sha256 ?? DBNull.Value),
                ("@off", ToDbOfflineState(offlineState)),
                ("@ext", (object?)extractedText ?? DBNull.Value),
                ("@id", attachmentId));
        }
    }

    // MARK: - Hybrid Keyword (FTS5 BM25) + On-Device Semantic Vector Search (RRF Fusion)

    public List<SearchResultItem> Search(string query, int limit = 40)
    {
        var q = (query ?? "").Trim();
        if (q.Length == 0) return new List<SearchResultItem>();

        lock (_gate)
        {
            var rrfByChat = new Dictionary<string, (double Score, string? NodeId, string Snippet, bool HasKw, bool HasSem, string KwKind, long DateMs)>(StringComparer.Ordinal);

            // 1. Exact / prefix FTS5 search across titles, messages, code & attachment text
            string? ftsQuery = MakeSafeFtsQuery(q);
            if (ftsQuery is not null)
            {
                try
                {
                    using var cmd = _conn.CreateCommand();
                    cmd.CommandText = """
                        SELECT chat_id, node_id, source_kind, snippet(messages_fts, 4, '', '', ' … ', 18), bm25(messages_fts)
                        FROM messages_fts
                        WHERE messages_fts MATCH @q
                        ORDER BY bm25(messages_fts)
                        LIMIT 60;
                        """;
                    cmd.Parameters.AddWithValue("@q", ftsQuery);
                    using var r = cmd.ExecuteReader();
                    int rank = 0;
                    while (r.Read())
                    {
                        rank++;
                        string cid = r.GetString(0);
                        string? nid = r.IsDBNull(1) ? null : r.GetString(1);
                        string kind = r.IsDBNull(2) ? "message" : r.GetString(2);
                        string snip = r.IsDBNull(3) ? "" : r.GetString(3).Replace('\n', ' ').Trim();
                        double rrf = 1.0 / (50.0 + rank);
                        if (rrfByChat.TryGetValue(cid, out var cur))
                            rrfByChat[cid] = (cur.Score + rrf, cur.NodeId ?? nid, cur.Snippet.Length > 0 ? cur.Snippet : snip, true, cur.HasSem, cur.KwKind, cur.DateMs);
                        else
                            rrfByChat[cid] = (rrf, nid, snip, true, false, kind, 0);
                    }
                }
                catch { }
            }

            // 2. On-device semantic & concept vector similarity search
            var queryVec = LocalSemanticEmbedder.Embed(q);
            if (queryVec is not null)
            {
                var semHits = new List<(string ChatId, string? NodeId, string Snippet, float Sim, long Ts)>();
                using (var cmd = _conn.CreateCommand())
                {
                    cmd.CommandText = "SELECT chat_id, node_id, snippet, timestamp_ms, vector FROM message_embeddings;";
                    using var r = cmd.ExecuteReader();
                    while (r.Read())
                    {
                        string cid = r.GetString(0);
                        string? nid = r.IsDBNull(1) ? null : r.GetString(1);
                        string snip = r.GetString(2);
                        long ts = r.GetInt64(3);
                        var blob = (byte[])r["vector"];
                        var docVec = LocalSemanticEmbedder.FromBytes(blob);
                        float sim = LocalSemanticEmbedder.CosineSimilarity(queryVec, docVec);
                        if (sim >= 0.16f)
                            semHits.Add((cid, nid, snip, sim, ts));
                    }
                }

                int rank = 0;
                foreach (var hit in semHits.OrderByDescending(h => h.Sim).Take(50))
                {
                    rank++;
                    double rrf = (1.0 / (50.0 + rank)) * (1.0 + hit.Sim);
                    if (rrfByChat.TryGetValue(hit.ChatId, out var cur))
                        rrfByChat[hit.ChatId] = (cur.Score + rrf, cur.NodeId ?? hit.NodeId, cur.Snippet.Length > 0 ? cur.Snippet : hit.Snippet, cur.HasKw, true, cur.KwKind, Math.Max(cur.DateMs, hit.Ts));
                    else
                        rrfByChat[hit.ChatId] = (rrf, hit.NodeId, hit.Snippet, false, true, "semantic", hit.Ts);
                }
            }

            return rrfByChat
                .OrderByDescending(kv => kv.Value.Score)
                .Take(limit)
                .Select(kv =>
                {
                    var v = kv.Value;
                    var src = (v.HasKw, v.HasSem) switch
                    {
                        (true, true) => SearchMatchSource.HybridBoth,
                        (true, false) when v.KwKind == "title" => SearchMatchSource.KeywordTitle,
                        (true, false) when v.KwKind == "attachment" => SearchMatchSource.AttachmentText,
                        (true, false) => SearchMatchSource.KeywordMessage,
                        _ => SearchMatchSource.SemanticMeaning
                    };
                    return new SearchResultItem(kv.Key, v.NodeId, v.Snippet, src, v.Score, v.DateMs);
                })
                .ToList();
        }
    }

    private static string? MakeSafeFtsQuery(string input)
    {
        var tokens = Regex.Matches(input, @"[A-Za-z0-9]{1,}")
            .Select(m => m.Value)
            .Take(8)
            .ToList();
        if (tokens.Count == 0) return null;
        return string.Join(" AND ", tokens.Select(t => $"\"{t}\"*"));
    }

    // MARK: - Chronological Snapshot Importer (`zai-recovery/2`, `/3`, `/4` & Tree)

    public int ImportExistingBackupsIfNeeded(Action<string>? progress = null)
    {
        if (!Directory.Exists(BackupRootPath)) return 0;
        var rx = new Regex(@"^\d{4}-\d{2}-\d{2} \d{4}$");
        string[] dirs;
        try { dirs = Directory.GetDirectories(BackupRootPath); }
        catch { return 0; }

        var snapshotDirs = dirs
            .Where(d => rx.IsMatch(Path.GetFileName(d)))
            .OrderBy(Path.GetFileName, StringComparer.Ordinal)
            .ToList();

        int importedChats = 0;
        foreach (var snapDir in snapshotDirs)
        {
            string folderName = Path.GetFileName(snapDir);
            if (IsSnapshotImported(folderName)) continue;
            progress?.Invoke($"Indexing backup snapshot {folderName}…");
            importedChats += ImportSingleSnapshotDirectory(snapDir, folderName);
            MarkSnapshotImported(folderName);
        }
        return importedChats;
    }

    public int ImportSingleSnapshotDirectory(string dir, string? snapshotFolderName)
    {
        if (!Directory.Exists(dir)) return 0;
        long capturedMs = ParseSnapshotDateMs(snapshotFolderName) ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        int count = 0;
        string[] files;
        try { files = Directory.GetFiles(dir, "*.json"); }
        catch { return 0; }

        foreach (var file in files)
        {
            var baseName = Path.GetFileNameWithoutExtension(file);
            if (baseName.Equals("manifest", StringComparison.OrdinalIgnoreCase)
                || baseName.StartsWith("_", StringComparison.Ordinal)
                || baseName.Equals("index", StringComparison.OrdinalIgnoreCase)
                || baseName.Equals("chat-urls", StringComparison.OrdinalIgnoreCase))
                continue;
            if (ImportChatJsonFile(file, dir, snapshotFolderName, capturedMs))
                count++;
        }
        return count;
    }

    private bool ImportChatJsonFile(string file, string dir, string? snapshotFolderName, long capturedAtMs)
    {
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(file));
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return false;
            string? id = Recovery.Str(root, "id");
            if (string.IsNullOrWhiteSpace(id)) return false;

            string title = Recovery.Str(root, "title") ?? "(untitled)";
            string accountEmail = Recovery.Str(root, "account_email") ?? "";
            long rawUpdated = SafeJson.Long(root, "updated_at") ?? 0;
            long updatedMs = (rawUpdated > 0 && rawUpdated < 1_000_000_000_000L) ? rawUpdated * 1000L : rawUpdated;
            long rawCreated = SafeJson.Long(root, "created_at") ?? 0;
            long createdMs = (rawCreated > 0 && rawCreated < 1_000_000_000_000L) ? rawCreated * 1000L : rawCreated;

            var nodes = new List<MessageNode>();
            string? activeLeafId = Recovery.Str(root, "active_leaf_id");

            // Case A: Full message-tree DAG (`chat.history.messages` or `tree_chat.history.messages`)
            JsonElement chatObj = default;
            bool hasTree = (root.TryGetProperty("chat", out chatObj) && chatObj.ValueKind == JsonValueKind.Object)
                        || (root.TryGetProperty("tree_chat", out chatObj) && chatObj.ValueKind == JsonValueKind.Object);
            if (hasTree
                && chatObj.TryGetProperty("history", out var hist) && hist.ValueKind == JsonValueKind.Object
                && hist.TryGetProperty("messages", out var msgsObj) && msgsObj.ValueKind == JsonValueKind.Object)
            {
                activeLeafId ??= Recovery.Str(hist, "currentId");
                foreach (var prop in msgsObj.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                    nodes.Add(ParseRawTreeMessageNode(id, title, prop.Name, prop.Value, dir));
                }
            }
            // Case B: Linear `messages` array (`zai-recovery/2`, `/3`, `/4`)
            else if (root.TryGetProperty("messages", out var msgArr) && msgArr.ValueKind == JsonValueKind.Array)
            {
                string? prevNodeId = null;
                int idx = 0;
                foreach (var m in msgArr.EnumerateArray())
                {
                    if (m.ValueKind != JsonValueKind.Object) continue;
                    string nid = Recovery.Str(m, "id") ?? $"{id}-seq-{idx}";
                    string role = (Recovery.Str(m, "role") ?? "USER").ToUpperInvariant();
                    string text = Recovery.Str(m, "text") ?? "";
                    string think = Recovery.Str(m, "thinking") ?? "";
                    string tools = Recovery.Str(m, "tools") ?? "";
                    string stamp = Recovery.Str(m, "stamp") ?? "";
                    long tsMs = SafeJson.Long(m, "timestamp_ms")
                             ?? ParseStampMs(stamp)
                             ?? (updatedMs > 0 ? updatedMs + idx : capturedAtMs);

                    var toolRecords = new List<ToolCallRecord>();
                    if (m.TryGetProperty("tool_calls", out var tcArr) && tcArr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var tc in tcArr.EnumerateArray())
                        {
                            string? fnName = Recovery.Str(tc, "name");
                            if (!string.IsNullOrEmpty(fnName))
                            {
                                string? argsStr = SafeJson.StringifyProperty(tc, "arguments");
                                string? resStr = SafeJson.StringifyProperty(tc, "results");
                                toolRecords.Add(new ToolCallRecord(fnName, argsStr, resStr));
                            }
                        }
                    }

                    var atts = new List<AttachmentRecord>();
                    if (m.TryGetProperty("attachments", out var attArr) && attArr.ValueKind == JsonValueKind.Array)
                    {
                        int aIdx = 0;
                        foreach (var a in attArr.EnumerateArray())
                        {
                            string name = Recovery.Str(a, "name") ?? $"attachment-{aIdx}";
                            string kind = Recovery.Str(a, "kind") ?? "file";
                            string? relPath = Recovery.Str(a, "path");
                            long size = SafeJson.Long(a, "size") ?? 0;
                            bool missing = a.TryGetProperty("missing", out var mv) && mv.ValueKind == JsonValueKind.True
                                        || string.IsNullOrEmpty(relPath);
                            string? zFileId = Recovery.Str(a, "file_id");
                            string? sourceUrl = Recovery.Str(a, "source_url");
                            string? mime = Recovery.Str(a, "mime_type");
                            string attId = $"{id}|{nid}|{zFileId ?? name}|{aIdx}";

                            long actualBytes = 0;
                            string? sha = Recovery.Str(a, "sha256");
                            string? extracted = null;
                            var offline = missing ? AttachmentOfflineState.MissingOrCorrupt : AttachmentOfflineState.NotDownloaded;

                            if (!string.IsNullOrEmpty(relPath))
                            {
                                var full = Path.GetFullPath(Path.Combine(dir, relPath.Replace('/', Path.DirectorySeparatorChar)));
                                var snapPrefix = Path.GetFullPath(dir) + Path.DirectorySeparatorChar;
                                if (full.StartsWith(snapPrefix, StringComparison.OrdinalIgnoreCase) && File.Exists(full))
                                {
                                    actualBytes = new FileInfo(full).Length;
                                    sha ??= Sha256File(full);
                                    offline = AttachmentOfflineState.VerifiedOnDisk;
                                    var cat = AttachmentRecord.Classify(name, kind, mime);
                                    extracted = AttachmentTextExtractor.ExtractText(full, cat);
                                }
                                else
                                {
                                    offline = AttachmentOfflineState.MissingOrCorrupt;
                                }
                            }

                            atts.Add(new AttachmentRecord
                            {
                                Id = attId,
                                ChatId = id,
                                ChatTitle = title,
                                MessageNodeId = nid,
                                Role = role,
                                TimestampMs = tsMs,
                                ZFileId = zFileId,
                                SourceUrl = sourceUrl,
                                Name = name,
                                Kind = kind,
                                MimeType = mime,
                                DeclaredSize = size,
                                ActualSize = actualBytes,
                                Sha256 = sha,
                                LocalRelativePath = relPath,
                                OnlineState = offline == AttachmentOfflineState.VerifiedOnDisk
                                    ? AttachmentOnlineState.Available
                                    : (missing ? AttachmentOnlineState.Expired : AttachmentOnlineState.Unknown),
                                OfflineState = offline,
                                ExtractedText = extracted
                            });
                            aIdx++;
                        }
                    }

                    var node = new MessageNode
                    {
                        ChatId = id,
                        NodeId = nid,
                        ParentId = prevNodeId,
                        ChildrenIds = new List<string>(),
                        Role = role,
                        TimestampMs = tsMs,
                        Text = text,
                        Thinking = think,
                        ToolsSummary = tools,
                        ToolCalls = toolRecords,
                        ModelOrProvider = Recovery.Str(m, "model") ?? (role == "USER" ? "You" : "Z.ai GLM"),
                        Origin = MessageOriginKind.ZaiSync,
                        ContentHash = Sha256Hex($"{role}|{text}|{think}|{tools}"),
                        Attachments = atts
                    };

                    if (nodes.Count > 0)
                        nodes[^1].ChildrenIds = new List<string> { nid };
                    nodes.Add(node);
                    prevNodeId = nid;
                    idx++;
                }
                activeLeafId = nodes.LastOrDefault()?.NodeId;
            }

            if (nodes.Count == 0) return false;
            UpsertSessionGraph(id, accountEmail, title, createdMs, updatedMs, capturedAtMs, activeLeafId, nodes, snapshotFolderName);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static MessageNode ParseRawTreeMessageNode(string chatId, string chatTitle, string nodeId, JsonElement m, string? snapshotDir)
    {
        string role = (Recovery.Str(m, "role") ?? "user").ToUpperInvariant();
        string? parentId = Recovery.Str(m, "parentId");
        var children = new List<string>();
        if (m.TryGetProperty("childrenIds", out var chArr) && chArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var c in chArr.EnumerateArray())
                if (c.ValueKind == JsonValueKind.String && c.GetString() is { Length: > 0 } cid)
                    children.Add(cid);
        }
        long rawTs = SafeJson.Long(m, "timestamp") ?? 0;
        long tsMs = (rawTs > 0 && rawTs < 1_000_000_000_000L) ? rawTs * 1000L : rawTs;

        var parts = Recovery.ReadMessage(m);
        var toolRecords = new List<ToolCallRecord>();
        if (parts.ToolDetail is JsonArray tdArr)
        {
            foreach (var item in tdArr)
            {
                if (item is JsonObject obj && obj["name"]?.GetValue<string>() is { Length: > 0 } fnName)
                {
                    string? argStr = obj["arguments"]?.ToJsonString();
                    string? resStr = obj["results"]?.ToJsonString();
                    toolRecords.Add(new ToolCallRecord(fnName, argStr, resStr));
                }
            }
        }

        var atts = parts.Attachments.Select((a, idx) =>
        {
            string safeName = a.Name ?? $"attachment-{idx + 1}";
            string attId = $"{chatId}|{nodeId}|{safeName}|{idx}";
            return new AttachmentRecord
            {
                Id = attId,
                ChatId = chatId,
                ChatTitle = chatTitle,
                MessageNodeId = nodeId,
                Role = role,
                TimestampMs = tsMs,
                SourceUrl = a.Url,
                Name = safeName,
                Kind = a.Kind,
                DeclaredSize = a.Size,
                OnlineState = a.Url is not null ? AttachmentOnlineState.Available : AttachmentOnlineState.Unknown,
                OfflineState = AttachmentOfflineState.NotDownloaded
            };
        }).ToList();

        string model = Recovery.Str(m, "model") ?? (role == "USER" ? "You" : "Z.ai GLM");
        return new MessageNode
        {
            ChatId = chatId,
            NodeId = nodeId,
            ParentId = parentId,
            ChildrenIds = children,
            Role = role,
            TimestampMs = tsMs,
            Text = parts.Text,
            Thinking = parts.Think,
            ToolsSummary = parts.Tools,
            ToolCalls = toolRecords,
            ModelOrProvider = model,
            Origin = MessageOriginKind.ZaiSync,
            ContentHash = Sha256Hex($"{role}|{parts.Text}|{parts.Think}|{parts.Tools}"),
            Attachments = atts
        };
    }

    // MARK: - Private SQLite Implementation Helpers

    private void RebuildSearchIndexForChatLocked(string chatId, string title, List<MessageNode> nodes, List<AttachmentRecord> attachments)
    {
        ExecuteParams("DELETE FROM messages_fts WHERE chat_id = @cid;", ("@cid", chatId));
        ExecuteParams("DELETE FROM message_embeddings WHERE chat_id = @cid;", ("@cid", chatId));

        ExecuteParams("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(@cid, '', 'title', @t, @t);",
            ("@cid", chatId), ("@t", title));

        if (LocalSemanticEmbedder.Embed(title) is { } titleVec)
        {
            ExecuteParams("""
                INSERT OR REPLACE INTO message_embeddings(chunk_id, chat_id, node_id, timestamp_ms, snippet, dim, vector)
                VALUES(@id, @cid, NULL, 0, @snip, @dim, @vec);
                """,
                ("@id", $"{chatId}|title"), ("@cid", chatId), ("@snip", title),
                ("@dim", titleVec.Length), ("@vec", LocalSemanticEmbedder.ToBytes(titleVec)));
        }

        foreach (var node in nodes)
        {
            var body = string.Join("\n", new[] { node.Text, node.ToolsSummary }.Where(s => !string.IsNullOrWhiteSpace(s)));
            if (body.Length == 0) continue;

            ExecuteParams("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(@cid, @nid, 'message', @t, @b);",
                ("@cid", chatId), ("@nid", node.NodeId), ("@t", title), ("@b", body));

            var embSource = $"{title}. {node.Text}";
            if (LocalSemanticEmbedder.Embed(embSource) is { } vec)
            {
                string snip = node.Text.Replace('\n', ' ').Trim();
                if (snip.Length > 200) snip = snip[..200];
                ExecuteParams("""
                    INSERT OR REPLACE INTO message_embeddings(chunk_id, chat_id, node_id, timestamp_ms, snippet, dim, vector)
                    VALUES(@id, @cid, @nid, @ts, @snip, @dim, @vec);
                    """,
                    ("@id", $"{chatId}|{node.NodeId}"), ("@cid", chatId), ("@nid", node.NodeId),
                    ("@ts", node.TimestampMs), ("@snip", snip), ("@dim", vec.Length),
                    ("@vec", LocalSemanticEmbedder.ToBytes(vec)));
            }
        }

        foreach (var att in attachments)
        {
            var searchable = string.Join("\n", new[] { att.Name, att.ExtractedText ?? "" }.Where(s => !string.IsNullOrWhiteSpace(s)));
            if (searchable.Length == 0) continue;
            ExecuteParams("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(@cid, @nid, 'attachment', @t, @b);",
                ("@cid", chatId), ("@nid", att.MessageNodeId), ("@t", att.Name), ("@b", searchable));
        }
    }

    private void SaveNodeLocked(MessageNode node, int seqOrder)
    {
        string childrenJson = JsonSerializer.Serialize(node.ChildrenIds);
        string toolsJson = JsonSerializer.Serialize(node.ToolCalls);
        string? provJson = node.Provenance is not null ? JsonSerializer.Serialize(node.Provenance) : null;

        ExecuteParams("""
            INSERT INTO message_nodes(
                chat_id, node_id, parent_id, children_json, seq_order, role, timestamp_ms,
                text, thinking, tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
            ) VALUES (@cid, @nid, @pid, @ch, @seq, @role, @ts, @txt, @thk, @tls, @tcj, @mod, @org, @hash, @prov)
            ON CONFLICT(chat_id, node_id) DO UPDATE SET
                parent_id = COALESCE(excluded.parent_id, message_nodes.parent_id),
                children_json = excluded.children_json,
                seq_order = excluded.seq_order,
                role = excluded.role,
                timestamp_ms = CASE WHEN excluded.timestamp_ms > 0 THEN excluded.timestamp_ms ELSE message_nodes.timestamp_ms END,
                text = CASE WHEN excluded.text != '' THEN excluded.text ELSE message_nodes.text END,
                thinking = CASE WHEN excluded.thinking != '' THEN excluded.thinking ELSE message_nodes.thinking END,
                tools_summary = CASE WHEN excluded.tools_summary != '' THEN excluded.tools_summary ELSE message_nodes.tools_summary END,
                tool_calls_json = excluded.tool_calls_json,
                model_or_provider = excluded.model_or_provider,
                origin = excluded.origin,
                content_hash = excluded.content_hash,
                provenance_json = COALESCE(excluded.provenance_json, message_nodes.provenance_json);
            """,
            ("@cid", node.ChatId), ("@nid", node.NodeId), ("@pid", (object?)node.ParentId ?? DBNull.Value),
            ("@ch", childrenJson), ("@seq", seqOrder), ("@role", node.Role), ("@ts", node.TimestampMs),
            ("@txt", node.Text), ("@thk", node.Thinking), ("@tls", node.ToolsSummary),
            ("@tcj", toolsJson), ("@mod", node.ModelOrProvider), ("@org", ToDbOrigin(node.Origin)),
            ("@hash", node.ContentHash), ("@prov", (object?)provJson ?? DBNull.Value));
    }

    private void UpdateChildrenJsonLocked(string chatId, string nodeId, List<string> children)
    {
        ExecuteParams("UPDATE message_nodes SET children_json = @ch WHERE chat_id = @cid AND node_id = @nid;",
            ("@ch", JsonSerializer.Serialize(children)), ("@cid", chatId), ("@nid", nodeId));
    }

    private void SaveAttachmentLocked(AttachmentRecord a)
    {
        ExecuteParams("""
            INSERT INTO attachments(
                id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path, abs_override_path,
                online_state, offline_state, extracted_text, last_error
            ) VALUES (@id, @cid, @ct, @nid, @role, @ts, @zf, @su, @nm, @kd, @mm, @ds, @as, @sha, @rel, @abs, @on, @off, @ext, @err)
            ON CONFLICT(id) DO UPDATE SET
                chat_title = excluded.chat_title,
                z_file_id = COALESCE(excluded.z_file_id, attachments.z_file_id),
                source_url = COALESCE(excluded.source_url, attachments.source_url),
                declared_size = CASE WHEN excluded.declared_size > 0 THEN excluded.declared_size ELSE attachments.declared_size END,
                actual_size = CASE WHEN excluded.actual_size > 0 THEN excluded.actual_size ELSE attachments.actual_size END,
                sha256 = COALESCE(excluded.sha256, attachments.sha256),
                local_rel_path = COALESCE(excluded.local_rel_path, attachments.local_rel_path),
                abs_override_path = COALESCE(excluded.abs_override_path, attachments.abs_override_path),
                online_state = excluded.online_state,
                offline_state = CASE
                    WHEN attachments.offline_state IN ('verified', 'healed', 'user_linked') AND excluded.offline_state = 'not_downloaded'
                    THEN attachments.offline_state
                    ELSE excluded.offline_state
                END,
                extracted_text = COALESCE(excluded.extracted_text, attachments.extracted_text),
                last_error = excluded.last_error;
            """,
            ("@id", a.Id), ("@cid", a.ChatId), ("@ct", a.ChatTitle), ("@nid", a.MessageNodeId),
            ("@role", a.Role), ("@ts", a.TimestampMs), ("@zf", (object?)a.ZFileId ?? DBNull.Value),
            ("@su", (object?)a.SourceUrl ?? DBNull.Value), ("@nm", a.Name), ("@kd", a.Kind),
            ("@mm", (object?)a.MimeType ?? DBNull.Value), ("@ds", a.DeclaredSize), ("@as", a.ActualSize),
            ("@sha", (object?)a.Sha256 ?? DBNull.Value), ("@rel", (object?)a.LocalRelativePath ?? DBNull.Value),
            ("@abs", (object?)a.AbsoluteOverridePath ?? DBNull.Value),
            ("@on", ToDbAttachmentOnline(a.OnlineState)), ("@off", ToDbOfflineState(a.OfflineState)),
            ("@ext", (object?)a.ExtractedText ?? DBNull.Value), ("@err", (object?)a.LastError ?? DBNull.Value));
    }

    private Dictionary<string, MessageNode> FetchNodeMapLocked(string chatId)
    {
        var map = new Dictionary<string, MessageNode>(StringComparer.Ordinal);
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = """
            SELECT node_id, parent_id, children_json, role, timestamp_ms, text, thinking,
                   tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
            FROM message_nodes WHERE chat_id = @cid ORDER BY seq_order ASC;
            """;
        cmd.Parameters.AddWithValue("@cid", chatId);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            string nid = r.GetString(0);
            string? pid = r.IsDBNull(1) ? null : r.GetString(1);
            var ch = TryDeserialize<List<string>>(r.GetString(2)) ?? new List<string>();
            string role = r.GetString(3);
            long ts = r.GetInt64(4);
            string text = r.GetString(5);
            string think = r.GetString(6);
            string tools = r.GetString(7);
            var tcalls = TryDeserialize<List<ToolCallRecord>>(r.GetString(8)) ?? new List<ToolCallRecord>();
            string mod = r.GetString(9);
            var orig = FromDbOrigin(r.GetString(10));
            string hash = r.GetString(11);
            var prov = r.IsDBNull(12) ? null : TryDeserialize<ResponseProvenance>(r.GetString(12));

            map[nid] = new MessageNode
            {
                ChatId = chatId,
                NodeId = nid,
                ParentId = pid,
                ChildrenIds = ch,
                Role = role,
                TimestampMs = ts,
                Text = text,
                Thinking = think,
                ToolsSummary = tools,
                ToolCalls = tcalls,
                ModelOrProvider = mod,
                Origin = orig,
                ContentHash = hash,
                Provenance = prov
            };
        }
        return map;
    }

    private string? FetchSessionLeafLocked(string chatId)
    {
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = "SELECT active_leaf_id FROM sessions WHERE id = @cid LIMIT 1;";
        cmd.Parameters.AddWithValue("@cid", chatId);
        var val = cmd.ExecuteScalar();
        return val is string s && s.Length > 0 ? s : null;
    }

    private List<ChatRevision> FetchRevisionsLocked(string chatId)
    {
        var list = new List<ChatRevision>();
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, chat_id, captured_at_ms, snapshot_folder, title, active_leaf_id,
                   active_nodes_json, message_count, saved_atts, missing_atts, tree_hash, summary_line, events_json
            FROM chat_revisions WHERE chat_id = @cid ORDER BY captured_at_ms DESC, id DESC;
            """;
        cmd.Parameters.AddWithValue("@cid", chatId);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            list.Add(new ChatRevision(
                r.GetInt64(0),
                r.GetString(1),
                r.GetInt64(2),
                r.IsDBNull(3) ? null : r.GetString(3),
                r.GetString(4),
                r.IsDBNull(5) ? null : r.GetString(5),
                TryDeserialize<List<string>>(r.GetString(6)) ?? new List<string>(),
                r.GetInt32(7),
                r.GetInt32(8),
                r.GetInt32(9),
                r.GetString(10),
                r.GetString(11),
                TryDeserialize<List<RevisionChangeEvent>>(r.GetString(12)) ?? new List<RevisionChangeEvent>()
            ));
        }
        return list;
    }

    private List<AttachmentRecord> FetchAttachmentsLocked(string? chatId)
    {
        var list = new List<AttachmentRecord>();
        using var cmd = _conn.CreateCommand();
        if (!string.IsNullOrEmpty(chatId))
        {
            cmd.CommandText = """
                SELECT id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                       name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path, abs_override_path,
                       online_state, offline_state, extracted_text, last_error
                FROM attachments WHERE chat_id = @cid ORDER BY timestamp_ms ASC, name ASC;
                """;
            cmd.Parameters.AddWithValue("@cid", chatId);
        }
        else
        {
            cmd.CommandText = """
                SELECT id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                       name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path, abs_override_path,
                       online_state, offline_state, extracted_text, last_error
                FROM attachments ORDER BY timestamp_ms DESC, name ASC;
                """;
        }
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            list.Add(new AttachmentRecord
            {
                Id = r.GetString(0),
                ChatId = r.GetString(1),
                ChatTitle = r.GetString(2),
                MessageNodeId = r.GetString(3),
                Role = r.GetString(4),
                TimestampMs = r.GetInt64(5),
                ZFileId = r.IsDBNull(6) ? null : r.GetString(6),
                SourceUrl = r.IsDBNull(7) ? null : r.GetString(7),
                Name = r.GetString(8),
                Kind = r.GetString(9),
                MimeType = r.IsDBNull(10) ? null : r.GetString(10),
                DeclaredSize = r.GetInt64(11),
                ActualSize = r.GetInt64(12),
                Sha256 = r.IsDBNull(13) ? null : r.GetString(13),
                LocalRelativePath = r.IsDBNull(14) ? null : r.GetString(14),
                AbsoluteOverridePath = r.IsDBNull(15) ? null : r.GetString(15),
                OnlineState = FromDbAttachmentOnline(r.GetString(16)),
                OfflineState = FromDbOfflineState(r.GetString(17)),
                ExtractedText = r.IsDBNull(18) ? null : r.GetString(18),
                LastError = r.IsDBNull(19) ? null : r.GetString(19)
            });
        }
        return list;
    }

    private List<ChatSessionSummary> QuerySessionsLocked(string sql, params (string Name, object Value)[] binds)
    {
        var list = new List<ChatSessionSummary>();
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        foreach (var (name, val) in binds)
            cmd.Parameters.AddWithValue(name, val);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            list.Add(new ChatSessionSummary
            {
                Id = r.GetString(0),
                AccountEmail = r.GetString(1),
                Title = r.GetString(2),
                CreatedAtMs = r.GetInt64(3),
                UpdatedAtMs = r.GetInt64(4),
                LastSyncedAtMs = r.GetInt64(5),
                ActiveLeafId = r.IsDBNull(6) ? null : r.GetString(6),
                MessageCount = r.GetInt32(7),
                ReplyCount = r.GetInt32(8),
                BranchCount = r.GetInt32(9),
                RevisionCount = r.GetInt32(10),
                SavedAttachmentCount = r.GetInt32(11),
                MissingAttachmentCount = r.GetInt32(12),
                TotalAttachmentBytes = r.GetInt64(13),
                IsPinned = r.GetInt32(14) != 0,
                FolderName = r.IsDBNull(15) ? null : r.GetString(15),
                Tags = TryDeserialize<List<string>>(r.GetString(16)) ?? new List<string>(),
                UserNotes = r.GetString(17),
                OnlineState = FromDbOnlineState(r.GetString(18)),
                LatestSnapshotFolder = r.IsDBNull(19) ? null : r.GetString(19),
                SourceKind = FromDbSourceKind(r.IsDBNull(20) ? "zai" : r.GetString(20)),
                ProjectId = r.IsDBNull(21) ? null : r.GetString(21),
                WorkspacePath = r.IsDBNull(22) ? null : r.GetString(22),
                Metadata = r.IsDBNull(23) ? new SessionExtraMetadata() : (TryDeserialize<SessionExtraMetadata>(r.GetString(23)) ?? new SessionExtraMetadata())
            });
        }
        return list;
    }

    private bool IsSnapshotImported(string folderName)
    {
        lock (_gate)
        {
            return ScalarLongLocked("SELECT COUNT(*) FROM imported_snapshots WHERE folder_name = @f;", ("@f", folderName)) > 0;
        }
    }

    private void MarkSnapshotImported(string folderName)
    {
        lock (_gate)
        {
            ExecuteParams("INSERT OR REPLACE INTO imported_snapshots(folder_name, imported_at_ms) VALUES(@f, @t);",
                ("@f", folderName), ("@t", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        }
    }

    private static long? ParseSnapshotDateMs(string? folderName)
    {
        if (string.IsNullOrWhiteSpace(folderName)) return null;
        if (DateTimeOffset.TryParseExact(folderName, "yyyy-MM-dd HHmm",
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.AssumeLocal, out var dt))
            return dt.ToUnixTimeMilliseconds();
        return null;
    }

    private static long? ParseStampMs(string stamp)
    {
        if (string.IsNullOrWhiteSpace(stamp)) return null;
        var clean = stamp.Replace(" PT", "").Trim();
        if (DateTimeOffset.TryParseExact(clean, "yyyy-MM-dd HH:mm",
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.AssumeLocal, out var dt))
            return dt.ToUnixTimeMilliseconds();
        return null;
    }

    private void ExecuteNonQuery(string sql)
    {
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteNonQuery();
    }

    private void ExecuteParams(string sql, params (string Name, object Value)[] binds)
    {
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        foreach (var (name, val) in binds)
            cmd.Parameters.AddWithValue(name, val);
        cmd.ExecuteNonQuery();
    }

    private long ScalarLongLocked(string sql, params (string Name, object Value)[] binds)
    {
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        foreach (var (name, val) in binds)
            cmd.Parameters.AddWithValue(name, val);
        var res = cmd.ExecuteScalar();
        return res is long l ? l : Convert.ToInt64(res ?? 0);
    }

    private static T? TryDeserialize<T>(string json) where T : class
    {
        try { return JsonSerializer.Deserialize<T>(json); }
        catch { return null; }
    }

    private static string ToDbOnlineState(SessionOnlineState s) => s switch
    {
        SessionOnlineState.UpdatedOnline => "updated_online",
        SessionOnlineState.OfflineOnly => "offline_only",
        SessionOnlineState.LocalExtended => "local_extended",
        _ => "synced"
    };

    private static SessionOnlineState FromDbOnlineState(string s) => s switch
    {
        "updated_online" => SessionOnlineState.UpdatedOnline,
        "offline_only" => SessionOnlineState.OfflineOnly,
        "local_extended" => SessionOnlineState.LocalExtended,
        _ => SessionOnlineState.Synced
    };

    private static string ToDbSourceKind(SessionSourceKind k) => k switch
    {
        SessionSourceKind.Gemini => "gemini",
        SessionSourceKind.ZCode => "zcode",
        SessionSourceKind.Local => "local",
        _ => "zai"
    };

    private static SessionSourceKind FromDbSourceKind(string s) => s switch
    {
        "gemini" => SessionSourceKind.Gemini,
        "zcode" => SessionSourceKind.ZCode,
        "local" => SessionSourceKind.Local,
        _ => SessionSourceKind.Zai
    };

    private static string ToDbOrigin(MessageOriginKind o) => o switch
    {
        MessageOriginKind.GeminiSync => "gemini_sync",
        MessageOriginKind.ZCodeImport => "zcode_import",
        MessageOriginKind.LocalFollowUp => "local_followup",
        MessageOriginKind.VoiceTurn => "voice_turn",
        MessageOriginKind.PhoneCall => "phone_call",
        MessageOriginKind.PeerReview => "peer_review",
        MessageOriginKind.CherryPickSynthesis => "cherry_pick",
        _ => "zai_sync"
    };

    private static MessageOriginKind FromDbOrigin(string s) => s switch
    {
        "gemini_sync" => MessageOriginKind.GeminiSync,
        "zcode_import" => MessageOriginKind.ZCodeImport,
        "local_followup" => MessageOriginKind.LocalFollowUp,
        "voice_turn" => MessageOriginKind.VoiceTurn,
        "phone_call" => MessageOriginKind.PhoneCall,
        "peer_review" => MessageOriginKind.PeerReview,
        "cherry_pick" => MessageOriginKind.CherryPickSynthesis,
        _ => MessageOriginKind.ZaiSync
    };

    private static string ToDbChangeKind(RevisionChangeKind k) => k switch
    {
        RevisionChangeKind.InitialImport => "initial_import",
        RevisionChangeKind.MessagesAdded => "messages_added",
        RevisionChangeKind.MessageEdited => "message_edited",
        RevisionChangeKind.ReplyRegenerated => "reply_regenerated",
        RevisionChangeKind.TitleRenamed => "title_renamed",
        RevisionChangeKind.AttachmentSaved => "attachment_saved",
        RevisionChangeKind.AttachmentHealed => "attachment_healed",
        RevisionChangeKind.AttachmentExpired => "attachment_expired",
        RevisionChangeKind.DeletedOnWebsite => "deleted_online",
        RevisionChangeKind.LocalFollowUpAdded => "local_followup",
        RevisionChangeKind.PeerReviewAdded => "peer_review",
        RevisionChangeKind.VoiceConversationAdded => "voice_turn",
        RevisionChangeKind.GeminiSynced => "gemini_synced",
        RevisionChangeKind.ZCodeImported => "zcode_imported",
        _ => "messages_added"
    };

    private static string ToDbAttachmentOnline(AttachmentOnlineState s) => s switch
    {
        AttachmentOnlineState.Available => "available",
        AttachmentOnlineState.Expired => "expired",
        AttachmentOnlineState.LocalOnly => "local_only",
        _ => "unknown"
    };

    private static AttachmentOnlineState FromDbAttachmentOnline(string s) => s switch
    {
        "available" => AttachmentOnlineState.Available,
        "expired" => AttachmentOnlineState.Expired,
        "local_only" => AttachmentOnlineState.LocalOnly,
        _ => AttachmentOnlineState.Unknown
    };

    private static string ToDbOfflineState(AttachmentOfflineState s) => s switch
    {
        AttachmentOfflineState.VerifiedOnDisk => "verified",
        AttachmentOfflineState.MissingOrCorrupt => "missing",
        AttachmentOfflineState.HealedFromSnapshot => "healed",
        AttachmentOfflineState.UserLinked => "user_linked",
        _ => "not_downloaded"
    };

    private static AttachmentOfflineState FromDbOfflineState(string s) => s switch
    {
        "verified" => AttachmentOfflineState.VerifiedOnDisk,
        "missing" => AttachmentOfflineState.MissingOrCorrupt,
        "healed" => AttachmentOfflineState.HealedFromSnapshot,
        "user_linked" => AttachmentOfflineState.UserLinked,
        _ => AttachmentOfflineState.NotDownloaded
    };
}
