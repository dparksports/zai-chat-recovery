// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
// Licensed under the Apache License, Version 2.0 (see LICENSE file in the repository root).
//
// Handoff brief - the token-optimization path. Distills one or more saved
// conversations into a compact, purely LOCAL markdown digest that seeds a
// new chat with a few thousand tokens instead of the whole transcript.
// Extractive only: no model, no network, nothing leaves the machine.
// What it keeps, and why:
//   - user messages verbatim  -> they carry the intent and the decisions
//   - the final assistant answer -> where the work actually landed
//   - code fences verbatim (never summarized - latest state preferred)
//   - an attachment manifest that REFERENCES the files stored in the backup
//     instead of re-uploading them (the token killer with many files)
//   - open threads: trailing user messages that never got an answer
// Depths: Brief (lightest), Standard (+ the most recent assistant replies and
// the most recent code-bearing ones - both budgeted, so the depth stays a
// fraction of the transcript even when every reply contains code or every
// user turn ends in "?"), Full (everything, thinking folded).
// Every size bound is DISCLOSED inline ("...trimmed N chars...", "...N older
// replies...") - nothing is ever cut silently; the preview dialog shows the
// token estimate before anything is copied, and the text stays editable.

using System.Text;

namespace ZaiChatRecovery.Desktop;

internal enum BriefDepth { Brief, Standard, Full }

internal static class BriefBuilder
{
    public sealed record ChatSource(string Title, string UpdatedText, IReadOnlyList<MessageView> Messages);

    /// <summary>Pasted ahead of the brief so the new chat knows what it is reading.</summary>
    public const string Preamble =
        "Below is a handoff brief distilled from my previous conversation(s) on chat.z.ai. " +
        "Treat it as context: keep its decisions, constraints and open threads, and continue from where it left off. " +
        "Ask me for any detail that is missing instead of guessing.";

    // Disclosed depth policies. Each trim writes what happened into the brief.
    private const int MaxUserChars = 1500;             // a pasted log has no business in a brief
    private const int MaxFinalAssistantChars = 3500;
    private const int MaxKeptAssistantChars = 6000;
    private const int MaxFenceChars = 4000;
    private const int ThinkingLineChars = 160;
    private const int MaxFences = 10;                  // latest state of the code is what a handoff needs
    private const int StandardRecentReplies = 5;       // the live working context
    private const int StandardCodeReplies = 10;        // most recent code-bearing replies

    public static int EstimateTokens(string text) => Math.Max(1, (text.Length + 3) / 4);

    public static string Build(IReadOnlyList<ChatSource> chats, BriefDepth depth)
    {
        var body = new StringBuilder(8 * 1024);
        var manifest = new List<(string chat, string kind, string name, long size, string? path, bool missing)>();
        var seenPaths = new HashSet<string>(StringComparer.Ordinal);
        var openItems = new List<string>();
        int totalMessages = 0;
        bool multi = chats.Count > 1;

        foreach (var chat in chats)
        {
            totalMessages += chat.Messages.Count;
            AppendChat(body, chat, depth);
            AppendOpenThreads(openItems, chat);
            foreach (var m in chat.Messages)
                foreach (var a in m.Attachments)
                {
                    var key = a.Path ?? $"{chat.Title}|{a.Name}|{a.Kind}";
                    if (!seenPaths.Add(key)) continue;
                    manifest.Add((chat.Title, a.Kind, a.Name, a.Size, a.Path, a.Missing));
                }
        }

        if (manifest.Count > 0)
        {
            body.AppendLine("### Files referenced").AppendLine();
            body.AppendLine("These already live in your local backup - reference them instead of re-uploading; " +
                            "attach only the few the new chat truly needs.").AppendLine();
            body.Append("| # |");
            if (multi) body.Append(" chat |");
            body.Append(" file | kind | size | local copy | status |").AppendLine();
            body.Append("|---|");
            if (multi) body.Append("---|");
            body.Append("---|---|---|---|---|").AppendLine();
            for (int i = 0; i < manifest.Count; i++)
            {
                var a = manifest[i];
                body.Append($"| {i + 1} |");
                if (multi) body.Append($" {Esc(a.chat)} |");
                body.Append($" {Esc(a.name)} | {a.kind} | {SizeFmt(a.size)} | ")
                    .Append(a.path is null ? "—" : $"`{a.path}`")
                    .Append(a.missing ? " | missing — re-download via Photos & files |" : " | saved |")
                    .AppendLine();
            }
            body.AppendLine();
        }

        if (openItems.Count > 0)
        {
            body.AppendLine("### Still open").AppendLine();
            foreach (var o in openItems) body.AppendLine("- " + o);
            body.AppendLine();
        }

        var text = body.ToString();
        // Estimate over the ASSEMBLED brief (preamble included) - it is what
        // actually gets pasted, so the shown number is what it costs.
        var content = "# Handoff brief\n\n" + Preamble + "\n\n---\n\n" + text;
        var head = $"≈ {EstimateTokens(content):N0} tokens ({content.Length:N0} chars) · " +
                   $"{chats.Count} chat{(chats.Count == 1 ? "" : "s")} · " +
                   $"{totalMessages} messages distilled · built locally, {DateTime.Now:yyyy-MM-dd HH:mm}";
        return "# Handoff brief\n" + head + "\n\n" + Preamble + "\n\n---\n\n" + text;
    }

