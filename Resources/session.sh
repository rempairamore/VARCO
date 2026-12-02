#!/bin/bash
# Executed as the signed-in user in the background.
#
# Standard input carries the login of an OpenVPN profile that has one, written by the
# app. It is for vpn-launch only: keep it as descriptor 3, give every other command the
# null device, and close 3 for programs that are not part of VARCO.
#
# Nothing here waits in the foreground for longer than a second. bash runs a trap only
# between two commands, and this script sees the stop marker only where it looks for
# it, so the port check, the knock, the pauses and the VPN itself are background jobs:
# a disconnect or a signal is noticed while they run.
set -u
umask 077
# One behaviour whatever locale the app was started with: bash 3.2 reads the bytes of
# a non-ASCII character in this script differently under a UTF-8 locale.
export LC_ALL=C
exec 3<&0 < /dev/null
session=$1
shift
kind=$1
profile=$2
host=$3
interval=$4
wait_ms=$5
knock=$6
shift 6
check_host=$1
check_port=$2
shift 2
ports=("$@")
resources="$(cd "$(dirname "$0" 3<&-)" && pwd)"
# publish and note: the status contract is described at the top of relay.sh.
if ! . "$resources/relay.sh"; then
    printf 'failed\t%s\n' "A part of VARCO is missing. Install VARCO again." > "$session/status"
    : > "$session/finished"
    exit 1
fi
# finish CODE TEXT [EXIT STATUS [DETAIL]]: the final state, then the marker the app
# waits for. Keep this order: the app looks for the marker first.
finish() {
    publish "$1" "$2" "${4:-}"
    : > "$session/finished"
    exit "${3:-0}"
}
disconnected() { finish disconnected "Disconnected"; }
fail() { finish failed "$1" 1 "${2:-}"; }
cancelled() { [[ -f "$session/stop" ]]; }

# Background jobs

# The job a step is waiting for, and the two ends of the running VPN pipeline.
step_pid=
launcher_pid=
relay_pid=
# What attend returns when the step was given up: the user asked to disconnect, or the
# VPN this step was meant for is gone.
readonly gave_up=125
readonly timed_out=124

end_step() {
    [[ -n "$step_pid" ]] || return 0
    # SIGKILL, not SIGTERM: a job that was only just started is still a copy of this
    # script for an instant, and that copy would take SIGTERM for the trap below (it
    # either runs it or loses the signal). nc, knock and sleep have nothing to tidy up.
    kill -KILL "$step_pid" 2>/dev/null
    wait "$step_pid" 2>/dev/null
    step_pid=
}
vpn_running() { [[ -n "$relay_pid" ]] && kill -0 "$relay_pid" 2>/dev/null; }

# attend LIMIT: waits for the job in step_pid and returns its exit status. The job is
# stopped, and the status is $gave_up, as soon as the stop marker appears or a VPN that
# was running ends; it is $timed_out when LIMIT seconds passed (0: no limit).
attend() {
    local limit=$1 began=$SECONDS watched=0 rc
    vpn_running && watched=1
    while kill -0 "$step_pid" 2>/dev/null; do
        if cancelled || { [[ $watched == 1 ]] && ! vpn_running; }; then
            end_step
            return "$gave_up"
        fi
        if (( limit > 0 && SECONDS - began >= limit )); then
            end_step
            return "$timed_out"
        fi
        /bin/sleep 0.1 3<&-
    done
    wait "$step_pid"
    rc=$?
    step_pid=
    return "$rc"
}

# The protected port

