"""Nadajnik DT: harmonogram, trajektoria, MQTT i buforowany log CSV."""

import json
import math
import platform
import secrets
import threading
import time
from resource_monitor import ResourceMonitor
from datetime import datetime, timezone
from importlib.metadata import version
from pathlib import Path

import paho.mqtt.client as mqtt

import config
from csv_logger import CsvLogger
from protocol import pack_frame
from trajectory import create_noise_generator, generate_sample


LOG_FIELDS = (
    "run_id",
    "seq",
    "slot",
    "phase",
    "elapsed_s",
    "scheduled_mono_ns",
    "cycle_start_mono_ns",
    "sample_mono_ns",
    "t_sample_ns",
    "t_send_ns",
    "publish_start_mono_ns",
    "publish_end_mono_ns",
    "publish_rc",
    "publish_status",
    "skipped_slots",
    "q1_ref",
    "q2_ref",
    "q3_ref",
    "q1_send",
    "q2_send",
    "q3_send",
)


def save_json(path, data):
    """Zapisuje nowy plik JSON bez nadpisywania istniejącego."""
    with path.open("x", encoding="utf-8") as file:
        json.dump(
            data,
            file,
            indent=2,
            ensure_ascii=False,
            allow_nan=False,
        )


def prepare_experiment():
    """Sprawdza ustawienia i przygotowuje katalog próby."""

    positive_settings = {
        "T_PUB_S": config.T_PUB_S,
        "MEASUREMENT_S": config.MEASUREMENT_S,
        "MQTT_CONNECT_TIMEOUT_S": config.MQTT_CONNECT_TIMEOUT_S,
        "LOG_FLUSH_INTERVAL_S": config.LOG_FLUSH_INTERVAL_S,
    }

    for name, value in positive_settings.items():
        if not math.isfinite(value) or value <= 0:
            raise ValueError(f"{name} musi być dodatnie i skończone.")

    if not math.isfinite(config.WARMUP_S) or config.WARMUP_S < 0:
        raise ValueError("WARMUP_S musi być nieujemne i skończone.")

    if round(config.T_PUB_S * 1_000_000_000) < 1:
        raise ValueError("Okres publikacji jest zbyt mały.")

    if config.NUM_JOINTS != 3:
        raise ValueError("Obecna ramka obsługuje dokładnie 3 przeguby.")

    # Pierwszy wariant badań używa QoS 0 i wiadomości bez retain.
    if config.MQTT_QOS != 0 or config.MQTT_RETAIN is not False:
        raise ValueError("Ta wersja wymaga MQTT_QOS=0 i MQTT_RETAIN=False.")

    reconnect_min = config.MQTT_RECONNECT_MIN_S
    reconnect_max = config.MQTT_RECONNECT_MAX_S

    if (
        not math.isfinite(reconnect_min)
        or not math.isfinite(reconnect_max)
        or not 0 < reconnect_min <= reconnect_max
    ):
        raise ValueError("Niepoprawne ustawienia ponawiania połączenia.")

    for value in (config.LOG_QUEUE_CAPACITY, config.LOG_BATCH_SIZE):
        if type(value) is not int or value <= 0:
            raise ValueError("Rozmiary kolejki i partii muszą być dodatnie.")

    if config.LOG_BATCH_SIZE > config.LOG_QUEUE_CAPACITY:
        raise ValueError("Partia nie może być większa od kolejki.")

    run_id = secrets.randbits(64) or 1

    project_dir = Path(__file__).resolve().parent
    run_dir = project_dir / config.RESULTS_DIR / str(run_id)
    run_dir.mkdir(parents=True, exist_ok=False)

    settings = {
        name: getattr(config, name)
        for name in dir(config)
        if name.isupper()
    }

    save_json(
        run_dir / "config.json",
        {
            "run_id": str(run_id),
            "created_at_utc": datetime.now(timezone.utc).isoformat(),
            "status": "prepared",
            "python_version": platform.python_version(),
            "paho_mqtt_version": version("paho-mqtt"),
            "system": platform.platform(),
            "config": settings,
        },
    )

    return run_id, run_dir


