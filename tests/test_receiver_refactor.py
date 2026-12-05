"""Testy regresyjne po podziale receiver.py po refaktoryzacji"""

import struct
import unittest
from types import SimpleNamespace
from receiver import Receiver, RX_FIELDS
from receiver_core import Receiver as CoreReceiver, RX_FIELDS as CORE_FIELDS

class MemoryLogger:
    def __init__(self):
        self.records = []

    def log(self, record):
        self.records.append(dict(record))
        return True


def message(run_id, seq, retained=False):
    payload = struct.pack(
        '<BQQQQ3d', 1, run_id, seq, 1_700_000_000_000_000_000 + seq,
        1_700_000_000_000_000_100 + seq, 0.1, 0.2, -0.3,
    )
    return SimpleNamespace(topic='robot/state/v1', payload=payload,
                           retain=retained)

class ReceiverRefactorTests(unittest.TestCase):
    def setUp(self):
        self.logger = MemoryLogger()
        self.rx = Receiver(self.logger)

    def tearDown(self):
        self.rx.close()

    def test_public_imports_and_empty_state(self):
        self.assertIs(Receiver, CoreReceiver)
        self.assertEqual(RX_FIELDS, CORE_FIELDS)
        snap = self.rx.snapshot()
        self.assertFalse(snap['has_sample'])
        self.assertTrue(snap['stale'])
        self.assertIsNone(self.rx.latest())

    def test_selection_and_csv_rows_are_unchanged(self):
        for frame in [message(73, 1), message(73, 3), message(73, 2),
                      message(73, 2), message(74, 1), message(73, 4, True)]:
            self.rx._on_message(None, None, frame)
        self.rx._on_message(None, None,
                            SimpleNamespace(topic='robot/state/v1',
                                            payload=b'invalid', retain=False))
        state = self.rx.status()
        self.assertEqual(state['received'], 7)
        self.assertEqual(state['selected'], 2)
        self.assertEqual(state['out_of_order'], 1)
        self.assertEqual(state['duplicates'], 1)
        self.assertEqual(state['ignored_other_run'], 1)
        self.assertEqual(state['ignored_retained'], 1)
        self.assertEqual(state['invalid'], 1)
        self.assertEqual(self.rx.latest()['seq'], 3)
        self.assertEqual(len(self.logger.records), 7)
        self.assertEqual(self.logger.records[0]['selection'], 'selected')
        self.assertEqual(self.logger.records[2]['selection'], 'out_of_order')
        self.assertEqual(self.logger.records[3]['selection'], 'duplicate')
        self.assertEqual(self.logger.records[-1]['selection'], 'invalid')

    def test_latest_returns_copy_and_stale_is_measured_on_read(self):
        self.rx._on_message(None, None, message(73, 1))
        self.rx.latest()['seq'] = 100
        self.assertEqual(self.rx.latest()['seq'], 1)
        with self.rx._lock:
            self.rx._latest['t_recv_mono_ns'] -= 1_000_000_000
        self.assertTrue(self.rx.snapshot()['stale'])

if __name__ == '__main__':
    unittest.main()
