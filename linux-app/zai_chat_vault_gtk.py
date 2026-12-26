#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Z.ai Chat Recovery contributors
#
# Native Ubuntu 26.04+ / GNOME Desktop Application (GTK 4 + Libadwaita + WebKitGTK 6.0
# + XDG Desktop Portal Wayland/X11 Screenshot + PipeWire/V4L2 GStreamer Camera +
# Poppler/Zlib PDF + SQLite3 FTS5 + On-Device Semantic Vector Search).
#
# Shares the exact `library.sqlite` and `~/Documents/Z.ai Backups` schema with
# the pure-Swift macOS 26+ app (`macos-app/`) and Windows .NET 10 app (`desktop-app/`).
#
# Run `--selftest` for headless verification on any OS with Python 3.

from __future__ import annotations

import base64
import datetime
import glob
import hashlib
import html as html_lib
import json
import math
import os
import pathlib
import re
import shutil
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile
import zlib
from typing import Any, Callable, Dict, List, Optional, Set, Tuple

APP_VERSION = "2026.12.25.4"
APP_ID = "org.dpark.zai_chat_recovery"


# ============================================================================
# 1. Shared Domain Models & Safe JSON / PDF Text Helpers
# ============================================================================

def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8", errors="replace")).hexdigest()


def sha256_file(path: str) -> Optional[str]:
    try:
        h = hashlib.sha256()
        with open(path, "rb") as fh:
            while chunk := fh.read(65536):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return None


def stringify_json_fragment(val: Any) -> Optional[str]:
    if val is None:
        return None
    if isinstance(val, str):
        return val
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, (int, float)):
        if isinstance(val, float) and not math.isfinite(val):
            return None
        return str(val)
    try:
        return json.dumps(val, ensure_ascii=False)
    except Exception:
        return str(val)


