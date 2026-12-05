"""Monitor zasobów Raspberry Pi"""

import csv
import math
import threading
import time
from pathlib import Path
import psutil

RESOURCE_FIELDS = (
    "run_id",
    "t_wall_ns",
    "t_mono_ns",
    "cpu_percent",
    "ram_percent",
    "cpu_temp_c",
)

def read_cpu_temperature():
    """Odczytuje temperaturę CPU"""

    path = Path("/sys/class/thermal/thermal_zone0/temp")

    if not path.exists():
        return ""

    return int(path.read_text().strip()) / 1000.0


class ResourceMonitor:
    """Monitoruje zasoby"""

    def __init__(self, path, run_id, interval_s=1.0):
        if not math.isfinite(interval_s) or interval_s <= 0:
            raise ValueError("Interwal musi byc dodatni.")

        self.path = Path(path)
        self.run_id = str(run_id)
        self.interval_s = interval_s

        self._stop_event = threading.Event()
        self._thread = None
        self._error = None
        self.samples = 0

    def start(self):
        """Tworzy CSV i uruchamia monitor."""

        if self._thread is not None:
            raise RuntimeError("Monitor zostal juz uruchomiony.")

        file = self.path.open(
            "x", newline="", encoding="utf-8"
        )

        try:
            writer = csv.writer(file)
            writer.writerow(RESOURCE_FIELDS)
            file.flush()

            self._thread = threading.Thread(
                target=self._run,
                args=(file, writer),
                name="resource-monitor",
                daemon=False,
            )
            self._thread.start()

        except BaseException:
            file.close()
            raise

    def _run(self, file, writer):
        """Wykonuje pomiary w zadanych odstepach."""

        try:
            with file:
                # Inicjalizacja pomiaru obciazenia CPU.
                psutil.cpu_percent(interval=None)

                next_sample = time.monotonic() + self.interval_s

                while True:
                    remaining = max(
                        0.0, next_sample - time.monotonic()
                    )

                    if self._stop_event.wait(remaining):
                        break

                    t_mono_ns = time.monotonic_ns()
                    t_wall_ns = time.time_ns()

                    cpu = psutil.cpu_percent(interval=None)
                    ram = psutil.virtual_memory().percent
                    temp = read_cpu_temperature()

                    writer.writerow((
                        self.run_id,
                        t_wall_ns,
                        t_mono_ns,
                        cpu,
                        ram,
                        temp,
                    ))

                    file.flush()
                    self.samples += 1

                    next_sample += self.interval_s

                    # Nie nadrabiamy zaleglych pomiarow.
                    if time.monotonic() > next_sample:
                        next_sample = (
                            time.monotonic() + self.interval_s
                        )

        except Exception as error:
            self._error = error

    def stop(self):
        """Zatrzymuje monitor i zamyka plik CSV."""

        if self._thread is None:
            raise RuntimeError("Monitor nie zostal uruchomiony.")

        self._stop_event.set()
        self._thread.join()

        if self._error is not None:
            raise RuntimeError(
                "Monitorowanie zasobow zakonczylo sie bledem."
            ) from self._error

        return self.samples
