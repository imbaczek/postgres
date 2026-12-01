/* Standalone runtime for PostgreSQL's Spencer regex engine in pg-lisp. */
#include "postgres.h"

#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <stddef.h>
#include <time.h>

#include "catalog/pg_collation_d.h"
#include "mb/pg_wchar.h"
#include "miscadmin.h"
#include "regex/regex.h"
#include "utils/pg_locale.h"

#define PG_LISP_REGEX_CANCELLED (-1)
#define PG_LISP_REGEX_RUNTIME_ERROR (-2)
#define PG_LISP_REGEX_MEMORY_LIMIT (128 * 1024 * 1024)
#define PG_LISP_REGEX_STACK_LIMIT (128 * 1024)

typedef union allocation Allocation;

union allocation
{
	max_align_t align;
	struct
	{
		Allocation *previous;
		Allocation *next;
		size_t		bytes;
	}			header;
};

typedef struct RegexCall
{
	jmp_buf		unwind;
	Allocation *allocations;
	size_t		allocated;
	uintptr_t	stack_base;
	unsigned int polls;
	int			(*cancelled) (void);
} RegexCall;

static _Thread_local RegexCall *active_call;
static pthread_mutex_t regex_lock = PTHREAD_MUTEX_INITIALIZER;
static struct pg_locale_struct c_locale = {.ctype_is_c = true, .deterministic = true};

/* CHECK_FOR_INTERRUPTS enters our per-thread polling hook. */
volatile sig_atomic_t InterruptPending = 1;

void
ProcessInterrupts(void)
{
	RegexCall  *call = active_call;

	if (call->cancelled && (++call->polls & 1023) == 0 && call->cancelled())
		longjmp(call->unwind, -PG_LISP_REGEX_CANCELLED);
}

bool
stack_is_too_deep(void)
{
#ifdef HAVE__BUILTIN_FRAME_ADDRESS
	uintptr_t	address = (uintptr_t) __builtin_frame_address(0);
#else
	char		marker;
	uintptr_t	address = (uintptr_t) &marker;
#endif
	uintptr_t	base = active_call->stack_base;

	return (address > base ? address - base : base - address) > PG_LISP_REGEX_STACK_LIMIT;
}

void *
palloc_extended(Size size, int flags)
{
	RegexCall  *call = active_call;
	Allocation *allocation;

	(void) flags;
	if (size > PG_LISP_REGEX_MEMORY_LIMIT - call->allocated ||
		sizeof(*allocation) > PG_LISP_REGEX_MEMORY_LIMIT - call->allocated - size)
		return NULL;
	allocation = malloc(sizeof(*allocation) + size);
	if (allocation == NULL)
		return NULL;
	allocation->header.previous = NULL;
	allocation->header.next = call->allocations;
	allocation->header.bytes = size;
	if (call->allocations)
		call->allocations->header.previous = allocation;
	call->allocations = allocation;
	call->allocated += sizeof(*allocation) + size;
	return allocation + 1;
}

void
pfree(void *pointer)
{
	RegexCall  *call = active_call;
	Allocation *allocation = (Allocation *) pointer - 1;

	if (allocation->header.previous)
		allocation->header.previous->header.next = allocation->header.next;
	else
		call->allocations = allocation->header.next;
	if (allocation->header.next)
		allocation->header.next->header.previous = allocation->header.previous;
	call->allocated -= sizeof(*allocation) + allocation->header.bytes;
	free(allocation);
}

void *
repalloc_extended(void *pointer, Size size, int flags)
{
	RegexCall  *call = active_call;
	Allocation *old;
	Allocation *allocation;
	size_t		available;

	(void) flags;
	if (pointer == NULL)
		return palloc_extended(size, flags);
	old = (Allocation *) pointer - 1;
	available = PG_LISP_REGEX_MEMORY_LIMIT - call->allocated + old->header.bytes;
	if (size > available)
		return NULL;
	available -= size;
	allocation = realloc(old, sizeof(*allocation) + size);
	if (allocation == NULL)
		return NULL;
	if (allocation->header.previous)
		allocation->header.previous->header.next = allocation;
	else
		call->allocations = allocation;
	if (allocation->header.next)
		allocation->header.next->header.previous = allocation;
	allocation->header.bytes = size;
	call->allocated = PG_LISP_REGEX_MEMORY_LIMIT - available;
	return allocation + 1;
}

void *
palloc_mul_extended(Size width, Size count, int flags)
{
	return width && count > SIZE_MAX / width ? NULL : palloc_extended(width * count, flags);
}

void *
repalloc_mul_extended(void *pointer, Size width, Size count, int flags)
{
	return width && count > SIZE_MAX / width ? NULL : repalloc_extended(pointer, width * count, flags);
}

int
GetDatabaseEncoding(void)
{
	return PG_UTF8;
}

pg_locale_t
pg_newlocale_from_collation(Oid collation)
{
	(void) collation;
	return &c_locale;
}

/*
 * The entry point supplies a fixed, valid deterministic collation. Handle an
 * unexpected backend diagnostic without unwinding across the foreign caller.
 */
bool
errstart_cold(int level, const char *domain)
{
	(void) level;
	(void) domain;
	longjmp(active_call->unwind, -PG_LISP_REGEX_RUNTIME_ERROR);
}

bool
errstart(int level, const char *domain)
{
	return errstart_cold(level, domain);
}

