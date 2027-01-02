"""Tests for scripts/build_plugin.sh codesign identifier & packaging guards."""
from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_SCRIPT = REPO_ROOT / "scripts" / "build_plugin.sh"
DEFAULT_BUNDLE_ID = "app.rawmemory.wechat-connector-helper"
MAINTENANCE = {
    "notification_source.py", "notification_plan.py", "restore_notifications.py",
    "notification_catchup.py", "sidebar_previews.py", "local_archive.py",
    "group_sources.py", "group_veto.py", "group_recall.py", "sender_evidence.py",
}


def _write_python_stub(path: Path, content: str) -> None:
    # A shebang splits Python interpreter paths at whitespace. Quote the exact
    # interpreter in a shell launcher and forward all arguments unchanged.
    path.with_suffix(".py").write_text(content, encoding="utf-8")
    launcher = f'#!/bin/sh\nexec {shlex.quote(sys.executable)} "$0.py" "$@"\n'
    path.write_text(launcher, encoding="utf-8")
    path.chmod(0o755)


def _create_temp_repo_copy(root: Path) -> Path:
    repo = root / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "swift" / "WeChatConnectorHelper").mkdir(parents=True)
    shutil.copyfile(BUILD_SCRIPT, repo / "scripts" / "build_plugin.sh")
    (repo / "scripts" / "build_plugin.sh").chmod(0o755)
    shutil.copyfile(REPO_ROOT / "scripts" / "sync_inbox.py", repo / "scripts" / "sync_inbox.py")
    (repo / "maintenance").mkdir()
    for filename in MAINTENANCE:
        shutil.copyfile(REPO_ROOT / "maintenance" / filename, repo / "maintenance" / filename)
    (repo / "maintenance" / "test_synthetic.py").write_text("# fixture")
    (repo / "maintenance" / "debug.json").write_text("{}")
    shutil.copyfile(REPO_ROOT / "manifest.json", repo / "manifest.json")
    shutil.copyfile(REPO_ROOT / "README.md", repo / "README.md")
    return repo


def _install_stub_toolchain(
    stub_dir: Path,
    log_path: Path,
    *,
    helper_payload: bytes = b"synthetic-mach-o-helper",
    override_dv_identifier: str | None = None,
    force_omit_runtime_flag: bool = False,
) -> None:
    stub_dir.mkdir(parents=True, exist_ok=True)
    state_path = stub_dir / "codesign_state.json"

    _write_python_stub(
        stub_dir / "swift",
        f"""import sys
from pathlib import Path

out = Path.cwd() / ".build" / "release" / "wechat-connector-helper"
out.parent.mkdir(parents=True, exist_ok=True)
out.write_bytes({helper_payload!r})
out.chmod(0o755)
""",
    )

    _write_python_stub(
        stub_dir / "xcrun",
        """import sys

args = sys.argv[1:]
if args[:2] == ["strip", "-S"]:
    sys.exit(0)
if args[:2] == ["otool", "-l"]:
    sys.exit(0)
if args[:2] == ["install_name_tool", "-delete_rpath"]:
    sys.exit(0)
sys.stderr.write(f"unexpected xcrun invocation: {args}\\n")
sys.exit(1)
""",
    )

    _write_python_stub(
        stub_dir / "codesign",
        f"""import json
import sys
from pathlib import Path

args = sys.argv[1:]
log_path = Path({str(log_path)!r})
state_path = Path({str(state_path)!r})
override_id = {override_dv_identifier!r}
omit_runtime = {force_omit_runtime_flag!r}

with log_path.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\\n")

if args[:1] == ["-d"]:
    sys.exit(1)
if args[:1] == ["--remove-signature"]:
    sys.exit(0)
if args[:2] == ["--verify", "--strict"]:
    sys.exit(0)
if args[:1] == ["-dv"]:
    state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.exists() else {{}}
    ident = override_id if override_id is not None else state.get("identifier", "wechat-connector-helper-55554944deadbeef")
    sign_id = state.get("sign_id", "-")
    has_runtime = state.get("runtime", False) and not omit_runtime
    if sign_id == "-":
        flags = "0x2(adhoc)"
    elif has_runtime:
        flags = "0x10000(runtime)"
    else:
        flags = "0x0(none)"
    sys.stderr.write(f"Executable={{args[-1]}}\\n")
    sys.stderr.write(f"Identifier={{ident}}\\n")
    sys.stderr.write(f"Format=Mach-O thin (arm64)\\n")
    sys.stderr.write(f"CodeDirectory v=20500 size=512 flags={{flags}} hashes=10+2 location=embedded\\n")
    sys.exit(0)
if "--sign" in args:
    sign_idx = args.index("--sign")
    sign_id = args[sign_idx + 1]
    ident = None
    if "--identifier" in args:
        ident = args[args.index("--identifier") + 1]
    runtime = "--options" in args and "runtime" in args
    state_path.write_text(
        json.dumps({{"sign_id": sign_id, "identifier": ident, "runtime": runtime}}),
        encoding="utf-8",
    )
    sys.exit(0)
sys.stderr.write(f"unexpected codesign invocation: {{args}}\\n")
sys.exit(1)
""",
    )


