#!/usr/bin/env python3
"""Trigger local inbox sync and provide field-level helpers for WeChat export readers.

The sync action only receives a receipt. The Hub's chat collector owns file selection,
archive parsing and ingestion. Decode a file before parsing rows, then clean each
message field separately so CSV delimiters, JSON escaping and paths are untouched.
"""
import argparse
import codecs
import html
import json
import re
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET


def decode_export(data: bytes) -> str:
    """Decode a selected export without mistaking BOM-less GBK for UTF-16."""
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        pass
    if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        return data.decode("utf-16", errors="replace")
    try:
        return data.decode("gb18030")
    except UnicodeDecodeError:
        return data.decode("utf-8", errors="replace")


_HIDDEN = re.compile(
    r"[\x00-\x08\x0b-\x1f\x7f\ufffd\ufeff\u200b\u200e\u200f\u202a-\u202e\u2066-\u2069\ue000-\uf8ff]"
)
_ENTITY = re.compile(r"&(?:amp|lt|gt|quot|apos|nbsp|#[0-9]{1,10}|#[xX][0-9a-fA-F]{1,8});")
# An isolated tag in prose is not an envelope. Attributes and known child
# elements also identify truncated cards, which must not leak as raw markup.
_ENVELOPE = re.compile(r"""
    \A(?:[\w.@-]+:[ \t]*\n\s*)?(?:<\?xml\b[^>]*\?>\s*)?
    (?P<xml>
        (?:<!\s*(?:DOCTYPE|ENTITY)\b.*?)?
        <(?P<root>(?:[\w.-]+:)?(?:sysmsg|revokemsg|pat|appmsg|msg))
        (?:
            \s*/>\Z
          | \s*>.*</(?P=root)\s*>\Z
          | \s+[\w:.-]+\s*=
          | \s*>\s*<(?:[\w.-]+:)?(?:appmsg|sysmsg|revokemsg|pat|title|des|url|img|voicemsg|videomsg|emoji)\b
        )
    )
""", re.I | re.S | re.X)
_MARKUP = re.compile(r"<[/!?a-zA-Z][^>]*>")


def _clean_chars(text: str, title: bool = False) -> str:
    if title:
        text = re.sub(r"\s", " ", text)
    chars = []
    keep_marks = False
    for char in _HIDDEN.sub("", text):
        if unicodedata.category(char) == "Mn":
            if not keep_marks and not ("\ufe00" <= char <= "\ufe0f"):
                continue
        else:
            keep_marks = char.isalpha() and not unicodedata.name(char, "").startswith("CJK ")
        chars.append(char)
    cleaned = "".join(chars)
    return " ".join(cleaned.split()) if title else cleaned.strip()


def sanitize_text(text: str, *, title: bool = False) -> str:
    """Clean a plain field, including numeric entities that hide control characters."""
    # html.unescape alone also consumes prefixes of URL parameters such as "&copy=1".
    return _clean_chars(_ENTITY.sub(lambda m: html.unescape(m[0]), text), title)


def clean_message(text: str) -> str:
    """Return plain message text or whitelisted link fields. Empty means skip the row."""
    raw = _HIDDEN.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    envelope = _ENVELOPE.match(raw)
    if not envelope:
        text = sanitize_text(text)
        envelope = _ENVELOPE.match(text)
        if not envelope:
            return text

    # Strip the optional sender and XML declaration before parsing the full root.
    text = envelope.string[envelope.start("xml"):]
    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)\b", text, re.I):
        return ""
    # WeChat exports contain both bare '&' in URLs and escaped fields. Preserve the
    # text until field cleanup so XML text and CDATA get exactly one decoding pass.
    text = re.sub(r"<!\[CDATA\[.*?\]\]>|&", lambda m: "&amp;" if m[0] == "&" else m[0], text, flags=re.S)
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        return ""
    for node in root.iter():
        node.tag = node.tag.rsplit("}", 1)[-1].lower()
        if node.tag in {"sysmsg", "revokemsg", "pat"}:
            return ""
    if root.tag not in {"msg", "appmsg"}:
        return ""
    card = root.find(".//appmsg")
    if card is None:
        card = root
    fields = []
    for key in ("title", "des", "url"):
        field = card.find(key)
        if field is None:
            continue
        value = sanitize_text("".join(field.itertext()), title=key == "title")
        if value and not _MARKUP.search(value):
            fields.append(value)
    return "\n".join(fields)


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
