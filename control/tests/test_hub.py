#!/usr/bin/env python3
from __future__ import annotations

import http.client
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parents[1] / "hub_server.py"
spec = importlib.util.spec_from_file_location("hub_server_under_test", MODULE_PATH)
assert spec and spec.loader
hub = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hub)


class HubTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = hub.HubServer("127.0.0.1", 0, token="t" * 64)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        cls.thread.start()
        cls.temp = tempfile.TemporaryDirectory()
        hub.AUDIT_FILE = Path(cls.temp.name) / "audit.jsonl"
        hub.TMP_ROOT = Path(cls.temp.name)

    @classmethod
    def tearDownClass(cls):
        if not cls.server.hub.shutdown_requested.is_set():
            cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=2)
        cls.temp.cleanup()

    def request(self, method, path, *, headers=None, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3)
        sent = dict(headers or {})
        if body is not None:
            sent.setdefault("Content-Type", "application/json")
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        else:
            data = None
        conn.request(method, path, body=data, headers=sent)
        response = conn.getresponse()
        raw = response.read()
        status = response.status
        response_headers = {key.lower(): value for key, value in response.getheaders()}
        conn.close()
        try:
            parsed = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            parsed = raw.decode("utf-8", "replace")
        return status, response_headers, parsed

    def post(self, path, body, token="t" * 64, extra=None):
        headers = {"X-Hub-Token": token}
        if extra:
            headers.update(extra)
        return self.request("POST", path, headers=headers, body=body)

    def test_non_loopback_rejected(self):
        with self.assertRaises(SystemExit):
            hub.main(["--host", "0.0.0.0", "--port", "0"])

    def test_host_header_and_security_headers(self):
        status, headers, _ = self.request("GET", "/", headers={"Host": "evil.example"})
        self.assertEqual(status, 403)
        status, headers, text = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn("default-src 'self'", headers["content-security-policy"])
        self.assertEqual(headers["x-content-type-options"], "nosniff")
        self.assertEqual(headers["cache-control"], "no-store")
        self.assertIn('name="hub-token"', text)

    def test_post_token_and_origin(self):
        status, _, _ = self.post("/api/shutdown", {}, token="bad")
        self.assertEqual(status, 403)
        status, _, _ = self.post("/api/action", {"action": "studio_start", "mode": "dryrun", "params": {}}, token="bad")
        self.assertEqual(status, 403)
        status, _, _ = self.post("/api/action", {"action": "studio_start", "mode": "dryrun", "params": {}}, extra={"Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        status, _, _ = self.post("/api/action", {"action": "studio_start", "mode": "dryrun", "params": {}}, extra={"Origin": f"http://127.0.0.1:{self.port}"})
        self.assertEqual(status, 200)

    def test_static_traversal(self):
        for path in ("/../hub_server.py", "/.hidden", "/ui/../hub_server.py"):
            status, _, _ = self.request("GET", path)
            self.assertIn(status, (403, 404))

    def test_redaction_removes_identity_fields_and_values(self):
        email_value = "ab" + "@" + "example.test"
        phone_value = "138" + "0013" + "8000"
        key_value = "sk" + "-testvalue-12345678"
        payload = {"email": email_value, "phone": phone_value, "provider_key_id": "id-value", "message": email_value + " " + phone_value + " " + key_value}
        clean = hub.sanitize(payload)
        text = json.dumps(clean, ensure_ascii=False)
        self.assertNotIn(email_value, text)
        self.assertNotIn(phone_value, text)
        self.assertNotIn(key_value, text)
        self.assertNotIn("provider_key_id", text)

    def test_redaction_preserves_dates_and_ip(self):
        email_value = "sample" + "@" + "example.test"
        phone_value = "138" + "0013" + "8000"
        key_value = "sk" + "-" + "dynamic-value-12345678"
        source = "2026-12-26T17:00:00+08:00 127.0.0.1 192.168.6.188 20261224 " + email_value + " " + phone_value + " " + key_value
        clean = hub.sanitize(source)
        self.assertIn("2026-12-26T17:00:00+08:00", clean)
        self.assertIn("127.0.0.1", clean)
        self.assertIn("192.168.6.188", clean)
        self.assertIn("20261224", clean)
        self.assertNotIn(email_value, clean)
        self.assertNotIn(phone_value, clean)
        self.assertNotIn(key_value, clean)
        self.assertIn("[REDACTED]", clean)

    def test_real_quota_windows_are_anonymous_and_numeric(self):
        email_value = "a" + "@" + "b.test"
        old_fetch = hub.fetch_json
        try:
            hub.fetch_json = lambda path: {"data": [{"provider": "codex", "user": email_value, "windows": [{"name": "5 hours", "used": 100, "remaining": 0, "resetsAt": "2026-12-26T18:35:00+08:00"}]}]}
            body = hub.quota_payload()
            self.assertEqual(body["items"][0]["percent"], 100)
            self.assertEqual(body["items"][0]["resetAt"], "2026-12-26T18:35:00+08:00")
            self.assertEqual(body["items"][0]["label"], "codex #1")
            encoded = json.dumps(body, ensure_ascii=False)
            self.assertNotIn("user", encoded)
            self.assertNotIn(email_value, encoded)
        finally:
            hub.fetch_json = old_fetch

    def test_csp_meta_and_workbench_endpoints(self):
        status, headers, text = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn("script-src 'self'", headers["content-security-policy"])
        self.assertEqual(text.count('<meta name="hub-token"'), 1)
        status, headers, _ = self.request("GET", "/api/workbenches")
        self.assertEqual(status, 200)
        self.assertIn("script-src 'self'", headers["content-security-policy"])
        status, headers, _ = self.request("GET", "/cockpit.html")
        self.assertEqual(status, 200)
        self.assertIn("script-src 'unsafe-inline'", headers["content-security-policy"])
        self.assertIn("style-src 'unsafe-inline'", headers["content-security-policy"])

    def test_parse_groups_real_text(self):
        result = hub.parse_groups({"stdout": "  鏈€寮烘ā鍨?            group/gptgod              pace           session\n  鍏嶈垂姹?              group/free-cheap          free-cheap      ...\n  鍗冲皢鍒版湡             group/expiring            expiring\n  椤哄簭璺敱             group/order               order"})
        rows = {row["groupId"]: row for row in result}
        self.assertEqual(rows["gptgod"]["routing"], "pace")
        self.assertEqual(rows["free-cheap"]["routing"], "free-cheap")
        self.assertEqual(rows["expiring"]["routing"], "expiring")
        self.assertEqual(rows["order"]["routing"], "order")
        self.assertIn("group show", rows["expiring"]["stays"])

    def test_cockpit_payload_reads_json_data(self):
        old_file = hub.COCKPIT_FILE
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "02-鎬荤粡鐞嗛┚椹惰埍.html"
            payload = json.dumps({"at": "2026-12-26T17:00:00+08:00", "products": [1, 2], "tasks": [1, 2, 3], "holds": [1]}, ensure_ascii=False)
            path.write_text('<script type="application/json" id="data">' + payload + "</script>", encoding="utf-8")
            hub.COCKPIT_FILE = path
            body = hub.cockpit_payload()
            self.assertEqual(body["at"], "2026-12-26T17:00:00+08:00")
            self.assertEqual(body["products"], 2)
            self.assertEqual(body["tasks"], 3)
            self.assertEqual(body["holds"], 1)
        hub.COCKPIT_FILE = old_file

    def test_quota_and_usage_api_sanitize(self):
        email_value = "quota" + "@" + "example.test"
        phone_value = "139" + "1234" + "5678"
        key_value = "token" + "-sample-12345678"
        old_fetch = hub.fetch_json
        try:
            hub.fetch_json = lambda path: {"quotas": [{"provider": "demo", "email": email_value, "phone": phone_value, "provider_key_name": key_value, "percent": 90, "error": email_value}] } if "quotas" in path else {"usage": [{"user": email_value, "caller_key_id": key_value, "text": phone_value}]}
            status, _, body = self.request("GET", "/api/quotas")
            self.assertEqual(status, 200)
            status2, _, body2 = self.request("GET", "/api/usage?period=today")
            self.assertEqual(status2, 200)
            encoded = json.dumps([body, body2], ensure_ascii=False)
            self.assertNotIn(email_value, encoded)
            self.assertNotIn(phone_value, encoded)
            self.assertNotIn(key_value, encoded)
            self.assertNotIn("provider_key_name", encoded)
            self.assertNotIn("caller_key_id", encoded)
        finally:
            hub.fetch_json = old_fetch

    def test_two_phase_action_and_token_binding(self):
        status, _, dry = self.post("/api/action", {"action": "studio_start", "mode": "dryrun", "params": {}})
        self.assertEqual(status, 200)
        self.assertTrue(dry.get("confirmToken"))
        status, _, _ = self.post("/api/action", {"action": "studio_start", "mode": "apply", "params": {}, "confirmToken": "bad"})
        self.assertEqual(status, 403)
        status, _, _ = self.post("/api/action", {"action": "studio_stop", "mode": "apply", "params": {}, "confirmToken": dry["confirmToken"]})
        self.assertEqual(status, 403)
        old_execute = hub.execute_action
        try:
            hub.execute_action = lambda action, params: {"exitCode": 0, "stdout": "mock ok", "stderr": ""}
            status, _, applied = self.post("/api/action", {"action": "studio_start", "mode": "apply", "params": {}, "confirmToken": dry["confirmToken"]})
            self.assertEqual(status, 403)
            status, _, dry2 = self.post("/api/action", {"action": "studio_start", "mode": "dryrun", "params": {}})
            self.assertEqual(status, 200)
            status, _, applied = self.post("/api/action", {"action": "studio_start", "mode": "apply", "params": {}, "confirmToken": dry2["confirmToken"]})
            self.assertEqual(status, 200)
            self.assertTrue(applied["ok"])
            self.assertTrue(hub.AUDIT_FILE.is_file())
        finally:
            hub.execute_action = old_execute

    def test_allowlist_and_parameter_validation(self):
        status, _, _ = self.post("/api/action", {"action": "shell", "mode": "dryrun", "params": {}})
        self.assertEqual(status, 400)
        status, _, _ = self.post("/api/action", {"action": "ashare_dryrun", "mode": "dryrun", "params": {"date": "bad"}})
        self.assertEqual(status, 400)
        status, _, _ = self.post("/api/dispatch/preview", {"dept": "08", "tier": "boss", "effort": "high"})
        self.assertEqual(status, 400)

    def test_presets_protect_claude_and_warn(self):
        for name in ("saver", "balanced"):
            models = hub.PRESETS[name]["models"].lower()
            self.assertNotIn("v7cn", models)
            self.assertNotIn("claude", models)
        for name, spec in hub.PRESETS.items():
            self.assertNotIn("claude-opus", spec["models"].lower())
        status, _, dry = self.post("/api/action", {"action": "magpie_preset", "mode": "dryrun", "params": {"preset": "turbo"}})
        self.assertEqual(status, 200)
        self.assertTrue(dry["impact"])
        self.assertIn("routing=order", dry["commandPreview"])
        self.assertIn("stays=session", dry["commandPreview"])

    def test_projects_payload_reads_config_and_service_availability(self):
        old_file = hub.PROJECTS_FILE
        old_services = hub.services_payload
        try:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "projects.json"
                path.write_text(json.dumps([{"id": "demo", "name": "演示工作台", "purpose": "测试入口", "status": "active", "entry": "/demo", "serviceId": "demo-service"}], ensure_ascii=False), encoding="utf-8")
                hub.PROJECTS_FILE = path
                hub.services_payload = lambda: {"services": [{"id": "demo-service", "online": True}]}
                body = hub.projects_payload()
                self.assertTrue(body["ok"])
                self.assertEqual(body["count"], 1)
                self.assertEqual(body["items"][0]["entry"], "/demo")
                self.assertEqual(body["items"][0]["availability"], "online")
        finally:
            hub.PROJECTS_FILE = old_file
            hub.services_payload = old_services

    def test_github_projects_payload_is_read_only_and_normalized(self):
        old_run_process = hub.run_process
        calls = []
        def fake_run_process(args, timeout=60):
            calls.append(args)
            if args[:3] == ["gh", "repo", "list"]:
                return {"exitCode": 0, "stdout": json.dumps([{
                    "name": "demo", "nameWithOwner": "yezongqiang/demo",
                    "description": "sample", "isPrivate": True, "isArchived": False,
                    "isFork": False, "visibility": "PRIVATE", "defaultBranchRef": {"name": "main"},
                    "pushedAt": "2026-12-28T01:00:00Z", "updatedAt": "2026-12-28T01:00:00Z",
                    "url": "https://github.com/yezongqiang/demo"
                }])}
            if "/branches?" in args[2]:
                return {"exitCode": 0, "stdout": json.dumps([{"name": "main"}, {"name": "feature/demo"}])}
            if "/commits?" in args[2]:
                return {"exitCode": 0, "stdout": json.dumps([{"sha": "abcdef1234567890", "html_url": "https://github.com/yezongqiang/demo/commit/abcdef", "commit": {"message": "Add dashboard\nmore", "author": {"name": "Demo", "date": "2026-12-28T01:00:00Z"}}}])}
            return {"exitCode": 1, "stdout": "", "stderr": "unexpected"}
        try:
            hub.run_process = fake_run_process
            body = hub.github_projects_payload()
            self.assertTrue(body["ok"])
            self.assertEqual(body["count"], 1)
            row = body["items"][0]
            self.assertEqual(row["defaultBranch"], "main")
            self.assertEqual(row["branches"], ["main", "feature/demo"])
            self.assertEqual(row["recentActivity"][0]["message"], "Add dashboard")
            self.assertTrue(all(args[0] == "gh" for args in calls))
            self.assertTrue(all("--method" not in args and "POST" not in args for args in calls))
        finally:
            hub.run_process = old_run_process

    def test_z_random_port_shutdown_smoke(self):
        email_value = "smoke" + "@" + "example.test"
        phone_value = "139" + "1234" + "5678"
        old_fetch = hub.fetch_json
        try:
            hub.fetch_json = lambda path: ({"data": [{"provider": "codex", "user": email_value, "windows": [{"name": "today", "used": 100, "resetsAt": "2026-12-26T18:35:00+08:00"}]}]} if "quotas" in path else {"calls": 1, "agents": [{"name": "01", "calls": 1}], "models": [{"name": "demo", "calls": 1}], "note": phone_value})
            for path in ("/api/services", "/api/quotas", "/api/usage?period=today", "/api/workbenches", "/api/static-cockpit", "/cockpit.html"):
                status, headers, body = self.request("GET", path)
                self.assertEqual(status, 200, path)
                self.assertIn("content-security-policy", headers)
                encoded = json.dumps(body, ensure_ascii=False)
                self.assertNotIn(email_value, encoded)
                self.assertNotIn(phone_value, encoded)
            status, _, quotas = self.request("GET", "/api/quotas")
            self.assertEqual(status, 200)
            self.assertTrue(any(isinstance(item.get("percent"), (int, float)) for item in quotas.get("items", [])))
            self.assertNotIn("[REDACTED]", json.dumps({"at": "2026-12-26T17:00:00+08:00", "ip": "127.0.0.1"}, ensure_ascii=False))
        finally:
            hub.fetch_json = old_fetch
        status, _, result = self.post("/api/shutdown", {})
        self.assertEqual(status, 200)
        self.assertTrue(result["ok"])
        self.thread.join(timeout=2)
        self.assertFalse(self.thread.is_alive())


if __name__ == "__main__":
    unittest.main(verbosity=2)

