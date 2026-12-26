#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Z.ai Chat Recovery contributors
# Licensed under the Apache License, Version 2.0 (see LICENSE file).
"""
Z.ai chat recovery tool
=======================

For users whose chat.z.ai conversation list (sidebar) suddenly appeared EMPTY
(e.g. the frontend regression around 2026-10-16) while the conversations are
still stored on Z.ai's servers. This tool proves it and recovers everything:

  1. Finds your chat.z.ai session token in the local storage of the browsers
     on this machine (Chrome / Edge / Brave / Chromium, Firefox, and Safari
     on a Mac that lets this script read it - that needs Full Disk Access).
  2. Calls Z.ai's own read-only REST API:
       GET  /api/v1/chats                     -> full conversation list
       GET  /api/v1/chats/{id}                -> per-chat message tree
       POST /api/v1/chats/{id}/messages/batch -> message contents
  3. Writes to an output folder:
       INDEX.md            - all chats with links and message counts
       chat-urls.md        - direct https://chat.z.ai/c/<id> URLs
       reopen-chats.html   - one-click page: every chat still opens on the
                             website (open it in the browser logged in to z.ai)
       <title>__<id>.md    - readable transcript per chat
       <id>.json           - raw API JSON (lossless)

Safety: READ-ONLY (never deletes or modifies anything on your account), makes
requests only to chat.z.ai, and your token never leaves this machine except in
requests to chat.z.ai itself. No third-party services, no telemetry.

Requirements: Python 3.8+ (standard library only), and a Chromium browser on
this computer where you are logged in to chat.z.ai.

Usage:
    python recover_zai_chats.py                     # auto: find token, recover all
    python recover_zai_chats.py --out my-backup     # choose output folder
    python recover_zai_chats.py --token eyJ...      # paste token manually
    python recover_zai_chats.py --limit 2           # quick test run
    python recover_zai_chats.py --open 10           # also reopen the 10 newest
                                                    # chats in your default browser
    python recover_zai_chats.py --brief newest      # distill the newest chat into
                                                    # a handoff brief for starting
                                                    # a new conversation cheaply
    python recover_zai_chats.py --brief <id-prefix> --depth brief

If auto-discovery finds nothing (or only "guest-..." identities): log in to
chat.z.ai in your browser once, close the tab, and rerun. Or extract the token
manually: open chat.z.ai, open the developer console (F12 in Chrome, Edge, Brave
and Firefox; in Safari: Settings > Advanced > "Show features for web
developers", then Option-Command-C), type  copy(localStorage.token)  and pass
the value with --token.
"""

import argparse
import base64
import datetime
import glob
import html
import json
import os
import re
import string
import struct
import sys
import time
import urllib.error
import urllib.request
import webbrowser

API = "https://chat.z.ai/api/v1"
UA = "zai-chat-recovery/1.0 (local, read-only)"
JWT_RE = re.compile(
    r"eyJhbGciOi[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}"
)
PT_OFFSET = datetime.timezone(datetime.timedelta(hours=-7))  # display only

# Self-contained reopen page: no network, no dependencies, big calm type.
# Batch opens happen synchronously inside one click because browsers only
# allow window.open during a user gesture - paced/delayed opens get blocked.
REOPEN_PAGE = string.Template("""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Your chats still open - Z.ai Chat Recovery</title>
<style>
  :root { --bg:#F5F5F7; --panel:#FFFFFF; --line:#E5E5EA; --text:#1D1D1F; --muted:#6E6E73;
          --accent:#007AFF; --good:#1E8E3E; --warn:#B45309; }
  * { box-sizing:border-box; }
  html { -webkit-text-size-adjust:100%; }
  body { margin:0; padding:0 20px 64px; background:var(--bg); color:var(--text);
         font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Ubuntu,Cantarell,"Noto Sans","Helvetica Neue",Arial,sans-serif;
         font-size:18px; line-height:1.55; }
  .wrap { max-width:820px; margin:0 auto; }
  h1 { font-size:30px; line-height:1.25; margin:38px 0 8px; font-weight:800; }
  .sub { font-size:19px; color:var(--muted); margin:0 0 20px; }
  .banner { background:#E5F1FF; border:1px solid #A8CFFF; border-radius:12px;
            padding:14px 18px; margin:0 0 20px; font-size:17px; }
  .brow { display:flex; flex-wrap:wrap; gap:12px; align-items:center; margin:0 0 14px; }
  button.big { min-height:52px; padding:12px 24px; font-size:18px; font-weight:600;
               color:#fff; background:var(--accent); border:0; border-radius:12px; cursor:pointer; }
  button.big:disabled { opacity:.4; cursor:default; }
  .progress { font-size:16.5px; color:var(--muted); }
  #q { display:block; width:100%; min-height:52px; font-size:18px; padding:10px 16px;
       border:1.5px solid var(--line); border-radius:12px; background:#fff; color:var(--text);
       font-family:inherit; }
  ol.chats { list-style:none; margin:14px 0 0; padding:0; }
  li.chat { display:flex; gap:14px; align-items:center; background:var(--panel);
            border:1px solid var(--line); border-radius:14px; padding:14px 18px; margin-bottom:10px; }
  li.chat .meta { flex:1; min-width:0; }
  li.chat .t { font-size:18.5px; font-weight:600; overflow-wrap:anywhere; }
  li.chat .d { font-size:15px; color:var(--muted); margin-top:3px; }
  li.chat .d .old { color:var(--warn); font-weight:600; }
  a.open { flex-shrink:0; display:inline-block; min-height:48px; padding:10px 20px;
           font-size:17px; font-weight:600; color:var(--accent); background:#fff;
           border:2px solid var(--accent); border-radius:12px; text-decoration:none; }
  a.open:visited { color:var(--accent); }
  li.opened { opacity:.75; }
  li.opened a.open { color:var(--good); border-color:var(--good); }
  .tip { display:none; background:#FFF4E0; border:1px solid #E8C57E; color:var(--warn);
         border-radius:12px; padding:12px 16px; font-size:16px; margin-top:14px; }
  .tip.show { display:block; }
  footer { margin-top:36px; font-size:14.5px; color:var(--muted); }
</style>
</head>
<body>
<div class="wrap">
  <h1>Your chats still open</h1>
  <p class="sub">$COUNTLABEL, saved on this computer. Every one is still on the z.ai website -
     even if your chat list there looks empty. Click any chat to read it.</p>
  <div class="banner"><strong>One thing first:</strong> this page uses your browser's own z.ai login.
     Make sure the browser showing this page is signed in as $ACCOUNT -
     if a chat asks you to sign in, sign in, then come back. Nothing is lost by closing this page.</div>
  <div class="brow">
    <button class="big" id="next" type="button">Open the next 10 chats</button>
    <span class="progress" id="prog"></span>
  </div>
  <input id="q" type="search" placeholder="Search your chats by name&hellip;" autocomplete="off">
  <ol class="chats" id="list">
$ITEMS
  </ol>
  <p class="tip" id="tip"><strong>Your browser stopped some tabs.</strong> That is its pop-up guard,
     not a problem with your chats. Click the remaining chats one by one -
     or allow pop-up windows for this page and press the button again.</p>
  <footer>Made by Z.ai Chat Recovery on $GENERATED. The links open on chat.z.ai and keep working
     even while its chat list looks empty. Keep this file - it is your chat index.</footer>
</div>
<script>
(function () {
  var items = Array.prototype.slice.call(document.querySelectorAll("li.chat"));
  var btn = document.getElementById("next");
  var prog = document.getElementById("prog");
  var tip = document.getElementById("tip");
  var blocked = 0;
  function remaining() {
    return items.filter(function (li) {
      return li.offsetParent !== null && !li.classList.contains("opened");
    });
  }
  function update() {
    var opened = 0;
    items.forEach(function (li) { if (li.classList.contains("opened")) opened++; });
    var left = remaining().length;
    prog.textContent = opened === items.length
      ? "All " + items.length + " chats opened \\u2713"
      : opened + " of " + items.length + " opened \\u00b7 " + left + " to go";
    btn.disabled = remaining().length === 0;
  }
  function mark(li) {
    li.classList.add("opened");
    li.querySelector("a.open").textContent = "Opened \\u2713";
  }
  btn.addEventListener("click", function () {
    var batch = remaining().slice(0, 10);
    for (var i = 0; i < batch.length; i++) {
      var w = window.open(batch[i].querySelector("a.open").href, "_blank");
      if (w) mark(batch[i]);
      else blocked++;
    }
    if (blocked > 0) tip.className = "tip show";
    update();
  });
  items.forEach(function (li) {
    li.querySelector("a.open").addEventListener("click", function () { mark(li); update(); });
  });
  document.getElementById("q").addEventListener("input", function (e) {
    var q = e.target.value.trim().toLowerCase();
    items.forEach(function (li) {
      li.style.display = li.getAttribute("data-title").indexOf(q) !== -1 ? "" : "none";
    });
    update();
  });
  update();
})();
</script>
</body>
</html>
""")


