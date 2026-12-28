#!/usr/bin/env python3
"""Local-only, dependency-free control hub for the Feixun manager cockpit."""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import hashlib
import hmac
import html
import http.server
import json
import locale
import os
import re
import secrets
import shutil
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent
UI_ROOT = ROOT / "ui"
COCKPIT_FILE = ROOT.parent / "02-总经理驾驶舱.html"
TMP_ROOT = Path(r"J:\tmp\feixun-control-hub")
AUDIT_FILE = TMP_ROOT / "audit.jsonl"
MARKET_OUTPUT = Path(r"J:\Projects\market-workbench\output")
SHANGYAO_FILE = Path(r"J:\Projects\上药工作台\02-上药工作台.html")
BUSINESS_FILE = Path(r"J:\Projects\01-经营看板云端接入\11-经营日更分析\03-经营看板.html")
PROJECTS_FILE = ROOT / "projects.json"
MAGPIE_BASE = "http://127.0.0.1:3425"
SENSITIVE_KEYS = {
    "user", "username", "email", "account", "provider_account", "provider_key_name", "provider_key_id",
    "caller_key_id", "pin", "session_account", "session_official_login", "password",
    "passwd", "secret", "token", "access_token", "refresh_token", "api_key",
    "apikey", "authorization", "cookie", "private_key", "credential", "credentials",
}
SENSITIVE_KEY_PARTS = ("email", "phone", "mobile", "password", "passwd", "secret", "token", "cookie", "authorization", "private_key", "provider_account", "provider_key", "caller_key", "session_account", "official_login")
EMAIL_RE = re.compile(r"(?i)\b[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}\b")
PHONE_RE = re.compile(r"(?<!\d)(?:\+?86[- ]?)?1[3-9]\d{9}(?!\d)")
JWT_RE = re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b")
KEY_RE = re.compile(r"(?i)\b(?:sk|pk|rk|key|token|secret|bearer)[_-][A-Za-z0-9][A-Za-z0-9_.-]{7,}\b")
PRIVATE_RE = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S)
URL_SECRET_RE = re.compile(r"(?i)([?&](?:key|token|sig|signature|secret|password|auth)=)[^&#\s]+")

SERVICES = [
    {"id": "magpie", "name": "Magpie", "host": "127.0.0.1", "port": 3425, "url": "http://127.0.0.1:3425"},
    {"id": "studio", "name": "视频工坊", "host": "127.0.0.1", "port": 18620, "url": "http://127.0.0.1:18620"},
    {"id": "muse", "name": "Muse2API", "host": "127.0.0.1", "port": 18610, "url": "http://127.0.0.1:18610"},
    {"id": "workbuddy", "name": "WorkBuddy", "host": "127.0.0.1", "port": 4390, "url": "http://127.0.0.1:4390"},
    {"id": "nas", "name": "群晖 NAS", "host": "192.168.6.188", "port": 8088, "url": "http://192.168.6.188:8088"},
]
GROUPS = ("gptgod", "tier-work", "tier-free", "tier-review")
ROUTINGS = ("pace", "free-cheap", "expiring", "order", "rotate", "smart", "usage", "drain", "pace-drain", "cheap", "fast", "fit")
STAYS = ("auto", "session", "turn", "off")
TIERS = ("boss", "work", "free", "review")
EFFORTS = ("default", "medium", "high", "xhigh", "max")
PRESETS = {
    "saver": {
        "models": "group/tier-free,group/auto-deepseek-v4-1-flash,group/auto-minimax-m4",
        "routing": "expiring",
        "impact": "切换 tier-review 为临期免费与国产大池（零 Claude/Codex 消耗）；执行前自动保存 Magpie 快照",
    },
    "balanced": {
        "models": "group/auto-deepseek-v4-1-flash,group/auto-minimax-m4,wps-lingxi/GLM-5.4,doubao/kimi-k3-1-pro",
        "routing": "free-cheap",
        "impact": "切换 tier-review 为国产主力异构大池（与 Codex 天然异构，零 Claude 现金扣费）；执行前自动保存 Magpie 快照",
    },
    "turbo": {
        "models": "v7cn/claude-sonnet-5-6,group/auto-deepseek-v4-1-flash,group/auto-minimax-m4",
        "routing": "order",
        "impact": "【高成本预警】v7cn 为不可自动重置预付余额且 Pi 缓存命中 0%（历史长验实扣超 $200），仅限量切入 Sonnet 5.6 置首并留国产池兜底，不自动启用 Opus；执行前自动保存 Magpie 快照",
    },
}
ACTION_KEYS = {
    "cockpit_refresh": {"checkOnly"}, "studio_start": set(), "studio_stop": set(),
    "ashare_dryrun": {"date"}, "ashare_live": {"date", "liveKind"},
    "nas_sync_dryrun": set(), "nas_sync_apply": set(), "magpie_preset": {"preset"},
    "magpie_group_set": {"groupId", "routing", "stays"}, "magpie_checkin": set(),
}


def redact_string(value: str) -> str:
    value = PRIVATE_RE.sub("[REDACTED]", value)
    value = JWT_RE.sub("[REDACTED]", value)
    value = EMAIL_RE.sub("[REDACTED]", value)
    value = PHONE_RE.sub("[REDACTED]", value)
    value = URL_SECRET_RE.sub(r"\1[REDACTED]", value)
    value = KEY_RE.sub("[REDACTED]", value)
    return value


