"""Test odbiornika MQTT i zapis podsumowania sesji."""

import json
import time
import uuid
from pathlib import Path

import config
from csv_logger import CsvLogger
from receiver_core import Receiver, RX_FIELDS


def main():
    # Odbiornik startuje przed nadajnikiem i nie zna jeszcze run_id.
    # session_id identyfikuje uruchomienie odbiornika.
    # Właściwe run_id eksperymentu zapisujemy w wierszach CSV.
    session_id = uuid.uuid4().hex
    project_dir = Path(__file__).resolve().parent

    output_dir = (
        project_dir
        / config.RESULTS_DIR
        / "receiver_sessions"
        / session_id
    )
    output_dir.mkdir(parents=True, exist_ok=False)

    logger = CsvLogger(
        fieldnames=RX_FIELDS,
        queue_capacity=config.LOG_QUEUE_CAPACITY,
    )
    logger.start(
        output_dir / "receiver.csv",
        batch_size=config.LOG_BATCH_SIZE,
        flush_interval_s=config.LOG_FLUSH_INTERVAL_S,
    )

    receiver = None
    errors = []
    test_status = "starting"

    print("Katalog wynikow:", output_dir)

    try:
        receiver = Receiver(logger)
        print("Prog stale [s]:", receiver.snapshot()["timeout_rx_s"])

        print("Laczenie i oczekiwanie na subskrypcje...")
        receiver.start()

        test_status = "running"
        print("OK: broker potwierdzil subskrypcje.")
        print("Teraz uruchom publisher.py na RPi.")
        print("Test trwa 60 s. Ctrl+C konczy go wczesniej.")

        deadline = time.perf_counter() + 60.0

        while time.perf_counter() < deadline:
            state = receiver.status()
            snapshot = receiver.snapshot()

            if state["logging_error"]:
                raise RuntimeError(state["logging_error"])

            print(
                f"Odebrane: {state['received']}, "
                f"poprawne: {state['valid']}, "
                f"bledne: {state['invalid']}, "
                f"niezalogowane: {state['unlogged_records']}, "
                f"subskrypcja: {state['subscribed']}, "
                f"probka: {snapshot['has_sample']}, "
                f"stale: {snapshot['stale']}"
            )
            time.sleep(1.0)

        test_status = "completed"

    except KeyboardInterrupt:
        test_status = "interrupted"
        print("Przerwano test.")

    except Exception as error:
        test_status = "error"
        errors.append(repr(error))
        print("BLAD:", error)

    finally:
        # Najpierw zatrzymujemy producenta rekordów.
        if receiver is not None:
            try:
                receiver.close()
            except Exception as error:
                errors.append(
                    f"Blad zamykania MQTT: {error!r}"
                )

        # Następnie opróżniamy kolejkę i zamykamy plik CSV.
        try:
            log_summary = logger.close()
        except Exception as error:
            errors.append(
                f"Blad zamykania logu: {error!r}"
            )
            log_summary = {
                "enqueued": logger.enqueued_records,
                "written": logger.written_records,
                "dropped": logger.dropped_records,
                "complete": False,
            }

    state = receiver.status() if receiver is not None else {}

    if state.get("logging_error"):
        message = state["logging_error"]
        if message not in errors:
            errors.append(message)

    # Dotyczy wiadomości obsłużonych przez odbiornik.
    # Nie dowodzi kompletności transmisji względem nadajnika.
    complete = (
        not errors
        and log_summary["complete"]
        and state.get("unlogged_records", 0) == 0
        and log_summary["written"] == state.get("received", 0)
    )

    if errors or not complete:
        test_status = "error"

    summary = {
        "receiver_session_id": session_id,
        "selection_policy": "first_valid_run_id_then_strictly_increasing_seq",
        "status": test_status,
        "receiver": state,
        "logging": log_summary,
        "reception_log_complete": complete,
        "final_snapshot": receiver.snapshot() if receiver is not None else None,
        "errors": errors,
        "clock_info": {
            "local": {
                "function": "time.perf_counter_ns",
                **vars(time.get_clock_info("perf_counter")),
            },
            "system": {
                "function": "time.time_ns",
                **vars(time.get_clock_info("time")),
            },
        },
    }

    with (output_dir / "receiver_summary.json").open(
        "x", encoding="utf-8"
    ) as file:
        json.dump(
            summary,
            file,
            indent=2,
            ensure_ascii=False,
            allow_nan=False,
        )

    print("Status testu:", test_status)
    print("Podsumowanie odbiornika:", state)
    print("Logowanie:", log_summary)
    print("Kompletny log obsluzonych wiadomosci:", complete)
    print("Katalog wynikow:", output_dir)

    if errors:
        print("Bledy:", errors)

    if receiver is not None:
        frame = receiver.latest()
        if frame is not None:
            print("Ostatnia poprawna ramka:", frame)

    if test_status == "error":
        raise SystemExit(1)



if __name__ == "__main__":
    main()