# --------------------------------------------------------------------------
# token discovery
# --------------------------------------------------------------------------

def browser_roots():
    """Chromium browser profile roots likely to hold chat.z.ai local storage."""
    home = os.path.expanduser("~")
    la = os.environ.get("LOCALAPPDATA")
    if os.name == "nt" and la:
        cands = [
            (os.path.join(la, "Google", "Chrome"), "Chrome"),
            (os.path.join(la, "Google", "Chrome Beta"), "Chrome Beta"),
            (os.path.join(la, "Microsoft", "Edge"), "Edge"),
            (os.path.join(la, "BraveSoftware", "Brave-Browser"), "Brave"),
        ]
    elif sys.platform == "darwin":
        cands = [
            (home + "/Library/Application Support/Google/Chrome", "Chrome"),
            (home + "/Library/Application Support/Microsoft Edge", "Edge"),
            (home + "/Library/Application Support/BraveSoftware/Brave-Browser", "Brave"),
        ]
    else:
        # assignment, not +=: this branch previously referenced an unbound
        # local, crashing every Linux run (and Windows without LOCALAPPDATA)
        cands = [
            (home + "/.config/google-chrome", "Chrome"),
            (home + "/.config/chromium", "Chromium"),
            (home + "/.config/microsoft-edge", "Edge"),
            (home + "/.config/BraveSoftware/Brave-Browser", "Brave"),
            (home + "/snap/chromium/common/chromium", "Chromium (snap)"),
        ]
    return [(p, n) for p, n in cands if os.path.isdir(p)]


def jwt_email(tok):
    try:
        p = tok.split(".")[1]
        payload = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
        return payload.get("email") or "unknown"
    except Exception:
        return "unknown"


# --- leveldb .ldb reading (Snappy blocks) ---------------------------------
# Chrome compacts localStorage records out of the raw-readable .log into
# Snappy-compressed blocks of .ldb table files. A plain byte scan only sees
# the token while it is fresh in the .log; after compaction it goes invisible
# and the app would wrongly report "no sign-in". These helpers read the table
# properly: footer -> index block -> per-block Snappy decompress. Pure stdlib.

def _varint(buf, pos):
    r = 0
    s = 0
    while True:
        b = buf[pos]
        pos += 1
        r |= (b & 0x7F) << s
        s += 7
        if not (b & 0x80):
            return r, pos


def snappy_decompress(data):
    """Raw-format Snappy decompression (the subset LevelDB uses)."""
    pos = 0
    length = 0
    shift = 0
    while True:
        b = data[pos]
        pos += 1
        length |= (b & 0x7F) << shift
        shift += 7
        if not (b & 0x80):
            break
    out = bytearray()
    while pos < len(data) and len(out) < length:
        tag = data[pos]
        t = tag & 3
        if t == 0:  # literal
            n = (tag >> 2) + 1
            if n > 60:  # length follows in 1..4 bytes
                nb = (tag >> 2) - 59
                n = int.from_bytes(data[pos + 1:pos + 1 + nb], "little") + 1
                pos += 1 + nb
            else:
                pos += 1
            out += data[pos:pos + n]
            pos += n
        else:  # copy (back-reference)
            if t == 1:
                ln = ((tag >> 2) & 7) + 4
                off = ((tag >> 5) << 8) | data[pos + 1]
                pos += 2
            elif t == 2:
                ln = (tag >> 2) + 1
                off = int.from_bytes(data[pos + 1:pos + 3], "little")
                pos += 3
            else:
                ln = (tag >> 2) + 1
                off = int.from_bytes(data[pos + 1:pos + 4], "little")
                pos += 4
            if off == 0 or off > len(out):
                raise ValueError("bad snappy back-reference")
            for _ in range(ln):
                out.append(out[-off])
    if len(out) != length:
        raise ValueError("snappy length mismatch")
    return bytes(out)


