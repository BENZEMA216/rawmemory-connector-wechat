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
import sys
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


_PLAIN_RECALL = re.compile(
    r'^(?:(?P<zh_actor>[^"\n]{1,40})\s*撤回了一条消息|"[^"\n]{1,40}"\s*撤回了一条消息|'
    r'“[^”\n]{1,40}”\s*撤回了一条消息|(?P<en_actor>[A-Za-z0-9._ -]{1,40})\s+recalled a message)(?:\s*(?:重新编辑|Re-edit))?$',
    re.I,
)


def _plain_recall_actor(raw: str) -> str:
    """Return recall actor for a single-line plain-text recall notice, or empty string."""
    cleaned = sanitize_text(raw)
    if not cleaned or len(cleaned.splitlines()) != 1:
        return ""
    if not _PLAIN_RECALL.match(cleaned):
        return ""
    actor_raw = re.sub(r"\s*(?:重新编辑|Re-edit)$", "", cleaned, flags=re.I)
    actor_raw = re.sub(r"(?:撤回了一条消息|recalled a message)$", "", actor_raw, flags=re.I).strip(" \"'“”「」")
    return "self" if actor_raw.lower() in {"你", "you"} else (actor_raw or "unknown")


def clean_message(text: str) -> str:
    """Return plain message text or whitelisted link fields. Empty means skip the row."""
    raw = _HIDDEN.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    if _plain_recall_actor(raw):
        return ""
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


def _message_reference(node):
    """Accept only one unambiguous direct message ID, never an actor or nested ID."""
    references = set()
    for field in node:
        if not field.tag.endswith("id"):
            continue
        value = (field.text or "").strip()
        if (field.tag not in {"messageid", "message_id", "msgid", "newmsgid", "svrid"}
                or len(field) or not re.fullmatch(r"[A-Za-z0-9_-]{1,120}", value) or value == "0"):
            return ""
        references.add(value)
    return references.pop() if len(references) == 1 else ""


def _unsigned(value):
    return int(value) if re.fullmatch(r"[0-9]{1,18}", value or "") else None


def parse_message_metadata(text: str) -> dict:
    """Extract structured reply/quote, recall, and attachment metadata from WeChat XML or plain exports.

    Returns privacy-safe metadata only (never raw binary blobs or local filesystem paths).
    """
    meta = {"recalled": False, "is_reply": False, "attachments": []}
    raw = _HIDDEN.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    if not raw:
        return meta

    actor = _plain_recall_actor(raw)
    if actor:
        meta.update(recalled=True, recall_actor=actor)
        return meta

    envelope = _ENVELOPE.match(raw)
    if not envelope:
        unescaped = sanitize_text(text)
        envelope = _ENVELOPE.match(unescaped)
    if not envelope:
        return meta

    xml_text = envelope.string[envelope.start("xml"):]
    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)\b", xml_text, re.I):
        return meta
    xml_text = re.sub(r"<!\[CDATA\[.*?\]\]>|&", lambda m: "&amp;" if m[0] == "&" else m[0], xml_text, flags=re.S)
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return meta

    for node in root.iter():
        node.tag = node.tag.rsplit("}", 1)[-1].lower()

    revoke = root if root.tag == "revokemsg" else root.find(".//revokemsg")
    if revoke is not None:
        meta["recalled"] = True
        direct = root is revoke or (root.tag == "sysmsg" and revoke in list(root))
        new_id = _message_reference(revoke) if direct and list(root.iter("revokemsg")) == [revoke] else ""
        replace_txt = sanitize_text("".join((revoke.find("replacemsg").itertext() if revoke.find("replacemsg") is not None else [])), title=True)
        if new_id:
            meta["recalled_source_id"] = new_id
        if replace_txt:
            meta["recall_notice"] = replace_txt
        return meta

    card = root.find(".//appmsg")
    if card is None and root.tag == "appmsg":
        card = root
    if card is not None:
        msg_type = sanitize_text("".join(card.find("type").itertext()), title=True) if card.find("type") is not None else ""
        refer = card.find("refermsg")
        if refer is not None and list(root.iter("refermsg")) == [refer]:
            ref_sender = sanitize_text("".join(refer.find("displayname").itertext()), title=True) if refer.find("displayname") is not None else ""
            ref_content = sanitize_text("".join(refer.find("content").itertext())) if refer.find("content") is not None else ""
            ref_svrid = _message_reference(refer)
            if ref_sender or ref_content or ref_svrid:
                meta["is_reply"] = True
                if ref_svrid:
                    meta["reply_to_id"] = ref_svrid
                if ref_sender:
                    meta["reply_to_sender"] = ref_sender
                has_id = any(field.tag.endswith("id") for field in refer.iter())
                if not has_id and ref_content and not _MARKUP.search(ref_content):
                    meta["reply_to_preview"] = ref_content[:200]
        appattach = card.find("appattach")
        raw_ext = sanitize_text("".join(appattach.find("fileext").itertext()), title=True).lower() if (appattach is not None and appattach.find("fileext") is not None) else ""
        size_val = None
        if appattach is not None and appattach.find("totallen") is not None:
            raw_len = sanitize_text("".join(appattach.find("totallen").itertext()), title=True)
            size_val = _unsigned(raw_len)
        is_file_card = msg_type == "6" or (
            msg_type not in {"5", "57"}
            and appattach is not None
            and (bool(raw_ext) or (size_val is not None and size_val > 0))
        )
        if is_file_card:
            raw_title = sanitize_text("".join(card.find("title").itertext()), title=True) if card.find("title") is not None else ""
            base_name = raw_title.replace("\\", "/").rsplit("/", 1)[-1].strip()
            ext = raw_ext
            if not ext and "." in base_name:
                ext = base_name.rsplit(".", 1)[-1].lower()
            if not re.fullmatch(r"[a-z0-9_-]{1,16}", ext):
                ext = ""
            if base_name:
                att = {"name": base_name[:120], "ext": ext[:16], "media_type": "file"}
                if size_val is not None and size_val > 0:
                    att["byte_size"] = size_val
                meta["attachments"].append(att)

    for tag, mtype in (("img", "image"), ("voicemsg", "audio"), ("videomsg", "video")):
        node = root.find(f".//{tag}")
        if node is not None:
            att = {"name": f"[{mtype}]", "ext": "", "media_type": mtype}
            raw_len = node.attrib.get("length") or node.attrib.get("hdlength") or ""
            length = _unsigned(raw_len)
            voice_ms = _unsigned(node.attrib.get("voicelength"))
            seconds = _unsigned(node.attrib.get("playlength"))
            if length is not None:
                att["byte_size"] = length
            if voice_ms is not None:
                att["duration_ms"] = voice_ms
            elif seconds is not None and seconds < 10**15:
                att["duration_ms"] = seconds * 1000
            meta["attachments"].append(att)
    return meta