def create_mqtt_client(run_id):
    """Tworzy klienta i flagi stanu połączenia."""

    connected = threading.Event()
    connection_result = threading.Event()
    state = {"reason": None}

    def on_connect(client, userdata, flags, reason_code, properties):
        state["reason"] = str(reason_code)

        if reason_code.is_failure:
            connected.clear()
        else:
            connected.set()

        connection_result.set()

    def on_disconnect(
        client, userdata, disconnect_flags, reason_code, properties
    ):
        connected.clear()

    client = mqtt.Client(
        callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
        client_id=f"dt-pub-{run_id:016x}",
        protocol=mqtt.MQTTv311,
        clean_session=True,
    )

    client.on_connect = on_connect
    client.on_disconnect = on_disconnect

    client.reconnect_delay_set(
        min_delay=config.MQTT_RECONNECT_MIN_S,
        max_delay=config.MQTT_RECONNECT_MAX_S,
    )

    return client, connected, connection_result, state


def run_publisher(client, connected, logger, run_id, stats):
    """Generuje bieżące próbki według harmonogramu monotonicznego."""

    rng = create_noise_generator()

    period_ns = round(config.T_PUB_S * 1_000_000_000)
    warmup_ns = round(config.WARMUP_S * 1_000_000_000)
    duration_ns = round(
        (config.WARMUP_S + config.MEASUREMENT_S) * 1_000_000_000
    )

    start_ns = time.monotonic_ns()
    end_ns = start_ns + duration_ns

    stats["start_mono_ns"] = start_ns
    stats["planned_end_mono_ns"] = end_ns

    slot = 0
    seq = 0

    while True:
        scheduled_ns = start_ns + slot * period_ns

        if scheduled_ns >= end_ns:
            break

        # Czekamy do terminu
        while True:
            now_ns = time.monotonic_ns()
            remaining_ns = scheduled_ns - now_ns

            if remaining_ns <= 0:
                break

            time.sleep(remaining_ns / 1_000_000_000)

        cycle_start_ns = time.monotonic_ns()

        if cycle_start_ns >= end_ns:
            # Terminy niewykonane przed końcem próby
            remaining_slots = (
                end_ns - 1 - scheduled_ns
            ) // period_ns + 1
            stats["skipped_slots"] += remaining_slots
            break

        # Realizujemy tylko najnowszy termin
        latest_slot = (cycle_start_ns - start_ns) // period_ns
        skipped = max(0, latest_slot - slot)

        slot = latest_slot
        scheduled_ns = start_ns + slot * period_ns
        stats["skipped_slots"] += skipped

        sample_mono_ns = time.monotonic_ns()
        t_sample_ns = time.time_ns()

        elapsed_s = (sample_mono_ns - start_ns) / 1_000_000_000
        q_ref, q_send = generate_sample(elapsed_s, rng)

        phase = (
            "warmup"
            if sample_mono_ns - start_ns < warmup_ns
            else "measurement"
        )

        # Puste pola oznaczają brak próby publikacji przy rozłączeniu
        t_send_ns = ""
        publish_start_ns = ""
        publish_end_ns = ""
        publish_rc = ""
        publish_status = "disconnected"

        if connected.is_set():
            # Znacznik obejmuje również narzut końcowego pakowania
            t_send_ns = time.time_ns()

            payload = pack_frame(
                run_id=run_id,
                seq=seq,
                t_sample_ns=t_sample_ns,
                t_send_ns=t_send_ns,
                angles=q_send,
            )

            publish_start_ns = time.monotonic_ns()

            info = client.publish(
                config.MQTT_TOPIC,
                payload,
                qos=config.MQTT_QOS,
                retain=config.MQTT_RETAIN,
            )

            publish_end_ns = time.monotonic_ns()
            publish_rc = int(info.rc)

            if info.rc == mqtt.MQTT_ERR_SUCCESS:
                publish_status = "accepted"
                stats["publish_accepted"] += 1
            else:
                publish_status = "error"
                stats["publish_errors"] += 1

        else:
            stats["disconnected_samples"] += 1

        record = {
            "run_id": run_id,
            "seq": seq,
            "slot": slot,
            "phase": phase,
            "elapsed_s": elapsed_s,
            "scheduled_mono_ns": scheduled_ns,
            "cycle_start_mono_ns": cycle_start_ns,
            "sample_mono_ns": sample_mono_ns,
            "t_sample_ns": t_sample_ns,
            "t_send_ns": t_send_ns,
            "publish_start_mono_ns": publish_start_ns,
            "publish_end_mono_ns": publish_end_ns,
            "publish_rc": publish_rc,
            "publish_status": publish_status,
            "skipped_slots": skipped,
            "q1_ref": q_ref[0],
            "q2_ref": q_ref[1],
            "q3_ref": q_ref[2],
            "q1_send": q_send[0],
            "q2_send": q_send[1],
            "q3_send": q_send[2],
        }

        stats["generated_samples"] += 1

        # Odrzucenia z powodu pełnej kolejki
        logger.log(record)

        seq += 1
        slot += 1

    stats["loop_end_mono_ns"] = time.monotonic_ns()