def ldb_snappy_blocks(path):
    """Yield every Snappy-compressed data block of a .ldb table file."""
    try:
        data = open(path, "rb").read()
        if len(data) < 48 or data[-8:] != struct.pack("<Q", 0xDB4775248B80FB57):
            return
        footer = data[-48:]
        pos = 0
        _, pos = _varint(footer, pos)  # metaindex handle (unused)
        _, pos = _varint(footer, pos)
        ioff, pos = _varint(footer, pos)
        isize, pos = _varint(footer, pos)
        itype = data[ioff + isize]
        idx = snappy_decompress(data[ioff:ioff + isize]) if itype == 1 else data[ioff:ioff + isize]
        n_restarts = int.from_bytes(idx[-4:], "little")
        entries_end = len(idx) - 4 - 4 * n_restarts  # restart array trails entries
        p = 0
        while p < entries_end:
            shared, p = _varint(idx, p)
            non_shared, p = _varint(idx, p)
            val_len, p = _varint(idx, p)
            if shared > 64 or p + non_shared + val_len > entries_end:
                break
            p += non_shared
            handle = idx[p:p + val_len]
            p += val_len
            if not handle:
                continue
            hoff, q = _varint(handle, 0)
            hsize, q = _varint(handle, q)
            if hoff + hsize + 5 > len(data) or data[hoff + hsize] != 1:
                continue  # only Snappy blocks hold surprises; raw scan covers the rest
            try:
                yield snappy_decompress(data[hoff:hoff + hsize])
            except Exception:
                continue
    except Exception:
        return


def _text_views(data):
    """The text in a file's bytes, for the scan: plain text, and UTF-16 from
    byte 0 and from byte 1. The second start is not a nicety: SQLite puts text
    wherever a page has room, and in a Safari store WebKit wrote on 2026-12-25
    the sign-in sat on an odd byte - read from byte 0 only, it was garbage."""
    n = len(data)
    return (data.decode("ascii", "ignore"),
            data[:n - n % 2].decode("utf-16le", "ignore"),
            data[1:(n - 1) - (n - 1) % 2 + 1].decode("utf-16le", "ignore"))


def _is_legacy_chat_zai_store(name):
    """The per-site file names of older WebKits ("https_chat.z.ai_0.localstorage"
    and its "-wal"). Exact host: the underscore after it is part of the name, so
    "chat.z.ai.example.com" is another site's file."""
    return (name.startswith("https_chat.z.ai_")
            and (name.endswith(".localstorage") or name.endswith(".localstorage-wal")))


def _read_origin(b, at):
    """One origin record at `at` of an "origin" file: protocol and host, each a
    byte count then a flag byte, then the port (00 = the default, 01 and two
    bytes for any other). Returns (site, next byte) or None."""
    if at + 5 > len(b) or b[at] == 0 or b[at] > 16 or b[at + 1:at + 4] != b"\0\0\0":
        return None
    p, plen = at + 5, b[at]
    if p + plen + 5 > len(b):
        return None
    protocol = b[p:p + plen]
    h = p + plen
    if b[h] == 0 or b[h] > 255 or b[h + 1:h + 4] != b"\0\0\0":
        return None
    start, hlen = h + 5, b[h]
    if start + hlen + 1 > len(b):
        return None
    host = b[start:start + hlen]
    q = start + hlen
    nxt = q + 1 + (2 if b[q] == 1 else 0)
    if nxt > len(b):
        return None
    site = protocol + b"://" + host + (b"" if b[q] == 0 else b":port")
    return site, nxt


def _names_chat_zai(origin_file):
    """The "origin" file of a WebKit store folder names its site, twice - the
    page's own origin and its top-level site:
        05 00 00 00 | 01 | https | 09 00 00 00 | 01 | chat.z.ai | 00
    True only when BOTH are https://chat.z.ai on its default port. Every store
    seen had two equal records, so which is the page's own is not known - and a
    store that names chat.z.ai only as another page's top-level site belongs to
    that other page: its sign-in is not chat.z.ai's to send."""
    try:
        with open(origin_file, "rb") as f:
            b = f.read(256)
    except OSError:
        return False
    first = _read_origin(b, 0)
    if not first or first[0] != b"https://chat.z.ai":
        return False
    second = _read_origin(b, first[1])
    return bool(second) and second[0] == b"https://chat.z.ai"


def safari_stores(roots=None):
    """Safari's chat.z.ai store on a Mac, file by file (empty elsewhere).
    `roots`: where to look - the real ones, unless a test points elsewhere.

    WebKit keeps one SQLite file per site: since macOS 14 in a folder named by
    a hash under WebsiteData/Default, with an "origin" file naming the site;
    earlier systems named the file after the site itself. The newest rows live
    in the "-wal" sidecar, not in the main file, so it is returned too. Only
    chat.z.ai's store is opened: every other site's folder is a hash, and of it
    nothing is read but the few bytes that say which site it is. A store the
    OS keeps private is REPORTED ("Safari" in ACCESS_BLOCKED), never thrown -
    and macOS releases Safari's data to Full Disk Access alone."""
    if sys.platform != "darwin":
        return []
    home = os.path.expanduser("~")
    stores = []

    def add_store(d):
        for sub in (d, os.path.join(d, "LocalStorage")):
            if os.path.isdir(sub):
                stores.extend(os.path.join(sub, f) for f in os.listdir(sub)
                              if f in ("localstorage.sqlite3", "localstorage.sqlite3-wal")
                              or _is_legacy_chat_zai_store(f))

    for root in roots or (os.path.join(home, "Library/Containers/com.apple.Safari/Data/Library/WebKit/WebsiteData"),
                          os.path.join(home, "Library/WebKit/com.apple.Safari/WebsiteData"),
                          os.path.join(home, "Library/Safari/LocalStorage")):
        if not os.path.isdir(root):
            continue
        try:
            # older WebKit: the site's file sits next to "Default", or right here
            for d in (root, os.path.join(root, "LocalStorage")):
                if os.path.isdir(d):
                    stores.extend(os.path.join(d, f) for f in os.listdir(d)
                                  if _is_legacy_chat_zai_store(f))
            # since macOS 14: WebsiteData/Default/<hash>/<hash>/origin names the site
            default = os.path.join(root, "Default")
            # a busy Safari holds thousands of site folders: bounded, and each
            # one is asked only "is it chat.z.ai?"
            stack, seen = [(default, 0)], 0
            while stack and seen < 20_000:
                d, depth = stack.pop()
                seen += 1
                origin = os.path.join(d, "origin")
                if os.path.isfile(origin):
                    if _names_chat_zai(origin):
                        add_store(d)
                    continue   # a store folder: nothing of ours below it
                if depth > 5:
                    continue
                for name in os.listdir(d):
                    entry = os.path.join(d, name)
                    if name != "LocalStorage" and os.path.isdir(entry):
                        stack.append((entry, depth + 1))
        except PermissionError:
            # installed, but off-limits: say so - once, though Safari has more than one such folder
            if "Safari" not in ACCESS_BLOCKED:
                ACCESS_BLOCKED.append("Safari")
        except OSError:
            continue
    return stores


# Browsers found on this machine whose data the OS refused to let this script
# read. macOS keeps other apps' data private ("Operation not permitted" on the
# browser's profile folder); a silent skip used to print "no candidate tokens
# found" and send the user after a sign-in problem they did not have.
ACCESS_BLOCKED = []


