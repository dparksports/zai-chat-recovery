// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Cross-platform .NET 10 Plain-Language Conversation Compactor, SkiaSharp
// Multimodal Photo & PDF Preparer, Cherry-Pick Context Assembler, Provenance
// Analyzer ([S#]/[F#]/[R1]), Encrypted Secret Store, and Multi-Provider AI +
// Cross-Provider Peer Review ("Second Opinion") Engine.

using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using SkiaSharp;

namespace ZaiChatRecovery.Desktop;

// MARK: - Plain-Language Conversation Compression Models & Engine

internal enum CompactLevel
{
    KeyTakeaways,
    SmartBalance,
    CleanFullCopy
}

internal sealed class CompactOptions
{
    public CompactLevel Level { get; set; } = CompactLevel.SmartBalance;
    public bool KeepAllUserQuestions { get; set; } = true;
    public bool CollapseOlderDrafts { get; set; } = true;
    public bool IncludeAttachmentNotes { get; set; } = true;
    public bool IncludeUnansweredQuestions { get; set; } = true;
}

internal sealed record CompactResult(
    string Markdown,
    int OriginalCharacters,
    int CompactedCharacters,
    int OriginalPagesEstimate,
    int CompactedPagesEstimate,
    int EstimatedTokens,
    int CollapsedDraftCount,
    int OmittedReplyCount
)
{
    public int PercentSaved =>
        OriginalCharacters > 0 && CompactedCharacters < OriginalCharacters
            ? Math.Max(1, (int)Math.Round((1.0 - (double)CompactedCharacters / OriginalCharacters) * 100.0))
            : 0;
}

internal static class ConversationCompactor
{
    public sealed record SourceChat(string Id, string Title, string UpdatedText, List<MessageNode> Messages);
    public sealed record MarkdownSegment(bool IsCode, string Language, string Text);

    private sealed record CodeBlock(string Lang, string Code, HashSet<string> SignatureTokens);

    public static List<MarkdownSegment> SplitMarkdownSegments(string text)
    {
        var result = new List<MarkdownSegment>();
        if (string.IsNullOrEmpty(text)) return result;

        var lines = text.Split('\n');
        var buf = new List<string>();
        bool inCode = false;
        string codeLang = "";

        foreach (var line in lines)
        {
            var trimmed = line.TrimStart();
            if (trimmed.StartsWith("```", StringComparison.Ordinal))
            {
                if (!inCode)
                {
                    if (buf.Count > 0)
                    {
                        var prose = string.Join("\n", buf).Trim();
                        if (prose.Length > 0) result.Add(new MarkdownSegment(false, "", prose));
                        buf.Clear();
                    }
                    inCode = true;
                    codeLang = trimmed[3..].Trim();
                }
                else
                {
                    var code = string.Join("\n", buf).TrimEnd();
                    if (code.Length > 0) result.Add(new MarkdownSegment(true, codeLang, code));
                    buf.Clear();
                    inCode = false;
                    codeLang = "";
                }
            }
            else
            {
                buf.Add(line);
            }
        }

        if (buf.Count > 0)
        {
            var tail = string.Join("\n", buf).Trim();
            if (tail.Length > 0)
                result.Add(new MarkdownSegment(inCode, inCode ? codeLang : "", tail));
        }

        return result;
    }

    public static CompactResult Compact(List<SourceChat> sources, CompactOptions options)
    {
        int origChars = sources.Sum(s => s.Messages.Sum(m => m.Text.Length + m.Thinking.Length + m.ToolsSummary.Length));
        var sb = new StringBuilder();
        int totalCollapsed = 0;
        int totalOmitted = 0;

        sb.AppendLine("# Compacted Conversation Context");
        sb.AppendLine();

        foreach (var chat in sources)
        {
            sb.AppendLine($"## {chat.Title}" + (string.IsNullOrEmpty(chat.UpdatedText) ? "" : $" ({chat.UpdatedText})"));
            sb.AppendLine();

            // 1. Collect all code blocks and optionally identify superseded earlier drafts
            var allCodeBlocks = new List<CodeBlock>();
            foreach (var m in chat.Messages.Where(m => !m.IsUser))
            {
                foreach (var seg in SplitMarkdownSegments(m.Text).Where(s => s.IsCode))
                    allCodeBlocks.Add(new CodeBlock(seg.Language, seg.Text, ExtractSignatureTokens(seg.Text)));
            }

            var supersededCodeSet = new HashSet<string>(StringComparer.Ordinal);
            if (options.CollapseOlderDrafts && allCodeBlocks.Count > 1)
            {
                var (kept, collapsed) = CollapseRevisedFences(allCodeBlocks);
                totalCollapsed += collapsed;
                var keptSet = kept.Select(k => k.Code).ToHashSet(StringComparer.Ordinal);
                foreach (var cb in allCodeBlocks)
                    if (!keptSet.Contains(cb.Code))
                        supersededCodeSet.Add(cb.Code);
            }

            // 2. Render turns according to chosen level
            var assistantIndices = chat.Messages
                .Select((m, idx) => (m, idx))
                .Where(x => !x.m.IsUser)
                .Select(x => x.idx)
                .ToList();
            int lastAssistantIdx = assistantIndices.LastOrDefault(-1);
            var recentAssistantSet = assistantIndices.TakeLast(options.Level == CompactLevel.KeyTakeaways ? 1 : 3).ToHashSet();

            for (int i = 0; i < chat.Messages.Count; i++)
            {
                var m = chat.Messages[i];
                if (m.IsUser)
                {
                    if (!options.KeepAllUserQuestions && i < chat.Messages.Count - 4 && i > 0)
                        continue;
                    var cleanQ = m.Text.Trim();
                    if (cleanQ.Length > 0)
                    {
                        sb.AppendLine($"**You:** {TrimDisclosed(cleanQ, options.Level == CompactLevel.KeyTakeaways ? 900 : 2500)}");
                        sb.AppendLine();
                    }
                }
                else
                {
                    string body = supersededCodeSet.Count > 0
                        ? ReplaceSupersededFences(m.Text, supersededCodeSet)
                        : m.Text.Trim();

                    if (options.Level == CompactLevel.KeyTakeaways && !recentAssistantSet.Contains(i))
                    {
                        // Keep only latest code blocks if any survived in this earlier turn
                        var keptCodes = SplitMarkdownSegments(body).Where(s => s.IsCode).ToList();
                        if (keptCodes.Count == 0)
                        {
                            totalOmitted++;
                            continue;
                        }
                        sb.AppendLine($"**{m.ModelOrProvider} *(earlier code kept)*:**");
                        foreach (var kc in keptCodes)
                            sb.AppendLine($"```{kc.Language}\n{kc.Text}\n```");
                        sb.AppendLine();
                        continue;
                    }

                    if (options.Level == CompactLevel.SmartBalance && !recentAssistantSet.Contains(i) && body.Length > 750)
                        body = TrimDisclosed(body, 700);

                    if (body.Length > 0)
                    {
                        sb.AppendLine($"**{m.ModelOrProvider}:**\n{body}");
                        sb.AppendLine();
                    }
                }
            }

            // 3. Attachment references & extracted excerpts
            if (options.IncludeAttachmentNotes)
            {
                var chatAtts = chat.Messages.SelectMany(m => m.Attachments).ToList();
                if (chatAtts.Count > 0)
                {
                    sb.AppendLine("### Attached Files & Excerpts");
                    foreach (var a in chatAtts)
                    {
                        string state = a.IsAvailableOffline ? "saved on this computer" : "missing offline";
                        sb.AppendLine($"- **`{a.Name}`** ({a.Category}, {state})");
                        if (!string.IsNullOrWhiteSpace(a.ExtractedText))
                        {
                            string ex = a.ExtractedText.Trim().Replace('\n', ' ');
                            if (ex.Length > 340) ex = ex[..340] + "…";
                            sb.AppendLine($"  > Excerpt: {ex}");
                        }
                    }
                    sb.AppendLine();
                }
            }

            // 4. Trailing unanswered questions
            if (options.IncludeUnansweredQuestions)
            {
                var openQs = new List<string>();
                for (int i = chat.Messages.Count - 1; i >= 0; i--)
                {
                    if (!chat.Messages[i].IsUser) break;
                    var q = chat.Messages[i].Text.Trim().Replace('\n', ' ');
                    if (q.Length > 0) openQs.Insert(0, q);
                }
                if (openQs.Count > 0)
                {
                    sb.AppendLine("### Still Open (No Reply Yet)");
                    foreach (var oq in openQs)
                        sb.AppendLine($"- \"{oq}\" *(no reply yet in \"{chat.Title}\")*");
                    sb.AppendLine();
                }
            }
        }

        string md = sb.ToString().Trim();
        int compChars = md.Length;
        int origPages = Math.Max(1, (origChars + 1799) / 1800);
        int compPages = Math.Max(1, (compChars + 1799) / 1800);
        int estTokens = Math.Max(1, (compChars + 3) / 4);

        return new CompactResult(md, origChars, compChars, origPages, compPages, estTokens, totalCollapsed, totalOmitted);
    }

