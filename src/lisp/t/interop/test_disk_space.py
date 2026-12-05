"""Free-space guard for disposable test clusters and benchmark images."""

import os
from pathlib import Path
import shutil
import sys


def require_test_disk_space(path):
    """Check the device that will receive writes, even before path exists."""
    setting = "PG_LISP_TEST_MIN_FREE_MIB"
    try:
        minimum = int(os.environ.get(setting, "1024"))
        if minimum < 1:
            raise ValueError
    except ValueError:
        raise SystemExit(f"{setting} must be a positive integer") from None

    target = Path(path).resolve()
    existing = target
    while not existing.exists():
        existing = existing.parent
    free = shutil.disk_usage(existing).free // (1024 * 1024)
    if free < minimum:
        raise SystemExit(
            f"Insufficient disk space for pg-lisp tests under {target}. "
            f"The filesystem at {existing} has {free} MiB available and needs "
            f"at least {minimum} MiB. Free space or use a test directory on another device."
        )


if __name__ == "__main__":
    for path in sys.argv[1:]:
        require_test_disk_space(path)
