#!/bin/bash
# One foreground privileged supervisor per session. The service starts it as root only
# for a configuration that passed Service/Policy.swift.
#
# Arguments: kind, configuration file, runtime directory, VPN client, wg, stop marker
# and, for an OpenVPN session with a login, the file that holds it. The service writes
# the configuration, the marker and the login in a directory only root can enter.
#
# stdout carries status lines for the user's session (the service forwards them) in
# the format described at the top of relay.sh: code<TAB>text[<TAB>detail]. Print
# nothing else there: relay.sh drops a line without a known code.
# stderr is the service's root-owned diagnostic log: never write configuration
# contents, keys or credentials to it, nor raw OpenVPN output beyond the lines raw()
# lets through.
set -u
umask 077
kind=$1
profile=$2
prefix=$3
engine=$4
wg=$5
stop=$6
login=${7:-}
export PATH="$prefix/bin:$prefix/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
# Byte-wise text tools and no message catalogs, whatever the caller's locale is.
export LC_ALL=C
# wg retries an Endpoint name that does not resolve for over a minute by default, and a
# Disconnect is seen only once wg-quick up returns: fail at once instead.
export WG_ENDPOINT_RESOLUTION_RETRIES=0
log() {
    printf '%s tunnel[%d]: %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$$" "$1" >&2
}
# Log the output of a helper: printable characters only, bounded, and without anything
# long enough to be a key (wg prints a key it cannot parse).
log_output() {
    local label=$1 line
    while IFS= read -r line; do
        log "$label: $line"
    done < <(/usr/bin/tr -cd '\11\12\40-\176' < "$2" | /usr/bin/sed -E 's#[A-Za-z0-9+/]{40,}={0,2}#<redacted>#g' | /usr/bin/cut -c 1-300 | /usr/bin/head -n 200)
}
# report CODE TEXT [DETAIL]: one status line. The text is what the user reads; the
# detail, when there is one, is the technical wording for the event log.
report() {
    if [[ -n "${3:-}" ]]; then
        printf '%s\t%s\t%s\n' "$1" "$2" "$3"
    else
        printf '%s\t%s\n' "$1" "$2"
    fi
}
fail() {
    log "Error: $1"
    report failed "$1"
    exit 1
}
[[ -x "$engine" ]] || fail "The installed VPN client is missing or cannot be executed."
if [[ "$kind" == wireguard ]]; then
    report connecting "Starting WireGuard…"
else
    report connecting "Starting OpenVPN…"
