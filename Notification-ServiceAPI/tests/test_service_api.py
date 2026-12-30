import http.client
import json
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'service'))
import service_api as api


class DeliveryTests(unittest.TestCase):
    def test_busy_port_cannot_start_a_second_delivery_thread(self):
        with socket.socket() as occupied, tempfile.TemporaryDirectory() as root:
            occupied.bind(('127.0.0.1', 0))
            occupied.listen()
            with patch.multiple(api, HOST='127.0.0.1', PORT=occupied.getsockname()[1],
                                DB_PATH=Path(root) / 'events.db', TOKEN='x' * 32), \
                    patch.object(threading.Thread, 'start') as start:
                with self.assertRaises(OSError):
                    api.main()
                start.assert_not_called()

    def test_health_reports_a_stalled_or_stopped_worker_and_recovery(self):
        with api.NotificationServer(('127.0.0.1', 0), api.Handler) as server:
            def health():
                client = http.client.HTTPConnection(*server.server_address, timeout=2)
                try:
                    client.request('GET', '/healthz')
                    result = client.getresponse()
                    return result.status, json.loads(result.read())
                finally:
                    client.close()

            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                server.worker = threading.Thread()
                self.assertEqual(health(), (503, {'status': 'worker stopped'}))
                server.worker = thread
                server.last_poll = time.monotonic() - 120
                self.assertEqual(health(), (503, {'status': 'queue stalled'}))
                server.last_poll = time.monotonic()
                self.assertEqual(health(), (200, {'status': 'ok'}))
                server.last_watch = time.monotonic() - 160
                self.assertEqual(health(), (503, {'status': 'Kuma watch stalled'}))
                server.last_watch = time.monotonic()
                self.assertEqual(health(), (200, {'status': 'ok'}))
            finally:
                server.shutdown()
                thread.join()


class KumaWatchTests(unittest.TestCase):
    @patch.object(api.http.client, 'HTTPConnection')
    def test_only_active_scheduled_checks_prove_the_scheduler_is_running(self, client):
        response = client.return_value.getresponse.return_value
        response.status = 200
        response.read.return_value = b'<title>Uptime Kuma</title>'
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'kuma.db'
            self.assertIn('cannot verify', api.kuma_problem(path))
            client.return_value.request.assert_called_once_with('GET', '/dashboard')
            self.assertFalse(path.exists())
            with api.closing(api.sqlite3.connect(path)) as conn:
                conn.executescript("""
                    CREATE TABLE monitor(id,active,type);
                    CREATE TABLE heartbeat(monitor_id,time,status);
                    INSERT INTO monitor VALUES (1,1,'push'),(2,1,'group'),(3,0,'http'),(4,1,'port');
                    INSERT INTO heartbeat VALUES (1,datetime('now'),1),(2,datetime('now'),1),
                        (3,datetime('now'),1),(4,datetime('now','-5 minutes'),1);
                """)
                self.assertIn('no active', api.kuma_problem(path))
                conn.execute("INSERT INTO heartbeat VALUES (4,datetime('now'),0)")
                conn.commit()
                self.assertIsNone(api.kuma_problem(path))
                response.read.return_value = b'other app'
                self.assertIn('Unexpected', api.kuma_problem(path))
                client.return_value.request.side_effect = TimeoutError()
                self.assertIn('unreachable', api.kuma_problem(path))

    def test_outage_debounce_restart_and_queued_retry(self):
        def sample(*problems):
            with patch.object(api, 'kuma_problem', side_effect=problems), \
                    patch.object(api.STOP, 'wait', side_effect=[False] * len(problems) + [True]):
                api.watch_kuma(self, None)

        with tempfile.TemporaryDirectory() as root, \
                patch.multiple(api, BASE=Path(root), DB_PATH=Path(root) / 'test.db'), \
                patch.object(api, 'validate_webhook', return_value='test-only') as route:
            (Path(root) / 'bridge-settings.json').write_text('{"targets":{"kuma":"fixture"}}')
            sample('busy', 'busy', None, None)
            route.assert_not_called()
            sample('offline', 'offline', 'offline', 'offline')
            sample('offline', 'offline', 'offline', None, None)
            route.assert_called_once_with('fixture')
            with api.closing(api.db()) as conn:
                conn.execute("UPDATE events SET status='sent'")
                conn.commit()
                sample(None, 'offline', None)
                route.assert_called_once()
                sample(None, None, None)
                rows = conn.execute('SELECT payload FROM events ORDER BY rowid').fetchall()
                embeds = [json.loads(row[0])['embeds'][0] for row in rows]
                self.assertEqual([e['title'] for e in embeds],
                                 ['Uptime Kuma monitoring | DOWN', 'Uptime Kuma monitoring | UP'])
                self.assertEqual(embeds[0]['description'], 'offline')


if __name__ == '__main__':
    unittest.main()