    private static HashSet<string> ExtractSignatureTokens(string code)
    {
        return Regex.Matches(code, @"[A-Za-z_][A-Za-z0-9_]{2,}")
            .Select(m => m.Value)
            .ToHashSet(StringComparer.Ordinal);
    }

    private static (List<CodeBlock> Kept, int Collapsed) CollapseRevisedFences(List<CodeBlock> blocks)
    {
        if (blocks.Count <= 1) return (blocks, 0);
        var keptReversed = new List<CodeBlock>();
        int collapsed = 0;

        for (int i = blocks.Count - 1; i >= 0; i--)
        {
            var candidate = blocks[i];
            bool isSuperseded = keptReversed.Any(newer =>
            {
                if (newer.Code == candidate.Code) return true;
                if (newer.Lang != candidate.Lang && newer.Lang.Length > 0 && candidate.Lang.Length > 0) return false;
                if (candidate.SignatureTokens.Count < 4 || newer.SignatureTokens.Count < 4) return false;
                int inter = candidate.SignatureTokens.Count(t => newer.SignatureTokens.Contains(t));
                int smaller = Math.Min(candidate.SignatureTokens.Count, newer.SignatureTokens.Count);
                return (double)inter / smaller >= 0.56;
            });

            if (isSuperseded) collapsed++;
            else keptReversed.Add(candidate);
        }

        keptReversed.Reverse();
        return (keptReversed, collapsed);
    }

    private static string ReplaceSupersededFences(string text, HashSet<string> superseded)
    {
        var segs = SplitMarkdownSegments(text);
        var sb = new StringBuilder();
        foreach (var s in segs)
        {
            if (s.IsCode)
            {
                if (superseded.Contains(s.Text))
                    sb.AppendLine("_(earlier code draft superseded by newer version below)_\n");
                else
                    sb.AppendLine($"```{s.Language}\n{s.Text}\n```\n");
            }
            else
            {
                sb.AppendLine(s.Text);
            }
        }
        return sb.ToString().Trim();
    }

    private static string TrimDisclosed(string text, int limit)
    {
        if (text.Length <= limit) return text;
        return $"{text[..limit].Trim()}\n\n_(…trimmed {text.Length - limit} characters — full copy saved in your local Vault)_";
    }
}

// MARK: - Follow-Up Providers & Encrypted Local Secret Store

internal enum FollowUpProviderKind
{
    OllamaLocal,
    ZaiWeb,
    GeminiWeb,
    Gemini,
    ZaiApi,
    Anthropic,
    OpenAi,
    OpenAiCompatible
}

internal static class FollowUpProviderMeta
{
    public static string DisplayName(this FollowUpProviderKind k) => k switch
    {
        FollowUpProviderKind.OllamaLocal => "Local Ollama / Foundry Local (Private)",
        FollowUpProviderKind.ZaiWeb => "Continue on chat.z.ai",
        FollowUpProviderKind.GeminiWeb => "Google Gemini Web (Signed-In — No Key)",
        FollowUpProviderKind.Gemini => "Google Gemini (API Key)",
        FollowUpProviderKind.ZaiApi => "Z.ai API (GLM)",
        FollowUpProviderKind.Anthropic => "Claude (Anthropic)",
        FollowUpProviderKind.OpenAi => "ChatGPT (OpenAI)",
        FollowUpProviderKind.OpenAiCompatible => "Custom Compatible API",
        _ => "Local Model"
    };

    public static string BadgeName(this FollowUpProviderKind k) => k switch
    {
        FollowUpProviderKind.OllamaLocal => "Local Model",
        FollowUpProviderKind.ZaiWeb => "chat.z.ai Web",
        FollowUpProviderKind.GeminiWeb => "Gemini Web",
        FollowUpProviderKind.Gemini => "Gemini",
        FollowUpProviderKind.ZaiApi => "Z.ai GLM",
        FollowUpProviderKind.Anthropic => "Claude",
        FollowUpProviderKind.OpenAi => "ChatGPT",
        FollowUpProviderKind.OpenAiCompatible => "Custom AI",
        _ => "AI"
    };