def is_sensitive_key(key: Any) -> bool:
    if not isinstance(key, str):
        return False
    low = key.casefold().replace("-", "_")
    return low in SENSITIVE_KEYS or any(part in low for part in SENSITIVE_KEY_PARTS)


def sanitize(value: Any) -> Any:
    if isinstance(value, dict):
        return {str(k): sanitize(v) for k, v in value.items() if not is_sensitive_key(k)}
    if isinstance(value, list):
        return [sanitize(v) for v in value]
    if isinstance(value, str):
        return redact_string(value)
    return value


def json_text(value: Any) -> str:
    clean = sanitize(value)
    # confirmToken is the intentional one-time capability returned by dryrun.
    # It is never written to audit and is consumed after one apply attempt.
    if isinstance(value, dict) and "confirmToken" in value and isinstance(value["confirmToken"], str):
        clean["confirmToken"] = value["confirmToken"]
    return json.dumps(clean, ensure_ascii=False, separators=(",", ":"))


def canonical(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def params_hash(action: str, params: dict[str, Any]) -> str:
    return hashlib.sha256(canonical({"action": action, "params": params}).encode("utf-8")).hexdigest()


def ensure_tmp() -> None:
    TMP_ROOT.mkdir(parents=True, exist_ok=True)


def audit(entry: dict[str, Any]) -> None:
    ensure_tmp()
    clean = sanitize(entry)
    with AUDIT_FILE.open("a", encoding="utf-8", newline="\n") as fh:
        fh.write(json.dumps(clean, ensure_ascii=False, separators=(",", ":")) + "\n")


def decode_process_output(value: bytes | str | None) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    try:
        return value.decode("utf-8")
    except UnicodeDecodeError:
        # Windows tools may still emit the active code page. Keep the server
        # alive and preserve readable output when a subprocess is not UTF-8.
        encoding = locale.getpreferredencoding(False) or "mbcs"
        return value.decode(encoding, errors="replace")


def run_process(args: list[str], timeout: int = 60) -> dict[str, Any]:
    try:
        proc = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=False, timeout=timeout)
        return {"exitCode": int(proc.returncode), "stdout": redact_string(decode_process_output(proc.stdout)), "stderr": redact_string(decode_process_output(proc.stderr))}
    except subprocess.TimeoutExpired as exc:
        return {"exitCode": 124, "stdout": redact_string(exc.stdout or "") if isinstance(exc.stdout, str) else "", "stderr": "timeout"}
    except OSError as exc:
        return {"exitCode": 127, "stdout": "", "stderr": redact_string(str(exc))}


def run_magpie(args: list[str]) -> dict[str, Any]:
    executable = shutil.which("magpie.com") or shutil.which("magpie") or "magpie"
    return run_process([executable, *args], timeout=60)


