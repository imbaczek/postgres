#!/usr/bin/env python3
"""Build a preloaded pg-lisp core and an SBCL launcher for performance tests."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().with_name("interop")))
from test_disk_space import require_test_disk_space


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New directory for the core, FASLs, and launcher")
    parser.add_argument("--sbcl", default=os.environ.get("SBCL", "sbcl"),
                        help="SBCL executable, preferably with a compact dynamic-space build")
    parser.add_argument("--server-image", action="store_true",
                        help="Build pg and Swank for PG_LISP_CORE with ordinary compiler settings")
    parser.add_argument("--heap-mib", type=int,
                        help="Dynamic-space limit in MiB for the launcher (default: 72)")
    parser.add_argument("--gc-threshold-kib", type=int,
                        help="Collection interval in KiB (default: 7168, or 32768 for --server-image)")
    args = parser.parse_args()
    if args.server_image and args.heap_mib is not None:
        parser.error("--heap-mib applies to the dedicated benchmark launcher")
    heap_mib = 72 if args.heap_mib is None else args.heap_mib
    gc_threshold = args.gc_threshold_kib
    if gc_threshold is None:
        gc_threshold = (32 if args.server_image else 7) * 1024
    if heap_mib < 1 or gc_threshold < 1:
        parser.error("heap size and GC threshold must be positive")
    executable = shutil.which(args.sbcl)
    if not executable:
        parser.error(f"SBCL executable {args.sbcl!r} was not found")
    executable = str(Path(executable).absolute())
    output = args.output.resolve()
    require_test_disk_space(output)
    try:
        output.mkdir()
    except OSError as error:
        parser.error(str(error))

    source = Path(__file__).resolve().parent.parent
    environment = {
        **os.environ,
        "PG_PERF_SOURCE": str(source) + "/",
        "PG_PERF_CORE": str(output / "pg.core"),
        "PG_PERF_FASLS": str(output / "fasl") + "/",
    }
    core = output / "pg.core"
    command = [
        executable, "--noinform", "--no-sysinit", "--no-userinit", "--non-interactive",
        "--eval", "(require :asdf)",
        "--eval", "(asdf:initialize-output-translations "
        "(list :output-translations (list t (sb-ext:posix-getenv \"PG_PERF_FASLS\")) "
        ":ignore-inherited-configuration))",
        "--eval", "(push (pathname (sb-ext:posix-getenv \"PG_PERF_SOURCE\")) "
        "asdf:*central-registry*)",
    ]
    if args.server_image:
        command += [
            "--eval", '(push (merge-pathnames "vendor/swank/" (pathname (sb-ext:posix-getenv '
            '"PG_PERF_SOURCE"))) asdf:*central-registry*)',
            "--eval", '(asdf:load-system "pg")',
            "--eval", '(asdf:load-system "pg-swank")',
            "--eval", f"(push (lambda () (setf (sb-ext:bytes-consed-between-gcs) "
            f"{gc_threshold * 1024})) sb-ext:*init-hooks*)",
        ]
    else:
        command += [
            "--eval", "(proclaim '(optimize (debug 0)))",
            "--eval", "(asdf:load-system \"pg\")",
        ]
    command += ["--eval", '(sb-ext:save-lisp-and-die (sb-ext:posix-getenv "PG_PERF_CORE"))']
    with (output / "build.log").open("w") as log:
        try:
            subprocess.run(command, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
        except (subprocess.CalledProcessError, KeyboardInterrupt):
            core.unlink(missing_ok=True)
            raise

    if args.server_image:
        print(core)
        return

    launcher = output / "sbcl"
    home = os.environ.get("SBCL_HOME")
    launcher.write_text(
        "#!/bin/sh\n"
        + (f"export SBCL_HOME={shlex.quote(home)}\n" if home else "")
        + f"runtime={shlex.quote(executable)}\n"
        + f"core={shlex.quote(str(output / 'pg.core'))}\n"
        + 'if [ "${1-}" = --script ] && [ "${2##*/}" = boot.lisp ]; then\n'
        + "  shift 2\n"
        + f'  exec "$runtime" --core "$core" --dynamic-space-size {heap_mib} --noinform \\\n'
        + "    --no-sysinit --no-userinit --non-interactive \\\n"
        + f"    --eval '(setf (sb-ext:bytes-consed-between-gcs) {gc_threshold * 1024})' \\\n"
        + "    --eval '(pg:main)' --end-toplevel-options \"$@\"\n"
        + "fi\n"
        + 'exec "$runtime" "$@"\n'
    )
    launcher.chmod(0o755)
    print(launcher)


if __name__ == "__main__":
    main()
