#!/bin/bash
# Runs as root: OpenVPN calls it (--dns-updown) when a tunnel has DNS settings to
# apply or remove. It hands over to the copy of OpenVPN's own dns-updown script that
# the package installed next to it, never to the one in the Homebrew tree.
#
# OpenVPN starts it without PATH, so bash would fall back to a default that begins
# in a user-writable tree and ends with the current directory. The values in the
# environment come from the profile or are pushed by the VPN server. Pin the
# environment and refuse anything that is not a plain address or domain name before
# the script below builds scutil commands from them.
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
unset dns_vars_file CDPATH
here=${0%/*}
upstream="$here/libexec/dns-updown"
lockdir=/private/var/run/varco-dns-lock

refuse() {
    # OpenVPN's output is classified by tunnel.sh, which logs lines with this prefix.
    echo "VARCO dns-guard: $1"
    exit 1
}

plain() {
    # $1 value, $2 characters allowed
    [[ -n "$1" && "$1" != *[!$2]* ]]
}

cd / || refuse "cannot leave the profile directory"
[[ -f "$upstream" ]] || refuse "the packaged DNS helper is missing"
case "${script_type:-}" in
    dns-up|dns-down) ;;
    *) refuse "unexpected call type";;
esac
plain "${dev:-}" 'A-Za-z0-9' || refuse "unexpected interface name"

for name in ${!dns_*}; do
    value=${!name}
    case "$name" in
        dns_search_domain_*|dns_server_*_resolve_domain_*|dns_server_*_sni)
            plain "$value" 'A-Za-z0-9._-' || refuse "$name is not a plain domain name";;
        dns_server_*_address_*)
            plain "$value" '0-9A-Fa-f:.' || refuse "$name is not an IP address";;
        dns_server_*_port_*)
            plain "$value" '0-9' || refuse "$name is not a port number";;
        dns_server_*_dnssec|dns_server_*_transport)
            plain "$value" 'A-Za-z' || refuse "$name is not a known setting";;
        *)
            refuse "unexpected variable $name";;
    esac
done

# The script takes a lock in this directory. Root-only, so no other account can hold
# the lock and keep DNS from being applied.
/bin/mkdir -p -m 0700 "$lockdir" || refuse "cannot create the lock directory"
exec /bin/bash "$upstream"
