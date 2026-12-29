/*
 * Options that Windows does not have, or does not have as iperf3 uses them, and
 * what a server says about a client that asks for them.
 */
#include "iperf_config.h"

#include <getopt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "iperf.h"
#include "iperf_api.h"

/*
 * The options that this exe never has. iperf_parse_arguments() leaves some of
 * them out of its table here, so they are described in full.
 */
static const struct {
    struct option option;
    const char *name;
} never[] = {
    {{"sctp", no_argument, NULL, OPT_SCTP}, "--sctp"},
    {{"xbind", required_argument, NULL, 'X'}, "-X (--xbind)"},
    {{"nstreams", required_argument, NULL, OPT_NUMSTREAMS}, "--nstreams"},
    {{"mptcp", no_argument, NULL, 'm'}, "-m (--mptcp)"},
    {{"flowlabel", required_argument, NULL, 'L'}, "-L (--flowlabel)"},
    {{"no-fq-socket-pacing", no_argument, NULL, OPT_NO_FQ_SOCKET_PACING}, "--no-fq-socket-pacing"},
};
#define NEVER ((int) (sizeof(never) / sizeof(never[0])))

static const char *refused;     /* the option that was refused, for the message */

void
iperf_win32_refuse(const char *option)
{
    refused = option;
}

const char *
iperf_win32_refused(void)
{
    return refused;
}

/*
 * A line about what a client asked for, where the server's other messages go: its
 * output or --logfile, or with -J the "warnings" of "start".
 */
void
iperf_win32_server_note(struct iperf_test *test, const char *text)
{
    cJSON *notes;

    if (!test->json_output) {
        iperf_printf(test, "%s\n", text);
        iflush(test);
        return;
    }
    notes = cJSON_GetObjectItem(test->json_start, "warnings");
    if (notes == NULL)
        notes = cJSON_AddArrayToObject(test->json_start, "warnings");
    cJSON_AddItemToArray(notes, cJSON_CreateString(text));
    if (test->json_stream)      /* a refused test has no "start" event */
        fprintf(stderr, "%s\n", text);
}

/*
 * Reads the command line with getopt_long, as iperf_parse_arguments() does next,
 * so that a value is never taken for an option. --help and --version end the real
 * parse, so they end this one.
 */
const char *
iperf_win32_unavailable(int argc, char **argv, const char *shortopts, const struct option *longopts)
{
    struct option *table;
    char **args;
    int count = 0, i, j, flag;

    refused = NULL;
    while (longopts[count].name != NULL)
        count++;
    table = calloc(count + NEVER + 1, sizeof(*table));      /* ends with zeros */
    args = malloc((argc + 1) * sizeof(*args));              /* getopt reorders it */
    if (table != NULL && args != NULL) {
        memcpy(table, longopts, count * sizeof(*table));
        for (i = 0; i < NEVER; i++) {
            for (j = 0; j < count && strcmp(table[j].name, never[i].option.name) != 0; j++)
                ;
            if (j == count)
                table[count++] = never[i].option;
        }
        memcpy(args, argv, argc * sizeof(*args));
        args[argc] = NULL;

        opterr = 0;             /* the real parse reports mistakes */
        optind = 0;
        while (refused == NULL && (flag = getopt_long(argc, args, shortopts, table, NULL)) != -1
               && flag != 'h' && flag != 'v') {
            for (i = 0; i < NEVER; i++) {
                if (flag == never[i].option.val)
                    refused = never[i].name;
            }
        }
        opterr = 1;
        optind = 0;             /* start again from the first argument */
    }
    free(table);
    free(args);
    return refused;
}