    // ---- per chat ----------------------------------------------------------

    private static void AppendChat(StringBuilder body, ChatSource chat, BriefDepth depth)
    {
        body.AppendLine($"## {chat.Title} — updated {chat.UpdatedText} ({chat.Messages.Count} messages)").AppendLine();

        if (depth == BriefDepth.Full)
        {
            body.AppendLine("### Full transcript").AppendLine();
            int n = 0;
            foreach (var m in chat.Messages)
            {
                if (m.Text.Length == 0 && m.Thinking.Length == 0 && m.Attachments.Count == 0) continue;
                n++;
                body.AppendLine($"**{n}. {m.Role}**{(m.Stamp.Length > 0 ? $" ({m.Stamp})" : "")}").AppendLine();
                if (m.Text.Length > 0) body.AppendLine(m.Text).AppendLine();
                if (m.Thinking.Length > 0)
                    body.AppendLine("<details><summary>thinking</summary>").AppendLine()
                        .AppendLine(m.Thinking).AppendLine()
                        .AppendLine("</details>").AppendLine();
                if (m.Tools.Length > 0) body.AppendLine($"> tools used: {m.Tools}").AppendLine();
            }
            return;
        }

        if (depth == BriefDepth.Brief)
        {
            body.AppendLine("### What I asked and decided (all my messages, in order)").AppendLine();
            int n = 0;
            foreach (var m in chat.Messages)
            {
                if (!m.Role.Contains("USER", StringComparison.OrdinalIgnoreCase) || m.Text.Trim().Length == 0) continue;
                n++;
                body.AppendLine($"**{n}.** {Trim(m.Text.Trim(), MaxUserChars)}").AppendLine();
            }
            if (n == 0) body.AppendLine("_(no user messages with text in this backup)_").AppendLine();

            var final = LastAssistant(chat.Messages);
            if (final is { } f && f.Text.Trim().Length > 0)
            {
                body.AppendLine("### Where the work landed (the final answer)").AppendLine();
                body.AppendLine(Trim(f.Text.Trim(), MaxFinalAssistantChars)).AppendLine();
            }

            AppendCodeInPlay(body, chat.Messages);
            return;
        }

        // Standard: budgeted selection - all user messages plus the assistant
        // replies that carry the current state of the work: the most recent
        // few (the live context) and the most recent code-bearing ones (the
        // code). Both counts are capped, so Standard stays a fraction of the
        // transcript even when every reply contains code or every user turn
        // is a question - the preview always shows the real size anyway.
        int lastAssistant = LastAssistantIndex(chat.Messages);
        var assistantIdx = new List<int>();
        for (int i = 0; i < chat.Messages.Count; i++)
            if (chat.Messages[i].Role.Contains("ASSISTANT", StringComparison.OrdinalIgnoreCase))
                assistantIdx.Add(i);
        var recent = Last(assistantIdx, StandardRecentReplies);
        var codeBearers = assistantIdx.Where(i => chat.Messages[i].Text.Contains("```", StringComparison.Ordinal)).ToList();
        var recentCode = Last(codeBearers, StandardCodeReplies);
        var keep = new HashSet<int>(recent);
        keep.UnionWith(recentCode);

        body.AppendLine("### Selected exchanges (all my messages + the assistant replies that carry the work)").AppendLine();
        for (int i = 0; i < chat.Messages.Count; i++)
        {
            var m = chat.Messages[i];
            if (m.Role.Contains("USER", StringComparison.OrdinalIgnoreCase))
            {
                if (m.Text.Trim().Length == 0) continue;
                body.AppendLine("**Me**").AppendLine(Trim(m.Text.Trim(), MaxUserChars)).AppendLine();
            }
            else if (m.Role.Contains("ASSISTANT", StringComparison.OrdinalIgnoreCase) && keep.Contains(i))
            {
                var tag = i == lastAssistant ? " *(final answer)*"
                    : recent.Contains(i) ? " *(recent)*"
                    : " *(kept: contains code)*";
                body.AppendLine($"**Assistant**{tag}").AppendLine();
                if (m.Text.Trim().Length > 0) body.AppendLine(Trim(m.Text.Trim(), MaxKeptAssistantChars)).AppendLine();
                if (m.Thinking.Length > 0) body.AppendLine($"> thinking: {ThinkingLine(m.Thinking)}").AppendLine();
            }
        }
        int earlier = assistantIdx.Count - keep.Count;
        if (earlier > 0)
            body.AppendLine($"({earlier:N0} earlier assistant replies are not shown - they are all in the full transcript and backup JSON.)").AppendLine();
    }

