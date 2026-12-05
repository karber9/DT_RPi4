"""buforowanie i logi"""

import queue
import csv
import math
import threading
import time

class CsvLogger:

    def __init__(self, fieldnames, queue_capacity):
        if type(queue_capacity) is not int or queue_capacity <= 0:
            raise ValueError("Pojemność kolejki musi być dodatnią liczbą całkowitą.")

        self.fieldnames = tuple(fieldnames)

        if not self.fieldnames:
            raise ValueError("Należy podać nazwy kolumn.")

        if not all(isinstance(name, str) and name for name in self.fieldnames):
            raise ValueError("Nazwy kolumn muszą być niepustymi napisami.")

        if len(set(self.fieldnames)) != len(self.fieldnames):
            raise ValueError("Nazwy kolumn nie mogą się powtarzać.")

        self._queue = queue.Queue(maxsize=queue_capacity)

        self.enqueued_records = 0
        self.dropped_records = 0
        self.written_records = 0

        self._thread = None
        self._stop = threading.Event()
        self._error = None
        self._closed = False

    def log(self, record):
        """
        Dodaje rekord bez oczekiwania na wolne miejsce.

        Zwraca True, jeśli rekord przyjęto.
        Zwraca False, jeśli kolejka była pełna.
        """
        if self._closed:
            raise RuntimeError("Logger został zamknięty.")

        if self._error is not None:
            raise RuntimeError("Wątek zapisu CSV zgłosił błąd.") from self._error
        if set(record.keys()) != set(self.fieldnames):
            raise ValueError("Pola rekordu nie odpowiadają kolumnom logu.")

        row = tuple(record[name] for name in self.fieldnames)

        try:
            self._queue.put_nowait(row)
        except queue.Full:
            self.dropped_records += 1
            return False

        self.enqueued_records += 1
        return True

    def start(self, path, batch_size, flush_interval_s):
        """Otwiera nowy plik i uruchamia wątek zapisu."""
        if self._thread is not None or self._closed:
            raise RuntimeError("Nie można ponownie uruchomić loggera.")

        if type(batch_size) is not int or batch_size <= 0:
            raise ValueError("Wielkość partii musi być dodatnią liczbą całkowitą.")

        if not math.isfinite(flush_interval_s) or flush_interval_s <= 0:
            raise ValueError("Interwał zapisu musi być dodatni i skończony.")

        self._batch_size = batch_size
        self._flush_interval_s = flush_interval_s

        file = open(path, "x", newline="", encoding="utf-8")

        try:
            writer = csv.writer(file)
            writer.writerow(self.fieldnames)
            file.flush()

            thread = threading.Thread(
                target=self._write_loop,
                args=(file, writer),
                name="csv-writer",
                daemon=False,
            )
            thread.start()
            self._thread = thread
        except BaseException:
            file.close()
            raise

    def _write_loop(self, file, writer):
        """Zapisuje pełne partie i okresowo również niepełne."""
        batch = []
        deadline = time.monotonic() + self._flush_interval_s

        try:
            with file:
                while True:
                    if self._stop.is_set() and self._queue.empty():
                        break

                    remaining = max(0.0, deadline - time.monotonic())

                    try:
                        row = self._queue.get(timeout=min(remaining, 0.1))
                        batch.append(row)
                    except queue.Empty:
                        pass

                    if (
                        len(batch) >= self._batch_size
                        or time.monotonic() >= deadline
                    ):
                        if batch:
                            writer.writerows(batch)
                            file.flush()
                            self.written_records += len(batch)
                            batch.clear()

                        deadline = time.monotonic() + self._flush_interval_s

                if batch:
                    writer.writerows(batch)
                    file.flush()
                    self.written_records += len(batch)

        except Exception as error:
            self._error = error

    def close(self):
        """Kończy zapis. Wywołuj po zakończeniu dodawania rekordów."""
        if self._thread is None:
            raise RuntimeError("Logger nie został uruchomiony.")

        self._closed = True
        self._stop.set()
        self._thread.join()

        if self._error is not None:
            raise RuntimeError(
                "Zapis CSV nie powiódł się; log może być niekompletny."
            ) from self._error

        return {
            "enqueued": self.enqueued_records,
            "written": self.written_records,
            "dropped": self.dropped_records,
            "complete": (
                self.dropped_records == 0
                and self.written_records == self.enqueued_records
            ),
        }