    public static bool RequiresApiKey(this FollowUpProviderKind k) =>
        k is FollowUpProviderKind.ZaiApi
          or FollowUpProviderKind.Anthropic
          or FollowUpProviderKind.OpenAi
          or FollowUpProviderKind.Gemini;
}

internal sealed class ProviderSettings
{
    public FollowUpProviderKind PreferredProvider { get; set; } = FollowUpProviderKind.OllamaLocal;
    public string OllamaBaseUrl { get; set; } = "http://127.0.0.1:11434";
    public string OllamaModel { get; set; } = "llama3.2";
    public string ZaiModel { get; set; } = "glm-4-plus";
    public string AnthropicModel { get; set; } = "claude-sonnet-4-5";
    public string OpenAiModel { get; set; } = "gpt-4o";
    public string GeminiModel { get; set; } = "gemini-2.5-flash";
    public string CustomBaseUrl { get; set; } = "https://openrouter.ai/api/v1";
    public string CustomModel { get; set; } = "meta-llama/llama-3.3-70b-instruct";
}

internal static class LocalSecretVault
{
    private static string AppDir
    {
        get
        {
            var baseDir = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(baseDir))
                baseDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config");
            return Path.Combine(baseDir, "ZaiChatRecovery");
        }
    }

    private static string KeyPath => Path.Combine(AppDir, ".vault.key");
    private static string SecretsPath => Path.Combine(AppDir, "provider-secrets.enc");
    private static string SettingsPath => Path.Combine(AppDir, "provider-settings.json");

    private static byte[] LoadOrCreateKey()
    {
        Directory.CreateDirectory(AppDir);
        if (File.Exists(KeyPath))
        {
            var existing = File.ReadAllBytes(KeyPath);
            if (existing.Length == 32) return existing;
        }
        var key = RandomNumberGenerator.GetBytes(32);
        File.WriteAllBytes(KeyPath, key);
        if (!OperatingSystem.IsWindows())
        {
            try { File.SetUnixFileMode(KeyPath, UnixFileMode.UserRead | UnixFileMode.UserWrite); } catch { }
        }
        return key;
    }

    public static void SaveApiKey(FollowUpProviderKind provider, string value)
    {
        var map = LoadAllKeys();
        var trimmed = (value ?? "").Trim();
        if (trimmed.Length == 0) map.Remove(provider.ToString());
        else map[provider.ToString()] = trimmed;

        try
        {
            var key = LoadOrCreateKey();
            var plain = JsonSerializer.SerializeToUtf8Bytes(map);
            var nonce = RandomNumberGenerator.GetBytes(12);
            var cipher = new byte[plain.Length];
            var tag = new byte[16];
            using var aes = new AesGcm(key, 16);
            aes.Encrypt(nonce, plain, cipher, tag);

            var combined = new byte[12 + 16 + cipher.Length];
            Buffer.BlockCopy(nonce, 0, combined, 0, 12);
            Buffer.BlockCopy(tag, 0, combined, 12, 16);
            Buffer.BlockCopy(cipher, 0, combined, 28, cipher.Length);
            File.WriteAllBytes(SecretsPath, combined);
        }
        catch { }
    }

    public static string GetApiKey(FollowUpProviderKind provider) =>
        LoadAllKeys().TryGetValue(provider.ToString(), out var v) ? v : "";

    private static Dictionary<string, string> LoadAllKeys()
    {
        try
        {
            if (!File.Exists(SecretsPath)) return new Dictionary<string, string>();
            var combined = File.ReadAllBytes(SecretsPath);
            if (combined.Length < 28) return new Dictionary<string, string>();
            var key = LoadOrCreateKey();
            var nonce = combined.AsSpan(0, 12);
            var tag = combined.AsSpan(12, 16);
            var cipher = combined.AsSpan(28);
            var plain = new byte[cipher.Length];
            using var aes = new AesGcm(key, 16);
            aes.Decrypt(nonce, cipher, tag, plain);
            return JsonSerializer.Deserialize<Dictionary<string, string>>(plain) ?? new Dictionary<string, string>();
        }
        catch
        {
            return new Dictionary<string, string>();
        }
    }

    public static ProviderSettings LoadSettings()
    {
        try
        {
            if (File.Exists(SettingsPath))
                return JsonSerializer.Deserialize<ProviderSettings>(File.ReadAllText(SettingsPath)) ?? new ProviderSettings();
        }
        catch { }
        return new ProviderSettings();
    }

    public static void SaveSettings(ProviderSettings settings)
    {
        try
        {
            Directory.CreateDirectory(AppDir);
            File.WriteAllText(SettingsPath, JsonSerializer.Serialize(settings, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch { }
    }
}

// MARK: - Cherry-Pick Context Basket, SkiaSharp Multimodal Preparer & Peer Review Models

internal enum CherryPickKind
{
    MessageExcerpt,
    CodeSnippet,
    VaultAttachment,
    LocalFile
}

internal sealed class CherryPickItem
{
    public required string Id { get; init; }
    public required CherryPickKind Kind { get; init; }
    public string ChatId { get; init; } = "";
    public string ChatTitle { get; init; } = "";
    public string NodeId { get; init; } = "";
    public string Role { get; init; } = "USER";
    public string Author { get; init; } = "You";
    public long TimestampMs { get; init; }
    public string Language { get; init; } = "";
    public AttachmentRecord? Attachment { get; init; }
    public string? LocalFilePath { get; set; }
    public string EditableText { get; set; } = "";
    public bool IsIncluded { get; set; } = true;

    public bool IsAttachment => Kind is CherryPickKind.VaultAttachment or CherryPickKind.LocalFile;

    public string Title => Kind switch
    {
        CherryPickKind.MessageExcerpt => $"{(Role.Contains("USER", StringComparison.OrdinalIgnoreCase) ? "Question" : Author)} · {ChatTitle}",
        CherryPickKind.CodeSnippet => $"{(string.IsNullOrEmpty(Language) ? "Code" : Language.ToUpperInvariant())} snippet · {ChatTitle}",
        CherryPickKind.VaultAttachment => Attachment?.Name ?? "Attachment",
        CherryPickKind.LocalFile => Path.GetFileName(LocalFilePath ?? "File"),
        _ => "Picked Item"
    };

    public string Subtitle => Kind switch
    {
        CherryPickKind.MessageExcerpt => TimestampMs > 0
            ? DateTimeOffset.FromUnixTimeMilliseconds(TimestampMs).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
            : "Conversation excerpt",
        CherryPickKind.CodeSnippet => $"From {ChatTitle}",
        CherryPickKind.VaultAttachment => $"{Attachment?.Category} from \"{ChatTitle}\" · {(File.Exists(LocalFilePath) ? "Ready offline" : "Missing offline")}",
        CherryPickKind.LocalFile => File.Exists(LocalFilePath)
            ? $"Local file · {new FileInfo(LocalFilePath!).Length / 1024.0:0.#} KB"
            : "Local file",
        _ => ""
    };
}

internal sealed record PreparedMultimodalAttachment(
    string FileName,
    string FilePath,
    string MimeType,
    AttachmentCategory Category,
    long FileSize,
    string? JpegBase64,
    string? PdfBase64,
    string? ExtractedText
);

internal static class MultimodalPreparer
{
    public const int MaxInlinePdfBytes = 18 * 1024 * 1024;

    public static PreparedMultimodalAttachment? PrepareFile(string path, string? mimeHint = null, string? existingExtractedText = null)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return null;
            var info = new FileInfo(path);
            string name = info.Name;
            string ext = info.Extension.TrimStart('.').ToLowerInvariant();
            var cat = AttachmentRecord.Classify(name, "file", mimeHint);

            if (cat == AttachmentCategory.Image)
            {
                string? jpegB64 = EncodeImageAsJpegBase64(path, maxPixelSize: 1568);
                return new PreparedMultimodalAttachment(
                    name, path, "image/jpeg", AttachmentCategory.Image, info.Length,
                    jpegB64, null, existingExtractedText);
            }

            if (ext == "pdf")
            {
                string? pdfB64 = (info.Length > 0 && info.Length <= MaxInlinePdfBytes)
                    ? Convert.ToBase64String(File.ReadAllBytes(path))
                    : null;
                string? extracted = existingExtractedText ?? AttachmentTextExtractor.ExtractText(path, AttachmentCategory.Document, 32_000);
                return new PreparedMultimodalAttachment(
                    name, path, "application/pdf", AttachmentCategory.Document, info.Length,
                    null, pdfB64, extracted);
            }

            string? text = existingExtractedText ?? AttachmentTextExtractor.ExtractText(path, cat, 24_000);
            return new PreparedMultimodalAttachment(
                name, path, mimeHint ?? "application/octet-stream", cat, info.Length,
                null, null, text);
        }
        catch
        {
            return null;
        }
    }

    public static string? EncodeImageAsJpegBase64(string path, int maxPixelSize = 1568)
    {
        try
        {
            using var original = SKBitmap.Decode(path);
            if (original is null || original.Width <= 0 || original.Height <= 0) return null;

            int w = original.Width;
            int h = original.Height;
            if (Math.Max(w, h) > maxPixelSize)
            {
                double scale = (double)maxPixelSize / Math.Max(w, h);
                w = Math.Max(1, (int)Math.Round(w * scale));
                h = Math.Max(1, (int)Math.Round(h * scale));
                using var resized = original.Resize(new SKImageInfo(w, h), SKFilterQuality.Medium);
                if (resized is not null)
                {
                    using var img = SKImage.FromBitmap(resized);
                    using var data = img.Encode(SKEncodedImageFormat.Jpeg, 82);
                    return data is not null ? Convert.ToBase64String(data.ToArray()) : null;
                }
            }

            using var image = SKImage.FromBitmap(original);
            using var encoded = image.Encode(SKEncodedImageFormat.Jpeg, 82);
            return encoded is not null ? Convert.ToBase64String(encoded.ToArray()) : null;
        }
        catch
        {
            return null;
        }
    }
}

