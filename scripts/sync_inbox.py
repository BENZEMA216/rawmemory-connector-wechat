#!/usr/bin/env python3
"""Trigger archive inbox sync via Raw Memory's local HTTP API."""
import argparse
import json
import urllib.error
import urllib.parse
import urllib.request


class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def summary(payload):
    """Translate a collector report to a minimal, privacy-safe action receipt."""
    report = payload.get("report") if isinstance(payload, dict) else None
    if not isinstance(report, dict) or report.get("collector") != "chat":
        return {"status": "error", "notes": ["invalid_receipt"]}
    fields = ("created", "updated", "existing", "spooled", "skipped_errors")
    if any(type(report.get(k, 0)) is not int or report.get(k, 0) < 0 for k in fields):
        return {"status": "error", "notes": ["invalid_counts"]}
    counts = {k: report.get(k, 0) for k in ("created", "updated", "existing")}
    result = {"status": "ok", "ingest": counts}
    if report.get("status") == "error":
        result.update(status="error", notes=["本地解析失败，请检查收件箱和归档格式。"])
    elif report.get("status") == "unconfigured":
        result.update(status="degraded", notes=["请先在本机创建收件箱并放入已选定的导出文件。"])
    elif (report.get("status") != "ok" or report.get("spooled")
          or report.get("skipped_errors") or report.get("errors")):
        result.update(status="degraded", notes=["本次未能完整导入，请检查收件箱并重试。"])
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--endpoint", default="http://127.0.0.1:8765")
    args = parser.parse_args()
    parsed = urllib.parse.urlsplit(args.endpoint)
    if not (
        parsed.scheme in ("http", "https") and parsed.hostname in ("127.0.0.1", "localhost", "::1")
        and parsed.path in ("", "/") and not parsed.query and not parsed.fragment
        and parsed.username is None and parsed.password is None and parsed.port != 0
    ):
        parser.error("A loopback Workbench endpoint is required")
    url = args.endpoint.rstrip("/") + "/api/channels/sync"
    req = urllib.request.Request(
        url,
        data=json.dumps({"collector": "chat", "since_days": 30.0}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), LocalOnly())
    try:
        with client.open(req, timeout=25) as resp:
            result = summary(json.loads(resp.read(1024 * 1024)))
    except urllib.error.HTTPError as exc:
        exc.close()
        result = {"status": "error", "notes": [f"Workbench HTTP {exc.code}"]}
    except (OSError, ValueError):
        result = {"status": "error", "notes": ["无法取得本地收件箱回执。"]}
    # Do not print per-file errors, local paths or raw collector messages.
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
