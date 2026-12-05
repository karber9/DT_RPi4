"""Obsluga MQTT: dekodowanie, selekcja ramki, stan i diagnostyka. Modul implementacyjny. """

import math
from collections import deque
import threading
import time
import uuid
import paho.mqtt.client as mqtt
import config
from protocol import unpack_frame

# Ostatnie 5 kolejnych zaakceptowanych probek; najstarsza usuwana 
HISTORY_CAPACITY = 5

RX_FIELDS = (
    "rx_index",
    "t_recv_ns",
    "t_recv_mono_ns",
    "topic",
    "payload_bytes",
    "retained",
    "status",
    "error",
    "selection",
    "version",
    "run_id",
    "seq",
    "t_sample_ns",
    "t_send_ns",
    "q1",
    "q2",
    "q3",
)

class Receiver:
    """Jedna instancja obsługuje jedno uruchomienie odbiornika. Logger musi być uruchomiony przed startem odbiornika. Należy zamknąć go dopiero po receiver.close()."""

    def __init__(self, logger, timeout_rx_s=None):
        if timeout_rx_s is None:
            timeout_rx_s = getattr(config, "TIMEOUT_RX_S", 0.20)
        if isinstance(timeout_rx_s, bool):
            raise ValueError("timeout_rx_s musi byc dodatnie i skonczone.")
        timeout_rx_s = float(timeout_rx_s)
        if not math.isfinite(timeout_rx_s) or timeout_rx_s <= 0:
            raise ValueError("timeout_rx_s musi byc dodatnie i skonczone.")
        self._timeout_rx_ns = round(timeout_rx_s * 1_000_000_000)
        if self._timeout_rx_ns < 1:
            raise ValueError("timeout_rx_s musi wynosic co najmniej 1 ns.")
        self._logger = logger
        self._lock = threading.Lock()
        self._startup_done = threading.Event()
        self._used = False
        self._closed = False
        self._loop_started = False
        self._subscription_mid = None
        self._latest = None
        self._history = deque(maxlen=HISTORY_CAPACITY)
        self._active_run_id = None
        self._seen_seq = set()

        self._state = {
            "connected": False,
            "subscribed": False,
            "received": 0,
            "valid": 0,
            "selected": 0,
            "duplicates": 0,
            "out_of_order": 0,
            "ignored_other_run": 0,
            "invalid": 0,
            "ignored_retained": 0,
            "connections": 0,
            "unexpected_disconnects": 0,
            "connection_failures": 0,
            "connection_error": "",
            "last_frame_error": "",
            "unlogged_records": 0,
            "logging_error": "",
        }

        self._client = mqtt.Client(
            callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
            client_id=f"dt-rx-{uuid.uuid4().hex[:16]}",
            protocol=mqtt.MQTTv311,
            clean_session=True,
        )

        # Limit pojedynczej próby zestawienia połączenia TCP
        self._client.connect_timeout = 3.0
        self._client.reconnect_delay_set(
            min_delay=config.MQTT_RECONNECT_MIN_S,
            max_delay=config.MQTT_RECONNECT_MAX_S,
        )

        self._client.on_connect = self._on_connect
        self._client.on_connect_fail = self._on_connect_fail
        self._client.on_subscribe = self._on_subscribe
        self._client.on_disconnect = self._on_disconnect
        self._client.on_message = self._on_message

    def _startup_failure(self, message):
        with self._lock:
            self._state["connection_error"] = message
            self._state["subscribed"] = False

        self._startup_done.set()

    def _on_connect(self, client, userdata, flags, reason_code, properties):
        if reason_code.is_failure:
            self._startup_failure(
                f"Broker odmowil polaczenia: {reason_code}"
            )
            return

        with self._lock:
            self._state["connected"] = True
            self._state["subscribed"] = False
            self._state["connections"] += 1
            self._state["connection_error"] = ""

        # Subskrypcja również po ponownym połączeniu.
        result, mid = client.subscribe(
            config.MQTT_TOPIC,
            qos=config.MQTT_QOS,
        )

        if result != mqtt.MQTT_ERR_SUCCESS:
            self._startup_failure(
                f"Blad wyslania subskrypcji: {result}"
            )
            return

        self._subscription_mid = mid

    def _on_connect_fail(self, client, userdata):
        with self._lock:
            self._state["connection_failures"] += 1
            self._state["connection_error"] = (
                "Nie udalo sie polaczyc z brokerem."
            )

    def _on_subscribe(
        self, client, userdata, mid, reason_codes, properties
    ):
        if mid != self._subscription_mid:
            return

        if len(reason_codes) != 1 or any(
            code.is_failure for code in reason_codes
        ):
            self._startup_failure("Broker odrzucil subskrypcje.")
            return

        with self._lock:
            self._state["subscribed"] = True
            self._state["connection_error"] = ""

        self._startup_done.set()

    def _on_disconnect(
        self, client, userdata, disconnect_flags, reason_code, properties
    ):
        with self._lock:
            self._state["connected"] = False
            self._state["subscribed"] = False

            if not self._closed:
                self._state["unexpected_disconnects"] += 1
                self._state["connection_error"] = (
                    f"Utrata polaczenia: {reason_code}"
                )

    def _on_message(self, client, userdata, message):
        # Początek obsługi wiadomości przez aplikację.
        # Nie jest to czas fizycznego dotarcia do karty sieciowej.
        # Lokalny zegar monotoniczny o wysokiej rozdzielczości.
        # Zachowujemy nazwę kolumny CSV; odstępy liczymy z tego zegara.
        t_recv_mono_ns = time.perf_counter_ns()
        t_recv_ns = time.time_ns()

        with self._lock:
            self._state["received"] += 1
            rx_index = self._state["received"]

        # Pola, których nie można odczytać z błędnej ramki,
        # pozostają puste.
        record = dict.fromkeys(RX_FIELDS, "")
        record.update(
            rx_index=rx_index,
            t_recv_ns=t_recv_ns,
            t_recv_mono_ns=t_recv_mono_ns,
            topic=message.topic,
            payload_bytes=len(message.payload),
            retained=int(message.retain),
        )

        try:
            frame = unpack_frame(message.payload)
        except (TypeError, ValueError) as error:
            record.update(
                selection="invalid",
                status="invalid",
                error=str(error),
            )

            with self._lock:
                self._state["invalid"] += 1
                self._state["last_frame_error"] = str(error)

        else:
            record.update({
                name: frame[name]
                for name in (
                    "version",
                    "run_id",
                    "seq",
                    "t_sample_ns",
                    "t_send_ns",
                )
            })
            record.update(
                q1=frame["angles"][0],
                q2=frame["angles"][1],
                q3=frame["angles"][2],
            )

            if message.retain:

                record["status"] = "ignored_retained"
                record["selection"] = "ignored_retained"

                with self._lock:
                    self._state["ignored_retained"] += 1

            else:
                record["status"] = "valid"
                frame.update(
                    t_recv_ns=t_recv_ns,
                    t_recv_mono_ns=t_recv_mono_ns,
                )

                with self._lock:
                    self._state["valid"] += 1
                    record["selection"] = self._select_frame(frame)


        try:
            accepted = self._logger.log(record)
        except Exception as error:
            with self._lock:
                self._state["logging_error"] = repr(error)
            accepted = False

        if not accepted:
            with self._lock:
                self._state["unlogged_records"] += 1

    def _select_frame(self, frame):
        run_id, seq = frame["run_id"], frame["seq"]
        if self._active_run_id is None:
            self._active_run_id = run_id
        if run_id != self._active_run_id:
            self._state["ignored_other_run"] += 1
            return "other_run"
        if seq in self._seen_seq:
            self._state["duplicates"] += 1
            return "duplicate"
        self._seen_seq.add(seq)
        if self._latest is not None and seq < self._latest["seq"]:
            self._state["out_of_order"] += 1
            return "out_of_order"
        self._latest = frame
        self._history.append(frame)
        self._state["selected"] += 1
        return "selected"

    def start(self, timeout_s=None):

        if timeout_s is None:
            timeout_s = config.MQTT_CONNECT_TIMEOUT_S

        timeout_s = float(timeout_s)

        if not math.isfinite(timeout_s) or timeout_s <= 0:
            raise ValueError(
                "timeout_s musi byc dodatnie i skonczone."
            )

        if self._used or self._closed:
            raise RuntimeError("Utworz nowa instancje Receiver.")

        self._used = True

        try:
            self._client.connect_async(
                config.BROKER_HOST,
                port=config.BROKER_PORT,
                keepalive=config.MQTT_KEEPALIVE_S,
            )

            result = self._client.loop_start()

            if result != mqtt.MQTT_ERR_SUCCESS:
                raise RuntimeError(
                    f"Blad uruchomienia petli MQTT: {result}"
                )

            self._loop_started = True

            if not self._startup_done.wait(timeout_s):
                state = self.status()
                raise TimeoutError(
                    "Brak potwierdzonej subskrypcji "
                    "w wyznaczonym czasie. "
                    + state["connection_error"]
                )

            state = self.status()

            if not (state["connected"] and state["subscribed"]):
                raise ConnectionError(
                    state["connection_error"]
                    or "Odbiornik nie jest gotowy."
                )

        except BaseException:
            self.close()
            raise

    def status(self):
        with self._lock:
            return self._state.copy()

    def latest(self):
        
        with self._lock:
            if self._latest is None:
                return None
            return self._latest.copy()

    def history(self):
        
        with self._lock:
            return [frame.copy() for frame in self._history]

    def snapshot(self):
        
        with self._lock:
            now_ns = time.perf_counter_ns()
            frame = None if self._latest is None else self._latest.copy()
            elapsed_ns = (
                None if frame is None else now_ns - frame["t_recv_mono_ns"]
            )
            return {
                "frame": frame,
                "has_sample": frame is not None,
                "stale": elapsed_ns is None or elapsed_ns > self._timeout_rx_ns,
                "time_since_selected_rx_s": (
                    None if elapsed_ns is None else elapsed_ns / 1_000_000_000
                ),
                "timeout_rx_s": self._timeout_rx_ns / 1_000_000_000,
                "t_read_mono_ns": now_ns,
                "connected": self._state["connected"],
                "subscribed": self._state["subscribed"],
            }

    def close(self):
        """Zamyka połączenie i czeka na zakończenie wątku MQTT."""
        with self._lock:
            if self._closed:
                return
            self._closed = True

        try:
            self._client.disconnect()
        finally:
            if self._loop_started:
                self._client.loop_stop()
                self._loop_started = False

            with self._lock:
                self._state["connected"] = False
                self._state["subscribed"] = False

