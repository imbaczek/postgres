/* PCRE2 JIT adapter for the warm regex benchmark. */
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct
{
	pcre2_code *code;
	pcre2_match_data *data;
} BenchmarkRegex;

const char *
bench_pcre_version(void)
{
	static char version[64];
	int			length = pcre2_config(PCRE2_CONFIG_VERSION, NULL);

	if (length <= 0 || (size_t) length > sizeof(version) ||
		pcre2_config(PCRE2_CONFIG_VERSION, version) <= 0)
		return "unknown";
	return version;
}

void
bench_pcre_free(BenchmarkRegex *regex)
{
	pcre2_match_data_free(regex->data);
	pcre2_code_free(regex->code);
	free(regex);
}

BenchmarkRegex *
bench_pcre_compile(const unsigned char *pattern, size_t length, int utf, int capture)
{
	int error;
	size_t offset;
	BenchmarkRegex *regex = calloc(1, sizeof(*regex));

	if (!regex)
		return NULL;
	regex->code = pcre2_compile(pattern, length, PCRE2_DOTALL | PCRE2_DOLLAR_ENDONLY |
								(utf ? PCRE2_UTF : 0), &error, &offset, NULL);
	if (!regex->code || pcre2_jit_compile(regex->code, PCRE2_JIT_COMPLETE) != 0)
	{
		bench_pcre_free(regex);
		return NULL;
	}
	regex->data = pcre2_match_data_create(capture ? 2 : 1, NULL);
	if (!regex->data)
	{
		bench_pcre_free(regex);
		return NULL;
	}
	return regex;
}

/*
 * The caller owns the concatenated subject, row offsets and two-word result
 * slots.  These pointers are borrowed for this call only.  Offsets returned
 * for the first capture are byte offsets relative to its row; the fixtures
 * use at most one capture.  A no-match leaves the second result word alone.
 * The compiled object owns match data reused across rows and repetitions.
 */
int
bench_pcre_exec(BenchmarkRegex *regex, const unsigned char *subject,
				const size_t *offsets, size_t rows, size_t repetitions,
				size_t *output, int capture)
{
	for (size_t repetition = 0; repetition < repetitions; repetition++)
	{
		for (size_t row = 0; row < rows; row++)
		{
			int status = pcre2_jit_match(regex->code, subject + offsets[row],
										 offsets[row + 1] - offsets[row], 0, 0,
										 regex->data, NULL);
			size_t *result = output + 2 * row;

			if (status < PCRE2_ERROR_NOMATCH)
				return status;
			if (status == PCRE2_ERROR_NOMATCH)
				result[0] = SIZE_MAX;
			else if (!capture)
				result[0] = 0;
			else
			{
				const size_t *spans = pcre2_get_ovector_pointer(regex->data);

				if (status < 2)
					return PCRE2_ERROR_UNSET;
				result[0] = spans[2];
				result[1] = spans[3];
			}
		}
	}
	return 0;
}
