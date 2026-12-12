#!/usr/bin/env python3
"""Trigger archive inbox sync via Raw Memory's local HTTP API."""
import argparse
import json
import urllib.parse
import urllib.request


class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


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
    with client.open(req, timeout=25) as resp:
        print(resp.read().decode("utf-8"))


if __name__ == "__main__":
    main()
