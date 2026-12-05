"""Testy bufora historii"""

import struct
import unittest
from types import SimpleNamespace
from receiver import Receiver
from receiver_core import HISTORY_CAPACITY


class MemoryLogger:
    def __init__(self):
        self.records = []

    def log(self, record):
        self.records.append(record.copy())
        return True

def message(run_id, seq, *, retained=False, angles=(0.1, 0.2, -0.3)):
    payload = struct.pack(
        "<BQQQQ3d",
        1, run_id, seq,
        1_700_000_000_000_000_000 + seq,
        1_700_000_000_000_000_100 + seq,
        *angles,
    )
    return SimpleNamespace(
        topic="robot/state/v1", payload=payload, retain=retained
    )

class ReceiverHistoryTests(unittest.TestCase):
    def setUp(self):
        self.logger = MemoryLogger()
        self.rx = Receiver(self.logger)

    def tearDown(self):
        self.rx.close()

    def receive(self, frame):
        self.rx._on_message(None, None, frame)

    def test_empty_history_and_unchanged_snapshot(self):
        self.assertEqual(self.rx.history(), [])
        self.assertFalse(self.rx.snapshot()["has_sample"])
        self.assertTrue(self.rx.snapshot()["stale"])
        self.receive(message(73, 1))
        self.assertEqual([f["seq"] for f in self.rx.history()], [1])
        self.assertEqual(self.rx.snapshot()["frame"]["seq"], 1)
        self.assertEqual(self.rx.latest()["seq"], 1)
        item = self.rx.history()[0]
        self.assertEqual(item["angles"], (0.1, 0.2, -0.3))
        self.assertIsInstance(item["t_recv_mono_ns"], int)
        self.assertIsInstance(item["t_sample_ns"], int)

    def test_only_selected_frames_are_stored(self):
        self.receive(message(73, 1))
        self.receive(message(73, 3))
        self.receive(message(73, 2))      # starsza probka
        self.receive(message(73, 3))      # duplikat
        self.receive(message(74, 4))      # inna proba
        self.receive(message(73, 4, retained=True))
        self.receive(SimpleNamespace(topic="robot/state/v1", payload=b"bad", retain=False))
        self.assertEqual([f["seq"] for f in self.rx.history()], [1, 3])
        self.assertEqual(self.rx.latest()["seq"], 3)
        state = self.rx.status()
        self.assertEqual(state["selected"], 2)
        self.assertEqual(state["out_of_order"], 1)
        self.assertEqual(state["duplicates"], 1)
        self.assertEqual(state["ignored_other_run"], 1)
        self.assertEqual(state["ignored_retained"], 1)
        self.assertEqual(state["invalid"], 1)
        self.assertEqual(len(self.logger.records), 7)

    def test_history_is_bounded_and_ordered(self):
        for seq in range(1, HISTORY_CAPACITY + 4):
            self.receive(message(73, seq))
        expected = list(range(4, HISTORY_CAPACITY + 4))
        self.assertEqual([f["seq"] for f in self.rx.history()], expected)
        self.assertEqual(self.rx.latest()["seq"], expected[-1])
        self.assertEqual(self.rx.status()["selected"], HISTORY_CAPACITY + 3)

    def test_returned_history_is_independent_copy(self):
        self.receive(message(73, 1))
        history = self.rx.history()
        history[0]["seq"] = 999
        history.clear()
        self.assertEqual(self.rx.history()[0]["seq"], 1)
        self.assertEqual(self.rx.latest()["seq"], 1)

if __name__ == "__main__":
    unittest.main()
