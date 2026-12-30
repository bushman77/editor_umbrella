#!/bin/sh
#
# Ties llama-server to the lifetime of the BEAM that started it.
#
# terminate/2 stops the server on an orderly shutdown, but aborting from the
# Ctrl+C break menu (or a SIGKILL) ends the VM without running it. The kernel
# still closes the VM's file descriptors, including the write end of this
# script's stdin, so EOF on stdin is the signal that is never skipped.
#
# The server is exec'd, so it keeps this script's pid: the os_pid the BEAM
# sees for the port is llama-server itself, and signals sent there reach it.

# Seconds llama-server gets to exit after SIGTERM before SIGKILL.
grace=5

# POSIX shells point a background job's stdin at /dev/null, which would read
# as instant EOF. Keep the real stdin on fd 3 and hand it over explicitly.
exec 3<&0

# $$ stays the main script's pid inside the subshell, and exec preserves it.
# Output goes to /dev/null because the port's exit_status is only delivered
# once every holder of its stdout pipe has closed it.
(
  trap '' INT HUP
  while IFS= read -r _ignored; do :; done
  kill -TERM "$$" || exit 0
  while [ "$grace" -gt 0 ] && kill -0 "$$"; do
    sleep 1
    grace=$((grace - 1))
  done
  kill -KILL "$$"
) <&3 3<&- >/dev/null 2>&1 &

exec "$@" </dev/null 3<&-
