"""Punkt wejscia odbiornika MQTT"""

from receiver_core import Receiver, RX_FIELDS

def main():
    from receiver_cli import main as run_test
    return run_test()


if __name__ == "__main__":
    main()
