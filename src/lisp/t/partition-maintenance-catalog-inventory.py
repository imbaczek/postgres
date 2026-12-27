"""Check native preview procedures against the pinned C pg_proc inventory."""

import argparse
from contextlib import closing
from pathlib import Path
import sys

from partitioning import Connection, c_server, owned_server

sys.path.insert(0, str(Path(__file__).parent / "interop"))
from binary_values import verify_native_routine_catalog_inventory  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port, owned_server() as server:
        with closing(Connection(port)) as reference, closing(Connection(server.port)) as local:
            verify_native_routine_catalog_inventory([reference, local])
    print("partition maintenance catalog: full native inventory passed")


if __name__ == "__main__":
    main()