endpoint="$check_host:$check_port"
if [[ "$check_host" == *:* ]]; then endpoint="[$check_host]:$check_port"; fi
probe_command="nc -zv -G 1 -w 1"
# probe_port: sets probe to open, closed, unresolved (the host name is unknown) or
# unusable, and probe_detail to the wording for the event log. Returns $gave_up when
# the check was given up.
#
# On macOS -w does not limit the connection attempt, -G does: without it a firewall
# that drops packets, which is what a closed knock port looks like, costs 75 seconds.
# Looking a name up has no limit of its own, hence the one for the whole check.
probe_port() {
    local rc output=
    probe=unusable
    probe_detail="TCP check could not run"
    /usr/bin/nc -zv -G 1 -w 1 "$check_host" "$check_port" < /dev/null > "$session/probe" 2>&1 3<&- &
    step_pid=$!
    attend 5
    rc=$?
    if [[ -f "$session/probe" ]]; then
        output=$(< "$session/probe")
        /bin/rm -f "$session/probe" 3<&-
    fi
    case "$rc" in
        0) probe=open; probe_detail="TCP check succeeded";;
        "$gave_up") return "$gave_up";;
        "$timed_out") probe=closed; probe_detail="TCP check got no answer within 5 seconds";;
        1)
            # nc exits 1 for every failure; only its message tells them apart.
            if [[ "$output" == *getaddrinfo* ]]; then
                probe=unresolved
                probe_detail="TCP check failed: the host name does not resolve"
            elif [[ "$output" == *"port range not valid"* ]]; then
                probe=unusable
            else
                probe=closed
                probe_detail="TCP check failed"
            fi;;
    esac
    return 0
}

# send_knock: the sequence. Returns the exit status of knock, or $gave_up.
send_knock() {
    "$knock" -d "$interval" "$host" ${ports[@]+"${ports[@]}"} < /dev/null 3<&- &
    step_pid=$!
    attend 0
}
# settle: the delay the profile asks for after a knock. Returns $gave_up when it was cut short.
settle() {
    /bin/sleep "$(printf '%d.%03d' "$((wait_ms / 1000))" "$((wait_ms % 1000))")" 3<&- &
    step_pid=$!
    attend 0
}

# Signals

# A signal ends the session now: the app gave up waiting for a disconnect, or the user
# is logging out. A running tunnel is first asked to stop in the usual way; when that
# was already tried, or takes too long, vpn-launch is stopped, and the service takes
# the tunnel down when its client is gone.
interrupted() {
    trap '' HUP TERM INT
    local asked=0 waited=0
    cancelled && asked=1
    end_step
    if [[ -n "$relay_pid" ]]; then
        if vpn_running; then
            : > "$session/stop"
            if [[ $asked == 0 ]]; then
                while vpn_running && (( waited++ < 30 )); do /bin/sleep 0.1; done
            fi
        fi
        if vpn_running; then
            [[ -z "$launcher_pid" ]] || kill "$launcher_pid" 2>/dev/null
            # The relay reads until the service lets go of the pipe, which is when the
            # tunnel is down. Give it a moment, not that long.
            waited=0
            while vpn_running && (( waited++ < 20 )); do /bin/sleep 0.1; done
            kill "$relay_pid" 2>/dev/null
            wait "$relay_pid" 2>/dev/null
            [[ $asked == 0 ]] || fail "The VPN took too long to confirm that it disconnected. The VPN service is still closing it."
            fail "Session interrupted."
        fi
        # The pipeline ended by itself: its own outcome counts.
        wait "$relay_pid"
        conclude $? "$asked"
    fi
    [[ $asked == 0 ]] || disconnected
    fail "Session interrupted."
}

# conclude STATUS [ASKED]: ends the session after the VPN pipeline ended with this
# exit status. ASKED is 0 when a signal, not the user, asked for the stop.
conclude() {
    local reason
    if [[ -s "$session/vpn-error" ]]; then
        reason=$(< "$session/vpn-error")
        # The VPN never came up and the knock had not opened the port: say so, because
        # what the VPN client reports (a timeout) does not point at the knock.
        if [[ $knock_unverified == 1 && "$(< "$session/events")" != *"${status_tab}connected${status_tab}"* ]]; then
            reason="$reason The protected port was still closed after knocking: check the knock settings of this profile."
        fi
        fail "$reason"
    fi
    [[ "${2:-1}" == 1 ]] || fail "Session interrupted."
    if [[ $1 == 0 ]]; then disconnected; fi
    fail "The VPN connection stopped unexpectedly." "The VPN helper stopped unexpectedly (exit $1)."
}

# Knocking again

