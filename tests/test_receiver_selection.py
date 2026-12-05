"""Test selekcji bez brokera"""
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import receiver_core as receiver

class SelectionTests(unittest.TestCase):
    def setUp(self):
        self.rows = []
        logger = SimpleNamespace(log=lambda row: self.rows.append(row.copy()) or True)
        with patch.object(receiver.mqtt, 'Client'):
            self.rx = receiver.Receiver(logger)

    def send(self, seq, run_id=10, retained=False, invalid=False):
        frame = dict(version=1, run_id=run_id, seq=seq, t_sample_ns=100,
                     t_send_ns=110, angles=(0.1, 0.2, 0.3))
        message = SimpleNamespace(payload=bytes(57), topic='robot/state/v1',
                                  retain=retained)
        with patch.object(receiver, 'unpack_frame', return_value=frame,
                          side_effect=ValueError('test invalid') if invalid else None):
            self.rx._on_message(None, None, message)
        return self.rows[-1]['selection']

    def test_increasing_and_hold(self):
        self.assertIsNone(self.rx.latest())
        self.assertEqual(self.send(5), 'selected')  # Start w środku próby.
        self.assertEqual(self.send(8), 'selected')  # Luka nie blokuje odbioru.
        a = self.rx.latest()
        self.assertEqual(a['seq'], 8)
        a['seq'] = 999
        self.assertEqual(self.rx.latest()['seq'], 8)
        self.assertEqual(self.rx.status()['selected'], 2)

    def test_duplicate_and_reordering(self):
        for seq in (0, 2):
            self.send(seq)
        latest = self.rx.latest()
        self.assertEqual(self.send(2), 'duplicate')
        self.assertEqual(self.send(0), 'duplicate')
        self.assertEqual(self.send(1), 'out_of_order')
        self.assertEqual(self.send(1), 'duplicate')
        self.assertEqual(self.rx.latest(), latest)  # Czas nie jest odświeżany.
        self.assertEqual(self.rx.status()['duplicates'], 3)
        self.assertEqual(self.rx.status()['out_of_order'], 1)
        self.assertEqual(len(self.rows), 6)
        self.assertTrue(all(row['status'] == 'valid' for row in self.rows))

    def test_other_run_and_restart(self):
        self.send(239, run_id=20)
        self.assertEqual(self.send(0, run_id=30), 'other_run')
        self.assertEqual(self.rx.latest()['run_id'], 20)
        self.assertEqual(self.rx.status()['ignored_other_run'], 1)
        self.setUp()  # Nowa instancja = nowa historia próby.
        self.assertEqual(self.send(0, run_id=30), 'selected')
        self.assertEqual(self.rx.latest()['run_id'], 30)

    def test_invalid_and_retained_do_not_select_run(self):
        self.assertEqual(self.send(0, run_id=99, retained=True), 'ignored_retained')
        self.assertEqual(self.send(0, run_id=99, invalid=True), 'invalid')
        self.assertIsNone(self.rx.latest())
        self.assertEqual(self.send(0, run_id=10), 'selected')
        latest = self.rx.latest()
        self.send(10, retained=True)
        self.send(10, invalid=True)
        self.assertEqual(self.rx.latest(), latest)
        self.assertEqual(len(self.rows), 5)
        self.assertTrue(all(set(row) == set(receiver.RX_FIELDS) for row in self.rows))

    def test_regular_240_frames(self):
        for seq in range(240):
            self.assertEqual(self.send(seq), 'selected')
        state = self.rx.status()
        self.assertEqual((state['received'], state['valid'], state['selected']),
                         (240, 240, 240))
        self.assertEqual(self.rx.latest()['seq'], 239)
        self.assertEqual(len(self.rows), 240)

if __name__ == '__main__':
    unittest.main(verbosity=2)
