#include <sys/param.h>
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/time.h>

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "tmux.h"

/*
 * Input provenance (docs/input-provenance.md). Every byte the server writes to
 * a pane's PTY master goes through window_pane_input_write, which advances the
 * pane's cursor, extends its coverage records and counts input notices. Only
 * byte counts and classes are kept, never contents.
 */

static uint64_t	window_pane_input_last_epoch;

/* Start a new epoch: the cursor, records and notice counter restart. */
static void
window_pane_input_reset(struct window_pane *wp)
{
	struct window_pane_input	*pi = &wp->input;

	pi->epoch = ++window_pane_input_last_epoch;
	pi->cursor = 0;
	pi->count = 0;
	pi->ms = 0;
	pi->last_event = 0;
	pi->first = pi->next = 1;
}

/* End a barrier, writing the held bytes in order or discarding them. */
static void
window_pane_input_unhold(struct window_pane *wp, int write)
{
	struct window_pane_input	*pi = &wp->input;
	struct evbuffer			*held = pi->held;
	struct input_held		*list = pi->held_list;
	u_int				 i, count = pi->held_count;

	if (!pi->barrier)
		return;
	evtimer_del(&pi->barrier_timer);
	pi->barrier = 0;
	pi->held = NULL;
	pi->held_list = NULL;
	pi->held_count = 0;

	for (i = 0; i < count; i++) {
		if (write && wp->event != NULL) {
			window_pane_input_write(wp, EVBUFFER_DATA(held),
			    list[i].size, list[i].provenance, list[i].flags);
		}
		evbuffer_drain(held, list[i].size);
	}
	evbuffer_free(held);
	free(list);
}

/* Release an expired or overfull barrier and start a new epoch. */
static void
window_pane_input_expire(struct window_pane *wp)
{
	log_debug("%%%u input barrier expired", wp->id);
	window_pane_input_unhold(wp, 1);
	window_pane_input_reset(wp);
}

static void
window_pane_input_barrier_timer(__unused int fd, __unused short events,
    void *data)
{
	window_pane_input_expire(data);
}

/* Begin input accounting for a new PTY (spawn, respawn or adoption). */
void
window_pane_input_start(struct window_pane *wp)
{
	window_pane_input_unhold(wp, 0);
	window_pane_input_reset(wp);
}

/* Free input accounting for a destroyed pane. */
void
window_pane_input_free(struct window_pane *wp)
{
	window_pane_input_unhold(wp, 0);
	free(wp->input.records);
	wp->input.records = NULL;
}

/* Account for bytes about to be written to the pane's PTY. */
static void
window_pane_input_account(struct window_pane *wp, size_t size,
    uint64_t provenance, int flags)
{
	struct window_pane_input	*pi = &wp->input;
	struct input_record		*ir;
	struct timeval			 tv;
	int				 trusted = (provenance != 0);

	if (pi->records == NULL)
		pi->records = xcalloc(INPUT_RECORDS, sizeof *pi->records);

	ir = NULL;
	if (pi->next != pi->first)
		ir = &pi->records[(pi->next - 1) % INPUT_RECORDS];
	if (ir != NULL && ir->trusted == trusted)
		ir->length += size;
	else {
		if (pi->next - pi->first == INPUT_RECORDS)
			pi->first++;
		ir = &pi->records[pi->next++ % INPUT_RECORDS];
		ir->start = pi->cursor;
		ir->length = size;
		ir->trusted = trusted;
	}
	pi->cursor += size;

	if (trusted && (flags & INPUT_NOTICE) && provenance != pi->last_event) {
		if (gettimeofday(&tv, NULL) != 0)
			fatal("gettimeofday failed");
		pi->last_event = provenance;
		pi->count++;
		pi->ms = (tv.tv_sec * 1000ULL) + (tv.tv_usec / 1000ULL);
	}
}

/* Hold a write behind the pane's barrier. */
static void
window_pane_input_hold(struct window_pane *wp, const void *data, size_t size,
    uint64_t provenance, int flags)
{
	struct window_pane_input	*pi = &wp->input;
	struct input_held		*ih = NULL;

	evbuffer_add(pi->held, data, size);
	if (pi->held_count != 0)
		ih = &pi->held_list[pi->held_count - 1];
	if (ih != NULL && ih->provenance == provenance && ih->flags == flags)
		ih->size += size;
	else {
		pi->held_list = xreallocarray(pi->held_list,
		    pi->held_count + 1, sizeof *pi->held_list);
		ih = &pi->held_list[pi->held_count++];
		ih->provenance = provenance;
		ih->flags = flags;
		ih->size = size;
	}
	if (EVBUFFER_LENGTH(pi->held) > INPUT_BARRIER_BYTES)
		window_pane_input_expire(wp);
}

/*
 * Write input to a pane's PTY. This is the only way bytes reach a pane's PTY
 * master on the input path: provenance is the serial of the client terminal
 * event the bytes came from, or 0 if they are untrusted.
 */
void
window_pane_input_write(struct window_pane *wp, const void *data, size_t size,
    uint64_t provenance, int flags)
{
	if (size == 0)
		return;
	if (wp->input.barrier) {
		window_pane_input_hold(wp, data, size, provenance, flags);
		return;
	}
	window_pane_input_account(wp, size, provenance, flags);
	bufferevent_write(wp->event, data, size);
}

