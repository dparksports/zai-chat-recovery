# Z.ai Chat Vault & Recovery

![Z.ai Chat Vault & Recovery Overview](assets/hero-vault-overview.svg)

**Did your `chat.z.ai` sidebar suddenly look empty? Did an old photo or PDF link stop working? Or do you wish all your AI conversations lived safely on your own computer — searchable, visual, and ready to answer follow-up questions anytime?**

Take a breath: when `chat.z.ai` hides your conversation list, your chats are almost never gone — only the website's sidebar stopped showing them.

**Z.ai Chat Vault & Recovery** is a free, open-source app built for everyday, non-technical people first. It rescues and backs up every conversation and file onto your computer, keeps track of every version and date, lets you capture any part of your screen or any camera in one click, combines pieces across different chats to ask *any* AI service (with a second opinion from another AI!), and lets you talk to your chats out loud on your Mac or phone.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

---

## Everyday Pain Points — And How This App Eases Every One

![Eight Everyday AI Pain Points and How the Vault Eases Them](assets/pain-points-relief.svg)

Jump straight to what you need right now:

| What you're running into | How we make it effortless |
|---|---|
| **"My chat list looks empty — did I lose everything?"** | [Emergency Do's & Don'ts + 1-Click Offline Rescue](#1-if-your-chat-list-looks-empty-right-now-save-first) |
| **"Which download is for my Mac, Windows PC, or Linux box?"** | [Downloads — Native Pure Swift on Mac, `.NET` on Windows, Linux & Python](#2-download-for-your-computer) |
| **"macOS blocked the app, or won't see my Safari sign-in!"** | [Calm Mac Setup + Default Browser & Guided Safari Login](#3-smooth-setup--sign-in-with-any-browser-including-safari) |
| **"My uploaded PDFs & photos broke when links expired!"** | [Online & Offline Attachment Tracking + Self-Healing](#4-keep-every-photo-pdf--file-safe-offline) |
| **"I have 100+ chats — what changed, and what did I ask last Tuesday?"** | [Version History, Calendar Time Travel & Meaning Search](#5-version-history-calendar-time-travel--search-by-meaning) |
| **"This conversation got huge, slow, and expensive to continue!"** | [Plain-Language Conversation Compression (Pages, Not Jargon)](#6-shrink-long-conversations-in-one-click-without-losing-decisions) |
| **"The facts I need span 4 chats & 2 PDFs — and can I trust one AI?"** | [Cherry-Pick Workbench, Second Opinion & `[S1]`/`[F1]` Provenance](#7-cherry-pick-any-pieces-ask-any-ai--get-a-second-opinion-with-provenance) |
| **"Typing out what's on my monitor or paper bill takes forever!"** | [Screenshot Any Display Portion (`⇧⌘2`) & Snap Any Camera (`⌥⌘C`)](#8-point-snap-or-speak-any-display-any-camera--macphone-voice) |
| **"I'd rather talk out loud — at my desk or away on my phone."** | [Hands-Free Mac Voice + Free Phone QR & Optional Phone Call](#talk-out-loud--natively-on-your-mac-or-from-your-phone) |
| **"Gemini asked for an API key — or I want all my Gemini chats too!"** | [2-Click Free Key OR Zero-Key Gemini Web + 3-Way Gemini Sync (`⇧⌘G`)](#9-google-gemini-in-2-clicks-or-zero-key-web-sync--zcode-projects--vault-concierge) |
| **"I also want my ZCode projects, tasks & attached files in my Vault!"** | [1-Click ZCode Import (While Open) & `.zcodetransfer` Export (`⇧⌘Z`)](#9-google-gemini-in-2-clicks-or-zero-key-web-sync--zcode-projects--vault-concierge) |
| **"Just show me how — or drive the app for me!"** | [Vault Concierge: Guide Mode + User-Enabled *Drive App for Me* (`⇧⌘/`)](#9-google-gemini-in-2-clicks-or-zero-key-web-sync--zcode-projects--vault-concierge) |

---

## 1. If Your Chat List Looks Empty Right Now: Save First!

![What to Do and Not Do When the Chat List Goes Empty](assets/do-dont-tips.svg)

When a website glitch hides your chat list, the biggest danger is **panicking and clearing your browser or logging out** — which throws away the saved sign-in that proves who you are.

1. **Don't log out, don't clear browser data, and don't run "cleaner" apps yet.**
2. **Download and open Z.ai Chat Vault** below, then click **Sync Chats** (or **Recover my chats**).
3. In seconds, the app checks your account safely (read-only — it never deletes or alters anything online), copies every conversation and attachment to `Documents/Z.ai Backups`, and builds a one-click **`reopen-chats.html`** page so you can still open any conversation on `chat.z.ai` even while the sidebar is blank.

---

## 2. Download for Your Computer

Grab the file for your computer from [**Releases**](../../releases):

| Download File | Best For | Built With |
|---|---|---|
| **`ZaiChatRecovery-macos26-arm64.zip`** | **Mac (Apple Silicon, macOS 26+)** — Apple HIG 3-pane workspace, Safari & default-browser login, multi-display screen capture (`⇧⌘2`), multi-camera studio (`⌥⌘C`), version diffs, Calendar Time Travel, hybrid meaning search, Cherry-Pick Workbench, Second-Opinion peer review with `[S1]`/`[F1]` provenance, On-Device Mac AI, and native Mac/Phone voice | **100% Pure Swift** (~1.6 MB, zero external packages, no paid Apple certificate needed) |
| **`ZaiChatRecovery-windows-x64.zip`** | **Windows 10 / 11** — Full SQLite Vault parity: version diffs, Calendar Time Travel, hybrid FTS5 + semantic search, plain-language compression, Cherry-Pick Workbench, Second-Opinion peer review with `[S1]`/`[F1]` provenance, Win32/Snipping screen capture, multi-camera & SkiaSharp crop/red-highlight, and Windows SAPI Voice + Phone QR *(unzip and run `ZaiChatRecovery.exe`; click **More info → Run anyway** if SmartScreen prompts)* | **Native `.NET 10`** (`Microsoft.Data.Sqlite` + `SkiaSharp` + `Avalonia`) |
| **`ZaiChatRecovery-linux-x64.tar.gz`** | **Ubuntu 26.04+ / Linux** (`x86_64`) — Full SQLite Vault parity with both the self-contained `ZaiChatRecovery` binary and `zai_chat_vault_gtk.py` (`GTK 4 + Libadwaita`, XDG Wayland/X11 Screenshot Portal, PipeWire/V4L2 camera, Poppler PDF, and FTS5 + semantic search) | **Native GNOME (`GTK 4` + `Libadwaita`) & `.NET 10`** |
| [`recover_zai_chats.py`](recover_zai_chats.py) | Terminal users on any OS — single Python file, zero installs | Pure Python standard library |

> **Why native toolkits per OS?** On macOS 26+, the app is pure Swift using Apple's native frameworks (`SwiftUI`, `SQLite3`, `WebKit`, `Vision`, `PDFKit`, `NLEmbedding`, `AVFoundation`, `ScreenCaptureKit`, and `FoundationModels`) so the download is ~1.3 MB and feels right at home on a Mac, while Windows uses `.NET` and Linux stays self-contained.

---

## 3. Smooth Setup & Sign-In With Any Browser (Including Safari)

![Smooth Setup on Mac and Three Frictionless Sign-In Choices](assets/safari-and-gatekeeper-guide.svg)

Because this free community project does not use a paid $99/year corporate Apple Developer certificate, macOS asks you to confirm opening it **just once**:

1. **Unzip and drag `ZaiChatRecovery.app` into your `Applications` folder**, then double-click it once. (macOS will say it could not verify the developer — that's expected and registers the app for Step 2.)
2. Open **Apple menu (top-left corner) → System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to `ZaiChatRecovery`.
3. Confirm with Touch ID or your Mac password. From now on, it opens like any other Mac app.

### Three Easy Ways to Connect Your Account

You never type your password into our app — choose whichever path fits your browser:

- **Option A — Sign In Once (Recommended, Zero System Settings):**
  Click **Sign In**. On macOS 26+, an ephemeral built-in sign-in sheet (or an isolated temporary window in your default browser) opens `chat.z.ai`. Sign in with **Passkeys, Touch ID, Google, Apple, or email**. Your personal browser tabs and cookies are never touched, and it keeps working smoothly across app updates.
- **Option B — Use Your Existing Safari Sign-In (Streamlined Full Disk Access):**
  Already logged in on Safari? macOS protects Safari's storage behind **Full Disk Access** (standard *Files & Folders* permission never unlocks Safari). Our guided sheet makes it painless:
  1. Checks automatically that `ZaiChatRecovery.app` is in `/Applications`.
  2. Opens **System Settings → Privacy & Security → Full Disk Access** in one click.
  3. Gives you a **draggable App Pill** right inside our window — drag it straight onto the Settings list (no hunting in Finder!).
  4. Watches live every second and lights up a green **Relaunch & Sync** button the moment macOS grants access.
  - *Privacy guarantee:* Among all website folders in Safari, the app checks only the tiny ~50-byte origin header and opens **`chat.z.ai`'s store alone** — never any other website.
- **Option C — Auto-Scan Chrome, Brave, Edge, Arc, Vivaldi & Firefox (or Guided Paste):**
  Saved sign-ins in Chromium and Firefox browsers are detected automatically, or you can follow the built-in 3-line **Guided Paste** walkthrough (kept in memory for that session only).

---

## 4. Keep Every Photo, PDF & File Safe Offline

Links to uploaded photos, PDFs, spreadsheets, and audio inside web chats **expire over time**. Your Vault treats attachments as first-class citizens alongside your messages:

- **Per-Chat & Global Files Inspector (`⌥⌘I`):** Click the **Files** tab in the right-hand inspector (or **All Files** in the left sidebar) to browse every image, PDF, spreadsheet, code file, and audio recording.
- **Clear Plain-Words Status Badges:**
  - **On This Mac** — downloaded, size-checked, and SHA-256 verified offline.
  - **Healed from Earlier Backup** — if `chat.z.ai`'s online link expired today, the Vault automatically finds your verified copy from an earlier backup and links it in without using extra disk space!
  - **Missing Offline** — gives you one-click **Retry Download** or **Link Local File…** (if you still have the original file in your Downloads or Desktop folder).
- **Instant Preview:** Press **Spacebar** (or click **Preview**) on any photo, PDF, or document for native macOS Quick Look, or play voice/audio attachments inline.

---

## 5. Version History, Calendar Time Travel & Search by Meaning

![Version History, Calendar Time Travel, Meaning Search, and Compression](assets/time-travel-search-compact.svg)

When you have dozens or hundreds of conversations, a flat list isn't enough:

- **Per-Chat Version History ("What Changed & When"):**
  Every sync saves a non-destructive snapshot without overwriting older ones. Open **Inspector → History** to see a plain-English changelog for each version (*title renamed, 3 turns added, 1 reply edited, 2 files healed*).
  - **Edited messages** show an orange **Edited · View previous** pill so you can compare the before-and-after wording inline.
  - **Regenerated answers & local follow-up branches** show a **`< 1/2 >` switcher** right on the message header — nothing you explored earlier is ever lost.
- **Left-Panel Inline Calendar Time Travel (`⇧⌘T`):**
  Right **below the search bar on the left panel**, an interactive month calendar marks every active day with a dot and lets you jump to any past date in two helpful modes:
  1. **On Day** — lists every chat or task with activity on that date and scrolls straight to that day's exchange.
  2. **Vault As-Of** — rewinds your entire library to show every conversation's exact title and messages as saved on that day.
- **Search by Exact Words, Inside Files, or by Meaning (`⌘F`):**
  Can't remember the exact phrase you used? Type what it was *about* — like `"roofing contractor price"`. On-device hybrid search combines exact keyword matching (`FTS5`) with Apple on-device semantic meaning vectors (`NLEmbedding`) and automatic text/OCR indexing inside your **attached PDFs and photos** — finding `"Cedar shingle $8,450"` inside `roof_quote.pdf` with zero cloud calls.

---

## 6. Shrink Long Conversations in One Click (Without Losing Decisions)

Long AI chats eventually get sluggish, forget earlier instructions, or run into context limits. Non-technical users shouldn't have to count "tokens" — so **Compact Chat (`⇧⌘K`)** shows your savings in **plain pages and percentages** (*"Shrunk by 86% · 28 pages → 4 pages"*):

- **Quick Catch-Up:** Fastest — keeps every question you asked, the final answer, and the newest working code or draft.
- **Smart Balance *(Recommended)*:** Keeps key decisions and recent back-and-forth while automatically collapsing older repeated drafts into the latest version.
- **Clean Full Copy:** Keeps every turn while stripping hidden reasoning blocks and raw tool clutter.

Unanswered questions at the end of a thread are automatically surfaced under **Still Open**, and you can preview or edit every word before copying, saving as Markdown, or continuing with any AI.

---

## 7. Cherry-Pick Any Pieces, Ask Any AI & Get a Second Opinion (With Provenance)

![Cherry-Pick Pieces Across Conversations, Ask Any AI, Second Opinion, and Provenance](assets/cherry-pick-provenance-flow.svg)

Real projects rarely live in just one chat. Maybe your budget numbers are in one conversation, a contract PDF is in another, and a photo of an invoice is on your desk:

1. **Pick Pieces From Anywhere (`+ Pick` or `⇧⌘B`):**
   Click **`+ Pick`** on any message, code block, photo, or PDF across *any* of your saved conversations — or add fresh files, screen captures, and camera photos inside the **Cherry-Pick Workbench**. You can trim any excerpt down to the exact paragraph you care about.
2. **Ask Any Service Provider (Offline or Cloud):**
   Choose who answers right from the picker:
   - **On This Mac (Private)** — runs 100% offline for free using macOS 26's built-in `FoundationModels`
   - **Local Ollama / LM Studio** — any local open-weights model on your Mac
   - **Z.ai GLM**, **Claude (Anthropic)**, **ChatGPT (OpenAI)**, **Google Gemini**, **Custom OpenAI-compatible APIs**, or **chat.z.ai Web**
3. **One-Click "Second Opinion" Peer Review:**
   Not sure whether to trust an AI's math, code, or summary? Click **Second Opinion** on *any* assistant message (or right inside the Workbench). The app automatically suggests a **different AI provider** to fact-check accuracy, spot blind spots, rewrite more clearly, or verify every number directly against your attached photos and PDFs.
4. **Know Exactly Who Said What — And Based on Which Piece (`[S1]` / `[F1]` / `[R1]`):**
   When multiple AI services contribute to a conversation, a **Speakers in this chat** legend bar appears at the top, every reply wears a color-coded provider badge, and an interactive **Context & Provenance** card lists clickable source chips:
   - **`[S1]`, `[S2]`…** — exact conversation excerpts or code blocks (and who originally said them)
   - **`[F1]`, `[F2]`…** — attached photos, screenshots, or PDFs
   - **`[R1]`** — the earlier AI response that was peer-reviewed
   - Click any chip to view the exact excerpt, jump straight to the original conversation, or open the file in Quick Look!

---

## 8. Point, Snap, or Speak: Any Display, Any Camera & Mac/Phone Voice

![Capture Any Display Portion, Snap From Any Camera, or Speak on Mac and Phone](assets/screen-camera-voice-flow.svg)

### Screenshot Any Portion of Your Mac Displays (`⇧⌘2`)

Stop saving cluttered `Screenshot.png` files to your Desktop just to drag them into a chat:

- **One-Click Crosshair Across All Monitors (`⇧⌘2` or click the Screen icon):** Temporarily hides the Vault window so nothing blocks your view, lets you drag across **any portion of any connected display** (or press `Space` to snap a single window cleanly), brings the Vault right back, and drops the thumbnail straight into your question!
- **Per-Display Menu & Screen Studio (`⌥⌘2`):** Capture a specific monitor by name (e.g. *Built-in Retina Display* or *External Ultrawide*), drag a crop region inside a live multi-display preview, or paste an image straight from your clipboard (`⇧⌘V`).
- **Crop, Rotate & Red Highlight Callouts:** Click **Crop / Mark** on any attached thumbnail to trim tighter, rotate 90°, or draw **bright red highlight boxes** around the exact error message, chart bar, or line item you want the AI to examine.
- **Ask Immediately (`⌘N`):** Even if you haven't synced any chats yet, snapping a screenshot or camera photo automatically opens a fresh local visual query session and titles it from your question.

### Snap From Any Camera You Have (`⌥⌘C`)

Need help with a paper bill, handwritten sketch, textbook page, router label, or hardware board? Click the **Camera** icon (`⌥⌘C`) in the query bar, Cherry-Pick Workbench, or Second-Opinion sheet:

- **Every Camera Supported Live:** Switch instantly between your **Built-in Mac Camera**, **iPhone / iPad Continuity Camera**, **Desk View** (overhead ultra-wide view of papers lying flat on your desk!), and **any External USB / HDMI webcam or document camera** (hot-plug detected live).
- **Readable Text by Default:** Front-camera preview mirrors naturally so aiming feels intuitive, while saved photos stay **right-way-round (un-mirrored)** automatically so printed text and numbers are crystal-clear for `Vision` OCR and multimodal AI.
- **3-Second Hands-Free Timer & Multi-Shot Strip:** Use the **3s Timer** when holding an object with both hands, snap multiple angles in one go, crop/highlight any shot, and click **Use in Query**.

### Talk Out Loud — Natively on Your Mac or From Your Phone

- **Hands-Free Voice on Your Mac:** Click the **Microphone** button in any chat to speak naturally. On-device speech recognition transcribes locally; pausing sends your question; and **speaking while the AI is talking interrupts playback immediately** (echo-cancelled barge-in) — just like a real conversation. Every spoken exchange is saved as readable text in your Vault.
- **Talk From Your Phone (`⇧⌘P` — Free QR or Optional Phone Call):**
  1. **Free Encrypted Phone Companion (QR Code):** Open **Phone Voice** in the toolbar and scan the QR code with your iPhone or Android camera over home Wi-Fi or personal Tailscale — zero accounts, zero monthly fees, end-to-end encrypted directly to your Mac.
  2. **Optional Real Phone Call (Dial-In Bridge):** Want to call your Vault from your car or where data is spotty? Connect a pay-as-you-go voice number (e.g. Twilio / Telnyx, typically pennies per minute) protected by your Caller-ID allowlist and spoken PIN.

---

## 9. Google Gemini in 2 Clicks (or Zero-Key Web), ZCode Projects & Vault Concierge

### Streamlined Google Gemini Setup & 3-Way Chat Sync (`⇧⌘G`)

Asking Google Gemini never hits a dead-end *"No API key saved"* error — if you haven't connected Gemini yet, the app opens a friendly chooser with **both options** ready:

1. **Option A — 2-Click Free AI Studio Key (Auto-Detected from Clipboard):** Click **Open Google AI Studio**, click *Create API Key → Copy*, and the Vault automatically detects your `AIza…` key from the clipboard, verifies it, and immediately answers your pending question with full photo & PDF support.
2. **Option B — Signed-In Gemini Web Account (Zero API Key Needed):** Use your normal Google login inside the built-in **Gemini Web Companion** — 1 click inserts your cherry-picked context & question, and 1 click saves Gemini's reply right back into your offline Vault with `[S#]` / `[F#]` provenance.
3. **Download All Your Gemini Conversations (All 3 Paths):**
   - **Live Signed-In Web Sync** from `gemini.google.com`
   - **Google Takeout `.zip` Importer** (`My Activity → Gemini Apps`, read directly in memory — no unzipping needed, including sibling attachments!)
   - **Google AI Studio Folder Sync** (auto-detects `My Drive/Google AI Studio` `.prompt` & JSON threads, preserving model reasoning and inline media)

### Bidirectional ZCode Project, Task, Subagent & Attachment Import + Export (`⇧⌘Z`)

- **1-Click Live Import from `~/.zcode` (Safe While ZCode Is Open):** Snapshots `v2/tasks-index.sqlite` and `cli/db/db.sqlite` via SQLite's Online Backup API (`sqlite3_backup_init`, with `file:...?immutable=1` fallback after quit) so running ZCode is never locked.
- **Full Project Hierarchy & Attachments:** Preserves **ZCode Projects** in the left sidebar, task To-Do checklists & Git `+additions/-deletions` in the Inspector, expandable **Subagent Threads**, and attached artifacts across `cli/{artifacts,exec,agents,sessions}/<sid>` and `v2/sessions/` — while strictly blocking `credentials.json`, `provider_config.json`, `certs/`, and `.env` secrets.
- **Portable `.zcodetransfer` Export & Import:** Pack selected or all ZCode projects, tasks, and verified attachments into one `ZCode Transfer YYYY-MM-DD.zcodetransfer` archive (`zcode-export` v1 with SHA-256 manifest verification) to move between computers.

### In-App Vault Concierge (`⇧⌘/`)

Click **Concierge** in the toolbar whenever you want help or hands-free navigation:

- **Guide Mode (Default):** Ask *"How do I cherry-pick two chats?"* or *"How do I use Gemini without a key?"* in plain words and click **Show Me →** to jump straight there.
- **Drive App for Me (User-Enabled Switch):** Flip ON **Drive App for Me** to tell Concierge what to do (*"Show chats from yesterday"*, *"Import my ZCode projects"*, *"Cherry-pick the last 2 messages"*). Every navigation/selection action records a **1-Click Undo** snapshot, and any external AI send always pauses for your explicit confirmation.

---

## Handy Mac Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘N` | Start a new local visual or text query session |
| `⌘R` | Sync conversations & attachments from `chat.z.ai` |
| `⇧⌘2` | **Capture any portion of any Mac display** (crosshair) for your query |
| `⌥⌘2` | Open **Screen Capture Studio** (live multi-display preview & region crop) |
| `⌥⌘C` | Open **Live Camera Studio** (Mac, iPhone Continuity, Desk View, USB) |
| `⇧⌘V` | Paste screenshot or image directly from the clipboard into your query |
| `⇧⌘B` | Open **Cherry-Pick Workbench** across conversations, photos & PDFs |
| `⇧⌘K` | **Compact** selected conversation(s) to save context & speed up replies |
| `⇧⌘T` | Open **Calendar Time Travel** (*On This Day* / *Vault As of Day*) |
| `⇧⌘P` | Open **Phone Voice Companion** (QR pairing & dial-in call setup) |
| `⇧⌘G` | Open **Google Gemini Setup, Web Companion & 3-Way Chat Sync** |
| `⇧⌘Z` | Open **ZCode Project, Task & Attachment Import / `.zcodetransfer` Export** |
| `⇧⌘/` | Open **Vault Concierge** (*Ask How to Use* or *Drive App for Me*) |
| `⌥⌘I` | Show or hide the right-hand **Inspector** (*Files · History · Info*) |
| `Space` | Quick Look preview on any selected photo, PDF, or attachment |

---

## Common Questions & Calm Troubleshooting

| What you see | What it means & what to do |
|---|---|
| **macOS says the app "cannot be opened / developer not verified"** | One-time Gatekeeper check because this free app doesn't use a paid corporate certificate. Move it to `Applications`, double-click once, then go to **System Settings → Privacy & Security → Open Anyway**. You never have to do this again. |
| **"macOS kept Safari's / Brave's sign-in private"** | macOS sandboxes browser folders from other apps. Easiest: click **Sign In** and log in once in the app's sign-in window (no Settings switches needed!). Or for an existing Safari session, use our **Guided Safari Scan** to drag the app pill into **Full Disk Access**. |
| **"This account has 0 chats" (when you know you had chats)** | Logging in with *Continue with Google* vs. typing an email/password can create two separate accounts on `chat.z.ai`. Click the account icon (`⇧⌘L`) and sign in using the exact method you originally used. |
| **Camera or Screen preview asks for permission** | macOS protects your camera and screen. Click the built-in **Open Privacy Settings** button in the sheet to flip the switch on — or use **Select Portion on Screen (`⇧⌘2`)**, which invokes macOS's native crosshair directly. |
| **Letters feel too small** | Open **Settings (`⌘,`)** and choose **Larger Text** — every conversation, sidebar row, and code block scales comfortably and remembers your preference. |
| **How do I get a monthly reminder to back up?** | Switch on **Monthly Backup Reminder** in **Settings (`⌘,`)**. It installs a tiny standard macOS `LaunchAgent` that gently opens the app on the 1st of the month — and never touches the network until you click **Sync**. |

---

## Your Privacy, in Plain Words

- **Local-first by design:** Your Vault (`library.sqlite` and dated snapshots under `Documents/Z.ai Backups`) lives on your computer.
- **Read-only to `chat.z.ai`:** Syncing only reads your conversations and attachments — it never deletes, edits, or overwrites anything on your online account.
- **On-device intelligence:** Keyword search, meaning search (`NLEmbedding`), PDF reading (`PDFKit`), photo text recognition (`Vision` OCR), speech transcription, and **On-Device Mac AI** (`FoundationModels`) run 100% locally on your Mac. Cloud AI providers (Z.ai, Claude, OpenAI, Gemini) are contacted *only* when you explicitly choose one and press Send, using keys stored encrypted on your Mac (`CryptoKit` AES-GCM).

---

## For Developers & Local CI

- **Repository layout:**
  - [`macos-app/`](macos-app/) — Zero-dependency pure-Swift 6 native macOS 26+ app (`Package.swift` + [`build-app.sh`](macos-app/build-app.sh))
  - [`desktop-app/`](desktop-app/) — Windows 10/11 & cross-platform `.NET 10` Vault app (`VaultStore.cs`, `VaultAiAndProvenance.cs`, `CaptureAndVoice.cs`, `VaultDialogs.cs`, `VaultSelfTest.cs`)
  - [`linux-app/`](linux-app/) — Native Ubuntu 26.04+ GNOME `GTK 4 + Libadwaita` app ([`zai_chat_vault_gtk.py`](linux-app/zai_chat_vault_gtk.py))
  - [`recover_zai_chats.py`](recover_zai_chats.py) — Single-file zero-install Python CLI (`--open N`, `--brief newest --depth brief|standard|full`)
  - [`scripts/local-ci-release.sh`](scripts/local-ci-release.sh) — End-to-end local CI build, self-test, ad-hoc codesign verification, and date-versioned GitHub release publisher
- **Build & run the automated self-test suites locally:**
  ```bash
  # Build, ad-hoc sign, and run all 10 offline verification suites for the pure-Swift macOS 26+ app:
  ./macos-app/build-app.sh

  # Run the full multi-platform local CI pipeline (Python + pure-Swift macOS 26+ + .NET 10 bundles & SHA-256s):
  ./scripts/local-ci-release.sh
  ```
- Deep architectural notes — WebKit origin-verified odd-byte UTF-16 `-wal` scanning, SQLite message-DAG revision diffs, RRF hybrid search, multimodal PDF/photo normalization, `[S#]`/`[F#]`/`[R1]` provenance grounding, and Command Line Tools build discoveries — live in **[`TECHNICAL_NOTES.md`](TECHNICAL_NOTES.md)**.

---

Copyright © 2026 Dan Park & contributors.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
