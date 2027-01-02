"""Connector settings must be explicit, independent booleans."""
import json
import tempfile
import unittest
from pathlib import Path

import sync_inbox as config


class LocalFeatures(unittest.TestCase):
    def test_operator_flags_are_strictly_opt_in(self):
        manifest = json.loads((Path(__file__).resolve().parents[1] / 'manifest.json').read_text())
        specs = {s['key']: s for s in manifest['settings_schema']}
        for item in ('notification_catchup_enabled', 'sidebar_previews_enabled', 'group_recall_enabled'):
            self.assertIs(config.default_plugin_config()[item], False)
            self.assertIs(specs[item]['default'], False)
            for bad in ('true', 1, {}, [], None):
                self.assertFalse(config.validate_plugin_config({item: bad}))
            self.assertIs(config._normalize_plugin_config({item: True})[item], True)
            self.assertIs(config.fail_closed_plugin_config()[item], False)

    def test_legacy_migration_does_not_opt_in_to_new_readers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            p = root / "inbox/chat/chat_allowlist.json"
            p.parent.mkdir(parents=True)
            legacy = {"watch_dirs": ["/tmp/legacy-synthetic"], "sidebar_previews_enabled": True,
                      "notification_catchup_enabled": True, "group_recall_enabled": True, "local_archive_dirs": ["/tmp/local-synthetic"]}
            p.write_text(json.dumps(legacy))
            for migrate in (False, True, False):
                c = config.load_plugin_config(root, migrate=migrate)
                self.assertFalse(c["sidebar_previews_enabled"])
                self.assertFalse(c["notification_catchup_enabled"])
                self.assertFalse(c["group_recall_enabled"])
                self.assertEqual(c["local_archive_dirs"], [])
                self.assertEqual(c["watch_dirs"], legacy["watch_dirs"])
                self.assertEqual(json.loads(p.read_text()), legacy)

    def test_local_import_stays_out_of_the_ordinary_inbox(self):
        key = 'local_archive_dirs'
        for bad in ('/tmp/example', [9], None):
            self.assertFalse(config.validate_plugin_config({key: bad}))
        cfg = config._normalize_plugin_config({key: ['/tmp/fixture']})
        self.assertEqual(cfg[key], ['/tmp/fixture'])
        self.assertEqual(cfg['watch_dirs'], [])
