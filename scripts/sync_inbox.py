#!/usr/bin/env python3
"""Trigger archive inbox sync via Raw Memory's local HTTP API."""
import argparse
import json
import urllib.request


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--endpoint", default="http://127.0.0.1:8765")
    args = parser.parse_args()
    url = args.endpoint.rstrip("/") + "/api/channels/sync"
    req = urllib.request.Request(
        url,
        data=json.dumps({"collector": "chat", "since_days": 30.0}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=25) as resp:
        print(resp.read().decode("utf-8"))


if __name__ == "__main__":
    main()
