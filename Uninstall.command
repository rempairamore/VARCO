#!/bin/bash
# Removes VARCO from this Mac: the VPN service (a LaunchDaemon that runs as root), its
# protected runtime, the app, the log of the service and the Installer receipt. Your
# profiles, saved logins and preferences are removed only if you say so when asked.
#
# Run it as yourself: double-click it, or "bash Uninstall.command" in Terminal. It asks
# for the administrator password once, through sudo, for the system part.
#
#   bash Uninstall.command --list    print what would be removed, and remove nothing
#
# Every path that is removed is written out in full, where it is removed: nothing is
# put together from variables, except your home folder in front of the fixed name of
# the VARCO folder. Tests/test_project.py holds this script to that.
set -u

list_only=
case "${1:-}" in
    "") ;;
    --list) list_only=1;;
    *) echo "Usage: bash Uninstall.command [--list]"; exit 2;;
esac

/bin/cat <<'TEXT'
This removes VARCO from this Mac:

  the VPN service         local.varcovpn.tunnelservice (stopped first)
                          /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist
  the VPN engines         /Library/PrivilegedHelperTools/local.varcovpn.runtime
  the app                 /Applications/VARCO.app
  the log of the service  /Library/Logs/VARCO
  the Installer receipt   local.varcovpn.package

Only if you also say yes to the second question:

  your profiles and VPN configurations  ~/Library/Application Support/VarcoVPN
  your VARCO preferences                local.varcovpn.client
  the VPN logins saved in the Keychain  local.varcovpn.client.openvpn

Homebrew and what you installed with it (openvpn, wireguard-tools, wireguard-go,
knock) are not touched.
TEXT
if [[ -n "$list_only" ]]; then
    echo
    echo "Nothing was removed."
    exit 0
fi
echo

if [[ $EUID == 0 ]]; then
    echo "Run this as yourself, without sudo: it asks for the administrator password when it needs it."
    exit 1
fi
case "${HOME:-}" in
    /?*) ;;
    *) echo "HOME is not set to your home folder. Nothing was removed."; exit 1;;
esac
if /usr/bin/pgrep -x VARCO > /dev/null 2>&1; then
    echo "VARCO is running. Quit it first (the VARCO icon in the menu bar, then Quit), and run this again."
    echo "Nothing was removed."
    exit 1
fi

# ask QUESTION: true for an answer that begins with y or Y. Anything else is a no.
ask() {
    local answer=
    printf '%s [y/N] ' "$1"
    read -r answer || answer=
    [[ "$answer" == [yY]* ]]
}

if ! ask "Remove VARCO from this Mac?"; then
    echo "Nothing was removed."
    exit 0
fi
remove_data=
if ask "Also remove your profiles, saved VPN logins and preferences? They cannot be brought back."; then
    remove_data=1
fi
echo

# The system part, run as root by the one sudo call below. It is text, not a file, so
# what root runs is what this script holds at this moment.
root_steps=
IFS= read -r -d '' root_steps <<'ROOT' || true
set -u
job=system/local.varcovpn.tunnelservice
failed=0
loaded() { /bin/launchctl print "$job" > /dev/null 2>&1; }
supervising() { /bin/ls -d /private/var/run/varco.* > /dev/null 2>&1; }
there() { [[ -e "$1" || -L "$1" ]]; }
# said PATH: after its removal was tried, one line about how that went.
said() {
    if there "$1"; then
        echo "  COULD NOT REMOVE  $1"
        failed=1
    else
        echo "  removed           $1"
    fi
}
absent() { echo "  was not there     $1"; }

if loaded; then
    /bin/launchctl bootout "$job" > /dev/null 2>&1
    # bootout can return while launchd is still stopping the job. Wait up to 10 seconds.
    attempt=0
    while loaded && (( attempt++ < 20 )); do /bin/sleep 0.5; done
    if loaded; then
        echo "  The VPN service did not stop. Restart the Mac, then run Uninstall.command again."
        echo "  Nothing was removed."
        exit 1
    fi
    echo "  stopped           the VPN service"
