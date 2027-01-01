"""Keep failed CLOG debt until fail-stop, then recover its flushed commit."""
from pathlib import Path
import re
import runpy
import signal
import time


api = runpy.run_path(str(Path(__file__).with_name('synchronous-ddl.py')))
OwnedLisp, Connection, expect_closed = api['OwnedLisp'], api['Connection'], api['expect_closed']
writer_controls = runpy.run_path(str(Path(__file__).with_name('wal-writer-control.py')))
OwnedLisp = writer_controls['paused_writer_server'](OwnedLisp)


def install_failure(server, pid, after_write):
    write = ('(funcall *clog-failure-write* xid status :fsync fsync) ' if after_write else '')
    server.control(
        '(defvar *clog-failure-write* (symbol-function \'clog-write-status-under-lock)) '
        '(defvar *clog-failure-stop* (symbol-function \'wal-fail-stop)) '
        '(defvar *clog-failure-xid* nil) (defvar *clog-failure-tag* nil) '
        '(defvar *clog-failure-paused* nil)')
    server.control(
        '(setf (symbol-function \'clog-write-status-under-lock) '
        '(lambda (xid status &key fsync) '
        f'(if (and *backend* (= (backend-pid *backend*) {pid}) (= status +clog-committed+)) '
        '(progn (setf *clog-failure-xid* xid '
        '*clog-failure-tag* (clog-commit-completion-tag '
        '(gethash (xid32-of xid) *clog-pending-commits*))) '
        f'{write}(error "injected pending CLOG write failure")) '
        '(funcall *clog-failure-write* xid status :fsync fsync))) '
        '(symbol-function \'wal-fail-stop) (lambda (condition) '
        f'(when (and *backend* (= (backend-pid *backend*) {pid}) (not *clog-failure-paused*)) '
        '(assert (not (sb-thread:holding-mutex-p *wal-lock*))) '
        '(assert (not (sb-thread:holding-mutex-p *clog-lock*))) '
        '(setf *clog-failure-paused* t) '
        '(let ((deadline (+ (get-internal-real-time) (* 15 internal-time-units-per-second)))) '
        f'(loop until (probe-file #p"{server.root / "continue"}") '
        'do (when (>= (get-internal-real-time) deadline) (error "CLOG failure release timeout")) '
        '(sleep 0.01)))) (funcall *clog-failure-stop* condition)))')


def run_case(after_write):
    server = OwnedLisp()
    actor = witness = None
    try:
        server.start()
        witness = Connection(server.port)
        witness.query('CREATE TABLE pending_clog_rows (id int PRIMARY KEY)')
        actor = Connection(server.port)
        pid = int(actor.query('SELECT pg_backend_pid()')[0][0])
        install_failure(server, pid, after_write)
        actor.send(b'Q', b'INSERT INTO pending_clog_rows VALUES (1)\0')
        deadline = time.monotonic() + 10
        while ':PAUSED T' not in server.control('(list :paused *clog-failure-paused*)'):
            assert server.process.poll() is None, 'server exited before debt inspection'
            assert time.monotonic() < deadline, 'CLOG failure boundary was not reached'
            time.sleep(0.02)
        server.control(
            '(assert *wal-poisoned*) '
            '(assert (= +clog-committed+ (clog-get *clog-failure-xid*))) '
            '(sb-thread:with-mutex (*wal-lock*) (sb-thread:with-mutex (*clog-lock*) '
            '(assert (eq *clog-failure-tag* '
            '(clog-commit-completion-tag '
            '(gethash (xid32-of *clog-failure-xid*) *clog-pending-commits*)))) '
            '(assert (eq *wal-storage-incarnation* (clog-commit-tag-incarnation *clog-failure-tag*))) '
            '(assert (= *wal-insert-timeline* (clog-commit-tag-timeline *clog-failure-tag*))) '
            '(assert (<= (clog-commit-tag-terminal-end *clog-failure-tag*) *wal-durable-lsn*)) '
            f'(assert (= {1 if after_write else 0} '
            '(clog-read-status-under-lock *clog-failure-xid*)))))')
        (server.root / 'continue').touch()
        expect_closed(actor)
        actor.close()
        actor = None
        server.process.wait(timeout=15)
        witness.close()
        witness = None
        server.stop()
        server.start()
        witness = Connection(server.port)
        assert witness.query('SELECT id FROM pending_clog_rows') == [['1']]
        server.control('(assert (not *wal-poisoned*)) '
                       '(sb-thread:with-mutex (*clog-lock*) '
                       '(assert (zerop (hash-table-count *clog-pending-commits*))))')
        print(f'pending-clog: after_write={after_write} retained debt, closed output and recovered commit PASS',
              flush=True)
    finally:
        (server.root / 'continue').touch()
        if actor is not None:
            actor.close()
        if witness is not None:
            witness.close()
        server.stop()
        print(f'artifacts: {server.root}', flush=True)