def fetch_json(path: str) -> Any:
    req = urllib.request.Request(MAGPIE_BASE + path, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as response:
        return json.loads(response.read().decode("utf-8"))


def _list_payload(payload: Any, names: tuple[str, ...]) -> list[Any]:
    if isinstance(payload, list):
        return payload
    if isinstance(payload, dict):
        for name in names:
            candidate = payload.get(name)
            if isinstance(candidate, list):
                return candidate
        for candidate in payload.values():
            if isinstance(candidate, dict):
                found = _list_payload(candidate, names)
                if found:
                    return found
    return []


def _number(value: Any) -> int | float | None:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _earliest_reset(values: list[Any]) -> str | None:
    candidates = [str(value).strip() for value in values if isinstance(value, str) and value.strip()]
    if not candidates:
        return None
    parsed: list[tuple[dt.datetime, str]] = []
    for value in candidates:
        try:
            parsed.append((dt.datetime.fromisoformat(value.replace("Z", "+00:00")), value))
        except ValueError:
            pass
    return min(parsed, key=lambda item: item[0])[1] if parsed else min(candidates)


def _quota_summary(row: dict[str, Any], windows: list[dict[str, Any]]) -> str:
    parts: list[str] = []
    for window in windows:
        name = str(window.get("name") or "窗口").strip()
        display = str(window.get("display") or "").strip()
        reset = str(window.get("resetsAt") or "").strip()
        if display:
            parts.append(f"{name} {display}")
        elif reset:
            parts.append(f"{name} 重置 {reset}")
    if parts:
        return "；".join(parts)
    for key in ("balance", "remaining"):
        value = row.get(key)
        if value not in (None, ""):
            return f"{key} {value}"
    return ""


def quota_payload() -> dict[str, Any]:
    try:
        raw = fetch_json("/v1/magpie/quotas")
        rows = _list_payload(raw, ("quotas", "items", "data", "accounts", "pools"))
        out = []
        seen: dict[str, int] = {}
        free_words = ("free", "免费", "签到", "魔粒", "智点", "积分")
        paid_providers = {"codex", "v7cn", "minimax-code"}
        for source_row in rows:
            row = source_row if isinstance(source_row, dict) else {"value": source_row}
            clean = sanitize(row)
            provider = str(clean.get("provider") or clean.get("name") or "unknown")
            seen[provider] = seen.get(provider, 0) + 1
            ident = seen[provider]
            source_windows = row.get("windows") if isinstance(row.get("windows"), list) else []
            windows = [sanitize(item) for item in source_windows if isinstance(item, dict)]
            used_values = [_number(window.get("used")) for window in windows]
            used_values = [value for value in used_values if value is not None]
            percent = max(used_values) if used_values else _number(clean.get("percent", clean.get("usagePercent", clean.get("usedPercent"))))
            if percent is None:
                used = _number(clean.get("used", clean.get("usage")))
                limit = _number(clean.get("limit", clean.get("quota", clean.get("total"))))
                if used is not None and limit:
                    percent = round(used * 100 / limit, 2)
            reset_at = _earliest_reset([window.get("resetsAt") for window in windows])
            if reset_at is None:
                reset_at = clean.get("resetAt", clean.get("reset_at", "")) or None
            summary = redact_string(_quota_summary(clean, windows))
            plan = str(clean.get("plan") or "")
            free = any(window.get("free") is True for window in windows)
            if not free and provider.casefold() not in paid_providers:
                free = any(word in " ".join((provider, plan, summary)).casefold() for word in free_words)
            out.append({
                "label": f"{provider} #{ident}",
                "provider": provider,
                "used": clean.get("used", clean.get("usage")),
                "limit": clean.get("limit", clean.get("quota", clean.get("total"))),
                "percent": percent,
                "resetAt": reset_at,
                "summary": summary,
                "error": clean.get("error", clean.get("status", "")),
                "free": bool(free),
                "raw": {**clean, "windows": windows},
            })
        return {"ok": True, "items": sanitize(out), "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    except Exception as exc:
        return {"ok": False, "items": [], "error": redact_string(str(exc)), "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}


def usage_payload(period: str) -> dict[str, Any]:
    if period not in ("today", "7d"):
        raise ValueError("period must be today or 7d")
    try:
        raw = fetch_json(f"/v1/magpie/usage?period={period}")
        clean = sanitize(raw)
        return {"ok": True, "period": period, "data": clean, "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    except Exception as exc:
        return {"ok": False, "period": period, "data": {}, "error": redact_string(str(exc)), "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}


def probe(host: str, port: int) -> bool:
    try:
        with socket.create_connection((host, port), timeout=1.5):
            return True
    except OSError:
        return False


def services_payload() -> dict[str, Any]:
    rows = []
    for service in SERVICES:
        row = dict(service)
        row["online"] = probe(service["host"], service["port"])
        rows.append(row)
    return {"services": rows, "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}


def cockpit_payload() -> dict[str, Any]:
    out: dict[str, Any] = {
        "path": str(COCKPIT_FILE), "available": False, "updatedAt": None,
        "at": None, "products": None, "tasks": None, "holds": None,
    }
    try:
        stat = COCKPIT_FILE.stat()
        out["available"] = COCKPIT_FILE.is_file()
        out["updatedAt"] = dt.datetime.fromtimestamp(stat.st_mtime, dt.timezone.utc).isoformat()
        text = COCKPIT_FILE.read_text(encoding="utf-8", errors="replace")
        match = re.search(
            r'<script\b(?=[^>]*\btype=["\']application/json["\'])(?=[^>]*\bid=["\']data["\'])[^>]*>(.*?)</script>',
            text, re.I | re.S,
        )
        if match:
            try:
                data = json.loads(match.group(1).strip())
            except (TypeError, ValueError, json.JSONDecodeError):
                data = None
            if isinstance(data, dict):
                out["at"] = data.get("at")
                for field in ("products", "tasks", "holds"):
                    value = data.get(field)
                    out[field] = len(value) if isinstance(value, list) else None
    except OSError:
        pass
    return sanitize(out)


def workbench_file(path: Path) -> dict[str, Any]:
    try:
        stat = path.stat()
        return {"exists": path.is_file(), "fileName": path.name, "bytes": stat.st_size, "updatedAt": dt.datetime.fromtimestamp(stat.st_mtime, dt.timezone.utc).isoformat()}
    except OSError:
        return {"exists": False, "fileName": path.name, "bytes": None, "updatedAt": None}


def workbenches_payload() -> dict[str, Any]:
    def latest(pattern: str) -> dict[str, Any]:
        try:
            files = [item for item in MARKET_OUTPUT.glob(pattern) if item.is_file()]
            if not files:
                return {"exists": False, "fileName": None, "bytes": None, "updatedAt": None}
            return workbench_file(max(files, key=lambda item: item.stat().st_mtime))
        except OSError:
            return {"exists": False, "fileName": None, "bytes": None, "updatedAt": None}
    return sanitize({
        "ok": True,
        "market": {"midday": latest("market_workbench_*_midday.html"), "review": latest("market_workbench_*_review.html")},
        "shangyao": workbench_file(SHANGYAO_FILE),
        "business": workbench_file(BUSINESS_FILE),
        "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
    })


def _github_json(args: list[str], timeout: int = 20) -> Any:
    result = run_process(args, timeout=timeout)
    if result.get("exitCode") != 0:
        return None
    try:
        return json.loads(result.get("stdout", ""))
    except (TypeError, ValueError):
        return None


def github_projects_payload() -> dict[str, Any]:
    """Read GitHub repositories through gh without exposing credentials or mutating repos."""
    fields = "nameWithOwner,name,description,isPrivate,isArchived,isFork,defaultBranchRef,pushedAt,updatedAt,url,visibility"
    raw = _github_json(["gh", "repo", "list", "--limit", "100", "--json", fields])
    if not isinstance(raw, list):
        return {"ok": False, "items": [], "error": "GitHub 项目列表不可用", "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    items: list[dict[str, Any]] = []
    for repo in raw:
        if not isinstance(repo, dict):
            continue
        name = str(repo.get("nameWithOwner") or "").strip()
        if not name:
            continue
        branch_data = _github_json(["gh", "api", f"repos/{name}/branches?per_page=100"], timeout=15)
        commit_data = _github_json(["gh", "api", f"repos/{name}/commits?per_page=5"], timeout=15)
        branches = [str(row.get("name")) for row in branch_data if isinstance(row, dict) and row.get("name")] if isinstance(branch_data, list) else []
        activity = []
        if isinstance(commit_data, list):
            for commit in commit_data:
                if not isinstance(commit, dict):
                    continue
                commit_info = commit.get("commit") if isinstance(commit.get("commit"), dict) else {}
                author = commit_info.get("author") if isinstance(commit_info.get("author"), dict) else {}
                activity.append({
                    "sha": str(commit.get("sha") or "")[:12],
                    "message": str(commit_info.get("message") or "").splitlines()[0][:160],
                    "author": str(author.get("name") or "未知"),
                    "date": author.get("date"),
                    "url": commit.get("html_url"),
                })
        default_ref = repo.get("defaultBranchRef") if isinstance(repo.get("defaultBranchRef"), dict) else {}
        status = "归档" if repo.get("isArchived") else ("派生" if repo.get("isFork") else "活跃")
        items.append({
            "name": repo.get("name"), "nameWithOwner": name,
            "description": repo.get("description") or "",
            "private": bool(repo.get("isPrivate")), "visibility": repo.get("visibility"),
            "status": status, "archived": bool(repo.get("isArchived")), "fork": bool(repo.get("isFork")),
            "defaultBranch": default_ref.get("name") or "main", "branches": branches,
            "pushedAt": repo.get("pushedAt"), "updatedAt": repo.get("updatedAt"),
            "url": repo.get("url"), "recentActivity": activity,
        })
    return sanitize({"ok": True, "items": items, "count": len(items), "fetchedAt": dt.datetime.now(dt.timezone.utc).isoformat()})


def projects_payload() -> dict[str, Any]:
    """Load the local workbench directory from a relative, credential-free config."""
    try:
        raw = json.loads(PROJECTS_FILE.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return {"ok": False, "items": [], "error": "项目入口配置不可用"}
    if not isinstance(raw, list):
        return {"ok": False, "items": [], "error": "项目入口配置必须是数组"}
    services = {row.get("id"): row for row in services_payload().get("services", []) if isinstance(row, dict)}
    items: list[dict[str, Any]] = []
    for row in raw:
        if not isinstance(row, dict):
            continue
        entry = row.get("entry")
        if entry is not None and not isinstance(entry, str):
            continue
        service_id = row.get("serviceId")
        service = services.get(service_id) if service_id else None
        items.append({"id": str(row.get("id") or ""), "name": str(row.get("name") or "未命名项目"), "purpose": str(row.get("purpose") or ""), "status": str(row.get("status") or "unknown"), "availability": "online" if service and service.get("online") else ("offline" if service_id else str(row.get("availability") or "ready")), "entry": entry, "serviceId": service_id, "kind": str(row.get("kind") or "工作台")})
    return sanitize({"ok": True, "items": items, "count": len(items), "config": PROJECTS_FILE.name})


def default_groups() -> list[dict[str, Any]]:
    return [{"groupId": gid, "routing": "smart", "stays": "session", "members": 0, "source": "fallback"} for gid in GROUPS]


def parse_groups(result: dict[str, Any]) -> list[dict[str, Any]]:
    text = (result.get("stdout") or "").strip()
    try:
        raw = json.loads(text)
    except (ValueError, TypeError):
        raw = None
    rows = _list_payload(raw, ("groups", "items", "data")) if raw is not None else []
    if rows:
        output = []
        for row in rows:
            if not isinstance(row, dict):
                continue
            clean = sanitize(row)
            gid = str(clean.get("groupId", clean.get("id", clean.get("name", "")))).strip()
            if gid.startswith("group/"):
                gid = gid[6:]
            if not gid:
                continue
            output.append({
                "groupId": gid,
                "routing": clean.get("routing", "unknown"),
                "stays": clean.get("stays", clean.get("stay", "详见 group show")),
                "members": clean.get("members", clean.get("memberCount", 0)),
                "summary": clean.get("summary", ""),
            })
        if output:
            return output
    output = []
    route_pattern = r"\b(" + "|".join(re.escape(value) for value in ROUTINGS) + r")\b"
    stay_pattern = r"\b(" + "|".join(re.escape(value) for value in STAYS) + r")\b"
    for line in text.splitlines():
        match = re.search(r"(?:^|\s)group/([^\s]+)", line)
        if not match:
            continue
        gid = match.group(1).strip("|,;[]()")
        if not gid:
            continue
        route_match = re.search(route_pattern, line, re.I)
        stay_match = re.search(stay_pattern, line, re.I)
        output.append({
            "groupId": gid,
            "routing": route_match.group(1) if route_match else "unknown",
            "stays": stay_match.group(1) if stay_match else "详见 group show",
            "members": 0,
            "summary": redact_string(" ".join(line.split()))[:240],
        })
    return output or default_groups()


def parse_profiles(result: dict[str, Any]) -> list[dict[str, Any]]:
    text = (result.get("stdout") or "").strip()
    try:
        raw = json.loads(text)
    except (ValueError, TypeError):
        raw = None
    rows = _list_payload(raw, ("profiles", "items", "data")) if raw is not None else []
    if rows:
        output = []
        for row in rows[:20]:
            if isinstance(row, dict):
                clean = sanitize(row)
                clean.pop("user", None)
                clean.pop("email", None)
                output.append(clean)
        if output:
            return output
    return [{"summary": redact_string(" ".join(line.split()))[:240]} for line in text.splitlines() if line.strip()][:20]


class HubState:
    def __init__(self, token: str) -> None:
        self.token = token
        self.started_at = dt.datetime.now(dt.timezone.utc).isoformat()
        self.confirmations: dict[str, tuple[str, str, float]] = {}
        self.confirm_lock = threading.Lock()
        self.groups_cache: tuple[float, list[dict[str, Any]]] = (0.0, default_groups())
        self.profiles_cache: tuple[float, list[dict[str, Any]]] = (0.0, [])
        self.shutdown_requested = threading.Event()

    def issue_confirmation(self, action: str, digest: str) -> str:
        token = secrets.token_hex(32)
        with self.confirm_lock:
            self.confirmations[token] = (action, digest, time.time() + 120)
        return token

    def consume_confirmation(self, token: str, action: str, digest: str) -> bool:
        with self.confirm_lock:
            item = self.confirmations.pop(token, None)
        if not item:
            return False
        return item[0] == action and hmac.compare_digest(item[1], digest) and item[2] >= time.time()


PS = "powershell.exe"
ACTION_SPECS: dict[str, dict[str, Any]] = {
    "cockpit_refresh": {"summary": "静态驾驶舱只读体检或刷新", "script": r"J:\斐讯\总经理驾驶舱\03-刷新.ps1", "base": []},
    "studio_start": {"summary": "后台启动 AI 视频创意工坊", "script": r"J:\Projects\video-pipeline\scripts\start-studio.ps1", "base": ["-Background", "-NoOpen"]},
    "studio_stop": {"summary": "停止 AI 视频创意工坊", "script": r"J:\Projects\video-pipeline\scripts\start-studio.ps1", "base": ["-Stop"]},
    "ashare_dryrun": {"summary": "A 股实时复盘预演，不写入结果", "script": r"J:\Projects\market-workbench\scripts\run-daily-review.ps1", "base": ["-Live", "-DryRun"]},
    "ashare_live": {"summary": "A 股联网实时复盘", "script": r"J:\Projects\market-workbench\scripts\run-daily-review.ps1", "base": ["-Live"]},
    "nas_sync_dryrun": {"summary": "群晖同步预演，不写入 NAS", "script": r"J:\Projects\nas-ds220plus\scripts\sync-to-nas.ps1", "base": ["-DryRun", "-NoPrompt"]},
    "nas_sync_apply": {"summary": "群晖脱敏交付物真实同步", "script": r"J:\Projects\nas-ds220plus\scripts\sync-to-nas.ps1", "base": ["-Execute", "-NoPrompt"]},
}


def validate_action(action: Any, params: Any) -> dict[str, Any]:
    if not isinstance(action, str) or action not in ACTION_KEYS:
        raise ValueError("action is not allowed")
    if not isinstance(params, dict):
        raise ValueError("params must be an object")
    unknown = set(params) - ACTION_KEYS[action]
    if unknown:
        raise ValueError("unsupported parameter")
    normalized = dict(params)
    if action == "cockpit_refresh" and "checkOnly" in normalized and not isinstance(normalized["checkOnly"], bool):
        raise ValueError("checkOnly must be boolean")
    if action in ("ashare_dryrun", "ashare_live"):
        if "date" in normalized and (not isinstance(normalized["date"], str) or not re.fullmatch(r"\d{8}", normalized["date"])):
            raise ValueError("date must match YYYYMMDD")
        if action == "ashare_live" and normalized.get("liveKind") not in ("midday", "review"):
            raise ValueError("liveKind must be midday or review")
    if action == "magpie_preset" and normalized.get("preset") not in PRESETS:
        raise ValueError("preset is not allowed")
    if action == "magpie_group_set":
        if normalized.get("groupId") not in GROUPS or normalized.get("routing") not in ROUTINGS or normalized.get("stays") not in STAYS:
            raise ValueError("groupId, routing, or stays is not allowed")
    return normalized


def action_command(action: str, params: dict[str, Any]) -> tuple[list[list[str]], str]:
    if action.startswith("magpie_"):
        if action == "magpie_preset":
            spec = PRESETS[params["preset"]]
            return [
                ["magpie", "group", "set", "tier-review", f"models={spec['models']}", f"routing={spec['routing']}", "stays=session"]
            ], f"magpie group set tier-review models={spec['models']} routing={spec['routing']} stays=session"
        if action == "magpie_group_set":
            return [["magpie", "group", "set", params["groupId"], f"routing={params['routing']}", f"stays={params['stays']}" ]], f"magpie group set {params['groupId']} routing={params['routing']} stays={params['stays']}"
        return [["magpie", "accounts", "checkin"]], "magpie accounts checkin"
    spec = ACTION_SPECS[action]
    args = [PS, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", spec["script"], *spec["base"]]
    if action == "cockpit_refresh" and params.get("checkOnly"):
        args.extend(["-Check", "-Offline"])
    if action in ("ashare_dryrun", "ashare_live"):
        if params.get("date"):
            args.extend(["-LiveDate", params["date"]])
        if action == "ashare_live":
            args.extend(["-LiveKind", params["liveKind"]])
    return [args], " ".join(subprocess.list2cmdline([str(x)]) for x in args)


def action_preview(action: str, params: dict[str, Any]) -> dict[str, Any]:
    commands, display = action_command(action, params)
    if action == "magpie_preset" or action == "magpie_group_set":
        display = "magpie save hub-auto-YYYYMMDD-HHMMSS; " + display
    impact = {
        "cockpit_refresh": "刷新本地快照，checkOnly 只做离线校验",
        "studio_start": "启动本机视频工坊后台进程",
        "studio_stop": "停止本机视频工坊进程",
        "ashare_dryrun": "联网读取行情但不写入复盘结果",
        "ashare_live": "联网读取行情并按指定时段执行复盘",
        "nas_sync_dryrun": "只统计同步计划，不写 NAS",
        "nas_sync_apply": "向 NAS 写入脱敏交付物，不删除目标文件",
        "magpie_preset": PRESETS[params["preset"]]["impact"] if params.get("preset") in PRESETS else "修改 tier-review 模型顺序，执行前自动保存快照",
        "magpie_group_set": "修改指定 Magpie 路由组，执行前自动保存快照",
        "magpie_checkin": "执行 Magpie 账号签到",
    }[action]
    return {"action": action, "summary": ACTION_SPECS.get(action, {}).get("summary", "Magpie 操作"), "commandPreview": display, "commands": commands, "impact": impact, "rollbackHint": "使用同名 Magpie 快照或对应脚本的停止/回滚流程恢复"}


def execute_action(action: str, params: dict[str, Any]) -> dict[str, Any]:
    commands, _ = action_command(action, params)
    if action in ("magpie_preset", "magpie_group_set"):
        stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        snap = run_magpie(["save", f"hub-auto-{stamp}"])
        if snap["exitCode"] != 0:
            return {"exitCode": snap["exitCode"], "stdout": "", "stderr": "snapshot failed"}
    results = []
    for command in commands:
        if command and command[0] == "magpie":
            results.append(run_magpie(command[1:]))
        else:
            results.append(run_process(command, timeout=60))
    return results[-1] if results else {"exitCode": 0, "stdout": "", "stderr": ""}


def read_recent_audit(limit: int = 30) -> list[Any]:
    if not AUDIT_FILE.is_file():
        return []
    rows = []
    try:
        for line in AUDIT_FILE.read_text(encoding="utf-8").splitlines()[-limit:]:
            try:
                rows.append(sanitize(json.loads(line)))
            except ValueError:
                continue
    except OSError:
        return []
    return rows


def run_ps_json(script: Path, args: list[str]) -> dict[str, Any]:
    result = run_process([PS, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script), *args])
    text = result["stdout"].strip()
    try:
        return {"ok": result["exitCode"] == 0, "data": sanitize(json.loads(text)), "exitCode": result["exitCode"], "stderr": result["stderr"]}
    except (ValueError, TypeError):
        return {"ok": result["exitCode"] == 0, "data": {}, "output": redact_string(text[-12000:]), "exitCode": result["exitCode"], "stderr": result["stderr"]}


class HubHandler(http.server.BaseHTTPRequestHandler):
    server_version = "FeixunControlHub/1.0"
    protocol_version = "HTTP/1.1"

    @property
    def hub(self) -> HubState:
        return self.server.hub  # type: ignore[attr-defined]

    @property
    def port(self) -> int:
        return int(self.server.server_address[1])

    def log_message(self, fmt: str, *args: Any) -> None:
        logger = getattr(self.server, "log_file", None)
        if logger:
            try:
                with open(logger, "a", encoding="utf-8") as fh:
                    fh.write((fmt % args) + "\n")
            except OSError:
                pass

    def _headers(self, csp: str | None = None) -> None:
        self.send_header("Content-Security-Policy", csp or "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")

    def _host_ok(self) -> bool:
        raw = self.headers.get("Host", "")
        if not raw or raw.startswith("["):
            return False
        host, sep, supplied_port = raw.partition(":")
        if host.casefold() not in ("127.0.0.1", "localhost"):
            return False
        return not sep or supplied_port == str(self.port)

    def _same_origin(self) -> bool:
        for name in ("Origin", "Referer"):
            value = self.headers.get(name)
            if not value:
                continue
            try:
                parsed = urllib.parse.urlsplit(value)
            except ValueError:
                return False
            if parsed.scheme != "http" or parsed.hostname not in ("127.0.0.1", "localhost") or parsed.port != self.port:
                return False
            if parsed.port is None and name == "Origin":
                return False
        return True

    def _write(self, status: int, body: bytes, content_type: str, csp: str | None = None) -> None:
        self.send_response(status)
        self._headers(csp)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _json(self, status: int, payload: Any) -> None:
        self._write(status, json_text(payload).encode("utf-8"), "application/json; charset=utf-8")

    def _error(self, status: int, message: str) -> None:
        self._json(status, {"ok": False, "error": redact_string(message)})

    def _auth_post(self) -> bool:
        if not self._host_ok():
            self._error(403, "invalid Host")
            return False
        supplied = self.headers.get("X-Hub-Token", "")
        if not hmac.compare_digest(supplied, self.hub.token) or not self._same_origin():
            self._error(403, "forbidden")
            return False
        return True

    def _body(self) -> dict[str, Any]:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ValueError("invalid content length")
        if length < 0 or length > 2 * 1024 * 1024:
            raise ValueError("request too large")
        raw = self.rfile.read(length) if length else b"{}"
        value = json.loads(raw.decode("utf-8"))
        if not isinstance(value, dict):
            raise ValueError("body must be an object")
        return value

    def do_GET(self) -> None:
        if not self._host_ok():
            self._error(403, "invalid Host")
            return
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        if path.startswith("/api/"):
            self._get_api(path, urllib.parse.parse_qs(parsed.query))
            return
        if path == "/cockpit.html":
            self._serve_cockpit()
            return
        self._serve_static(path)

    def _get_api(self, path: str, query: dict[str, list[str]]) -> None:
        if path == "/api/services":
            self._json(200, services_payload())
        elif path == "/api/projects":
            self._json(200, projects_payload())
        elif path == "/api/static-cockpit":
            self._json(200, cockpit_payload())
        elif path == "/api/quotas":
            self._json(200, quota_payload())
        elif path == "/api/usage":
            try:
                self._json(200, usage_payload(query.get("period", ["today"])[0]))
            except ValueError as exc:
                self._error(400, str(exc))
        elif path == "/api/workbenches":
            self._json(200, workbenches_payload())
        elif path == "/api/github/projects":
            self._json(200, github_projects_payload())
        elif path == "/api/magpie/profiles":
            self._json(200, {"ok": True, "cached": True, "fetchedAt": self.hub.profiles_cache[0], "items": self.hub.profiles_cache[1]})
        elif path == "/api/groups":
            self._json(200, {"ok": True, "cached": True, "fetchedAt": self.hub.groups_cache[0], "items": self.hub.groups_cache[1]})
        elif path == "/api/orca":
            self._json(200, self._orca_payload())
        elif path == "/api/audit":
            self._json(200, {"items": read_recent_audit(30)})
        else:
            self._error(404, "unknown endpoint")

    def _orca_payload(self) -> dict[str, Any]:
        policy = run_ps_json(Path(r"J:\斐讯\调度\01-显式派单.ps1"), ["-PolicyJson"])
        brief = run_ps_json(Path(r"J:\斐讯\调度\18-接班摘要.ps1"), ["-All", "-Json"])
        decision_count = 0
        holds = 0
        if isinstance(brief.get("data"), dict):
            items = brief["data"].get("事项", [])
            decision_count = sum(1 for item in items if isinstance(item, dict) and item.get("状态") == "待决定")
            holds = len(brief["data"].get("占位", [])) if isinstance(brief["data"].get("占位"), list) else 0
        terminal_result = run_process(["orca", "terminal", "list", "--json"], timeout=5)
        terminal_count: Any = "未核实"
        if terminal_result.get("exitCode") == 0:
            try:
                terminal_data = json.loads(terminal_result.get("stdout", ""))
                terminal_count = terminal_data.get("result", terminal_data).get("totalCount", "未核实") if isinstance(terminal_data, dict) else "未核实"
            except (ValueError, AttributeError, TypeError):
                terminal_count = "未核实"
        return {"policy": policy, "brief": brief, "metrics": {"holds": holds, "decisions": decision_count, "terminals": terminal_count}}

    def _serve_static(self, path: str) -> None:
        if path in ("", "/"):
            rel = "index.html"
        else:
            rel = path.lstrip("/")
        if not rel or any(part.startswith(".") for part in rel.split("/")) or ".." in rel.split("/"):
            self._error(403, "invalid static path")
            return
        if Path(rel).suffix.casefold() not in {".html", ".css", ".js", ".svg", ".png", ".ico"}:
            self._error(404, "static resource not allowed")
            return
        try:
            target = safe_join(UI_ROOT, rel)
            data = target.read_bytes()
        except (OSError, ValueError):
            self._error(404, "static resource not found")
            return
        content_type = {".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon"}[target.suffix.casefold()]
        if target.name.casefold() == "index.html":
            marker = b'<meta name="hub-token" content="">'
            meta = f'<meta name="hub-token" content="{html.escape(self.hub.token, quote=True)}">'.encode("utf-8")
            data = data.replace(marker, meta, 1)
        self._write(200, data, content_type)

    def _serve_cockpit(self) -> None:
        try:
            if COCKPIT_FILE.is_symlink():
                raise OSError("symlink")
            csp = "default-src 'none'; base-uri 'none'; object-src 'none'; form-action 'none'; connect-src 'none'; img-src data: 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src 'none'; frame-ancestors 'none'"
            self._write(200, COCKPIT_FILE.read_bytes(), "text/html; charset=utf-8", csp=csp)
        except OSError:
            self._error(404, "cockpit unavailable")

    def do_POST(self) -> None:
        if not self._auth_post():
            return
        parsed = urllib.parse.urlsplit(self.path)
        try:
            body = self._body()
        except (ValueError, UnicodeError, json.JSONDecodeError) as exc:
            self._error(400, str(exc))
            return
        if parsed.path == "/api/shutdown":
            self._json(200, {"ok": True, "message": "shutdown requested"})
            self.hub.shutdown_requested.set()
            threading.Thread(target=self.server.shutdown, daemon=True).start()
        elif parsed.path == "/api/action":
            self._action(body)
        elif parsed.path == "/api/dispatch/preview":
            self._dispatch_preview(body)
        elif parsed.path == "/api/magpie/refresh-groups":
            self._refresh_groups()
        else:
            self._error(404, "unknown endpoint")

    def _action(self, body: dict[str, Any]) -> None:
        action = body.get("action")
        mode = body.get("mode")
        params = body.get("params", {})
        try:
            normalized = validate_action(action, params)
        except ValueError as exc:
            self._error(400, str(exc))
            return
        digest = params_hash(action, normalized)
        if mode == "dryrun":
            preview = action_preview(action, normalized)
            token = self.hub.issue_confirmation(action, digest)
            preview.update({"ok": True, "mode": "dryrun", "confirmToken": token, "expiresIn": 120})
            audit({"at": dt.datetime.now(dt.timezone.utc).isoformat(), "action": action, "mode": "dryrun", "exitCode": None, "durationMs": 0, "summary": preview["summary"]})
            self._json(200, preview)
            return
        if mode != "apply":
            self._error(400, "mode must be dryrun or apply")
            return
        token = body.get("confirmToken")
        if not isinstance(token, str) or not self.hub.consume_confirmation(token, action, digest):
            self._error(403, "confirmation token invalid or expired")
            return
        started = time.monotonic()
        result = execute_action(action, normalized)
        elapsed = round((time.monotonic() - started) * 1000)
        audit({"at": dt.datetime.now(dt.timezone.utc).isoformat(), "action": action, "mode": "apply", "exitCode": result.get("exitCode"), "durationMs": elapsed, "summary": redact_string(result.get("stdout", "")[-500:]), "failure": redact_string(result.get("stderr", "")[-500:]) if result.get("exitCode", 0) else ""})
        self._json(200 if result.get("exitCode") == 0 else 502, {"ok": result.get("exitCode") == 0, "action": action, "mode": "apply", "exitCode": result.get("exitCode"), "stdout": result.get("stdout", "")[-4000:], "stderr": result.get("stderr", "")[-2000:]})

    def _dispatch_preview(self, body: dict[str, Any]) -> None:
        dept = body.get("dept")
        if dept not in ("01", "02", "03", "04", "05", "06"):
            self._error(400, "dept must be 01 through 06")
            return
        tier = body.get("tier")
        effort = body.get("effort")
        if tier is not None and tier not in TIERS:
            self._error(400, "tier is not allowed")
            return
        if effort is not None and effort not in EFFORTS:
            self._error(400, "effort is not allowed")
            return
        args = ["-Dept", dept]
        if tier:
            args.extend(["-Tier", tier])
        if effort and effort != "default":
            args.extend(["-Effort", effort])
        result = run_ps_json(Path(r"J:\斐讯\调度\01-显式派单.ps1"), args)
        output = result.get("output") or json.dumps(result.get("data", {}), ensure_ascii=False)
        output = redact_string(str(output))[-12000:]
        command = "powershell -NoProfile -ExecutionPolicy Bypass -File J:\\斐讯\\调度\\01-显式派单.ps1 " + " ".join(subprocess.list2cmdline([x]) for x in args)
        self._json(200, {"ok": result.get("ok", False), "dept": dept, "tier": tier or "default", "effort": effort or "default", "output": output, "command": command, "apply": False})

    def _refresh_groups(self) -> None:
        def refresh() -> None:
            groups = run_magpie(["groups"])
            profiles = run_magpie(["profiles"])
            self.hub.groups_cache = (time.time(), parse_groups(groups))
            self.hub.profiles_cache = (time.time(), parse_profiles(profiles))
        threading.Thread(target=refresh, daemon=True).start()
        self._json(202, {"ok": True, "started": True, "items": self.hub.groups_cache[1], "profiles": self.hub.profiles_cache[1]})


def safe_join(root: Path, relative: str) -> Path:
    if not relative or relative.startswith("/") or any(part in ("", ".", "..") or part.startswith(".") for part in relative.replace("\\", "/").split("/")):
        raise ValueError("unsafe path")
    if root.is_symlink():
        raise ValueError("symlink root")
    root_real = root.resolve(strict=True)
    target = (root_real / relative).resolve(strict=False)
    if os.path.commonpath((str(root_real), str(target))) != str(root_real):
        raise ValueError("path traversal")
    cursor = root_real
    for part in relative.split("/"):
        cursor = cursor / part
        if cursor.is_symlink():
            raise ValueError("symlink")
    return target


class HubServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, host: str, port: int, token: str | None = None, log_file: str | None = None):
        if host not in ("127.0.0.1", "localhost"):
            raise ValueError("host must be 127.0.0.1 or localhost")
        self.hub = HubState(token or secrets.token_hex(32))
        self.log_file = log_file
        super().__init__(("127.0.0.1", port), HubHandler)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Feixun local control hub")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18800)
    parser.add_argument("--token")
    parser.add_argument("--log-file")
    args = parser.parse_args(argv)
    if args.host not in ("127.0.0.1", "localhost"):
        parser.error("--host only accepts 127.0.0.1 or localhost")
    if not 0 <= args.port <= 65535:
        parser.error("--port must be between 0 and 65535")
    try:
        server = HubServer(args.host, args.port, args.token, args.log_file)
    except OSError as exc:
        print(f"无法监听回环端口: {exc}", flush=True)
        return 2
    def serve() -> None:
        print(json.dumps({"port": server.server_address[1]}, ensure_ascii=False), flush=True)
        server.serve_forever(poll_interval=0.2)
    try:
        if args.log_file:
            log_path = Path(args.log_file)
            log_path.parent.mkdir(parents=True, exist_ok=True)
            with log_path.open("w", encoding="utf-8", newline="\n") as stream:
                with contextlib.redirect_stdout(stream), contextlib.redirect_stderr(stream):
                    serve()
        else:
            serve()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
