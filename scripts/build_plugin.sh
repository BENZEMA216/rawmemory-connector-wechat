#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$ROOT_DIR/swift/WeChatConnectorHelper"
BIN_DIR="$ROOT_DIR/bin"
DIST_DIR="$ROOT_DIR/dist"

mkdir -p "$BIN_DIR" "$DIST_DIR"

echo "[rawmemory-connector-wechat] Building standalone Swift helper..."
(cd "$PKG_DIR" && swift build -c release)
HELPER="$BIN_DIR/wechat-connector-helper"
cp "$PKG_DIR/.build/release/wechat-connector-helper" "$HELPER"
chmod +x "$HELPER" "$ROOT_DIR/scripts/sync_inbox.py"

# Strip debug map paths and build-host Swift library search paths from our copy only.
if codesign -d "$HELPER" >/dev/null 2>&1; then
  codesign --remove-signature "$HELPER"
fi
xcrun strip -S "$HELPER"
RPATHS="$(xcrun otool -l "$HELPER" | sed -n 's/^[[:space:]]*path \(.*\) (offset [0-9][0-9]*)$/\1/p')"
while IFS= read -r entry; do
  case "$entry" in
    ""|/usr/lib/swift|@executable_path|@loader_path|@executable_path/*|@loader_path/*) ;;
    */usr/lib/swift*/macosx|*/Library/Developer/Frameworks) xcrun install_name_tool -delete_rpath "$entry" "$HELPER" ;;
    *) echo "Unexpected runtime search path in helper" >&2; exit 1 ;;
  esac
done <<< "$RPATHS"

# A developer identity is an explicit local-only choice. Never pick one from Keychain.
SIGN_ID="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="${HELPER_BUNDLE_ID:-app.rawmemory.wechat-connector-helper}"
if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "Invalid HELPER_BUNDLE_ID: $BUNDLE_ID" >&2
  exit 1
fi
if [ "$SIGN_ID" = "-" ]; then
  codesign --force --sign "-" --identifier "$BUNDLE_ID" "$HELPER"
else
  codesign --force --sign "$SIGN_ID" --options runtime --timestamp --identifier "$BUNDLE_ID" "$HELPER"
fi
codesign --verify --strict "$HELPER"
CODESIGN_INFO="$(codesign -dv "$HELPER" 2>&1)"
SIGNED_ID="$(printf '%s\n' "$CODESIGN_INFO" | sed -n 's/^Identifier=//p')"
if [ "$SIGNED_ID" != "$BUNDLE_ID" ]; then
  echo "Unexpected helper codesign identifier: expected '$BUNDLE_ID', got '${SIGNED_ID:-<missing>}'" >&2
  exit 1
fi
if [ "$SIGN_ID" != "-" ] && ! printf '%s\n' "$CODESIGN_INFO" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\(([^)]*,)?runtime(,[^)]*)?\)'; then
  echo "Expected hardened runtime flag in helper signature for non-adhoc identity" >&2
  exit 1
fi

python3 - "$ROOT_DIR" "$DIST_DIR" <<'PY'
import hashlib, json, sys, zipfile
from pathlib import Path

root = Path(sys.argv[1])
dist = Path(sys.argv[2])
manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
pkg_name = f"{manifest['id']}-v{manifest['version']}.rmplugin"
pkg_path = dist / pkg_name
helper = (root / "bin/wechat-connector-helper").read_bytes()
if any(marker in helper for marker in (b"/Users/", b"/private/tmp/", b"/Volumes/", bytes(root))):
    raise SystemExit("Helper still contains a build machine path")

# Include only runtime files. A worktree can also contain private calibration fixtures.
runtime_files = [
    "manifest.json", "README.md", "bin/wechat-connector-helper", "scripts/sync_inbox.py",
    "maintenance/notification_source.py", "maintenance/notification_plan.py",
    "maintenance/restore_notifications.py", "maintenance/notification_catchup.py",
    "maintenance/local_archive.py", "maintenance/sidebar_previews.py",
    "maintenance/group_sources.py", "maintenance/group_veto.py", "maintenance/group_recall.py", "maintenance/sender_evidence.py",
]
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
