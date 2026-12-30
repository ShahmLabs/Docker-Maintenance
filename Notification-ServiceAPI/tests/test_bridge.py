import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch


class KumaBridgeTests(unittest.TestCase):
    def test_monitor_name_cannot_change_heartbeat_status(self):
        root = Path(__file__).resolve().parents[1]
        source = (root / 'service/serviceapi_bridge.py').read_bytes()
        self.assertEqual(source, (root / 'Kuma-IMG2-Persistence/serviceapi_bridge.IMG2.py').read_bytes())
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / 'bridge.py'
            script.write_bytes(source)
            config = Path(tmp) / 'settings.json'
            config.write_text(json.dumps({'settings_file': str(config), 'allowed_networks': [],
                                          'secret': 'test', 'port': 0}))
            with patch.object(sys, 'argv', [str(script), str(config)]):
                normalise = runpy.run_path(str(script))['normalise']
            for name in ('08 | Backups & Maintenance', 'Uptime Kuma', 'Downloads'):
                for status, label in ((0, 'went down'), (1, 'is up'), (2, 'WARNING')):
                    with self.subTest(name=name, status=status):
                        event, _ = normalise('kuma', {'monitor': {'name': name, 'type': 'group'},
                                                      'heartbeat': {'status': status}})
                        title = event['discord_payload']['embeds'][0]['title']
                        self.assertIn(name, title)
                        self.assertIn(label, title)
