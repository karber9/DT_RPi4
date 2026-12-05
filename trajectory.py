"""Generowanie trajektorii referencyjnej i danych z szumem."""

import math
import random
import config

def create_noise_generator():
    return random.Random(config.RANDOM_SEED)

def generate_sample(elapsed_s, noise_generator):

    if not math.isfinite(elapsed_s) or elapsed_s < 0:
        raise ValueError("Czas musi być skończony i nieujemny.")

    parameters = (
        config.AMPLITUDES_RAD,
        config.OMEGA_RAD_S,
        config.PHASES_RAD,
        config.OFFSETS_RAD,
    )

    for values in parameters:
        if len(values) != config.NUM_JOINTS:
            raise ValueError("Liczba parametrów nie odpowiada liczbie przegubów.")

        if not all(math.isfinite(value) for value in values):
            raise ValueError("Parametry trajektorii muszą być skończone.")

    q_ref = tuple(
        offset + amplitude * math.sin(omega * elapsed_s + phase)
        for amplitude, omega, phase, offset in zip(*parameters)
    )

    if config.NOISE_ENABLED:
        if (
            not math.isfinite(config.NOISE_MEAN_RAD)
            or not math.isfinite(config.NOISE_STD_RAD)
            or config.NOISE_STD_RAD < 0
        ):
            raise ValueError("Niepoprawne parametry szumu.")

        q_send = tuple(
            angle + noise_generator.gauss(
                config.NOISE_MEAN_RAD,
                config.NOISE_STD_RAD,
            )
            for angle in q_ref
        )
    else:
        q_send = q_ref

    return q_ref, q_send
