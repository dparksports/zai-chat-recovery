# Z.ai Chat Recovery

![Z.ai Chat Recovery](assets/banner.svg)

**Your chat list looks empty. Take a breath — your chats are almost certainly still there.**

Sometimes the chat.z.ai website stops showing your conversation list (it happened to many people on October 16, 2026). It looks like everything was deleted. It almost never is. The chats are still on the website's computers — only the list stopped showing.

This free, open-source app checks that for you, saves every conversation to your computer, and puts every chat one click away again.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## What do I do?

![Three steps](assets/steps.svg)

1. **Download** the app for your computer from [Releases](../../releases) (see the table below).
2. **Press "Recover my chats."** The app looks for the sign-in your browser already saved (Chrome, Edge, Brave, Firefox, or Safari on a Mac) and tells you in plain words what it finds — like *"Your 23 chats are safe."*
3. **Press "Save all my chats."** Everything is copied into a dated folder on your computer: readable pages, the direct links to each chat, and a safe full-fidelity copy.

That's it. One big button at a time.

Everything lives behind four plain-word tabs on the left:

| Tab | What it does |
|---|---|
| **Recover** | Check, then save — one button at a time |
| **My chats** | Read, search, handoff briefs; missing files flagged and re-downloadable |
| **Backups** | Proves every saved file is intact |
| **Settings** | Bigger text, a monthly reminder, technical details |

Calm advice for the bad day lives behind the **"? Dos and don'ts"** button at the bottom of the rail.

> **One thing first:** make sure you've logged in to [chat.z.ai](https://chat.z.ai) in your browser at least once on this computer. Your chats live in that account — the app uses that saved sign-in to reach them.

## Downloads

| File | For |
|---|---|
| `ZaiChatRecovery-macos26-arm64.zip` | **Native macOS 26+ app (Pure Swift, ~1.3 MB)** — Apple HIG 3-pane offline vault, Safari WebKit & Guided Full Disk Access login, per-chat version history & Calendar time travel, hybrid keyword + semantic search, cherry-picking across chats with photos & PDFs, multi-AI follow-ups & peer review, and native Mac voice conversations |
| `ZaiChatRecovery-mac-arm64.zip` | Mac with Apple chip on older macOS (11–15) — see "Mac: how to open it the first time" below |
| `ZaiChatRecovery-mac-x64.zip` | Intel Mac — same one-time open step below |
| `ZaiChatRecovery-windows-x64.zip` | Windows 10/11 — unzip, open the folder, run `ZaiChatRecovery.exe` |
| `ZaiChatRecovery-linux-x64.tar.gz` | Linux |
| `recover_zai_chats.py` (in this repository) | For people who like terminals: one Python file, no installs |

**Windows note:** Windows may show a blue "protected your PC" screen because the app isn't from a big company. Click **More info → Run anyway**. (The app is open source — anyone can read exactly what it does.)

## Mac: how to open it the first time

The Mac blocks apps it doesn't recognize, including this one — that's Gatekeeper doing its job. You only have to do this **once**; after that, the app opens like any other.

**Step 1 — unzip and try to open it once.** Unzip the download, and double-click `ZaiChatRecovery.app`. Your Mac will say it can't be opened ("from an unidentified developer"). That's expected — this step makes your Mac record the app so you can approve it next.

**Step 2 — open System Settings.** Click the Apple menu (top-left corner of the screen) → **System Settings** → **Privacy & Security**.

**Step 3 — scroll down and click "Open Anyway".** Near the bottom you'll see a message about "ZaiChatRecovery" being blocked, with an **Open Anyway** button. Click it, enter your password or use Touch ID if asked, and the app opens.

**If your Mac is older** (macOS Ventura or earlier): instead of Steps 2–3, just **right-click** (or Control-click) the app in Finder → **Open** → click **Open** in the window that appears.

**If "Open Anyway" doesn't appear:** make sure you did Step 1 first (the button only shows up after the Mac has blocked the app once), then close and reopen System Settings.

### One more thing on newer macOS: the browser's saved sign-in is private

Recent macOS keeps each app's data private from other apps, so the app may not be allowed to read the sign-in your browser already saved for chat.z.ai. If it says *"This Mac is keeping Brave's sign-in private"*:

**Easiest — press Sign in.** A browser window opens at chat.z.ai. Sign in there once, with the account whose chats you want. The app notices by itself, closes the window, and carries on. Nothing to change in Settings, and it works the same after every update. The window opens in your Mac's default browser when that is Brave, Chrome, Edge or Firefox, and otherwise in the first of those the app finds. **Use a different browser** in the sign-in dialog picks another, and the app remembers your pick.

