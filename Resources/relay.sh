#!/bin/bash
# The status contract between the session workers and the app, and the code that keeps
# it. This comment is the one description of the format; AI.md points here.
#
# STATUS LINE
#   A worker reports the state of the session as one line:
#
#       code<TAB>text[<TAB>detail]
#
#   code    one of the words in status_codes below. The app decides everything from
#           it (Sources/SessionStatus.swift, enum SessionPhase, has the same list and
#           Tests/SessionStatusCheck.swift compares the two).
#   text    what the user reads: plain words, one line, no tab.
#   detail  optional. The technical wording for the event log, in place of text.
#
#   checking      testing whether the protected port is open
#   knocking      sending the knock sequence and waiting for it to take effect
#   authorizing   contacting the privileged VPN service
#   connecting    the VPN client is starting or negotiating
#   reconnecting  a tunnel that was confirmed is being negotiated again
#   connected     the tunnel is confirmed (OpenVPN reports CONNECTED, a WireGuard
#                 peer completed a handshake)
#   stalled       the tunnel is up but the peer stopped answering
#   stopping      the session is being taken down
#   disconnected  final: the session ended because it was asked to
#   failed        final: the session ended with an error, and text is the reason
#
# WHO WRITES WHAT
#   tunnel.sh (as root) and vpn-launch print status lines on their standard output.
#   Run as a program, this script reads them as the signed-in user and publishes the
#   ones that keep the contract. A line without a known code is dropped: it is never
#   shown as a state. A "failed" line is kept in the file vpn-error for session.sh,
#   and "disconnected" is ignored, because only session.sh ends a session: it writes
#   the final state, and after that the empty file "finished".
#   session.sh sources this script and calls publish for its own steps. While the
#   tunnel runs, the state belongs to it: what session.sh does then (knocking again
#   for a tunnel that lost its server) is recorded with note, in the event log only.
#
# FILES IN THE SESSION DIRECTORY
#   status     code<TAB>text of the current state, replaced atomically
#   events     epoch<TAB>code<TAB>text, one line per change of the state and one per
#              note, with the detail in place of the text when a line has one
#   vpn-error  the text of the last "failed" line from the VPN service
#   finished   created by session.sh after the final status
# The app reads status only after it has looked for finished, so what it takes as the
# final state is never an older one.

status_codes="checking knocking authorizing connecting reconnecting connected stalled stopping disconnected failed"
status_tab=$'\t'
status_published=

known_status_code() {
    [[ -n "$1" && "$1" != *[!a-z]* && " $status_codes " == *" $1 "* ]]
}

# publish CODE TEXT [DETAIL]
# Makes this the state of the session in "$session", unless it already is.
publish() {
    local code=$1
    local text="${2//$status_tab/ }"
    local detail="${3:-}"
    detail="${detail//$status_tab/ }"
    known_status_code "$code" || return 1
    [[ -n "$text" ]] || return 1
    local state="$code$status_tab$text"
    [[ "$state$status_tab$detail" != "$status_published" ]] || return 0
    status_published="$state$status_tab$detail"
    log_event "$code" "${detail:-$text}"
    printf '%s\n' "$state" > "$session/status.$$" && /bin/mv -f "$session/status.$$" "$session/status" 3<&-
}

# note CODE TEXT [DETAIL]
# Records a step in the event log of "$session" without changing its state.
note() {
    local text="${2//$status_tab/ }"
    local detail="${3:-}"
    detail="${detail//$status_tab/ }"
    known_status_code "$1" || return 1
    [[ -n "$text" ]] || return 1
    log_event "$1" "${detail:-$text}"
}

# Descriptor 3 of session.sh is the login: no program started here inherits it.
log_event() {
    printf '%s\t%s\t%s\n' "$(/bin/date +%s 3<&-)" "$1" "$2" >> "$session/events"
}

# session.sh sources this file for the functions above. Only a direct run relays.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi

set -eu
umask 077
session=$1
while IFS= read -r line; do
    code=${line%%"$status_tab"*}
    if [[ "$line" != *"$status_tab"* ]] || ! known_status_code "$code"; then
        continue
    fi
    rest=${line#*"$status_tab"}
    text=${rest%%"$status_tab"*}
    detail=
    if [[ "$rest" == *"$status_tab"* ]]; then detail=${rest#*"$status_tab"}; fi
    if [[ -z "$text" ]]; then continue; fi
    case "$code" in
        failed)
            printf '%s\n' "$text" > "$session/vpn-error.$$"
            /bin/mv -f "$session/vpn-error.$$" "$session/vpn-error";;
        disconnected) ;;
        *) publish "$code" "$text" "$detail";;
    esac
done
