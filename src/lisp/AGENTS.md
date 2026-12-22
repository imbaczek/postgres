# AGENTS.md — src/lisp

Scope: the Common Lisp PostgreSQL-wire server under `src/lisp/`. See the
`README.md` in this directory for what the server supports and for the
storage/concurrency rules.

## Milestone essentials

- **Performance targets.** Aim for at most 3× C PostgreSQL CPU and RSS
  growth, with 2× as the stretch goal for each. Subtract each engine's own
  ready RSS from its workload peak using matching measurement boundaries.
  Report ready RSS, absolute peak RSS and growth in MiB. If C's growth is
  too small for a stable ratio, compare absolute growth and repeat the run.
  See [BENCHMARKING.md](BENCHMARKING.md#workload-memory-targets).
- **Qualify optimizations on the workload.** Measure which phase accounts
  for the gap. Isolate the change with a paired baseline and trial, then
  qualify the saved revision against pinned C. Include holdouts that share
  the mechanism and vary data type, layout or device. Use microbenchmarks to
  test the mechanism and end-to-end measurements to decide whether it helps.
- **Prove durability at the relevant boundary.** Exercise the normal entry
  point and check the invariant at the publication, cancellation or crash
  boundary under test. After restart, check durable state and SQL results
  against the expected outcome. Record tmpfs process-crash evidence separately
  from backing-filesystem evidence.
- **Own the test workspace.** Before a large run, check free space on the
  filesystem that will hold its data and caches. Use a private workspace and
  clean it up on exit after preserving the revision, commands, summaries and
  useful failure logs. Keep disposable PGDATA and compiler caches out of
  the archive.

## Private and semi-public information

Get explicit user approval before committing private or semi-public
information, including links to shared pages. Get separate approval for each
unique link before including it in a commit.

## Common Lisp agent prompts

Read the relevant prompts in [`agent-prompts/`](agent-prompts/README.md) when
working on Common Lisp code:

- [Common Lisp expert](agent-prompts/common-lisp-expert.md): design, style,
  performance, and review guidance.
- [REPL-driven development](agent-prompts/repl-driven-development.md): explore,
  experiment, persist, and verify changes in a live Lisp image.
- [cl-spec-driven development](agent-prompts/cl-spec-driven-development.md):
  contracts and property checks when working with cl-spec.

These are upstream reference prompts. This file's project-specific rules and
the user's instructions take precedence. Use the tools available in the session
and this project's existing reload and test workflows; the prompts do not
require installing cl-mcp, cl-spec, or Rove.

## Allocation-free modules

This rule applies to every `*.hot.lisp` file in the Lisp source tree. Functions
in these files must allocate zero heap bytes during valid calls. Callers prepare
buffers and workspaces, validate inputs, and construct errors before entering
the hot functions. Keep allocating fallbacks in the calling module.

Every function defined in a hot file needs representative, preallocated argument
cases in `t/rove/hot-path-tests.lisp`. The unit suite discovers hot files by their
generic filename pattern, screens for explicit allocators and LOOP collectors,
and measures allocation through each function's current definition. The source
screen is conservative. Runtime probes also cover boxing and indirect calls.
Add cases for each branch and boundary when changing a hot function.
Hot files contain only `IN-PACKAGE`, `DECLAIM` and `DEFUN` top-level forms, so the
cheap source check can account for every function. Probes include an allocating
control and enough repeated calls to detect small per-call allocation.

## Lisp host

The scripts default to `sbcl` from `PATH`. Set `SBCL` to a local executable or
wrapper when needed; do not hard-code a machine-specific path. The server
launcher is `./pg-lisp.sh`.

Run `./t/compile.sh` for a forced ASDF compile with compiler warnings treated
as errors. It uses `sbcl` from `PATH` by default and honors `SBCL` overrides.
`./t/format.sh` uses Emacs + SLIME and the same inferior Lisp by default.
Pass only `.lisp` and `.asd` paths to it. It treats every input as Lisp; filter
mixed source-file lists before invoking it.

`PG_LISP_TEST_COMPILE_POLICY=fast` is an opt-in physical campaign policy. Set it
at both campaign creation and execution; unit campaigns reject it. It does not
replace the campaign's source, runtime and suite checks or the strict production
compile.

## Work the Lisp way: reload, don't restart

The server loads the `pg` system with ASDF and can recompile itself in place.
While iterating on backend code, **keep one server running and reload it after
each edit** instead of killing and restarting the whole system every time.

Two ways to trigger a reload:

- `kill -HUP <pid>` — the running server recompiles and reloads `pg`.
- The control REPL: start the server with a control socket, then call `(reload)`:

  ```sh
  CONTROL_DIR=$(mktemp -d)
  ./pg-lisp.sh -p 5433 -D /tmp/pgdata --control-socket "$CONTROL_DIR/pg.sock" &
  nc -U "$CONTROL_DIR/pg.sock"  # then type: (reload)
  ```

A reload runs `(asdf:load-system "pg" :force t)` in the live image. Functions are
redefined in place, so:

- existing connections and global state (xact counters, catalog, relation
  streams, locks) survive;
- per-statement and per-connection code (`exec-*`, `btree-*`,
  `handle-connection`, `control-serve`, …) takes effect for the next statement
  or connection;
- reloads are serialized by a lock, so SIGHUP and `(reload)` never interleave.

A **restart** is still required when:

- you change a `DEFSTRUCT` / `DEFCLASS` layout (existing instances would be
  stale);
- you change code that runs only once at startup and is already executing or
  already installed: `boot.lisp`, `pg-lisp.sh`, the accept loops (`serve`,
  `control-accept-loop`), `xact-init`, `start-control-plane`, `main`, the reload
  and postmaster worker threads, and the handlers installed by `enable-reload` /
  `enable-shutdown-handlers` / `enable-cleanup`;
- you add or remove files in `pg.asd`.

Caveats: a reload recompiles the whole system; its duration varies with the build.
A reload whose compilation fails partway can leave a mixed image — restart if
the reload output reports an error. Reader evaluation (`#.`) is disabled at the
control REPL prompt, but `eval` still runs parsed forms, so the REPL is arbitrary
code execution; it stays off unless `--control-port` / `--control-socket` is
given. The Unix socket's parent directory must be owned by the server user with
mode `0700`, and the socket node is `chmod`ed to `0700`; failure to enforce
those permissions aborts startup.

## Agent runtime debugging

Pure replay scanners bind simulated recovery state and store. Bracket an
observational scan with live owner and startup authority checks in the real
context; the reader inside checks only private FD, scope and content identity.
Do not rebind saved live globals to make a guard pass. Runtime providers still
need live per-record and terminal checks.

Detached slot-image validators also run without the WAL lock. Keep live
registry and group admission checks at registry lookup and mutation
boundaries.

When a task depends on live Lisp state, backend threads, or timing between SQL
sessions, agents should prefer the control REPL on a local server instance they
started for the task. Use it to inspect state, coordinate concurrent sessions,
and reload code; keep compilation and the test scripts as the verification
path. The control REPL evaluates arbitrary Lisp, so do not connect to an
unsolicited or unrelated endpoint. It is off by default; enable it only for the
debug instance. TCP control binds to loopback but has no authentication, so
verify it belongs to the debug server you started before connecting. A Unix
socket must use the private parent-directory permissions described above. Use
SLIME when an interactive Emacs session or its tracing tools are useful; it is
optional.

### Choose the image that owns the failure

- The cl-mcp worker, the running SQL server, and the formatter's temporary
  SLIME/Swank image are separate Lisp processes. Loading `pg` in cl-mcp does
  not update the server under test. A formatter connection is not a debugger
  attached to that server. Record the server PID, PGDATA, SQL port and control
  socket/Swank port when starting an experiment.
- Start a task-owned dev server with a private control socket before debugging
  stateful SQL or replication failures. Reproduce through its SQL/replication
  connection, then inspect and instrument that same image through control or
  Swank. Prefer this to repeated blind restarts and inference from logs alone.
  Keep fresh, isolated peers for acceptance and intentional crash/restart tests.
- Storage fixtures can replace global WAL identity even when most storage state
  is dynamically bound. Run them in a separate task-owned test image. A private
  stdin REPL can keep that image alive after the usual `--script` initialization;
  verify test counts and results separately from whether the process is alive.
- A control evaluation runs in its own thread, not the failing SQL backend's
  dynamic environment. Capture the relevant backend/thread explicitly; do not
  assume its `*backend*` binding is visible in the control REPL. Keep inspections
  under the appropriate locks short, and do not block a failpoint while holding
  locks needed by the session that must release it.

From `src/lisp`, the existing control client can send an experiment or reload
to the actual server and close just the control connection:

```sh
printf '(pg::reload)\n(quit)\n' |
  "${SBCL:-sbcl}" --script t/control-client.lisp unix "$CONTROL_DIR/pg.sock"
```

Check the response and server log for reload success before repeating SQL.
The control REPL prints the result of every top-level form. Settlement can return
an owner with cyclic cleanup metadata, so suppress such diagnostic output with one
form, `(progn ... (values))`; a separate following `(values)` is too late.
The native interop harness uses this mechanism to load
`t/interop/native-failpoints.lisp` into the publisher and install COPY,
publication-race, commit-end and feedback hooks. Reuse those bounded hooks when
appropriate instead of replacing the native C peer or adding a message relay.

### Redefine deliberately, then verify from saved source

- `(pg::reload)` can return `:queued` when its caller retains admission or
  executable state. A control prompt returning does not prove completion. Wait
  for the owned server's `reload complete` message, then check SQL and inspect
  the relevant identities again. Reload compilation output uses the server's
  streams, so rebinding output in the control request may leave its log empty.
- A source edit is not a live redefinition. After a cl-mcp structural edit,
  `load-system` updates the worker; `(pg::reload)` or SIGHUP separately updates
  the dev server. Individual REPL definitions are useful experiments, but save
  the final change and reload its system before acceptance. A function reload
  affects subsequent calls; it does not rewind active stack frames, reconstruct
  old closures or migrate structure instances. Reinstall changed test hooks.
- A new service thread does not inherit a fixture's dynamic storage bindings.
  Mock its startup boundary in those fixtures and assert the required state and
  locks. Verify the real thread in an owned server whose globals hold its storage;
  join any escaped test thread before resetting the test image.
- Inspect raw queue and durable state before SQL when proving background writer
  progress: a fresh snapshot can drain the queue itself. Manual queue and snapshot
  tests pause the writer before a cycle, outside admission and storage locks, and
  release it during cleanup. Separate native cases verify the running writer.
- Verify strict compilation in a fresh Lisp process too. A live image can
  already know a special variable defined by a later module and hide a missing
  forward declaration.
- An FTYPE declaration alone does not avoid SBCL's warning when an earlier ASDF
  module calls a later DEFSTRUCT accessor. Put a helper in the later module and
  return the needed values through it.
- Dissect can fault while collecting SBCL mutex-frame locals for an ordinary
  missing-root error. A direct `handler-bind` can expose the original condition;
  the TODO tracks this diagnostic issue.
- Check for backend and test actors before cleaning up fixture state. Close
  fixture-owned relation streams before deleting their PGDATA.
- Catch background test errors inside `with-open-file` to preserve their log,
  and bind error and trace output as well as standard output to that stream.
- Rove's failure report can recursively print cyclic owner/domain/quota metadata
  and exhaust the control stack, hiding the original assertion. In an isolated
  verification image, use `*print-circle* t` and bounded `*print-level*` and
  `*print-length*`. Capture output at child process launch to preserve
  errors from test actors whose unhandled conditions terminate the image.
- A fixture that replaces `*wal-lock*` must bind a fresh
  `*wal-temp-cleanup-domain*` too: the domain retains its mutex. Fault wrappers
  must match the original argument list and count actual attempts.
- A replaceable worker-step function can make an older loop exit safely at an
  iteration boundary. Check that the current thread is the registered worker,
  then use SBCL's synchronous `return-from-thread` before taking admission or
  storage locks. Do not interrupt a checkpoint or terminate another thread to
  make a shutdown join succeed.
- Inspect state at the failing boundary: for replication, distinguish source
  commit start/end, target durable progress, exact confirmed flush, retained
  restart floor and in-flight effects. Eventual row equality or a received WAL
  position alone cannot diagnose a durability failure. Preserve an independent
  wire/C-peer oracle after an interactive experiment succeeds.
- Use `unwind-protect` to restore temporary `symbol-function` replacements and
  hooks; untrace after debugging. Release paused actors during cleanup. These
  changes live in a persistent image and otherwise contaminate later tests.
- Replacing a function does not change calls that SBCL has already inlined.
  `sb-posix:fsync` and `sb-posix:write` have inline declarations in this image.
  A durability test initially missed its intended syscall failure because its
  replacement never ran. Use a local `notinline` declaration at a syscall
  boundary that needs fault injection, then recompile that caller. Count the
  intercepted calls before trusting the failure test. For partial writes through
  an existing compiled writer, use its chunk limit and hook when available.
- Use `:if-exists :overwrite` when a fault hook must alter an existing file
  through `:direction :io`. Assert the changed bytes or inode independently.
  An injection flag can be set before OPEN fails, and a generic error handler
  can accept that failure. Two reseed mutation tests exposed this gap. Counters
  for later operations can also prove that rejection happened at the intended
  boundary.
- Distinguish the libpq helper from a raw `pg-client` when recovering a failed
  query. The helper closes its channel on any command error; reconnect to the
  saved route for STATUS or ABORT. A raw client can remain open after an ordinary
  SQL error and its ReadyForQuery response. Do not assume the transports have
  identical connection lifetimes.
- SBCL abort-close can delete an output file created by that stream. For an
  independent wire oracle that must survive an intentional abort, create and
  close the file first, then reopen it with `:if-exists :overwrite`. Otherwise a
  missing oracle file can hide the frames actually sent before the abort.
- Canonicalize checked request plists before comparing their identity. Equivalent
  plists can have different key order; the live received-image check exposed this
  when native capture succeeded but STATUS binding rejected the same request.
- Serialize forced ASDF rebuilds, FASL deletion, server startup/reload and the
  Emacs/SLIME formatter when they share an output cache. A formatter inferior
  exited during an overlapping rebuild in this session; a serialized retry
  succeeded. Do not start another copy of a test merely because its output was
  truncated or a poll timed out; check the original process/session first.
  A `run-tests` request with a 600-second Lisp timeout lost its client after
  300 seconds while the worker's test thread continued. Wait for the actual
  thread or process to end before retrying. For longer matrices, use cl-mcp to
  launch a tracked fresh Lisp process with a log and a private output cache.
- Repeated recompilation exhausted immobile code space in one long-lived SBCL
  worker. A full `(sb-ext:gc :full t)` recovered it without resetting the worker.
- A replacement cl-mcp worker loses tracked child-process handles. Check the
  original PID and log before starting another run. An absent PID and an
  incomplete or NUL-padded log do not prove success; preserve that log and record
  the exit as unknown. A fresh verification run needs its own log and handle.

### Network deadlines and live socket inspection

- For FATAL termination wire checks, control instrumentation and a wire proxy
  confirmed the server sent FATAL 57P01 even though `PQexecFinish` replaced the
  error with EOF. Use an exclusive plaintext file-descriptor oracle after startup
  to observe the frame before libpq consumes it.
- Defer asynchronous interrupts during critical WAL publication and protect entry
  to failure cleanup. Keep nonlocal-exit fencing explicit; do not classify every
  exit as an ordinary error. Preserve source SQLSTATE 57P01 rather than treating
  it as a protocol violation.
- After a confirmed SIGKILL of a task-owned source, unlink its stale private
  control socket before restarting that source in the owned harness.
- In the current SBCL, `sb-ext:timeout` is not an ordinary `error` condition.
  A retry loop handling only `error` allowed a receiver timeout to escape its
  thread and terminate the server. Catch that timeout explicitly when the
  operation is retryable. Scope network timers around socket I/O, not request
  construction that can wait for admission, replay locks, or storage durability.
- Use the task-owned control REPL to inspect actual socket options when network
  progress is unexpectedly slow. In this session, enabling TCP_NODELAY on the
  live sender/receiver exposed a Nagle/delayed-ACK stall without restarting Lisp.
  Persist the setup change, compare C `pq_init` / libpq `connectNoDelay`, then
  verify fresh connections: reloading a setup function does not change existing
  socket options by itself.
- Large full-prefix recovery can exceed the small-test startup deadline. The
  owned-server readiness helper accepts an optional fourth attempt limit;
  increasing it must preserve PID/listener ownership checks. Diagnose a real
  startup failure separately from slow replay, and stop polling if the owned
  process dies rather than connecting repeatedly to its former port.

### Reader and test-discovery checks

- Bound printer settings only around diagnostics. When serializing Lisp forms
  to a child or control process, do not inherit finite `*print-length*` or
  `*print-level*`: their `...` or `#` truncation can cause a reader error such
  as `too many dots`. Keep `*print-circle*` true if needed.
- Immutable source snapshots lack the installed helper. Set `PG_CONFIG` to
  the existing matching original C installation, or provide `PG_LIBPQ_HELPER`.
  A missing `pg_config` produced exit 127 and a resolver failure; inspect the
  owned resolver's stderr before treating this as a backend regression.
- A more-specific CLOS role method bypasses its base method unless it calls
  `call-next-method`. Put shared ownership policy in an early helper and check
  every specialized role that needs it. The startup adoption owner initially
  bypassed a new base reseed fence; tests now inject intent between the real
  pre-PID, preflight and reconciliation callbacks and recheck an existing owner.
- A reader-form comparison must normalize SBCL's comma objects inside backquote
  as well as uninterned symbols and vectors. Two reads of unchanged macro source
  can contain distinct comma structures and fail `equal`. Compare their
  `sb-int:comma-kind` and recursively normalized `sb-int:comma-expr`; keep strings
  case-sensitive and include existing docstrings. This session's comment-only
  documentation check exposed that false difference in `with-physical-image-input`.
- Stop after a failed balance or reader check before writing a new Lisp file.
  `fs-write-file` can save invalid text; its diagnosis does not undo the write.
  A balance check can return an unbalanced diagnosis without throwing an error.
  Inspect its result before a dependent write, or run the check and write in
  separate calls.
  Use the structural editor for existing forms and inspect the parsed scope too:
  balanced parentheses alone do not prove that cleanup is inside `unwind-protect`.
- A changed macro needs its callers recompiled. Clear the `pg` FASLs and reload
  before testing expanded call sites; redefining the macro alone leaves old code.
- Recompile consumers after changing a `DEFCONSTANT` value. Loading the constant
  and selected functions into a warm image can leave old literal bounds in other
  compiled functions. A control codec limit change left the backup metadata bound
  stale until that consumer was recompiled. Use a fresh forced ASDF build for the
  acceptance gate.
- Renamed Rove tests can remain in a warm registry. Check `get-test` for obsolete
  names and remove confirmed orphans with `remove-test` before counting a suite.
- An interop `run-tests` call was followed by a missing unit suite in a warm
  registry. Check suite counts explicitly; after other tracked threads finish,
  load `pg-unit-tests` and run the explicit package suite. Never count zero tests
  as a pass. The cause of the registry change has not been established.
- `rove:run` takes the ASDF system name `pg-unit-tests`; `find-suite` and
  `run-suite` take the migrated unit suite's package, `PG`. Do not change the
  system runner name to fix a package lookup. A package summary can count as one
  test, so custom runners must compare registered test names with executed headings
  and failure markers. A wrong selector produced a zero-test run; the corrected
  run matched all 1,190 registered names.
- Run the full physical package with `rove:run-suite :pg-physical-tests` in a
  tracked background thread and verify the actual test count. `rove:run` on
  the system found zero tests in this worker despite reporting success.
- Redirect a long background suite's report to a disk-backed file and record its
  final status separately. The `run-tests` tool call can time out after 300
  seconds even with a higher test timeout, while its Lisp worker and subprocesses
  continue running. Check the original worker and its active children before
  rerunning. A tool timeout does not establish a test result.
- Give parallel cold ASDF workers separate output directories.
  Set `ASDF_OUTPUT_TRANSLATIONS` before starting each worker so test subprocesses
  inherit its cache. Four workers sharing the default cache raced while writing
  test FASLs, and one worker failed to load a file it had just compiled.
- Raw Rove reports use `×` for failures. Check the process exit status, final
  summary and actual markers. A scan for `✗` alone missed two failed fixtures
  during a full run in this session.
- Sender fixtures must own their synchronous-replication state and capture its
  current source identity during registration. Passing NIL assumed an
  unconfigured image and failed when the full suite had configured a source.
- Use cl-mcp structural edits for Lisp. A rejected patch that would add an extra
  closing parenthesis leaves the source intact; correct the patch rather than
  bypassing that guard.
- Current cl-mcp `lisp-edit-form` accepts comment-only `insert_before` and
  `insert_after` content. Use it to add comments beside leading file trivia,
  which `lisp-patch-form` cannot target because it patches within a definition.
  Inspect the readback; the existing header remains in place.
- Collapsed cl-mcp outlines can abbreviate long test names. Use a full raw Lisp
  read or runtime Rove metadata for exact selectors: one abbreviated name made a
  159-test selector batch fail immediately; corrected names ran all 159 tests.
- Distinguish `#(...)` vector literals from `#.` read-time evaluation. Empty and
  nonempty vectors work in the current tools. Several server files legitimately
  use `#.(char-code ...)`; a tool with `*read-eval*` disabled can reject those
  files even when their parentheses are balanced. That is a reader restriction,
  not proof of damaged parentheses or ignored vector data.
- `#(...)` is a general vector, not a specialized `(vector (unsigned-byte 8))`.
  A Describe fixture `#(83 0)` was read correctly, but its empty C-string slice
  printed `#()` and failed a decoder requiring an octet vector. Construct raw
  protocol fixtures with `make-array` and `:element-type '(unsigned-byte 8)` to
  match the wire reader. Diagnose this failure at the decoder's type boundary.
- On a reader error, inspect the exact raw source with `lisp-read-file`
  `collapsed=false` or `fs-read-file`. A documented `readtable` override changes
  parsing behavior and is not a universal workaround for `#.`. Preserve valid
  source and report unsupported syntax instead of rewriting wire fixtures or
  enabling arbitrary read-time evaluation just to make a tool accept the file.
- The cl-mcp fork now provides `readtable: "cl-mcp-syntax-only"` for valid
  otherwise-standard source containing `#.`. Its inert reader preserves both
  read-time expressions and `#S` literals without evaluation or constructor
  calls; the edit tools still splice raw source. Verify registration in the
  parent MCP server, not just the worker. Use raw source for exact text: collapsed
  displays may show opaque placeholders, and this mode does not supply semantic
  values for macroexpansion. Do not rewrite source constants for the tool.
- The tokenizer's valid SBCL character name `#\Nul` is accepted by cl-mcp's
  `readtable: "standard"` override for both reading and structural patching.
  This allowed edits without rewriting existing reader forms. It does not solve
  the separate `#.` restriction when reader evaluation is disabled.
- Valid SBCL `#\Null` can be rejected by Eclector. A parent `standard` or
  `cl-mcp-syntax-only` read also failed when the PG package was absent there,
  despite being loaded in the worker. A proven recovery is to load
  `cl-mcp/src/lisp-patch-form` in the PG worker and call its exported structural
  `lisp-patch-form` with `:readtable :standard`, first as a dry run and then for
  the edit. It retains structural validation and locking; do not use a raw writer.
- cl-mcp accepted valid SBCL `#\Null` and `#\Vt` in an insertion, but its
  Eclector reader later refused to edit the file. Use portable `(code-char N)` or numeric codes. Custom
  readtables are resolved in the MCP server, not the worker; a package loaded in
  the worker can still be missing there. A recovery used the same structural
  `lisp-patch-form` API through the loaded worker, with the verified source
  readtable and project root bound there. Serialize this with server edits because
  locks are image-local. Do not bypass reader evaluation restrictions.
- Review parinfer's repair report and resulting source, not only balance. A repair
  of balanced but misindented input moved closing parentheses and changed a list
  binding and call arity.
  Another repair closed a function call before its arguments beside a `#(nil)`
  literal. It also moved fixture `:applied` and `:system-id` arguments outside
  their call.
  Use structural patching without autorepair, then inspect the AST and read back
  fixture values. The existing TODO tracks regression coverage; this does not
  claim the repair behavior is fixed.
- Balanced parentheses do not establish the intended top-level structure. After
  inserting multiple definitions, inspect the collapsed outline and test names;
  a misplaced close once nested a `deftest` inside another form in this session.
  Confirm the expected tests actually execute, not just that loading succeeds.
  Collapsed output hides bodies, and raw output may be paginated; neither means
  the hidden forms were ignored by Lisp.
- Rove tests do not automatically execute registered cl-spec declarations. Call
  their runners from the test system, and check Function Specs and Properties
  separately. Record selection, seed and actual trial counts; a declaration
  digest does not identify the implementation or the server image being tested.
- The legacy unit runner exits its process when checks fail. A cl-mcp worker EOF
  can therefore conceal a failing fixture. For this failure mode, capture the
  existing `t/run-unit-tests.sh` output to identify the failure before restarting
  workers repeatedly. When a getter boundary changes, update lexical mocks at
  that boundary while preserving ID, call-count, registration and blocking checks.
- A bounded literal reader still needs the right package: reading printed `NIL`
  with `*package*` bound to KEYWORD produces `:NIL`, not the empty list. Preserve
  CL literal semantics, keep reader evaluation disabled, and test optional NIL
  fields through the actual serialization/parser pair.
- When changing the native WAL version, retain the introduction versions of
  existing record types, update physical stream negotiation, and check independent
  test inspectors. Check the [supported native formats](PHYSICAL-HA.md#supported-native-formats)
  for both stored WAL and stream compatibility. Crash tests must inspect the
  durable checkpoint copy both before data sync and after control publication.
- A shutdown streaming oracle must distinguish checkpoint record start from its
  end. `pg_controldata` reports the start; an earlier WAL record can reach that
  position without delivering the checkpoint. Capture the source's durable
  checkpoint end and use it for feedback, receive and replay assertions.
- Recovery counters belong to a replay position. When reconstructing a prefix
  from an older base/R-point, restore that point's visibility counter before
  comparing it with historical allocation bounds. Preserve latest durable
  required-applied/observed floors separately, and check that redo restores them
  before listeners start. Reusing a future counter caused a real native follow
  restart failure despite valid WAL and a valid base.
- A new metadata flush can precede a test's intended commit flush. Prime allocation
  before arming a commit-specific generic fault hook through the owned control
  port; exercise the metadata flush in its own crash regression. Do not disable
  a production fault point or weaken the expected recovered-row checks.
- Keep actual next-XID visibility distinct from allocation capacity in bootstrap,
  replay and restartpoint fixtures. Make them unequal in tests.

### Historical development migrations

For current startup, backup, and recovery, use the
[supported native formats](PHYSICAL-HA.md#supported-native-formats). To qualify
legacy primary WAL names, use the build and procedure in the
[legacy primary cutover](PHYSICAL-HA.md#legacy-primary-cutover).

The November 23, 2026 migration build (`b91e9f92423`) reconciled interrupted
namespace aliases before normal writes and checkpoint recycling. Its inventory
used `opendir` and `readdir`
because SBCL's `directory` could omit dangling aliases even with
`:resolve-symlinks nil`. Before `64002cfb17e` required PGRPGEN2 on November 21,
2026, restartpoint metadata migration tests used original generation bytes.
They restarted after the new dirty control was durable to check that the
already observed next-XID survived a second startup.

## Live SQL and SLIME debugging

From `src/lisp`, start a server with a fresh PGDATA and free SQL and Swank ports.
Swank is preloaded but its listener is off by default; the optional listener
binds to loopback unless asked otherwise:

```sh
DEBUG_DATA=$(mktemp -d)
./pg-lisp.sh -p 5439 -D "$DEBUG_DATA" --swank-port 4005
```

Connect from Emacs with `M-x slime-connect`, host `127.0.0.1`, port `4005`. Use
the matching SLIME v2.32 frontend for this repository's pinned Swank; see
[`README.md`'s SLIME debugging section](README.md#slime-debugging) for listener
and connection details. If Emacs reports a protocol-version mismatch, check
which frontend it loaded; evaluate `slime-protocol-version` with `M-:` and
confirm it reports `2.32`. Run SQL from a second terminal while inspecting the
live Lisp image in the SLIME REPL:

```sh
psql -X -h 127.0.0.1 -p 5439 -U postgres -d postgres
```

The SLIME REPL starts in `CL-USER`, so qualify internal server symbols with
`pg::`. Use `(pg::reload)` after source edits. SQL runs in backend threads, so
plain SBCL trace output may go to the server's output stream instead of the
SLIME REPL. To inspect calls in SLIME, collect them with a trace report
function:

```lisp
(pg::reload)
(defvar pg::*debug-trace-events* nil)
(defun pg::debug-trace-report (depth name event frame values)
  (declare (ignore depth frame values))
  (push (list name event) pg::*debug-trace-events*)
  nil)
(setf pg::*debug-trace-events* nil)
(trace :report pg::debug-trace-report
       pg::exec-create-index pg::build-unique-index)
```

From `psql`, create a small table and a unique index to exercise both traced
functions; then inspect the collected events in the SLIME REPL:

```sql
CREATE TABLE slime_debug_items (id int, label text);
INSERT INTO slime_debug_items VALUES (10, 'oak'), (20, 'elm'), (30, 'fir');
CREATE UNIQUE INDEX slime_debug_items_id_idx ON slime_debug_items (id);
```

```lisp
(reverse pg::*debug-trace-events*)
```

Remove the trace and its temporary helper after the demo:

```lisp
(untrace pg::exec-create-index pg::build-unique-index)
(fmakunbound 'pg::debug-trace-report)
(makunbound 'pg::*debug-trace-events*)
```

## Recurring performance work

- Reserve two hours in every ten hours of active project work for performance:
  eight hours of regular development, then a two-hour performance window.
  Count overlapping work once. Unattended tests, background execution and waiting
  do not consume the active-work budget.
- Record measured active intervals in
  `/home/imbaczek/proj/pg-ha-artifacts/performance-budget.json` and its append-only
  ledger. Close intervals before yielding or unattended waiting. An interval left
  open across a restart is incomplete; do not charge its unobserved elapsed time.
  Keep estimates separate from measurements and report usage at each milestone.
- When a window is due, reach a safe checkpoint without interrupting owned tests.
  Spend at most two active hours, record results and remaining work, then resume
  the development milestone. Carry unfinished investigations into the next window.
- CRC optimizations are handled in a separate session and are considered done
  for now. Use upcoming performance windows to reduce allocations and optimize
  other measured hot paths. Start with metadata validation, parsing and copying;
  preserve canonical and ownership checks when removing copies. Keep allocating
  validation outside allocation-free `*.hot.lisp` kernels.

- In the next performance window, prioritize total elapsed test time. Measure
  compilation, system loading, fixture creation, server startup, execution and
  teardown separately, and identify the critical path and unused concurrency.
  Compare unchanged test selections under the same runtime, cache policy and
  process limit. Spend the budget on the largest measured contributors; isolated
  allocation or kernel gains do not establish that the suites are faster.

### Performance campaign lessons

- **Stop spinning on diminishing-returns walls.** After 2–3 consecutive neutral
  or negative end-to-end CPU experiments on the same mechanism, record the
  measured ceiling and pivot to a higher-leverage bottleneck. Confirm a path's
  share of total CPU before editing it.
- **Avoid self-inflicted benchmark noise.** Run timed comparisons against an
  isolated source tree and compiler cache, verify fixture invariants and that
  peak RSS reflects the OS high-water mark, and reverse startup order or toggle
  old/new code in the same warmed server before acting on small swings. Report
  GC time and phase shifts separately rather than chasing single-sample noise.
- **Re-verify semantics on every fast path.** Whenever bypassing work, check
  exact PostgreSQL edge cases (rounding/tie-breaking, error suppression under
  `LIMIT`, row padding/reordering), detach mutable values before returning
  reused rows, and guard multi-field cache updates against mid-update
  cancellation and unbumped-generation invalidations.

## Milestone verification timing

- Keep test data, temporary files, compiler caches, and live logs on disk by
  default. Limit SSD writes by reusing qualified campaign FASLs where possible
  and using a bounded RAM workspace for short, write-heavy jobs when system
  memory has headroom. For a RAM-backed verification run,
  provision it from the repository root with `src/lisp/t/test-ramdisk.sh setup 4G`.
  This mounts a bounded Linux tmpfs at
  `/dev/shm/pg-lisp-tests-$(id -u)` with `noswap`, private permissions, and
  executable files for compiled test helpers. Setup uses noninteractive sudo.
  It fails if the kernel or privileges cannot provide the requested mount.
- Launch RAM-backed jobs with `src/lisp/t/test-ramdisk.sh run COMMAND ARG...`. Each job gets
  private `TMPDIR`, `XDG_CACHE_HOME`, `PYTHONPYCACHEPREFIX`,
  `PG_LISP_TEST_RUN_DIR`, and `PG_LISP_TEST_LOG_DIR` directories. Direct raw logs and timing artifacts to the
  log directory. The inherited usage lease prevents teardown during active jobs.
  Launch RAM-backed live Lisp images through this wrapper too. When moving an existing
  image, refresh `uiop:*temporary-directory*` and ASDF output translations after
  changing its environment, and hold a usage lease for its lifetime.
- Archive required logs once after RAM-backed verification. Run
  `src/lisp/t/test-ramdisk.sh teardown /absolute/artifact/directory` to copy job
  logs and unmount. Caches and data are discarded. Teardown without an archive
  directory discards logs too. Stop all owned jobs first. Keep source checkouts
  and reference libraries outside the mount. RAM-backed crash tests retain their
  fsync and fault assertions and provide process-crash and I/O-order evidence.

- Keep permanent verification artifacts small. Retain summaries, timing records,
  useful logs and the source revision or compact source delta. Do not archive
  compiler caches or disposable database directories. Retire completed frozen
  checkouts and worktrees after preserving any source changes needed to reproduce
  the result; do not accumulate full PostgreSQL trees for each qualification.
  Check for active process references before cleanup. Keep pinned runtimes and C
  reference installations while current jobs or planned comparisons require them.

- Record monotonic elapsed time for production compilation/loading, test-system
  loading, test execution, and each selected test or batch. Keep total elapsed
  time and setup costs alongside the phase timings.
- Save timings beside the raw verification log with the source revision/tree,
  exact command and test selection, test and assertion counts, cache policy,
  and outcome.
  Label reconstructed estimates separately from measured durations. Retain
  timings for failed and interrupted runs with their actual completion status.
- Include a timing summary at each milestone. Identify the slowest tests and
  dominant setup costs, then assess cache reuse, narrower development selections,
  and independent parallel batches while preserving the milestone's coverage.
  Compare the same selection when evaluating a performance change.
- Report milestone verification wall time separately from the sum of batch
  durations. Record overlapping batches and peak concurrent Lisp processes,
  including nested children. If wall time was not measured, say so. Treat a
  duration below clock resolution as such. Include failed-run costs separately.
- Keep an append-only machine-readable timing ledger with the verification
  artifacts. Link each milestone summary to its raw logs and timing records,
  and state which timing reduction or background scheduling change to try next.
  The current ledger is `/home/imbaczek/proj/pg-ha-artifacts/test-timings.jsonl`.
- Inspect reporter failure markers during background runs as well as exceptions
  caught by the outer runner. Rove uses `×` for failed assertions, including
  errors caught inside a test. Check the terminal exit and failure counter before
  accepting the run. Only label a completed head passed after inspecting its result.
- Record the actual SBCL version and executable/core identity for long runs.
  Pin a matching executable, core, and contrib installation for new background
  jobs, and pass its launcher through `SBCL` for nested servers. An installation
  update can leave an existing parent on the older runtime while new children
  use the newer one. Compare performance under the same pinned runtime.
- The verification ceiling is eight concurrent Lisp images, including nested
  test servers and compiler images. Use private caches and data roots and follow
  the disk and bounded RAM workspace policy above.
  Count transient `control-client.lisp` processes too. A two-server native helper
  can use a third Lisp image for a control request. Reserve that capacity before
  overlapping batches, and check the actual descendant processes. A server count
  alone missed these clients and let one qualification run reach ten images.
  Count active children before adding jobs and check RAM capacity. Keep batches
  with shared live state serialized. A frozen run retains its recorded schedule
  and process limit.
- Run longer qualification batches in tracked background Lisp processes pinned
  to an immutable source tree with owned logs and private caches. Overlap them
  with reviews and independent work. Share a cache among sequential children
  using the same tree and read-time feature set. Keep Quicklisp-initialized and
  plain SBCL caches separate. Rove's `#+quicklisp` branches can embed
  `QUICKLISP-CLIENT` symbols in FASLs. Serialize batches that share a live image
  or write one cache. Existing process ownership, polling, and cleanup rules
  still apply.
- For repeated strict unit or physical runs on unchanged source, use
  `t/test-campaign.sh create`, `run CAMPAIGN unit|physical [head ...]`, and
  `close CAMPAIGN` as described in the README. Each run has a fresh Lisp image,
  private cache, and full identity and suite inventory gates. Strict compilation
  is fresh unless a verified same-campaign qualification is explicitly reused.
  Create a new campaign when the checkout revision, dirty source files or checked
  runtime settings change. First qualify the image and each desired target with
  successful serial runs. Independent jobs may then use `--parallel`, each in a
  separate launcher invocation; serial campaign and native work must not overlap
  them. Parallel jobs only read shared manifests and cache, and have private logs,
  caches and single-use job directories. Ensure fixture and port independence and
  count nested images against the eight-image ceiling. A selected physical run is
  not full physical coverage. The main test child retains the run, campaign and
  workspace leases if its coordinator dies; the strict compiler
  reacquires campaign and workspace leases. Campaigns default to disk under
  `TMPDIR` or `/tmp`. RAM-backed campaigns require an explicit RAM wrapper for
  each command. Preserve compact evidence and audit active
  processes before deleting retained campaign files. Full unit runs have used
  3.4–3.8 GiB; eight Lisp images is a ceiling, not a target.
- On unchanged source, keep the frozen campaign open and reuse its qualified
  parent FASLs. `--reuse-strict-compile` requires a successful fresh strict
  serial qualification for the same campaign, source, runtime, dependencies,
  and feature gates; every run still uses a fresh Lisp image.
- A measured pilot qualified the mocked-transport reseed heads
  `RESEED-ACTIVATION-LOCAL-MOVE-0-RECONCILES-EVERY-SYNC-CUT` and
  `RESEED-ACTIVATION-ADVANCES-OFFLINE-TO-ACTIVE-IN-EVERY-GEOMETRY` to overlap
  in private RAM jobs. Their fixtures use private TMPDIR/PID/GENSYM filesystem
  roots and process-local mock transport, without Lisp children or SQL listeners.
  Do not infer independence for other heads, suites, or shards from this result.
- When measuring scheduling gains, establish a serial baseline for each head
  with the same source, runtime, cache policy, and selection. Use one fresh image
  per head in both schedules. Check both per-head campaign receipts for the exact
  source and head, exit 0, strict reuse, and zero parent and strict-compiler FASL
  publications. Stagger launches at `TEST-STRICT-COMPILE-REUSED` (`STRICT-CAPTURE`
  marks only a fresh compiler). Reserve capacity for existing full-run, server,
  and control children within the eight-image ceiling. Budget private caches,
  fixture data, and logs against both tmpfs free space and host RAM, as well as
  checking available cores.

## Tests

- `./t/run-system-tests.sh unit|physical [--strict] [head ...]` runs direct
  ASDF Rove heads; retain `./t/run-unit-tests.sh` for its legacy cases. The
  runner uses a parent and compiler while loading, then a parent and the selected
  fixture's concurrent Lisp children. Reserve two for the profiled promotion
  selection; include other fixtures' child counts in their reservations. Strict
  compilation uses a private plain cache and must finish successfully before
  heads run. Its log and cache remain in the temporary work directory (under the
  owned RAM root with the wrapper) for archiving or cleanup. Parent phase CPU
  excludes the compiler; use external process-tree
  accounting for complete CPU comparisons. See the README Testing section for
  setup, seed and selection details.
- For native cold-publish shards, give each job a private RAM workspace and
  cache. Reserve three images per preparation until `COLD-PUBLISH-MATRIX-READY`;
  afterward a smoke single-fixture job needs one, while a full two-certificate
  job still needs three for later preparation. Keep all owned images within the
  eight-image ceiling and never start three preparation groups together. Check
  the printed cut inventories for complete coverage.

- CLOG fixtures that scope `*wal-storage-incarnation*` must also scope
  `*wal-fpw-state*`, `*wal-logical-policy*` and `*wal-logical-info*`.
  Isolated wraparound fixtures must scope `*recovery-reader-xids*` as well as
  active XIDs and
  snapshot domains.
- Synthetic WAL fixtures must match the current file length to the WAL end.
  Logical slot activation and publication fixtures must exercise a real ON
  tail rather than a fabricated policy. Use `uiop:temporary-directory` to
  honor the RAM wrapper's `TMPDIR`, rather than hardcoding `/tmp`.

```sh
./t/run-unit-tests.sh   # page/tuple/index/visibility checks
./t/psql-smoke.sh       # psql acceptance, diffed against t/psql-smoke.out
./t/unique-index-concurrency.sh # unique-index and relation-DDL races
./t/update-concurrency.sh # concurrent UPDATE chain and WHERE rechecks
./t/vacuum-update-concurrency.sh # ordinary VACUUM with same-page concurrent writers
./t/index-scan-regression.sh # indexed/SeqScan differential and DROP INDEX handoff
./t/index-lock-contention.sh # unrelated INSERT progress during duplicate-key scans
./t/index-build-contention.sh # detached build, relation gate, publication name race
./t/join-streaming.sh   # outer-join results and unordered LIMIT early stop
./t/join-ddl-concurrency.sh # atomic JOIN admission against concurrent DROP TABLE
./t/sort-arena.sh       # opt-in SBCL sort arenas, capacity errors, transaction recovery
./t/index-stress.sh     # repeated same-key updates (slow)
./t/hot-reload.sh       # SIGHUP reloads a running server
./t/control-repl.sh     # control REPL over TCP + Unix socket, reload, SQL intact
./t/swank.sh            # Swank preload, bind options, invalid/occupied ports
./t/shutdown.sh         # signals, shutdown modes, cancel/terminate admin functions
```

Each test boots its own throwaway server on its own SQL port, so they are safe to
run while a dev server is listening on 5433. The UPDATE concurrency, index scan,
index contention/build, JOIN, and shutdown tests also bind a local control REPL
at SQL port + 2000 for synchronization.

For the kernel OOM recovery test, agents and tmux sessions should use a private
delegated systemd service. From `src/lisp`:

```sh
systemd-run --user --wait --pipe --collect -p Delegate=memory \
  --working-directory="$PWD" --setenv=SBCL="${SBCL:-$(command -v sbcl)}" \
  "$PWD/t/spill-oom-cgroup.sh"
```

Require `spill-oom-cgroup: PASS` in the output; `SKIP` also exits zero and does
not verify recovery. Do not move unrelated processes out of a shared tmux or
agent cgroup to enable memory control. See the README's
[OOM test instructions](README.md#testing) for user-bus setup, memory headroom,
and overrides (pass these through `systemd-run --setenv=NAME=value`).

For a live debugger when a server-backed test fails, set `DEBUG_ON_FAILURE=1`:

```sh
DEBUG_ON_FAILURE=1 ./t/index-stress.sh
```

The test opens Swank on `SQL port + 1000` (6462 for the example). If an
assertion fails while the server is running, it prints the SQL port, Swank
port, PGDATA, and log path, then waits for Enter before cleanup. Set
`DEBUG_SWANK_PORT` to choose another Swank port. Run the test in a terminal or
tmux pane so the pause can wait while you attach with `M-x slime-connect`. If
the server has already exited, the test reports that there is no live listener
and cleans up without pausing.
The dedicated `t/swank.sh` test controls listener states itself and does not use
this mode.

## Conventions

- Match PostgreSQL's naming and directory shape; keep to the supported MVP
  subset rather than growing scope.
- Wire-protocol integers are big-endian; on-disk page integers are little-endian.
  Do not mix them.
- Lock order: acquire B-tree relation mutexes before the global write lock when
  an operation needs both; never wait for a B-tree mutex while holding the global
  write lock. The global write lock still precedes smgr/catalog locks.
- Preserve range cursor position and direction when detaching under an index
  read lease. When catalog revalidation replaces a scan that supplied ORDER BY,
  restore the sort or top-N operation before applying LIMIT.
- **Compatibility target:** the eventual, far-away goal is byte-for-byte,
  bug-for-bug compatibility with PostgreSQL. When in doubt, port the original
  behavior rather than inventing a simpler one. The MVP subset is a scope
  limit, not a license to diverge inside that scope.
- **Original C source:** implementers and reviewers must always consult the
  corresponding PostgreSQL C source and relevant C tests for backend behavior
  changes. Compare the Lisp behavior with those references and explain any
  deliberate differences.
- Project workflow: review each milestone with a subagent.
  Use `gpt-6.2-sol` for all Sol subagent work and `gpt-6.2-astra` for all
  Astra subagent work. Reuse review threads that already run the required model.
- After implementation, tests and code reviews are complete, give the affected
  modules, functions and structures a separate source documentation pass. Use
  the original C source as the style reference: readable, straightforward prose
  and simple language. Explain purpose and the assumptions, invariants, ownership
  or failure behavior that a reader needs. Have a gpt-6.1-terra subagent write
  that documentation pass, then have the primary agent review it separately.


### SBCL descriptor streams and global variables

- Some contexts bind `*pgdata*` to `/proc/self/fd/N/`; an exec child cannot
  use that path because the descriptor is close-on-exec. For a task-owned mount
  fixture, use the checked `physical-adoption-owner-directory` and pair its
  named path with the held descriptor. Production I/O stays descriptor-relative;
  do not weaken close-on-exec. A bind-mount fixture reloaded in the same owned
  Lisp image verified the new mount ID rejection.
- Keep offline metadata operations on a held root descriptor across create,
  rename, sync and readback. Rechecking an absolute pathname before an operation
  still leaves a replacement window. Two reseed regressions created a temporary
  or renamed entries in a substitute root after the last ownership check.
- Role checks that read their own journal need a raw, bounded reader under the
  held directory lock. Separate common root/lock checks and pure local evidence
  from role dispatch to keep that validation finite. Entry points still check
  the complete role before authorizing operations.
- Give owners containing saved attempts an opaque printer. A default structure
  printer includes bearer tokens and reversible connection credentials in its
  fields, even when the underlying frozen-profile object has its own printer.

- For an opaque old-tree inventory, track names independently of inode identity:
  hardlinked names can share an inode, and moving one changes their shared ctime.
  Keep nanosecond times for stability within a snapshot; use the intended
  rename-aware comparison across installation steps. Obtain entry metadata and
  mount ID from one descriptor-relative statx call so a swap cannot pair facts
  from different entries. Enforce entry/name limits during readdir, before
  collecting the full inventory or issuing every metadata read.

- Keep read-only image scopes separate from receive scopes. Both own duplicated
  root and child descriptors, but reopening an existing image must not create
  directories, sync them or grant the output API. Pair named workspace paths
  with their held descriptors before and after the operation. Compare statx
  mount IDs through the held directory descriptors when bind mounts matter.
- A backup manifest does not cover every metadata file. For an independent
  incoming copy, compare the six fixed metadata digests too; a syntactically
  valid changed HBA file otherwise passes policy validation. Recheck the saved
  source lease around copying and keep the result observational until a durable
  installation journal binds and revalidates it.

- On the local SBCL, `run-program :use-posix-spawn t` with its default NULL
  environment passes an empty environment. Regular exec inherits raw environment
  bytes; do not decode `posix-environ`, which can contain non-UTF-8 bytes.
- Libpq private option values are raw bytes; canonical hex preserves them
  losslessly and is not encryption. Do not print profiles or credentials. A
  canonical Unix socket host can change the `.pgpass` lookup key, so save the
  private `PQpass` value only when `PQconnectionUsedPassword` confirms its use.
  Child ownership assumes `run-program` returns normally; the project installs
  no status hooks, and an unrelated hook throwing before return is unsupported.
- Adding a missing key with `(setf (getf state ...))` can replace a plist's head.
  Mutating a function's local parameter does not install that head in its caller.
  Persistent-control helpers return a copied state after durable publication;
  callers explicitly install it. Test that returned phase/progress matches disk
  and that the input remains unchanged, including when publication fails.

- An anonymous stream created by `sb-sys:make-fd-stream` need not support
  `file-length`, even when its descriptor names a regular file. The stale-PID
  restart test exposed this distinction. Use `sb-posix:fstat` / `stat-size` for
  descriptor metadata, and exercise the reopen path as well as initial creation.
- Some SBCL runtime variables are global lexicals rather than dynamically bound
  specials. `sb-ext:*exit-hooks*` cannot be LET-bound in this SBCL. A task-owned
  isolated test may save and restore its value with `unwind-protect`; do not infer
  dynamic binding behavior from earmuff naming. Use REPL introspection/compiler
  diagnostics to verify the variable kind when a test binding is rejected.

### Startup and timeout debugging

- Special control dispatch requires literal arguments. A computed raw conninfo
  retarget goes through ordinary admission; schedule it on an owned worker and
  do not join that worker while holding admission.
- Lifecycle entrypoints use top-level special dispatch in the control REPL to
  bypass ordinary live admission. Wrapping retarget in `handler-case` loses that
  exemption and reports `requires own operation admission`. To assert an expected
  error, use unwrapped `control(..., expect_error=True)`; otherwise run an owned
  worker outside admission.
- Check postmaster encoding behavior against a running C server with a UTF-8
  data directory as well as `-C`: `cluster_name` clips raw SQL_ASCII bytes at
  63 before cleaning, unlike session `application_name`'s whole-character clip.
  When helper capacity is exhausted, inspect actual receiver, transition and
  cleanup owners in the task-owned control REPL before calling it a leak. Two
  slots proved insufficient when receiver and cleanup overlapped a transition.
- Inspect receiver and replay state through the owned control REPL when a stop
  unexpectedly poisons recovery. An intentional helper SIGKILL once surfaced as
  `08P01` and stopped replay too; explicit stop must be distinguished from an
  unsolicited helper EOF.
- Patroni's driver wrapper appends `-c search_path=pg_catalog` to connection
  options. Inspect the actual wrapper as well as ConnectionPool defaults. A
  startup setter can emit ParameterStatus through the backend stream even if
  its SQL response stream is discarded; suppress reports until authentication
  is complete. The private control REPL can instrument `write-message` in the
  owning server to distinguish discarded messages from actual wire output.
- Ordinary control evaluations hold live-operation admission. To test a closed
  reload gate, create a separate task-owned worker and use private file/semaphore
  barriers. Let the control client disconnect before releasing the worker to
  close admission; otherwise its `(quit)` can wait behind the gate it triggered.
- A control evaluation itself holds live-operation admission; directly requesting
  quiescence there errors `cannot reload from inside a live operation`. For a
  task-owned debug configuration transition that needs quiescence, schedule a
  separate owned worker, let the evaluation return, and poll its terminal status
  from later control calls. The worker must finish without needing another control
  call while the gate is closed, since those calls wait for admission. Never join
  that worker while holding admission.
  Restore the configuration and remove instrumentation afterwards. This allowed a
  temporary one-byte slot policy to prove creator disconnection, slot deletion
  and a witness `SELECT 1`, before restoring the policy and debug variables.
- Check the exact C interrupt handler before making cancellation more aggressive.
  Pinned `ProcessClientWriteInterrupt` handles only ProcDiePending, deliberately
  deferring statement timeout during blocked partial output. Unwinding an SBCL
  write and retrying a whole frame can duplicate bytes; adding an IO timeout is
  not a safe substitute for reviewing protocol buffering and C behavior.
- Restart the cl-mcp worker after backend structure layout changes. A replacement
  worker loses ASDF registrations as well as definitions; register the project's
  `.asd` and load the system before interpreting a missing-dependency result as
  a source or dependency regression.
- Repeated forced compilation can exhaust SBCL's immobile code space in a
  long-lived worker. When compilation reports that failure, tests whose system
  load fails have not run. After all owned operations are terminal, reset the
  worker, restore its ASDF registrations and private cache, and reload saved source
  before testing again. A fresh external process also needs dependency discovery:
  the worker's `cl-spec` registration does not configure a shell test runner.