fi
scratch=$(/usr/bin/mktemp -d /private/var/run/varco.XXXXXXXX) || fail "Could not create the private tunnel working directory."
log "Supervisor started ($kind)."
child=
owned=0
iface=
# How long the teardown waits before it stops waiting: for the VPN client to exit after
# SIGTERM, and for "wg-quick down" to return. Nothing else can end a session whose
# teardown hangs: the service stays busy until this script exits.
child_patience=20
down_patience=15
cfg="$scratch/v${scratch##*.}.conf"
name=$(basename "$cfg" .conf)
namefile="/var/run/wireguard/$name.name"
wg_quick() {
    local rc
    "$engine" "$1" "$cfg" > "$scratch/engine-output" 2>&1 < /dev/null
    rc=$?
    # Its output names addresses, routes and DNS servers of the configuration: the log,
    # which every user can read, gets it only when the command failed.
    if (( rc != 0 )); then log_output "wg-quick $1" "$scratch/engine-output"; fi
    return "$rc"
}
# wg_call ARGS...: runs wg, stopped when it has not returned after wg_patience seconds.
# wg talks to wireguard-go over its control socket and waits for the answer without a
# limit: a wireguard-go that stops answering must not hold the polling loop (which would
# then never see a stop) or the teardown (which ignores every signal).
wg_patience=5
wg_call() {
    local pid rc waited=0
    "$wg" "$@" > "$scratch/wg-output" < /dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if (( ++waited > wg_patience * 10 )); then
            log "wg $1 ${3:-} did not return within $wg_patience seconds. Stopping it."
            kill -KILL "$pid" 2>/dev/null || :
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.1
    done
    wait "$pid"
    rc=$?
    /bin/cat "$scratch/wg-output"
    return "$rc"
}
# "wg-quick down", stopped when it has not returned after down_patience seconds. Only
# the teardown calls this, with the signals already ignored.
wg_quick_down() {
    local pid rc waited=0
    "$engine" down "$cfg" > "$scratch/engine-output" 2>&1 < /dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if (( ++waited > down_patience * 10 )); then
            log "wg-quick down did not return within $down_patience seconds. Stopping it."
            kill -KILL "$pid" 2>/dev/null || :
            break
        fi
        sleep 0.1
    done
    wait "$pid" 2>/dev/null
    rc=$?
    if (( rc != 0 )); then log_output "wg-quick down" "$scratch/engine-output"; fi
    return "$rc"
}
# Returns 0 once the WireGuard interface of this session is gone.
wireguard_down() {
    local waited=0
    if [[ -z "$iface" && -f "$namefile" ]]; then
        iface=$(cat "$namefile" 2>/dev/null)
    fi
    wg_quick_down && return 0
    # wg-quick refuses when wireguard-go already died or its files are out of step.
    # What "down" does is remove the control socket: wireguard-go then exits, and the
    # interface, its routes and wg-quick's DNS monitor go with it. Do that directly.
    log "wg-quick down failed. Removing the control socket directly."
    if [[ ! "$iface" =~ ^utun[0-9]+$ ]]; then
        # No interface was ever named, so there is nothing left to stop.
        /bin/rm -f "$namefile"
        return 0
    fi
    # Whether wireguard-go still runs or not, removing its socket is what stops it, and
    # the interface is gone once ifconfig no longer finds it. wireguard-go is not asked
    # first: one that stopped answering would hold this teardown.
    /bin/rm -f "/var/run/wireguard/$iface.sock" "$namefile"
    while /sbin/ifconfig "$iface" > /dev/null 2>&1; do
        (( ++waited <= 10 )) || return 1
        sleep 0.5
    done
    return 0
}
cleanup() {
    local rc=$?
    trap - EXIT
    # A client that went away must not interrupt the teardown.
    trap '' INT TERM HUP PIPE
    if [[ -n "$child" ]]; then
        local waited=0
        kill -TERM "$child" 2>/dev/null || :
        while kill -0 "$child" 2>/dev/null; do
            if (( waited == 50 )); then
                # OpenVPN waits for explicit-exit-notify (from the profile or pushed by
                # the server) after the first SIGTERM; a second one makes it exit now,
                # still through its DNS down hook. A KILL would skip that hook.
                kill -TERM "$child" 2>/dev/null || :
            fi
            if (( ++waited > child_patience * 10 )); then
                # Killed, the client cannot undo what it set up. The tunnel interface
                # and its routes go with the process; DNS settings may stay until the
                # network changes.
                log "The VPN client did not exit within $child_patience seconds of SIGTERM. Killing it."
                kill -KILL "$child" 2>/dev/null || :
                break
            fi
            sleep 0.1
        done
        wait "$child" 2>/dev/null || :
    fi
    if [[ $owned == 1 ]] && ! wireguard_down; then
        # The user has to act, so this must be the message the session ends with.
        local recovery="WireGuard could not remove interface $iface. Run \"sudo rm -f /var/run/wireguard/$iface.sock\" in Terminal, or restart the Mac."
        log "Recovery required: $recovery"
        report failed "$recovery"
        rc=1
    fi
    # The service removes its session directory when this script exits. Should the
    # service be gone, the login and the configuration (with its keys) do not stay behind.
    if [[ -n "$login" ]]; then /bin/rm -f "$login"; fi
    /bin/rm -f "$profile"
    # The working directory holds the configuration. Never leave it behind.
    /bin/rm -rf "$scratch"
    log "Supervisor finished (exit $rc)."
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP
stopping() {
    [[ -f "$stop" || ! -d "${stop%/*}" ]] ||
        { [[ -n "${VARCO_SERVICE_PID:-}" ]] && ! kill -0 "$VARCO_SERVICE_PID" 2>/dev/null; }
}
stopping && exit 0
[[ -r "$profile" ]] || fail "The background helper cannot read the configuration it was given. Try to connect again."
# The configuration names no files: vpn-launch put them inline before sending it.
cd "$(dirname "$profile")" || fail "The background helper cannot open its session directory. Try to connect again."
if [[ "$kind" == wireguard ]]; then
    /bin/cp "$profile" "$cfg" || fail "WireGuard could not copy the tunnel configuration."
    [[ ! -e "$namefile" ]] || fail "A WireGuard interface for this session name already exists."
    if ! wg_quick up; then
        [[ ! -f "$namefile" ]] || owned=1
        fail "wg-quick could not bring up the tunnel. Check the configuration and any existing tunnel."
    fi
    owned=1
    iface=$(cat "$namefile") || fail "WireGuard started but its interface name is unavailable."
    log "WireGuard interface $iface is up."
    # Trigger an initial exchange even if no application has sent tunnel traffic.
    # Preserve configured keepalives and restore each temporary one once its peer
    # completed a handshake.
    temporary=()
    # Read in full first: wg_call keeps its output in one file, so two calls must not overlap.
    keepalives=$(wg_call show "$iface" persistent-keepalive)
    while read -r peer interval; do
        if [[ "$interval" == off || "$interval" == 0 ]]; then
            # Nothing but status lines may reach stdout.
            wg_call set "$iface" peer "$peer" persistent-keepalive 5 > /dev/null && temporary+=("$peer")
        fi
    done <<< "$keepalives"
    # restore_keepalives: a temporary keepalive has done its work for a peer once that
    # peer completed a handshake; the others keep theirs.
    restore_keepalives() {
        local peer waiting=()
        for peer in ${temporary[@]+"${temporary[@]}"}; do
            if awk -v peer="$peer" '$1 == peer && $2 > 0 { found = 1 } END { exit !found }' <<< "$peers"; then
                wg_call set "$iface" peer "$peer" persistent-keepalive 0 > /dev/null || fail "Could not restore the peer keepalive."
            else
                waiting+=("$peer")
            fi
        done
        temporary=(${waiting[@]+"${waiting[@]}"})
    }
    # traffic: bytes received and sent, summed over the peers that completed a handshake.
    traffic() {
        { printf '%s\n' "$peers"; echo --; wg_call show "$iface" transfer 2>/dev/null; } |
            awk '$1 == "--" { transfer = 1; next }
                 !transfer { handshake[$1] = $2; next }
                 handshake[$1] > 0 { rx += $2; tx += $3 }
                 END { printf "%.0f %.0f\n", rx, tx }'
    }
    # A handshake is renewed only while there is traffic, so its age alone says nothing
    # about a quiet tunnel. The tunnel is stalled when the newest handshake is older
    # than stale_after seconds and what was sent since the peer was last heard got no
    # answer for unanswered_for seconds. It is connected again when the peer answers:
    # a newer handshake, or received bytes.
    stale_after=180
    unanswered_for=10
    started=$SECONDS
    handshake_logged=0
    heard_epoch=0
    heard_rx=0
    heard_tx=0
    unanswered_since=
    stalled=0
    while ! stopping; do
        # A stop asked for while wireguard-go did not answer is still a stop.
        peers=$(wg_call show "$iface" latest-handshakes) || { stopping && break; fail "WireGuard could not query the tunnel handshake."; }
        epoch=$(awk 'BEGIN{m=0} $2>m{m=$2} END{print m}' <<< "$peers")
        restore_keepalives
        if [[ $epoch == 0 ]]; then
            if (( SECONDS - started >= 90 )); then
                fail "No WireGuard peer completed a handshake within 90 seconds."
            fi
            report connecting 'Tunnel up · Waiting for first handshake'
        else
            if [[ $handshake_logged == 0 ]]; then
                log "WireGuard completed its first handshake."
                handshake_logged=1
            fi
            read -r rx tx <<< "$(traffic)"
            if [[ ! "${rx:-}" =~ ^[0-9]+$ || ! "${tx:-}" =~ ^[0-9]+$ ]]; then
                # No reading this time: nothing new is known.
                rx=$heard_rx
                tx=$heard_tx
            fi
            if (( rx > heard_rx )) || [[ $epoch != "$heard_epoch" ]]; then
                heard_epoch=$epoch
                heard_rx=$rx
                heard_tx=$tx
                unanswered_since=
                if [[ $stalled == 1 ]]; then
                    log "The WireGuard peer answers again."
                    stalled=0
                fi
            elif (( tx > heard_tx )) && [[ -z "$unanswered_since" ]]; then
                unanswered_since=$SECONDS
            fi
            age=$(( $(date +%s) - epoch ))
            if [[ $stalled == 0 && -n "$unanswered_since" ]] && (( age > stale_after && SECONDS - unanswered_since >= unanswered_for )); then
                log "The WireGuard peer stopped answering (latest handshake $age seconds ago)."
                stalled=1
            fi
            latest=$(date -r "$epoch" '+%d/%m %H:%M:%S')
            if [[ $stalled == 1 ]]; then
                report stalled 'Tunnel up · The VPN server is not answering' "WireGuard sends and receives nothing back; latest handshake $latest"
            else
                report connected "Tunnel up · Latest handshake $latest"
            fi
        fi
        sleep 2
    done
    log "Stop requested."
else
    # Everything after --config wins over the profile. A rejected login must end the
    # session at once: a profile that says "auth-retry nointeract" would send the same
    # wrong password again and again, which is how accounts get locked. With "none"
    # OpenVPN exits on the rejection, and still signs in again by itself when only a
    # session token expired.
    vpn_args=(--config "$profile" --auth-retry none)
    if [[ -n "$login" ]]; then
        # Written by the service for root only. OpenVPN reads it at start and again
        # whenever it has to authenticate anew, so it stays until the session ends.
        [[ -f "$login" && ! -L "$login" ]] || fail "The VPN service did not provide the login for this profile."
        vpn_args+=(--auth-user-pass "$login")
    fi
    # OpenVPN 2.7 applies DNS by running a script as root, and its compiled-in default
    # lives in the user-writable Homebrew tree. Always name the hook here, after
    # --config, so neither the default nor the profile decides what runs: either the
    # packaged guard and helper, or nothing. An explicit script needs --script-security
    # 2; that is safe only because the policy accepts no directive that names a script.
    # --ignore-unknown-option keeps OpenVPN 2.6 starting (it has no such hook).
    vpn_args+=(--management "$scratch/mgmt" unix --ignore-unknown-option dns-updown)
    # OpenVPN runs the hook as one program path, without arguments.
    if [[ -f "$prefix/libexec/dns-updown" && -x "$prefix/dns-guard.sh" ]]; then
        vpn_args+=(--dns-updown "$prefix/dns-guard.sh" --script-security 2)
    else
        vpn_args+=(--dns-updown disable --script-security 1)
        log "The packaged DNS helper is missing: DNS settings from the VPN are not applied."
    fi
    # Keep only diagnostic categories for the user. Raw client messages may contain private
    # data, so the log gets the category and, where the format cannot carry a secret
    # (option, TLS, certificate and resolver errors, versions, the DNS helper), the line.
    reason() {
        log "OpenVPN: $1"
        echo "$1"
    }
    raw() {
        log "OpenVPN said: $(printf '%s' "$1" | /usr/bin/tr -cd '\11\40-\176' | /usr/bin/cut -c 1-300)"
    }
    # A TLS handshake that gets no answer at all is not a wrong certificate: the
    # server, or the network on the way, drops the packets. UDP is OpenVPN's default;
    # many hotel, office and public networks block it.
    if /usr/bin/awk 'tolower($1) == "proto" && tolower($2) ~ /^tcp/ { tcp = 1 }
                     tolower($1) == "remote" && tolower($4) ~ /^tcp/ { tcp = 1 }
                     END { exit !tcp }' "$profile" 2>/dev/null; then
        no_answer="The VPN server did not answer. It may be down, or this network may block the connection: try another server or another network."
    else
        no_answer="The VPN server did not answer. This network may block OpenVPN over UDP, or the server may be down: try the TCP version of the profile, another server or another network."
    fi
    classify() {
        local line
        while IFS= read -r line; do
            case "$line" in
                *"Initialization Sequence Completed"*) rm -f "$scratch/no-answer"; echo CONNECTED > "$scratch/client-state"; log "OpenVPN: connected.";;
                *"SIGUSR1"*"restarting"*|*"Restart pause"*) echo RECONNECTING > "$scratch/client-state"; log "OpenVPN: restarting.";;
                *AUTH_FAILED*) reason "The VPN server rejected authentication. Check the login of this profile in Edit.";;
                *"Error opening"*auth*|*"could not read Auth"*|*"Failed retrieving username or password"*|*"can't ask for 'Enter Auth "*|*"Error reading "*" from Auth authfile"*) reason "OpenVPN could not read the profile credentials.";;
                *"Enter Private Key Password"*) reason "The private key in this profile is protected by a passphrase, which VARCO cannot ask for.";;
                *"Options error:"*) raw "$line"; reason "OpenVPN rejected a configuration option or could not open a referenced file.";;
                *"TLS key negotiation failed to occur within"*) raw "$line"; : > "$scratch/no-answer"; reason "$no_answer";;
                # The line OpenVPN adds after the one above says nothing more.
                *"TLS Error: TLS handshake failed"*) [[ -f "$scratch/no-answer" ]] || { raw "$line"; reason "OpenVPN TLS negotiation or certificate verification failed."; };;
                *"TLS Error:"*|*"VERIFY ERROR:"*) raw "$line"; rm -f "$scratch/no-answer"; reason "OpenVPN TLS negotiation or certificate verification failed.";;
                *"Cannot resolve host address:"*) raw "$line"; reason "OpenVPN could not resolve the server hostname.";;
                *"Cipher "*" not supported"*|*"Unsupported cipher"*|*"OpenSSL: error"*"unsupported"*|*"Message hash algorithm"*"not found"*) raw "$line"; reason "OpenVPN does not support a cipher or digest this profile asks for.";;
                *"Cannot allocate TUN"*|*"Cannot open TUN"*|*"Error opening utun"*) raw "$line"; reason "OpenVPN could not create the tunnel interface.";;
                *"VARCO dns-guard:"*|*"dns "*" command exited with status "*|*"Failed running"*"dns"*) raw "$line";;
                *" OpenVPN "[0-9]*|*"library versions:"*|*"Exiting due to fatal error"*) raw "$line";;
            esac
        done
    }
    /usr/bin/mkfifo "$scratch/output" || fail "OpenVPN could not create its diagnostic channel."
    classify < "$scratch/output" > "$scratch/reasons" &
    classifier=$!
    "$engine" "${vpn_args[@]}" < /dev/null > "$scratch/output" 2>&1 &
    child=$!
    started=$SECONDS
    confirmed=0
    # progress TEXT [DETAIL]: a stage on the way to a connection. For a tunnel that was
    # confirmed before, every such stage is part of connecting again.
    progress() {
        if [[ $confirmed == 1 ]]; then
            report reconnecting "$@"
        else
            report connecting "$@"
        fi
    }
    while kill -0 "$child" 2>/dev/null; do
        if stopping; then
            log "Stop requested."
            exit 0
        fi
        state=
        if [[ -S "$scratch/mgmt" ]]; then
            state=$(printf 'state\nquit\n' | /usr/bin/nc -w 1 -U "$scratch/mgmt" 2>/dev/null | awk -F, '/^[0-9]+,/{print $2; exit}')
        fi
        if [[ -z "$state" && -s "$scratch/client-state" ]]; then
            read -r state < "$scratch/client-state"
        fi
        # The user reads plain words; OpenVPN's own name for the stage goes to the event log.
        stage="OpenVPN stage: $state"
        if [[ "$state" != CONNECTED && -f "$scratch/no-answer" ]]; then
            # OpenVPN tries again by itself; the user learns why it takes so long.
            progress 'The VPN server is not answering. Retrying…' "$stage"
        else
            case "$state" in
                CONNECTED) confirmed=1; report connected 'Connected · OpenVPN';;
                # OpenVPN restarts also before its first connection (a TLS error, a reset):
                # that tunnel was never up, so it is still connecting, not reconnecting.
                RECONNECTING) if [[ $confirmed == 1 ]]; then report reconnecting 'Reconnecting…'
                              else report connecting 'Retrying the VPN connection…' "$stage"; fi;;
                RESOLVE) progress 'Looking up the VPN server…' "$stage";;
                TCP_CONNECT) progress 'Reaching the VPN server…' "$stage";;
                WAIT) progress 'Waiting for the VPN server…' "$stage";;
                AUTH) progress 'Signing in to the VPN…' "$stage";;
                GET_CONFIG) progress 'Receiving the VPN settings…' "$stage";;
                ASSIGN_IP) progress 'Setting up the tunnel address…' "$stage";;
                ADD_ROUTES) progress 'Adding the VPN routes…' "$stage";;
                *) progress 'Connecting to VPN…';;
            esac
        fi
        if [[ $confirmed == 0 ]] && (( SECONDS - started >= 120 )); then
            if [[ -s "$scratch/reasons" ]]; then fail "$(tail -n 1 "$scratch/reasons")"; fi
            log "No confirmation after 120 seconds (stage: ${state:-management unavailable})."
            fail "OpenVPN did not confirm a connection within 120 seconds."
        fi
        sleep 1
    done
    wait "$child"
    rc=$?
    child=
    log "OpenVPN exited with status $rc."
    [[ -f "$stop" ]] && exit 0
    wait "$classifier"
    if [[ -s "$scratch/reasons" ]]; then
        report failed "$(tail -n 1 "$scratch/reasons")"
        exit 1
    fi
    # The exit status is in the log line above.
    report failed "OpenVPN exited before disconnect was requested."
    exit 1
fi