/* Hold every further input write until released or expired. */
void
window_pane_input_barrier(struct window_pane *wp)
{
	struct window_pane_input	*pi = &wp->input;
	struct timeval			 tv = {
		.tv_sec = INPUT_BARRIER_MS / 1000,
		.tv_usec = (INPUT_BARRIER_MS % 1000) * 1000L
	};

	if (pi->barrier)
		return;
	pi->barrier = 1;
	pi->held = evbuffer_new();
	if (pi->held == NULL)
		fatalx("out of memory");
	evtimer_set(&pi->barrier_timer, window_pane_input_barrier_timer, wp);
	evtimer_add(&pi->barrier_timer, &tv);
}

/* Release the barrier and write the held bytes. */
void
window_pane_input_release(struct window_pane *wp)
{
	window_pane_input_unhold(wp, 1);
}

/*
 * Append a fence carrying a fresh nonce (33 bytes including the terminator)
 * and return where it lands in the stream.
 */
void
window_pane_input_fence(struct window_pane *wp, char *nonce, uint64_t *start,
    size_t *length)
{
	struct window_pane_input	*pi = &wp->input;
	u_char				 raw[16];
	char				*fence;
	u_int				 i;
	int				 fd;

	fd = open("/dev/urandom", O_RDONLY);
	if (fd == -1 || read(fd, raw, sizeof raw) != (ssize_t)sizeof raw)
		fatal("/dev/urandom");
	close(fd);
	for (i = 0; i < sizeof raw; i++)
		snprintf(nonce + (i * 2), 3, "%02x", raw[i]);

	xasprintf(&fence, "\033]9997;fence;%s\033\\", nonce);
	*start = pi->cursor;
	if (pi->barrier)
		*start += EVBUFFER_LENGTH(pi->held);
	*length = strlen(fence);
	window_pane_input_write(wp, fence, *length, 0, 0);
	free(fence);
}

/* Classify the pane stream bytes [offset, offset + size) into a client. */
static void
window_pane_input_classify(struct window_pane *wp, struct tty *tty,
    uint64_t offset, size_t size)
{
	struct window_pane_input	*pi = &wp->input;
	struct input_record		*ir;
	uint64_t			 seq, end = offset + size, stop;

	for (seq = pi->first; seq != pi->next && offset < end; seq++) {
		ir = &pi->records[seq % INPUT_RECORDS];
		if (ir->start + ir->length <= offset)
			continue;
		if (ir->start > offset) {
			/* Bytes of evicted records are never trusted. */
			stop = MIN(ir->start, end);
			tty_keys_span(tty, stop - offset, 0);
			offset = stop;
			if (offset == end)
				break;
		}
		stop = MIN(ir->start + ir->length, end);
		tty_keys_span(tty, stop - offset, ir->trusted);
		offset = stop;
	}
	if (offset < end)
		tty_keys_span(tty, end - offset, 0);
}

/* Find the pane whose PTY slave is this client's terminal. */
static struct window_pane *
window_pane_input_find_slave(struct client *c)
{
	struct window_pane	*wp;

	if (c->ttyname == NULL)
		return (NULL);
	RB_FOREACH(wp, window_pane_tree, &all_window_panes) {
		if (wp->fd != -1 &&
		    wp->event != NULL &&
		    strcmp(wp->tty, c->ttyname) == 0)
			return (wp);
	}
	return (NULL);
}

/*
 * Is this client's terminal a pane of another multiplexer? Its send-keys looks
 * like typing here. TMUX_PANE says so on the same machine; ssh drops that but
 * passes TERM, and a tmux whose TERM was changed still names itself when asked
 * for its version.
 */
static int
window_pane_input_is_foreign(struct client *c)
{
	if (environ_find(c->environ, "TMUX_PANE") != NULL)
		return (1);
	if (c->term_name != NULL &&
	    (strncmp(c->term_name, "tmux", 4) == 0 ||
	    strncmp(c->term_name, "screen", 6) == 0))
		return (1);
	return (c->term_type != NULL && strncmp(c->term_type, "tmux ", 5) == 0);
}

/*
 * Classify size bytes just read from a client's terminal. A client whose
 * terminal is the slave of one of our panes consumes that pane's records in
 * read order, but only while the bytes it has read plus those still waiting
 * add up to what was delivered; any other count is untrusted, and the client
 * aligns again once nothing is waiting. A terminal that is another server's
 * pane cannot be matched at all.
 */
void
window_pane_input_client_read(struct client *c, size_t size)
{
	struct tty		*tty = &c->tty;
	struct window_pane	*wp;
	uint64_t		 delivered, epoch;
	int			 waiting;

	wp = window_pane_input_find_slave(c);
	if (wp == NULL) {
		tty_keys_span(tty, size, !window_pane_input_is_foreign(c));
		return;
	}
	if (wp->id != tty->nested_pane) {
		tty->nested_pane = wp->id;
		tty->nested_aligned = 0;
	}

	if (ioctl(c->fd, FIONREAD, &waiting) == -1)
		waiting = -1;
	epoch = wp->input.epoch;
	delivered = wp->input.cursor - EVBUFFER_LENGTH(wp->event->output);
	if (tty->nested_aligned &&
	    waiting >= 0 &&
	    tty->nested_epoch == epoch &&
	    tty->nested_offset + size + waiting == delivered) {
		window_pane_input_classify(wp, tty, tty->nested_offset, size);
		tty->nested_offset += size;
		return;
	}

	log_debug("%s: input not matched to %%%u", c->name, wp->id);
	tty_keys_span(tty, size, 0);
	tty->nested_aligned = (waiting == 0);
	tty->nested_epoch = epoch;
	tty->nested_offset = delivered;
}