def run_crash_case():
    server = OwnedLisp()
    actor = witness = None
    try:
        server.start()
        witness = Connection(server.port)
        witness.query('CREATE TABLE pending_clog_rows (id int PRIMARY KEY)')
        actor = Connection(server.port)
        pid = int(actor.query('SELECT pg_backend_pid()')[0][0])
        server.control('(defvar *clog-crash-pause* (symbol-function \'wal-test-pause)) '
                       '(defvar *clog-crash-tag* nil) (defvar *clog-crash-xid* nil)')
        server.control(
            '(setf (symbol-function \'wal-test-pause) '
            '(lambda (point) '
            f'(when (and (eq point :after-wal-flush) *backend* (= (backend-pid *backend*) {pid})) '
            '(assert (sb-thread:holding-mutex-p *wal-lock*)) '
            '(setf *clog-crash-xid* (backend-xid *backend*) '
            '*clog-crash-tag* (clog-commit-completion-tag '
            '(gethash (xid32-of *clog-crash-xid*) *clog-pending-commits*))) '
            '(let ((deadline (+ (get-internal-real-time) (* 15 internal-time-units-per-second)))) '
            f'(loop until (probe-file #p"{server.root / "continue"}") '
            'do (when (>= (get-internal-real-time) deadline) (error "CLOG crash release timeout")) '
            '(sleep 0.01)))) (funcall *clog-crash-pause* point)))')
        actor.send(b'Q', b'INSERT INTO pending_clog_rows VALUES (1)\0')
        deadline = time.monotonic() + 10
        while ':STAGED T' not in server.control('(list :staged (not (null *clog-crash-tag*)))'):
            assert server.process.poll() is None, 'server exited before staged crash boundary'
            assert time.monotonic() < deadline, 'CLOG stage boundary was not reached'
            time.sleep(0.02)
        # The backend intentionally owns WAL here. Inspection takes only CLOG.
        server.control(
            '(assert (not *wal-poisoned*)) '
            '(assert (= +clog-in-progress+ (clog-get *clog-crash-xid*))) '
            '(sb-thread:with-mutex (*clog-lock*) '
            '(assert (eq *clog-crash-tag* (clog-commit-completion-tag '
            '(gethash (xid32-of *clog-crash-xid*) *clog-pending-commits*)))) '
            '(assert (<= (clog-commit-tag-terminal-end *clog-crash-tag*) *wal-durable-lsn*)) '
            '(assert (= +clog-in-progress+ (clog-read-status-under-lock *clog-crash-xid*))))')
        process = server.process
        server.stop(immediate=True)
        assert process.returncode == -signal.SIGKILL, process.returncode
        expect_closed(actor)
        actor.close()
        actor = None
        witness.close()
        witness = None
        server.start()
        witness = Connection(server.port)
        assert witness.query('SELECT id FROM pending_clog_rows') == [['1']]
        server.control('(assert (not *wal-poisoned*)) '
                       '(sb-thread:with-mutex (*clog-lock*) '
                       '(assert (zerop (hash-table-count *clog-pending-commits*))))')
        print('pending-clog: SIGKILL before CLOG completion recovered the flushed commit PASS', flush=True)
    finally:
        (server.root / 'continue').touch()
        if actor is not None:
            actor.close()
        if witness is not None:
            witness.close()
        server.stop()
        print(f'artifacts: {server.root}', flush=True)