internal static class CherryPickAssembler
{
    public static (
        string ContextMarkdown,
        List<PreparedMultimodalAttachment> PreparedFiles,
        List<AttachmentRecord> AttachmentRecords,
        List<ContextSourceRef> SourceRefs
    ) Assemble(List<CherryPickItem> items, VaultStore vault)
    {
        var active = items.Where(i => i.IsIncluded).ToList();
        var sb = new StringBuilder();
        sb.AppendLine("### Cherry-Picked Source Sections & Attached Files\n");

        int sectionNum = 0;
        int fileNum = 0;
        var preparedFiles = new List<PreparedMultimodalAttachment>();
        var attachmentRecords = new List<AttachmentRecord>();
        var sourceRefs = new List<ContextSourceRef>();
        var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (var item in active)
        {
            switch (item.Kind)
            {
                case CherryPickKind.MessageExcerpt:
                {
                    var body = item.EditableText.Trim();
                    if (body.Length == 0) continue;
                    sectionNum++;
                    string tag = $"S{sectionNum}";
                    string speaker = item.Role.Contains("USER", StringComparison.OrdinalIgnoreCase) ? "You" : item.Author;
                    sb.AppendLine($"**[{tag}] Conversation Excerpt** *(from \"{item.ChatTitle}\" — said by {speaker})*:");
                    sb.AppendLine(body);
                    sb.AppendLine();
                    sourceRefs.Add(new ContextSourceRef(
                        tag, "Conversation Excerpt", item.ChatTitle, speaker,
                        item.ChatId, item.ChatTitle, item.NodeId,
                        body.Length > 320 ? body[..320] : body, null));
                    break;
                }
                case CherryPickKind.CodeSnippet:
                {
                    var body = item.EditableText.Trim();
                    if (body.Length == 0) continue;
                    sectionNum++;
                    string tag = $"S{sectionNum}";
                    string lang = string.IsNullOrEmpty(item.Language) ? "code" : item.Language;
                    sb.AppendLine($"**[{tag}] Code Block ({lang})** *(from \"{item.ChatTitle}\")*:");
                    sb.AppendLine($"```{item.Language}\n{body}\n```");
                    sb.AppendLine();
                    sourceRefs.Add(new ContextSourceRef(
                        tag, "Code Block", $"{lang.ToUpperInvariant()} · {item.ChatTitle}", "Code Snippet",
                        item.ChatId, item.ChatTitle, item.NodeId,
                        body.Length > 320 ? body[..320] : body, null));
                    break;
                }
                case CherryPickKind.VaultAttachment:
                {
                    if (item.Attachment is not { } att) continue;
                    string? snap = vault.FetchSession(att.ChatId)?.LatestSnapshotFolder;
                    string? resolved = item.LocalFilePath ?? att.ResolveFilePath(vault.BackupRootPath, snap);
                    attachmentRecords.Add(att);
                    fileNum++;
                    string tag = $"F{fileNum}";
                    string extractedPreview = att.ExtractedText ?? "";
                    if (!string.IsNullOrEmpty(resolved) && seenPaths.Add(Path.GetFullPath(resolved)))
                    {
                        if (MultimodalPreparer.PrepareFile(resolved, att.MimeType, att.ExtractedText) is { } prep)
                        {
                            preparedFiles.Add(prep);
                            if (extractedPreview.Length == 0) extractedPreview = prep.ExtractedText ?? "";
                        }
                    }
                    string srcKind = att.Category == AttachmentCategory.Image
                        ? "Photo"
                        : (att.Name.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase) ? "PDF Document" : "Attached File");
                    string note = item.EditableText.Trim();
                    sb.Append($"- **[{tag}] Attached {srcKind} `{att.Name}`** *(from \"{att.ChatTitle}\")*");
                    if (note.Length > 0) sb.Append($" — User note: {note}");
                    sb.AppendLine("\n");
                    string preview = note.Length == 0 ? extractedPreview : $"{note}\n{extractedPreview}";
                    sourceRefs.Add(new ContextSourceRef(
                        tag, srcKind, att.Name, string.IsNullOrEmpty(att.ChatTitle) ? "Vault File" : att.ChatTitle,
                        att.ChatId, att.ChatTitle, att.MessageNodeId,
                        preview.Length > 320 ? preview[..320] : preview, resolved));
                    break;
                }
                case CherryPickKind.LocalFile:
                {
                    string? path = item.LocalFilePath;
                    if (string.IsNullOrEmpty(path)) continue;
                    fileNum++;
                    string tag = $"F{fileNum}";
                    string fileName = Path.GetFileName(path);
                    var cat = AttachmentRecord.Classify(fileName, "file", null);
                    string srcKind = cat == AttachmentCategory.Image
                        ? "Photo"
                        : (fileName.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase) ? "PDF Document" : "Attached File");
                    string extractedPreview = "";
                    if (seenPaths.Add(Path.GetFullPath(path)) && MultimodalPreparer.PrepareFile(path) is { } prep)
                    {
                        preparedFiles.Add(prep);
                        extractedPreview = prep.ExtractedText ?? "";
                        attachmentRecords.Add(new AttachmentRecord
                        {
                            Id = $"local|{Guid.NewGuid():N}|{prep.FileName}",
                            ChatId = "",
                            ChatTitle = "Local File",
                            MessageNodeId = "",
                            Role = "USER",
                            TimestampMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                            Name = prep.FileName,
                            Kind = prep.Category == AttachmentCategory.Image ? "image" : "file",
                            MimeType = prep.MimeType,
                            DeclaredSize = prep.FileSize,
                            ActualSize = prep.FileSize,
                            Sha256 = VaultStore.Sha256File(path),
                            AbsoluteOverridePath = path,
                            OnlineState = AttachmentOnlineState.LocalOnly,
                            OfflineState = AttachmentOfflineState.UserLinked,
                            ExtractedText = prep.ExtractedText
                        });
                    }
                    string note = item.EditableText.Trim();
                    sb.Append($"- **[{tag}] Attached {srcKind} `{fileName}`**");
                    if (note.Length > 0) sb.Append($" — User note: {note}");
                    sb.AppendLine("\n");
                    string preview = note.Length == 0 ? extractedPreview : $"{note}\n{extractedPreview}";
                    sourceRefs.Add(new ContextSourceRef(
                        tag, srcKind, fileName, "Local File", null, null, null,
                        preview.Length > 320 ? preview[..320] : preview, path));
                    break;
                }
            }
        }

        if (sectionNum == 0 && preparedFiles.Count > 0)
            sb.AppendLine($"Please examine the {preparedFiles.Count} tagged file(s) above.\n");

        return (sb.ToString(), preparedFiles, attachmentRecords, sourceRefs);
    }
}