Other ways:

- **Allow access in Settings instead** — a one-time OK for this app to read the sign-in your browser already saved (it reads nothing else there and changes nothing). Keep **ZaiChatRecovery in the Applications folder**, press the button, and under **Files & Folders** switch on **ZaiChatRecovery** (not listed? add it under **Full Disk Access**). Quit and reopen the app, then press **Check again**.
- **Paste sign-in instead** — the app walks you through copying the sign-in out of your browser yourself. It is used for that session only, never saved, and sent to chat.z.ai only. The steps are written for your browser — Safari's included (it needs its developer features switched on first).
- **Run from Terminal instead** — the app gives you one line to paste into Terminal. If the OS keeps the saved sign-in from that run, a browser window opens right there: sign in to chat.z.ai once and the save continues by itself (no permission needed at all). Or allow **Terminal** under Full Disk Access and the saved sign-in is used directly. Either way, chats are saved to Documents/Z.ai Backups — reopen the app to read them under "My chats".

**After updating the app, allow access again.** macOS identifies each build of this app by its exact contents, so it treats a new version as a new app — the switch you turned on applies only to the version you turned it on for. That is why **Sign in** is the easiest: it needs no switch at all. The other two routes don't depend on it either.

## If you're worried right now

![Do and don't](assets/do-dont-tips.svg)

The short version: **save first, don't fix later.** Don't log out, don't clear anything, don't delete chats in a panic — those steps are how a display problem turns into a real loss. The chat links (`chat.z.ai/c/…`) still open even while the list is empty; save them first.

## Every chat, one click away

![Reopen page](assets/reopen-page.svg)

Every backup includes a page called **`reopen-chats.html`** — double-click it any time. It lists every chat with an **Open** button, so each conversation is one click away **even while the website's chat list looks empty**. "Open the next 10 chats" opens them in order and counts along.

The same page lives behind the **"Open chats in browser"** button in the reader — that version lists every chat from **every** backup you've ever made, and marks chats that only exist in older backups. Terminal folks: `python recover_zai_chats.py --open 10` reopens the 10 newest right away.

## Reading your saved chats

![Viewer](assets/viewer.svg)

Open the **"My chats"** tab and every conversation is there in a clean list. Search finds chats by name *and* by what was said inside them — click one, and read it like a chat, with any photos or files shown right where they appeared.

**To open a chat on the website, straight from this tab:** double-click it in the list (or use "Open ↗"). It opens in your browser, on the chat itself — no extra steps.

> **Backed up with a version before v2026.12.23?** Those versions saved your prompts but not the replies, so chats read as a few sentences in your own words. The app now notices: the Recover tab says how many chats need saving again, and **My chats** offers **"Update from website"**. Either one fills in the replies and their files — nothing already saved is lost.

## Photos & files

Photos and files inside your chats are saved with your backups — but their links on the z.ai website **expire**, so files in a backup can go missing over time. In **"My chats"**, any chat with missing files carries a small **"⚠ N missing"** badge, and a quiet strip at the top of the tab names the problem — missing files, or chats saved without their replies by an earlier version — with one button, **"Update from website"**, that fetches what is missing into your newest backup (older ones stay untouched) and re-checks its integrity list afterwards so "Backups" stays green. Every file is checked against the size the website states for it, so a wrong or damaged download is reported as missing — never stored as saved. If the app can't read a saved sign-in, that same button becomes **Sign in** instead — press it, sign in once in the window that opens, and the update carries on.

## Starting fresh without losing the thread (handoff briefs)

Long conversations are expensive to continue: every new message re-reads the whole history. The **"Create handoff brief"** button in the reader distills a chat — locally, for free — into a compact digest you paste into a *new* chat:

- Everything **you** asked and decided, verbatim
- The final answer where the work landed, and the most recent code
- A **files table** that points at the copies already in your backup — reference them instead of re-uploading, and only drag in the few that still matter
- **Still open** — questions you asked that never got an answer

The preview shows the size before anything is copied (a 75,000-token transcript typically distills to ~3,000), the text stays editable so you can prune, and three depths — **Brief / Standard / Full** — trade size for completeness. Nothing is ever cut silently: the brief says so inline whenever it trims. To merge related conversations, open the brief and use **"Add another chat…"**.

Terminal version: `python recover_zai_chats.py --brief newest` (or an id prefix, with `--depth brief|standard|full`) writes `brief-<id>.md`.

## Bringing a chat back

- **Brief** — the token-light way (see above): a local digest of the conversation for starting a new chat. Nothing is written to your account.
- **Continue by paste** (in the reader's ⋯ menu) — copies the whole conversation so you can paste it into a new chat on the website and keep going. Nothing is written to your account. This is the complete-but-heavy path.

(Putting a chat back on the website as a new conversation will return soon — we've removed that button for now while we make it clearer.)

## Never lose them again: dated backups

Every time you save, the app creates a **new backup folder with the date on it** — like `Z.ai Backups/2026-10-18 2030`. Older backups are never touched or changed, so you can always go back to any day.

- **"Remind me on the first of each month"** (in Settings) — one checkbox, and on the first of each month the app opens itself with a nudge to back up. It never contacts the website until you press a button — no reminders to set, nothing to remember.
- **"Check the website now"** — back from a trip? This button (the Recover tab's main button, once you have a backup) compares the website with your newest backup and tells you in plain words how many chats aren't saved yet. It asks only when you press it, and shows when you last asked.
- **Unchanged chats cost nothing.** If a chat is the same as last month, the two backups share it quietly under the hood — you still see complete, independent folders for every date.
- **"Check my backups"** — its own tab. It re-checks every file in every dated backup against its built-in integrity list and tells you in plain words: *"All 100 files across 2 backups verified — everything is intact."* It runs by itself the first time you look. If anything ever gets damaged or deleted, it names the file and the date it can be recovered from.
- **Go back in time.** In the reader, the **Backup date** picker shows every saved date. Pick an older one to see your chats exactly as they were that day — and everything works there too: reading, copying, handoff briefs.

## If the letters feel small

Settings → **Text size** makes the whole app bigger — Normal, Large, or Largest — and remembers your choice. Big, calm text is the point: this app is built for a bad day, not for a resume.

## Common questions

| What you see | What to do |
|---|---|
| "Sign in first" / "Sign in again" | Press **Sign in**. A browser window opens at chat.z.ai — sign in there once and the app notices by itself. If the app names accounts it found, none of them still work. |
| A browser window opened when I pressed Sign in | That is the sign-in window. Sign in to chat.z.ai there with the account whose chats you want; the app reads the sign-in itself and closes the window. It runs on a temporary browser profile that is deleted afterwards — your own browser is not touched. It opens in your default browser when that is Brave, Chrome, Edge or Firefox; for another, press **Use a different browser** in that dialog — the app remembers your pick. |
| I only have Safari | If you are signed in to chat.z.ai in Safari, the app can use that sign-in once macOS lets it read Safari's store: press **Allow access in Settings instead**, and add **ZaiChatRecovery** under Privacy & Security → **Full Disk Access** (the only switch that releases Safari's data), quit and reopen the app, then press Check again. The sign-in window itself needs Brave, Chrome, Edge, Chromium or Firefox; without one, press **Paste sign-in instead** — its steps are written for Safari — or **Run from Terminal instead**. |
| "The browser window was closed before you signed in" | The sign-in window was closed (or 15 minutes passed). Press **Sign in** again and keep that window open until the app says it is signed in. |
| "This account has no chats" / wrong account | Press **Use another account** and sign in with the other one. Google and email sign-ins can be different accounts, and the app uses your **newest** saved sign-in — check the email it shows. |
| "This Mac is keeping Brave's sign-in private" | Not a sign-in problem — macOS privacy protection. Press **Sign in** (a browser window opens; sign in once, no settings to change). Or press **Allow access in Settings instead**: Privacy & Security → Files & Folders → switch on ZaiChatRecovery, quit and reopen the app. If the message names **Safari**, add it under **Full Disk Access** instead — Files & Folders never releases Safari's data. Allowed access before an update? Every update needs the switch again — or just press Sign in, which never does. |
| "I pressed Check and nothing seemed to happen" | The line under the button stamps every finished check — "checked 10:57 · still blocked by macOS" means it ran and macOS refused the read again (a grant given to an older build dies with that build). |
| A chat shows only my own messages — no replies | The backup was made by an earlier version that could not save replies (fixed in v2026.12.23). Press **Save all my chats**, or in My chats **Update from website**. The app also tells you on its own: "N chats saved without their replies". |
| "Run from Terminal instead" | The app shows one line. Press **Copy the line**, then **Open Terminal**, paste it, press Return. If a browser window opens, sign in to chat.z.ai there once — the save continues by itself. If macOS asks Terminal for permission instead, Allow. Reopen the app to read the chats under "My chats". |
| "NOT SAVED" in Terminal | If a browser window opened, sign in there once and the save continues (that window is the sign-in). If it says the OS would not let it read the sign-in: that Terminal line runs under **Terminal's** permission — switch on Terminal (not ZaiChatRecovery) under Privacy & Security → Full Disk Access and run the line again, or just use the browser window. The message prints a one-line command that opens the right pane. |
| "limiting check-ins" | You pressed a few times in a row — the website rate-limits. The app stops early, backs off, and tells you; wait a minute, then press Try again. While it checks, the line under the button shows what it's doing. |
| "Couldn't check just now" (generic) | Look at Settings → Technical details: the `ERROR:` line names the real cause. If it mentions macOS permissions, grant the app Full Disk Access and retry. The app scans **all** browsers regardless of which is the system default. |
| Mac says the app can't be opened | Follow **"Mac: how to open it the first time"** above — you approve the app once in Privacy & Security, then it opens normally. |
| Where did my chats go? | Almost always: nowhere. It's a website display problem. This app proves it in ten seconds. |
| A chat tab asked me to sign in | The browser you opened the page in wasn't signed in to chat.z.ai. Sign in there as the same account, then press the chat's Open button again. |

## Your privacy, in one sentence

Everything happens on your computer; the app only ever talks to chat.z.ai when you press a button, only ever reads (except the one restore button you explicitly approve), and your sign-in never leaves your machine.

The **Sign in** window is a real browser window. Your password goes into chat.z.ai's own page there, never into this app; the app only reads the sign-in that page then holds, keeps it in memory for the session, and deletes the temporary browser profile it opened. It can be a Brave, Chrome, Edge, Chromium or Firefox window. Firefox opens it in its automation mode — the page can see that the browser is being driven; nothing of your own Firefox is read or changed.

When the app looks for a saved sign-in, Safari is the one browser where it opens **chat.z.ai's store and no other**: every other site's store is a folder named by a hash, and of each the app reads only the few bytes that say which site it is.

## For developers and tinkerers

The Python one-liner works everywhere with no installs:

```
python recover_zai_chats.py            # find token, recover all chats
python recover_zai_chats.py --open 10  # also reopen the 10 newest in your browser
python recover_zai_chats.py --brief newest   # distill the newest chat into a
                                             # handoff brief (token-light new start)
```

How it all actually works — the session-token discovery, the API, the backup formats, the restore endpoint, the reopen page's popup-gesture rules, the sign-in window, and every engineering gotcha we hit — is documented in **[TECHNICAL_NOTES.md](TECHNICAL_NOTES.md)**.

Two more checks of the desktop app, for when a backup looks wrong:

```
/Applications/ZaiChatRecovery.app/Contents/MacOS/ZaiChatRecovery --save-selftest        # offline: the save path against the API's real shapes
/Applications/ZaiChatRecovery.app/Contents/MacOS/ZaiChatRecovery --save-check 1a2b3c4d   # one REAL chat, by id prefix: counts only
```

`--save-check` runs exactly what Save does for that one chat, in a temporary folder that is deleted afterwards. It prints how many prompts and replies were written, how much text and reasoning, and how many files were downloaded and whether their sizes match the website's — never a word of the chat. Paste that output with a bug report.

The desktop app can check itself (nothing is saved by any of these): `--selftest`, `--brief-selftest`, `--ui-smoke`, or `--signin-selftest`, which opens a temporary *headless* browser and runs the sign-in machinery end to end (add `--visible` to watch the window, `--close-window` to check that a closed window is noticed, or `--browser Firefox` to test that browser instead of the one the app would pick — once per browser you have installed). Launch it the way you normally launch the app, so the test sees what you see:

```
open -n -W -a ZaiChatRecovery --args --signin-selftest   # report: $TMPDIR/zai-signin-selftest.txt
/Applications/ZaiChatRecovery.app/Contents/MacOS/ZaiChatRecovery --signin-selftest   # same, printed in Terminal
```

The cross-platform **desktop app** lives in `desktop-app/` (Avalonia, .NET 10). The repository also keeps the original Windows-only WinForms app from v1.0.0 under `windows-app/` — it is superseded by the desktop app and no longer ships in releases.

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