def find_token_candidates():
    """Scan Chromium local-storage leveldb files for JWT-shaped tokens.

    Returns candidates sorted best-first: real (non-guest) identities first,
    then by most recently written file and highest byte offset (latest write).
    """
    ACCESS_BLOCKED.clear()
    found = []
    for root, name in browser_roots():
        try:
            os.listdir(root)          # installed, and we may look inside?
        except PermissionError:
            ACCESS_BLOCKED.append(name)   # installed, but off-limits: say so
            continue
        except OSError:
            continue
        for prof in (glob.glob(os.path.join(root, "User Data", "*", "Local Storage", "leveldb"))
                     + glob.glob(os.path.join(root, "*", "Local Storage", "leveldb"))):
            profile = os.path.basename(os.path.dirname(os.path.dirname(prof)))
            for f in glob.glob(os.path.join(prof, "*")):
                base = os.path.basename(f)
                if not (base.endswith(".log") or base.endswith(".ldb")):
                    continue
                try:
                    data = open(f, "rb").read()
                except OSError:
                    continue
                mtime = os.path.getmtime(f)
                hits = set()
                for blob in _text_views(data):
                    hits |= {(m.start(), m.group()) for m in JWT_RE.finditer(blob)}
                # compacted records: Snappy-compressed blocks of the .ldb tables
                if base.endswith(".ldb"):
                    for bi, blk in enumerate(ldb_snappy_blocks(f)):
                        for blob in _text_views(blk):
                            hits |= {(1_000_000 * (bi + 1) + m.start(), m.group())
                                     for m in JWT_RE.finditer(blob)}
                for pos, tok in hits:
                    email = jwt_email(tok)
                    # z.ai tokens carry an email claim; skip foreign JWTs early
                    if email == "unknown":
                        continue
                    found.append({
                        "mtime": mtime, "pos": pos, "token": tok,
                        "email": email, "where": f"{name}/{profile}/{base}",
                    })
    # Firefox keeps site localStorage in webappsstore.sqlite (unencrypted)
    for profiles_root in (
        os.path.join(os.environ.get("APPDATA", ""), "Mozilla", "Firefox", "Profiles"),
        os.path.expanduser("~/Library/Application Support/Firefox/Profiles"),
        os.path.expanduser("~/.mozilla/firefox"),
    ):
        if not os.path.isdir(profiles_root):
            continue
        # an off-limits profiles folder is REPORTED, never thrown (v2026.12.25:
        # on a Mac that keeps Firefox's data private this listing killed the
        # whole run with PermissionError)
        try:
            profiles = os.listdir(profiles_root)
        except PermissionError:
            ACCESS_BLOCKED.append("Firefox")   # installed, but off-limits: say so
            continue
        except OSError:
            continue
        for prof in profiles:
            db = os.path.join(profiles_root, prof, "webappsstore.sqlite")
            if not os.path.isfile(db):
                continue
            try:
                data = open(db, "rb").read()
            except PermissionError:
                ACCESS_BLOCKED.append("Firefox")
                continue
            except OSError:
                continue
            hits = set()
            for blob in _text_views(data):
                hits |= {(m.start(), m.group()) for m in JWT_RE.finditer(blob)}
            for pos, tok in hits:
                email = jwt_email(tok)
                if email == "unknown":
                    continue
                found.append({
                    "mtime": os.path.getmtime(db), "pos": pos, "token": tok,
                    "email": email, "where": f"Firefox/{prof}/webappsstore.sqlite",
                })
    # Safari (a Mac): its chat.z.ai store, main file and "-wal" sidecar. Read as
    # bytes and never opened with SQLite - a reader cannot checkpoint the
    # sidecar or change anything in Safari's store
    for path in safari_stores():
        try:
            data = open(path, "rb").read()
        except PermissionError:
            ACCESS_BLOCKED.append("Safari")
            continue
        except OSError:
            continue
        hits = set()
        for blob in _text_views(data):
            hits |= {(m.start(), m.group()) for m in JWT_RE.finditer(blob)}
        for pos, tok in hits:
            email = jwt_email(tok)
            if email == "unknown":
                continue
            found.append({
                "mtime": os.path.getmtime(path), "pos": pos, "token": tok,
                "email": email, "where": "Safari/" + os.path.basename(path),
            })
    found.sort(key=lambda c: (c["email"].startswith("guest-"),
                             -c["mtime"], -c["pos"]))
    dedup, out = set(), []
    for c in found:
        if c["token"] in dedup:
            continue
        dedup.add(c["token"])
        out.append(c)
    return out


def _blocked_hint():
    """Name the permission problem - never let it read as "sign in first"."""
    if not ACCESS_BLOCKED:
        return
    print(f"\nThis computer would not let the script read {', '.join(ACCESS_BLOCKED)}'s data, "
          "so it could not look for your sign-in there.")
    if sys.platform == "darwin":
        print("macOS keeps browser data private. Allow the app running this script (your Terminal)"
              " under System Settings > Privacy & Security > Files & Folders (or Full Disk Access),"
              " then rerun - or pass the sign-in with --token.")
        if "Safari" in ACCESS_BLOCKED:
            print("Safari's data is released by Full Disk Access alone - Files & Folders never lists it.")


def validate_token(tok):
    """Return the chat list page 1 if the token works, else None."""
    try:
        return api("GET", "/chats/?page=1&size=100", tok)
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            return None
        raise


# --------------------------------------------------------------------------
# api
# --------------------------------------------------------------------------

def api(method, path, tok, body=None):
    url = API + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": "Bearer " + tok,
        "User-Agent": UA,
        "Accept": "application/json",
        "Content-Type": "application/json",
    })
    last = None
    for attempt in (1, 2):
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.loads(r.read().decode("utf-8", "replace"))
        except urllib.error.HTTPError as e:
            if e.code == 429 and attempt == 1:
                time.sleep(5)
                continue
            raise
        except Exception as e:  # transient network error: one retry
            last = e
            time.sleep(2)
    raise last


def list_all_chats(tok):
    chats, page = [], 1
    while True:
        batch = api("GET", f"/chats/?page={page}&size=100", tok)
        if isinstance(batch, dict):
            batch = (batch.get("items") or batch.get("data")
                     or batch.get("chats") or [])
        if not batch:
            break
        chats.extend(batch)
        if len(batch) < 100:
            break
        page += 1
        time.sleep(0.5)
    return chats


# --------------------------------------------------------------------------
# rendering
# --------------------------------------------------------------------------

