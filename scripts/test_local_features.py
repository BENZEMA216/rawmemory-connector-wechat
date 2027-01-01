"""Connector settings must be explicit, independent booleans."""
import json
import unittest
from pathlib import Path

import sync_inbox as config


class LocalFeatures(unittest.TestCase):
    def test_operator_flags_are_strictly_opt_in(self):
        manifest = json.loads((Path(__file__).resolve().parents[1] / 'manifest.json').read_text())
        specs = {s['key']: s for s in manifest['settings_schema']}
        for item in ('notification_catchup_enabled', 'sidebar_previews_enabled'):
            self.assertIs(config.default_plugin_config()[item], False)
            self.assertIs(specs[item]['default'], False)
            for bad in ('true', 1, {}, [], None):
                self.assertFalse(config.validate_plugin_config({item: bad}))
            self.assertIs(config._normalize_plugin_config({item: True})[item], True)
            self.assertIs(config.fail_closed_plugin_config()[item], False)

    def test_local_import_stays_out_of_the_ordinary_inbox(self):
        key = 'local_archive_dirs'
        for bad in ('/tmp/example', [9], None):
            self.assertFalse(config.validate_plugin_config({key: bad}))
        cfg = config._normalize_plugin_config({key: ['/tmp/fixture']})
        self.assertEqual(cfg[key], ['/tmp/fixture'])
        self.assertEqual(cfg['watch_dirs'], [])