def normalize_export_message(text: str) -> dict:
    """Normalize a single exported WeChat message into cleaned text + structured metadata.

    Combines `clean_message()` and `parse_message_metadata()` so local export readers and
    `--normalize-export` CLI invocations consume one unified, privacy-safe field contract.
    """
    cleaned = clean_message(text)
    meta = parse_message_metadata(text)
    return {
        "text": cleaned,
        **meta,
    }


class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def summary(payload):
    """Translate a collector report to a minimal, privacy-safe action receipt."""
    report = payload.get("report") if isinstance(payload, dict) else None
    if not isinstance(report, dict) or report.get("collector") != "chat":
        return {"status": "error", "notes": ["invalid_receipt"]}
    required = ("created", "updated", "existing", "events_emitted")
    if report.get("status") == "ok" and not all(key in report for key in required):
        return {"status": "error", "notes": ["missing_counts"]}
    fields = (*required, "spooled", "skipped_errors", "deleted_skipped")
    if any(type(report.get(k, 0)) is not int or report.get(k, 0) < 0 for k in fields):
        return {"status": "error", "notes": ["invalid_counts"]}
    counts = {k: report.get(k, 0) for k in ("created", "updated", "existing")}
    result = {"status": "ok", "ingest": counts}
    if report.get("status") == "error":
        result.update(status="error", notes=["本地解析失败，请检查收件箱和归档格式。"])
    elif report.get("status") == "unconfigured":
        result.update(status="degraded", notes=["请先在本机创建收件箱并放入已选定的导出文件。"])
    elif (report.get("status") != "ok" or report.get("spooled")
          or report["events_emitted"] != sum(counts.values()) + report.get("deleted_skipped", 0)
          or report.get("skipped_errors") or report.get("errors")):
        result.update(status="degraded", notes=["本次未能完整导入，请检查收件箱并重试。"])
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--endpoint", default="http://127.0.0.1:8765")
    parser.add_argument(
        "--normalize-export",
        action="store_true",
        help="Read one raw export message from stdin and emit cleaned text + reply/recall/attachment metadata JSON.",
    )
    args = parser.parse_args()
    if args.normalize_export:
        size_limit = 1024 * 1024
        raw_bytes = sys.stdin.buffer.read(size_limit + 1)
        if len(raw_bytes) > size_limit:
            parser.error("A single export message may contain at most 1 MiB")
        normalized = normalize_export_message(decode_export(raw_bytes))
        print(json.dumps(normalized, ensure_ascii=False))
        return
    try:
        parsed = urllib.parse.urlsplit(args.endpoint)
        allowed = (
            parsed.scheme in ("http", "https") and parsed.hostname in ("127.0.0.1", "localhost", "::1")
            and parsed.path in ("", "/") and not parsed.query and not parsed.fragment
            and parsed.username is None and parsed.password is None and parsed.port != 0
            and not re.search(r"[\s\x00-\x1f\x7f?#]", args.endpoint)
        )
    except ValueError:
        allowed = False
    if not allowed:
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