def pt_time(v):
    try:
        if not v:
            return ""
        if v > 10 ** 12:
            v /= 1000
        return datetime.datetime.fromtimestamp(
            v, datetime.timezone.utc).astimezone(PT_OFFSET).strftime("%Y-%m-%d %H:%M")
    except Exception:
        return str(v)


def blocks_to_text(blocks):
    """Render content_blocks into (visible_text, thinking_text). Tool-call
    blocks are neither - their names come from tool_names()."""
    vis, think = [], []
    for b in blocks if isinstance(blocks, list) else []:
        if isinstance(b, dict):
            t = b.get("type", "")
            if t == "tool_calls":
                continue
            txt = b.get("text") or b.get("content") or ""
            if not txt and t == "image_url":
                txt = "[image]"
            if not txt:
                continue
            if not isinstance(txt, str):
                txt = json.dumps(txt, ensure_ascii=False)[:400]
            (think if t in ("thinking", "reasoning") else vis).append(txt)
    return "\n\n".join(vis), "\n\n".join(think)


def tool_names(blocks):
    """Names of the tools a reply called, in order, without repeats."""
    names = []
    for b in blocks if isinstance(blocks, list) else []:
        if isinstance(b, dict) and b.get("type") == "tool_calls" \
                and isinstance(b.get("content"), list):
            for call in b["content"]:
                fn = call.get("function") if isinstance(call, dict) else None
                if isinstance(fn, dict) and fn.get("name") \
                        and fn["name"] not in names:
                    names.append(fn["name"])
    return ", ".join(names)


def file_extracts(files):
    """(kind, name, url) triples for a message's `files` - where the API keeps
    attachments (documents, images, other files), as site-relative URLs. The
    file itself is served one segment further than the record (/content).
    Some uploads (.zip, .HEIC) omit `url` and carry only `id`."""
    out = []
    origin = API.rsplit("/api/", 1)[0]
    for f in files if isinstance(files, list) else []:
        if not isinstance(f, dict):
            continue
        t = str(f.get("type") or f.get("media") or "file").lower()
        kind = "image" if t == "image" else "audio" if t == "audio" else "file"
        file_obj = f.get("file") if isinstance(f.get("file"), dict) else {}
        meta_obj = file_obj.get("meta") if isinstance(file_obj.get("meta"), dict) else {}
        url = f.get("url") or meta_obj.get("cdn_url")
        if not url:
            fid = f.get("id") or file_obj.get("id")
            if isinstance(fid, str) and fid:
                url = f"{origin}/api/v1/files/{fid}/content"
        elif isinstance(url, str) and url.startswith("/api/v1/files/") \
                and not url.endswith("/content"):
            url = origin + url + "/content"
        name = f.get("name") or f.get("filename") or file_obj.get("filename") or "file"
        out.append((kind, name, url))
    return out


def message_parts(m):
    """(visible_text, thinking_text, tool_names, attachments) for ONE message
    node, read from where the API actually keeps them. The batch reply is
    merged under `content_detail`: `content` (prompts - later prompts live
    ONLY here, not on the node), `content_blocks` (replies: text / reasoning
    / tool_calls) and `files` (attachments). The node's own fields are the
    fallback. (The desktop port read none of this - see TECHNICAL_NOTES §18.)"""
    cm = m.get("content_detail") or {}
    blocks = cm.get("content_blocks") or m.get("content_blocks") or []
    vis, think = blocks_to_text(blocks)
    if not vis:
        for holder in (cm, m):
            if isinstance(holder.get("content"), str) and holder["content"]:
                vis = holder["content"]
                break
    return (vis, think, tool_names(blocks),
            attachment_extracts(blocks)
            + file_extracts(cm.get("files") or m.get("files")))


def _block_url(b, key):
    v = b.get(key)
    if isinstance(v, str):
        return v
    if isinstance(v, dict):
        return v.get("url")
    return None


def attachment_extracts(blocks):
    """(kind, name, url) triples for attachment-shaped content blocks.
    The desktop app downloads these; the CLI only records them."""
    out = []
    for b in blocks if isinstance(blocks, list) else []:
        if not isinstance(b, dict):
            continue
        t = b.get("type", "")
        if t in ("image_url", "image"):
            out.append(("image", b.get("name") or "image",
                        _block_url(b, "image_url") or _block_url(b, "url")))
        elif t in ("file", "document"):
            out.append(("file", b.get("name") or b.get("filename") or "file",
                        _block_url(b, "file") or _block_url(b, "url")))
        elif t == "audio":
            out.append(("audio", b.get("name") or "audio",
                        _block_url(b, "audio") or _block_url(b, "url")))
    return out


# --------------------------------------------------------------------------
# handoff brief - the token-optimization path (mirrors BriefBuilder.cs)
# Distills one conversation into a compact LOCAL markdown digest that seeds a
# new chat with a few thousand tokens instead of the whole transcript.
# Extractive only: user messages verbatim (the intent), the final assistant
# answer, code fences verbatim, an attachment manifest, open threads. Every
# size bound is disclosed inline - nothing is cut silently.
# --------------------------------------------------------------------------

BRIEF_PREAMBLE = (
    "Below is a handoff brief distilled from my previous conversation(s) on chat.z.ai. "
    "Treat it as context: keep its decisions, constraints and open threads, and continue "
    "from where it left off. Ask me for any detail that is missing instead of guessing."
)
MAX_USER_CHARS = 1500
MAX_FINAL_CHARS = 3500
MAX_KEPT_CHARS = 6000
MAX_FENCE_CHARS = 4000
THINKING_LINE_CHARS = 160
MAX_FENCES = 10            # latest state of the code is what a handoff needs
STANDARD_RECENT = 5        # the live working context
STANDARD_CODE = 10         # most recent code-bearing replies


def extract_fences(text):
    """Fenced code blocks as (lang, code), language tag stripped."""
    fences = []
    if not text:
        return fences
    parts = text.split("```")
    i = 1
    while i < len(parts):
        block = parts[i]
        lang = ""
        nl = block.find("\n")
        if nl > 0:
            first = block[:nl].strip()
            if first and len(first) <= 24 and " " not in first:
                lang = first
                block = block[nl + 1:]
        code = block.rstrip()
        if code:
            fences.append((lang, code))
        i += 2
    return fences


def disclose_trim(text, limit):
    if len(text) <= limit:
        return text
    return (text[:limit].rstrip()
            + f"\n\n_(…trimmed {len(text) - limit:,} chars — the full text is in the backup transcript)_")


def thinking_line(think):
    first = think.strip().split("\n")[0].strip()
    return first if len(first) <= THINKING_LINE_CHARS else first[:THINKING_LINE_CHARS] + "…"


