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
            finally:
                server.shutdown()
                thread.join()


if __name__ == '__main__':
    unittest.main()
