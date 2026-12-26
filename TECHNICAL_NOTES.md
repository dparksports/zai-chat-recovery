# Technical Notes — Z.ai Chat Recovery

How the tool actually works, for advanced users, contributors, and anyone
porting it. Written from the 2026-10-16 incident and the development that
followed; everything here was verified against live systems unless marked
otherwise.

![How it works](assets/how-it-works.svg)

## 1. Session discovery

- Chromium browsers keep site `localStorage` in LevelDB files:
  - Windows: `%LOCALAPPDATA%\<Browser>\User Data\<Profile>\Local Storage\leveldb`
  - macOS/Linux: browser root has no `User Data` layer; snap Chromium lives
    under `~/snap/chromium/common/chromium`
- Firefox keeps `localStorage` in `webappsstore.sqlite` (unencrypted) —
  scanned byte-wise, no SQLite driver needed.
- Safari keeps `localStorage` in one SQLite file per site, in a folder named
  by a hash next to an `origin` file naming the site (§21). Only chat.z.ai's
  store is opened, read as bytes — never with SQLite, which could rewrite
  Safari's store. macOS releases it to Full Disk Access alone; until then the
  app reports Safari as blocked rather than skipping it.
- chat.z.ai stores its session JWT under the `token` key. The scanners read
  raw bytes of `*.log`/`*.ldb` (an ASCII pass and two UTF-16LE passes, from
  byte 0 and from byte 1 — §21) and regex for
  `eyJhbGciOi…` JWTs, decoding each payload's `email` claim.
- **Windows gotcha:** .NET `File.ReadAllBytes` opens with `FileShare.Read`,
  which fails on Chrome's live `.log` (Chrome holds a write handle). Open with
  `FileShare.ReadWrite | FileShare.Delete` or you silently scan nothing.
  Python's `open()` shares write access, which is why the CLI never hit this.
- Tokens carry no `exp` claim; the only validity test is calling the API.
  Candidates are ordered: real (non-guest) identities first, newest file and
  highest byte offset first — and validated in order until one returns 200,
  capped at 8 non-guest attempts: each try sends that token to chat.z.ai,
  and the leveldb scan also picks up JWTs belonging to unrelated sites
  (their localStorage shares the same files), so validating the whole list
  would ship other sites' tokens to z.ai's servers.