def build_brief_markdown(title, updated_text, rows, depth):
    """rows: ordered [{'role','text','think','atts'}] -> brief markdown."""
    body = []

    def is_user(r):
        return "USER" in r["role"]

    def is_assistant(r):
        return "ASSISTANT" in r["role"]

    body.append(f"## {title} — updated {updated_text} ({len(rows)} messages)")
    body.append("")

    if depth == "full":
        body.append("### Full transcript")
        body.append("")
        for i, r in enumerate(rows, 1):
            body.append(f"**{i}. {r['role']}**")
            body.append("")
            if r["text"]:
                body.append(r["text"])
                body.append("")
            if r["think"]:
                body.append("<details><summary>thinking</summary>")
                body.append("")
                body.append(r["think"])
                body.append("")
                body.append("</details>")
                body.append("")
    elif depth == "brief":
        body.append("### What I asked and decided (all my messages, in order)")
        body.append("")
        n = 0
        for r in rows:
            if is_user(r) and r["text"].strip():
                n += 1
                body.append(f"**{n}.** " + disclose_trim(r["text"].strip(), MAX_USER_CHARS))
                body.append("")
        if n == 0:
            body.append("_(no user messages with text in this backup)_")
            body.append("")
        assistants = [r for r in rows if is_assistant(r)]
        if assistants and assistants[-1]["text"].strip():
            body.append("### Where the work landed (the final answer)")
            body.append("")
            body.append(disclose_trim(assistants[-1]["text"].strip(), MAX_FINAL_CHARS))
            body.append("")
        fences, seen = [], set()
        for r in rows:
            if not is_assistant(r):
                continue
            for lang, code in extract_fences(r["text"]):
                if code not in seen:
                    seen.add(code)
                    fences.append((lang, code))
        if fences:
            shown = fences[-MAX_FENCES:]
            if len(shown) == len(fences):
                body.append("### Code in play")
            else:
                body.append(f"### Code in play (the {len(shown)} most recent of {len(fences)} "
                            f"blocks - older versions are in the transcript)")
            body.append("")
            for lang, code in shown:
                body.append("```" + lang)
                body.append(disclose_trim(code, MAX_FENCE_CHARS))
                body.append("```")
                body.append("")
    else:  # standard
        asst_idx = [i for i, r in enumerate(rows) if is_assistant(r)]
        keep = set(asst_idx[-STANDARD_RECENT:])
        code_idx = [i for i in asst_idx if "```" in rows[i]["text"]]
        keep |= set(code_idx[-STANDARD_CODE:])
        body.append("### Selected exchanges (all my messages + the assistant replies that carry the work)")
        body.append("")
        for i, r in enumerate(rows):
            if is_user(r):
                if not r["text"].strip():
                    continue
                body.append("**Me**")
                body.append(disclose_trim(r["text"].strip(), MAX_USER_CHARS))
                body.append("")
            elif is_assistant(r) and i in keep:
                if asst_idx and i == asst_idx[-1]:
                    tag = " *(final answer)*"
                elif i in asst_idx[-STANDARD_RECENT:]:
                    tag = " *(recent)*"
                else:
                    tag = " *(kept: contains code)*"
                body.append(f"**Assistant**{tag}")
                body.append("")
                if r["text"].strip():
                    body.append(disclose_trim(r["text"].strip(), MAX_KEPT_CHARS))
                    body.append("")
                if r["think"]:
                    body.append(f"> thinking: {thinking_line(r['think'])}")
                    body.append("")
        earlier = len(asst_idx) - len(keep)
        if earlier > 0:
            body.append(f"({earlier:,} earlier assistant replies are not shown - they are all "
                        "in the full transcript and backup JSON.)")
            body.append("")

    manifest, seen = [], set()
    for r in rows:
        for kind, name, url in r.get("atts") or []:
            key = url or f"{name}|{kind}"
            if key in seen:
                continue
            seen.add(key)
            manifest.append((kind, name, url))
    if manifest:
        body.append("### Files referenced")
        body.append("")
        body.append("The CLI backup does not download files - these are the links from the "
                    "conversation (they expire on the website).")
        body.append("")
        body.append("| # | file | kind | link |")
        body.append("|---|---|---|---|")
        for i, (kind, name, url) in enumerate(manifest, 1):
            body.append(f"| {i} | {str(name).replace('|', chr(92) + '|')} | {kind} | {url or '—'} |")
        body.append("")

    trailing = []
    for r in reversed(rows):
        if not is_user(r):
            break
        if r["text"].strip():
            trailing.insert(0, " ".join(r["text"].strip().split()))
        if len(trailing) >= 3:
            break
    if trailing:
        body.append("### Still open")
        body.append("")
        for t in trailing:
            body.append(f'- "{disclose_trim(t, 300)}" — asked last, no reply yet')
        body.append("")

    text = "\n".join(body) + "\n"
    # estimate over the ASSEMBLED brief (preamble included) - it is what is
    # actually pasted, so the shown number is what it costs
    full = f"# Handoff brief\n\n{BRIEF_PREAMBLE}\n\n---\n\n{text}"
    tokens = max(1, (len(full) + 3) // 4)
    head = [
        "# Handoff brief",
        f"≈ {tokens:,} tokens ({len(full):,} chars) · 1 chat · {len(rows)} messages "
        f"distilled · built locally, {datetime.datetime.now().strftime('%Y-%m-%d %H:%M')}",
        "",
        BRIEF_PREAMBLE,
        "",
        "---",
        "",
    ]
    return "\n".join(head) + text


def linearize(messages, current_id=None):
    """Order message ids root->leaf along the active branch.

    When chat.history.currentId is present and resolves in messages, walk
    backward via parentId and reverse - that is the exact branch the website
    displays (falling back to the last-child walk only when currentId is
    absent). Iterative on purpose: the recursive walk overflowed Python's
    stack on linear chats of ~1000+ messages."""
    if current_id and current_id in messages:
        chain, seen, node = [], set(), current_id
        while node is not None and node in messages and node not in seen:
            seen.add(node)
            chain.append(node)
            node = messages[node].get("parentId")
        chain.reverse()
        return chain
    children = {}
    for k, m in messages.items():
        children.setdefault(m.get("parentId"), []).append(k)

    roots = children.get(None) or [k for k, m in messages.items()
                                   if not m.get("parentId")]
    order = []
    for r in roots or []:
        if r not in messages:
            continue
        node = r
        while node is not None and node in messages:
            order.append(node)
            kids = children.get(node) or []
            node = kids[-1] if kids else None
            if len(order) > len(messages):  # cycle guard for corrupt trees
                break
    return order or list(messages)


def safe_name(title):
    return re.sub(r"[^\w\s.-]", "", title or "untitled")[:50].strip().replace(" ", "_")


def render_reopen_page(chats, outdir, email, msg_counts=None):
    """Write reopen-chats.html - a plain-words, big-type index of every
    recovered chat that reopens it on the website with one click."""
    msg_counts = msg_counts or {}
    esc = lambda s: html.escape(str(s), quote=True)
    items = []
    for c in chats:
        cid = c["id"]
        title = c.get("title") or "(untitled)"
        segs = []
        t = pt_time(c.get("updated_at"))
        if t:
            segs.append("updated " + t)
        if msg_counts.get(cid):
            segs.append(f"{msg_counts[cid]} messages")
        meta = (f'<div class="d">{esc(" · ".join(segs))}</div>' if segs else "")
        items.append(
            '<li class="chat" data-title="%s">\n'
            '  <div class="meta"><div class="t">%s</div>%s</div>\n'
            '  <a class="open" href="https://chat.z.ai/c/%s" target="_blank" rel="noopener">Open &#8594;</a>\n'
            '</li>'
            % (esc(title.lower()), esc(title), meta, cid)
        )
    n = len(chats)
    page = REOPEN_PAGE.substitute(
        COUNTLABEL=f"{n} chat" + ("" if n == 1 else "s"),
        ACCOUNT=esc(email or "your z.ai account"),
        ITEMS="\n".join(items),
        GENERATED=datetime.datetime.now(PT_OFFSET).strftime("%Y-%m-%d %H:%M") + " PT",
    )
    with open(os.path.join(outdir, "reopen-chats.html"), "w", encoding="utf-8") as fh:
        fh.write(page)


def render_chat(chat_meta, detail, outdir):
    hist = (detail.get("chat") or {}).get("history") or {}
    messages = hist.get("messages") or {}
    order = linearize(messages, hist.get("currentId"))
    cid = chat_meta["id"]
    fname = f"{safe_name(chat_meta.get('title'))}__{cid[:8]}.md"
    n = 0
    with open(os.path.join(outdir, fname), "w", encoding="utf-8") as fh:
        fh.write(f"# {chat_meta.get('title')}\n\n")
        fh.write(f"- id: {cid}\n")
        fh.write(f"- direct url: https://chat.z.ai/c/{cid}\n")
        fh.write(f"- created: {pt_time(chat_meta.get('created_at'))}\n")
        fh.write(f"- updated: {pt_time(chat_meta.get('updated_at'))}\n\n---\n\n")
        for k in order:
            m = messages.get(k, {})
            vis, think, tools, _atts = message_parts(m)
            if not vis and not think:
                continue
            n += 1
            tstamp = pt_time(m.get("timestamp"))
            fh.write(f"## {(m.get('role') or '?').upper()}"
                     f"{'  (' + tstamp + ')' if tstamp else ''}\n\n")
            if think:
                fh.write(f"<details><summary>thinking</summary>\n\n{think[:4000]}\n\n</details>\n\n")
            if tools:
                fh.write(f"> tools used: {tools}\n\n")
            if vis:
                fh.write(vis + "\n\n")
    return fname, n


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def resolve_token(tok_arg):
    """Find a working session token. Returns (token, email) or (None, reason).

    reason: 'none' (no candidates), 'invalid' (guest/invalid only),
    'offline' (network error), 'rejected' (explicit token refused).
    All user messaging happens here so callers just handle the exit code.
    Validation is capped at 8 non-guest candidates: each try sends that
    token to chat.z.ai, and the leveldb scan also picks up JWTs belonging
    to unrelated sites - validating everything would ship those there too."""
    if tok_arg:
        email = jwt_email(tok_arg)
        try:
            if validate_token(tok_arg) is not None:
                return tok_arg, email
        except Exception as e:
            print(f"Couldn't reach chat.z.ai to check the token ({str(e)[:90]})."
                  " Check your connection and rerun.")
            return None, "offline"
        print("The provided token was rejected (401/403). Log in to chat.z.ai"
              " in the browser and get a fresh token.")
        return None, "rejected"
    print("Looking for a chat.z.ai session token in local browser storage...")
    cands = find_token_candidates()
    _blocked_hint()
    if not cands:
        print("  no candidate tokens found in any Chromium browser profile.")
    offline = None
    for c in cands[:8]:
        guest = " [GUEST session - not your real account]" \
            if c["email"].startswith("guest-") else ""
        print(f"  trying: {c['email']}  ({c['where']}){guest}")
        if c["email"].startswith("guest-"):
            continue
        try:
            if validate_token(c["token"]) is not None:
                return c["token"], c["email"]
        except Exception as e:
            offline = str(e)
    if offline:
        print(f"\nCouldn't reach chat.z.ai ({str(offline)[:90]})."
              " Check your connection and rerun.")
        return None, "offline"
    if cands:
        seen = [c["email"] for c in cands
                if not c["email"].startswith("guest-")][:3]
        if seen:
            print(f"\nFound saved sign-ins for {', '.join(seen)}, but none still"
                  " work. Log in to chat.z.ai in your browser (fresh login),"
                  " then rerun this script.")
        else:
            print("\nOnly guest tokens found. Log in to chat.z.ai in your"
                  " browser (fresh login), then rerun this script.")
        print("Or copy the token by hand: open chat.z.ai and open the developer"
              " console (F12 in Chrome, Edge, Brave and Firefox; in Safari:"
              " Settings > Advanced > \"Show features for web developers\","
              " then Option-Command-C), then type  copy(localStorage.token).")
        return None, "invalid"
    print("\nFallback: open chat.z.ai in your browser and open the developer"
          " console (F12 in Chrome, Edge, Brave and Firefox; in Safari:"
          " Settings > Advanced > \"Show features for web developers\", then"
          " Option-Command-C), type  copy(localStorage.token), and rerun"
          " with --token <value>.")
    return None, "none"


def run_brief(args):
    """--brief: distill one chat into a handoff brief for a cheap new start.
    Read-only like everything else; writes one markdown file and exits."""
    tok, email = resolve_token(args.token)
    if tok is None:
        return 2
    print(f"\nToken OK. Account: {email if email != 'unknown' else '(email not in token)'}")
    chats = list_all_chats(tok)
    chats.sort(key=lambda c: c.get("updated_at") or 0, reverse=True)
    sel = None
    if args.brief == "newest":
        sel = chats[0] if chats else None
    else:
        for c in chats:
            if c.get("id") == args.brief or str(c.get("id", "")).startswith(args.brief):
                sel = c
                break
    if sel is None:
        print(f"\nNo chat matches \"{args.brief}\" ({len(chats)} chats on the account).")
        return 3
    cid = sel["id"]
    title = sel.get("title") or "(untitled)"
    print(f"Building a {args.depth} handoff brief for \"{title}\"...")
    detail = api("GET", f"/chats/{cid}", tok)
    hist = (detail.get("chat") or {}).get("history") or {}
    messages = hist.get("messages") or {}
    ids = list(messages)
    for i in range(0, len(ids), 100):
        r = api("POST", f"/chats/{cid}/messages/batch", tok,
                {"ids": ids[i:i + 100]})
        data = (r or {}).get("data") or {}
        for k, cm in data.items():
            if k in messages:
                messages[k]["content_detail"] = cm
        time.sleep(0.4)
    rows = []
    for k in linearize(messages, hist.get("currentId")):
        m = messages.get(k, {})
        vis, think, tools, atts = message_parts(m)
        if not vis and not think:
            continue
        rows.append({
            "role": (m.get("role") or "?").upper(),
            "text": vis,
            "think": think,
            "tools": tools,
            "atts": atts,
        })
    if not rows:
        print("This chat has no message content to distill.")
        return 3
    md = build_brief_markdown(title, pt_time(sel.get("updated_at")), rows, args.depth)
    outdir = args.out or "."
    os.makedirs(outdir, exist_ok=True)
    path = os.path.join(outdir, f"brief-{cid[:8]}.md")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(md)
    print(f"\nDone: {os.path.abspath(path)}")
    print(f"≈ {max(1, (len(md) + 3) // 4):,} tokens ({len(md):,} chars) "
          f"from {len(rows)} messages.")
    print("Paste the file's contents into a NEW chat on chat.z.ai to continue")
    print("with a fraction of the tokens the full transcript would cost.")
    return 0


def main():
    ap = argparse.ArgumentParser(description="Recover chat.z.ai conversations "
                                             "when the sidebar list is empty.")
    ap.add_argument("--token", help="session token (JWT) if auto-discovery fails")
    ap.add_argument("--out", default=None, help="output folder (default: zai-chat-recovery-<date>)")
    ap.add_argument("--limit", type=int, default=0, help="recover only the N most recent chats (testing)")
    ap.add_argument("--open", type=int, default=0, metavar="N",
                    help="after saving, open the N most recent chats in your default browser "
                         "(the browser must be logged in to chat.z.ai)")
    ap.add_argument("--brief", metavar="CHAT", default=None,
                    help="distill one chat into a handoff brief for starting a new conversation "
                         "cheaply (chat id, id prefix, or 'newest'); writes brief-<id>.md into "
                         "--out (default: the current folder) and skips the full recovery")
    ap.add_argument("--depth", choices=("brief", "standard", "full"), default="standard",
                    help="handoff brief depth (default: standard)")
    args = ap.parse_args()

    print("Z.ai chat recovery (read-only). Requests go to chat.z.ai only.\n")

    if args.brief:
        return run_brief(args)

    # --- 1. obtain a working token -----------------------------------------
    tok, email = resolve_token(args.token)
    if tok is None:
        return 2

    print(f"\nToken OK. Account: {email if email != 'unknown' else '(email not in token)'}")

    # --- 2. list + fetch ----------------------------------------------------
    chats = list_all_chats(tok)
    if not chats:
        print("\nThe API returned an EMPTY list. If you did have conversations,"
              " they may live under a different login method (e.g. another Google"
              " account). Log in to chat.z.ai with that account in the browser,"
              " then rerun.")
        return 3
    chats.sort(key=lambda c: c.get("updated_at") or 0, reverse=True)
    if args.limit:
        chats = chats[:args.limit]
    print(f"Found {len(chats)} conversations. Fetching contents "
          f"(about {1 + 2 * len(chats)} requests, gentle pacing)...")

    outdir = args.out or ("zai-chat-recovery-"
                          + datetime.datetime.now().strftime("%Y%m%d-%H%M%S"))
    os.makedirs(outdir, exist_ok=True)

    index_lines, url_lines, done, failed = [], [], 0, 0
    msg_counts = {}
    for c in chats:
        cid = c["id"]
        try:
            detail = api("GET", f"/chats/{cid}", tok)
            messages = (detail.get("chat") or {}).get("history", {}).get("messages", {})
            ids = list(messages)
            for i in range(0, len(ids), 100):
                r = api("POST", f"/chats/{cid}/messages/batch", tok,
                        {"ids": ids[i:i + 100]})
                data = (r or {}).get("data") or {}
                for k, cm in data.items():
                    if k in messages:
                        messages[k]["content_detail"] = cm
                time.sleep(0.4)
            with open(os.path.join(outdir, f"{cid}.json"), "w", encoding="utf-8") as fh:
                json.dump(detail, fh, indent=2, ensure_ascii=False)
            fname, n = render_chat(c, detail, outdir)
            done += 1
            msg_counts[cid] = n
            t = pt_time(c.get("updated_at"))
            index_lines.append(f"- [{c.get('title')}]({fname}) - {n} messages, updated {t}")
            url_lines.append(f"| {len(index_lines)} | {c.get('title')} | {t} "
                             f"| https://chat.z.ai/c/{cid} |")
            print(f"  [{done}/{len(chats)}] {str(c.get('title'))[:50]} ({n} messages)")
        except Exception as e:
            failed += 1
            print(f"  FAILED {cid[:8]}: {str(e)[:80]}")
        time.sleep(0.4)

    with open(os.path.join(outdir, "INDEX.md"), "w", encoding="utf-8") as fh:
        fh.write(f"# Recovered z.ai conversations ({done} chats)\n\n"
                 f"Account: {email}\nRecovered: {datetime.datetime.now(PT_OFFSET):%Y-%m-%d %H:%M} PT\n\n"
                 + "\n".join(index_lines) + "\n")
    with open(os.path.join(outdir, "chat-urls.md"), "w", encoding="utf-8") as fh:
        fh.write("# Direct chat URLs\n\n| # | Title | Updated | URL |\n|---|---|---|---|\n"
                 + "\n".join(url_lines) + "\n")
    render_reopen_page(chats, outdir, email, msg_counts)

    print(f"\nDone. {done} chats recovered, {failed} failed.")
    print(f"Output folder: {os.path.abspath(outdir)}")
    print("Open INDEX.md first. reopen-chats.html is the one-click way back to your")
    print("chats on the website - it works even while the sidebar list is empty.")
    print("Or rerun with --open 10 to reopen the 10 newest chats in your browser.")

    if args.open > 0 and chats:
        n = min(args.open, len(chats))
        print(f"\nOpening the {n} most recent chat(s) in your default browser, one per tab.")
        print(f"Make sure that browser is logged in to chat.z.ai as {email}.")
        for c in chats[:n]:
            print(f"  opening: {(c.get('title') or 'untitled')[:50]}")
            webbrowser.open(f"https://chat.z.ai/c/{c['id']}", new=2)
            time.sleep(0.8)
        print("If a tab shows a sign-in page: log in there, then reopen it from reopen-chats.html.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
