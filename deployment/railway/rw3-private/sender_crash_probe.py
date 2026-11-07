"""Local test launcher: expose the post-delivery/pre-checkpoint window to a SIGKILL drill."""

import time
from pathlib import Path

import sender
from protocol import deliver_once

ARMED = Path("/tmp/rw3-crash-after-receipt")
READY = Path("/tmp/rw3-receipt-confirmed")


def deliver_and_wait(event, secret):
    result = deliver_once(event, secret)
    if result.startswith("2") and ARMED.exists():
        ARMED.rename(READY)
        time.sleep(45)  # The external driver kills this container before result reporting.
    return result


if __name__ == "__main__":
    sender.deliver_once = deliver_and_wait
    sender.main()