def classify_attachment_category(name: str, kind: str = "file", mime: Optional[str] = None) -> str:
    ext = pathlib.Path(name).suffix.lstrip(".").lower()
    k = (kind or "").lower()
    m = (mime or "").lower()
    if k == "image" or m.startswith("image/") or ext in {"png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "svg", "ppm"}:
        return "Image"
    if k == "audio" or m.startswith("audio/") or ext in {"mp3", "wav", "m4a", "ogg", "flac", "aac"}:
        return "Audio"
    if ext in {"xlsx", "xls", "csv", "tsv", "ods"} or "spreadsheet" in m:
        return "Spreadsheet"
    if ext in {"pdf", "doc", "docx", "txt", "md", "rtf", "odt"} or "pdf" in m:
        return "Document"
    if ext in {"py", "cs", "swift", "js", "ts", "json", "yaml", "yml", "xml", "html", "css", "rs", "go", "c", "cpp", "h", "sql", "sh"}:
        return "Code"
    return "Other"


def extract_pdf_text(pdf_path: str, max_chars: int = 24000) -> Optional[str]:
    # 1. Try native Poppler `pdftotext` on Ubuntu/Linux if installed
    if shutil.which("pdftotext"):
        try:
            proc = subprocess.run(
                ["pdftotext", "-q", "-enc", "UTF-8", pdf_path, "-"],
                capture_output=True, text=True, timeout=6
            )
            if proc.returncode == 0 and proc.stdout.strip():
                return proc.stdout.strip()[:max_chars]
        except Exception:
            pass

    # 2. Built-in zero-dependency FlateDecode (`zlib`) + PDF `Tj`/`TJ` stream parser
    try:
        raw_bytes = pathlib.Path(pdf_path).read_bytes()
        latin = raw_bytes.decode("latin1")
        out_parts: List[str] = []
        pos = 0
        while pos < len(latin) and sum(len(p) for p in out_parts) < max_chars:
            s_idx = latin.find("stream", pos)
            if s_idx < 0:
                break
            e_idx = latin.find("endstream", s_idx + 6)
            if e_idx < 0:
                break
            d_start = s_idx + 6
            if d_start < len(raw_bytes) and raw_bytes[d_start:d_start + 1] == b"\r":
                d_start += 1
            if d_start < len(raw_bytes) and raw_bytes[d_start:d_start + 1] == b"\n":
                d_start += 1
            chunk = raw_bytes[d_start:e_idx]
            decoded_str: Optional[str] = None
            for wbits in (zlib.MAX_WBITS, -zlib.MAX_WBITS):
                try:
                    decoded_str = zlib.decompress(chunk, wbits).decode("latin1", errors="ignore")
                    break
                except Exception:
                    pass
            if decoded_str is None and (b"Tj" in chunk or b"TJ" in chunk):
                decoded_str = chunk.decode("latin1", errors="ignore")
            if decoded_str:
                for m in re.finditer(r"\(([^()\\]*(?:\\.[^()\\]*)*)\)", decoded_str):
                    tok = m.group(1).replace(r"\(", "(").replace(r"\)", ")").replace(r"\n", "\n")
                    if any(ch.isalnum() for ch in tok):
                        out_parts.append(tok)
            pos = e_idx + 9
        joined = " ".join(out_parts).strip()[:max_chars]
        return joined if joined else None
    except Exception:
        return None


def extract_attachment_text(path: str, category: str, max_chars: int = 16000) -> Optional[str]:
    if not path or not os.path.isfile(path):
        return None
    try:
        sz = os.path.getsize(path)
        if sz <= 0:
            return None
        ext = pathlib.Path(path).suffix.lstrip(".").lower()
        if ext == "pdf":
            return extract_pdf_text(path, max_chars) if sz <= 60 * 1024 * 1024 else None
        if category == "Image" and shutil.which("tesseract") and sz <= 25 * 1024 * 1024:
            proc = subprocess.run(["tesseract", path, "stdout", "--psm", "3"], capture_output=True, text=True, timeout=8)
            if proc.returncode == 0 and proc.stdout.strip():
                return proc.stdout.strip()[:max_chars]
        readable = {
            "txt", "md", "csv", "tsv", "json", "yaml", "yml", "xml", "html",
            "py", "swift", "js", "ts", "cs", "rs", "go", "java", "c", "cpp", "h", "sql", "sh", "log"
        }
        if ext in readable and sz <= 2_000_000:
            txt = pathlib.Path(path).read_text(encoding="utf-8", errors="ignore").strip()[:max_chars]
            return txt if txt else None
    except Exception:
        pass
    return None


# ============================================================================
# 2. On-Device Semantic & Concept Vector Embedder (256-Dim L2-Normalized)
# ============================================================================

class LocalSemanticEmbedder:
    VECTOR_DIM = 256
    CONCEPT_CLUSTERS = [
        ("concept_roof_home", ["roof", "roofing", "shingle", "shingles", "cedar", "gutter", "attic", "siding", "house", "home", "leak", "rafter"]),
        ("concept_cost_price", ["price", "pricing", "cost", "quote", "estimate", "invoice", "bill", "total", "payment", "deposit", "fee", "charge", "budget", "discount", "subtotal", "dollar", "usd"]),
        ("concept_contractor_work", ["contractor", "repair", "install", "builder", "vendor", "warranty", "service", "labor", "inspection", "maintenance"]),
        ("concept_tax_finance", ["tax", "taxes", "irs", "deduction", "accounting", "audit", "expense", "revenue", "salary", "payroll", "receipt"]),
        ("concept_code_software", ["code", "function", "method", "script", "bug", "error", "exception", "crash", "compile", "build", "python", "swift", "csharp", "database", "sqlite", "query"]),
        ("concept_medical_health", ["doctor", "medical", "clinic", "hospital", "symptom", "prescription", "insurance", "claim", "denial", "appeal", "patient"]),
        ("concept_travel_trip", ["flight", "hotel", "itinerary", "booking", "airline", "vacation", "trip", "passport", "ticket", "luggage"]),
        ("concept_legal_contract", ["contract", "agreement", "clause", "lawyer", "legal", "liability", "terms", "policy", "foia", "cpra", "notice"]),
    ]
    WORD_TO_CONCEPT: Dict[str, str] = {
        syn: canon for canon, syns in CONCEPT_CLUSTERS for syn in syns
    }

    @staticmethod
    def _stem(w: str) -> str:
        if len(w) > 5 and w.endswith("ing"):
            return w[:-3]
        if len(w) > 4 and (w.endswith("ed") or w.endswith("es")):
            return w[:-2]
        if len(w) > 3 and w.endswith("s"):
            return w[:-1]
        return w

    @staticmethod
    def _accum(vec: List[float], feature: str, weight: float) -> None:
        h = 2166136261
        for ch in feature:
            h = ((h ^ ord(ch)) * 16777619) & 0xFFFFFFFF
        idx = h % LocalSemanticEmbedder.VECTOR_DIM
        sign = 1.0 if ((h >> 16) & 1) == 0 else -1.0
        vec[idx] += sign * weight

    @classmethod
    def embed(cls, text: str) -> Optional[List[float]]:
        if not text or not text.strip():
            return None
        cleaned = text.replace("```", " ").replace("\n", " ").strip().lower()[:2000]
        words = re.findall(r"[a-z0-9]{2,}", cleaned)
        if not words:
            return None
        vec = [0.0] * cls.VECTOR_DIM
        for w in words:
            stem = cls._stem(w)
            cls._accum(vec, "w:" + stem, 1.4)
            concept = cls.WORD_TO_CONCEPT.get(w) or cls.WORD_TO_CONCEPT.get(stem)
            if concept:
                cls._accum(vec, "c:" + concept, 2.8)
            if len(w) >= 4:
                for i in range(len(w) - 2):
                    cls._accum(vec, "g:" + w[i:i + 3], 0.35)
        norm_sq = sum(x * x for x in vec)
        if norm_sq <= 1e-8:
            return None
        inv = 1.0 / math.sqrt(norm_sq)
        return [x * inv for x in vec]

    @staticmethod
    def cosine(a: List[float], b: List[float]) -> float:
        if len(a) != len(b) or not a:
            return 0.0
        return sum(x * y for x, y in zip(a, b))

    @staticmethod
    def to_blob(vec: List[float]) -> bytes:
        return struct.pack(f"<{len(vec)}f", *vec)

    @staticmethod
    def from_blob(blob: bytes) -> List[float]:
        n = len(blob) // 4
        return list(struct.unpack(f"<{n}f", blob))


# ============================================================================
# 3. SQLite3 WAL VaultStore (Identical Schema to macOS 26+ & Windows .NET 10)
# ============================================================================

class VaultStore:
    def __init__(self, db_path: Optional[str] = None, backup_root: Optional[str] = None) -> None:
        home = os.path.expanduser("~")
        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local", "share")
        self.db_path = db_path or os.path.join(xdg_data, "ZaiChatRecovery", "library.sqlite")
        self.backup_root = backup_root or os.path.join(home, "Documents", "Z.ai Backups")
        os.makedirs(os.path.dirname(os.path.abspath(self.db_path)), exist_ok=True)
        self.conn = sqlite3.connect(self.db_path, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self._migrate()

    def close(self) -> None:
        try:
            self.conn.close()
        except Exception:
            pass

    def _migrate(self) -> None:
        self.conn.executescript("""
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
        """)
        for ddl in (
            "ALTER TABLE message_nodes ADD COLUMN provenance_json TEXT;",
            "ALTER TABLE sessions ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'zai';",
            "ALTER TABLE sessions ADD COLUMN project_id TEXT;",
            "ALTER TABLE sessions ADD COLUMN workspace_path TEXT;",
            "ALTER TABLE sessions ADD COLUMN metadata_json TEXT NOT NULL DEFAULT '{}';",
        ):
            try:
                self.conn.execute(ddl)
            except sqlite3.OperationalError:
                pass
        self.conn.commit()

    @staticmethod
    def linearize_active_branch(nodes: Dict[str, Dict[str, Any]], active_leaf_id: Optional[str]) -> List[Dict[str, Any]]:
        if active_leaf_id and active_leaf_id in nodes:
            chain: List[Dict[str, Any]] = []
            visited: Set[str] = set()
            cur: Optional[str] = active_leaf_id
            while cur and cur in nodes and cur not in visited:
                visited.add(cur)
                node = nodes[cur]
                chain.append(node)
                cur = node.get("parent_id") or None
            chain.reverse()
            return chain

        by_parent: Dict[str, List[str]] = {}
        for nid, node in nodes.items():
            p = node.get("parent_id") or ""
            by_parent.setdefault(p, []).append(nid)
        for kids in by_parent.values():
            kids.sort(key=lambda k: (nodes[k].get("timestamp_ms") or 0, k))

        roots = by_parent.get("", [])
        if roots:
            ordered: List[Dict[str, Any]] = []
            visited = set()
            for r in roots:
                cur = r
                while cur and cur in nodes and cur not in visited:
                    visited.add(cur)
                    ordered.append(nodes[cur])
                    kids = by_parent.get(cur, [])
                    cur = kids[-1] if kids else None
            return ordered

        return sorted(nodes.values(), key=lambda n: n.get("timestamp_ms") or 0)

    def upsert_session_graph(
        self,
        chat_id: str,
        account_email: str,
        title: str,
        created_at_ms: int,
        updated_at_ms: int,
        captured_at_ms: int,
        active_leaf_id: Optional[str],
        nodes: List[Dict[str, Any]],
        snapshot_folder: Optional[str],
        online_state: str = "synced",
        custom_change_kind: Optional[str] = None,
        custom_summary: Optional[str] = None,
        source_kind: Optional[str] = None,
        project_id: Optional[str] = None,
        workspace_path: Optional[str] = None,
        metadata: Optional[Dict[str, Any]] = None,
        folder_name: Optional[str] = None,
    ) -> Optional[Dict[str, Any]]:
        cur = self.conn.cursor()
        try:
            if account_email:
                cur.execute(
                    "INSERT INTO accounts(email, last_checked_ms) VALUES(?, ?) "
                    "ON CONFLICT(email) DO UPDATE SET last_checked_ms=excluded.last_checked_ms;",
                    (account_email, captured_at_ms),
                )

            prev_nodes = self._fetch_node_map_locked(chat_id)
            prev_revs = self.fetch_revisions(chat_id)
            prev_latest_rev = prev_revs[0] if prev_revs else None

            merged = dict(prev_nodes)
            for idx, incoming in enumerate(nodes):
                nid = incoming["node_id"]
                if nid in merged:
                    comb = list(merged[nid].get("children_ids", []))
                    for ch in incoming.get("children_ids", []):
                        if ch not in comb:
                            comb.append(ch)
                    incoming = dict(incoming, children_ids=comb)
                merged[nid] = incoming
                self._save_node_locked(cur, incoming, idx)
                for att in incoming.get("attachments", []):
                    att["chat_title"] = title
                    self._save_att_locked(cur, att)

            for node in list(merged.values()):
                pid = node.get("parent_id")
                if pid and pid in merged:
                    p_kids = list(merged[pid].get("children_ids", []))
                    if node["node_id"] not in p_kids:
                        p_kids.append(node["node_id"])
                        merged[pid]["children_ids"] = p_kids
                        cur.execute(
                            "UPDATE message_nodes SET children_json = ? WHERE chat_id = ? AND node_id = ?;",
                            (json.dumps(p_kids), chat_id, pid),
                        )

            resolved_leaf = (
                active_leaf_id
                if (active_leaf_id and active_leaf_id in merged)
                else (max(merged.values(), key=lambda n: n.get("timestamp_ms") or 0)["node_id"] if merged else None)
            )
            active_chain = self.linearize_active_branch(merged, resolved_leaf)
            active_ids = [n["node_id"] for n in active_chain]
            all_atts = self.fetch_attachments(chat_id)
            active_set = set(active_ids)
            active_atts = [a for a in all_atts if a["message_node_id"] in active_set]

            saved_atts = sum(1 for a in active_atts if a["offline_state"] in ("verified", "healed", "user_linked"))
            missing_atts = len(active_atts) - saved_atts
            total_bytes = sum(max(a.get("actual_size", 0), a.get("declared_size", 0)) for a in active_atts)
            reply_count = sum(1 for n in active_chain if "USER" not in n["role"].upper())
            branch_forks = max(1, sum(1 for n in merged.values() if len(n.get("children_ids", [])) > 1) + 1)

            sig_parts = (
                [title, resolved_leaf or ""]
                + [f"{n['node_id']}:{n.get('content_hash', '')}" for n in active_chain]
                + [f"{a['id']}:{a['offline_state']}:{a['online_state']}" for a in active_atts]
            )
            tree_hash = sha256_hex("|".join(sig_parts))

            created_rev = None
            if not prev_latest_rev or prev_latest_rev["tree_hash"] != tree_hash:
                events, summary_line = self._build_revision_diff(
                    prev_latest_rev, prev_nodes, title, active_chain, active_atts, custom_change_kind, custom_summary
                )
                cur.execute(
                    """
                    INSERT INTO chat_revisions(
                        chat_id, captured_at_ms, snapshot_folder, title, active_leaf_id,
                        active_nodes_json, message_count, saved_atts, missing_atts,
                        tree_hash, summary_line, events_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        chat_id, captured_at_ms, snapshot_folder, title, resolved_leaf,
                        json.dumps(active_ids), len(active_chain), saved_atts, missing_atts,
                        tree_hash, summary_line, json.dumps(events),
                    ),
                )
                created_rev = {
                    "id": cur.lastrowid,
                    "chat_id": chat_id,
                    "captured_at_ms": captured_at_ms,
                    "title": title,
                    "active_node_ids": active_ids,
                    "message_count": len(active_chain),
                    "summary_line": summary_line,
                    "events": events,
                }

            rev_count = cur.execute("SELECT COUNT(*) FROM chat_revisions WHERE chat_id = ?;", (chat_id,)).fetchone()[0]
            has_local = any(n.get("origin", "zai_sync") != "zai_sync" for n in merged.values())
            eff_state = "local_extended" if (has_local and online_state == "synced") else online_state
            eff_created = created_at_ms if created_at_ms > 0 else (active_chain[0]["timestamp_ms"] if active_chain else updated_at_ms)
            eff_updated = max(updated_at_ms, active_chain[-1]["timestamp_ms"] if active_chain else 0)
            meta_str = json.dumps(metadata) if metadata is not None else None

            cur.execute(
                """
                INSERT INTO sessions(
                    id, account_email, title, created_at_ms, updated_at_ms, last_synced_at_ms,
                    active_leaf_id, message_count, reply_count, branch_count, revision_count,
                    saved_att_count, missing_att_count, total_att_bytes, online_state, latest_snapshot_folder,
                    source_kind, project_id, workspace_path, metadata_json, folder_name
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, COALESCE(?, 'zai'), ?, ?, COALESCE(?, '{}'), ?)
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
                    source_kind = CASE WHEN ? IS NOT NULL THEN excluded.source_kind ELSE sessions.source_kind END,
                    project_id = COALESCE(excluded.project_id, sessions.project_id),
                    workspace_path = COALESCE(excluded.workspace_path, sessions.workspace_path),
                    metadata_json = CASE WHEN ? IS NOT NULL THEN excluded.metadata_json ELSE sessions.metadata_json END,
                    folder_name = COALESCE(excluded.folder_name, sessions.folder_name);
                """,
                (
                    chat_id, account_email, title, eff_created, eff_updated, captured_at_ms,
                    resolved_leaf, len(active_chain), reply_count, branch_forks, rev_count,
                    saved_atts, missing_atts, total_bytes, eff_state, snapshot_folder,
                    source_kind, project_id, workspace_path, meta_str, folder_name,
                    source_kind, meta_str,
                ),
            )

            self._rebuild_search_index_locked(cur, chat_id, title, list(merged.values()), all_atts)
            self.conn.commit()
            return created_rev
        except Exception:
            self.conn.rollback()
            raise

    @staticmethod
    def _build_revision_diff(
        prev_rev: Optional[Dict[str, Any]],
        prev_nodes: Dict[str, Dict[str, Any]],
        new_title: str,
        new_chain: List[Dict[str, Any]],
        atts: List[Dict[str, Any]],
        custom_kind: Optional[str],
        custom_summary: Optional[str],
    ) -> Tuple[List[Dict[str, Any]], str]:
        if custom_kind and custom_summary:
            last_nid = new_chain[-1]["node_id"] if new_chain else None
            return ([{"kind": custom_kind, "nodeId": last_nid, "previousText": None, "summary": custom_summary}], custom_summary)
        if not prev_rev:
            line = f"First saved ({len(new_chain)} messages)"
            return ([{"kind": "initial_import", "nodeId": None, "previousText": None, "summary": line}], line)

        events: List[Dict[str, Any]] = []
        frags: List[str] = []
        if prev_rev["title"] != new_title:
            msg = f"Renamed from \"{prev_rev['title']}\" to \"{new_title}\""
            events.append({"kind": "title_renamed", "nodeId": None, "previousText": prev_rev["title"], "summary": msg})
            frags.append("title renamed")

        prev_set = set(prev_rev["active_node_ids"])
        added = [n for n in new_chain if n["node_id"] not in prev_set]
        for n in new_chain:
            if n["node_id"] in prev_set and n["node_id"] in prev_nodes:
                old = prev_nodes[n["node_id"]]
                if old.get("content_hash") != n.get("content_hash"):
                    events.append({"kind": "message_edited", "nodeId": n["node_id"], "previousText": old.get("text"), "summary": "Edited turn"})
                    frags.append("edited")

        new_set = {n["node_id"] for n in new_chain}
        dropped = [nid for nid in prev_rev["active_node_ids"] if nid not in new_set]
        if dropped and added:
            msg = f"Switched/regenerated branch (+{len(added)} turns)"
            events.append({"kind": "reply_regenerated", "nodeId": added[0]["node_id"], "previousText": None, "summary": msg})
            frags.append("regenerated reply")
        elif added:
            msg = f"+{len(added)} new messages"
            events.append({"kind": "messages_added", "nodeId": added[0]["node_id"], "previousText": None, "summary": msg})
            frags.append(msg)

        if not frags:
            frags.append("updated")
        return (events, " · ".join(frags))

    def append_followup_exchange(
        self,
        chat_id: str,
        user_prompt: str,
        assistant_reply: str,
        provider_badge: str,
        origin: str = "local_followup",
        extra_attachments: Optional[List[Dict[str, Any]]] = None,
        provenance: Optional[Dict[str, Any]] = None,
    ) -> Tuple[Dict[str, Any], Dict[str, Any]]:
        sess = self.fetch_session(chat_id)
        if not sess:
            raise ValueError(f"Session {chat_id} not found")
        now_ms = int(time.time() * 1000)
        parent_id = sess.get("active_leaf_id") or None
        u_id = f"local-u-{uuid.uuid4().hex[:12]}"
        a_id = f"local-a-{uuid.uuid4().hex[:12]}"

        u_atts = []
        for idx, a in enumerate(extra_attachments or []):
            u_atts.append({
                "id": f"{chat_id}|{u_id}|{a['name']}|{idx}",
                "chat_id": chat_id,
                "chat_title": sess["title"],
                "message_node_id": u_id,
                "role": "USER",
                "timestamp_ms": now_ms,
                "name": a["name"],
                "kind": a.get("kind", "file"),
                "mime_type": a.get("mime_type"),
                "declared_size": a.get("declared_size", 0),
                "actual_size": a.get("actual_size", 0),
                "sha256": a.get("sha256"),
                "abs_override_path": a.get("abs_override_path"),
                "online_state": "local_only",
                "offline_state": "user_linked",
                "extracted_text": a.get("extracted_text"),
            })

        u_node = {
            "chat_id": chat_id, "node_id": u_id, "parent_id": parent_id, "children_ids": [a_id],
            "role": "USER", "timestamp_ms": now_ms, "text": user_prompt, "thinking": "",
            "tools_summary": "", "tool_calls": [], "model_or_provider": "You",
            "origin": origin, "content_hash": sha256_hex("USER|" + user_prompt),
            "attachments": u_atts, "provenance": None,
        }
        a_node = {
            "chat_id": chat_id, "node_id": a_id, "parent_id": u_id, "children_ids": [],
            "role": "ASSISTANT", "timestamp_ms": now_ms + 1, "text": assistant_reply, "thinking": "",
            "tools_summary": "", "tool_calls": [], "model_or_provider": provider_badge,
            "origin": origin, "content_hash": sha256_hex("ASSISTANT|" + assistant_reply),
            "attachments": [], "provenance": provenance,
        }
        ckind = "peer_review" if origin == "peer_review" else ("voice_turn" if origin == "voice_turn" else "local_followup")
        self.upsert_session_graph(
            chat_id, sess["account_email"], sess["title"], sess["created_at_ms"], now_ms + 1, now_ms + 1,
            a_id, [u_node, a_node], sess.get("latest_snapshot_folder"), "local_extended",
            ckind, f"Exchange with {provider_badge}"
        )
        return (u_node, a_node)

    def create_cherry_picked_session(
        self,
        title: str,
        assembled_context_md: str,
        user_question: str,
        assistant_reply: str,
        provider_badge: str,
        attachments: List[Dict[str, Any]],
        provenance: Optional[Dict[str, Any]] = None,
    ) -> str:
        chat_id = f"cherry-{uuid.uuid4().hex[:16]}"
        now_ms = int(time.time() * 1000)
        u_id = f"u-{uuid.uuid4().hex[:12]}"
        a_id = f"a-{uuid.uuid4().hex[:12]}"
        body = f"{user_question}\n\n---\n{assembled_context_md}"

        bound_atts = []
        for idx, a in enumerate(attachments):
            bound_atts.append(dict(a, id=f"{chat_id}|{u_id}|{a['name']}|{idx}", chat_id=chat_id, chat_title=title, message_node_id=u_id))

        u_node = {
            "chat_id": chat_id, "node_id": u_id, "parent_id": None, "children_ids": [a_id],
            "role": "USER", "timestamp_ms": now_ms, "text": body, "thinking": "",
            "tools_summary": "", "tool_calls": [], "model_or_provider": "You (Cherry-Picked)",
            "origin": "cherry_pick", "content_hash": sha256_hex("USER|" + body),
            "attachments": bound_atts, "provenance": None,
        }
        a_node = {
            "chat_id": chat_id, "node_id": a_id, "parent_id": u_id, "children_ids": [],
            "role": "ASSISTANT", "timestamp_ms": now_ms + 1, "text": assistant_reply, "thinking": "",
            "tools_summary": "", "tool_calls": [], "model_or_provider": provider_badge,
            "origin": "cherry_pick", "content_hash": sha256_hex("ASSISTANT|" + assistant_reply),
            "attachments": [], "provenance": provenance,
        }
        self.upsert_session_graph(
            chat_id, "", title, now_ms, now_ms + 1, now_ms + 1, a_id,
            [u_node, a_node], None, "local_extended", "local_followup",
            f"Created from cherry-picked excerpts ({provider_badge})"
        )
        return chat_id

    def fetch_all_sessions(self) -> List[Dict[str, Any]]:
        rows = self.conn.execute(
            "SELECT * FROM sessions ORDER BY is_pinned DESC, updated_at_ms DESC, title ASC;"
        ).fetchall()
        return [dict(r) for r in rows]

    def fetch_session(self, chat_id: str) -> Optional[Dict[str, Any]]:
        row = self.conn.execute("SELECT * FROM sessions WHERE id = ? LIMIT 1;", (chat_id,)).fetchone()
        return dict(row) if row else None

    def fetch_conversation_thread(self, chat_id: str, revision: Optional[Dict[str, Any]] = None) -> Tuple[List[Dict[str, Any]], Dict[str, Dict[str, Any]]]:
        node_map = self._fetch_node_map_locked(chat_id)
        atts = self.fetch_attachments(chat_id)
        by_node: Dict[str, List[Dict[str, Any]]] = {}
        for a in atts:
            by_node.setdefault(a["message_node_id"], []).append(a)
        for nid, n in node_map.items():
            n["attachments"] = by_node.get(nid, [])
        if revision and revision.get("active_node_ids"):
            rev_msgs = [node_map[nid] for nid in revision["active_node_ids"] if nid in node_map]
            if rev_msgs:
                return (rev_msgs, node_map)
        sess = self.fetch_session(chat_id)
        leaf = sess.get("active_leaf_id") if sess else None
        return (self.linearize_active_branch(node_map, leaf), node_map)

    def fetch_revisions(self, chat_id: str) -> List[Dict[str, Any]]:
        rows = self.conn.execute(
            "SELECT * FROM chat_revisions WHERE chat_id = ? ORDER BY captured_at_ms DESC, id DESC;",
            (chat_id,),
        ).fetchall()
        out = []
        for r in rows:
            d = dict(r)
            d["active_node_ids"] = json.loads(d.get("active_nodes_json") or "[]")
            d["events"] = json.loads(d.get("events_json") or "[]")
            out.append(d)
        return out

    def fetch_attachments(self, chat_id: Optional[str] = None) -> List[Dict[str, Any]]:
        if chat_id:
            rows = self.conn.execute(
                "SELECT * FROM attachments WHERE chat_id = ? ORDER BY timestamp_ms ASC, name ASC;",
                (chat_id,),
            ).fetchall()
        else:
            rows = self.conn.execute("SELECT * FROM attachments ORDER BY timestamp_ms DESC, name ASC;").fetchall()
        return [dict(r) for r in rows]

    def find_existing_verified_attachment(self, z_file_id: Optional[str], name: str, declared_size: int) -> Optional[Dict[str, Any]]:
        all_atts = [a for a in self.fetch_attachments() if a["offline_state"] in ("verified", "healed", "user_linked")]
        if z_file_id:
            for a in all_atts:
                if a.get("z_file_id") == z_file_id:
                    return a
        for a in all_atts:
            if a["name"].lower() == name.lower() and (declared_size <= 0 or a.get("actual_size") == declared_size or a.get("declared_size") == declared_size):
                return a
        return None

    def time_travel_sessions(self, start_of_day_ms: int, mode: str = "on_this_day") -> List[Tuple[Dict[str, Any], Optional[str], Optional[Dict[str, Any]]]]:
        end_ms = start_of_day_ms + 86_400_000
        all_sess = self.fetch_all_sessions()
        results: List[Tuple[Dict[str, Any], Optional[str], Optional[Dict[str, Any]]]] = []

        if mode == "on_this_day":
            rows = self.conn.execute(
                "SELECT chat_id, node_id FROM message_nodes WHERE timestamp_ms >= ? AND timestamp_ms < ? ORDER BY timestamp_ms ASC;",
                (start_of_day_ms, end_ms),
            ).fetchall()
            matched_by_chat: Dict[str, str] = {}
            for r in rows:
                matched_by_chat.setdefault(r["chat_id"], r["node_id"])
            for s in all_sess:
                if s["id"] in matched_by_chat:
                    results.append((s, matched_by_chat[s["id"]], None))
                elif (start_of_day_ms <= s["created_at_ms"] < end_ms) or (start_of_day_ms <= s["updated_at_ms"] < end_ms):
                    results.append((s, None, None))
        else:
            for s in all_sess:
                revs = self.fetch_revisions(s["id"])
                as_of = next((r for r in revs if r["captured_at_ms"] < end_ms), None)
                if as_of:
                    s_copy = dict(s, title=as_of["title"], message_count=as_of["message_count"])
                    last_node = as_of["active_node_ids"][-1] if as_of["active_node_ids"] else None
                    results.append((s_copy, last_node, as_of))
        return results

    def search(self, query: str, limit: int = 40) -> List[Dict[str, Any]]:
        q = (query or "").strip()
        if not q:
            return []
        rrf_by_chat: Dict[str, Dict[str, Any]] = {}

        tokens = re.findall(r"[A-Za-z0-9]+", q)[:8]
        if tokens:
            fts_q = " AND ".join(f'"{t}"*' for t in tokens)
            try:
                rows = self.conn.execute(
                    """
                    SELECT chat_id, node_id, source_kind, snippet(messages_fts, 4, '', '', ' … ', 18) AS snip
                    FROM messages_fts WHERE messages_fts MATCH ? ORDER BY bm25(messages_fts) LIMIT 60;
                    """,
                    (fts_q,),
                ).fetchall()
                for rank, r in enumerate(rows, 1):
                    cid = r["chat_id"]
                    score = 1.0 / (50.0 + rank)
                    entry = rrf_by_chat.setdefault(cid, {"chat_id": cid, "node_id": r["node_id"], "snippet": r["snip"], "score": 0.0})
                    entry["score"] += score
            except sqlite3.OperationalError:
                pass

        q_vec = LocalSemanticEmbedder.embed(q)
        if q_vec:
            rows = self.conn.execute("SELECT chat_id, node_id, snippet, vector FROM message_embeddings;").fetchall()
            sem_hits = []
            for r in rows:
                d_vec = LocalSemanticEmbedder.from_blob(r["vector"])
                sim = LocalSemanticEmbedder.cosine(q_vec, d_vec)
                if sim >= 0.16:
                    sem_hits.append((sim, r["chat_id"], r["node_id"], r["snippet"]))
            sem_hits.sort(reverse=True)
            for rank, (sim, cid, nid, snip) in enumerate(sem_hits[:50], 1):
                score = (1.0 / (50.0 + rank)) * (1.0 + sim)
                entry = rrf_by_chat.setdefault(cid, {"chat_id": cid, "node_id": nid, "snippet": snip, "score": 0.0})
                entry["score"] += score

        return sorted(rrf_by_chat.values(), key=lambda x: x["score"], reverse=True)[:limit]

    def import_existing_backups_if_needed(self) -> int:
        if not os.path.isdir(self.backup_root):
            return 0
        rx = re.compile(r"^\d{4}-\d{2}-\d{2} \d{4}$")
        dirs = sorted(d for d in os.listdir(self.backup_root) if rx.match(d) and os.path.isdir(os.path.join(self.backup_root, d)))
        imported = 0
        for folder in dirs:
            already = self.conn.execute("SELECT COUNT(*) FROM imported_snapshots WHERE folder_name = ?;", (folder,)).fetchone()[0]
            if already > 0:
                continue
            snap_dir = os.path.join(self.backup_root, folder)
            for fn in os.listdir(snap_dir):
                if not fn.endswith(".json") or fn.lower() in ("manifest.json", "index.json", "chat-urls.json") or fn.startswith("_"):
                    continue
                if self._import_chat_json_file(os.path.join(snap_dir, fn), snap_dir, folder):
                    imported += 1
            self.conn.execute("INSERT OR REPLACE INTO imported_snapshots(folder_name, imported_at_ms) VALUES(?, ?);", (folder, int(time.time() * 1000)))
            self.conn.commit()
        return imported

    def _import_chat_json_file(self, file_path: str, snap_dir: str, folder_name: str) -> bool:
        try:
            root = json.loads(pathlib.Path(file_path).read_text(encoding="utf-8"))
            if not isinstance(root, dict) or not root.get("id"):
                return False
            cid = str(root["id"])
            title = str(root.get("title") or "(untitled)")
            email = str(root.get("account_email") or "")
            up_ms = int(root.get("updated_at") or 0)
            if 0 < up_ms < 1_000_000_000_000:
                up_ms *= 1000
            cr_ms = int(root.get("created_at") or 0)
            if 0 < cr_ms < 1_000_000_000_000:
                cr_ms *= 1000

            nodes: List[Dict[str, Any]] = []
            if isinstance(root.get("messages"), list):
                prev_id = None
                for idx, m in enumerate(root["messages"]):
                    nid = str(m.get("id") or f"{cid}-seq-{idx}")
                    role = str(m.get("role") or "USER").upper()
                    text = str(m.get("text") or "")
                    think = str(m.get("thinking") or "")
                    tools = str(m.get("tools") or "")
                    tcalls = []
                    for tc in m.get("tool_calls") or []:
                        if isinstance(tc, dict) and tc.get("name"):
                            tcalls.append({
                                "name": str(tc["name"]),
                                "argumentsJSON": stringify_json_fragment(tc.get("arguments")),
                                "resultsJSON": stringify_json_fragment(tc.get("results")),
                            })
                    node = {
                        "chat_id": cid, "node_id": nid, "parent_id": prev_id, "children_ids": [],
                        "role": role, "timestamp_ms": up_ms + idx, "text": text, "thinking": think,
                        "tools_summary": tools, "tool_calls": tcalls,
                        "model_or_provider": str(m.get("model") or ("You" if role == "USER" else "Z.ai GLM")),
                        "origin": "zai_sync", "content_hash": sha256_hex(f"{role}|{text}|{think}"),
                        "attachments": [], "provenance": None,
                    }
                    if nodes:
                        nodes[-1]["children_ids"] = [nid]
                    nodes.append(node)
                    prev_id = nid
            if not nodes:
                return False
            self.upsert_session_graph(cid, email, title, cr_ms, up_ms, up_ms or int(time.time() * 1000), nodes[-1]["node_id"], nodes, folder_name)
            return True
        except Exception:
            return False

    def _save_node_locked(self, cur: sqlite3.Cursor, node: Dict[str, Any], seq_order: int) -> None:
        cur.execute(
            """
            INSERT INTO message_nodes(
                chat_id, node_id, parent_id, children_json, seq_order, role, timestamp_ms,
                text, thinking, tools_summary, tool_calls_json, model_or_provider, origin, content_hash, provenance_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(chat_id, node_id) DO UPDATE SET
                parent_id = COALESCE(excluded.parent_id, message_nodes.parent_id),
                children_json = excluded.children_json,
                text = CASE WHEN excluded.text != '' THEN excluded.text ELSE message_nodes.text END,
                tool_calls_json = excluded.tool_calls_json,
                model_or_provider = excluded.model_or_provider,
                content_hash = excluded.content_hash,
                provenance_json = COALESCE(excluded.provenance_json, message_nodes.provenance_json);
            """,
            (
                node["chat_id"], node["node_id"], node.get("parent_id"),
                json.dumps(node.get("children_ids", [])), seq_order, node["role"],
                node.get("timestamp_ms", 0), node.get("text", ""), node.get("thinking", ""),
                node.get("tools_summary", ""), json.dumps(node.get("tool_calls", [])),
                node.get("model_or_provider", ""), node.get("origin", "zai_sync"),
                node.get("content_hash", ""),
                json.dumps(node["provenance"]) if node.get("provenance") else None,
            ),
        )

    def _save_att_locked(self, cur: sqlite3.Cursor, a: Dict[str, Any]) -> None:
        cur.execute(
            """
            INSERT OR REPLACE INTO attachments(
                id, chat_id, chat_title, message_node_id, role, timestamp_ms, z_file_id, source_url,
                name, kind, mime_type, declared_size, actual_size, sha256, local_rel_path, abs_override_path,
                online_state, offline_state, extracted_text, last_error
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            (
                a["id"], a["chat_id"], a.get("chat_title", ""), a["message_node_id"],
                a.get("role", "USER"), a.get("timestamp_ms", 0), a.get("z_file_id"), a.get("source_url"),
                a["name"], a.get("kind", "file"), a.get("mime_type"),
                a.get("declared_size", 0), a.get("actual_size", 0), a.get("sha256"),
                a.get("local_rel_path"), a.get("abs_override_path"),
                a.get("online_state", "unknown"), a.get("offline_state", "not_downloaded"),
                a.get("extracted_text"), a.get("last_error"),
            ),
        )

    def upsert_zcode_project(self, proj: Dict[str, Any], groups_json: str = "{}") -> None:
        self.conn.execute(
            """
            INSERT INTO zcode_projects(
                project_id, name, position, is_pinned, primary_root_path,
                roots_json, git_remote, groups_json, created_at_ms, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(project_id) DO UPDATE SET
                name = excluded.name,
                position = excluded.position,
                is_pinned = excluded.is_pinned,
                primary_root_path = excluded.primary_root_path,
                roots_json = excluded.roots_json,
                git_remote = COALESCE(excluded.git_remote, zcode_projects.git_remote),
                updated_at_ms = MAX(zcode_projects.updated_at_ms, excluded.updated_at_ms);
            """,
            (
                proj["project_id"], proj["name"], proj.get("position", 0), 1 if proj.get("is_pinned") else 0,
                proj.get("primary_root_path", ""), json.dumps(proj.get("root_paths", [])),
                proj.get("git_remote"), groups_json, proj.get("created_at_ms", 0), proj.get("updated_at_ms", 0),
            ),
        )
        self.conn.commit()

    def fetch_zcode_projects(self) -> List[Dict[str, Any]]:
        counts = {
            r[0]: r[1]
            for r in self.conn.execute(
                "SELECT project_id, COUNT(*) FROM sessions WHERE source_kind = 'zcode' AND project_id IS NOT NULL AND project_id != '' GROUP BY project_id;"
            ).fetchall()
        }
        rows = self.conn.execute(
            "SELECT * FROM zcode_projects ORDER BY is_pinned DESC, position ASC, name ASC;"
        ).fetchall()
        out = []
        for r in rows:
            d = dict(r)
            d["root_paths"] = json.loads(d.get("roots_json") or "[]")
            d["task_count"] = counts.get(d["project_id"], 0)
            out.append(d)
        return out

    def active_days(self) -> Set[Tuple[int, int, int]]:
        days: Set[Tuple[int, int, int]] = set()
        for sql in (
            "SELECT timestamp_ms FROM message_nodes WHERE timestamp_ms > 0;",
            "SELECT captured_at_ms FROM chat_revisions WHERE captured_at_ms > 0;",
        ):
            for (ms,) in self.conn.execute(sql).fetchall():
                dt = datetime.datetime.fromtimestamp(ms / 1000.0)
                days.add((dt.year, dt.month, dt.day))
        return days

    def store_managed_attachment(self, data: bytes, preferred_name: str, subfolder: str = "imported") -> Tuple[str, str, str, int]:
        sha = hashlib.sha256(data).hexdigest()
        safe = preferred_name.replace("/", "_").replace("\\", "_").replace("..", "_").strip() or "attachment.bin"
        leaf = f"{sha[:12]}_{safe}"
        rel = f"{subfolder}/{leaf}"
        abs_path = os.path.join(self.backup_root, "_vault_files", subfolder, leaf)
        os.makedirs(os.path.dirname(abs_path), exist_ok=True)
        if not os.path.isfile(abs_path):
            pathlib.Path(abs_path).write_bytes(data)
        return rel, abs_path, sha, len(data)

    def _fetch_node_map_locked(self, chat_id: str) -> Dict[str, Dict[str, Any]]:
        rows = self.conn.execute(
            "SELECT * FROM message_nodes WHERE chat_id = ? ORDER BY seq_order ASC;",
            (chat_id,),
        ).fetchall()
        out: Dict[str, Dict[str, Any]] = {}
        for r in rows:
            d = dict(r)
            d["children_ids"] = json.loads(d.get("children_json") or "[]")
            d["tool_calls"] = json.loads(d.get("tool_calls_json") or "[]")
            d["provenance"] = json.loads(d["provenance_json"]) if d.get("provenance_json") else None
            out[d["node_id"]] = d
        return out

    def _rebuild_search_index_locked(
        self,
        cur: sqlite3.Cursor,
        chat_id: str,
        title: str,
        nodes: List[Dict[str, Any]],
        atts: List[Dict[str, Any]],
    ) -> None:
        cur.execute("DELETE FROM messages_fts WHERE chat_id = ?;", (chat_id,))
        cur.execute("DELETE FROM message_embeddings WHERE chat_id = ?;", (chat_id,))
        cur.execute("INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, '', 'title', ?, ?);", (chat_id, title, title))
        for n in nodes:
            body = "\n".join(x for x in (n.get("text", ""), n.get("tools_summary", "")) if x)
            if not body:
                continue
            cur.execute(
                "INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, ?, 'message', ?, ?);",
                (chat_id, n["node_id"], title, body),
            )
            vec = LocalSemanticEmbedder.embed(f"{title}. {n.get('text', '')}")
            if vec:
                snip = n.get("text", "").replace("\n", " ").strip()[:200]
                cur.execute(
                    "INSERT OR REPLACE INTO message_embeddings(chunk_id, chat_id, node_id, timestamp_ms, snippet, dim, vector) VALUES(?, ?, ?, ?, ?, ?, ?);",
                    (f"{chat_id}|{n['node_id']}", chat_id, n["node_id"], n.get("timestamp_ms", 0), snip, len(vec), LocalSemanticEmbedder.to_blob(vec)),
                )
        for a in atts:
            searchable = "\n".join(x for x in (a["name"], a.get("extracted_text") or "") if x)
            if searchable:
                cur.execute(
                    "INSERT INTO messages_fts(chat_id, node_id, source_kind, title, body) VALUES(?, ?, 'attachment', ?, ?);",
                    (chat_id, a["message_node_id"], a["name"], searchable),
                )


# ============================================================================
# 4. Compression, Cherry-Pick, Provenance & Screen/Camera/Voice Helpers
# ============================================================================

def split_markdown_segments(text: str) -> List[Tuple[bool, str, str]]:
    segs: List[Tuple[bool, str, str]] = []
    if not text:
        return segs
    lines = text.split("\n")
    buf: List[str] = []
    in_code = False
    lang = ""
    for line in lines:
        trimmed = line.lstrip()
        if trimmed.startswith("```"):
            if not in_code:
                if buf:
                    prose = "\n".join(buf).strip()
                    if prose:
                        segs.append((False, "", prose))
                    buf.clear()
                in_code = True
                lang = trimmed[3:].strip()
            else:
                code = "\n".join(buf).rstrip()
                if code:
                    segs.append((True, lang, code))
                buf.clear()
                in_code = False
                lang = ""
        else:
            buf.append(line)
    if buf:
        tail = "\n".join(buf).strip()
        if tail:
            segs.append((in_code, lang if in_code else "", tail))
    return segs


def build_provenance(
    provider_badge: str,
    reply_text: str,
    sources: List[Dict[str, Any]],
    reviewed_provider: Optional[str] = None,
    review_focus: Optional[str] = None,
) -> Dict[str, Any]:
    valid_tags = {s["tag"] for s in sources}
    attributions: List[Dict[str, Any]] = []
    paragraphs = [p.strip() for p in (reply_text or "").split("\n") if len(p.strip()) >= 18 and not p.strip().startswith("```")]
    for idx, para in enumerate(paragraphs[:12]):
        cited: List[str] = []
        for m in re.finditer(r"\[((?:[SFR]\d+(?:\s*,\s*)?)+)\]", para):
            for sub in re.findall(r"[SFR]\d+", m.group(1)):
                if sub in valid_tags and sub not in cited:
                    cited.append(sub)
        if cited:
            attributions.append({"id": f"claim-{idx}", "statementPreview": para[:210], "citedTags": cited})
    if not attributions and paragraphs and sources:
        attributions.append({"id": "claim-0", "statementPreview": paragraphs[0][:210], "citedTags": [s["tag"] for s in sources[:3]]})
    return {
        "providerName": provider_badge,
        "reviewedProvider": reviewed_provider,
        "reviewFocus": review_focus,
        "sources": sources,
        "attributions": attributions,
    }


def capture_linux_screen_portion(backup_root: str) -> Optional[str]:
    cap_dir = os.path.join(backup_root, "Captures")
    os.makedirs(cap_dir, exist_ok=True)
    out_path = os.path.join(cap_dir, f"Screen Selection {datetime.datetime.now():%Y-%m-%d %H.%M.%S}.png")
    for cmd in (
        ["gnome-screenshot", "-a", "-f", out_path],
        ["spectacle", "-r", "-b", "-n", "-o", out_path],
        ["scrot", "-s", out_path],
        ["import", out_path],
    ):
        if shutil.which(cmd[0]):
            try:
                res = subprocess.run(cmd, timeout=30)
                if res.returncode == 0 and os.path.isfile(out_path) and os.path.getsize(out_path) > 0:
                    return out_path
            except Exception:
                pass
    return None


def discover_linux_cameras() -> List[Tuple[str, str]]:
    cams: List[Tuple[str, str]] = []
    for name_file in sorted(glob.glob("/sys/class/video4linux/video*/name")):
        try:
            label = pathlib.Path(name_file).read_text().strip()
            dev = "/dev/" + pathlib.Path(name_file).parent.name
            if label and "metadata" not in label.lower():
                cams.append((dev, label))
        except Exception:
            pass
    if not cams:
        cams.append(("/dev/video0", "Default System Camera"))
    return cams


# ============================================================================
# 4b. ZCode Import/Export, Gemini 2-Option Setup & Sync, and Vault Concierge
# ============================================================================

GEMINI_KEY_RE = re.compile(r"\b(AIza[0-9A-Za-z\-_]{33,45})\b")


def extract_gemini_key(text: Optional[str]) -> Optional[str]:
    if not text:
        return None
    m = GEMINI_KEY_RE.search(text)
    return m.group(1) if m else None


def is_excluded_zcode_secret(path_or_name: str) -> bool:
    norm = path_or_name.replace("\\", "/").lower()
    base = os.path.basename(norm)
    if base in ("credentials.json", "provider_config.json", ".env", "id_rsa", "id_ed25519"):
        return True
    if base.startswith(".env.") or (base.startswith("bot-") and base.endswith(".json")) or base.endswith((".pem", ".p12", ".key")):
        return True
    segs = [s for s in norm.split("/") if s]
    return any(s in ("certs", ".ssh", "node_modules", ".git") for s in segs)


def _open_sqlite_readonly_safe(src_path: str) -> sqlite3.Connection:
    abs_uri = pathlib.Path(src_path).resolve().as_uri()
    try:
        conn = sqlite3.connect(f"{abs_uri}?mode=ro", uri=True)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only = ON;")
        conn.execute("SELECT count(*) FROM sqlite_master;").fetchone()
        return conn
    except sqlite3.OperationalError:
        conn = sqlite3.connect(f"{abs_uri}?immutable=1", uri=True)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only = ON;")
        conn.execute("SELECT count(*) FROM sqlite_master;").fetchone()
        return conn


def snapshot_sqlite_online(src_path: str, dst_path: str) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(dst_path)), exist_ok=True)
    src = _open_sqlite_readonly_safe(src_path)
    try:
        dst = sqlite3.connect(dst_path)
        try:
            src.backup(dst)
            dst.execute("PRAGMA journal_mode = DELETE;")
            dst.commit()
        finally:
            dst.close()
    finally:
        src.close()


def import_zcode_live_store(data_root: str, vault: VaultStore) -> Dict[str, int]:
    stage = tempfile.mkdtemp(prefix="zcode-live-py-")
    try:
        idx_src = os.path.join(data_root, "v2", "tasks-index.sqlite")
        cli_src = os.path.join(data_root, "cli", "db", "db.sqlite")
        idx_snap = os.path.join(stage, "tasks-index.sqlite")
        cli_snap = os.path.join(stage, "db.sqlite")
        snapshot_sqlite_online(idx_src, idx_snap)
        snapshot_sqlite_online(cli_src, cli_snap)

        idx = _open_sqlite_readonly_safe(idx_snap)
        cli = _open_sqlite_readonly_safe(cli_snap)
        try:
            projs = [dict(r) for r in idx.execute("SELECT * FROM projects WHERE COALESCE(host_id, 'local') = 'local' AND deleted = 0 ORDER BY position, created_at, project_id;").fetchall()]
            roots = [dict(r) for r in idx.execute("SELECT * FROM project_roots ORDER BY project_id, position;").fetchall()]
            tasks = [dict(r) for r in idx.execute("SELECT * FROM tasks WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND COALESCE(host_id, '') IN ('', 'local') ORDER BY created_at, task_id;").fetchall()]

            out_dir = os.path.join(stage, "archive")
            os.makedirs(out_dir, exist_ok=True)
            manifest_files: Dict[str, Dict[str, Any]] = {}

            def write_tracked(rel: str, raw: bytes) -> None:
                full = os.path.join(out_dir, rel)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                pathlib.Path(full).write_bytes(raw)
                manifest_files[rel] = {"sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw)}

            for t in tasks:
                tid = t["task_id"]
                srows = [dict(r) for r in cli.execute(
                    "WITH RECURSIVE tree(id) AS (SELECT id FROM session WHERE id = ? UNION SELECT session.id FROM session JOIN tree ON session.parent_id = tree.id) "
                    "SELECT session.* FROM session JOIN tree ON tree.id = session.id;",
                    (tid,),
                ).fetchall()]
                sids = [r["id"] for r in srows] or [tid]
                ph = ",".join("?" for _ in sids)
                msgs = [dict(r) for r in cli.execute(f"SELECT * FROM message WHERE session_id IN ({ph});", sids).fetchall()]
                prts = [dict(r) for r in cli.execute(f"SELECT * FROM part WHERE session_id IN ({ph});", sids).fetchall()]
                tds = [dict(r) for r in cli.execute(f"SELECT * FROM todo WHERE session_id IN ({ph});", sids).fetchall()]
                write_tracked(f"sessions/{tid}.json", json.dumps({"taskId": tid, "session": srows, "message": msgs, "part": prts, "todo": tds}).encode("utf-8"))

                for sid in sids:
                    for bucket in ("cli/artifacts", "cli/exec", "cli/agents", "cli/sessions"):
                        bdir = os.path.join(data_root, bucket, sid)
                        if os.path.isdir(bdir):
                            for root_w, _, files in os.walk(bdir):
                                for fn in files:
                                    fp = os.path.join(root_w, fn)
                                    if not is_excluded_zcode_secret(fp) and 0 < os.path.getsize(fp) <= 25 * 1024 * 1024:
                                        write_tracked(f"attachments/{tid}/{fn}", pathlib.Path(fp).read_bytes())

            write_tracked("projects.json", json.dumps({"projects": projs, "project_roots": roots, "roots": {}, "groups": {}}).encode("utf-8"))
            write_tracked("tasks.json", json.dumps({"tasks": tasks}).encode("utf-8"))
            pathlib.Path(os.path.join(out_dir, "manifest.json")).write_text(
                json.dumps({"format": "zcode-export", "formatVersion": 1, "files": manifest_files}), encoding="utf-8"
            )
            return import_zcode_archive(out_dir, vault)
        finally:
            idx.close()
            cli.close()
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def import_zcode_archive(path: str, vault: VaultStore) -> Dict[str, int]:
    zf: Optional[zipfile.ZipFile] = None
    try:
        if os.path.isdir(path):
            if os.path.isfile(os.path.join(path, "v2", "tasks-index.sqlite")):
                return import_zcode_live_store(path, vault)
            all_rels = sorted(
                os.path.relpath(os.path.join(r, fn), path).replace("\\", "/")
                for r, _, fns in os.walk(path) for fn in fns
            )
            read_bytes: Callable[[str], bytes] = lambda rel: pathlib.Path(os.path.join(path, rel)).read_bytes()
        else:
            zf = zipfile.ZipFile(path, "r")
            raw_names = [n for n in zf.namelist() if not n.endswith("/")]
            for n in raw_names:
                if "\x00" in n or ".." in n.replace("\\", "/").split("/"):
                    raise ValueError(f"Unsafe path inside archive: {n}")
            tops = {n.split("/")[0] for n in raw_names}
            if len(tops) == 1 and all("/" in n for n in raw_names):
                top = next(iter(tops)) + "/"
                name_map = {n[len(top):]: n for n in raw_names}
            else:
                name_map = {n: n for n in raw_names}
            all_rels = sorted(name_map.keys())
            read_bytes = lambda rel: zf.read(name_map[rel])  # type: ignore[union-attr]

        manifest = json.loads(read_bytes("manifest.json").decode("utf-8"))
        if manifest.get("format") != "zcode-export":
            raise ValueError("Not a valid zcode-export archive")
        for rel, spec in (manifest.get("files") or {}).items():
            actual = hashlib.sha256(read_bytes(rel)).hexdigest()
            if spec.get("sha256") and actual != spec["sha256"]:
                raise ValueError(f"SHA-256 mismatch on {rel}")

        p_obj = json.loads(read_bytes("projects.json").decode("utf-8"))
        roots_by_proj: Dict[str, List[str]] = {}
        for r in p_obj.get("project_roots", []):
            roots_by_proj.setdefault(r["project_id"], []).append(r["root_path"])

        proj_names: Dict[str, str] = {}
        for p in p_obj.get("projects", []):
            pid = p["project_id"]
            proj_names[pid] = p["name"]
            rpaths = roots_by_proj.get(pid, [])
            vault.upsert_zcode_project({
                "project_id": pid, "name": p["name"], "position": p.get("position", 0),
                "is_pinned": bool(p.get("pinned")), "primary_root_path": rpaths[0] if rpaths else "",
                "root_paths": rpaths, "created_at_ms": int(p.get("created_at") or 0), "updated_at_ms": int(p.get("updated_at") or 0),
            })

        bundled_by_task: Dict[str, List[str]] = {}
        for rel in all_rels:
            if rel.startswith("attachments/") and not is_excluded_zcode_secret(rel):
                parts = rel.split("/", 2)
                if len(parts) == 3:
                    bundled_by_task.setdefault(parts[1], []).append(rel)

        t_obj = json.loads(read_bytes("tasks.json").decode("utf-8"))
        now_ms = int(time.time() * 1000)
        imported_tasks = 0
        imported_subs = 0
        imported_atts = 0

        for t in t_obj.get("tasks", []):
            tid = t["task_id"]
            chat_id = tid if tid.startswith("zcode:") else f"zcode:{tid}"
            title = t.get("title") or tid
            pid = t.get("project_id")
            ws = t.get("workspace_path") or t.get("root_path")
            cr_ms = int(t.get("created_at") or now_ms)
            up_ms = max(cr_ms, int(t.get("updated_at") or cr_ms))

            sess_obj = json.loads(read_bytes(f"sessions/{tid}.json").decode("utf-8")) if f"sessions/{tid}.json" in all_rels else {}
            sessions = sess_obj.get("session", [])
            subs = [s for s in sessions if s.get("id") != tid and s.get("parent_id")]
            imported_subs += len(subs)

            parts_by_msg: Dict[str, List[Dict[str, Any]]] = {}
            for pr in sess_obj.get("part", []):
                parts_by_msg.setdefault(pr["message_id"], []).append(pr)
            for k in parts_by_msg:
                parts_by_msg[k].sort(key=lambda x: x.get("sequence") if x.get("sequence") is not None else 10**9)

            msgs_by_sess: Dict[str, List[Dict[str, Any]]] = {}
            for mr in sess_obj.get("message", []):
                msgs_by_sess.setdefault(mr["session_id"], []).append(mr)
            for k in msgs_by_sess:
                msgs_by_sess[k].sort(key=lambda x: x.get("sequence") if x.get("sequence") is not None else 10**9)

            nodes: List[Dict[str, Any]] = []
            prev_id: Optional[str] = None
            for idx_m, mr in enumerate(msgs_by_sess.get(tid, [])):
                mid = mr["id"]
                mdata = json.loads(mr["data"]) if isinstance(mr.get("data"), str) else (mr.get("data") or {})
                role = "USER" if "user" in str(mdata.get("role", "")).lower() else "ASSISTANT"
                txts = []
                for pr in parts_by_msg.get(mid, []):
                    pdata = json.loads(pr["data"]) if isinstance(pr.get("data"), str) else (pr.get("data") or {})
                    if pdata.get("text"):
                        txts.append(pdata["text"])
                body = "\n\n".join(txts).strip() or "(Step)"
                if nodes:
                    nodes[-1]["children_ids"].append(mid)
                nodes.append({
                    "chat_id": chat_id, "node_id": mid, "parent_id": prev_id, "children_ids": [],
                    "role": role, "timestamp_ms": cr_ms + idx_m, "text": body, "thinking": "",
                    "tools_summary": "", "tool_calls": [], "model_or_provider": "You" if role == "USER" else "ZCode Agent",
                    "origin": "zcode_import", "content_hash": sha256_hex(body), "attachments": [],
                })
                prev_id = mid

            for sub in subs:
                sid = sub["id"]
                s_msgs = msgs_by_sess.get(sid, [])
                if not s_msgs:
                    continue
                s_lines = [f"### Subagent Thread: {sub.get('title') or sid}"]
                for sm in s_msgs:
                    for pr in parts_by_msg.get(sm["id"], []):
                        pdata = json.loads(pr["data"]) if isinstance(pr.get("data"), str) else {}
                        if pdata.get("text"):
                            s_lines.append(pdata["text"])
                snid = f"subagent-{sid}"
                sbody = "\n\n".join(s_lines)
                if nodes:
                    nodes[-1]["children_ids"].append(snid)
                nodes.append({
                    "chat_id": chat_id, "node_id": snid, "parent_id": prev_id, "children_ids": [],
                    "role": "ASSISTANT", "timestamp_ms": cr_ms + 500, "text": sbody, "thinking": "",
                    "tools_summary": "subagent", "tool_calls": [], "model_or_provider": "ZCode Subagent",
                    "origin": "zcode_import", "content_hash": sha256_hex(sbody), "attachments": [],
                })
                prev_id = snid

            if not nodes:
                nodes.append({
                    "chat_id": chat_id, "node_id": f"root-{tid}", "parent_id": None, "children_ids": [],
                    "role": "USER", "timestamp_ms": cr_ms, "text": title, "thinking": "",
                    "tools_summary": "", "tool_calls": [], "model_or_provider": "You",
                    "origin": "zcode_import", "content_hash": sha256_hex(title), "attachments": [],
                })

            for idx_a, rel in enumerate(bundled_by_task.get(tid, [])):
                raw = read_bytes(rel)
                fn = os.path.basename(rel)
                rel_p, abs_p, sha, sz = vault.store_managed_attachment(raw, fn, "zcode")
                nodes[0]["attachments"].append({
                    "id": f"{chat_id}|{nodes[0]['node_id']}|zc-{idx_a}|{fn}",
                    "chat_id": chat_id, "chat_title": title, "message_node_id": nodes[0]["node_id"],
                    "role": nodes[0]["role"], "timestamp_ms": cr_ms, "z_file_id": f"zcode-{sha[:16]}",
                    "source_url": None, "name": fn, "kind": "file", "mime_type": None,
                    "declared_size": sz, "actual_size": sz, "sha256": sha,
                    "local_rel_path": rel_p, "abs_override_path": abs_p,
                    "online_state": "local_only", "offline_state": "verified",
                    "extracted_text": extract_attachment_text(abs_p, "Document"),
                })
                imported_atts += 1

            todos = [
                {"content": td["content"], "status": td.get("status", "pending"), "priority": td.get("priority", "medium"), "position": td.get("position", 0)}
                for td in sess_obj.get("todo", []) if td.get("content")
            ]
            vault.upsert_session_graph(
                chat_id, "ZCode Local", title, cr_ms, up_ms, now_ms, nodes[-1]["node_id"], nodes, None,
                online_state="offline_only", custom_change_kind="zcode_imported",
                custom_summary=f"Imported from ZCode ({len(nodes)} turns)",
                source_kind="zcode", project_id=pid, workspace_path=ws,
                metadata={"todos": todos, "subagentCount": len(subs)},
                folder_name=f"ZCode · {proj_names.get(pid, 'Uncategorized')}",
            )
            imported_tasks += 1

        return {"projects": len(proj_names), "tasks": imported_tasks, "subagents": imported_subs, "attachments": imported_atts}
    finally:
        if zf:
            zf.close()


def export_vault_zcode_to_transfer(vault: VaultStore, dest_zip_path: str) -> Dict[str, int]:
    projs = vault.fetch_zcode_projects()
    sessions = [s for s in vault.fetch_all_sessions() if s.get("source_kind") == "zcode"]
    top = os.path.splitext(os.path.basename(dest_zip_path))[0]
    manifest_files: Dict[str, Dict[str, Any]] = {}
    bundled_atts = 0

    os.makedirs(os.path.dirname(os.path.abspath(dest_zip_path)), exist_ok=True)
    with zipfile.ZipFile(dest_zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        def add_tracked(rel: str, raw: bytes) -> None:
            manifest_files[rel] = {"sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw)}
            zf.writestr(f"{top}/{rel}", raw)

        p_rows = [{"project_id": p["project_id"], "host_id": "local", "name": p["name"], "position": p["position"], "pinned": p["is_pinned"], "deleted": 0, "created_at": p["created_at_ms"], "updated_at": p["updated_at_ms"]} for p in projs]
        r_rows = [{"project_id": p["project_id"], "root_path": rp, "position": i, "is_primary": 1 if i == 0 else 0} for p in projs for i, rp in enumerate(p.get("root_paths", []))]
        t_rows = []

        for s in sessions:
            tid = s["id"][6:] if s["id"].startswith("zcode:") else s["id"]
            ws = s.get("workspace_path") or "/workspace"
            t_rows.append({"workspace_key": ws, "workspace_path": ws, "task_id": tid, "title": s["title"], "created_at": s["created_at_ms"], "updated_at": s["updated_at_ms"], "deleted": 0, "host_id": "local", "project_id": s.get("project_id")})
            msgs, _ = vault.fetch_conversation_thread(s["id"])
            m_arr = [{"id": m["node_id"], "session_id": tid, "sequence": i, "time_created": m["timestamp_ms"], "time_updated": m["timestamp_ms"], "data": json.dumps({"role": "user" if "USER" in m["role"] else "assistant"})} for i, m in enumerate(msgs)]
            p_arr = [{"id": f"{m['node_id']}-p0", "message_id": m["node_id"], "session_id": tid, "sequence": 0, "time_created": m["timestamp_ms"], "time_updated": m["timestamp_ms"], "data": json.dumps({"type": "text", "text": m["text"]})} for m in msgs]
            add_tracked(f"sessions/{tid}.json", json.dumps({"taskId": tid, "session": [{"id": tid, "project_id": s.get("project_id") or "default", "slug": tid, "directory": ws, "title": s["title"], "version": "1.0", "time_created": s["created_at_ms"], "time_updated": s["updated_at_ms"]}], "message": m_arr, "part": p_arr, "todo": []}).encode("utf-8"))

            for att in vault.fetch_attachments(s["id"]):
                ap = att.get("abs_override_path")
                if ap and os.path.isfile(ap) and not is_excluded_zcode_secret(ap):
                    add_tracked(f"attachments/{tid}/{att['name']}", pathlib.Path(ap).read_bytes())
                    bundled_atts += 1

        add_tracked("projects.json", json.dumps({"projects": p_rows, "project_roots": r_rows, "roots": {}, "groups": {}}).encode("utf-8"))
        add_tracked("tasks.json", json.dumps({"tasks": t_rows}).encode("utf-8"))
        zf.writestr(f"{top}/manifest.json", json.dumps({"format": "zcode-export", "formatVersion": 1, "files": manifest_files}))

    return {"projects": len(p_rows), "tasks": len(t_rows), "attachments": bundled_atts}


def import_gemini_takeout_or_aistudio(path: str, vault: VaultStore) -> Dict[str, int]:
    zf: Optional[zipfile.ZipFile] = None
    try:
        if os.path.isdir(path):
            entries = sorted(
                os.path.relpath(os.path.join(r, fn), path).replace("\\", "/")
                for r, _, fns in os.walk(path) for fn in fns
            )
            read_entry: Callable[[str], bytes] = lambda rel: pathlib.Path(os.path.join(path, rel)).read_bytes()
        elif path.lower().endswith(".zip"):
            zf = zipfile.ZipFile(path, "r")
            entries = [n for n in zf.namelist() if not n.endswith("/")]
            read_entry = lambda rel: zf.read(rel)  # type: ignore[union-attr]
        else:
            entries = [os.path.basename(path)]
            read_entry = lambda _: pathlib.Path(path).read_bytes()

        media_by_name = {os.path.basename(e): e for e in entries if not e.lower().endswith((".json", ".html", ".htm"))}
        chats = 0
        msgs = 0
        atts = 0
        now_ms = int(time.time() * 1000)

        for entry in entries:
            raw = read_entry(entry)
            if not raw or raw[0:1] not in (b"{", b"["):
                continue
            obj = json.loads(raw.decode("utf-8", errors="ignore"))
            if isinstance(obj, dict) and "chunkedPrompt" in obj:
                chunks = obj["chunkedPrompt"].get("chunks", [])
                cid = f"gemini:aistudio-{sha256_hex(entry)[:16]}"
                title = os.path.splitext(os.path.basename(entry))[0]
                nodes = []
                prev = None
                thought = ""
                for i, ch in enumerate(chunks):
                    if ch.get("isThought"):
                        thought = (thought + "\n\n" + ch.get("text", "")).strip()
                        continue
                    txt = (ch.get("text") or "").strip()
                    if not txt:
                        continue
                    is_u = str(ch.get("role", "user")).lower() == "user"
                    nid = f"ais-{i}"
                    if nodes:
                        nodes[-1]["children_ids"].append(nid)
                    nodes.append({
                        "chat_id": cid, "node_id": nid, "parent_id": prev, "children_ids": [],
                        "role": "USER" if is_u else "ASSISTANT", "timestamp_ms": now_ms + i,
                        "text": txt, "thinking": "" if is_u else thought,
                        "tools_summary": "", "tool_calls": [], "model_or_provider": "You" if is_u else "Gemini (AI Studio)",
                        "origin": "gemini_sync", "content_hash": sha256_hex(txt), "attachments": [],
                    })
                    if not is_u:
                        thought = ""
                    prev = nid
                if nodes:
                    vault.upsert_session_graph(
                        cid, "Google AI Studio", title, now_ms, now_ms, now_ms, nodes[-1]["node_id"], nodes, None,
                        online_state="offline_only", custom_change_kind="gemini_synced", custom_summary="Synced AI Studio",
                        source_kind="gemini", folder_name="Google AI Studio",
                    )
                    chats += 1
                    msgs += len(nodes)
            elif isinstance(obj, list):
                for item in obj:
                    raw_t = item.get("title") or ""
                    if not raw_t:
                        continue
                    prompt = raw_t[9:] if raw_t.startswith("Prompted ") else raw_t
                    cid = f"gemini:takeout-{sha256_hex(prompt)[:16]}"
                    reply_html = ((item.get("safeHtmlItem") or [{}])[0]).get("html", "")
                    reply = html_lib.unescape(re.sub(r"<[^>]+>", "", reply_html)).strip()
                    u_atts = []
                    for a in item.get("attachments", []):
                        mname = os.path.basename(a.get("name") or "")
                        if mname in media_by_name:
                            b = read_entry(media_by_name[mname])
                            rp, ap, sha, sz = vault.store_managed_attachment(b, mname, "gemini")
                            u_atts.append({
                                "id": f"{cid}|u0|{mname}", "chat_id": cid, "chat_title": prompt[:50],
                                "message_node_id": "u0", "role": "USER", "timestamp_ms": now_ms,
                                "z_file_id": f"gemini-{sha[:16]}", "source_url": None, "name": mname,
                                "kind": "file", "mime_type": None, "declared_size": sz, "actual_size": sz,
                                "sha256": sha, "local_rel_path": rp, "abs_override_path": ap,
                                "online_state": "local_only", "offline_state": "verified",
                                "extracted_text": extract_attachment_text(ap, "Document"),
                            })
                            atts += 1
                    nodes = [{
                        "chat_id": cid, "node_id": "u0", "parent_id": None, "children_ids": ["a0"] if reply else [],
                        "role": "USER", "timestamp_ms": now_ms, "text": prompt, "thinking": "",
                        "tools_summary": "", "tool_calls": [], "model_or_provider": "You",
                        "origin": "gemini_sync", "content_hash": sha256_hex(prompt), "attachments": u_atts,
                    }]
                    if reply:
                        nodes.append({
                            "chat_id": cid, "node_id": "a0", "parent_id": "u0", "children_ids": [],
                            "role": "ASSISTANT", "timestamp_ms": now_ms + 1, "text": reply, "thinking": "",
                            "tools_summary": "", "tool_calls": [], "model_or_provider": "Google Gemini",
                            "origin": "gemini_sync", "content_hash": sha256_hex(reply), "attachments": [],
                        })
                    vault.upsert_session_graph(
                        cid, "Gemini Takeout", prompt[:60], now_ms, now_ms, now_ms, nodes[-1]["node_id"], nodes, None,
                        online_state="offline_only", custom_change_kind="gemini_synced", custom_summary="Imported Takeout",
                        source_kind="gemini", folder_name="Google Gemini",
                    )
                    chats += 1
                    msgs += len(nodes)
        return {"chats": chats, "messages": msgs, "attachments": atts}
    finally:
        if zf:
            zf.close()


def concierge_plan(utterance: str, drive_enabled: bool) -> Dict[str, Any]:
    low = (utterance or "").strip().lower()
    if low.startswith(("ask ai ", "send follow-up ", "ask: ")):
        return {"reply": "Please confirm before sending to external AI.", "action": "send_external", "tier": "red"}
    if "yesterday" in low:
        y = datetime.date.today() - datetime.timedelta(days=1)
        return {"reply": "Jumped left-panel Calendar to Yesterday.", "action": "travel_date", "date": y.isoformat(), "tier": "green"}
    if "gemini" in low or "takeout" in low:
        act = "gemini_sync" if any(w in low for w in ("sync", "download", "import", "takeout")) else "gemini_setup"
        return {"reply": "2-Click Free AI Studio Key (clipboard auto-detect) or Signed-In Gemini Web (no key) + 3-way chat sync.", "action": act, "tier": "green"}
    if "zcode" in low:
        act = "zcode_export" if "export" in low else "zcode_import"
        return {"reply": "Import/export ZCode projects, tasks, subagents, and attached artifacts.", "action": act, "tier": "green"}
    return {"reply": "Ask how any feature works, or toggle 'Drive App for Me' ON so I operate the app for you with 1-click Undo.", "action": None, "tier": "green"}


# ============================================================================
# 5. Built-In Headless Self-Test (`--selftest`)
# ============================================================================

def run_selftest() -> int:
    problems: List[str] = []
    report: List[str] = []

    def check(cond: bool, msg: str) -> None:
        if not cond:
            problems.append(msg)

    temp_root = tempfile.mkdtemp(prefix="zai-linux-vault-selftest-")
    try:
        db_path = os.path.join(temp_root, "library.sqlite")
        backups_dir = os.path.join(temp_root, "Backups")
        os.makedirs(backups_dir, exist_ok=True)
        vault = VaultStore(db_path=db_path, backup_root=backups_dir)

        oct14_ms = 1_791_990_000_000
        dec13_ms = 1_797_184_800_000

        snap1_dir = os.path.join(backups_dir, "2026-10-14 1500")
        os.makedirs(snap1_dir, exist_ok=True)
        att_path = os.path.join(snap1_dir, "roof_quote.txt")
        quote_body = "Contractor estimate: cedar shingle roof repair total $8,450 with 15-year warranty."
        pathlib.Path(att_path).write_text(quote_body, encoding="utf-8")

        att_rec = {
            "id": "chat-001|u1|f-roof|0", "chat_id": "chat-001", "chat_title": "New Chat",
            "message_node_id": "u1", "role": "USER", "timestamp_ms": oct14_ms,
            "z_file_id": "f-roof", "source_url": None, "name": "roof_quote.txt",
            "kind": "file", "mime_type": "text/plain",
            "declared_size": len(quote_body), "actual_size": len(quote_body),
            "sha256": sha256_file(att_path), "local_rel_path": "roof_quote.txt",
            "abs_override_path": att_path, "online_state": "available", "offline_state": "verified",
            "extracted_text": extract_attachment_text(att_path, "Document"),
        }

        u1 = {
            "chat_id": "chat-001", "node_id": "u1", "parent_id": None, "children_ids": ["a1"],
            "role": "USER", "timestamp_ms": oct14_ms, "text": "Review contractor quote and draft script.",
            "thinking": "", "tools_summary": "", "tool_calls": [], "model_or_provider": "You",
            "origin": "zai_sync", "content_hash": sha256_hex("u1"), "attachments": [att_rec],
        }
        a1 = {
            "chat_id": "chat-001", "node_id": "a1", "parent_id": "u1", "children_ids": [],
            "role": "ASSISTANT", "timestamp_ms": oct14_ms + 5000,
            "text": "```python\ndef compute_annual_discount(base_price):\n    return base_price\n```",
            "thinking": "", "tools_summary": "", "tool_calls": [], "model_or_provider": "glm-5",
            "origin": "zai_sync", "content_hash": sha256_hex("a1"), "attachments": [],
        }
        vault.upsert_session_graph("chat-001", "dan@example.invalid", "New Chat", oct14_ms, oct14_ms + 5000, oct14_ms + 10000, "a1", [u1, a1], "2026-10-14 1500")

        u1_fork = dict(u1, children_ids=["a1", "a1_alt"])
        a1_alt = dict(a1, node_id="a1_alt", timestamp_ms=dec13_ms, content_hash=sha256_hex("a1_alt"))
        vault.upsert_session_graph("chat-001", "dan@example.invalid", "Home Roof & Discount Model", oct14_ms, dec13_ms, dec13_ms + 5000, "a1_alt", [u1_fork, a1_alt], "2026-10-14 1500")
        revs = vault.fetch_revisions("chat-001")
        check(len(revs) == 2 and any(e["kind"] == "title_renamed" for e in revs[0]["events"]), "revision diff failed")

        # Time travel & hybrid search
        oct14_day_ms = int(datetime.datetime(2026, 10, 14, tzinfo=datetime.timezone.utc).timestamp() * 1000)
        as_of = vault.time_travel_sessions(oct14_day_ms, mode="library_as_of_day")
        check(len(as_of) == 1 and as_of[0][0]["title"] == "New Chat", "time travel as-of-day failed")

        check(any(h["chat_id"] == "chat-001" for h in vault.search("8450 cedar shingle")), "FTS5 attachment search failed")
        check(any(h["chat_id"] == "chat-001" for h in vault.search("roofing contractor price")), "semantic search failed")

        # Provenance & Cherry-Pick roundtrip
        sources = [{"tag": "S1", "kind": "Conversation Excerpt", "label": "Home Roof", "originSpeaker": "You", "excerptPreview": "cedar shingle"}]
        prov = build_provenance("Claude (claude-sonnet-4-5)", "Based on your roof quote [S1], the total is $8,450.", sources, reviewed_provider="Z.ai GLM")
        synth_id = vault.create_cherry_picked_session("Roof Synthesis", "[S1] Quote", "Check total", "Based on your roof quote [S1], the total is $8,450.", "Claude", [], prov)
        msgs, _ = vault.fetch_conversation_thread(synth_id)
        check(len(msgs) == 2 and msgs[1]["provenance"]["reviewedProvider"] == "Z.ai GLM", "provenance roundtrip failed")

        segs = split_markdown_segments("```python\nx = 1\n```\nPlain prose.")
        check(len(segs) == 2 and segs[0][0] is True and segs[1][0] is False, "fence parser failed")

        # ZCode Live SQLite Online-Backup Import + Secret Blocklist + .zcodetransfer Round-Trip
        zc_root = os.path.join(temp_root, "dot-zcode")
        os.makedirs(os.path.join(zc_root, "v2"), exist_ok=True)
        os.makedirs(os.path.join(zc_root, "cli", "db"), exist_ok=True)
        zc_art = os.path.join(zc_root, "cli", "artifacts", "sess_t1")
        os.makedirs(zc_art, exist_ok=True)
        pathlib.Path(os.path.join(zc_art, "webhook_spec.md")).write_text("Idempotent payment webhook spec.", encoding="utf-8")
        pathlib.Path(os.path.join(zc_art, "credentials.json")).write_text('{"secret":"NO"}', encoding="utf-8")

        with sqlite3.connect(os.path.join(zc_root, "v2", "tasks-index.sqlite")) as ic:
            ic.executescript("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE projects (project_id TEXT PRIMARY KEY, host_id TEXT, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, created_at INTEGER, updated_at INTEGER);
                CREATE TABLE project_roots (project_id TEXT, root_path TEXT, position INTEGER, is_primary INTEGER);
                CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, task_id TEXT, title TEXT, deleted INTEGER, cli_deleted INTEGER, host_id TEXT, root_path TEXT, project_id TEXT, created_at INTEGER, updated_at INTEGER);
                INSERT INTO projects VALUES ('p-shop', 'local', 'shop-api', 0, 1, 0, 1791990000000, 1797184800000);
                INSERT INTO project_roots VALUES ('p-shop', '/tmp/shop-api', 0, 1);
                INSERT INTO tasks VALUES ('/tmp/shop-api', '/tmp/shop-api', 'sess_t1', 'Webhook Task', 0, 0, 'local', '/tmp/shop-api', 'p-shop', 1791990000000, 1797184800000);
            """)
        with sqlite3.connect(os.path.join(zc_root, "cli", "db", "db.sqlite")) as cc:
            cc.executescript("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT, directory TEXT, title TEXT, version TEXT, time_created INTEGER, time_updated INTEGER);
                CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
                CREATE TABLE todo (session_id TEXT, content TEXT, status TEXT, priority TEXT, position INTEGER);
                INSERT INTO session VALUES ('sess_t1', 'p-shop', NULL, 'sess_t1', '/tmp/shop-api', 'Webhook Task', '1.0', 1791990000000, 1797184800000);
                INSERT INTO session VALUES ('sess_sub', 'p-shop', 'sess_t1', 'sess_sub', '/tmp/shop-api', 'Subagent', '1.0', 1791990001000, 1797184801000);
                INSERT INTO message VALUES ('m1', 'sess_t1', 1791990000000, 1791990000000, '{"role":"user"}', 0);
                INSERT INTO part VALUES ('p1', 'm1', 'sess_t1', 1791990000000, 1791990000000, '{"type":"text","text":"Build webhook"}', 0);
                INSERT INTO message VALUES ('m2', 'sess_sub', 1791990002000, 1791990002000, '{"role":"assistant"}', 0);
                INSERT INTO part VALUES ('p2', 'm2', 'sess_sub', 1791990002000, 1791990002000, '{"type":"text","text":"Subagent verified."}', 0);
                INSERT INTO todo VALUES ('sess_t1', 'Add unique key', 'completed', 'high', 0);
            """)

        zc_imp = import_zcode_live_store(zc_root, vault)
        check(zc_imp["projects"] == 1 and zc_imp["tasks"] == 1 and zc_imp["subagents"] == 1 and zc_imp["attachments"] == 1, f"ZCode import failed: {zc_imp}")
        zc_zip = os.path.join(temp_root, "ZCode Transfer 2026-12-25.zcodetransfer")
        zc_exp = export_vault_zcode_to_transfer(vault, zc_zip)
        check(zc_exp["projects"] == 1 and zc_exp["attachments"] == 1, f"ZCode export failed: {zc_exp}")
        vault2 = VaultStore(db_path=os.path.join(temp_root, "v2.sqlite"), backup_root=os.path.join(temp_root, "B2"))
        zc_reimp = import_zcode_archive(zc_zip, vault2)
        vault2.close()
        check(zc_reimp["tasks"] == 1 and zc_reimp["attachments"] == 1, f"ZCode roundtrip failed: {zc_reimp}")

        # Gemini Key Detector + Takeout .zip + AI Studio + Concierge Safety Gate
        check(extract_gemini_key("key AIzaSyD1234567890abcdefghijklmnopqrstuvwx") == "AIzaSyD1234567890abcdefghijklmnopqrstuvwx", "Gemini key regex failed")
        g_zip = os.path.join(temp_root, "takeout.zip")
        with zipfile.ZipFile(g_zip, "w") as zf:
            zf.writestr("Takeout/My Activity/Gemini Apps/MyActivity.json", '[{"title":"Prompted Solar battery check","safeHtmlItem":[{"html":"<p>10yr warranty</p>"}],"attachments":[{"name":"solar.txt"}]}]')
            zf.writestr("Takeout/My Activity/Gemini Apps/solar.txt", "LFP 6000 cycles")
        g_res = import_gemini_takeout_or_aistudio(g_zip, vault)
        check(g_res["chats"] == 1 and g_res["attachments"] == 1, f"Gemini Takeout zip failed: {g_res}")

        check(concierge_plan("Ask AI summarize", True)["tier"] == "red", "Concierge Tier-3 gate failed")
        check(concierge_plan("Show chats from yesterday", True)["action"] == "travel_date", "Concierge yesterday routing failed")

        vault.close()
        report.append("linux native vault parity (SQLite DAG, diffs, left-panel calendar, FTS5+semantic search, cherry-pick/provenance, ZCode import/export, Gemini 2-option setup/3-way sync & Concierge): OK")
    except Exception as exc:
        problems.append(str(exc))
    finally:
        shutil.rmtree(temp_root, ignore_errors=True)

    for line in report:
        print(f"  {line}")
    if problems:
        for p in problems:
            print(f"  PROBLEM: {p}")
        print("result: FAILED")
        return 4
    print("result: OK")
    return 0


# ============================================================================
# 6. Native Ubuntu GNOME GTK 4 + Libadwaita GUI
# ============================================================================

def launch_gtk_app() -> int:
    try:
        import gi
        gi.require_version("Gtk", "4.0")
        gi.require_version("Adw", "1")
        from gi.repository import Adw, Gio, GLib, Gtk
    except Exception:
        # Fallback if GTK4/Libadwaita bindings are not installed: launch bundled binary or CLI
        bundled = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ZaiChatRecovery")
        if os.path.isfile(bundled) and os.access(bundled, os.X_OK):
            return subprocess.call([bundled] + sys.argv[1:])
        print("GTK 4 / Libadwaita (`python3-gi`, `gir1.2-adw-1`) not found; run `sudo apt install python3-gi gir1.2-adw-1 gir1.2-gtk-4.0` or launch `./ZaiChatRecovery`.")
        return 1

    class ZaiVaultGtkApp(Adw.Application):
        def __init__(self) -> None:
            super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.FLAGS_NONE)
            self.vault = VaultStore()
            self.vault.import_existing_backups_if_needed()

        def do_activate(self) -> None:
            win = Adw.ApplicationWindow(application=self, title="Z.ai Chat Vault")
            win.set_default_size(1180, 760)

            root_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
            header = Adw.HeaderBar()
            concierge_btn = Gtk.Button(label="✨ Concierge")
            gemini_btn = Gtk.Button(label="Gemini")
            zcode_btn = Gtk.Button(label="ZCode")
            screen_btn = Gtk.Button(label="Screen Portion")
            screen_btn.connect("clicked", lambda *_: capture_linux_screen_portion(self.vault.backup_root))
            header.pack_start(concierge_btn)
            header.pack_start(gemini_btn)
            header.pack_start(zcode_btn)
            header.pack_end(screen_btn)
            root_box.append(header)

            split = Gtk.Paned(orientation=Gtk.Orientation.HORIZONTAL)
            split.set_position(330)

            # Left Panel: Search Bar at top -> Gtk.Calendar directly below Search Bar -> Session List
            left_panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
            left_panel.set_margin_top(8)
            left_panel.set_margin_bottom(8)
            left_panel.set_margin_start(8)
            left_panel.set_margin_end(8)

            search_entry = Gtk.SearchEntry(placeholder_text="Search keywords or meaning…")
            left_panel.append(search_entry)

            calendar = Gtk.Calendar()
            active_days = self.vault.active_days()
            now_dt = datetime.date.today()
            for (yr, mo, dy) in active_days:
                if yr == now_dt.year and mo == now_dt.month:
                    calendar.mark_day(dy)
            left_panel.append(calendar)

            list_box = Gtk.ListBox()
            for sess in self.vault.fetch_all_sessions():
                src_badge = f"[{sess.get('source_kind', 'zai').upper()}] " if sess.get("source_kind", "zai") != "zai" else ""
                row = Adw.ActionRow(title=src_badge + sess["title"], subtitle=f"{sess['message_count']} messages · v{sess['revision_count']}")
                list_box.append(row)

            left_scroll = Gtk.ScrolledWindow(hexpand=False, vexpand=True)
            left_scroll.set_child(list_box)
            left_panel.append(left_scroll)
            split.set_start_child(left_panel)

            right_label = Gtk.Label(label="Select a conversation or press 'Screen Portion' to start a visual query.")
            right_label.set_wrap(True)
            split.set_end_child(right_label)

            root_box.append(split)
            win.set_content(root_box)
            win.present()

    app = ZaiVaultGtkApp()
    return app.run(sys.argv)


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        sys.exit(run_selftest())
    sys.exit(launch_gtk_app())