def run_reset_crash_case(after_install=False):
    server = OwnedLisp()
    witness = None
    try:
        server.start()
        witness = Connection(server.port)
        witness.query('CREATE TABLE reset_clog_rows (id int PRIMARY KEY)')
        witness.query('INSERT INTO reset_clog_rows VALUES (1)')
        witness.query('CHECKPOINT')
        output = server.control(
            '(defvar *clog-reset-old-xid* (1- *next-xid*)) '
            '(assert (= +clog-committed+ (clog-get *clog-reset-old-xid*))) '
            '(assert (null *active-xids*)) '
            '(vacuum-all-relations-for-xid-wraparound *next-xid* :fsync-function #\'smgr-fsync) '
            '(list :reset-xid *clog-reset-old-xid*)')
        match = re.search(r':RESET-XID\s+(\d+)', output)
        assert match, output
        old_xid = int(match.group(1))
        assert witness.query('SELECT id FROM reset_clog_rows') == [['1']]
        install_reset = "(funcall *clog-reset-file* sync directory-sync epoch-plan)"
        before_pause = install_reset if after_install else "(values)"
        after_pause = "(values)" if after_install else install_reset
        server.control(
            '(defvar *clog-reset-file* (symbol-function \'clog-reset-file-under-wal-lock)) '
            '(defvar *clog-reset-boundary* nil) (defvar *clog-reset-error* nil) '
            '(setf (symbol-function \'clog-reset-file-under-wal-lock) '
            '(lambda (sync directory-sync &optional epoch-plan) '
            '(assert (sb-thread:holding-mutex-p *wal-lock*)) '
            '(assert (clog-reset-epoch-plan-p epoch-plan)) '
            f'{before_pause} '
            '(setf *clog-reset-boundary* *wal-durable-lsn*) '
            '(let ((deadline (+ (get-internal-real-time) (* 15 internal-time-units-per-second)))) '
            f'(loop until (probe-file #p"{server.root / "continue"}") '
            'do (when (>= (get-internal-real-time) deadline) (error "CLOG reset release timeout")) '
            '(sleep 0.01))) '
            f'{after_pause})) '
            '(defvar *clog-reset-worker* '
            '(sb-thread:make-thread '
            '(lambda () (handler-case (with-live-operation (clog-reset)) '
            '(error (condition) (setf *clog-reset-error* (princ-to-string condition))))) '
            ':name "owned CLOG reset crash boundary"))')
        deadline = time.monotonic() + 10
        while ':PAUSED T' not in server.control(
                '(assert (null *clog-reset-error*)) (list :paused (not (null *clog-reset-boundary*)))'):
            assert server.process.poll() is None, 'server exited before reset crash boundary'
            assert time.monotonic() < deadline, 'CLOG reset boundary was not reached'
            time.sleep(0.02)
        server.control(
            '(assert (not *wal-poisoned*)) '
            '(assert (= *clog-reset-boundary* *wal-durable-lsn*)) '
            f'(assert (= {"+clog-in-progress+" if after_install else "+clog-committed+"} '
            f'(clog-get {old_xid})))')
        if after_install:
            assert (server.data / 'pg_xact').stat().st_size == 0
        process = server.process
        server.stop(immediate=True)
        assert process.returncode == -signal.SIGKILL, process.returncode
        witness.close()
        witness = None
        server.start()
        witness = Connection(server.port)
        assert witness.query('SELECT id FROM reset_clog_rows') == [['1']]
        server.control(
            '(assert (not *wal-poisoned*)) '
            f'(assert (= +clog-in-progress+ (clog-get {old_xid}))) '
            '(sb-thread:with-mutex (*clog-lock*) '
            '(assert (zerop (hash-table-count *clog-pending-commits*))))')
        boundary = "file replacement" if after_install else "reset WAL flush"
        print(f'pending-clog: SIGKILL after {boundary} recovered CLOG replacement PASS', flush=True)
    finally:
        (server.root / 'continue').touch()
        if witness is not None:
            witness.close()
        server.stop()
        print(f'artifacts: {server.root}', flush=True)