pg_noreturn void
ExceptionalCondition(const char *condition, const char *file, int line)
{
	(void) condition;
	(void) file;
	(void) line;
	longjmp(active_call->unwind, -PG_LISP_REGEX_RUNTIME_ERROR);
}

void
errfinish(const char *file, int line, const char *function)
{
	(void) file;
	(void) line;
	(void) function;
	longjmp(active_call->unwind, -PG_LISP_REGEX_RUNTIME_ERROR);
}

int
errcode(int code)
{
	return code;
}

int
errmsg(const char *format,...)
{
	(void) format;
	return 0;
}

int
errhint(const char *format,...)
{
	(void) format;
	return 0;
}

static int
lock_regex(int (*cancelled) (void))
{
	const struct timespec pause = {.tv_nsec = 1000000};

	for (;;)
	{
		int status = pthread_mutex_trylock(&regex_lock);

		if (status == 0)
			return REG_OKAY;
		if (status != EBUSY)
			return PG_LISP_REGEX_RUNTIME_ERROR;
		if (cancelled && cancelled())
			return PG_LISP_REGEX_CANCELLED;
		nanosleep(&pause, NULL);
	}
}

static int
match_regex(RegexCall *call, const pg_wchar *pattern, size_t pattern_len,
			const pg_wchar *text, size_t text_len, size_t *span, int flags,
			size_t executions)
{
	regex_t		re;
	int			status;

	switch (setjmp(call->unwind))
	{
		case 0:
			break;
		case -PG_LISP_REGEX_CANCELLED:
			return PG_LISP_REGEX_CANCELLED;
		default:
			return PG_LISP_REGEX_RUNTIME_ERROR;
	}
	status = pg_regcomp(&re, pattern, pattern_len, flags, C_COLLATION_OID);
	if (status == REG_OKAY)
	{
		regmatch_t matches[2];

		for (size_t i = 0; i < executions; i++)
		{
			status = pg_regexec(&re, text, text_len, 0, NULL,
								span ? lengthof(matches) : 0, span ? matches : NULL, 0);
			if (span && status == REG_OKAY)
			{
				regmatch_t match = matches[re.re_nsub > 0 ? 1 : 0];

				if (match.rm_so < 0 || match.rm_eo < 0)
					status = REG_NOMATCH;
				else
				{
					span[0] = match.rm_so;
					span[1] = match.rm_eo;
				}
			}
			if (status != REG_OKAY && status != REG_NOMATCH)
				break;
		}
		pg_regfree(&re);
	}
	return status;
}

/* CANCELLED may return nonzero but must not unwind through this C call. */
static int
run_regex(const pg_wchar *pattern, size_t pattern_len,
		  const pg_wchar *text, size_t text_len, size_t *span, int flags,
		  char *error, size_t error_size, int (*cancelled) (void),
		  size_t executions)
{
	RegexCall	call = {.cancelled = cancelled};
	int			status;

	if (active_call)
		return PG_LISP_REGEX_RUNTIME_ERROR;
	if (cancelled && cancelled())
		return PG_LISP_REGEX_CANCELLED;
	status = lock_regex(cancelled);
	if (status != REG_OKAY)
		return status;
#ifdef HAVE__BUILTIN_FRAME_ADDRESS
	call.stack_base = (uintptr_t) __builtin_frame_address(0);
#else
	call.stack_base = (uintptr_t) &call;
#endif
	active_call = &call;
	status = match_regex(&call, pattern, pattern_len, text, text_len, span, flags, executions);
	while (call.allocations)
		pfree(call.allocations + 1);
	active_call = NULL;
	pthread_mutex_unlock(&regex_lock);
	if (status > REG_NOMATCH && error_size)
		pg_regerror(status, NULL, error, error_size);
	return status;
}

__attribute__((visibility("default"))) int
pg_lisp_regex_match(const pg_wchar *pattern, size_t pattern_len,
					const pg_wchar *text, size_t text_len,
					char *error, size_t error_size, int (*cancelled) (void))
{
	return run_regex(pattern, pattern_len, text, text_len, NULL, REG_ADVANCED,
					 error, error_size, cancelled, 1);
}

__attribute__((visibility("default"))) int
pg_lisp_regex_match_icase(const pg_wchar *pattern, size_t pattern_len,
						 const pg_wchar *text, size_t text_len,
						 char *error, size_t error_size, int (*cancelled) (void))
{
	return run_regex(pattern, pattern_len, text, text_len, NULL,
					 REG_ADVANCED | REG_ICASE, error, error_size, cancelled, 1);
}

/* Return half-open character offsets for the first capture, or the whole match. */
__attribute__((visibility("default"))) int
pg_lisp_regex_substring(const pg_wchar *pattern, size_t pattern_len,
						const pg_wchar *text, size_t text_len, size_t *span,
						char *error, size_t error_size, int (*cancelled) (void))
{
	return run_regex(pattern, pattern_len, text, text_len, span, REG_ADVANCED,
					 error, error_size, cancelled, 1);
}


/* Benchmark the cached C engine with one compilation and no per-call FFI. */
__attribute__((visibility("default"))) int
pg_lisp_regex_repeat(const pg_wchar *pattern, size_t pattern_len,
					 const pg_wchar *text, size_t text_len, size_t *span,
					 size_t executions)
{
	if (executions == 0)
		return PG_LISP_REGEX_RUNTIME_ERROR;
	return run_regex(pattern, pattern_len, text, text_len, span, REG_ADVANCED,
					 NULL, 0, NULL, executions);
}