def main():
    run_id, run_dir = prepare_experiment()

    print("Identyfikator proby:", run_id)
    print("Katalog wynikow:", run_dir)

    client, connected, connection_result, state = create_mqtt_client(run_id)

    logger = CsvLogger(
        fieldnames=LOG_FIELDS,
        queue_capacity=config.LOG_QUEUE_CAPACITY,
    )

    logger_started = False
    monitor = ResourceMonitor(
        path=run_dir / "resources.csv",
        run_id=run_id,
        interval_s=1.0,
    )
    monitor_started = False
    stats = {
        "run_id": str(run_id),
        "status": "starting",
        "generated_samples": 0,
        "publish_accepted": 0,
        "publish_errors": 0,
        "disconnected_samples": 0,
        "skipped_slots": 0,
        "error": None,
    }

    try:
        logger.start(
            path=run_dir / "sender.csv",
            batch_size=config.LOG_BATCH_SIZE,
            flush_interval_s=config.LOG_FLUSH_INTERVAL_S,
        )
        logger_started = True

        client.connect_async(
            config.BROKER_HOST,
            config.BROKER_PORT,
            config.MQTT_KEEPALIVE_S,
        )

        if client.loop_start() != mqtt.MQTT_ERR_SUCCESS:
            raise RuntimeError("Nie udało się uruchomić obsługi MQTT.")

        if not connection_result.wait(config.MQTT_CONNECT_TIMEOUT_S):
            raise TimeoutError("Brak odpowiedzi brokera.")

        if not connected.is_set():
            raise RuntimeError(
                f"Połączenie MQTT nie jest gotowe: {state['reason']}"
            )

        print("Polaczono. Rozpoczynam nadawanie.")
        print("Czas:", config.WARMUP_S + config.MEASUREMENT_S, "s")
        monitor.start()
        monitor_started = True

        stats["status"] = "running"
        run_publisher(client, connected, logger, run_id, stats)
        stats["status"] = "completed"
    except KeyboardInterrupt:
        stats["status"] = "interrupted"
        print("Przerwano przez uzytkownika.")

    except Exception as error:
        stats["status"] = "error"
        stats["error"] = repr(error)
        print("BLAD:", error)

    finally:
        if monitor_started:
            try:
                stats["resource_monitor"] = {
                    "samples": monitor.stop(),
                    "complete": True,
                }
            except Exception as error:
                stats["resource_monitor"] = {
                    "samples": monitor.samples,
                    "complete": False,
                    "error": repr(error),
                }
                stats["status"] = "error"
        # Zamknięcia obu zasobow
        try:
            try:
                client.disconnect()
            finally:
                client.loop_stop()
        except Exception as error:
            stats["mqtt_close_error"] = repr(error)
            stats["status"] = "error"

        if logger_started:
            try:
                stats["logger"] = logger.close()
            except Exception as error:
                stats["logger"] = {
                    "enqueued": logger.enqueued_records,
                    "written": logger.written_records,
                    "dropped": logger.dropped_records,
                    "complete": False,
                    "error": repr(error),
                }
                stats["status"] = "error"

        save_json(run_dir / "summary.json", stats)

    print("Status:", stats["status"])
    print("Wygenerowane probki:", stats["generated_samples"])
    print("Publikacje przyjete przez biblioteke:", stats["publish_accepted"])
    print("Bledy publikacji:", stats["publish_errors"])
    print("Probki bez polaczenia:", stats["disconnected_samples"])
    print("Pominiete terminy:", stats["skipped_slots"])
    print("Logowanie:", stats.get("logger"))

    if stats["status"] == "error":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