// MARK: - Provenance & Inline Citation Analyzer ("Who Said What & Based on Which Piece")

internal static class ProvenanceAnalyzer
{
    private static readonly Regex TagBracketRx = new(@"\[((?:[SFR]\d+(?:\s*,\s*)?)+)\]", RegexOptions.Compiled);
    private static readonly Regex SingleTagRx = new(@"[SFR]\d+", RegexOptions.Compiled);
    private static readonly HashSet<string> StopWords = new(StringComparer.OrdinalIgnoreCase)
    {
        "that", "this", "with", "from", "your", "have", "will", "what", "when", "where",
        "which", "their", "there", "about", "would", "could", "should", "into", "more", "than", "also"
    };

    public static ResponseProvenance BuildProvenance(
        string providerBadge,
        string replyText,
        List<ContextSourceRef> sources,
        string? reviewedProvider = null,
        string? reviewFocus = null)
    {
        if (sources.Count == 0)
            return new ResponseProvenance(providerBadge, reviewedProvider, reviewFocus, new(), new());

        var validTags = sources.Select(s => s.Tag).ToHashSet(StringComparer.Ordinal);
        var termsByTag = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        foreach (var src in sources)
        {
            var combined = $"{src.Label} {src.ExcerptPreview}".ToLowerInvariant();
            var toks = Regex.Matches(combined, @"[a-z0-9]{4,}")
                .Select(m => m.Value)
                .Where(w => !StopWords.Contains(w))
                .ToHashSet(StringComparer.Ordinal);
            termsByTag[src.Tag] = toks;
        }

        var paragraphs = (replyText ?? "")
            .Split('\n')
            .Select(p => p.Trim())
            .Where(p => p.Length >= 18 && !p.StartsWith("```", StringComparison.Ordinal) && !p.StartsWith("#", StringComparison.Ordinal))
            .Take(12)
            .ToList();

        var attributions = new List<ClaimAttribution>();
        for (int idx = 0; idx < paragraphs.Count; idx++)
        {
            string para = paragraphs[idx];
            var cited = new List<string>();

            foreach (Match m in TagBracketRx.Matches(para))
            {
                foreach (Match sub in SingleTagRx.Matches(m.Groups[1].Value))
                {
                    if (validTags.Contains(sub.Value) && !cited.Contains(sub.Value))
                        cited.Add(sub.Value);
                }
            }

            if (cited.Count == 0)
            {
                var pTokens = Regex.Matches(para.ToLowerInvariant(), @"[a-z0-9]{4,}")
                    .Select(m => m.Value)
                    .ToHashSet(StringComparer.Ordinal);

                var scored = sources
                    .Select(src => (src.Tag, Overlap: termsByTag.TryGetValue(src.Tag, out var st) ? pTokens.Count(st.Contains) : 0))
                    .Where(x => x.Overlap >= 2)
                    .OrderByDescending(x => x.Overlap)
                    .Take(2)
                    .Select(x => x.Tag)
                    .ToList();
                cited.AddRange(scored);
            }

            if (cited.Count > 0)
            {
                string cleanPara = para.Length > 210 ? para[..210] + "…" : para;
                attributions.Add(new ClaimAttribution($"claim-{idx}", cleanPara, cited));
            }
        }

        if (attributions.Count == 0 && paragraphs.Count > 0)
        {
            string first = paragraphs[0].Length > 210 ? paragraphs[0][..210] + "…" : paragraphs[0];
            attributions.Add(new ClaimAttribution("claim-0", first, sources.Take(3).Select(s => s.Tag).ToList()));
        }

        return new ResponseProvenance(providerBadge, reviewedProvider, reviewFocus, sources, attributions);
    }
}