    private static List<int> Last(List<int> source, int count) =>
        source.Count <= count ? source : source.GetRange(source.Count - count, count);

    private static void AppendCodeInPlay(StringBuilder body, IReadOnlyList<MessageView> messages)
    {
        var fences = new List<(string lang, string code)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var m in messages)
            foreach (var (lang, code) in ExtractFences(m.Text))
                if (seen.Add(code))
                    fences.Add((lang, code));
        if (fences.Count == 0) return;
        var shown = fences.Count > MaxFences ? fences.Skip(fences.Count - MaxFences).ToList() : fences;
        body.AppendLine(shown.Count == fences.Count
                ? "### Code in play"
                : $"### Code in play (the {shown.Count} most recent of {fences.Count} blocks - older versions are in the transcript)")
            .AppendLine();
        foreach (var (lang, code) in shown)
        {
            body.AppendLine("```" + lang).AppendLine(Trim(code, MaxFenceChars)).AppendLine("```").AppendLine();
        }
    }

    private static void AppendOpenThreads(List<string> openItems, ChatSource chat)
    {
        // Trailing user messages never got an assistant reply - exactly what a
        // new chat should pick up first. Cap at 3 so an all-user backup (e.g.
        // python-schema without contents merged) doesn't dump everything here.
        var trailing = new List<MessageView>();
        for (int i = chat.Messages.Count - 1; i >= 0; i--)
        {
            var m = chat.Messages[i];
            if (!m.Role.Contains("USER", StringComparison.OrdinalIgnoreCase)) break;
            if (m.Text.Trim().Length > 0) trailing.Insert(0, m);
            if (trailing.Count >= 3) break;
        }
        foreach (var m in trailing)
        {
            var q = Trim(m.Text.Trim().ReplaceLineEndings(" "), 300);
            openItems.Add($"\"{q}\" — asked last in \"{chat.Title}\", no reply yet");
        }
    }

    // ---- helpers -----------------------------------------------------------

    private static int LastAssistantIndex(IReadOnlyList<MessageView> messages)
    {
        for (int i = messages.Count - 1; i >= 0; i--)
            if (messages[i].Role.Contains("ASSISTANT", StringComparison.OrdinalIgnoreCase))
                return i;
        return -1;
    }

    private static MessageView? LastAssistant(IReadOnlyList<MessageView> messages) =>
        LastAssistantIndex(messages) is >= 0 and var i ? messages[i] : null;

    /// <summary>Fenced code blocks, language tag stripped. Plain Split (unlike the
    /// reader's display heuristic) so empty segments keep fence pairing exact.</summary>
    internal static List<(string lang, string code)> ExtractFences(string text)
    {
        var fences = new List<(string, string)>();
        if (string.IsNullOrEmpty(text)) return fences;
        var parts = text.Split("```");
        for (int i = 1; i < parts.Length; i += 2)
        {
            var block = parts[i];
            string lang = "";
            int nl = block.IndexOf('\n');
            if (nl > 0)
            {
                var first = block[..nl].Trim();
                if (first.Length > 0 && first.Length <= 24 && !first.Contains(' '))
                {
                    lang = first;
                    block = block[(nl + 1)..];
                }
            }
            var trimmed = block.TrimEnd();
            if (trimmed.Length > 0) fences.Add((lang, trimmed));
        }
        return fences;
    }

    private static string ThinkingLine(string thinking)
    {
        var first = thinking.Trim().Split('\n')[0].Trim();
        return first.Length <= ThinkingLineChars ? first : first[..ThinkingLineChars] + "…";
    }

    /// <summary>Disclosed trim: the brief says what was left out and where it lives.</summary>
    private static string Trim(string text, int max)
    {
        if (text.Length <= max) return text;
        return text[..max].TrimEnd() + $"\n\n_(…trimmed {text.Length - max:N0} chars — the full text is in the backup transcript)_";
    }

    private static string SizeFmt(long bytes) =>
        bytes >= 1_048_576 ? $"{bytes / 1048576.0:0.#} MB"
        : bytes >= 1024 ? $"{bytes / 1024.0:0.#} KB"
        : bytes > 0 ? $"{bytes} B" : "—";

    private static string Esc(string s) => s.Replace("|", "\\|").Replace("\n", " ");
}
