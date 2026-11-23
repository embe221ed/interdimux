#!/bin/bash
# Restarts the resident picker of one bundle after build.sh replaced that
# bundle (M-809), so the next press runs the new build, warm.
#
#   restart.sh find APP              before the swap: PID<TAB>LSTART for each
#                                    resident picker of APP
#   restart.sh stop APP [--dry-run]  after the swap: reads find's output on
#                                    stdin, stops those pickers that still run,
#                                    then prewarms the new bundle
#
# A resident picker is a process whose whole command line is APP's executable,
# alone or followed by --prewarm or --dashboard. The same executable also runs
# the helper's Apple Event senders (--show-remote-session,
# --prepare-remote-client, --identify-remote-client, --remote-session-catalog)
# and benchmark, fixture and capture runs. Stopping one would cut a remote
# switch or a measurement short, so none is ever selected, and neither is a
# picker running from any other path.
#
# `stop` sends SIGTERM, on which the picker quits as from its Quit item. It
# waits up to 3 s for each picker and never escalates. It prewarms only when it
# stopped a picker and the new bundle has the `prewarm` marker. --dry-run
# prints the kill and open commands instead of running them.
#
# The process table is read in the C locale: `lstart` follows the caller's
# locale (strftime %c), which is four words in ja_JP and seven in ko_KR, and
# the parse below expects exactly five.
#
# INTERDIMUX_PS_OUTPUT=<file> replaces `ps -axww -o pid=,lstart=,args=` for
# tests. It forces --dry-run, so a synthetic table that names a live process
# can never reach a real kill or open.
set -uo pipefail

usage() {
  echo 'usage: restart.sh find APP | restart.sh stop APP [--dry-run]' >&2
  exit 2
}

# APP with every symlink resolved, as Launch Services runs it. Fails when absent.
canonical() { (cd -P -- "$1" 2>/dev/null && pwd -P); }

process_table() {
  if [[ -n ${INTERDIMUX_PS_OUTPUT:-} ]]; then
    cat -- "$INTERDIMUX_PS_OUTPUT"
  else
    LC_ALL=C ps -axww -o pid=,lstart=,args=
  fi
}

# PID<TAB>LSTART for each resident picker whose executable is $1. On each line
# the first word is the pid and the next five are lstart (`Thu Nov 19 12:07:30
# 2026`, C locale); the rest, trimmed, is the command line, which may contain
# spaces.
residents() {
  local executable=$1 pid weekday month day clock year command
  while read -r pid weekday month day clock year command; do
    [[ $pid =~ ^[0-9]+$ ]] || continue
    case $command in
      "$executable" | "$executable --prewarm" | "$executable --dashboard")
        printf '%s\t%s %s %s %s %s\n' "$pid" "$weekday" "$month" "$day" "$clock" "$year" ;;
    esac
  done < <(process_table)
}

# Prints a command, shell-quoted, instead of running it.
show() {
  printf 'would run:'
  printf ' %q' "$@"
  printf '\n'
}

# Waits up to 3 s for process $1 to exit.
gone() {
  local tries
  for ((tries = 0; tries < 30; tries++)); do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
  done
  ! kill -0 "$1" 2>/dev/null
}

stop() {
  local app dry_run=$2 executable current pid lstart stopped=0
  app=$(canonical "$1") || { echo "restart.sh: no bundle at $1" >&2; return 1; }
  # A synthetic process table must never reach a real kill or open.
  if [[ -n ${INTERDIMUX_PS_OUTPUT:-} ]]; then dry_run=1; fi
  executable="$app/Contents/MacOS/InterdimuxPicker"
  current=$(residents "$executable")
  while IFS=$'\t' read -r pid lstart; do
    [[ $pid =~ ^[0-9]+$ && -n $lstart ]] || continue
    # Still this bundle's picker and started at the same second, so the pid
    # was not reused by another process since `find`.
    grep -qxF -- "$pid"$'\t'"$lstart" <<<"$current" || continue
    if ((dry_run)); then
      show kill -TERM "$pid"
      stopped=$((stopped + 1))
      continue
    fi
    # A picker that exited meanwhile was quit on purpose: nothing to restart.
    kill -TERM "$pid" 2>/dev/null || continue
    if gone "$pid"; then
      stopped=$((stopped + 1))
    else
      echo "restart.sh: the picker (pid $pid) did not quit within 3 s; it keeps running the old build" >&2
    fi
  done
  ((stopped > 0)) || return 0
  [[ -e $app/Contents/Resources/prewarm ]] || return 0
  local prewarm=(/usr/bin/open -g -a "$app" interdimux-picker://prewarm --args --prewarm)
  if ((dry_run)); then
    show "${prewarm[@]}"
  elif ! "${prewarm[@]}"; then
    echo "restart.sh: could not prewarm $app; the next press starts it" >&2
  fi
}

case ${1:-} in
  find)
    [[ $# -eq 2 ]] || usage
    # No bundle yet (a first build): nothing runs from it.
    app=$(canonical "$2") || exit 0
    residents "$app/Contents/MacOS/InterdimuxPicker"
    ;;
  stop)
    if [[ $# -eq 2 ]]; then
      stop "$2" 0
    elif [[ $# -eq 3 && $3 == --dry-run ]]; then
      stop "$2" 1
    else
      usage
    fi
    ;;
  *) usage ;;
esac