// MARK: - Multi-Provider Multimodal AI & Peer-Review Service

internal enum PeerReviewFocus
{
    AccuracyAndBlindSpots,
    ImproveAndRewrite,
    ProsConsTradeoffs,
    VerifyAgainstFiles,
    CustomPrompt
}

internal static class PeerReviewFocusMeta
{
    public static string DisplayName(this PeerReviewFocus f) => f switch
    {
        PeerReviewFocus.AccuracyAndBlindSpots => "Check Accuracy & Blind Spots",
        PeerReviewFocus.ImproveAndRewrite => "Improve & Rewrite",
        PeerReviewFocus.ProsConsTradeoffs => "Alternative Angle & Trade-Offs",
        PeerReviewFocus.VerifyAgainstFiles => "Verify Against Attached Photos & PDFs",
        PeerReviewFocus.CustomPrompt => "Custom Review Question",
        _ => "Check Accuracy"
    };

    public static string PromptInstruction(this PeerReviewFocus f) => f switch
    {
        PeerReviewFocus.AccuracyAndBlindSpots =>
            "Carefully review the response below for factual accuracy, logical soundness, edge cases, and blind spots. Clearly list (1) What holds up well, (2) Corrections or risks, and (3) Anything important that was missed.",
        PeerReviewFocus.ImproveAndRewrite =>
            "Review the response below, note the top 2–3 improvements needed, and then provide an improved, ready-to-use version.",
        PeerReviewFocus.ProsConsTradeoffs =>
            "Provide an independent second opinion on the response below: challenge its key assumptions, present alternative options, and compare concrete pros and cons.",
        PeerReviewFocus.VerifyAgainstFiles =>
            "Cross-check every claim, figure, and conclusion in the response below against the attached photos, PDFs, and documents. Flag any discrepancy or unsupported claim.",
        PeerReviewFocus.CustomPrompt =>
            "Review the response below and address the user's specific review request.",
        _ => "Review the response below."
    };
}

internal sealed record PeerReviewTarget(
    string ChatId,
    string ChatTitle,
    MessageNode? QuestionNode,
    MessageNode AssistantNode,
    List<AttachmentRecord> RelatedAttachments
);