def run_invalid_reset_case(mismatched):
    """A failed redo must leave the missing checkpoint statuses detectable."""
    server = OwnedLisp()
    try:
        server.start()
        connection = Connection(server.port)
        try:
            connection.query("CREATE TABLE before_reset (id int)")
            connection.query("INSERT INTO before_reset VALUES (1)")
            connection.query("CHECKPOINT")
            connection.query("INSERT INTO before_reset VALUES (2)")
        finally:
            connection.close()
        # A checksummed reset with inconsistent copies, or a terminal with
        # matching copies but no opening marker. Both follow a valid commit.
        marker = '(wal-append-batch-start)' if mismatched else ''
        boundary = '(1+ *next-xid*)' if mismatched else '*next-xid*'
        server.control(
            '(assert (plusp (getf *wal-control-metadata* :checkpoint-clog-bytes))) '
            '(sb-thread:with-mutex (*wal-lock*) '
            "(let ((payload (make-array 8 :element-type '(unsigned-byte 8)))) "
            f'(wal-set-u64 payload 0 {boundary}) {marker} '
            '(wal-append-record +wal-record-clog-reset+ *next-xid* payload) (wal-flush)))')
        server.stop(immediate=True)
        status = server.data / 'pg_xact'
        assert status.stat().st_size > 0
        status.write_bytes(b'')
        expected = 'invalid WAL CLOG reset boundary' if mismatched else 'outside a batch'
        for attempt in range(2):
            log = server.root / 'server.log'
            offset = log.stat().st_size
            try:
                server.start()
            except RuntimeError:
                tail = log.read_bytes()[offset:].decode(errors='replace')
                assert expected in tail, tail[-1200:]
            else:
                raise AssertionError('short pg_xact admitted with invalid reset WAL')
            finally:
                server.stop(immediate=True)
            assert status.stat().st_size == 0, (mismatched, attempt, status.stat().st_size)
        print(f'pending-clog: repeated startup refused {expected} without filling pg_xact PASS',
              flush=True)
    finally:
        server.stop(immediate=True)
        print(f'artifacts: {server.root}', flush=True)


def run_ambiguous_feedback_checkpoint_case(reset_before_checkpoint):
    server = OwnedLisp()
    try:
        server.start()
        connection = Connection(server.port)
        try:
            connection.query("SELECT pg_create_physical_replication_slot('old_feedback')")
        finally:
            connection.close()
        server.control(
            '(sb-thread:with-mutex (*xid-lock*) '
            '(setf *next-xid* (+ +xid-cycle+ +first-normal-xid+) *xid-batch-end* *next-xid*) '
            '(save-next-xid))')
        if reset_before_checkpoint:
            server.control('(complete-xid-wraparound)')
        server.control(
            '(sb-thread:with-mutex (*wal-lock*) '
            '(let* ((slot (gethash "old_feedback" *wal-replication-slots*)) '
            '(candidate (wal-copy-replication-slot-with-profile slot))) '
            '(setf (physical-slot-horizons candidate) (list nil (1- +xid-cycle+))) '
            '(wal-save-replication-slot candidate) '
            '(setf (physical-slot-horizons slot) (physical-slot-horizons candidate)))) '
            '(wal-checkpoint-core)')
        server.stop(immediate=True)
        try:
            server.start()
        except RuntimeError:
            assert 'cannot verify retained physical feedback' in (server.root / 'server.log').read_text()
        else:
            raise AssertionError('cold primary admitted an ambiguous old feedback horizon')
        print(f'pending-clog: cold start refuses ambiguous checkpoint feedback '
              f'(reset={reset_before_checkpoint}) PASS', flush=True)
    finally:
        server.stop()
        print(f'artifacts: {server.root}', flush=True)


