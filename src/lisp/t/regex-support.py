"""Exercise the standalone PostgreSQL regex library built by build-regex-support.sh."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes
from threading import Event


WORD = ctypes.c_uint32
CANCEL = ctypes.CFUNCTYPE(ctypes.c_int)


def open_matcher(path, symbol="pg_lisp_regex_match"):
    match = getattr(ctypes.CDLL(path), symbol)
    match.argtypes = (ctypes.POINTER(WORD), ctypes.c_size_t, ctypes.POINTER(WORD), ctypes.c_size_t,
                      ctypes.c_void_p, ctypes.c_size_t, CANCEL)
    match.restype = ctypes.c_int

    def run(pattern, text, cancelled=None):
        pattern_words = (WORD * len(pattern))(*map(ord, pattern))
        text_words = (WORD * len(text))(*map(ord, text))
        error = ctypes.create_string_buffer(256)
        callback = CANCEL(cancelled) if cancelled is not None else CANCEL()
        status = match(pattern_words, len(pattern_words), text_words, len(text_words),
                       error, len(error), callback)
        return status, error.value.decode()

    return run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library")
    args = parser.parse_args()
    match = open_matcher(args.library)
    match_icase = open_matcher(args.library, "pg_lisp_regex_match_icase")
    assert match_icase("^word$", "WORD") == (0, "")
    assert match_icase("(?c)^word$", "WORD") == (1, "")

    cases = (
        ("^(p13_client_fixture)$", "p13_client_fixture", 0),
        ("(?<=f)oo", "foo", 0),
        (r"(.)\1", "book", 0),
        (r"\mword\M", "word!", 0),
        ("^.$", "🦉", 0),
        ("[[:alpha:]]", "é", 1),
    )
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda case: match(*case[:2]), cases * 16))
    assert results == [(status, "") for _, _, status in cases] * 16
    status, error = match("[z-a]", "test")
    assert status > 1 and error

    for _ in range(32):
        polls = 0

        def cancel_inside_engine():
            nonlocal polls
            polls += 1
            return polls > 1

        assert match("(a|b|c|d)" * 320, "abcd", cancel_inside_engine) == (-1, "")
        assert polls >= 2
        assert match("a", "a") == (0, "")

    in_engine = Event()
    release = Event()
    polls = 0

    def hold_engine():
        nonlocal polls
        polls += 1
        if polls == 1:
            return False
        in_engine.set()
        release.wait(timeout=5)
        return True

    with ThreadPoolExecutor(max_workers=1) as pool:
        owner = pool.submit(match, "(a|b|c|d)" * 320, "abcd", hold_engine)
        try:
            assert in_engine.wait(timeout=5)
            waiter_polls = 0

            def cancel_while_waiting():
                nonlocal waiter_polls
                waiter_polls += 1
                return waiter_polls > 1

            assert match_icase("a", "A", cancel_while_waiting) == (-1, "")
            assert waiter_polls >= 2
        finally:
            release.set()
        assert owner.result(timeout=5) == (-1, "")
    assert match("a", "a") == (0, "")
    assert match_icase("a", "A") == (0, "")


if __name__ == "__main__":
    main()