def _read_codesign_log(log_path: Path) -> list[list[str]]:
    if not log_path.exists():
        return []
    return [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines() if line.strip()]


class BuildPluginTests(unittest.TestCase):
    def _run_stubbed_build(
        self,
        *,
        env_overrides: dict[str, str | None] | None = None,
        helper_payload: bytes = b"synthetic-mach-o-helper",
        override_dv_identifier: str | None = None,
        force_omit_runtime_flag: bool = False,
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]], Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        repo = _create_temp_repo_copy(base)
        stub_dir = base / "stubs"
        log_path = base / "codesign.jsonl"
        _install_stub_toolchain(
            stub_dir,
            log_path,
            helper_payload=helper_payload,
            override_dv_identifier=override_dv_identifier,
            force_omit_runtime_flag=force_omit_runtime_flag,
        )
        env = os.environ.copy()
        env["PATH"] = f"{stub_dir}:{env.get('PATH', '')}"
        env.pop("CODESIGN_IDENTITY", None)
        env.pop("HELPER_BUNDLE_ID", None)
        for key, value in (env_overrides or {}).items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value
        proc = subprocess.run(
            ["bash", str(repo / "scripts" / "build_plugin.sh")],
            cwd=repo,
            check=False,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        return proc, _read_codesign_log(log_path), repo

    def test_stub_forwards_arguments_when_interpreter_path_has_spaces(self) -> None:
        with tempfile.TemporaryDirectory(prefix="test runner ") as tmp:
            interpreter = Path(tmp) / "Python's executable"
            interpreter.symlink_to(sys.executable)
            stub = Path(tmp) / "tool"
            with patch.object(sys, "executable", str(interpreter)):
                _write_python_stub(stub, "import json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            args = ["one argument", "two", "$literal"]
            proc = subprocess.run([str(stub), *args], text=True, capture_output=True, check=True, timeout=10)
            self.assertEqual(json.loads(proc.stdout), args)

    def test_build_script_passes_bash_syntax_check(self) -> None:
        proc = subprocess.run(["bash", "-n", str(BUILD_SCRIPT)], check=False, capture_output=True, text=True, timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_adhoc_signing_uses_stable_identifier_without_hardened_runtime(self) -> None:
        for identity in (None, "", "-"):
            with self.subTest(CODESIGN_IDENTITY=identity):
                proc, calls, repo = self._run_stubbed_build(env_overrides={"CODESIGN_IDENTITY": identity})
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                helper = str(repo / "bin" / "wechat-connector-helper")
                sign_calls = [c for c in calls if "--sign" in c]
                self.assertEqual(
                    sign_calls,
                    [["--force", "--sign", "-", "--identifier", DEFAULT_BUNDLE_ID, helper]],
                )
                self.assertIn(["--verify", "--strict", helper], calls)
                self.assertIn(["-dv", helper], calls)
                manifest = json.loads((repo / "manifest.json").read_text(encoding="utf-8"))
                pkg = repo / "dist" / f"{manifest['id']}-v{manifest['version']}.rmplugin"
                self.assertTrue(pkg.is_file())
                with zipfile.ZipFile(pkg) as package:
                    expected = {
                        "manifest.json", "README.md", "bin/wechat-connector-helper", "scripts/sync_inbox.py",
                        *(f"maintenance/{f}" for f in MAINTENANCE),
                    }
                    self.assertCountEqual(package.namelist(), expected)
                    for f in MAINTENANCE:
                        self.assertEqual(package.read(f"maintenance/{f}"), (repo / "maintenance" / f).read_bytes())

    def test_developer_id_signing_enables_hardened_runtime_timestamp_and_stable_identifier(self) -> None:
        dev_id = "Developer ID Application: Example Team (DTL32DFZPZ)"
        proc, calls, repo = self._run_stubbed_build(env_overrides={"CODESIGN_IDENTITY": dev_id})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        helper = str(repo / "bin" / "wechat-connector-helper")
        sign_calls = [c for c in calls if "--sign" in c]
        self.assertEqual(
            sign_calls,
            [
                [
                    "--force",
                    "--sign",
                    dev_id,
                    "--options",
                    "runtime",
                    "--timestamp",
                    "--identifier",
                    DEFAULT_BUNDLE_ID,
                    helper,
                ]
            ],
        )
        self.assertIn(["--verify", "--strict", helper], calls)
        self.assertIn(["-dv", helper], calls)

    def test_developer_id_signing_fails_closed_if_hardened_runtime_flag_missing(self) -> None:
        proc, _calls, repo = self._run_stubbed_build(
            env_overrides={"CODESIGN_IDENTITY": "Developer ID Application: Example Team (DTL32DFZPZ)"},
            force_omit_runtime_flag=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("hardened runtime", proc.stderr.lower())
        self.assertEqual(list((repo / "dist").glob("*.rmplugin")), [])

    def test_helper_bundle_id_env_override_and_validation(self) -> None:
        custom_id = "app.rawmemory.wechat-connector-helper.dev"
        proc, calls, repo = self._run_stubbed_build(env_overrides={"HELPER_BUNDLE_ID": custom_id})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        helper = str(repo / "bin" / "wechat-connector-helper")
        self.assertIn(["--force", "--sign", "-", "--identifier", custom_id, helper], calls)

        for bad_id in ("--flag-injection", "bad/path", "has space", ".leading-dot"):
            with self.subTest(HELPER_BUNDLE_ID=bad_id):
                bad_proc, bad_calls, bad_repo = self._run_stubbed_build(env_overrides={"HELPER_BUNDLE_ID": bad_id})
                self.assertNotEqual(bad_proc.returncode, 0)
                self.assertIn("Invalid HELPER_BUNDLE_ID", bad_proc.stderr)
                self.assertEqual([c for c in bad_calls if "--sign" in c], [])
                self.assertEqual(list((bad_repo / "dist").glob("*.rmplugin")), [])

    def test_fails_closed_on_unstable_cdhash_identifier(self) -> None:
        unstable = "wechat-connector-helper-55554944e5d33d685bdd3d78a43ac700ea83faa1"
        proc, _calls, repo = self._run_stubbed_build(override_dv_identifier=unstable)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(DEFAULT_BUNDLE_ID, proc.stderr)
        self.assertIn(unstable, proc.stderr)
        self.assertEqual(list((repo / "dist").glob("*.rmplugin")), [])

    def test_zero_host_path_guard_remains_enforced(self) -> None:
        proc, _calls, repo = self._run_stubbed_build(helper_payload=b"macho-/Users/alice/secret-build")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("build machine path", proc.stderr)
        self.assertEqual(list((repo / "dist").glob("*.rmplugin")), [])

    @unittest.skipUnless(sys.platform == "darwin", "Real Apple codesign verification requires macOS")
    def test_macos_real_codesign_produces_stable_identifier(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            repo = _create_temp_repo_copy(base)
            stub_dir = base / "stubs"
            stub_dir.mkdir()
            # Stub only `swift` so real `xcrun` and `/usr/bin/codesign` execute end-to-end.
            _write_python_stub(
                stub_dir / "swift",
                """import os
import shutil
from pathlib import Path

out = Path.cwd() / ".build" / "release" / "wechat-connector-helper"
out.parent.mkdir(parents=True, exist_ok=True)
shutil.copyfile("/usr/bin/true", out)
os.chmod(out, 0o755)
""",
            )
            env = os.environ.copy()
            env["PATH"] = f"{stub_dir}:{env.get('PATH', '')}"
            env["CODESIGN_IDENTITY"] = "-"
            env.pop("HELPER_BUNDLE_ID", None)

            proc = subprocess.run(
                ["bash", str(repo / "scripts" / "build_plugin.sh")],
                cwd=repo,
                check=False,
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

            manifest = json.loads((repo / "manifest.json").read_text(encoding="utf-8"))
            pkg = repo / "dist" / f"{manifest['id']}-v{manifest['version']}.rmplugin"
            self.assertTrue(pkg.is_file())

            extracted = base / "extracted-helper"
            with zipfile.ZipFile(pkg) as zf:
                extracted.write_bytes(zf.read("bin/wechat-connector-helper"))
            extracted.chmod(0o755)

            subprocess.run(["codesign", "--verify", "--strict", str(extracted)], check=True, capture_output=True)
            dv = subprocess.run(["codesign", "-dv", str(extracted)], check=True, capture_output=True, text=True)
            output = dv.stdout + dv.stderr
            self.assertIn(f"Identifier={DEFAULT_BUNDLE_ID}", output)
            self.assertNotIn("wechat-connector-helper-55554944", output)

        built_helper = REPO_ROOT / "bin" / "wechat-connector-helper"
        if built_helper.is_file():
            subprocess.run(["codesign", "--verify", "--strict", str(built_helper)], check=True, capture_output=True)
            dv = subprocess.run(["codesign", "-dv", str(built_helper)], check=True, capture_output=True, text=True)
            output = dv.stdout + dv.stderr
            self.assertIn(f"Identifier={DEFAULT_BUNDLE_ID}", output)
            self.assertNotIn("wechat-connector-helper-55554944", output)


if __name__ == "__main__":
    unittest.main()
