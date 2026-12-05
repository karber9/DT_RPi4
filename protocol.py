"""Binarny format wspólnej próbki manipulatora 3-DOF."""

import struct
import math 

PROTOCOL_VERSION = 1

# Little endian:
# B  - version: uint8
# Q  - run_id: uint64
# Q  - seq: uint64
# Q  - t_sample_ns: uint64
# Q  - t_send_ns: uint64
# 3d - trzy kąty: float64, rad
FRAME_STRUCT = struct.Struct("<BQQQQ3d")

FRAME_SIZE = FRAME_STRUCT.size
def pack_frame(run_id, seq, t_sample_ns, t_send_ns, angles):
    """Sprawdza dane i zwraca gotową ramkę jako bytes."""

    # Pola całkowite muszą mieścić się w uint64.
    integer_fields = {
        "run_id": run_id,
        "seq": seq,
        "t_sample_ns": t_sample_ns,
        "t_send_ns": t_send_ns,
    }

    for name, value in integer_fields.items():
        if type(value) is not int:
            raise ValueError(f"{name} musi być liczbą całkowitą.")

        if not 0 <= value < 2**64:
            raise ValueError(f"{name} nie mieści się w uint64.")

    # Zero rezerwujemy jako brak identyfikatora eksperymentu.
    if run_id == 0:
        raise ValueError("run_id musi być większe od zera.")

    if len(angles) != 3:
        raise ValueError("Ramka musi zawierać dokładnie trzy kąty.")

    for angle in angles:
        if type(angle) not in (int, float):
            raise ValueError("Kąty muszą być liczbami.")

        if not math.isfinite(angle):
            raise ValueError("Kąty nie mogą zawierać NaN ani Inf.")

    return FRAME_STRUCT.pack(
        PROTOCOL_VERSION,
        run_id,
        seq,
        t_sample_ns,
        t_send_ns,
        *angles,
    )

def unpack_frame(payload):
    """Dekoduje i sprawdza pojedynczą ramkę binarną."""

    if not isinstance(payload, (bytes, bytearray)):
        raise TypeError("Ramka musi mieć typ bytes lub bytearray.")

    if len(payload) != FRAME_SIZE:
        raise ValueError(
            f"Ramka musi mieć {FRAME_SIZE} bajtów, "
            f"otrzymano {len(payload)}."
        )

    (
        frame_version,
        run_id,
        seq,
        t_sample_ns,
        t_send_ns,
        q1,
        q2,
        q3,
    ) = FRAME_STRUCT.unpack(payload)

    if frame_version != PROTOCOL_VERSION:
        raise ValueError(
            f"Nieobsługiwana wersja ramki: {frame_version}."
        )

    if run_id == 0:
        raise ValueError("run_id musi być większe od zera.")

    angles = (q1, q2, q3)

    if not all(math.isfinite(angle) for angle in angles):
        raise ValueError("Kąty nie mogą zawierać NaN ani Inf.")

    return {
        "version": frame_version,
        "run_id": run_id,
        "seq": seq,
        "t_sample_ns": t_sample_ns,
        "t_send_ns": t_send_ns,
        "angles": angles,
    }