- **The Snappy trap (2026-10-18, Windows 11 26H2 + current Chrome):** Chrome
  compacts localStorage records out of the raw-readable `.log` into
  **Snappy-compressed blocks** inside the `.ldb` table files. A plain byte
  scan only sees a token while it is fresh in the active `.log`; once
  compaction rewrites it, the sign-in becomes invisible and the app wrongly
  reports "no sign-in found" even though the browser is happily logged in.
  Both scanners now read `.ldb` tables properly (footer → index block →
  per-block Snappy decompress, `ldb_snappy_blocks()` in Python and the
  managed `Leveldb` class in C# — no dependencies in either). Block hits are
  ranked above raw hits within the same file (block index × 1M + offset),
  which matters because the newest copy of the token is usually the
  compacted one. Verified live: the same Chrome profile went from
  "3 candidates, no valid token" to "17 candidates, account found, 23 chats".
- Guest trap: the web app silently falls back to a `guest-…@guest.com`
  session whose empty chat list looks exactly like total history loss.
- **Multi-account trap (2026-12-13, live incident):** machines hold several
  browser accounts; the scanner ranks by newest valid session, so it may
  sign in as the "wrong" one (Brave held a fresh `leedanada@…` token while
  the user's `dpark.sports@…` session had expired on disk — both found,
  one stale). `QueryWebsiteNowAsync` now records every distinct non-guest
  email seen (`LastFoundEmails`, `WebsiteStatus.OtherEmails`) and the hero
  names the others: "Also saved on this computer: … — if your chats live
  there, log in with that account." The failure path names what was found
  too, so "Sign in first" never reads as "your browser was invisible".
  Per-file scanning also catches everything (not just `IOException`) —
  macOS TCC denials surface as `UnauthorizedAccessException` and one
  unreadable file must not sink the scan into a generic error.
- **The launch-context trap (2026-12-13, live incident — the real cause of
  five failed "fixes"):** on current macOS (seen on 27.2), TCC classifies a
  browser's profile folder as *data from other apps*. A process launched by
  Finder/`open` gets `Operation not permitted` on
  `~/Library/Application Support/BraveSoftware/Brave-Browser` (the parent
  folder lists fine; `stat` on the folder succeeds, `opendir`/`open` do not),
  and macOS never prompts for it — its own wording is "tried to access your
  data from other apps and was blocked. You can manage this at any time in
  Files & Folders settings" (`kTCCServiceSystemPolicyAppData`). A terminal
  whose parent app holds that grant is **exempt**, so every terminal-run
  test found the sign-ins and passed while the user's window found nothing.
  The scan's silent skip then reported zero candidates and the app said
  "Sign in first". Now: `BrowserMatrix`/`FindTokenCandidates` record an
  off-limits browser in `Recovery.BlockedBrowsers`; `QueryWebsiteNowAsync`
  returns an explicit `Recovery.Outcome` (`Ok` / `AccessBlocked` /
  `RateLimited` / `Unreachable` / `NoWorkingSignIn` / `NothingFound` /
  `PastedSignInRejected`) instead of collapsing every failure into `null`;
  the hero shows "This Mac is keeping Brave's sign-in private" with a button
  that opens Privacy & Security, plus **Paste sign-in instead** (chat.z.ai →
  developer console → `copy(localStorage.token)`; kept in memory for the
  session only) for anyone who will not change settings. **Rule:** verify
  anything touching discovery in the app's real launch context —
  `open -a ZaiChatRecovery.app --args --check` — never from a terminal.

## 2. API

All calls go to `https://chat.z.ai/api/v1` with `Authorization: Bearer <jwt>`:

| Call | Purpose |
|---|---|
| `GET /chats/?page=N&size=100` | full conversation list |
| `GET /chats/{id}` | per-chat detail (message **tree**, no content) |
| `POST /chats/{id}/messages/batch` `{"ids":[…]}` | message contents by id |
| `POST /chats/import` | restore a chat into the account (the only write) |
| attachment URLs (from content blocks) | downloaded with the same auth |

**The 307 quirk:** the CDN answers `GET /api/v1/chats` with
`307 → http://chat.z.ai/api/v1/chats/` — an HTTPS→HTTP downgrade plus a
trailing-slash canonicalization. Browser-grade clients survive; .NET refuses
the downgrade and strips `Authorization` on cross-origin redirects. The tool
follows redirects manually (≤6 hops), re-attaching the Bearer header and
forcing https; the canonical trailing-slash URL responds 200 directly.
**Auth is host-scoped** (2026-12-12): the Bearer token goes only to
`chat.z.ai` / `*.z.ai` hosts, plus one redirect hop that a z.ai host itself
initiated (the CDN's same-site 307). Attachment URLs come out of chat
content and can name any host — a crafted block must never receive the
session credential, so direct requests to non-z.ai hosts go out without
authentication. Attachment endpoints are same-origin (Open-WebUI-derived),
so real downloads are unaffected.
The CDN (Alibaba ESA fronting an Open-WebUI-derived backend) also rate-limits
aggressive polling — pace requests and treat "no content" responses as
transient. **429 handling (2026-12-15):** `ApiSendAsync` honors `Retry-After`
(capped at 10 s — the server's number is a suggestion, and an uncapped
wait parks the window on "Checking…"; 4 s/8 s when the header is absent)
and retries twice before failing; each API request carries a 30 s timeout,
and a non-HTTP failure (timeout, no connection, DNS) is its own
`Unreachable` outcome that stops the candidate loop, and candidate
validations pace 1.2s apart — repeated button presses were tripping the
limiter and surfacing as a generic "couldn't reach chat.z.ai" instead of
"the site is limiting rapid check-ins". `PlainError` maps 429 to that plain
sentence and `UnauthorizedAccessException` (macOS TCC denying a
Finder-launched app's read of browser profiles — shell contexts inherit the
terminal's grants, which is why the same scan succeeds from a terminal) to
the Full Disk Access instruction. Profile/leveldb enumeration is also
guarded per directory: one unreadable browser folder is skipped quietly,
never sinks the scan. **Early stop (2026-12-16):** the first 429 during
sign-in validation sets `ValidationWasBlocked` and aborts the candidate
loop — hammering a limiter only extends it — and `CheckAsync` shows a
"chat.z.ai is limiting check-ins" hero instead of the misleading "sign in
first" (a 429 fails token validation exactly like an expired token).
The check also drives the hero's progress line per candidate now: a
paced check can legitimately take a while, and silence reads as a dead
click.

## 3. Data model

- `chat.history.messages` is an Open-WebUI-style **tree**: nodes with
  `parentId`/`childrenIds`; linearization walks root→leaf preferring the
  last child at each fork (the latest regeneration branch). The walk is
  **iterative** with a cycle guard (2026-12-12): the recursive version
  overflowed Python's stack on linear chats of ~1000+ messages — exactly
  the heavy-user case this tool serves.
- Message content arrives as `content_blocks`; types observed in the wild:
  `text`, `reasoning` (the model's planning — must NOT render as body text),
  `tool_calls` (name + arguments + results; rendered as a compact chip), and
  attachment shapes (`image_url`, `file`, `audio`) with url/name variants.
- **Where a message's text actually lives** (§18): only the FIRST prompt
  carries its text on its tree node. Everything else — every reply, every
  later prompt — comes from `POST /chats/{id}/messages/batch`, whose
  `data[id]` is a full message object: `content` (prompts), `content_blocks`
  (replies: `text` / `reasoning` / `tool_calls`) and `files` (attachments).
  In `files`, `url` is the file's RECORD (`/api/v1/files/{id}`, ~600 bytes
  of JSON); the file itself is at `{url}/content`.
- Backups on disk:
  - **Python-CLI schema**: full API detail with `content_detail` merged into
    each tree node (lossless, restore-ready).
  - **Enriched** (`schema: zai-recovery/2`; `zai-recovery/3` since
    v2026.12.23): linear ordered messages with
    role/stamp/text/thinking/tools/attachments — built for the reader; the
    restore path synthesizes a tree from it when needed. A `/2` file written
    by the desktop app before v2026.12.23 holds prompts only (§18); `/3`
    also keeps each reply's `tool_calls` in full (name, arguments, results).
  - **Markdown twin**: human format; parsed back as a fallback for old
    app backups whose JSON predates content merging.

## 4. Attachments

Downloaded during recovery while the session is alive (links are private and
expire), stored under `attachments/<chat8>/NNN_name` with sequence numbers
preserving in-document order, referenced inline in the markdown and
structured in the v2 JSON. Failures are recorded as `missing: true` rather
than dropped. The repair path ("Fetch attachments") re-syncs one chat — and
**refuses to overwrite an existing backup if the API returns no content**,
because a rate-limited response must never destroy a good backup.
The **Photos & files** tab is the plain-words front for that repair: it
counts saved/missing per chat from the v2 JSON (python-schema backups have
no attachment records and read as zero), lists chats with anything missing,
and "Update missing from website" re-fetches each affected chat — always
into the **newest** snapshot only, re-stamping its `manifest.json`
afterwards (updating files inside a manifest-covered snapshot without
re-stamping would make "Check my backups" report corruption; the old
per-chat reader button had exactly that latent bug).

## 5. Restore (import) contract

Determined empirically (then cleaned up — test chats deleted):

- `POST /chats/import` with a **JSON body** (not multipart) containing a
  `chat` object with `history.messages` as the tree. The full detail object
  also works.
- Returns the new chat object with its server-assigned id.
- Title fields are ignored — restored chats appear as "New Chat".
- This is the app's only possible write. Status (2026-12-12): it is
  reachable **only** via the headless `--restore <chat.json>` flag, which
  performs the import **without any dialog**. The reader's restore button
  is shelved, and `ConfirmBox.cs` is reserved-but-unwired for when a UI
  restore path returns — the docs previously claimed a confirmation dialog
  existed; it does not, yet.

## 6. Desktop app (Avalonia, one codebase → Win/mac/Linux)

Avalonia gotchas paid for in bug reports, so you don't have to:

- **Loading no theme renders nothing.** `Styles.Add(new FluentTheme())`
  (plus a `RequestedThemeVariant`) is mandatory — without it, templated
  controls have zero size and the window looks blank.
- **Single-file publish breaks on macOS.** With ad-hoc codesigning,
  single-file bundles fail signature validation on embedded dylibs and are
  killed at launch. Ship the plain publish output inside the `.app` and
  `codesign --force --deep --sign -`. Gatekeeper still prompts (no Apple
  Developer ID); macOS Sequoia+ users approve via System Settings →
  Privacy & Security → "Open Anyway" (the old right-click → Open bypass was
  removed there), older macOS via right-click → Open. Terminal equivalent:
  `xattr -d com.apple.quarantine /Applications/ZaiChatRecovery.app`.
- **Compressed single-file broke Windows too** (SkiaSharp native load
  crashed at Avalonia setup on end-user machines while working on dev
  boxes) — plain-folder packaging everywhere now; the `--selftest` smoke
  probe force-loads the native graphics library, and CI runs it on all
  three OS runners before any upload.
- **A vertical StackPanel gives children infinite height**, so a ScrollViewer
  inside one never scrolls. Root layouts are Grids with star rows.
- **ListBox items must be the data objects** (with a `FuncDataTemplate`),
  not pre-built panels — otherwise `SelectedItem is T` never matches and
  clicks die silently.
- Cross-tool filename parity: C# `GetInvalidFileNameChars` keeps spaces,
  a Python sanitizer replaced them — normalize or you generate duplicate
  transcript files.
- Global exception handlers write `%TEMP%/zai-recovery-crash.log` — a WinExe
  crash is otherwise completely silent.
- **Design system: `Ui.cs`.** One palette, one type scale (H1 30 → Small 13,
  nothing smaller), one text-size setting. Muted is `#6E6E73`, not `#86868B` —
  the old gray was 3.4:1 on the canvas, below WCAG AA for small text. The
  setting (`%APPDATA%/ZaiChatRecovery/text-size.txt`: normal/large/largest)
  applies live: both windows compose in a `Render()` method that is re-run on
  the cycle button, and controls are persistent fields so selection, scroll
  and enabled states survive the rebuild.
- **Font:** Segoe UI is pinned on Windows only (present since Vista). macOS
  and Linux keep Avalonia's system default (SF Pro / the distro UI font) —
  overriding there risks missing-family tofu for no visual gain.
- **Re-parenting crash (2026-10-18, found by a user):** replacing window
  content only detaches the top of the outgoing tree; persistent controls
  stay children of panels inside the discarded tree, and re-adding them on
  the next `Render()` throws "already has a visual parent" - so ANY tab
  revisit crashed. Fix: `DetachHosted()` strips each hosted control from its
  outgoing parent before rebuilding (both windows). Regression-tested by
  `--ui-smoke`: renders every tab in several orders and exits non-zero on
  any exception (the bug only ever fired on the second visit).
- **App icon** is generated, not drawn by hand: a GDI+ script draws the
  blue-tile/white-check mark at 16–512 px (`assets/icon-src/`), then a tiny
  assembler packs PNG-in-ICO (`assets/app.ico`) and PNG-in-ICNS
  (`assets/app.icns`). Windows: `ApplicationIcon` + `WindowIcon` from the
  embedded AvaloniaResource; macOS/Linux get theirs wired in `release.yml`
  (CFBundleIconFile / ZaiChatRecovery.png + .desktop).
- **Main window = tab rail** (Recover / My chats / Backups / Settings since
  2026-12-13; Photos & files became the reader's repair strip and Dos and
  don'ts became the rail's `?` Help dialog — see §13). The reader is a
  `ReaderView` `UserControl` shared by the My chats tab and the
  `--open-reader` window; dialogs launched from inside it get their owner
  via `TopLevel.GetTopLevel(this)`. The Backups tab runs `--verify`
  automatically on first visit.

## 7. Command-line reference

Desktop app: `--selftest` (headless engine + graphics probe), `--brief-selftest`
(offline handoff-brief checks — no token scan, no network), `--check` (the
Recover tab's check button, headless — outcome in `%TEMP%/zai-check.txt`;
launch the .app with it to see what the *window* sees), `--save` (the Save
button, headless — the line the blocked screen's **Run from Terminal
instead** hands out; `--save --dry-run` checks and names the destination
without writing; result also in `%TEMP%/zai-save.txt`), `--signin-selftest`
(the sign-in window's machinery end to end against a temporary *headless*
browser; `--visible` opens a real window for six seconds; `--browser <name>`
tests that browser instead of the app's pick — run it once per browser that
is installed; report in `%TEMP%/zai-signin-selftest.txt` — see §15 and §20;
`--close-window` stands in for the user closing the window and requires that
it is noticed at once), `--ui-smoke` (renders every tab, then checks every
hero button by label — `%TEMP%/zai-uismoke.txt`), `--signin-dialog-smoke`
(the real sign-in dialog against a real browser window, closed as Cancel
does; with two browsers installed it also trades the open window for the
other's, as the pick menu does — §20), `--save-selftest` (offline: the save path
against the API's real shapes — §18), `--save-check <id prefix>` (the real
save path on one chat; counts only, nothing kept — §18); `--save` takes
`--no-window` to suppress the sign-in window (§17), `--open-reader
<folder>`, `--fetch-attachments <chat.json>`, `--restore <chat.json>`,
`--reopen-page <folder>` (build the reopen page for any backup folder,
headless — path is left in `%TEMP%/zai-reopenpage.txt`).

Python CLI: `--out DIR`, `--limit N`, `--token <jwt>`, `--open N` (after
saving, reopen the N newest chats in the default browser, one paced tab each),
`--brief <id|prefix|newest>` with `--depth brief|standard|full` (distill one
chat into a handoff brief, see §12).

## 8. CI

`.github/workflows/release.yml` builds on native runners per tag
(`v*`): windows-x64 zip, osx-arm64/osx-x64 `.app` zips (ditto, ad-hoc
signed), linux-x64 tarball (with `.desktop`), each smoke-tested before
upload, then attaches everything to the release. A macOS build from a
Windows PC is possible (IL + runtime packs from NuGet); the Mac runner
exists for codesigning, which has no substitute.

## 9. The incident, in brief

2026-10-16 ~19:35–19:55 US Pacific: after the `zchat.z.ai` frontend rollout,
the conversation sidebar rendered empty. Local sessions were invalidated and
the app's silent guest fallback made empty lists look like total loss.
Server data was intact throughout; the list API worked even while the UI
showed nothing. Direct `/c/<id>` URLs opened fine. All 23 conversations on
the affected account were recovered via the API the same evening, and the
"empty sidebar" class of failure has since repeated across providers
(ChatGPT, Gemini, Claude) — display bugs, not data loss, are the norm.

## 10. Dated snapshots (time travel)

Backups live under `Documents/Z.ai Backups/<yyyy-MM-dd HHmm>/`, immutable by
construction — the app only ever creates new snapshots, never edits old ones.
After each snapshot, a dedup pass replaces files byte-identical to the
previous snapshot with **hardlinks** (`CreateHardLink` / `link(2)`), so every
folder stays complete and independent while unchanged content costs no extra
space. Caveat learned in testing: an in-place edit of a hardlinked file
propagates to every snapshot sharing it — which is exactly why each snapshot
carries a `manifest.json` of per-file SHA-256 hashes and why "Check my
backups" (`--verify`) exists; it caught precisely that case during
development. The monthly reminder is a Task Scheduler job (Windows) or a
crontab line (macOS/Linux) running `--backup-reminder`; it opens the app with
a nudge and nothing is requested from z.ai until a button press (legacy
schedules that still pass `--auto-backup` get the same behavior — no headless
backup exists anymore). Caveat: on Linux, cron without a graphical session
can't open the window; the reminder is skipped, never a backup. Support flags:
`--manifest <snap>`, `--dedup <new> <prev>`, `--verify <root>`.

## 11. The reopen page (`reopen-chats.html`)

Every backup ships a self-contained HTML index that reopens each chat on the
website with one click — `https://chat.z.ai/c/<id>` still resolves while the
sidebar list is broken, which is the whole trick. Constraints that shaped it:

- **Popup-gesture rule:** browsers only allow `window.open` during a user
  gesture, so "Open the next 10 chats" fires all ten opens synchronously
  inside one click. Paced/delayed opens lose transient activation and get
  popup-blocked. Tabs the browser refuses (`window.open` returns null) are
  counted and explained in plain words ("that's its pop-up guard") instead
  of failing silently.
- **Login lives in the browser, not the tool:** the page never touches the
  JWT. It tells the user which account the browser should be signed in as;
  z.ai authenticates each tab itself. A login page just means: sign in,
  come back.
- **Union across snapshots:** the reader's "Open my chats on the website"
  button and `--reopen-page <folder>` build the page from EVERY dated
  snapshot — newest snapshot wins for title/date, and chats missing from
  the newest are tagged "only in your YYYY-MM-DD backup", so chats that
  disappeared from later backups are still one click away. On demand the
  page is written to a **temp copy**: dated snapshots are never modified.
- **Manifest exclusion:** `manifest.json` hashing skips `reopen-chats.html`
  on purpose. It is a regenerable index, not user data; covering it would
  make any later regeneration fail "Check my backups".
- **One design, two generators:** the Python CLI and C# `ReopenPage.cs`
  emit the same page — system fonts per OS (SF Pro / Segoe UI / Ubuntu /
  Noto Sans), 18px+ body text, 48px+ touch targets, everything HTML-escaped.
- **Related fix:** the reader's `OpenUrl` now branches per OS. Using
  `UseShellExecute` on a URL only opens a browser on Windows; on macOS/Linux
  it execs the URL as a program name and fails silently (this also affected
  the auto-open after restore and paste-continue).

## 12. Handoff briefs (token optimization, 2026-12-12)

Heavy users continuing a months-long conversation re-read the whole history
on every message. The **handoff brief** is the local, zero-token answer:
an extractive digest — no model, no network, nothing leaves the machine —
that seeds a *new* chat with a few thousand tokens instead of the entire
transcript. Implemented twice, byte-compatible in spirit: `BriefBuilder.cs`
(desktop) and `build_brief_markdown()` (Python `--brief`).

- **What is kept, and why:** user messages verbatim (they carry the intent
  and the decisions), the final assistant answer (where the work landed),
  code fences verbatim and never summarized (latest state preferred), an
  attachment manifest that *references* the copies already in the backup
  (re-uploading many files is the real token killer), and open threads —
  trailing user messages that never got a reply.
- **Depths:** `brief` (the above), `standard` (+ the 5 most recent
  assistant replies and the 10 most recent code-bearing ones, thinking
  collapsed to a one-line summary), `full` (everything, reference copy).
  Measured on the selftest's 401-message chat: ~3.4k / ~8.3k / ~82k tokens
  against a ~75.5k-token transcript.
- **Budgeted, never silent:** every size bound is disclosed inline —
  "…trimmed N chars — the full text is in the backup transcript", "the 10
  most recent of N blocks", "N earlier assistant replies are not shown".
  The "answers any question-ending turn" heuristic was explicitly rejected:
  real users end most turns with "?", which would keep nearly everything
  (caught by the brief selftest). Budgeted recency replaced it.
- **Estimates are honest:** the token count in the header covers the
  *assembled* brief including the preamble (what is actually pasted), not
  just the distilled body. chars/4 heuristic, same as the paste path.
- **Multi-chat:** the reader's "Pick several chats" merges related
  conversations into one brief with a per-chat section and a chat column
  in the manifest. Snapshots stay untouched — the dialog is editable text
  (WYSIWYG: what is in the box is what gets copied), saved via a file
  picker, never written into dated backups.
- **Guards:** `--brief-selftest` runs the builder offline over a synthetic
  chat at every depth (lighter-than-transcript contract, intent/fences/
  manifest/open-threads survival, budget disclosure, multi-chat merge).
  While wiring it, the UI smoke test also surfaced a **pre-existing NRE**:
  `TextBlock.Text` defaults to null in Avalonia, and the reader read
  `.Length` on it whenever the folder was not one of several dated
  snapshots (single python backup, `--open-reader`) — any such launch
  crashed. Now guarded with `IsNullOrEmpty`.

## 13. The calm screen (2026-12-13)

The app had grown wordy: six tabs, five reader buttons, two mode checkboxes,
and standing explanation copy on every screen. A screen that explains itself
everywhere teaches nothing. Rules now enforced in code:

- **One accent action per screen.** The reader's is `Brief`; `Open ↗` and `⋯`
  are quiet. `⋯` (a `DropDownButton` + `MenuFlyout` of `MenuItem`s — Avalonia
  has no `MenuFlyoutItem` type) absorbs paste / chat index / backup folder.
- **Search IS full-text.** No "search message text" checkbox: titles filter
  instantly, message text follows in a background scan (cached transcripts,
  generation counter retires stale scans). Multi-select mode was deleted
  too — merging chats happens where the decision belongs, via the brief
  dialog's **"Add another chat…"** picker (`AddChatsDialog`).
- **Hints explain once.** The reader's how-to line shows until the first
  success (open on site, brief, paste — `Tips.MarkSeen()`), then never
  again; Settings → Hints → "Show tips again" resets the flag file
  (`tips-seen.txt` beside the other settings).
- **State = chips, not sentences.** The 30-word privacy footer became a
  `🛡 read-only · runs on this Mac` chip with the full sentence as its
  tooltip; hero copy is verdict-first ("Your 23 chats are safe", one detail
  line); status lines are ≤8-word fragments prefixed ✓/⚠/⟳.
- **Repair surfaces where the problem is.** Photos & files tab was deleted;
  chats with expired links carry a `⚠ N missing` badge (`ChatSummary.Saved/
  MissingAtts`, counted during `ScanBackupFolder`'s existing parse) and the
  reader shows a one-line strip with a single "Update from website" verb
  that re-stamps the manifest, exactly as the old tab did.
- Tab rail 6 → 4 (Recover / My chats / Backups / Settings); Dos and don'ts
  lives in the `?` dialog (`TipsDialog`, tips list shared via `Tips.List`).
  `--ui-smoke` updated to walk the new tabs in several orders.

## 14. The dropped button (2026-12-13)

v2026.12.17 shipped a Recover screen with **no button at all**. A scripted
edit meant to add two new hero controls *replaced*
`heroStack.Children.Add(_primaryBtn)` instead of inserting beside it — the
one control the whole app depends on. `--ui-smoke` still reported OK: it
only asserted that rendering did not throw. Two rules came out of it:

- **A UI test must assert presence, not absence of exceptions.**
  `--ui-smoke` now switches to the Recover tab (the hero lives only there —
  the first version of the probe looked at the My chats tab and its
  "no parent" reading proved nothing) and checks, in the blocked,
  pasted-sign-in-rejected and welcome states, that every button the state
  promises is effectively visible with a real height, and that the others
  are hidden. It was confirmed **red on the broken code** before the fix
  went in.
- **Diff the removed lines of a scripted edit.** `git diff <old> <new> |
  grep '^-[^-]'` on v2026.12.17 showed exactly one casualty.

### Ad-hoc signing: every build is a new app to the permission system

The release is ad-hoc signed, so its designated requirement is
`cdhash H"…"` — a fingerprint of that exact build (2026.12.16 and
2026.12.17 have different ones). macOS ties a permission grant to that
requirement, so **a grant does not carry over to the next build**: after
every update the user is blocked again and must allow access again. The
per-build re-grant was not observed directly (it needs the user's
password); the differing identities were.

The **Run from Terminal instead** route sidesteps it: the app hands the
user one line (`Recovery.TerminalCommand()` → `"<app>/Contents/MacOS/
ZaiChatRecovery" --save`) and never drives Terminal itself — having the
app script Terminal would borrow Terminal's permission behind the
system's back. Run by the user, the read happens under Terminal's own
permission, which survives app updates. `--save` is the headless twin of
the Save button; `--save --dry-run` is safe to test with, since a real
save writes an account's chats to disk.

The **Sign in** window (§15) sidesteps it with one button and needs no
permission at all, which is why it is now the primary route.

## 15. The sign-in window (2026-12-13)

**The problem.** Since v2026.12.18 the Recover screen no longer lies about
why it found nothing: it says *"This Mac is keeping Brave's sign-in private"*.
But what it offered next was not a way forward. The user granted Full Disk
Access — and the next build was blocked again, because of the ad-hoc signing
in §14: to the permission system every build is a new app. Paste-sign-in
needs the developer console; Run-from-Terminal needs Terminal. None of the
three is "press one button".

**What was asked.** "How would you support users by automatically copying
`localStorage.token` from the browser console?"

**Why not literally that.** An app cannot type into the user's own browser
window, and should not try:

- *Scripting the user's browser* (AppleScript, synthesized keystrokes) needs
  an Accessibility or Automation grant — the same class of permission that is
  already failing — and it takes the keyboard while the user may be typing a
  password.
- *Remote-debugging the user's own instance* is what infostealers do, and
  Chromium has closed it: Chrome 136 and later ignore
  `--remote-debugging-port` when started on the default profile. On macOS
  the profile folder is TCC-protected on top of that.
- *Reading the profile from disk* is the path that is blocked in the first
  place.

**What it does instead** (`SignInBrowser.cs`, `SignInDialog.cs`,
`AllowAccessDialog.cs`): open a second, *temporary* browser instance that
belongs to this app alone, let the user sign in there, and read the sign-in
from that instance.

1. `FindBrowser()` — Brave, Chrome, Edge or Chromium (macOS: `/Applications`
   and `~/Applications`; Windows: the three `Program Files` / `LOCALAPPDATA`
   locations; Linux: `PATH`). The one whose data folder exists is preferred —
   an existence check, nothing is read.
   Since 2026-12-25: Firefox too, and the browser is the user's pick, else the
   system's default — §20.
2. Launch with `--remote-debugging-port=<free loopback port>
   --user-data-dir=<temp>/zai-signin-<guid> --no-first-run
   --no-default-browser-check --window-size=1100,820 https://chat.z.ai/`.
   On macOS through LaunchServices (`open -n -a <bundle> --args …`), so the
   window comes to the front as its own app and `-n` guarantees a new
   instance, never the user's. `--enable-automation` is deliberately **not**
   passed.
3. Poll `GET /json/version` until the channel is up (30 s), then
   `GET /json/list` once a second. For every target of type `page` whose URL
   is on `https://chat.z.ai`, open its `webSocketDebuggerUrl` with
   `ClientWebSocket` — which sends no `Origin` header, the only kind of
   client the browser accepts — and `Runtime.evaluate` the single expression
   `localStorage.token || ''`.
4. The first read throws `SecurityError: Failed to read the 'localStorage'
   property` while the document is still initializing, then comes `''`, then
   the site's own **guest** session. That guest must not be accepted: a
   guest's chat list is empty, which would read as total loss. `Classify()`
   decodes the JWT payload locally — `None` (not JWT-shaped), `Guest`
   (`guest-…`), `Account` — and only `Account` ends the wait.
5. `finally`: `Browser.close` on the browser-level socket, wait for the
   channel to go away, then delete the temporary profile (with retries, for
   files still being released). Nothing is ever killed that this app did not
   start.

**Boundaries, on purpose.**

- Only pages on `https://chat.z.ai` are evaluated: exact host — not a
  look-alike, not a page that merely mentions it, and not the login provider
  (the user spends a while on `accounts.google.com` mid sign-in; that page is
  never touched). `IsChatZaiPage` has a table test.
- Exactly one expression is ever evaluated.
- Nothing from the user's everyday browser profile is read: that instance has
  no channel, and the temporary one starts out empty.
- The password goes into chat.z.ai's own page in a real browser, never into
  the app. The sign-in lives in memory for the session (`Recovery.Token`),
  goes to chat.z.ai alone (host-scoped auth, §2), and the temporary profile —
  which would otherwise leave a second copy of the session on disk — is
  deleted.

**Gotchas met while building it.**

- *Closing the window does not quit the browser.* On macOS a Chromium browser
  keeps running with no windows, so "the channel disappeared" never fires. A
  closed sign-in window shows up as **zero page targets** instead; both are
  reported as "The browser window was closed before you signed in."
- *A shared counter that could never reach its threshold.* v2026.12.19
  counted both cases with one counter that the valid-list path reset on
  every pass, so the zero-page check (`>= 3`) was unreachable: a closed
  window would have been reported only when the 15 minutes ran out. Found by
  a cold read *after* the tag was pushed, not by a test - the dialog smoke
  closes the *dialog*, never the *browser window*. Fixed in v2026.12.20 with
  a counter of its own, and `--signin-selftest --close-window` now stands in
  for the user closing the window: confirmed **red** on the released logic
  ("only noticed when the time ran out") and green after the fix, headless
  and visible.
- *Reply shape.* `Runtime.evaluate` answers
  `{"result":{"result":{"type":"string","value":"…"}}}` — a "remote object".
  The first version took `result.result` for the string itself, so every read
  came back "unreadable". The self-test caught it on its very first run (25
  of 25 reads); the raw reply made the shape obvious in one look.
- *Tabs.* `Page.bringToFront` is sent once, in case a first-run welcome tab
  opened over the sign-in page (not seen with Brave 159, but cheap). If
  chat.z.ai was never shown at all within 12 s, it is opened with
  `PUT /json/new?https://chat.z.ai/` — only then: a chat.z.ai page that *was*
  there and is now somewhere else is the user mid sign-in, and is left alone.

**Where it appears.**

| Screen | Before | Now, when a Chromium browser is installed |
|---|---|---|
| Browser data blocked | Open Privacy & Security · Check again · Paste sign-in instead · Run from Terminal instead | **Sign in** · Check again · Allow access in Settings instead · Run from Terminal instead |
| No working sign-in | Try again | **Sign in** · Check again |
| Sign-in rejected | Check again · Paste sign-in again | **Sign in again** · Paste sign-in instead |
| "This account has no chats" | Try again | **Use another account** · Check again |
| Any other verdict | — | unchanged, plus a quiet **Use another account** |
| Reader, **Update from website**, no readable sign-in | a sentence: "log in to chat.z.ai in your browser, then try again" | the button itself becomes **Sign in**; it goes back to Update once a sign-in worked |

Without a browser the old layouts are unchanged (Safari has no such channel;
Firefox does since 2026-12-25, §20; paste and Terminal remain). A sign-in the user made on purpose
(`manualSignIn`) hides the "also saved on this computer…" and blocked-browser
hints: that account was chosen, not found.

**Tests.**

- `--signin-selftest` — the offline boundary table first, then the real
  thing: find the browser, start a temporary headless instance, read the real
  chat.z.ai page, refuse its guest session, stand in for the login by writing
  a synthetic sign-in for `selftest@example.invalid` **into that page** (never
  sent to chat.z.ai), and require that the change is detected — then that the
  channel is closed and the profile is gone. `--signin-selftest --visible`
  opens a real window for six seconds and only proves it opens and closes by
  itself. `--signin-selftest --close-window` stands in for the user closing
  the window before signing in, and requires that this is noticed at once
  (not when the time runs out) and that the browser still goes away.
- `--signin-dialog-smoke` — the real dialog against a real browser window,
  closed programmatically exactly as Cancel does: needs the live status line,
  no token, and a removed profile. It is the only test of cancel-on-close.
- `--ui-smoke` compares every hero button **by label**, in nine states, twice
  (with and without a pretend browser), because presence alone does not catch
  a mis-wired action, and then exercises the reader's repair strip both ways:
  the button must read Sign in, that press must ask for a sign-in, and a
  cancelled or refused one must not start an update. Mutation-checked on the
  real code before release: a dropped `heroStack.Children.Add(_primaryBtn)`
  → "not on screen" in every state; a wrong label → "shows 'Sign In',
  expected 'Sign in'"; a wrong quiet link → caught; a strip click that no
  longer asks → `asked=0 updates=2`. (A detached control still reports
  `IsEffectivelyVisible == true`; its zero height is what gives it away.)

**Verified** on macOS 27.2.1 / Brave 159 / Chrome 158 / Apple Silicon, in a
signed bundle launched through LaunchServices: headless and visible
self-tests, the dialog smoke, the UI smoke, `--check`, `--save --dry-run`.

**The first hop of the login, probed without logging in** (throwaway headless
profiles, no credentials): chat.z.ai → *Log in* → a dialog offering
*Continue with Google / Email / Github*; *Continue with Google* redirects the
**same tab** to `accounts.google.com` with
`redirect_uri=https://chat.z.ai/oauth/google/callback`. Identical in Brave
159 and Chrome 158, so (a) Brave Shields do not block the sign-in on a fresh
profile, and (b) the user comes back to the exact host this app reads —
which is why the host list stayed at `chat.z.ai` alone. The same-tab
redirect is also why a chat.z.ai page that "went elsewhere" has to be read
as *user mid sign-in*, not as a closed window.

**Not verified.** The real Google sign-in — everything after the browser
reaches `accounts.google.com` (it needs a human and an account). The Windows
and Linux launch paths (a direct `Process.Start`; by inspection only). And
how endpoint-protection products on Windows judge "an unsigned app starts a
browser with a debugging port" — the same *shape* as infostealer behavior,
though here on an empty temporary profile with nothing to steal. If that
ever shows up as a false positive, the paste and Terminal routes are
unaffected.

## 16. The dead-looking check (2026-12-13, same day)

With Full Disk Access granted to the previous build, the user pressed
Check on v2026.12.20 - and read the button as broken. The check had in
fact run and finished in under a second: the grant belongs to the exact
build it was given to (§14), so the new build was refused, and the
blocked card re-rendered itself bit for bit identical. A check that
changes nothing must still be visibly a check:

- **Every finished check stamps the line under the hero** with what it
  hit: `checked 10:57 · still blocked by macOS`, `· the site is
  limiting check-ins`, `· no answer from chat.z.ai`, `· no working
  sign-in found`, `· error`. Success keeps the plain persisted stamp -
  the persisted file still means "last success"; the in-session line is
  for the here and now.
- **The blocked screen names the re-grant trap after an update.** A
  `last-version.txt` in the app's settings folder remembers the previous
  version; when it differs from the running one, the blocked screen adds
  one sentence: "Allowed access for an earlier version? Every update
  needs it again - or just press Sign in once, which never does."
- Both are asserted by `--ui-smoke` (now twelve states), and each was
  mutation-checked **red** before release: a stamp that never sets →
  "status line: MISSING"; a removed nudge → "update nudge: MISSING".

Two test-robustness notes from the same day: chat.z.ai served its first
readable page load anywhere between 4 s and >90 s during a slow spell,
which false-failed the headless self-test's 25 s bound (users were never
affected - their limit is 15 minutes); the bounds are now 60 s
(standard) and 90 s (close-window). And a test-driver lesson, twice in
one day: zsh does not word-split `$mode`, so `open --args $mode` handed
the app the two flags as ONE argument, matched no flag, and quietly
opened a normal window - the app did exactly what its argument contract
says; the stack sample (idle in Avalonia's run loop, not in the
self-test) was the tell.

## 17. The Terminal save finishes its own job (2026-12-13, same day)

The user granted Full Disk Access, then ran the handed-out Terminal line
and got NOT SAVED - because **a Terminal run of this binary is attributed
to the terminal, not to this app**: the grant on the app can never help
that line, the switch that matters is on Terminal (§14's trap, second
face). The old failure message was wrong twice for this context: it
never named *which* app to allow, and it pointed at the app's Sign in
button - whose sign-in lives in that process and never reaches the
Terminal run.

- **`--save` now opens the sign-in window itself** when browser-storage
  discovery fails with a sign-in-shaped outcome (blocked, none found,
  none working - not rate-limited or unreachable, where a window would
  just sit there). One line of warning, then the window; sign in once
  and the save continues exactly as if the sign-in had been read from
  disk. The Terminal route is permission-free end to end. `--no-window`
  suppresses the fallback (tests, scripting); closing the window still
  ends in an honest NOT SAVED. Verified live: window opens at chat.z.ai,
  closed underneath a running dry-run → "The browser window was closed
  before you signed in." → NOT SAVED, profile removed, nothing written.
- **The failure message names the right app.** `TERM_PROGRAM` (Apple
  Terminal / iTerm2 / VS Code / Warp / Ghostty, else a generic phrase)
  identifies the terminal; the message says the line runs under *its*
  permission, that granting ZaiChatRecovery does nothing for it, and
  prints the Full Disk Access pane one-liner:
  `open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"`.
  `--check` gets the same suffix. `open --env TERM_PROGRAM=…` verified
  the wording in a genuinely blocked run.
- **Discovery lines stream** to the terminal as they happen; they used
  to be buffered and appear after "SAVED:" (seen in the user's real 60-
  chat run).

Residual: the success path of the window fallback (sign-in captured →
save continues) is the same glue the ordinary save uses, but was not
end-to-end tested with a *real* login for the terminal context - only
the cancel path and the storage-discovery path were.

## 18. Backups without replies (2026-12-13, same day)

The user opened a saved chat and saw a few sentences. Not a reader
problem. Measured on the backup itself (counts only), **all 59 chats held
exactly one message, a USER prompt** - no answers, no reasoning, no tool
calls, no attachments, in both snapshots of that day. "SAVED: 59 chats"
had been reporting files written, not conversations saved.

**Root cause.** A port bug that no test could see. The Python CLI reads a
message's blocks at `content_detail.content_blocks`. The desktop port
stored each batch reply on the node under a name the API does not use
(`content_detail_v`) and handed the WHOLE OBJECT to `RenderBlocks`, which
expects the block ARRAY inside it. It found nothing. A prompt survived
only because the first prompt's text sits on the tree node itself; a
reply has no node text, so the `continue` on "all parts empty" dropped it
- and every later prompt with it. The reader's loader for CLI-made
backups read the right key all along, which is part of why this hid:
nothing ever ran the desktop save path against realistically shaped data.

**The fix** (`Recovery.ReadMessage` - one reader for both formats and for
the save): blocks from `content_detail.content_blocks` (a bare array on
the node is still accepted: the shape the port had assumed); text falls
back to the node's `content`, then to the batch reply's; attachments from
the batch reply's `files`. Schema bumped to `zai-recovery/3`, which also
keeps each reply's `tool_calls` in full (name, arguments, results).

**Four more latent bugs, in attachment code that had never executed.**
Each was found by the new self-test or by the first live run, in this
order:

1. `ExtensionOf` crashed on a plain file name - it treated `spec.pdf` as
   a URI and asked for a path component, which .NET refuses for a
   relative URI.
2. Resolving the site-relative URL against the API base gave
   `…/api/v1/api/v1/files/…`: the URL is already rooted at `/api/v1`, so
   it resolves against the ORIGIN.
3. `Uri.TryCreate("/api/v1/files/x", UriKind.Absolute)` returns **true**
   on .NET - as a `file:///…` URI. "Is it absolute?" is the wrong
   question; `IsHttpUrl` asks the right one.
4. `files[].url` is the file's RECORD (`/api/v1/files/{id}`, ~600 bytes
   of JSON), not the file. The first live run reported "8 attachments,
   5,036 bytes" for a chat whose PDF alone is 95,889 bytes. The file is at
   `{url}/content` - and as a permanent guard, **every download is checked
   against the size the website states** (`files[].size`). A mismatch is
   recorded as MISSING, never stored as saved.

**Dealing honestly with the reply-less backups already on disk.**
`BackupReader` counts assistant replies per chat; a chat with messages and
no reply is `Replyless`. Then:

- the Recover verdict (now a pure function, `BackupVerdict`) says "59
  chats saved without their replies" instead of "Backup is up to date",
  with **Save all my chats** as the action;
- the reader's repair strip names it, and **Update from website** fetches
  those chats whole (it already refused to overwrite a backup with an
  empty reply);
- a chat that renders zero messages counts as FAILED, not saved; and the
  save hero says "59 of 60 chats saved" when something failed, instead of
  "59 chats saved" (the 60th had timed out in the user's real run).

**Tests.**

- `--save-selftest` (offline): synthetic replies whose key names are
  copied verbatim from the API, through the REAL parse-and-write code
  (network stood in), read back through the REAL reader. **Red on the
  shipped parser** - it reproduced the incident exactly ("1 messages
  written, 1 read back [USER]", "0 attachments") - then green. It also
  covers the legacy bare-array shape, an empty assistant turn, a later
  prompt, a tool call kept in full, attachment URLs ending in `/content`,
  the stored size equal to the declared one, and a wrong-size download
  coming out missing. Mutation-checked: with the `/content` rule and the
  size guard removed, it reports the record URL, a 12-byte "PDF", and the
  wrong file written to disk.
- `--ui-smoke` checks `BackupVerdict` and the strip text with real
  numbers.
- `--save-check <id prefix>`: the real save path on ONE real chat into a
  temporary folder - counts only, folder deleted. For bug reports.

**Verified live** (the user's own account; counts only; nothing kept): a
single-turn chat that had been saved as 1 message / 3,618 chars comes out
as 2 messages / 5,108 chars of text and 7,270 of reasoning. The
28-message chat that had timed out comes out as 27 messages (14 prompts,
13 replies, one empty generation skipped) / 116,638 chars of text and
235,730 of reasoning / 2 tool-using replies / 8 attachments at 3,982,611
bytes - exactly the size the website declares.

**Not verified:** a full re-save of the account through the app (the
user's to run; these checks wrote nothing of theirs). Branches other than
the current one are not saved, by design: the website shows one branch.

**The Python CLI** had two smaller cousins of the same bug, fixed with the
same reader (`message_parts`): later prompts were dropped from its
transcript and briefs, and its brief's file list could not see `files`.

## 19. What the first full 60-chat save surfaced (2026-12-13, same day)

Running v2026.12.23 across all 60 real chats (856 messages, 57 saved files)
left two quiet data-loss gaps and two usability bugs — each invisible until
a full account save was audited:

- **Active branch via `chat.history.currentId` (34 messages dropped in one
  real chat).** `Linearize` walked `children[^1]` by JSON object iteration
  order and ignored `chat.history.currentId`. On a 65-node conversation
  (`44d8cb43`) whose active leaf was NOT on the last-listed child branch,
  the save followed an abandoned 28-message branch instead of the active
  62-message one. Both `Engine.Linearize` and Python `linearize` now trace
  `currentId → parentId → root` and reverse whenever `currentId` resolves in
  `messages`, falling back to the last-child walk only when `currentId` is
  absent.
- **URL-less attachments (`id` only — 4 of 61 real files falsely marked
  missing).** Uploaded `.zip` and `.HEIC` files arrived in `files[]` with
  `url: null` and no `file.meta.cdn_url`, carrying only `id` / `file.id`.
  `FilesOf` (and Python `file_extracts`) recorded all 4 (12.3 MB) as
  "missing / expired", even though `GET /api/v1/files/{id}/content` served
  all 4 with HTTP 200 at their exact declared byte sizes. `FilesOf` now
  falls back `url → file.meta.cdn_url → /api/v1/files/{id}/content` (and
  `size → file.meta.size`, `files → node.files`), and `ApiDownloadAsync`
  retries 429s with bounded backoff (2–10 s, up to 3 attempts) like
  `ApiSendAsync`.
- **"Update from website" zeroed timestamps.** `RefetchChatAsync` built a
  synthetic `meta` with only `id` and `title`, writing `updated_at: 0` into
  the repaired chat's JSON and sorting it to the bottom of the reader list.
  `BuildMetaFromDetail` now copies `created_at`, `updated_at`, and `title`
  from `GET /chats/{id}`.
- **macOS `open` broke on paths with spaces.** The default backup directory
  (`~/Documents/Z.ai Backups/<yyyy-MM-dd HHmm>`) contains spaces; passing a
  single argument string to `Process.Start("open", …)` split the path on
  whitespace so **Open**, **Show in folder**, and **Open backup folder**
  failed silently on macOS. All OS opener calls now use `ProcessStartInfo`
  with `ArgumentList` and `/usr/bin/open` on macOS.

Regression tests for `currentId` branching, url-less `id`-only files, and
`BuildMetaFromDetail` were added to `--save-selftest` and
`test_python_fixes.py` — confirmed **red** before the fix and green after.

## 20. More browsers for the sign-in window (2026-12-25)

**What was asked.** "Currently, only Brave is being used when logging in to
the z.ai chats; how would you support users with Safari, Firefox and Chrome?"

**What was true.** Three different things, not one:

| | Saved sign-in scan | Sign-in window |
|---|---|---|
| Chrome | worked | worked, but Brave outranked it |
| Firefox | worked (`webappsstore.sqlite`, §1) | not offered — Firefox is not a Chromium browser |
| Safari | not scanned (until §21, the same day) | not offered |

`FindBrowser()` ranked Brave first whenever Brave was installed, and its
"preferred" test (a browser whose data folder exists) was a fixed order in
disguise: every browser that has ever run has a data folder. A machine with
only Safari and Firefox, or only Safari, had no Sign in button at all, and
its paste-sign-in dialog told the user to press Option-Command-I, which does
nothing in Safari until its developer features are switched on.

**What changed.**

1. **Which browser** (`SignInBrowser.FindBrowser`): the browser the user
   picked last time; else the system's default browser when it is one of
   ours; else a fixed order (Brave, Chrome, Edge, Chromium, Firefox). The
   default is asked of the system itself — LaunchServices on macOS
   (`LSCopyDefaultApplicationURLForURL`), the https association on Windows
   (`AssocQueryString`), `xdg-mime` on Linux — so no file of anyone's is read
   to learn it. The sign-in dialog now says which browser opened and offers
   **Use a different browser** when more than one can host the window. A
   pick trades the open window for that browser's in the same dialog and is
   remembered (`sign-in-browser.txt`, in the app's settings folder). The
   choice itself is a pure function (`Choose`), so the self-test checks every
   rule with pretend browsers.
2. **Firefox over WebDriver BiDi** (`SignInFirefox.cs`). Firefox has no
   DevTools protocol any more: Mozilla switched CDP off by default in
   Firefox 129 and reports it "fully gone" in 141. Its remote agent — the
   same `--remote-debugging-port` — now speaks only BiDi: one WebSocket at
   `ws://127.0.0.1:<port>/session` (`/json/version` and `/json/list` are
   404). The capture loop is unchanged, because it never knew what it was
   talking to: list the open tabs (`browsingContext.getTree`), read the one
   expression in one of them (`script.evaluate`; `awaitPromise` is
   required), put it in front once (`browsingContext.activate`), close
   (`browser.close`).
3. **Safari: honest words, not a window.** No automation route lets the user
   type into Safari: `safaridriver`'s windows are covered by a "glass pane"
   that catches mouse and keyboard input (Apple's own documentation), and a
   window the user cannot type into cannot host a sign-in. Safari was still
   not in the scan (§1) at that point — §21, the same day, changed that — and
   a Mac with only Safari still has no Sign in button. What Safari users got
   here is paste steps that work in Safari.
4. **Paste steps per browser** (`PasteSignInDialog.Steps`): the console is
   in a different place in each. Safari: Settings > Advanced > "Show features
   for web developers" (once), then Option-Command-C. Firefox:
   Option-Command-K on a Mac, F12 elsewhere. Chromium: Option-Command-J /
   F12. An unknown browser gets the old generic keys.

**In the code.** The capture loop, its boundaries and its self-test are
written once against `ISignInChannel` (`SignInChannel.cs`) — start, list
pages, bring to front, evaluate, close a page, open a tab, close — with one
implementation per protocol: `ChromiumSignIn` (the DevTools code of §15,
moved unchanged) and `FirefoxSignIn` (BiDi). A third engine would be a third
implementation; the loop would not know.

**Probed before anything was written** (Firefox 162.0.2, macOS 27.3.1, Apple
Silicon; throwaway profiles, no credentials):

- **Firefox must be started through LaunchServices on macOS** (`open -n -a
  Firefox.app --args …`, as Chromium already is). Executing its binary
  directly made it exit at once with "Could not find profile folder" — on a
  Mac where Firefox had never run, inside a sandbox and outside one. After
  Firefox has run once, a direct start works too. The app never starts it
  directly on macOS.
- `--no-remote --profile <dir> --remote-debugging-port <port> <url>` is
  enough. A stock fresh profile opens exactly one tab (headless and headed
  both): no onboarding tabs to silence, so no `user.js`.
- The remote agent answers in under a second and accepts .NET's client as it
  is (no Origin header, loopback Host): no `--remote-allow-hosts` needed.
- **Closing the last tab is a no-op.** `browsingContext.close` on Firefox's
  only tab answers `success` and changes nothing — on chat.z.ai and on
  `about:blank` alike.
- **`browser.close` quits Firefox**: 0.3 s after the client hangs up, and
  within 12 s even when the client does not. (A first probe said otherwise —
  "still running 20 s later" — because it had ended its session and opened a
  second one before asking. The app never does that. A mutation run that
  should have turned red and stayed green is what caught the wrong
  conclusion.)
- The page sees `navigator.webdriver === true`: the remote agent always runs
  Firefox in automation mode. There is no switch to leave out, as with
  Chromium's `--enable-automation`.

**Gotchas met while building it.**

- *Reply shape, again.* §15 has one for DevTools; BiDi has its own:
  `{type:"success", result:{type:"success", realm, result:{type,value}}}`.
  The outer type says the command went through, the inner type says the
  evaluation returned; the value is one level further in. The first version
  read it one level too high and every read came back "unreadable" — 59 of
  59 in the self-test, which prints Firefox's last replies (values redacted)
  when it fails.
- *Ending a Firefox this app did not start as a child.* On macOS the browser
  is launched through `open`, so there is no handle. It is found by the one
  thing only that instance carries — its temporary profile's name, a fresh
  guid, on its command line (`pgrep -f`). That is a safety net: with
  `browser.close` working, there is nothing for it to end.
- *A snap Firefox cannot see `/tmp`* (Ubuntu's default). Its temporary
  profile goes under `~/snap/firefox/common/` instead.

**A crash that was already there.** The release build's own `--selftest`
exited 3 on the first Mac here that had Firefox on it:
`BrowserMatrix.FirefoxStorage` listed `…/Firefox/Profiles` with no guard, and
on a Mac that keeps Firefox's data private (the same protection as §1) that
threw `UnauthorizedAccessException` out of `FindTokenCandidates` — so the
check ended as a generic "Couldn't check just now" instead of *This Mac is
keeping Firefox's sign-in private*. The Chromium listing has had its guard
since v2026.12.16; Firefox never did, and nobody noticed because no Mac that
ran the tests had Firefox installed. Fixed in both scanners (C# and Python),
and `--selftest` — which CI runs on all three OSes — now reproduces it with a
folder of its own that nobody may list.

**Tests.**

- `--signin-selftest` runs once per browser: `--browser Firefox` names the
  one to test; without it, the app's pick. Each run needs that browser on
  the machine.
- For Firefox, "the user closed the window" is stood in for by the browser
  quitting (`browser.close`), because closing the last tab does nothing; it
  must be noticed at once, like the Chromium case. On Windows and Linux that
  is literally what closing the last window does. On macOS a closed window
  should show as an empty tab list, which the loop already handles from
  Chromium — that reading is by inspection.
- `--selftest` starts with the discovery guard above: red on the old listing,
  green with the fix.
- The offline half of the self-test also checks the browser choice (with
  pretend browsers, a Mac's usual "Safari is the default" state included),
  the Linux desktop ids, and the paste steps for Safari, Firefox, an unknown
  browser, Mac and Windows.
- `--signin-dialog-smoke` now trades the open window for the second
  browser's while the dialog is up — the pick menu's own action — and needs
  the new window live and both windows gone afterwards.
- **Mutation-checked on the real code**, each red before the restore: the
  system's default ignored ("the system's default browser was not followed;
  Chrome lost to Brave"); Safari given the generic keys ("paste steps for
  Safari on mac do not fit it"); a pick that does not trade the window
  ("switched=False", profile left); a Firefox ended by neither
  `browser.close` nor the net ("the browser process was left behind"). And
  green on purpose: with `browser.close` removed, the net alone ends it.

**Verified** (macOS 27.3.1 / Brave 159 / Firefox 162 / Apple Silicon, default
browser Safari), from the build folder: headless, visible and `--close-window`
self-tests on both browsers, the dialog smoke with the switch, `--ui-smoke`,
`--brief-selftest`, `--save-selftest`. And again from an ad-hoc signed bundle
launched through LaunchServices: the headless and `--close-window` self-tests
on both browsers, the dialog smoke and `--ui-smoke`.

**Not verified.** Windows and Linux: the Firefox launch by handle, the https
association lookup, `xdg-mime` and the snap profile folder are by inspection
only. A real sign-in in the Firefox window (it needs a human and an account),
Google's in particular. Firefox's own "controlled by automated test software"
bar: the page reports automation mode, but nobody here has seen the bar. Any
other Firefox version than 162. (Safari's store for the scan: §21, written
the same day.)

## 21. Safari in the scan (2026-12-25, same day)

**What was asked.** "Approve to implement the Safari support."

**What was true.** §20 left Safari out of the scan for one reason: nobody had
looked inside Safari's store, and on the Mac here macOS would not let anyone
— not the apps this was built from, not the app. That had not changed by the
time of the approval: every Safari folder still answered "Operation not
permitted". So the format was learned from WebKit itself instead. A throwaway
tool of our own — a `WKWebView` on a persistent data store, compiled from the
Command Line Tools, its window off-screen — loaded chat.z.ai and wrote one
key. Same engine, same macOS, and a store that belongs to nobody. The app's
own scanner was then run on the file it wrote.

**What Safari's store looks like** (macOS 27.3.1, from that store):

- Not `https_chat.z.ai_0.localstorage`, the name every path guess had
  assumed. A sandboxed Safari (macOS 14 and later) keeps it at
  `~/Library/Containers/com.apple.Safari/Data/Library/WebKit/WebsiteData/Default/<hash>/<hash>/LocalStorage/localstorage.sqlite3`,
  next to an `origin` file naming the site. The probe's own store had exactly
  this shape; Safari's container is known to have the `WebsiteData/Default`
  folder and a `WebsiteData/LocalStorage` one, where older WebKits kept
  per-site files — and is unreadable beyond that.
- `origin` names the site twice — the page's own origin and its top-level
  site — each as byte count, flag, protocol, byte count, flag, host, port
  (`00` for the default port, `01` and two bytes for any other):
  `05 00 00 00 | 01 | https | 09 00 00 00 | 01 | chat.z.ai | 00`.
- One table, `ItemTable(key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB NOT
  NULL ON CONFLICT FAIL)`, database encoding UTF-8. Values are UTF-16LE blobs
  with no marker byte: the 278-character guest sign-in was a 556-byte blob
  starting `65 00 79 00`.
- **Everything was in the `-wal` sidecar.** The main file was 4 KB (the empty
  table); the sidecar, 53 KB, held all 20 rows.

**Two things the scan got wrong until now.**

1. **UTF-16 from byte 0 only.** SQLite puts text wherever a page has room, and
   in that real sidecar the sign-in sat on an *odd* byte. A UTF-16LE decode
   from byte 0 found nothing; from byte 1 it found the sign-in five times (one
   per WAL frame). The scan as it was would have read exactly the right file
   and reported "no sign-in". Both scanners now decode UTF-16 from byte 0
   **and** byte 1 — for every browser, since Firefox's `webappsstore.sqlite`
   has the same property.
2. **Which store is chat.z.ai's.** Every other site's store sits next to it.
   The app reads each folder's `origin` file (about 50 bytes) and opens a
   store only when **both** records are `https://chat.z.ai` on its default
   port. Both, because in every store seen the two records were equal, so
   which of them is the page's own origin is not known — and a store that
   names chat.z.ai only as *another* page's top-level site belongs to that
   other page. Its sign-in is not chat.z.ai's to send. (WebKit wrote no
   persistent store at all for a page that stored inside another site's
   frame.) This is the one browser where the app opens a single site's store:
   the Chromium scan reads every site's localStorage in a profile, because
   LevelDB keeps them in one file.

**What changed.** `BrowserMatrix.SafariStorage` in C#, `safari_stores()` in
`recover_zai_chats.py`: the files of chat.z.ai's Safari store —
`localstorage.sqlite3` and its `-wal`, and the per-site files of older
systems, `https_chat.z.ai_0.localstorage` — under the three roots a Mac may
have (the container, `~/Library/WebKit/com.apple.Safari/WebsiteData` from
before the sandbox, and the oldest, `~/Library/Safari/LocalStorage`). A folder
the OS keeps private is reported as "Safari" in `BlockedBrowsers` /
`ACCESS_BLOCKED`, at the top and one level down, never thrown — the §20 guard,
now for the third browser. The files are read as bytes and never opened with
SQLite: a reader could checkpoint the sidecar, and this app changes nothing.
Where a message names Safari it now points at **Full Disk Access** (the hero,
the Settings dialog, the Terminal hint, the self-test's line, Python's hint):
Files & Folders does not release Safari's data.

**Gotchas met while building it.**

- *The range operator binds looser than minus.* `origin[h - 10..h - 5]` is
  `h - (10..h) - 5`. The compiler said so; parentheses.
- *The first origin check was one byte off* — length and flag in the wrong
  order. The self-test's fixture caught it on its first run (the hash-folder
  store "not found"), before anything ran against a real file.
- *The Python walk did not descend.* `os.listdir` returns names, and each was
  tested as a path from the working directory. The same fixture, run in
  Python, caught it; the C# walk had been right.
- *The fixture's first version could not see two classes of bug* — the
  protocol of the second record, and a block one level down. Two mutations
  stayed green. The fixture grew both cases; then all eleven were red.

**Tests.**

- `--selftest` builds a store the way WebKit built the real one — hash
  folders, `origin` files, rows on an odd byte in the sidecar — plus three
  look-alike sites (`evil.example`, `notchat.z.ai`, `chat.z.ai.example.com`),
  each holding a decoy sign-in, and requires exactly chat.z.ai's three files
  and its two sign-ins. The origin check on its own, for shapes this machine
  will never have: a port, a subdomain, plain http (in either record), chat.z.ai
  as another page's top-level site, chat.z.ai under another site, a truncated
  file.
- The discovery guard now covers Safari too, at the top and one level down.
- **Mutation-checked, each red before the restore:** the odd-byte pass off;
  the top-level site not checked; the protocol of either record not checked; a
  non-default port passing; the sidecar not collected; a block not reported in
  the walk; a block not reported at the root; the legacy name loose; the hash
  folders not walked.
- **The real file.** The app's own `ScanFile`, on the sidecar WebKit wrote,
  through a hook that existed for one run and was removed: five candidates, one
  distinct token, 278 characters, a guest's — what the page itself reported.
  Nothing in the main file, and nothing for a second probe's store (a local
  test page on a port).
- Python: the same fixture, the same look-alikes, both blocked levels, and the
  real file — all pass.

**Verified** (macOS 27.3.1): `--selftest` from the build folder and from an
ad-hoc signed bundle launched through LaunchServices both end with "ACCESS
BLOCKED by the OS for: Brave, Firefox, Safari" — the block is *seen* in the
real launch context, not skipped. The Python scan on the same Mac reports
`['Brave', 'Firefox', 'Safari']`.

**Not verified.**

- **A read of a real Safari store.** No app here may read one. That Safari's
  files have the probe's layout is an inference: same WebKit, same macOS, and
  a container with the two folders that layout needs. The older layouts are
  accepted by inspection only.
- **That Full Disk Access releases it.** Nobody has granted it here. That
  Files & Folders does not is an observation: the app is prompted for other
  browsers' folders and never for Safari's.
- Which `origin` record is the page's own. The both-records rule makes that
  moot until a store with two different records is seen on disk.
- Whether a given Safari has a chat.z.ai store at all.

## 22. Pure-Swift native macOS 26+ Vault (`macos-app/`, 2026-12-25)

**Scope.** Alongside `desktop-app/` (Avalonia, Win/macOS 11+/Linux) and
`recover_zai_chats.py`, `macos-app/` adds a **zero-dependency, pure-Swift 6
native macOS 26+ app** (`ZaiChatRecovery-macos26-arm64.zip`, ~1.3 MB zipped,
built directly with Command Line Tools via `macos-app/build-app.sh`):

- **Apple HIG 3-pane workspace + Inspector (`⌥⌘I`):** `NavigationSplitView`
  with source-list sidebar, multi-select session list, selectable transcript
  with monospace code cards, Spacebar Quick Look, `< 1/2 >` regeneration branch
  switcher, and right-hand **Files · History · Info** inspector.
- **Safari & default-browser login (ad-hoc signed, zero Apple certificate):**
  (1) in-app macOS 26 SwiftUI `WebView`/`WebPage` on
  `WKWebsiteDataStore.nonPersistent()`, (2) streamlined Guided Full Disk Access
  sheet (`/Applications` + `AppTranslocation` guard, direct
  `?Privacy_AllFiles` deep-link, draggable `.app` bundle pill, 1 s live
  readability polling, 1-click Relaunch), (3) isolated Chromium CDP / Firefox
  WebDriver BiDi channels via `URLSessionWebSocketTask` (including Arc &
  Vivaldi), and (4) Guided Paste with live JWT classification.
- **SQLite DAG, versioning & Calendar Time Travel (`VaultStore.swift`):**
  Imports existing `Documents/Z.ai Backups/<yyyy-MM-dd HHmm>/` chronologically
  into `library.sqlite` (WAL mode), keeping the full message-tree DAG,
  computing per-sync `chat_revisions` diffs (*title renamed, messages added/edited,
  branch regenerated, attachments saved/healed/expired, peer reviews*), and
  supporting both *Conversations on This Day* (message timestamps) and *Vault
  State As of Day* (point-in-time revision reconstruction).
- **Hybrid Search & Online/Offline Attachments:** SQLite `FTS5` (`BM25` across
  titles, turns, code, `PDFKit` text, and `Vision` image OCR) fused via RRF
  with on-device `NLEmbedding` + `Accelerate` (`vDSP`) cosine similarity;
  cross-snapshot attachment self-healing via POSIX hardlinks (`link()`).
- **Cherry-Pick Workbench, Multimodal Photos/PDFs, Peer Review & Provenance:**
  One-click `+ Pick` across messages, code blocks, photos (`.heic`/`.png`/`.jpg`
  normalized to `≤1568px` JPEG + OCR), and PDFs (native PDF documents for
  Claude & Gemini, rendered page snapshots + `PDFKit` text for OpenAI/GLM-4V/Ollama,
  and extracted text for macOS 26 `FoundationModels` on-device AI). Every
  synthesized or peer-reviewed reply records a `ResponseProvenance` manifest
  (`provenance_json`) mapping `[S#]` / `[F#]` / `[R1]` tags to clickable source
  popovers and color-coded provider badges (`CryptoKit` AES-GCM stores optional
  API keys locally to avoid ad-hoc Keychain `-34018` entitlement errors).
- **Multi-Display Screen Portion & Multi-Camera Capture (`CaptureMedia.swift`):**
  One-click system crosshair across any connected Mac display (`⇧⌘2`), single-window
  snap, per-display `ScreenCaptureKit` preview & region selector (`⌥⌘2`), clipboard
  image paste (`⇧⌘V`), live Multi-Camera Studio (`⌥⌘C`, `AVCaptureDevice.DiscoverySession`
  across `.builtInWideAngleCamera`, `.continuityCamera`, `.deskViewCamera`, and
  `.external` USB/UVC devices with hot-plug refresh & 3s timer), plus CoreGraphics
  post-capture crop, rotation, horizontal flip, and red-box highlight callouts.
- **Native macOS Voice & Phone Pairing (`VoiceEngine.swift`):** `AVAudioEngine`
  voice-processing echo cancellation + RMS barge-in + on-device
  `SFSpeechRecognizer` + `AVSpeechSynthesizer`, plus `CoreImage` X25519 QR
  pairing & PSTN bridge configuration.

**Gotcha met while building it (Command Line Tools on `MacOSX27.3.sdk`).**
In `MacOSX27.3.sdk`, `SwiftUI.@State` was re-declared as
`#externalMacro(module: "SwiftUIMacros", type: "StateMacro")`, while Command
Line Tools ships `libObservationMacros.dylib` and `libSwiftMacros.dylib` under
`/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/` — **not**
`libSwiftUIMacros.dylib`. Solved with a 15-line `@propertyWrapper struct
ViewState<Value>: DynamicProperty` backed by `@StateObject`, so `swift build`
succeeds cleanly on Command Line Tools without full `Xcode.app`.

**Gotcha 2 (`NSJSONSerialization` Objective-C `SIGABRT` on `zai-recovery/3` tool calls, fixed in `2026.12.25.3`).**
`VaultStore.importChatJSONFile` called `try? JSONSerialization.data(withJSONObject:)`
on `tc["arguments"]` and `tc["results"]` while indexing existing `Documents/Z.ai Backups`
on startup. In real `zai-recovery/3` backups written by `desktop-app`,
`arguments` is a JSON `String` (`"{\"query\":\"...\"}"`) and `results` can be
JSON `null` (`NSNull`). Rather than returning an `NSError` that `try?` can
catch, `+[NSJSONSerialization dataWithJSONObject:options:error:]` throws an
uncatchable Objective-C `NSInvalidArgumentException` (`abort()`) whenever the
top-level value is not an `NSArray`/`NSDictionary` (or contains a bridged Swift
`Optional.none as Any`). Replaced all `JSONSerialization.data(withJSONObject:)`
calls with `SafeJSON.stringifyFragment` and `SafeJSON.encode` (`Models.swift`),
which handle `String`/`NSNull`/`NSNumber`/bridged-optionals and verify
`JSONSerialization.isValidJSONObject` first; `--selftest` now exercises
`importExistingBackupsIfNeeded()` against both `zai-recovery/3` and tree backups
containing string, `null`, and numeric tool payloads.

**Verified** (`./macos-app/build-app.sh 2026.12.25.3`, macOS 27.3.1 / Swift
6.4.4, zero warnings): all 10 `--selftest` checks, `ditto` zip roundtrip
`codesign --verify --deep --strict`, and LaunchServices bundle execution.

## 23. Windows `.NET 10` & Ubuntu `GTK 4 / Libadwaita` Feature Parity (`2026-12-25`)

**Scope.** Brought both `desktop-app/` (`.NET 10` for Windows 10/11 & Linux) and
`linux-app/zai_chat_vault_gtk.py` (native Ubuntu 26.04+ GNOME `GTK 4` +
`Libadwaita`) to full schema and feature parity with `macos-app/`:

- **Shared `library.sqlite` & `Documents/Z.ai Backups` schema (`VaultStore.cs`,
  `zai_chat_vault_gtk.py`):** Identical `sessions`, `message_nodes` (with
  `provenance_json` and full DAG `parent_id`/`children_json`), `chat_revisions`
  per-sync diffs, `attachments` cross-snapshot self-healing, `messages_fts`
  (`FTS5` BM25), and 256-dim L2-normalized `message_embeddings` with RRF hybrid
  search, plus two-mode Calendar Time Travel (*On This Day* & *Vault State As
  of Day*) and built-in zero-dependency PDF `FlateDecode` (`ZLibStream`/`zlib`)
  text extraction.
- **Compression, Cherry-Pick, Multimodal AI, Peer Review & Provenance
  (`VaultAiAndProvenance.cs`, `VaultDialogs.cs`):** 3-level plain-language
  conversation compression with near-duplicate code draft collapsing, `SkiaSharp`
  photo normalization (`<= 1568px` JPEG base64) + PDF base64, Cherry-Pick
  Workbench (`[S#]` / `[F#]`), multi-provider dispatch (`Local Ollama`, `Z.ai
  GLM`, `Claude`, `ChatGPT`, `Gemini`, `Custom`, `chat.z.ai Web`), independent
  Second-Opinion peer review (`[R1]`), and `ProvenanceAttributionControl` with
  clickable source chips and claim attributions (`AES-256-GCM` secret store).
- **Screen Portion, Multi-Camera, Crop/Red-Highlight & Voice
  (`CaptureAndVoice.cs`, `zai_chat_vault_gtk.py`):** Windows Win32 GDI +
  `ms-screenclip:` Snipping & Linux Wayland/X11 (`gnome-screenshot`, `spectacle`,
  `grim`/`slurp`), Windows PnP/DirectShow/Camera Roll & Linux `V4L2`/PipeWire
  `gst-launch-1.0`/`ffmpeg` camera capture, `SkiaSharp` interactive crop / 90°
  rotate / mirror flip / red callout box editor (`ImageCropMarkupDialog`), and
  Windows `System.Speech` / Linux `spd-say` voice + `SkiaSharp` QR phone pairing.
- **Verified (`VaultSelfTest.cs` & `linux-app/zai_chat_vault_gtk.py --selftest`):**
  Both test suites run automatically during `./scripts/local-ci-release.sh` and
  `.github/workflows/release.yml` alongside `--selftest`, `--save-selftest`,
  `--brief-selftest`, and `--ui-smoke`.

## 24. Left-Panel Calendar, 2-Option Gemini + 3-Way Sync, Bidirectional ZCode & Vault Concierge (`2026-12-25`)

Implemented across `macos-app/` (Pure Swift 6), `desktop-app/` (`.NET 10`), and
`linux-app/zai_chat_vault_gtk.py` (`GTK 4 + Libadwaita`):

- **Left-Panel Inline Calendar Below Search Bar:** Moved Calendar Time Travel
  directly underneath the sidebar search field (`SidebarInlineCalendarView` on
  macOS, `SidebarInlineCalendarControl` on `.NET 10`, `Gtk.Calendar` on Ubuntu),
  marking active days with dots and offering inline `On Day` / `Vault As-Of`
  switching plus 1-click `All Days` reset.
- **Streamlined Google Gemini Setup & 3-Way Chat Sync (`GeminiIntegration.swift`,
  `ZCodeGeminiAndConcierge.cs`):** Replaced the dead-end missing-key error with
  `PendingGeminiContinuation` (`code 4011` / `MissingGeminiKeyException`) that
  opens `GeminiHubSheet`/`GeminiHubDialog` offering **(A)** 2-click free Google
  AI Studio key setup with live clipboard `AIza[0-9A-Za-z\-_]{33,45}` detection
  and auto-continuation, and **(B)** zero-key Signed-In Gemini Web companion
  (`WKWebView` on macOS, browser/clipboard companion on Windows/Linux) with
  1-click prompt injection and reply capture with `[S#]`/`[F#]` provenance.
  Added all 3 Gemini chat sync paths: live Web thread sync, in-memory Google
  Takeout `.zip`/HTML/JSON importer (with sibling media extraction), and
  `My Drive/Google AI Studio` `chunkedPrompt` sync (preserving `isThought`
  reasoning and inline media).
- **Bidirectional ZCode Import & `.zcodetransfer` Export (`ZCodeIntegration.swift`,
  `ZCodeGeminiAndConcierge.cs`):** Reads live `~/.zcode` (`v2/tasks-index.sqlite`
  + `cli/db/db.sqlite`) safely while ZCode is open via SQLite Online Backup API
  (`sqlite3_backup_init` / `BackupDatabase` / `sqlite3.Connection.backup`) with
  `file:...?immutable=1` fallback when ZCode quit without `-shm`. Imports and
  exports `zcode-export` v1 `.zcodetransfer` archives (verifying SHA-256s in
  `manifest.json`), mapping `projects` + `project_roots` to sidebar ZCode
  Projects, recursive `session` + `sess_subagent_…` trees, `todo` checklists,
  and session artifacts (`cli/{artifacts,exec,agents,sessions}/<sid>`,
  `v2/sessions/`) while strictly blocking secrets (`credentials.json`,
  `provider_config.json`, `certs/`, `bot-*.json`, `.env*`, SSH keys).
- **In-App Vault Concierge (`ConciergeEngine.swift`, `ZCodeGeminiAndConcierge.cs`):**
  Added Guide Mode (*"Show Me →"* spotlight actions) and an explicit user-toggled
  **Drive App for Me** switch backed by a typed `ConciergeAction` bus, 3-tier
  safety gate (Green read/navigate, Amber reversible, Red confirmation gate for
  external AI sends), 1-click `ConciergeUndoSnapshot` stack, and spoken replies.