else
    echo "  was not running   the VPN service"
fi
# A tunnel that was still up is taken down by its supervisor, which notices that the
# service is gone and needs the engines for that. Its teardown is bounded: wait for it
# before the engines are removed.
if supervising; then echo "  waiting           for the VPN session to close (up to 45 seconds)"; fi
attempt=0
while supervising && (( attempt++ < 90 )); do /bin/sleep 0.5; done
if supervising; then
    echo "  A VPN session of VARCO is still closing. Restart the Mac afterwards to be sure it is gone."
fi

if there /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist; then
    /bin/rm -f /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist
    said /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist
else
    absent /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist
fi
if there /Library/PrivilegedHelperTools/local.varcovpn.runtime; then
    /bin/rm -rf /Library/PrivilegedHelperTools/local.varcovpn.runtime
    said /Library/PrivilegedHelperTools/local.varcovpn.runtime
else
    absent /Library/PrivilegedHelperTools/local.varcovpn.runtime
fi
if there /Applications/VARCO.app; then
    /bin/rm -rf /Applications/VARCO.app
    said /Applications/VARCO.app
else
    absent /Applications/VARCO.app
fi
if there /Library/Logs/VARCO; then
    /bin/rm -rf /Library/Logs/VARCO
    said /Library/Logs/VARCO
else
    absent /Library/Logs/VARCO
fi
# The lock directory of the DNS hook. macOS empties /var/run at every start anyway.
if there /private/var/run/varco-dns-lock; then
    /bin/rm -rf /private/var/run/varco-dns-lock
    said /private/var/run/varco-dns-lock
fi
if /usr/sbin/pkgutil --pkg-info local.varcovpn.package > /dev/null 2>&1; then
    if /usr/sbin/pkgutil --forget local.varcovpn.package > /dev/null 2>&1; then
        echo "  forgotten         the Installer receipt local.varcovpn.package"
    else
        echo "  COULD NOT FORGET  the Installer receipt local.varcovpn.package"
        failed=1
    fi
else
    echo "  was not there     the Installer receipt local.varcovpn.package"
fi
exit "$failed"
ROOT

echo "The system part needs an administrator."
/usr/bin/sudo -p "Password of %p, to remove VARCO: " /bin/bash -c "$root_steps"
system_status=$?
if [[ $system_status != 0 ]]; then
    echo
    echo "The system part did not complete (see above). Your profiles, logins and preferences were left alone."
    exit 1
fi

if [[ -n "$remove_data" ]]; then
    echo
    if [[ -e "$HOME/Library/Application Support/VarcoVPN" || -L "$HOME/Library/Application Support/VarcoVPN" ]]; then
        /bin/rm -rf "$HOME/Library/Application Support/VarcoVPN"
        if [[ -e "$HOME/Library/Application Support/VarcoVPN" ]]; then
            echo "  COULD NOT REMOVE  $HOME/Library/Application Support/VarcoVPN"
        else
            echo "  removed           $HOME/Library/Application Support/VarcoVPN"
        fi
    else
        echo "  was not there     $HOME/Library/Application Support/VarcoVPN"
    fi
    # Through defaults, not by removing the file: macOS keeps preferences in memory too.
    if /usr/bin/defaults delete local.varcovpn.client > /dev/null 2>&1; then
        echo "  removed           the preferences local.varcovpn.client"
    else
        echo "  was not there     the preferences local.varcovpn.client"
    fi
    # One item per profile with a saved login. Each call removes one.
    logins=0
    while (( logins < 200 )) && /usr/bin/security delete-generic-password -s local.varcovpn.client.openvpn > /dev/null 2>&1; do
        logins=$(( logins + 1 ))
    done
    echo "  removed           $logins saved VPN login(s) from the Keychain"
else
    echo
    echo "Your profiles, saved VPN logins and preferences were kept."
fi

echo
echo "VARCO was removed. If it was set to start at login and is still listed under"
echo "Login Items in System Settings (General), remove it there."