internal static class FollowUpService
{
    public sealed record ReplyOutcome(
        string ReplyText,
        string ProviderBadge,
        bool OpenedInBrowserOnly,
        ResponseProvenance? Provenance = null
    );

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(120) };

    public static FollowUpProviderKind SuggestReviewerProvider(string originalProviderBadge, FollowUpProviderKind preferred)
    {
        var lower = (originalProviderBadge ?? "").ToLowerInvariant();
        bool WroteOriginal(FollowUpProviderKind kind) => kind switch
        {
            FollowUpProviderKind.ZaiApi or FollowUpProviderKind.ZaiWeb => lower.Contains("glm") || lower.Contains("z.ai"),
            FollowUpProviderKind.Anthropic => lower.Contains("claude") || lower.Contains("anthropic"),
            FollowUpProviderKind.OpenAi => lower.Contains("openai") || lower.Contains("gpt"),
            FollowUpProviderKind.Gemini => lower.Contains("gemini"),
            FollowUpProviderKind.OllamaLocal => lower.Contains("local (") || lower.Contains("ollama"),
            _ => false
        };

        if (!WroteOriginal(preferred)) return preferred;

        var order = new[]
        {
            FollowUpProviderKind.Anthropic,
            FollowUpProviderKind.OpenAi,
            FollowUpProviderKind.Gemini,
            FollowUpProviderKind.ZaiApi,
            FollowUpProviderKind.OllamaLocal,
            FollowUpProviderKind.ZaiWeb
        };
        foreach (var cand in order)
        {
            if (WroteOriginal(cand)) continue;
            if (cand.RequiresApiKey() && LocalSecretVault.GetApiKey(cand).Length > 0) return cand;
            if (cand is FollowUpProviderKind.OllamaLocal or FollowUpProviderKind.ZaiWeb) return cand;
        }
        return FollowUpProviderKind.OllamaLocal;
    }

    public static async Task<ReplyOutcome> AskFollowUpAsync(
        string chatId,
        string chatTitle,
        List<MessageNode> historyMessages,
        string userQuestion,
        FollowUpProviderKind provider,
        ProviderSettings settings,
        List<PreparedMultimodalAttachment>? multimodalFiles = null)
    {
        var files = multimodalFiles ?? new List<PreparedMultimodalAttachment>();
        var src = new ConversationCompactor.SourceChat(chatId, chatTitle, "", historyMessages);
        var compacted = ConversationCompactor.Compact(new List<ConversationCompactor.SourceChat> { src }, new CompactOptions());

        var refs = new List<ContextSourceRef>
        {
            new("S1", "Conversation Excerpt", chatTitle, $"{historyMessages.Count} turns",
                chatId, chatTitle, historyMessages.LastOrDefault()?.NodeId,
                compacted.Markdown.Length > 300 ? compacted.Markdown[^300..] : compacted.Markdown, null)
        };

        for (int i = 0; i < files.Count; i++)
        {
            var f = files[i];
            string fKind = f.Category == AttachmentCategory.Image ? "Photo" : (f.MimeType == "application/pdf" ? "PDF Document" : "Attached File");
            string ex = f.ExtractedText ?? "";
            refs.Add(new ContextSourceRef(
                $"F{i + 1}", fKind, f.FileName, "Attached File", chatId, chatTitle, null,
                ex.Length > 280 ? ex[..280] : ex, f.FilePath));
        }

        string citeNote = refs.Count > 1
            ? "\n\nWhen referencing an attached file (`[F1]`, `[F2]`…) or the prior conversation (`[S1]`), cite its tag inline (e.g. `[F1]`) so the user sees which piece backs each statement."
            : "";

        var outcome = await DispatchMultimodalQueryAsync(compacted.Markdown + citeNote, userQuestion, files, provider, settings);
        var prov = ProvenanceAnalyzer.BuildProvenance(outcome.ProviderBadge, outcome.ReplyText, refs);
        return outcome with { Provenance = prov };
    }

    public static async Task<ReplyOutcome> AskCherryPickedAsync(
        string assembledContextMarkdown,
        List<PreparedMultimodalAttachment> preparedFiles,
        List<ContextSourceRef> sourceRefs,
        string userQuestion,
        FollowUpProviderKind provider,
        ProviderSettings settings)
    {
        var tagList = string.Join(", ", sourceRefs.Select(s => $"[{s.Tag}]"));
        string sys = $"""
            You are assisting the user based on cherry-picked excerpts and files from their conversation vault.
            Available source tags: {tagList}

            {assembledContextMarkdown}

            IMPORTANT: Whenever your answer relies on a specific excerpt (`[S1]`, `[S2]`…) or attached photo/PDF/file (`[F1]`, `[F2]`…), cite its tag inline in brackets like `[S1]` or `[F1]` so the user can see exactly which piece backed each statement.
            """;

        var outcome = await DispatchMultimodalQueryAsync(sys, userQuestion, preparedFiles, provider, settings);
        var prov = ProvenanceAnalyzer.BuildProvenance(outcome.ProviderBadge, outcome.ReplyText, sourceRefs);
        return outcome with { Provenance = prov };
    }

    public static async Task<ReplyOutcome> ReviewResponseAsync(
        PeerReviewTarget target,
        FollowUpProviderKind reviewer,
        PeerReviewFocus focus,
        string customQuestion,
        List<PreparedMultimodalAttachment> preparedFiles,
        List<ContextSourceRef> extraSourceRefs,
        ProviderSettings settings)
    {
        string origAuthor = target.AssistantNode.ModelOrProvider;
        string origQ = target.QuestionNode?.Text ?? "(see context)";
        string origA = target.AssistantNode.Text;

        var allRefs = new List<ContextSourceRef>
        {
            new("R1", "Reviewed AI Response", $"Response by {origAuthor}", origAuthor,
                target.ChatId, target.ChatTitle, target.AssistantNode.NodeId,
                origA.Length > 320 ? origA[..320] : origA, null)
        };
        if (target.QuestionNode is { } qn)
        {
            allRefs.Add(new("S1", "Conversation Excerpt", $"Prompt in \"{target.ChatTitle}\"", "You",
                target.ChatId, target.ChatTitle, qn.NodeId,
                qn.Text.Length > 280 ? qn.Text[..280] : qn.Text, null));
        }
        allRefs.AddRange(extraSourceRefs);

        string sys = $"""
            You are providing an independent Second-Opinion Peer Review on a response written by {origAuthor} (`[R1]`).
            Original User Prompt (`[S1]`):
            {origQ}

            Response from {origAuthor} (`[R1]`):
            {origA}

            Cite `[R1]` when referring to {origAuthor}'s response, and cite `[S1]` or `[F1]`, `[F2]`… when referencing the prompt or attached files.
            """;

        string userPrompt = focus.PromptInstruction()
            + (string.IsNullOrWhiteSpace(customQuestion) ? "" : $"\n\nAdditional user review question: {customQuestion}");

        var outcome = await DispatchMultimodalQueryAsync(sys, userPrompt, preparedFiles, reviewer, settings);
        string badge = $"{outcome.ProviderBadge} · Reviewing {origAuthor}";
        var prov = ProvenanceAnalyzer.BuildProvenance(outcome.ProviderBadge, outcome.ReplyText, allRefs, origAuthor, focus.DisplayName());
        return new ReplyOutcome(outcome.ReplyText, badge, outcome.OpenedInBrowserOnly, prov);
    }

    private static async Task<ReplyOutcome> DispatchMultimodalQueryAsync(
        string systemContext,
        string userPrompt,
        List<PreparedMultimodalAttachment> attachments,
        FollowUpProviderKind provider,
        ProviderSettings settings)
    {
        // Append extracted text from PDFs/documents so even text-only models see the file contents
        var augContext = new StringBuilder(systemContext);
        foreach (var att in attachments.Where(a => !string.IsNullOrWhiteSpace(a.ExtractedText)))
        {
            augContext.AppendLine($"\n\n--- Extracted text from `{att.FileName}` ---");
            augContext.AppendLine(att.ExtractedText);
        }

        switch (provider)
        {
            case FollowUpProviderKind.ZaiWeb:
            {
                ReaderView.OpenUrl("https://chat.z.ai/");
                return new ReplyOutcome(
                    "Opened chat.z.ai in your browser with the context ready to paste.",
                    "chat.z.ai Web",
                    true);
            }
            case FollowUpProviderKind.OllamaLocal:
            {
                var baseUrl = settings.OllamaBaseUrl.TrimEnd('/');
                var images = attachments.Where(a => !string.IsNullOrEmpty(a.JpegBase64)).Select(a => a.JpegBase64!).ToList();
                var msgObj = new JsonObject
                {
                    ["role"] = "user",
                    ["content"] = $"{augContext}\n\n---\nUser Question:\n{userPrompt}"
                };
                if (images.Count > 0)
                {
                    var imgArr = new JsonArray();
                    foreach (var b64 in images) imgArr.Add(b64);
                    msgObj["images"] = imgArr;
                }
                var payload = new JsonObject
                {
                    ["model"] = settings.OllamaModel,
                    ["stream"] = false,
                    ["messages"] = new JsonArray(msgObj)
                };
                string reply = await PostJsonAsync($"{baseUrl}/api/chat", new Dictionary<string, string>(), payload,
                    root => root.TryGetProperty("message", out var m) ? Recovery.Str(m, "content") : null);
                return new ReplyOutcome(reply, $"Local ({settings.OllamaModel})", false);
            }
            case FollowUpProviderKind.Anthropic:
            {
                string key = LocalSecretVault.GetApiKey(FollowUpProviderKind.Anthropic);
                if (string.IsNullOrEmpty(key))
                    throw new InvalidOperationException("Add your Anthropic API key in Settings first, or switch to Local Ollama.");

                var contentParts = new JsonArray();
                foreach (var att in attachments)
                {
                    if (!string.IsNullOrEmpty(att.JpegBase64))
                    {
                        contentParts.Add(new JsonObject
                        {
                            ["type"] = "image",
                            ["source"] = new JsonObject
                            {
                                ["type"] = "base64",
                                ["media_type"] = "image/jpeg",
                                ["data"] = att.JpegBase64
                            }
                        });
                    }
                    else if (!string.IsNullOrEmpty(att.PdfBase64))
                    {
                        contentParts.Add(new JsonObject
                        {
                            ["type"] = "document",
                            ["source"] = new JsonObject
                            {
                                ["type"] = "base64",
                                ["media_type"] = "application/pdf",
                                ["data"] = att.PdfBase64
                            }
                        });
                    }
                }
                contentParts.Add(new JsonObject
                {
                    ["type"] = "text",
                    ["text"] = $"{augContext}\n\n---\n{userPrompt}"
                });

                var payload = new JsonObject
                {
                    ["model"] = settings.AnthropicModel,
                    ["max_tokens"] = 4096,
                    ["messages"] = new JsonArray(new JsonObject
                    {
                        ["role"] = "user",
                        ["content"] = contentParts
                    })
                };
                var headers = new Dictionary<string, string>
                {
                    ["x-api-key"] = key,
                    ["anthropic-version"] = "2023-06-01"
                };
                string reply = await PostJsonAsync("https://api.anthropic.com/v1/messages", headers, payload, root =>
                {
                    if (root.TryGetProperty("content", out var arr) && arr.ValueKind == JsonValueKind.Array && arr.GetArrayLength() > 0)
                        return Recovery.Str(arr[0], "text");
                    return null;
                });
                return new ReplyOutcome(reply, $"Claude ({settings.AnthropicModel})", false);
            }
            case FollowUpProviderKind.GeminiWeb:
            {
                ReaderView.OpenUrl("https://gemini.google.com/app");
                return new ReplyOutcome(
                    "Opened gemini.google.com/app (Signed-In Web — zero API key needed!) with your context & question ready to paste.",
                    "Gemini Web",
                    true);
            }
            case FollowUpProviderKind.Gemini:
            {
                string key = LocalSecretVault.GetApiKey(FollowUpProviderKind.Gemini);
                if (string.IsNullOrEmpty(key))
                    throw new MissingGeminiKeyException();

                var parts = new JsonArray();
                foreach (var att in attachments)
                {
                    if (!string.IsNullOrEmpty(att.JpegBase64))
                        parts.Add(new JsonObject { ["inline_data"] = new JsonObject { ["mime_type"] = "image/jpeg", ["data"] = att.JpegBase64 } });
                    else if (!string.IsNullOrEmpty(att.PdfBase64))
                        parts.Add(new JsonObject { ["inline_data"] = new JsonObject { ["mime_type"] = "application/pdf", ["data"] = att.PdfBase64 } });
                }
                parts.Add(new JsonObject { ["text"] = $"{augContext}\n\n---\n{userPrompt}" });

                var payload = new JsonObject
                {
                    ["contents"] = new JsonArray(new JsonObject { ["parts"] = parts })
                };
                string url = $"https://generativelanguage.googleapis.com/v1beta/models/{settings.GeminiModel}:generateContent?key={Uri.EscapeDataString(key)}";
                string reply = await PostJsonAsync(url, new Dictionary<string, string>(), payload, root =>
                {
                    if (root.TryGetProperty("candidates", out var cands) && cands.ValueKind == JsonValueKind.Array && cands.GetArrayLength() > 0
                        && cands[0].TryGetProperty("content", out var c) && c.TryGetProperty("parts", out var p) && p.ValueKind == JsonValueKind.Array && p.GetArrayLength() > 0)
                        return Recovery.Str(p[0], "text");
                    return null;
                });
                return new ReplyOutcome(reply, $"Gemini ({settings.GeminiModel})", false);
            }
            default:
            {
                // OpenAI / Z.ai GLM / Custom OpenAI-Compatible
                var (endpoint, model, key, badgePrefix) = provider switch
                {
                    FollowUpProviderKind.ZaiApi => ("https://open.bigmodel.cn/api/paas/v4/chat/completions", settings.ZaiModel, LocalSecretVault.GetApiKey(FollowUpProviderKind.ZaiApi), "Z.ai"),
                    FollowUpProviderKind.OpenAi => ("https://api.openai.com/v1/chat/completions", settings.OpenAiModel, LocalSecretVault.GetApiKey(FollowUpProviderKind.OpenAi), "OpenAI"),
                    _ => ($"{settings.CustomBaseUrl.TrimEnd('/')}/chat/completions", settings.CustomModel, LocalSecretVault.GetApiKey(FollowUpProviderKind.OpenAiCompatible), "Custom")
                };

                if (provider.RequiresApiKey() && string.IsNullOrEmpty(key))
                    throw new InvalidOperationException($"Add your {provider.DisplayName()} API key in Settings first.");

                var contentParts = new JsonArray
                {
                    new JsonObject { ["type"] = "text", ["text"] = $"{augContext}\n\n---\n{userPrompt}" }
                };
                foreach (var att in attachments.Where(a => !string.IsNullOrEmpty(a.JpegBase64)))
                {
                    contentParts.Add(new JsonObject
                    {
                        ["type"] = "image_url",
                        ["image_url"] = new JsonObject { ["url"] = $"data:image/jpeg;base64,{att.JpegBase64}" }
                    });
                }

                var payload = new JsonObject
                {
                    ["model"] = model,
                    ["messages"] = new JsonArray(new JsonObject
                    {
                        ["role"] = "user",
                        ["content"] = contentParts
                    })
                };
                var headers = new Dictionary<string, string>();
                if (!string.IsNullOrEmpty(key))
                    headers["Authorization"] = $"Bearer {key}";

                string reply = await PostJsonAsync(endpoint, headers, payload, root =>
                {
                    if (root.TryGetProperty("choices", out var ch) && ch.ValueKind == JsonValueKind.Array && ch.GetArrayLength() > 0
                        && ch[0].TryGetProperty("message", out var msg))
                        return Recovery.Str(msg, "content");
                    return null;
                });
                return new ReplyOutcome(reply, $"{badgePrefix} ({model})", false);
            }
        }
    }

    private static async Task<string> PostJsonAsync(
        string url,
        Dictionary<string, string> headers,
        JsonObject payload,
        Func<JsonElement, string?> extractor)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new StringContent(payload.ToJsonString(), Encoding.UTF8, "application/json")
        };
        foreach (var (k, v) in headers)
            req.Headers.TryAddWithoutValidation(k, v);

        using var resp = await Http.SendAsync(req);
        var body = await resp.Content.ReadAsStringAsync();
        if (!resp.IsSuccessStatusCode)
        {
            var preview = body.Length > 300 ? body[..300] : body;
            throw new InvalidOperationException($"Provider returned HTTP {(int)resp.StatusCode}: {preview}");
        }
        using var doc = JsonDocument.Parse(body);
        var text = extractor(doc.RootElement)?.Trim();
        if (string.IsNullOrEmpty(text))
            throw new InvalidOperationException("Provider returned an empty response.");
        return text;
    }
}

internal sealed class MissingGeminiKeyException()
    : InvalidOperationException("Connect Google Gemini in 2 clicks (Free AI Studio key auto-detected from clipboard) or use Signed-In Gemini Web with no API key.");
