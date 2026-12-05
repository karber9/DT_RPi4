"""Testy aktualności"""
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import receiver_core as receiver

class FreshnessTests(unittest.TestCase):
    def setUp(self):
        self.now = 1_000_000_000
        self.clock = patch.object(receiver.time, 'perf_counter_ns', side_effect=lambda: self.now)
        self.clock.start()
        self.addCleanup(self.clock.stop)
        self.rows = []
        self.logger = SimpleNamespace(log=lambda row: self.rows.append(row.copy()) or True)
        with patch.object(receiver.mqtt, 'Client'):
            self.rx = receiver.Receiver(self.logger, timeout_rx_s=0.20)

    def send(self, seq, run_id=10, retained=False, invalid=False):
        frame = dict(version=1, run_id=run_id, seq=seq, t_sample_ns=100,
                     t_send_ns=110, angles=(0.1, 0.2, 0.3))
        msg = SimpleNamespace(payload=bytes(57), topic='robot/state/v1', retain=retained)
        with patch.object(receiver, 'unpack_frame', return_value=frame,
                          side_effect=ValueError('invalid') if invalid else None):
            self.rx._on_message(None, None, msg)

    def test_no_sample(self):
        s = self.rx.snapshot()
        self.assertFalse(s['has_sample'])
        self.assertTrue(s['stale'])
        self.assertIsNone(s['frame'])
        self.assertIsNone(s['time_since_selected_rx_s'])

    def test_threshold_and_hold(self):
        self.send(5)
        saved = self.rx.latest()
        self.assertFalse(self.rx.snapshot()['stale'])
        self.now += 200_000_000
        self.assertFalse(self.rx.snapshot()['stale']) 
        self.now += 1
        s = self.rx.snapshot()
        self.assertTrue(s['stale'])
        self.assertEqual(s['frame'], saved)
        self.assertAlmostEqual(s['time_since_selected_rx_s'], 0.200000001)

    def test_ignored_messages_do_not_refresh(self):
        self.send(5)
        self.now += 300_000_000
        for seq, run_id, retained, invalid in (
            (5, 10, False, False), (4, 10, False, False),
            (6, 99, False, False), (6, 10, True, False),
            (6, 10, False, True),
        ):
            self.send(seq, run_id, retained, invalid)
            self.assertTrue(self.rx.snapshot()['stale'])
            self.assertEqual(self.rx.latest()['seq'], 5)
        self.assertEqual(len(self.rows), 6)

    def test_new_sample_restores_freshness(self):
        self.send(5)
        self.now += 300_000_000
        self.assertTrue(self.rx.snapshot()['stale'])
        self.send(6)
        s = self.rx.snapshot()
        self.assertFalse(s['stale'])
        self.assertEqual(s['time_since_selected_rx_s'], 0)
        self.assertEqual(s['frame']['seq'], 6)

    def test_copy_and_connection_are_independent(self):
        self.send(1)
        s = self.rx.snapshot()
        self.assertFalse(s['connected'])
        self.assertFalse(s['stale'])
        s['frame']['seq'] = 999
        self.assertEqual(self.rx.latest()['seq'], 1)
        self.rx._state['connected'] = True
        self.now += 300_000_000
        self.assertTrue(self.rx.snapshot()['stale'])
        self.assertTrue(self.rx.snapshot()['connected'])

    def test_timeout_validation_and_config(self):
        for value in (0, -1, float('nan'), float('inf'), True, 1e-12):
            with self.assertRaises(ValueError):
                receiver.Receiver(self.logger, timeout_rx_s=value)
        with patch.object(receiver.config, 'TIMEOUT_RX_S', 0.5, create=True):
            with patch.object(receiver.mqtt, 'Client'):
                rx = receiver.Receiver(self.logger)
        self.assertEqual(rx.snapshot()['timeout_rx_s'], 0.5)


if __name__ == '__main__':
    unittest.main(verbosity=2)
