#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$ROOT_DIR/swift/WeChatConnectorHelper"
BIN_DIR="$ROOT_DIR/bin"
DIST_DIR="$ROOT_DIR/dist"

mkdir -p "$BIN_DIR" "$DIST_DIR"

echo "[rawmemory-connector-wechat] Building standalone Swift helper..."
(cd "$PKG_DIR" && swift build -c release)
cp "$PKG_DIR/.build/release/wechat-connector-helper" "$BIN_DIR/wechat-connector-helper"
chmod +x "$BIN_DIR/wechat-connector-helper" "$ROOT_DIR/scripts/sync_inbox.py"

# Sign locally if an Apple Development identity is present so macOS TCC permissions persist across rebuilds
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
fi
if [ -n "$SIGN_ID" ]; then
  echo "[rawmemory-connector-wechat] Codesigning helper binary with local identity..."
  codesign --force --sign "$SIGN_ID" "$BIN_DIR/wechat-connector-helper"
else
  codesign --force --sign - "$BIN_DIR/wechat-connector-helper" || true
fi

python3 - "$ROOT_DIR" "$DIST_DIR" <<'PY'
import hashlib, json, sys, zipfile
from pathlib import Path

root = Path(sys.argv[1])
dist = Path(sys.argv[2])
manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
pkg_name = f"{manifest['id']}-v{manifest['version']}.rmplugin"
pkg_path = dist / pkg_name

# Include only runtime files. A worktree can also contain private calibration fixtures.
runtime_files = ["manifest.json", "README.md", "bin/wechat-connector-helper", "scripts/sync_inbox.py"]
with zipfile.ZipFile(pkg_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for rel in runtime_files:
        item = root / rel
        if item.is_symlink() or not item.is_file() or item.resolve() != item:
            raise SystemExit(f"Not a regular package member: {rel}")
        zi = zipfile.ZipInfo(rel)
        zi.create_system = 3
        zi.external_attr = (0o100755 if rel.startswith(("bin/", "scripts/")) else 0o100644) << 16
        zi.compress_type = zipfile.ZIP_DEFLATED
        zf.writestr(zi, item.read_bytes())

raw = pkg_path.read_bytes()
sha = hashlib.sha256(raw).hexdigest()
entry = {
    "id": manifest["id"],
    "name": manifest["name"],
    "version": manifest["version"],
    "author": manifest["author"],
    "description": manifest["description"],
    "disclaimer": manifest["disclaimer"],
    "source_namespace": manifest["source_namespace"],
    "icon": manifest["icon"],
    "default_privacy": manifest["default_privacy"],
    "schema_version": manifest["schema_version"],
    "consumption_mode": manifest["consumption_mode"],
    "ui_views": manifest["ui_views"],
    "platforms": manifest["platforms"],
    "repository": manifest["repository"],
    "download_url": f"{manifest['repository'].rstrip('/')}/releases/download/v{manifest['version']}/{pkg_name}",
    "sha256": sha,
}
(dist / "registry-entry.json").write_text(json.dumps(entry, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"[rawmemory-connector-wechat] Packed {pkg_path} ({len(raw)} bytes, sha256={sha[:16]}...)")
PY
