"""Offline regression tests for the bundled session controllers (no root or network)."""
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
RES = PROJECT / "Resources"
# A syntactically valid WireGuard key that belongs to nobody.
FAKE_KEY = "YAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
# The codes of the status contract, in the order Resources/relay.sh documents them.
CODES = ["checking", "knocking", "authorizing", "connecting", "reconnecting", "connected",
         "stalled", "stopping", "disconnected", "failed"]
# A status line as a worker prints it: code<TAB>text[<TAB>detail].
WIRE_LINE = re.compile(r"(%s)\t[^\t]+(\t[^\t]+)?" % "|".join(CODES))


class SessionTests(unittest.TestCase):
    def setUp(self):
        # Not under TMPDIR: the stand-in OpenVPN binds a Unix socket below the sandbox,
        # and a socket path holds only 103 bytes.
        base = "/private/tmp" if os.path.isdir("/private/tmp") else None
        self.tmp = tempfile.TemporaryDirectory(prefix="varco-test-", dir=base)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        # A sandbox inside the project would be archived and committed with it.
        self.assertNotIn(PROJECT, self.root.resolve().parents,
                         "The temporary directory is inside the project: point TMPDIR somewhere else.")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.run = self.root / "session"
        self.run.mkdir()
        self.trace = self.root / "trace"
        self.trace.touch()
        self.config = self.root / "office 'one'.conf"
        self.config.write_text("[Interface]\n")
        self.env = dict(os.environ, TRACE=str(self.trace), TESTROOT=str(self.root))
        # Stand-ins for the two halves of the privileged chain. They keep the contracts of
        # Service/Client/main.swift and Service/Session.swift: the client reads the
        # profile and, for a session marked with auth-request, the login from its standard
        # input; the service writes both into a directory of its own, starts tunnel.sh
        # with the arguments Session.start passes, writes the stop marker when the client
        # asks or goes away, and removes its directory when the supervisor exits.
        self.script("vpn-launch", """
if [[ -n "${SERVICE_UNAVAILABLE:-}" ]]; then printf 'failed\\t%s\\n' "Cannot reach the approved VARCO service."; exit 1; fi
echo start-service >> "$TRACE"
kind=$1 profile=$2 session=$3
echo $$ > "$TESTROOT/client.pid"
# What travels in the XPC start message.
request=$(/usr/bin/mktemp -d "$TESTROOT/request.XXXXXXXX")
/bin/cp "$profile" "$request/configuration" 2>/dev/null || { printf 'failed\\t%s\\n' "Could not read the configuration or a referenced certificate or key."; exit 1; }
if [[ "$kind" == openvpn && -f "$session/auth-request" ]]; then /usr/bin/head -n 2 > "$request/credentials"; fi
/bin/bash "$TESTROOT/bin/varco-service" "$kind" "$request" $$ < /dev/null &
service=$!
while kill -0 "$service" 2>/dev/null; do
    # poll(stop:) once the user's session asks for it or is gone.
    # IGNORE_STOP: a client that no longer serves the marker (it still notices a removed session).
    if [[ ( -z "${IGNORE_STOP:-}" && -f "$session/stop" ) || ! -d "$session" ]]; then : > "$request/stop"; fi
    sleep 0.05
done
wait "$service"
""")
        self.script("varco-service", """
kind=$1 request=$2 client=$3
echo $$ > "$TESTROOT/service.pid"
engine=wg-quick
config=profile.conf
if [[ "$kind" == openvpn ]]; then engine=openvpn; config=profile.ovpn; fi
umask 077
dir=$(/usr/bin/mktemp -d "$TESTROOT/varco-session-XXXXXXXX")
/bin/mv "$request/configuration" "$dir/$config"
arguments=("$kind" "$dir/$config" "$TESTROOT" "$TESTROOT/bin/$engine" "$TESTROOT/bin/wg" "$dir/stop")
if [[ -f "$request/credentials" ]]; then
    /bin/mv "$request/credentials" "$dir/login"
    arguments+=("$dir/login")
fi
printf '%s\\n' "${arguments[@]}" > "$TESTROOT/tunnel-arguments"
# The service gives the supervisor its diagnostic log as standard error.
VARCO_SERVICE_PID=$$ /bin/bash "$TESTROOT/tunnel.sh" "${arguments[@]}" < /dev/null 2>> "$TESTROOT/service.log" &
supervisor=$!
while kill -0 "$supervisor" 2>/dev/null; do
    # Session.cancel: the client asked for the stop, or its connection is gone.
    if [[ -f "$request/stop" ]] || ! kill -0 "$client" 2>/dev/null; then : > "$dir/stop"; fi
    sleep 0.05
done
wait "$supervisor"
rc=$?
/bin/rm -rf "$dir" "$request"
[[ $rc == 0 ]] || exit 1
""")
        # The login of a session is on descriptor 3 of session.sh. Nothing but vpn-launch
        # may find it on its standard input or inherit the descriptor.
        self.script("knock", '''
printf "knock %s\\n" "$*" >> "$TRACE"
printf 'knock stdin=[%s]\\n' "$(/bin/cat)" >> "$TESTROOT/descriptors"
if { : <&3; } 2>/dev/null; then echo "knock inherited descriptor 3" >> "$TESTROOT/descriptors"; fi
exit "${KNOCK_RC:-0}"''')
        self.script("wg-quick", '''
name=$(basename "$2" .conf)
printf '%s %s\\n' "$1" "$name" >> "$TRACE"
if [[ "$1" == up ]]; then
    printf '%s\n' "${WG_ENDPOINT_RESOLUTION_RETRIES-unset}" > "$TESTROOT/wg-retries"
    echo "[#] wireguard-go utun" >&2
    if [[ -n "${FAIL_UP:-}" ]]; then
        echo "Key is not the correct length or format: \\`$FAKE_KEY'" >&2
        exit 1
    fi
    echo utun77 > "$TESTROOT/$name.name"
    : > "$TESTROOT/utun77.sock"
elif [[ -n "${HANG_DOWN:-}" ]]; then
    while :; do sleep .05; done
elif [[ -z "${FAIL_DOWN:-}" ]]; then
    # What the real wg-quick prints on a successful down.
    echo "[+] Interface for $name is utun77" >&2
    echo "[#] rm -f /var/run/wireguard/utun77.sock" >&2
elif [[ -n "${FAIL_DOWN:-}" ]]; then
    echo "wg-quick: \\`$name' is not a WireGuard interface" >&2
    exit 1
fi''')
        # HANG_PROBE: "wg show <interface>" never returns (a wireguard-go that stopped
        # answering). <root>/hang-wg: every query of the session never returns.
        self.script("wg", '''
if [[ -n "${HANG_PROBE:-}" && "$#" == 2 ]] || [[ -f "$TESTROOT/hang-wg" ]]; then while :; do sleep .05; done; fi
[[ -z "${WG_DEAD:-}" || "$#" != 2 ]] || exit 1
echo "peer 0"''')
        self.script("ifconfig", 'test -n "${INTERFACE_STAYS:-}"')
        self.script("openvpn", '''
echo "openvpn start" >> "$TRACE"
trap 'echo "openvpn stopped" >> "$TRACE"; exit 0' TERM
while :; do sleep .05; done''')
        # The port check. PROBE_OPEN: "yes", "after-knock" (open once a knock was sent),
        # "unresolved" (the message of nc for a name it cannot look up) or closed.
        self.script("nc", '''
[[ "$#" == 7 && "$*" == "-zv -G 1 -w 1 check.example 443" ]] || exit 2
echo "probe" >> "$TESTROOT/probes"
case "${PROBE_OPEN:-}" in
    yes) exit 0;;
    after-knock) /usr/bin/grep -q "^knock " "$TRACE";;
    unresolved) echo "nc: getaddrinfo: nodename nor servname provided, or not known" >&2; exit 1;;
    *) echo "nc: connectx to check.example port 443 (tcp) failed: Operation timed out" >&2; exit 1;;
esac''')
        # What the copies under test get in place of the installed programs and the
        # system paths. A substitution that finds nothing fails the test: the worker
        # would run the real thing.
        substitutions = {
            "session.sh": [
                ('$resources/../MacOS/vpn-launch', str(self.bin / "vpn-launch")),
                ("/usr/bin/nc -zv", str(self.bin / "nc") + " -zv"),
                # Keep a copy of everything vpn-launch, the service and tunnel.sh print
                # for relay.sh: check_contract reads it after every test.
                ('| /bin/bash "$resources/relay.sh"',
                 '| /usr/bin/tee -a "' + str(self.root / "wire") + '" 3<&- | /bin/bash "$resources/relay.sh"'),
            ],
            "tunnel.sh": [
                ("/private/var/run", str(self.root)),
                ("/var/run/wireguard", str(self.root)),
                ("/sbin/ifconfig", str(self.bin / "ifconfig")),
            ],
            "relay.sh": [],
            "dns-guard.sh": [("/private/var/run", str(self.root))],
        }
        for file, changes in substitutions.items():
            src = (RES / file).read_text()
            for old, new in changes:
                self.assertIn(old, src, "%s no longer contains %r: update the test harness" % (file, old))
                src = src.replace(old, new)
            # Nothing a copy runs or writes may be left pointing at the system.
            for path in ["/var/run", "/sbin/ifconfig", "MacOS/vpn-launch"]:
                self.assertNotIn(path, self.uncommented(src), "%s still names %s" % (file, path))
            (self.root / file).write_text(src)
        # The package installs the guard executable; OpenVPN runs it as a program.
        (self.root / "dns-guard.sh").chmod(0o755)
        self.log = self.root / "service.log"
        self.wire = self.root / "wire"
        self.env["FAKE_KEY"] = FAKE_KEY
        # Registered after the temporary directory, so it runs before that is removed,
        # and after the workers of the test were stopped.
        self.addCleanup(self.check_contract)

    @staticmethod
    def uncommented(source):
        """A script without its comment lines."""
        return "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("#"))

    def script(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o700)

    def patch(self, file, old, new):
        """Change the copy of a worker under test, for example to shorten one of its waits."""
        path = self.root / file
        source = path.read_text()
        self.assertEqual(source.count(old), 1, "%s no longer contains %r" % (file, old))
        path.write_text(source.replace(old, new))

    def launch(self, kind="wireguard", knock=True, check_host="check.example", check_port="443", login=None, pause="0", **env):
        """Start session.sh the way Model.connect does. A login goes to its standard input."""
        if login is not None:
            (self.run / "auth-request").touch()
        proc = subprocess.Popen(
            ["/bin/bash", str(self.root / "session.sh"), str(self.run), kind, str(self.config),
             "test.example" if knock else "", "100", pause,
             str(self.bin / "knock"), check_host, check_port, "123:tcp", "456:udp"],
            env=dict(self.env, **env), stdin=subprocess.DEVNULL if login is None else subprocess.PIPE,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            # Without a controlling terminal, as the app starts it. From a Terminal window
            # OpenVPN would otherwise ask for a missing login on /dev/tty and wait.
            start_new_session=True)
        if login is not None:
            proc.stdin.write(login.encode())
            proc.stdin.close()
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        return proc

    def tunnel_arguments(self):
        return (self.root / "tunnel-arguments").read_text().splitlines()

    def service_directories(self):
        return sorted(p.name for p in self.root.glob("varco-session-*"))

    def user_visible_text(self):
        """Everything a process of the user can read: the session directory, the trace and the log."""
        parts = [p.read_text(errors="replace") for p in self.run.iterdir() if p.is_file()]
        parts += [self.trace.read_text(), self.log.read_text() if self.log.exists() else ""]
        return "\n".join(parts)

    def await_text(self, file, needle, within=6):
        until = time.monotonic() + within
        while time.monotonic() < until:
            if file.exists() and needle in file.read_text():
                return
            time.sleep(.03)
        self.fail("Timeout waiting for " + needle)

    # The status contract (described at the top of Resources/relay.sh)

    def status(self):
        """The published state of the session: (code, text)."""
        content = (self.run / "status").read_text()
        self.assertRegex(content, r"\A[a-z]+\t[^\t\n]+\n\Z")
        code, text = content.rstrip("\n").split("\t")
        return code, text

    def events(self):
        """The event log of the session: [(code, text)]."""
        entries = []
        for line in (self.run / "events").read_text().splitlines():
            epoch, code, text = line.split("\t")
            self.assertTrue(epoch.isdigit(), line)
            entries.append((code, text))
        return entries

    def await_status(self, code, needle="", within=6):
        """Wait until the session is in this state and its text contains the needle."""
        until = time.monotonic() + within
        seen = None
        while time.monotonic() < until:
            if (self.run / "status").exists():
                seen = (self.run / "status").read_text().rstrip("\n").split("\t")
                if seen[0] == code and needle in seen[-1]:
                    return
            time.sleep(.03)
        self.fail("Timeout waiting for the status %s %r; the last one was %r" % (code, needle, seen))

    def assert_failed(self, needle):
        code, text = self.status()
        self.assertEqual(code, "failed", text)
        self.assertIn(needle, text)

    def check_contract(self):
        """Whatever a test did, the workers kept the contract: known codes, tagged lines, one event per change."""
        if self.wire.exists():
            printed = self.wire.read_text()
            # A worker that was killed may have left a line unfinished.
            for line in printed[:printed.rfind("\n") + 1].splitlines():
                self.assertIsNotNone(WIRE_LINE.fullmatch(line), "A worker printed a line outside the status contract: %r" % line)
        if (self.run / "status").exists():
            self.assertIn(self.status()[0], CODES)
        if (self.run / "events").exists():
            entries = self.events()
            for code, text in entries:
                self.assertIn(code, CODES, text)
                self.assertTrue(text)
            for earlier, later in zip(entries, entries[1:]):
                self.assertNotEqual(earlier, later, "The same state was logged twice in a row")
        if (self.run / "finished").exists():
            self.assertIn(self.status()[0], ["disconnected", "failed"], "A session finished in a state that is not final")

    def test_every_status_a_worker_names_is_a_known_code(self):
        relay = (RES / "relay.sh").read_text()
        self.assertEqual(re.search(r'^status_codes="([^"]*)"$', relay, re.M).group(1).split(), CODES)
        # The comment that documents the contract lists each code.
        for code in CODES:
            self.assertRegex(relay, r"(?m)^#   %s +\S" % code)
        used = {}
        for file, call in [("tunnel.sh", "report"), ("session.sh", "publish"), ("session.sh", "finish"), ("session.sh", "note")]:
            source = (RES / file).read_text()
            names = re.findall(r"(?m)^[^#\n]*?\b%s +([^ \n;]+)" % call, source)
            used[(file, call)] = names
            for name in names:
                # finish() hands its own first argument to publish.
                if (file, call, name) == ("session.sh", "publish", '"$1"'):
                    continue
                self.assertIn(name, CODES, "%s: %s %s" % (file, call, name))
        self.assertGreaterEqual(len(used[("tunnel.sh", "report")]), 12)
        self.assertGreaterEqual(len(used[("session.sh", "publish")]), 6)
        self.assertGreaterEqual(len(used[("session.sh", "note")]), 6)
        self.assertEqual(sorted(set(used[("session.sh", "finish")])), ["disconnected", "failed"])
        # Under a UTF-8 locale bash 3.2 takes the first byte of a non-ASCII character that
        # follows a variable as part of its name: "$host…" is then an unbound variable.
        for file in RES.glob("*.sh"):
            for line in file.read_text().splitlines():
                self.assertIsNone(re.search(r"\$[A-Za-z_][A-Za-z_0-9]*[^\x00-\x7f]", line), "%s: %s" % (file.name, line))
        # tunnel.sh has no other way to write a line for the user.
        tunnel = (RES / "tunnel.sh").read_text()
        self.assertNotIn("VPN_ERROR", tunnel)
        self.assertNotIn("VARCO_TUNNEL_STOPPED", tunnel)

    def relay(self, lines):
        """Run relay.sh on these lines the way session.sh does."""
        done = subprocess.run(["/bin/bash", str(self.root / "relay.sh"), str(self.run)], input="".join(l + "\n" for l in lines),
                              env=dict(self.env, LC_ALL="C"), capture_output=True, text=True, timeout=10)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "", ""))

    def test_relay_publishes_only_lines_that_keep_the_contract(self):
        outside = [
            "Connected · OpenVPN",            # the format of 0.7.3: text without a code
            "VPN_ERROR The engine failed.",        # its error marker
            "VARCO_TUNNEL_STOPPED",                # its end marker
            "bogus\tAn unknown code",
            "CONNECTED\tThe wrong case",
            "connected OpenVPN\tA code with more in its field",
            "connected",                           # a code without a text
            "connected\t",
            "\tNo code",
            "",
        ]
        self.relay(outside)
        self.assertEqual(sorted(p.name for p in self.run.iterdir()), [])
        self.relay(["connecting\tSigning in to the VPN…\tOpenVPN stage: AUTH"] + outside + ["connected\tConnected · OpenVPN"] + outside)
        self.assertEqual(self.status(), ("connected", "Connected · OpenVPN"))
        # The event log has the detail where a line carries one.
        self.assertEqual(self.events(), [("connecting", "OpenVPN stage: AUTH"), ("connected", "Connected · OpenVPN")])
        self.assertFalse((self.run / "vpn-error").exists())

    def test_relay_logs_a_state_once_and_leaves_the_end_to_session_sh(self):
        handshake = "connected\tTunnel up · Latest handshake 29/11 10:00:02"
        self.relay(["connecting\tTunnel up · Waiting for first handshake"] * 3 + [handshake] * 4 +
                   ["failed\tfirst reason", "disconnected\tDisconnected", "failed\tThe last reason."])
        # Neither final code is published by the relay: session.sh ends the session.
        self.assertEqual(self.status(), ("connected", "Tunnel up · Latest handshake 29/11 10:00:02"))
        self.assertEqual(self.events(), [("connecting", "Tunnel up · Waiting for first handshake"),
                                         ("connected", "Tunnel up · Latest handshake 29/11 10:00:02")])
        self.assertEqual((self.run / "vpn-error").read_text(), "The last reason.\n")
        self.assertFalse((self.run / "finished").exists())
        self.assertEqual(sorted(p.name for p in self.run.iterdir()), ["events", "status", "vpn-error"])

    def test_session_reports_each_step_with_its_code(self):
        self.session_reports_each_step()

    def test_session_reports_the_same_whatever_the_locale(self):
        # The app normally has no locale at all; started from a terminal it has this one,
        # under which bash 3.2 parses the non-ASCII characters of the scripts differently.
        self.session_reports_each_step(LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8")

    def session_reports_each_step(self, **locale):
        p = self.launch(**locale)
        self.await_status("connecting", "first handshake")
        self.assertEqual(self.status(), ("connecting", "Tunnel up · Waiting for first handshake"))
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertTrue((self.run / "finished").exists())
        self.assertEqual(self.events(), [
            # The user reads "Checking check.example:443…"; the command is for the log.
            ("checking", "Checking check.example TCP 443 (nc -zv -G 1 -w 1)"),
            ("checking", "TCP check failed"),
            ("knocking", "Sending knock sequence…"),
            ("knocking", "Knock sequence sent"),
            # The port is asked again after the knock. Still closed, the VPN is tried anyway.
            ("knocking", "Port still closed after knocking (TCP check failed)"),
            ("authorizing", "Contacting the approved VPN service…"),
            ("connecting", "Starting WireGuard…"),
            ("connecting", "Tunnel up · Waiting for first handshake"),
            ("disconnected", "Disconnected"),
        ])
        self.assertEqual(self.wire.read_text().splitlines()[0], "connecting\tStarting WireGuard…")

    def test_session_without_the_relay_script_still_ends_with_a_status(self):
        # session.sh takes publish from relay.sh. Without it nothing could report, and the
        # app would wait for a worker that says nothing.
        (self.root / "relay.sh").unlink()
        self.assertEqual(self.launch(knock=False).wait(4), 1)
        self.assertEqual(self.status(), ("failed", "A part of VARCO is missing. Install VARCO again."))
        self.assertTrue((self.run / "finished").exists())
        self.assertEqual(self.trace.read_text(), "")

    def test_port_check_is_shown_in_plain_words(self):
        # A check that does not return keeps the session at this step.
        self.script("nc", 'while [[ ! -f "$TESTROOT/answer" ]]; do sleep .05; done; exit 2')
        p = self.launch(check_host="fd00::7", check_port="8443")
        self.await_status("checking")
        self.assertEqual(self.status(), ("checking", "Checking [fd00::7]:8443…"))
        # The command line is in the log, not in what the user reads.
        self.assertEqual(self.events(), [("checking", "Checking fd00::7 TCP 8443 (nc -zv -G 1 -w 1)")])
        (self.root / "answer").touch()
        self.assertNotEqual(p.wait(5), 0)
        self.assertEqual(self.status(), ("failed", "Port check unavailable. Verify the endpoint and app installation."))
        self.assertTrue((self.run / "finished").exists())
        self.assertEqual(self.trace.read_text(), "")

    def management_openvpn(self):
        """An OpenVPN whose management socket reports the stage written in <root>/stage."""
        server = self.root / "management.py"
        server.write_text('''
import signal, socket, sys
from pathlib import Path
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
path = sys.argv[sys.argv.index("--management") + 1]
listener = socket.socket(socket.AF_UNIX)
listener.bind(path)
listener.listen()
while True:
    peer, _ = listener.accept()
    peer.recv(64)
    stage = Path(sys.argv[1]).read_text().strip()
    peer.sendall((">INFO:OpenVPN Management Interface\\r\\n1700000000,%s,,,,,,\\r\\nEND\\r\\n" % stage).encode())
    peer.close()
''')
        self.stage = self.root / "stage"
        self.stage.write_text("RESOLVE\n")
        self.script("openvpn", 'exec "%s" -B "%s" "%s" "$@"' % (sys.executable, server, self.stage))

    def test_openvpn_stages_are_plain_words_with_the_stage_in_the_log(self):
        self.management_openvpn()
        p = self.launch(kind="openvpn", knock=False)
        stages = [("RESOLVE", "connecting", "Looking up the VPN server…"),
                  ("AUTH", "connecting", "Signing in to the VPN…"),
                  ("GET_CONFIG", "connecting", "Receiving the VPN settings…"),
                  ("SOMETHING_NEW", "connecting", "Connecting to VPN…"),
                  ("CONNECTED", "connected", "Connected · OpenVPN"),
                  ("RECONNECTING", "reconnecting", "Reconnecting…"),
                  # Once confirmed, every stage before the next confirmation is connecting again.
                  ("WAIT", "reconnecting", "Waiting for the VPN server…"),
                  ("AUTH", "reconnecting", "Signing in to the VPN…"),
                  ("SOMETHING_NEW", "reconnecting", "Connecting to VPN…"),
                  ("CONNECTED", "connected", "Connected · OpenVPN")]
        for stage, code, text in stages:
            self.stage.write_text(stage + "\n")
            self.await_status(code, text)
            self.assertEqual(self.status(), (code, text))
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        logged = self.events()
        for stage in ["RESOLVE", "AUTH", "GET_CONFIG"]:
            self.assertIn(("connecting", "OpenVPN stage: " + stage), logged)
        # No name of a stage is what the user reads.
        self.assertNotIn("GET_CONFIG", "".join(line.split("\t")[1] for line in self.wire.read_text().splitlines()))
        self.assertEqual(logged[-1], ("disconnected", "Disconnected"))

    def test_wireguard_knock_and_cleanup(self):
        p = self.launch()
        self.await_status("connecting", "first handshake")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        knock, auth, up, down = self.trace.read_text().splitlines()
        self.assertEqual(auth, "start-service")
        self.assertEqual(knock, "knock -d 100 test.example 123:tcp 456:udp")
        self.assertEqual(up.replace("up ", "down "), down)

    # The login of an OpenVPN profile

    def login_reading_openvpn(self):
        """An OpenVPN that reports how it was given the login, never the login itself."""
        self.script("openvpn", """
while [[ $# -gt 0 && "$1" != --auth-user-pass ]]; do shift; done
if [[ $# -lt 2 ]]; then echo "no login file" >> "$TRACE"; exit 1; fi
file=$2
kind=other
[[ -f "$file" && ! -L "$file" ]] && kind=regular
echo "login $kind mode=$(/usr/bin/stat -f %Lp "$file") directory-mode=$(/usr/bin/stat -f %Lp "${file%/*}")" >> "$TRACE"
{ IFS= read -r name && IFS= read -r pass; } < "$file"
[[ "$name" == "test user" && "$pass" == "dummy pass#word" ]] || exit 1
echo authenticated >> "$TRACE"
trap 'exit 0' TERM
while :; do sleep .05; done""")

    def test_openvpn_login_is_a_private_file_of_the_service(self):
        self.login_reading_openvpn()
        p = self.launch(kind="openvpn", login="test user\ndummy pass#word\n")
        self.await_text(self.trace, "authenticated")
        self.assertIn("login regular mode=600 directory-mode=700", self.trace.read_text())
        # The path of the file is the seventh argument, in the directory that holds the stop marker.
        arguments = self.tunnel_arguments()
        self.assertEqual(len(arguments), 7)
        self.assertEqual(arguments[0], "openvpn")
        self.assertEqual(Path(arguments[6]).name, "login")
        self.assertEqual(Path(arguments[6]).parent, Path(arguments[5]).parent)
        self.assertEqual(Path(arguments[5]).parent.name, self.service_directories()[0])
        self.assertNotEqual(Path(arguments[5]).parent, self.run)
        self.assertTrue(Path(arguments[6]).is_file())
        # Nothing the user can read holds the login, and no channel is published for it.
        self.assertFalse((self.run / "auth-endpoint").exists())
        self.assertEqual(list(self.root.glob("varco-auth.*")), [])
        visible = self.user_visible_text()
        self.assertNotIn("dummy", visible)
        self.assertNotIn("test user", visible)
        # Neither the port check nor the knock saw it.
        self.assertEqual((self.root / "descriptors").read_text(), "knock stdin=[]\n")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertFalse(Path(arguments[6]).exists())
        self.assertEqual(self.service_directories(), [])
        self.assertNotIn("dummy", self.user_visible_text())

    def test_openvpn_login_is_removed_when_the_service_dies(self):
        self.login_reading_openvpn()
        p = self.launch(kind="openvpn", knock=False, login="test user\ndummy pass#word\n")
        self.await_text(self.trace, "authenticated")
        login = Path(self.tunnel_arguments()[6])
        self.assertTrue(login.is_file())
        # Nobody is left to remove the session directory, so the supervisor removes the login.
        os.kill(int((self.root / "service.pid").read_text()), 9)
        self.assertNotEqual(p.wait(8), 0)
        self.await_text(self.log, "Supervisor finished (exit 0).")
        self.assertFalse(login.exists())
        self.assertEqual(self.scratch_directories(), [])

    def test_openvpn_without_login_gets_no_login_file(self):
        args = self.record_openvpn_arguments()
        self.assertNotIn("--auth-user-pass", args)
        self.assertEqual(len(self.tunnel_arguments()), 6)

    def test_missing_login_file_is_reported(self):
        self.script("varco-service", (self.bin / "varco-service").read_text().replace('/bin/mv "$request/credentials" "$dir/login"', ':'))
        p = self.launch(kind="openvpn", knock=False, login="test user\ndummy pass#word\n")
        self.assertNotEqual(p.wait(5), 0)
        self.assert_failed("did not provide the login")
        self.assertNotIn("openvpn start", self.trace.read_text())

    def test_rejected_login_is_never_sent_again(self):
        # A profile may say "auth-retry nointeract": OpenVPN then repeats the rejected login
        # until something stops it. The supervisor's own option comes later and wins.
        self.config.write_text("client\nauth-user-pass\nauth-retry nointeract\n")
        self.script("openvpn", """
policy=nointeract
previous=
for word in "$@"; do
    [[ "$previous" != --auth-retry ]] || policy=$word
    previous=$word
done
attempts=0
while :; do
    attempts=$((attempts + 1))
    echo "attempt $attempts" >> "$TRACE"
    echo "AUTH: Received control message: AUTH_FAILED,private-detail"
    [[ "$policy" != none ]] || { echo "SIGTERM[soft,auth-failure] received, process exiting"; exit 1; }
    echo "SIGUSR1[soft,auth-failure] received, process restarting"
    sleep .2
done""")
        p = self.launch(kind="openvpn", knock=False, login="test user\nwrong\n")
        self.assertNotEqual(p.wait(8), 0)
        self.assert_failed("server rejected authentication")
        self.assertEqual(self.trace.read_text().splitlines(), ["start-service", "attempt 1"])
        self.assertEqual(self.service_directories(), [])

    def test_auth_retry_none_follows_the_profile(self):
        args = self.record_openvpn_arguments()
        self.assertEqual(args[0], "--config")
        self.assertEqual(args[2:4], ["--auth-retry", "none"])
        self.assertEqual(args.count("--auth-retry"), 1)

    def test_server_rejection_is_visible_without_raw_output(self):
        self.script("openvpn", 'echo "AUTH: Received control message: AUTH_FAILED,private-detail" >&2; exit 1')
        p = self.launch(kind="openvpn", knock=False)
        self.assertNotEqual(p.wait(5), 0)
        self.assert_failed("server rejected authentication")
        self.assertNotIn("private-detail", (self.run / "events").read_text())

    def unanswered_openvpn(self, then):
        """An OpenVPN whose server never answers the TLS handshake; `then` runs afterwards."""
        self.script("openvpn", """
echo "2026-12-01 16:27:47 TLS Error: TLS key negotiation failed to occur within 60 seconds (check your network connectivity)"
echo "2026-12-01 16:27:47 TLS Error: TLS handshake failed"
echo "2026-12-01 16:27:47 SIGUSR1[soft,tls-error] received, process restarting"
""" + then)

    def test_unanswered_openvpn_says_so_while_it_retries(self):
        answer = self.root / "answer"
        self.unanswered_openvpn('trap "exit 0" TERM; until [[ -f "%s" ]]; do sleep .05; done\n'
                                'echo "Initialization Sequence Completed"; while :; do sleep .05; done' % answer)
        p = self.launch(kind="openvpn", knock=False)
        self.await_status("connecting", "The VPN server is not answering. Retrying…")
        answer.touch()
        self.await_status("connected", "Connected · OpenVPN")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        log = self.log.read_text()
        self.assertIn("TLS key negotiation failed to occur within 60 seconds", log)
        # The second line adds nothing: it is neither logged nor a second reason.
        self.assertNotIn("TLS handshake failed", log)
        self.assertNotIn("certificate verification", log)

    def test_unanswered_openvpn_over_udp_suggests_tcp(self):
        self.config.write_text("client\nremote vpn.example 1194\n")
        self.unanswered_openvpn("exit 1")
        p = self.launch(kind="openvpn", knock=False)
        self.assertNotEqual(p.wait(5), 0)
        self.assert_failed("The VPN server did not answer. This network may block OpenVPN over UDP")
        self.assert_failed("try the TCP version of the profile")

    def test_unanswered_openvpn_over_tcp_does_not_suggest_tcp(self):
        for profile in ["client\nproto tcp-client\nremote vpn.example 443\n", "client\nremote vpn.example 443 TCP\n"]:
            with self.subTest(profile=profile):
                self.config.write_text(profile)
                self.unanswered_openvpn("exit 1")
                p = self.launch(kind="openvpn", knock=False)
                self.assertNotEqual(p.wait(5), 0)
                self.assert_failed("The VPN server did not answer. It may be down")
                self.assertNotIn("UDP", self.status()[1])

    def test_a_certificate_error_is_not_an_unanswered_server(self):
        self.script("openvpn", 'echo "VERIFY ERROR: depth=0, error=certificate has expired: CN=vpn.example"; '
                               'echo "TLS Error: TLS handshake failed"; exit 1')
        p = self.launch(kind="openvpn", knock=False)
        self.assertNotEqual(p.wait(5), 0)
        self.assert_failed("OpenVPN TLS negotiation or certificate verification failed.")

    def test_openvpn_client_confirmation_without_management_response(self):
        self.script("openvpn", 'echo "Initialization Sequence Completed"; trap "exit 0" TERM; while :; do sleep .05; done')
        p = self.launch(kind="openvpn", knock=False)
        self.await_status("connected")
        self.assertEqual(self.status(), ("connected", "Connected · OpenVPN"))
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_openvpn_without_knocking(self):
        p = self.launch(kind="openvpn", knock=False)
        self.await_text(self.trace, "openvpn start")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertEqual(self.trace.read_text().splitlines(), ["start-service", "openvpn start", "openvpn stopped"])

    def test_idle_wireguard_peer_gets_temporary_keepalive(self):
        self.script("wg", """
case "$1:$3" in
    show:persistent-keepalive) printf 'idle off\nconfigured 25\n';;
    show:latest-handshakes) echo 'idle 100';;
    set:peer) echo "keepalive $4 $6" >> "$TRACE";;
esac""")
        p = self.launch(knock=False)
        self.await_status("connected", "Tunnel up · Latest handshake ")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        events = self.trace.read_text()
        self.assertIn("keepalive idle 5", events)
        self.assertIn("keepalive idle 0", events)
        self.assertNotIn("keepalive configured", events)

    def test_wireguard_without_knock(self):
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        # A name that does not resolve fails at once: wg would retry it for over a
        # minute, and a Disconnect is seen only after wg-quick up returns.
        self.assertEqual((self.root / "wg-retries").read_text(), "0\n")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertNotIn("knock", self.trace.read_text())

    def test_openvpn_with_knock(self):
        p = self.launch(kind="openvpn")
        self.await_text(self.trace, "openvpn start")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        events = self.trace.read_text().splitlines()
        self.assertTrue(events[0].startswith("knock "))
        self.assertEqual(events[2:], ["openvpn start", "openvpn stopped"])

    def test_knock_error_blocks_vpn(self):
        self.assertNotEqual(self.launch(KNOCK_RC="1").wait(4), 0)
        self.assertNotIn("up ", self.trace.read_text())
        self.assertEqual(self.status(), ("failed", "Port knocking failed."))

    def test_real_silent_tcp_listener_skips_wireguard_knock(self):
        import socket
        import shutil
        executable = shutil.which("nc")
        if not executable:
            self.skipTest("nc is not installed")
        (self.bin / "nc").unlink()
        (self.bin / "nc").symlink_to(executable)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            p = self.launch(check_host="127.0.0.1", check_port=str(listener.getsockname()[1]))
            self.await_status("connecting", "first handshake")
            (self.run / "stop").touch()
            self.assertEqual(p.wait(5), 0)
            self.assertNotIn("knock", self.trace.read_text())

    def test_open_port_skips_knock(self):
        p = self.launch(kind="openvpn", PROBE_OPEN="yes")
        self.await_text(self.trace, "openvpn start")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertNotIn("knock", self.trace.read_text())

    def test_unavailable_service_blocks_connection(self):
        self.assertNotEqual(self.launch(knock=False, SERVICE_UNAVAILABLE="1").wait(4), 0)
        self.assertEqual(self.status(), ("failed", "Cannot reach the approved VARCO service."))

    # The port check and the knock: bounded, and never in the way of a disconnect

    def knocks(self):
        return sum(1 for line in self.trace.read_text().splitlines() if line.startswith("knock "))

    def await_knocks(self, count, within=6):
        until = time.monotonic() + within
        while time.monotonic() < until:
            if self.knocks() >= count:
                return
            time.sleep(.03)
        self.fail("Timeout waiting for knock number %d" % count)

    def await_events(self, entry, count, within=6):
        until = time.monotonic() + within
        while time.monotonic() < until:
            if (self.run / "events").exists() and self.events().count(entry) >= count:
                return
            time.sleep(.03)
        self.fail("Timeout waiting for %d events %r" % (count, entry))

    def assert_gone(self, pid_file):
        """The process that wrote its number in this file no longer exists."""
        pid = int(pid_file.read_text())
        until = time.monotonic() + 2
        while time.monotonic() < until:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(.03)
        self.fail("Process %d of %s is still running" % (pid, pid_file.name))

    def hanging(self, name):
        """Replace a program with one that records its process and never returns."""
        self.script(name, 'printf "%s %s\\n" "' + name + '" "$*" >> "$TRACE"; echo $$ > "$TESTROOT/' + name + '.pid"; while :; do sleep .05; done')
        return self.root / (name + ".pid")

    def test_port_check_arguments_are_the_same_in_the_worker_and_in_the_app(self):
        # -G is the connection timeout of macOS nc; -w alone does not bound the attempt.
        self.assertIn('/usr/bin/nc -zv -G 1 -w 1 "$check_host" "$check_port"', (RES / "session.sh").read_text())
        self.assertIn('["-zv", "-G", "1", "-w", "1", host, String(port)]', (RES.parent / "Sources/PortProbe.swift").read_text())
        self.assertIn("/usr/bin/nc -zv -G 1 -w 1 HOST PORT", (RES.parent / "README.md").read_text())

    def test_port_check_gives_up_after_a_second_when_nothing_answers(self):
        # 192.0.2.1 is reserved for documentation and routed nowhere: its packets are
        # dropped, like those to a port that a firewall hides until the knock. macOS nc
        # waits 75 seconds for such a port unless it is given -G.
        if not os.access("/usr/bin/nc", os.X_OK):
            self.skipTest("nc is not installed")
        # Not a web port: some networks answer ports 80 and 443 for any address (hotel
        # and guest Wi-Fi before their sign-in page, transparent proxies). Where even this
        # port gets an answer nothing is dropped, and the limit cannot be measured.
        port = "47913"
        probe = subprocess.run(["/usr/bin/nc", "-z", "-G", "1", "-w", "1", "192.0.2.1", port], stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        if probe.returncode == 0:
            self.skipTest("this network answers for 192.0.2.1, so no packet is dropped")
        (self.bin / "nc").unlink()
        (self.bin / "nc").symlink_to("/usr/bin/nc")
        began = time.monotonic()
        p = self.launch(check_host="192.0.2.1", check_port=port)
        self.await_text(self.trace, "knock ")
        self.assertLess(time.monotonic() - began, 3.5, "The port check took longer than its limit")
        self.assertIn(("checking", "TCP check failed"), self.events())
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_disconnect_during_the_port_check(self):
        check = self.hanging("nc")
        p = self.launch()
        self.await_text(check, "\n")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(2), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assert_gone(check)
        self.assertNotIn("knock", self.trace.read_text())
        self.assertNotIn("start-service", self.trace.read_text())

    def test_disconnect_during_the_knock(self):
        knock = self.hanging("knock")
        p = self.launch()
        self.await_text(knock, "\n")
        self.assertEqual(self.status(), ("knocking", "Sending knock sequence…"))
        (self.run / "stop").touch()
        self.assertEqual(p.wait(2), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assert_gone(knock)
        self.assertNotIn("start-service", self.trace.read_text())

    def test_disconnect_during_the_delay_after_the_knock(self):
        p = self.launch(pause="60000")
        self.await_status("knocking", "Knock sequence sent")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(2), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertNotIn("start-service", self.trace.read_text())

    def test_delay_after_the_knock_is_kept(self):
        began = time.monotonic()
        p = self.launch(pause="1200", PROBE_OPEN="after-knock")
        self.await_status("connecting", "first handshake")
        self.assertGreater(time.monotonic() - began, 1.2)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_knock_that_opens_the_port_is_confirmed(self):
        p = self.launch(PROBE_OPEN="after-knock")
        self.await_status("connecting", "first handshake")
        self.assertIn(("knocking", "Port opened after knocking"), self.events())
        # Asked once before the knock and once after it.
        self.assertEqual((self.root / "probes").read_text().count("probe"), 2)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_failure_after_a_knock_that_opened_nothing_names_the_knock(self):
        self.assertNotEqual(self.launch(FAIL_UP="1").wait(6), 0)
        self.assertEqual(self.status(), ("failed", "wg-quick could not bring up the tunnel. Check the configuration and any existing tunnel. "
                                                   "The protected port was still closed after knocking: check the knock settings of this profile."))

    def test_failure_after_a_knock_that_worked_does_not_blame_the_knock(self):
        self.assertNotEqual(self.launch(FAIL_UP="1", PROBE_OPEN="after-knock").wait(6), 0)
        self.assertEqual(self.status(), ("failed", "wg-quick could not bring up the tunnel. Check the configuration and any existing tunnel."))

    def test_unknown_host_is_told_apart_from_a_closed_port(self):
        self.assertNotEqual(self.launch(PROBE_OPEN="unresolved", KNOCK_RC="1").wait(4), 0)
        self.assertEqual(self.status(), ("failed", "Port knocking failed: check.example could not be found. Check the name and the network."))
        self.assertIn(("checking", "TCP check failed: the host name does not resolve"), self.events())
        self.assertNotIn(("checking", "TCP check failed"), self.events())

    # Signals. bash runs a trap only between two commands, so a worker that waited in the
    # foreground would notice a signal only when the knock or the whole VPN had ended.

    def test_signal_during_the_knock_ends_the_session_at_once(self):
        import signal
        knock = self.hanging("knock")
        p = self.launch()
        self.await_text(knock, "\n")
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(2), 1)
        self.assertEqual(self.status(), ("failed", "Session interrupted."))
        self.assertTrue((self.run / "finished").exists())
        self.assert_gone(knock)

    def test_signal_stops_a_running_vpn(self):
        import signal
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        p.send_signal(signal.SIGHUP)
        self.assertEqual(p.wait(8), 1)
        self.assertEqual(self.status(), ("failed", "Session interrupted."))
        self.assertTrue((self.run / "finished").exists())
        # The tunnel was asked to stop in the usual way, and came down.
        self.assertTrue((self.run / "stop").exists())
        self.await_text(self.trace, "down ")
        self.await_text(self.log, "Supervisor finished (exit 0).")
        self.assert_gone(self.root / "client.pid")
        self.assertEqual(self.scratch_directories(), [])

    def test_signal_after_an_unanswered_stop_request_ends_the_session(self):
        import signal
        # The app sends the signal when a disconnect it asked for got no answer.
        p = self.launch(knock=False, IGNORE_STOP="1")
        self.await_status("connecting", "Tunnel up")
        (self.run / "stop").touch()
        time.sleep(1.5)
        self.assertIsNone(p.poll())
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(6), 1)
        code, text = self.status()
        self.assertEqual(code, "failed")
        self.assertIn("took too long to confirm that it disconnected", text)
        # vpn-launch was stopped, so the service takes the tunnel down by itself.
        self.assert_gone(self.root / "client.pid")
        self.await_text(self.trace, "down ")
        self.await_text(self.log, "Supervisor finished (exit 0).")

    # Knocking again for a tunnel that lost its server

    def test_note_is_logged_without_changing_the_state(self):
        script = ('session=$1; . "$2"; publish connected "Connected"; note knocking "Sending knock sequence again" "the detail"; '
                  'note checking "Protected port is open"; note bogus "An unknown code"; note knocking ""; publish connected "Connected"')
        subprocess.run(["/bin/bash", "-c", script, "bash", str(self.run), str(self.root / "relay.sh")], env=dict(self.env, LC_ALL="C"), check=True, timeout=10)
        self.assertEqual(self.status(), ("connected", "Connected"))
        self.assertEqual(self.events(), [("connected", "Connected"), ("knocking", "the detail"), ("checking", "Protected port is open")])

    def quick_reknock(self, every="6"):
        """Shorten the two waits of the repeated knock. The script counts whole seconds."""
        self.patch("session.sh", "reknock_after=15", "reknock_after=1")
        self.patch("session.sh", "reknock_every=60", "reknock_every=" + every)

    def test_knock_is_repeated_when_a_confirmed_openvpn_tunnel_loses_its_server(self):
        self.quick_reknock()
        self.management_openvpn()
        p = self.launch(kind="openvpn")
        self.await_status("connecting", "Looking up the VPN server")
        # A tunnel that was never confirmed is still connecting: no reason to knock again,
        # also when OpenVPN restarts before its first connection.
        self.stage.write_text("RECONNECTING\n")
        self.await_status("connecting", "Retrying the VPN connection")
        time.sleep(3)
        self.assertEqual(self.knocks(), 1)
        self.stage.write_text("CONNECTED\n")
        self.await_status("connected")
        self.stage.write_text("RECONNECTING\n")
        self.await_status("reconnecting")
        self.await_knocks(2)
        again = time.monotonic()
        self.await_events(("knocking", "Port still closed after knocking (TCP check failed)"), 2)
        events = self.events()
        first = events.index(("checking", "The tunnel lost its server: checking check.example TCP 443 (nc -zv -G 1 -w 1)"))
        self.assertEqual(events[first + 1:first + 3], [("knocking", "Protected port is closed. Sending knock sequence again…"),
                                                      ("knocking", "Port still closed after knocking (TCP check failed)")])
        self.assertEqual(self.trace.read_text().splitlines()[-1], "knock -d 100 test.example 123:tcp 456:udp")
        # These were notes: the state is still what the tunnel says.
        self.assertEqual(self.status(), ("reconnecting", "Reconnecting…"))
        # While the server stays away the knock is repeated, but not before its interval.
        time.sleep(2)
        self.assertEqual(self.knocks(), 2)
        self.await_knocks(3, within=8)
        self.assertGreaterEqual(time.monotonic() - again, 4)
        # Connected again: nothing more to do, also once the interval has passed.
        self.stage.write_text("CONNECTED\n")
        self.await_status("connected")
        time.sleep(7.5)
        self.assertEqual(self.knocks(), 3)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_port_that_is_still_open_is_not_knocked_again(self):
        self.quick_reknock()
        self.management_openvpn()
        p = self.launch(kind="openvpn", PROBE_OPEN="yes")
        self.stage.write_text("CONNECTED\n")
        self.await_status("connected")
        self.stage.write_text("WAIT\n")
        # A stage after the confirmation is connecting again, whatever OpenVPN calls it.
        self.await_status("reconnecting", "Waiting for the VPN server")
        self.await_text(self.run / "events", "Protected port is open: no knock needed")
        self.assertEqual(self.knocks(), 0)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_disconnect_during_a_repeated_knock(self):
        self.quick_reknock()
        self.management_openvpn()
        self.script("knock", 'printf "knock %s\\n" "$*" >> "$TRACE"; [[ ! -f "$TESTROOT/hang" ]] || while :; do sleep .05; done')
        p = self.launch(kind="openvpn")
        self.stage.write_text("CONNECTED\n")
        self.await_status("connected")
        (self.root / "hang").touch()
        self.stage.write_text("RECONNECTING\n")
        self.await_knocks(2)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(6), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))

    # WireGuard: a peer that stopped answering

    def traffic_wireguard(self):
        """A wg whose peer has an old handshake. <root>/fresh: a new handshake (now, or the
        time the file holds). <root>/sending, <root>/receiving: bytes go out, come back.
        <root>/second-peer: a second peer that never completed a handshake and keeps sending."""
        self.script("wg", """
now=$(/bin/date +%s)
grow() { local n; n=$(/bin/cat "$TESTROOT/$1" 2>/dev/null || echo "$2"); n=$((n + $3)); echo "$n" > "$TESTROOT/$1"; echo "$n"; }
case "$1:${3:-}" in
    show:persistent-keepalive)
        printf 'peer-a\\t25\\n'
        [[ ! -f "$TESTROOT/second-peer" ]] || printf 'peer-b\\t25\\n';;
    show:latest-handshakes)
        old=$(/bin/cat "$TESTROOT/old-handshake" 2>/dev/null) || { old=$((now - 600)); echo "$old" > "$TESTROOT/old-handshake"; }
        if [[ -s "$TESTROOT/fresh" ]]; then printf 'peer-a\\t%s\\n' "$(/bin/cat "$TESTROOT/fresh")"
        elif [[ -f "$TESTROOT/fresh" ]]; then printf 'peer-a\\t%s\\n' "$now"
        else printf 'peer-a\\t%s\\n' "$old"; fi
        [[ ! -f "$TESTROOT/second-peer" ]] || printf 'peer-b\\t0\\n';;
    show:transfer)
        if [[ -f "$TESTROOT/sending" ]]; then sent=$(grow sent 1000 148); else sent=$(grow sent 1000 0); fi
        if [[ -f "$TESTROOT/receiving" ]]; then received=$(grow received 5000 96); else received=$(grow received 5000 0); fi
        printf 'peer-a\\t%s\\t%s\\n' "$received" "$sent"
        [[ ! -f "$TESTROOT/second-peer" ]] || printf 'peer-b\\t0\\t%s\\n' "$(grow sent-b 0 148)";;
esac""")

    def test_wireguard_reports_a_peer_that_stopped_answering(self):
        self.quick_reknock()
        self.patch("tunnel.sh", "unanswered_for=10", "unanswered_for=2")
        self.traffic_wireguard()
        p = self.launch()
        self.await_status("connected", "Tunnel up · Latest handshake ")
        # The handshake is ten minutes old, but nothing is sent: a quiet tunnel is connected.
        time.sleep(5)
        self.assertEqual(self.status()[0], "connected")
        self.assertNotIn("stalled", [code for code, _ in self.events()])
        self.assertEqual(self.knocks(), 1)
        # Now bytes go out and nothing comes back.
        (self.root / "sending").touch()
        self.await_status("stalled", "Tunnel up · The VPN server is not answering", within=10)
        self.assertIn("The WireGuard peer stopped answering (latest handshake 6", self.log.read_text())
        self.assertTrue(any(code == "stalled" and text.startswith("WireGuard sends and receives nothing back; latest handshake ")
                            for code, text in self.events()))
        # A stalled tunnel is a reason to knock again, like a reconnecting one.
        self.await_knocks(2)
        # A new handshake: the peer is back.
        (self.root / "fresh").touch()
        self.await_status("connected", "Tunnel up · Latest handshake ", within=8)
        self.assertIn("The WireGuard peer answers again.", self.log.read_text())
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_wireguard_with_a_recent_handshake_is_not_stalled(self):
        # Traffic that waits for an answer is no sign of a lost peer while the latest
        # handshake is recent: wireguard-go renews it every two minutes of traffic.
        self.patch("tunnel.sh", "unanswered_for=10", "unanswered_for=2")
        self.traffic_wireguard()
        (self.root / "fresh").write_text(str(int(time.time()) - 30))
        (self.root / "sending").touch()
        p = self.launch(knock=False)
        self.await_status("connected", "Tunnel up · Latest handshake ")
        time.sleep(6)
        self.assertEqual(self.status()[0], "connected")
        self.assertNotIn("stalled", [code for code, _ in self.events()])
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_wireguard_peer_without_a_handshake_does_not_count(self):
        # Handshake initiations to a peer that never answered are not traffic of the tunnel.
        self.patch("tunnel.sh", "unanswered_for=10", "unanswered_for=2")
        self.traffic_wireguard()
        (self.root / "second-peer").touch()
        p = self.launch(knock=False)
        self.await_status("connected", "Tunnel up · Latest handshake ")
        time.sleep(6)
        self.assertEqual(self.status()[0], "connected")
        self.assertNotIn("stalled", [code for code, _ in self.events()])
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_received_bytes_bring_a_stalled_wireguard_tunnel_back(self):
        self.patch("tunnel.sh", "unanswered_for=10", "unanswered_for=2")
        self.traffic_wireguard()
        (self.root / "sending").touch()
        p = self.launch(knock=False)
        self.await_status("stalled", within=12)
        # Data from the peer, without a new handshake: it answers again.
        (self.root / "receiving").touch()
        self.await_status("connected", "Tunnel up · Latest handshake ", within=8)
        self.assertIn("The WireGuard peer answers again.", self.log.read_text())
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)

    def test_temporary_keepalive_is_restored_peer_by_peer(self):
        self.script("wg", """
case "$1:${3:-}" in
    show:persistent-keepalive) printf 'first\\toff\\nsecond\\toff\\nthird\\t25\\n';;
    show:latest-handshakes)
        late=0
        [[ ! -f "$TESTROOT/second-up" ]] || late=200
        printf 'first\\t100\\nsecond\\t%s\\nthird\\t0\\n' "$late";;
    set:peer) echo "keepalive $4 $6" >> "$TRACE";;
esac""")
        p = self.launch(knock=False)
        self.await_text(self.trace, "keepalive first 0")
        time.sleep(3)
        # The peer that has not answered yet keeps the keepalive that makes it try.
        self.assertIn("keepalive second 5", self.trace.read_text())
        self.assertNotIn("keepalive second 0", self.trace.read_text())
        (self.root / "second-up").touch()
        self.await_text(self.trace, "keepalive second 0")
        time.sleep(3)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        calls = [line for line in self.trace.read_text().splitlines() if line.startswith("keepalive ")]
        self.assertEqual(sorted(calls), ["keepalive first 0", "keepalive first 5", "keepalive second 0", "keepalive second 5"])

    # A teardown that hangs must not keep the service busy for ever

    def test_vpn_client_that_ignores_sigterm_is_killed(self):
        self.patch("tunnel.sh", "child_patience=20", "child_patience=1")
        self.script("openvpn", 'echo "openvpn start" >> "$TRACE"; trap "" TERM; while :; do sleep .05; done')
        p = self.launch(kind="openvpn", knock=False)
        self.await_text(self.trace, "openvpn start")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(8), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertIn("The VPN client did not exit within 1 seconds of SIGTERM. Killing it.", self.log.read_text())
        self.assertEqual(self.scratch_directories(), [])
        self.assertEqual(self.service_directories(), [])

    def test_vpn_client_that_waits_after_sigterm_gets_a_second_one(self):
        # OpenVPN with explicit-exit-notify waits after the first SIGTERM and exits on the
        # second, still running its DNS down hook; a KILL would skip that hook.
        self.script("openvpn", 'echo "openvpn start" >> "$TRACE"; '
                    'trap \'if [[ -n "${termed:-}" ]]; then echo "openvpn second term" >> "$TRACE"; exit 0; fi; termed=1\' TERM; '
                    'while :; do sleep .05; done')
        p = self.launch(kind="openvpn", knock=False)
        self.await_text(self.trace, "openvpn start")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(12), 0)
        self.assertIn("openvpn second term", self.trace.read_text())
        self.assertNotIn("Killing it", self.log.read_text())
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))

    def test_successful_wg_quick_keeps_its_output_out_of_the_log(self):
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(8), 0)
        log = self.log.read_text()
        self.assertNotIn("wg-quick up:", log)
        self.assertNotIn("wg-quick down:", log)

    def test_wg_quick_down_that_hangs_is_stopped(self):
        self.patch("tunnel.sh", "down_patience=15", "down_patience=1")
        # A wg-quick down that hangs most likely means a wireguard-go that hangs: the
        # teardown must not ask it anything.
        p = self.launch(knock=False, HANG_DOWN="1", HANG_PROBE="1")
        self.await_status("connecting", "Tunnel up")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(10), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        log = self.log.read_text()
        self.assertIn("wg-quick down did not return within 1 seconds. Stopping it.", log)
        self.assertIn("wg-quick down failed. Removing the control socket directly.", log)
        self.assertFalse((self.root / "utun77.sock").exists())
        self.assertEqual(self.scratch_directories(), [])

    def test_stop_is_seen_while_wireguard_go_does_not_answer(self):
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        (self.root / "hang-wg").touch()
        # The supervisor queries every two seconds: by now a query hangs.
        time.sleep(2.6)
        (self.run / "stop").touch()
        self.assertEqual(p.wait(12), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertIn("did not return within 5 seconds. Stopping it.", self.log.read_text())
        self.assertEqual(self.scratch_directories(), [])

    def test_wireguard_go_that_stops_answering_ends_the_session(self):
        self.patch("tunnel.sh", "wg_patience=5", "wg_patience=1")
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        (self.root / "hang-wg").touch()
        self.assertNotEqual(p.wait(10), 0)
        self.assert_failed("WireGuard could not query the tunnel handshake.")
        self.assertEqual(self.scratch_directories(), [])

    # How a session stops. The supervisor never sees the user's session directory: the
    # service writes the marker it watches.

    def test_stop_marker_is_written_by_the_service(self):
        p = self.launch(kind="openvpn", knock=False)
        self.await_text(self.trace, "openvpn start")
        stop = Path(self.tunnel_arguments()[5])
        self.assertEqual(stop.name, "stop")
        self.assertNotEqual(stop.parent, self.run)
        self.assertEqual(stop.parent.stat().st_mode & 0o777, 0o700)
        self.assertFalse(stop.exists())
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        self.assertEqual(self.trace.read_text().splitlines(), ["start-service", "openvpn start", "openvpn stopped"])
        self.assertIn("Stop requested.", self.log.read_text())
        self.assertEqual(self.service_directories(), [])

    def test_tunnel_stops_when_the_client_goes_away(self):
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        # vpn-launch dies: the service notices the closed connection and writes the marker.
        os.kill(int((self.root / "client.pid").read_text()), 9)
        self.assertNotEqual(p.wait(8), 0)
        self.assertEqual(self.status(), ("failed", "The VPN connection stopped unexpectedly."))
        # What exactly stopped is for the log.
        self.assertRegex(self.events()[-1][1], r"^The VPN helper stopped unexpectedly \(exit \d+\)\.$")
        up, down = self.trace.read_text().splitlines()[1:]
        self.assertEqual(up.replace("up ", "down "), down)
        self.assertIn("Stop requested.", self.log.read_text())
        self.assertEqual(self.scratch_directories(), [])
        self.assertEqual(self.service_directories(), [])

    def test_tunnel_stops_when_the_service_dies(self):
        p = self.launch(knock=False)
        self.await_status("connecting", "Tunnel up")
        os.kill(int((self.root / "service.pid").read_text()), 9)
        self.assertNotEqual(p.wait(8), 0)
        self.await_text(self.log, "Supervisor finished (exit 0).")
        up, down = self.trace.read_text().splitlines()[1:]
        self.assertEqual(up.replace("up ", "down "), down)
        self.assertEqual(self.scratch_directories(), [])
        # The service is gone and cannot remove its session directory: the
        # configuration, with the private key, must not stay in it.
        self.assertEqual(sorted(self.root.glob("varco-session-*/profile.*")), [])

    def test_cancel_before_authorization(self):
        (self.run / "stop").touch()
        self.assertEqual(self.launch().wait(4), 0)
        self.assertEqual(self.trace.read_text(), "")
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertEqual(self.events(), [("disconnected", "Disconnected")])

    def test_failed_up_never_stops_another_interface(self):
        self.assertNotEqual(self.launch(FAIL_UP="1").wait(4), 0)
        self.assertNotIn("down ", self.trace.read_text())

    # WireGuard teardown and the diagnostic log

    def scratch_directories(self):
        return sorted(p.name for p in self.root.glob("varco.*"))

    def test_failed_teardown_reaches_the_user_and_leaves_nothing_behind(self):
        p = self.launch(knock=False, FAIL_DOWN="1", INTERFACE_STAYS="1")
        self.await_status("connecting", "Tunnel up")
        self.assertEqual(len(self.scratch_directories()), 1)
        (self.run / "stop").touch()
        self.assertNotEqual(p.wait(15), 0)
        code, status = self.status()
        self.assertEqual(code, "failed")
        self.assertIn("WireGuard could not remove interface utun77.", status)
        self.assertIn("sudo rm -f " + str(self.root / "utun77.sock"), status)
        # The working directory holds the private key: it goes even when teardown fails.
        self.assertEqual(self.scratch_directories(), [])
        self.assertIn("Recovery required: WireGuard could not remove interface utun77.", self.log.read_text())

    def test_teardown_succeeds_when_the_interface_goes_after_its_socket(self):
        p = self.launch(knock=False, FAIL_DOWN="1")
        self.await_status("connecting", "Tunnel up")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(8), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertFalse((self.root / "utun77.sock").exists())
        self.assertEqual(list(self.root.glob("*.name")), [])
        self.assertEqual(self.scratch_directories(), [])
        self.assertIn("wg-quick down failed", self.log.read_text())

    def test_teardown_succeeds_when_wireguard_go_already_died(self):
        # Its utun interface went with it: removing the socket and finding no interface is enough.
        p = self.launch(knock=False, FAIL_DOWN="1", WG_DEAD="1")
        self.await_status("connecting", "Tunnel up")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(8), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertEqual(list(self.root.glob("*.name")), [])

    def test_log_records_wg_quick_output_without_keys(self):
        self.assertNotEqual(self.launch(knock=False, FAIL_UP="1").wait(4), 0)
        log = self.log.read_text()
        self.assertIn("wg-quick up: [#] wireguard-go utun", log)
        self.assertIn("Key is not the correct length or format: `<redacted>'", log)
        self.assertNotIn(FAKE_KEY, log)
        self.assertNotIn(FAKE_KEY[:20], log)
        self.assertIn("Error: wg-quick could not bring up the tunnel.", log)
        self.assertRegex(log.splitlines()[0], r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d tunnel\[\d+\]: Supervisor started \(wireguard\)\.$")
        self.assertIn("Supervisor finished (exit 1).", log)
        self.assertEqual(self.scratch_directories(), [])

    def test_log_keeps_openvpn_categories_and_safe_lines_only(self):
        self.script("openvpn", '''
echo "2026-01-01 00:00:00 OpenVPN 2.7.9 test build"
echo "2026-01-01 00:00:00 PUSH: Received control message: PUSH_REPLY,auth-token secret-token-value"
echo "Options error: Unrecognized option or missing or extra parameter(s) in profile.ovpn:3: nobindd (2.7.9)"
echo "AUTH: Received control message: AUTH_FAILED,private-detail" >&2
exit 1''')
        p = self.launch(kind="openvpn", knock=False)
        self.assertNotEqual(p.wait(5), 0)
        log = self.log.read_text()
        self.assertIn("OpenVPN said: 2026-01-01 00:00:00 OpenVPN 2.7.9 test build", log)
        self.assertIn("OpenVPN said: Options error: Unrecognized option", log)
        self.assertIn("OpenVPN: The VPN server rejected authentication.", log)
        self.assertIn("OpenVPN exited with status 1.", log)
        self.assertNotIn("private-detail", log)
        self.assertNotIn("secret-token-value", log)

    def test_new_openvpn_failure_categories(self):
        cases = {
            "neither stdin nor stderr are a tty device - can't ask for 'Enter Private Key Password:'.": "protected by a passphrase",
            "neither stdin nor stderr are a tty device - can't ask for 'Enter Auth Username:'.": "could not read the profile credentials",
            "Error reading username from Auth authfile: empty": "could not read the profile credentials",
            "Cipher FOO-BAR not supported": "does not support a cipher or digest",
            "Unsupported cipher in --data-ciphers: FOO-BAR": "does not support a cipher or digest",
            "Cannot allocate TUN/TAP dev dynamically": "could not create the tunnel interface",
        }
        for line, expected in cases.items():
            with self.subTest(line=line):
                for leftover in ("finished", "status", "stop"):
                    (self.run / leftover).unlink(missing_ok=True)
                self.script("openvpn", 'echo "$OVPN_LINE"; exit 1')
                self.assertNotEqual(self.launch(kind="openvpn", knock=False, OVPN_LINE=line).wait(5), 0)
                self.assert_failed(expected)

    # OpenVPN's DNS hook

    def record_openvpn_arguments(self):
        self.script("openvpn", '''
printf '%s\\n' "$@" > "$TESTROOT/openvpn-arguments"
trap 'exit 0' TERM
while :; do sleep .05; done''')
        p = self.launch(kind="openvpn", knock=False)
        self.await_text(self.root / "openvpn-arguments", "--script-security")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(5), 0)
        return (self.root / "openvpn-arguments").read_text().splitlines()

    def test_openvpn_is_given_only_the_packaged_dns_hook(self):
        (self.root / "libexec").mkdir()
        (self.root / "libexec/dns-updown").write_text("#!/bin/bash\n")
        args = self.record_openvpn_arguments()
        # Everything the supervisor decides comes after --config, so it wins over the profile.
        self.assertEqual(args[0], "--config")
        hook = args.index("--dns-updown")
        self.assertEqual(args[hook + 1], str(self.root / "dns-guard.sh"))
        self.assertEqual(args[hook - 2:hook], ["--ignore-unknown-option", "dns-updown"])
        self.assertEqual(args.count("--dns-updown"), 1)
        # An explicit script needs level 2. Nothing may raise it further.
        self.assertEqual(args[hook + 2:], ["--script-security", "2"])
        self.assertEqual(args.count("--script-security"), 1)

    def test_openvpn_dns_hook_is_disabled_without_the_packaged_helper(self):
        args = self.record_openvpn_arguments()
        hook = args.index("--dns-updown")
        self.assertEqual(args[hook - 2:], ["--ignore-unknown-option", "dns-updown", "--dns-updown", "disable", "--script-security", "1"])
        self.assertIn("DNS settings from the VPN are not applied", self.log.read_text())

    def guard(self, **variables):
        """Run dns-guard.sh the way OpenVPN does: a bare environment and the profile directory as cwd."""
        helper = self.root / "libexec/dns-updown"
        helper.parent.mkdir(exist_ok=True)
        helper.write_text('''#!/bin/bash
out="${0%/*/*}/dns-calls"
{ echo "type=$script_type dev=$dev cwd=$PWD PATH=$PATH"; /usr/bin/env | /usr/bin/grep -E '^dns_' | /usr/bin/sort; } >> "$out"
''')
        calls = self.root / "dns-calls"
        calls.unlink(missing_ok=True)
        env = {"script_type": "dns-up", "dev": "utun7"}
        env.update({k: v for k, v in variables.items() if v is not None})
        for k, v in variables.items():
            if v is None:
                env.pop(k, None)
        done = subprocess.run(["/bin/bash", str(self.root / "dns-guard.sh")], env=env, cwd=self.root,
                              capture_output=True, text=True, errors="replace", timeout=10)
        return done, calls.read_text() if calls.exists() else ""

    def test_dns_guard_pins_the_environment_and_runs_the_packaged_helper(self):
        done, calls = self.guard(dns_server_1_address_1="10.9.8.7", dns_server_1_address_2="fd00::53", dns_server_1_port_1="53",
                                 dns_search_domain_1="corp.example", dns_server_1_resolve_domain_1="_lab.corp-1.example",
                                 dns_server_1_dnssec="no", dns_server_1_transport="plain", dns_server_1_sni="dns.corp.example",
                                 PATH="/tmp/planted:.", dns_vars_file="/tmp/planted-vars", CDPATH="/tmp")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        first = calls.splitlines()[0]
        self.assertEqual(first, "type=dns-up dev=utun7 cwd=/ PATH=/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertIn("dns_server_1_address_1=10.9.8.7", calls)
        self.assertIn("dns_search_domain_1=corp.example", calls)
        self.assertNotIn("dns_vars_file", calls)
        lock = self.root / "varco-dns-lock"
        self.assertTrue(lock.is_dir())
        self.assertEqual(lock.stat().st_mode & 0o777, 0o700)

    def test_dns_guard_runs_without_any_path(self):
        # OpenVPN passes no PATH at all; bash would then search /usr/local/bin first and "." last.
        done, calls = self.guard(dns_server_1_address_1="10.9.8.7")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("PATH=/usr/bin:/bin:/usr/sbin:/sbin", calls)

    def test_dns_guard_refuses_values_that_are_not_plain(self):
        hostile = ["a;b", "$(id)", "`id`", "a b", "a\nb", "a\\nb", "a/b", "a*b", "a|b", "a'b", 'a"b', "a&b", "caf\u00e9.example", "a>b", ""]
        for name in ["dns_search_domain_1", "dns_server_1_resolve_domain_2", "dns_server_1_sni"]:
            for value in hostile:
                with self.subTest(name=name, value=value):
                    done, calls = self.guard(dns_server_1_address_1="10.9.8.7", **{name: value})
                    self.assertEqual(done.returncode, 1)
                    self.assertEqual(calls, "")
                    self.assertIn("VARCO dns-guard: " + name + " is not a plain domain name", done.stdout)
                    # The refusal names the variable, never its value.
                    self.assertNotIn("id", done.stdout.replace("VARCO dns-guard: " + name, ""))
        refusals = [
            ({"dns_server_1_address_1": "10.9.8.7;id"}, "dns_server_1_address_1 is not an IP address"),
            ({"dns_server_1_address_1": "resolver.example"}, "dns_server_1_address_1 is not an IP address"),
            ({"dns_server_2_address_1": "fe80::1%en0"}, "dns_server_2_address_1 is not an IP address"),
            ({"dns_server_1_port_1": "53 x"}, "dns_server_1_port_1 is not a port number"),
            ({"dns_server_1_transport": "DoH;x"}, "dns_server_1_transport is not a known setting"),
            ({"dns_server_1_dnssec": "yes no"}, "dns_server_1_dnssec is not a known setting"),
            ({"dns_other_setting": "x"}, "unexpected variable dns_other_setting"),
            ({"dev": "utun7/DNS"}, "unexpected interface name"),
            ({"dev": None}, "unexpected interface name"),
            ({"script_type": "up"}, "unexpected call type"),
            ({"script_type": None}, "unexpected call type"),
        ]
        for variables, message in refusals:
            with self.subTest(message=message, variables=variables):
                done, calls = self.guard(**variables)
                self.assertEqual(done.returncode, 1)
                self.assertEqual(calls, "")
                self.assertIn("VARCO dns-guard: " + message, done.stdout)

    def test_dns_guard_refuses_without_the_packaged_helper(self):
        done, _ = self.guard(dns_server_1_address_1="10.9.8.7")
        self.assertEqual(done.returncode, 0)
        (self.root / "libexec/dns-updown").unlink()
        done = subprocess.run(["/bin/bash", str(self.root / "dns-guard.sh")], env={"script_type": "dns-up", "dev": "utun7"},
                              cwd=self.root, capture_output=True, text=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn("the packaged DNS helper is missing", done.stdout)

    def use_real_openvpn(self, directives, minimum, reason):
        """Point the session at the installed OpenVPN with a null device and a throwaway identity.

        It runs unprivileged and talks to the discard port of this Mac: no VPN is started.
        """
        engine = next((c for c in ["/opt/homebrew/opt/openvpn/sbin/openvpn", "/usr/local/opt/openvpn/sbin/openvpn"] if os.access(c, os.X_OK)), None)
        if not engine:
            self.skipTest("Homebrew openvpn is not installed")
        version = subprocess.run([engine, "--version"], env={"OPENSSL_CONF": "/dev/null"}, capture_output=True, text=True).stdout
        found = re.match(r"OpenVPN (\d+)\.(\d+)", version)
        if not found or (int(found.group(1)), int(found.group(2))) < minimum:
            self.skipTest(reason)
        made = subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=varco-test", "-days", "2",
                               "-keyout", str(self.root / "key.pem"), "-out", str(self.root / "cert.pem")], capture_output=True)
        if made.returncode != 0:
            self.skipTest("openssl could not create a throwaway certificate")
        cert = (self.root / "cert.pem").read_text()
        key = (self.root / "key.pem").read_text()
        self.config.write_text("dev null\nremote 127.0.0.1 9\nnobind\n" + directives +
                               "<ca>\n" + cert + "</ca>\n<cert>\n" + cert + "</cert>\n<key>\n" + key + "</key>\n")
        (self.bin / "openvpn").unlink()
        (self.bin / "openvpn").symlink_to(engine)

    def test_real_openvpn_runs_the_packaged_dns_hook(self):
        """The installed OpenVPN (2.7 or later), unprivileged and with a null device: no VPN is started."""
        self.use_real_openvpn("tls-client\ndhcp-option DNS 10.9.8.7\ndhcp-option DOMAIN corp.example\n", (2, 7), "this OpenVPN has no dns-updown hook")
        (self.root / "libexec").mkdir()
        (self.root / "libexec/dns-updown").write_text('''#!/bin/bash
echo "$script_type $dns_server_1_address_1 $dns_search_domain_1 PATH=$PATH" >> "${0%/*/*}/dns-calls"
''')
        p = self.launch(kind="openvpn", knock=False, OPENSSL_CONF="/dev/null")
        self.await_text(self.root / "dns-calls", "dns-up 10.9.8.7 corp.example PATH=/usr/bin:/bin:/usr/sbin:/sbin")
        (self.run / "stop").touch()
        self.assertEqual(p.wait(10), 0)
        self.assertIn("dns-down 10.9.8.7 corp.example", (self.root / "dns-calls").read_text())
        log = self.log.read_text()
        self.assertIn("dns up command exited with status 0", log)
        self.assertNotIn("BEGIN PRIVATE KEY", log)

    def test_real_openvpn_takes_the_login_from_the_private_file(self):
        """The installed OpenVPN accepts the supervisor's options and reads the login file at start."""
        # The profile asks for a login and for retries; the supervisor answers both.
        self.use_real_openvpn("client\nauth-user-pass\nauth-retry nointeract\n", (2, 5), "this OpenVPN is older than the ones VARCO packages")
        p = self.launch(kind="openvpn", knock=False, login="test user\ndummy pass#word\n", OPENSSL_CONF="/dev/null")
        # With the login read, OpenVPN goes on to contact the server (nobody answers on the
        # discard port). Without it, it exits within a fraction of a second: see the next test.
        self.await_text(self.log, "OpenVPN said: ")
        time.sleep(2)
        self.assertIsNone(p.poll())
        self.assertFalse((self.run / "vpn-error").exists())
        (self.run / "stop").touch()
        self.assertEqual(p.wait(10), 0)
        self.assertEqual(self.status(), ("disconnected", "Disconnected"))
        self.assertNotIn("dummy", self.user_visible_text())
        self.assertNotIn("test user", self.user_visible_text())
        self.assertEqual(self.service_directories(), [])

    def test_real_openvpn_fails_at_once_without_the_login(self):
        """The counterpart: the same profile without a login file cannot start, and the reason is classified."""
        self.use_real_openvpn("client\nauth-user-pass\n", (2, 5), "this OpenVPN is older than the ones VARCO packages")
        p = self.launch(kind="openvpn", knock=False, OPENSSL_CONF="/dev/null")
        self.assertNotEqual(p.wait(10), 0)
        self.assertEqual(self.status(), ("failed", "OpenVPN could not read the profile credentials."))


if __name__ == "__main__":
    unittest.main()