# After its first confirmation a tunnel that lost its server says "reconnecting"
# (OpenVPN) or "stalled" (WireGuard). A firewall opened by a knock closes again after
# a while, and the VPN client cannot knock, so this script does: once the tunnel has
# been without its server for reknock_after seconds, and then at most every
# reknock_every seconds. The state stays the tunnel's; these steps are notes in the
# event log.
reknock_after=15
reknock_every=60
down_since=
knocked_at=
watch_tunnel() {
    local code=
    if [[ -r "$session/status" ]]; then IFS=$status_tab read -r code _ < "$session/status"; fi
    case "$code" in
        reconnecting|stalled) ;;
        *) down_since=; return 0;;
    esac
    [[ -n "$down_since" ]] || down_since=$SECONDS
    (( SECONDS - down_since >= reknock_after )) || return 0
    [[ -z "$knocked_at" ]] || (( SECONDS - knocked_at >= reknock_every )) || return 0
    cancelled && return 0
    knocked_at=$SECONDS
    knock_again
}
knock_again() {
    note checking "The VPN lost its server. Checking ${endpoint} again…" "The tunnel lost its server: checking $check_host TCP $check_port ($probe_command)"
    probe_port || return 0
    case "$probe" in
        open) note checking "Protected port is open: no knock needed"; return 0;;
        closed) ;;
        unresolved) note checking "Cannot find ${check_host}. The network may be down." "$probe_detail"; return 0;;
        *) note checking "Port check unavailable"; return 0;;
    esac
    if [[ ! -x "$knock" ]]; then
        note knocking "Protected port is closed and knock is not installed"
        return 0
    fi
    note knocking "Protected port is closed. Sending knock sequence again…"
    send_knock
    case $? in
        0) ;;
        "$gave_up") return 0;;
        *) note knocking "Port knocking failed."; return 0;;
    esac
    settle || return 0
    probe_port || return 0
    if [[ "$probe" == open ]]; then
        note knocking "Port opened after knocking"
    else
        note knocking "Port still closed after knocking" "Port still closed after knocking ($probe_detail)"
    fi
}

# The session

printf '%d\n' "$$" > "$session/pid"
trap interrupted HUP TERM INT
cancelled && disconnected
need_knock=0
knock_unverified=0
if [[ -n "$host" ]]; then
    # Braces: under a UTF-8 locale bash 3.2 takes the first byte of "…" as part of the name.
    publish checking "Checking ${endpoint}…" "Checking $check_host TCP $check_port ($probe_command)"
    probe_port || disconnected
    case "$probe" in
        open) publish checking "Protected port is open";;
        closed) publish checking "Protected port is closed or unreachable" "$probe_detail"; need_knock=1;;
        unresolved) publish checking "Cannot find ${check_host}. Check the name and the network." "$probe_detail"; need_knock=1;;
        *) fail "Port check unavailable. Verify the endpoint and app installation.";;
    esac
fi
cancelled && disconnected
if [[ $need_knock == 1 ]]; then
    [[ -x "$knock" ]] || fail "Port is closed. Install knock and check dependencies again."
    publish knocking "Sending knock sequence…"
    send_knock
    case $? in
        0) ;;
        "$gave_up") disconnected;;
        *)
            [[ "$probe" != unresolved ]] || fail "Port knocking failed: ${check_host} could not be found. Check the name and the network."
            fail "Port knocking failed.";;
    esac
    publish knocking "Knock sequence sent"
    settle || disconnected
    # The knock is only packets sent: ask the port whether they worked. A port that is
    # still closed does not end the session, because the check port of a profile may
    # never open (a gateway with nothing on TCP); the VPN decides, and conclude names
    # the knock when it fails.
    probe_port || disconnected
    if [[ "$probe" == open ]]; then
        publish knocking "Port opened after knocking"
    else
        knock_unverified=1
        publish knocking "Port still closed after knocking. Trying the VPN anyway…" "Port still closed after knocking ($probe_detail)"
    fi
fi
cancelled && disconnected
publish authorizing "Contacting the approved VPN service…"
launcher="$resources/../MacOS/vpn-launch"
[[ -x "$launcher" ]] || fail "A part of VARCO is missing. Install VARCO again."
set -o pipefail
"$launcher" "$kind" "$profile" "$session" <&3 3<&- | /bin/bash "$resources/relay.sh" "$session" 3<&- &
relay_pid=$!
# The only job at this point: its first process is vpn-launch.
launcher_pid=$(jobs -p)
exec 3<&-
if [[ -n "$host" ]]; then
    while vpn_running; do
        watch_tunnel
        /bin/sleep 1
    done
fi
# With pipefail this is the status of the whole pipeline. A signal ends the wait at once.
wait "$relay_pid"
conclude $?