def run_cross_thread_completion_case():
    server = OwnedLisp()
    actor = witness = None
    try:
        server.start()
        actor = Connection(server.port)
        witness = Connection(server.port)
        actor.query('CREATE TABLE queued_clog_rows (id int PRIMARY KEY)')
        server.control('(setf *wal-dirty-resident-limit-pages* 0 *wal-transaction-spool-memory-bytes* 0 *logical-capture-memory-bytes* 0)')
        actor.query('BEGIN')
        actor.query('INSERT INTO queued_clog_rows VALUES (1)')
        pid = int(actor.query('SELECT pg_backend_pid()')[0][0])
        # Admit real SQL pages with the production primitive. This private operation
        # supplies no acceptance receipt and does not expose asynchronous COMMIT.
        server.control(
            '(defvar *queued-clog-backend* nil) (defvar *queued-clog-owner* nil) '
            '(defvar *queued-clog-end* nil) (defvar *queued-clog-creator* nil) '
            '(defvar *queued-clog-worker* nil) (defvar *queued-clog-error* nil)')
        server.control(
            '(progn '
            f'(setf *queued-clog-backend* (lookup-backend {pid}) '
            '*queued-clog-creator* sb-thread:*current-thread*) '
            '(with-live-operation (let ((*backend* *queued-clog-backend*)) '
            '(with-wal-publication-fence (begin) (begin) '
            '(multiple-value-setq (*queued-clog-owner* *queued-clog-end*) '
            '(wal-admit-transaction-under-lock (backend-xid *backend*) nil))))) (values))')
        server.control(
            '(with-wal-critical '
            '(assert (eq *queued-clog-owner* *wal-pending-page-publication*)) '
            '(assert (= +clog-in-progress+ (clog-get (backend-xid *queued-clog-backend*)))) '
            '(assert (< *wal-durable-lsn* *queued-clog-end*)) '
            '(assert (not (logical-spool-closed-p (wal-page-publication-spool *queued-clog-owner*)))))')
        assert witness.query('SELECT id FROM queued_clog_rows') == []
        server.control(
            '(progn (setf *queued-clog-worker* '
            '(sb-thread:make-thread '
            '(lambda () (let ((*backend* nil)) '
            '(handler-case '
            '(progn (assert (not (eq sb-thread:*current-thread* *queued-clog-creator*))) '
            '(with-live-operation (with-wal-critical (wal-settle-page-publications-under-lock)))) '
            '(error (condition) (setf *queued-clog-error* (princ-to-string condition)))))) '
            ':name "owned cross-thread CLOG completion")) (values))')
        deadline = time.monotonic() + 15
        while ':DONE T' not in server.control(
                '(list :done (not (sb-thread:thread-alive-p *queued-clog-worker*)))'):
            assert server.process.poll() is None, 'server exited during cross-thread completion'
            assert time.monotonic() < deadline, 'CLOG completion worker did not finish'
            time.sleep(0.02)
        server.control(
            '(progn (sb-thread:join-thread *queued-clog-worker*) '
            '(assert (null *queued-clog-error*)) '
            '(with-wal-critical '
            '(assert (null *wal-pending-page-publication*)) '
            '(assert (eq :released (wal-page-publication-state *queued-clog-owner*))) '
            '(assert (eq :materialized (clog-commit-completion-state '
            '(wal-page-publication-completion *queued-clog-owner*)))) '
            '(assert (logical-spool-closed-p (wal-page-publication-spool *queued-clog-owner*))) '
            '(clog-require-no-pending-commits)) '
            '(finish-committed-transaction *queued-clog-backend* (backend-xid *queued-clog-backend*)) '
            '(values))')
        assert witness.query('SELECT id FROM queued_clog_rows') == [['1']]
        actor.close()
        actor = None
        witness.close()
        witness = None
        server.stop()
        server.start()
        witness = Connection(server.port)
        assert witness.query('SELECT id FROM queued_clog_rows') == [['1']]
        print('pending-clog: another thread completed production-admitted SQL pages and CLOG PASS', flush=True)
    finally:
        if actor is not None:
            actor.close()
        if witness is not None:
            witness.close()
        server.stop(immediate=True)
        print(f'artifacts: {server.root}', flush=True)


if __name__ == '__main__':
    for after_write in (False, True):
        run_case(after_write)
    run_crash_case()
    for after_install in (False, True):
        run_reset_crash_case(after_install)
    for mismatched in (False, True):
        run_invalid_reset_case(mismatched)
    for reset_before_checkpoint in (False, True):
        run_ambiguous_feedback_checkpoint_case(reset_before_checkpoint)
    run_cross_thread_completion_case()
