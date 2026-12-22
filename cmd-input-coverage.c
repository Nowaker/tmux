#include <sys/types.h>

#include <limits.h>
#include <stdlib.h>

#include "tmux.h"

/*
 * Show which bytes of a pane's input stream came from a client terminal, or
 * align a reader with a fence or a barrier (docs/input-provenance.md).
 */

static enum cmd_retval	cmd_input_coverage_exec(struct cmd *,
			    struct cmdq_item *);

const struct cmd_entry cmd_input_coverage_entry = {
	.name = "input-coverage",
	.description = "Show the provenance of a pane's input.",
	.alias = NULL,

	.args = { "a:bfrt:", 0, 0, NULL },
	.usage = "[-bfr] [-a after-seq] " CMD_TARGET_PANE_USAGE,

	.target = { 't', CMD_FIND_PANE, 0 },

	.flags = 0,
	.exec = cmd_input_coverage_exec
};

static char *
cmd_input_coverage_header(struct window_pane *wp)
{
	struct window_pane_input	*pi = &wp->input;
	char				*header;

	xasprintf(&header, "epoch %llu cursor %llu first %llu next %llu",
	    (unsigned long long)pi->epoch, (unsigned long long)pi->cursor,
	    (unsigned long long)pi->first, (unsigned long long)pi->next);
	return (header);
}

static enum cmd_retval
cmd_input_coverage_exec(struct cmd *self, struct cmdq_item *item)
{
	struct args			*args = cmd_get_args(self);
	struct window_pane		*wp = cmdq_get_target(item)->wp;
	struct window_pane_input	*pi = &wp->input;
	struct input_record		*ir;
	uint64_t			 seq, start;
	size_t				 length;
	char				 nonce[33], *header, *cause;
	int				 actions;

	actions = args_has(args, 'b') + args_has(args, 'f') + args_has(args, 'r');
	if (actions > 1) {
		cmdq_error(item, "only one of -b, -f and -r may be given");
		return (CMD_RETURN_ERROR);
	}
	if ((args_has(args, 'b') || args_has(args, 'f')) &&
	    (wp->fd == -1 || wp->event == NULL)) {
		cmdq_error(item, "target pane has no input");
		return (CMD_RETURN_ERROR);
	}
	seq = pi->first;
	if (args_has(args, 'a')) {
		seq = args_strtonum(args, 'a', 0, LLONG_MAX - 1, &cause) + 1;
		if (cause != NULL) {
			cmdq_error(item, "after-seq %s", cause);
			free(cause);
			return (CMD_RETURN_ERROR);
		}
	}

	if (args_has(args, 'f')) {
		window_pane_input_fence(wp, nonce, &start, &length);
		header = cmd_input_coverage_header(wp);
		cmdq_print(item, "%s fence %llu %zu %s", header,
		    (unsigned long long)start, length, nonce);
		free(header);
		return (CMD_RETURN_NORMAL);
	}
	if (args_has(args, 'b'))
		window_pane_input_barrier(wp);
	else if (args_has(args, 'r'))
		window_pane_input_release(wp);

	header = cmd_input_coverage_header(wp);
	cmdq_print(item, "%s", header);
	free(header);
	if (actions != 0)
		return (CMD_RETURN_NORMAL);

	if (seq < pi->first) {
		cmdq_print(item, "gap");
		return (CMD_RETURN_NORMAL);
	}
	for (; seq < pi->next; seq++) {
		ir = &pi->records[seq % INPUT_RECORDS];
		cmdq_print(item, "%llu %llu %llu %c", (unsigned long long)seq,
		    (unsigned long long)ir->start,
		    (unsigned long long)ir->length, ir->trusted ? 't' : 'u');
	}
	return (CMD_RETURN_NORMAL);
}
