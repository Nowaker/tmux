#!/bin/sh

# Times in formats and in the message log, also after a change of time zone.

PATH=/bin:/usr/bin
TERM=screen

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -LtestA$$ -f/dev/null"
fail() {
	echo "$@"
	exit 1
}

TMP=$(mktemp -d) && [ -d "$TMP" ] || fail "setup: no scratch directory"
trap '$TMUX kill-server 2>/dev/null; rm -rf "$TMP"' 0 1 15
$TMUX kill-server 2>/dev/null

zoneinfo=/usr/share/zoneinfo
[ -f $zoneinfo/America/New_York ] && [ -f $zoneinfo/Asia/Kolkata ] || exit 0
zone() {
	ln -s "$zoneinfo/$1" "$TMP/new" && mv -f "$TMP/new" "$TMP/zone" &&
	    [ "$(readlink "$TMP/zone")" = "$zoneinfo/$1" ] ||
	    fail "setup: could not change the time zone to $1"
}

# The time of the log line, and the time it was added in the zone given.
logged() {
	$TMUX show-messages | grep 'display-message -p .a marked' | tail -1 |
	    cut -d: -f1-2
}
clock() {
	TZ="$1" date "+%H:%M"
}

# The log line says when it was added. Try again if the minute changed.
zone America/New_York
TZ=":$TMP/zone" $TMUX new-session -d -x 80 -y 24 || exit 1
while :; do
	before=$(date +%M)
	$TMUX display-message -p "a marked message" >/dev/null || exit 1
	newyork=$(clock America/New_York)
	kolkata=$(clock Asia/Kolkata)
	[ "$(date +%M)" = "$before" ] && break
	$TMUX kill-server
	TZ=":$TMP/zone" $TMUX new-session -d -x 80 -y 24 || exit 1
done
got=$(logged)
[ "$got" = "$newyork" ] || fail "log line: want $newyork, got $got"

# 1767225600 is 2026-01-01 00:00 UTC. Clock, offset and name are of one zone.
$TMUX set -g @t 1767225600 || exit 1
fmt='#{t/f/%H#:%M %z %Z:@t}'
got=$($TMUX list-sessions -F "$fmt")
[ "$got" = "19:00 -0500 EST" ] || fail "New York: got $got"

# Only macOS reads the file behind an unchanged TZ again.
[ "$(uname)" = Darwin ] || exit 0

# Ask right before and right after the change, both within one second.
try=0
while :; do
	zone America/New_York
	start=$(date +%s)
	one=$($TMUX list-sessions -F "$fmt")
	zone Asia/Kolkata
	two=$($TMUX list-sessions -F "$fmt")
	[ "$(date +%s)" = "$start" ] && break
	try=$((try + 1))
	[ $try -lt 50 ] || fail "never asked twice within a second"
done
[ "$one" = "19:00 -0500 EST" ] || fail "before the change: got $one"
[ "$two" = "05:30 +0530 IST" ] || fail "after the change: got $two"

# A recent time in the short form, as in the log. It is the last one asked for
# before the change, so the one the server keeps, and is of the new zone with
# the next second at the latest. The log line then is as well.
recent=$(($(date +%s) - 60))
$TMUX set -g @recent $recent || exit 1
short() {
	$TMUX list-sessions -F '#{t/p:@recent}'
}
zone America/New_York
start=$(date +%s)
while [ "$(date +%s)" = "$start" ]; do :; done
want=$(TZ=America/New_York date -r $recent "+%H:%M")
got=$(short)
[ "$got" = "$want" ] || fail "short time before the change: want $want, got $got"
start=$(date +%s)
zone Asia/Kolkata
while [ "$(date +%s)" = "$start" ]; do :; done
want=$(TZ=Asia/Kolkata date -r $recent "+%H:%M")
got=$(short)
[ "$got" = "$want" ] || fail "short time after the change: want $want, got $got"
got=$(logged)
[ "$got" = "$kolkata" ] || fail "log line after the change: want $kolkata, got $got"

exit 0
