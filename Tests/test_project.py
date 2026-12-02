"""Checks of the project itself: the uninstaller, the gate and the source lists.

Uninstall.command is never run as it is. The tests read it, and run a copy in which
sudo, pgrep, defaults and security are stand-ins that only record how they were
called, with HOME in a temporary directory. What the copy would run as root is never
executed at all: it is compared with the text of the script.
"""
import hashlib
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
UNINSTALL = PROJECT / "Uninstall.command"
# The programs of the uninstaller that act on the real system.
STAND_INS = ["/usr/bin/sudo", "/usr/bin/pgrep", "/usr/bin/defaults", "/usr/bin/security"]
SYSTEM_REMOVALS = [
    "/bin/rm -f /Library/LaunchDaemons/local.varcovpn.tunnelservice.plist",
    "/bin/rm -rf /Library/PrivilegedHelperTools/local.varcovpn.runtime",
    "/bin/rm -rf /Applications/VARCO.app",
    "/bin/rm -rf /Library/Logs/VARCO",
    "/bin/rm -rf /private/var/run/varco-dns-lock",
]
USER_REMOVALS = ['/bin/rm -rf "$HOME/Library/Application Support/VarcoVPN"']
REMOVAL = re.compile(r"(^|[\s;&|(])(\S*/)?(rm|rmdir|unlink)\s")


def code_lines(text):
    """The lines of a script that are not comments, stripped."""
    lines = [line.strip() for line in text.splitlines()]
    return [line for line in lines if line and not line.startswith("#")]


def root_steps(script):
    """What Uninstall.command hands to sudo: the text between <<'ROOT' and ROOT."""
    match = re.search(r"<<'ROOT' \|\| true\n(.*?\n)ROOT\n", script, re.S)
    assert match, "Uninstall.command no longer keeps the system part between <<'ROOT' and ROOT"
    return match.group(1)


class UninstallTests(unittest.TestCase):
    def setUp(self):
        self.script = UNINSTALL.read_text()
        # Before anything is run: the copy below must be unable to remove anything but
        # the folder under its own HOME.
        self.check_removals()
        self.tmp = tempfile.TemporaryDirectory(prefix="varco-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.assertNotIn(PROJECT, self.root.resolve().parents)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.calls = self.root / "calls"
        self.home = self.root / "home"
        self.data = self.home / "Library" / "Application Support" / "VarcoVPN"
        (self.data / "Configurations").mkdir(parents=True)
        (self.data / "profiles.json").write_text("[]\n")
        # Each stand-in writes its name and its arguments, one per line, then a line
        # with "--". sudo runs nothing.
        record = 'printf \'%s\\n\' "${0##*/}" "$@" -- >> "$CALLS"\n'
        self.stand_in("sudo", record + 'exit "${SUDO_RC:-0}"')
        self.stand_in("pgrep", record + '[[ -n "${VARCO_RUNNING:-}" ]]')
        self.stand_in("defaults", record + "exit 0")
        # Two saved logins: the third call finds none.
        self.stand_in("security", record + 'count=$(/usr/bin/grep -c "^security$" "$CALLS"); (( count <= 2 ))')
        copy = self.script
        for command in STAND_INS:
            self.assertIn(command, copy, "Uninstall.command no longer calls " + command)
            copy = copy.replace(command, str(self.bin / Path(command).name))
        for command in STAND_INS:
            self.assertNotIn(command, copy)
        self.copy = self.root / "Uninstall.command"
        self.copy.write_text(copy)

    def stand_in(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o700)

    def check_removals(self):
        steps = root_steps(self.script)
        outside = self.script.replace(steps, "")
        system = [line for line in code_lines(steps) if REMOVAL.search(line)]
        user = [line for line in code_lines(outside) if REMOVAL.search(line)]
        self.assertEqual(system, SYSTEM_REMOVALS, "the system part removes something else than the known paths")
        self.assertEqual(user, USER_REMOVALS, "the user part removes something else than the VARCO folder")
        for word in ["$HOME", "~", "$1/", "eval", "find ", "xargs", "mv "]:
            self.assertNotIn(word, "\n".join(code_lines(steps)), "the system part uses " + word)
        # Nothing is written anywhere: every redirection goes to the null device.
        for line in code_lines(self.script):
            for target in re.findall(r"(?<![<&0-9])>>?\s*(\S+)", line.replace("2>&1", "")):
                self.assertEqual(target, "/dev/null", "a redirection to %s in: %s" % (target, line))

    def uninstall(self, answers, *arguments, **env):
        """Run the copy. Its PATH holds the stand-ins only, so a bare command name
        cannot reach the real sudo, defaults or security either."""
        environment = {"HOME": str(self.home), "PATH": str(self.bin), "CALLS": str(self.calls)}
        environment.update(env)
        return subprocess.run(["/bin/bash", str(self.copy), *arguments], input=answers, env=environment,
                              capture_output=True, text=True, timeout=30)

    def called(self):
        """What the stand-ins were called with: a list of [name, argument, ...]."""
        if not self.calls.exists():
            return []
        calls, current = [], []
        for line in self.calls.read_text().split("\n")[:-1]:
            if line == "--":
                calls.append(current)
                current = []
            else:
                current.append(line)
        return calls

    def names(self):
        return [call[0] for call in self.called()]

    def test_every_removal_is_a_literal_path(self):
        self.check_removals()
        # sudo is called once, with the text of the system part and nothing computed.
        sudo = [line for line in code_lines(self.script) if re.search(r"(^|[\s;&|(/])sudo\s", line) and not line.startswith("echo")]
        self.assertEqual(sudo, ['/usr/bin/sudo -p "Password of %p, to remove VARCO: " /bin/bash -c "$root_steps"'])
        # Every program is named by its full path: the system part runs as root.
        programs = re.compile(r"(?<![/\w.-])(launchctl|pkgutil|sleep|ls|rm|bash|cat|grep|sed|awk|defaults|security|sudo)\b")
        for line in code_lines(self.script):
            unquoted = re.sub(r'"[^"]*"', '""', line)
            if unquoted.startswith(("echo ", "printf ")):
                continue
            self.assertIsNone(programs.search(unquoted), "a program is run by its name alone in: " + line)

    def test_the_paths_are_the_ones_varco_uses(self):
        def source(path):
            return (PROJECT / path).read_text()
        self.assertIn("plist=/Library/LaunchDaemons/$label.plist", source("Service/Installer/postinstall"))
        self.assertIn("label=local.varcovpn.tunnelservice", source("Service/Installer/postinstall"))
        self.assertIn("runtime=/Library/PrivilegedHelperTools/local.varcovpn.runtime", source("Service/Installer/preinstall"))
        self.assertIn('"/Library/Logs/VARCO/tunnel-service.log"', source("Service/ServiceLog.swift"))
        self.assertIn("lockdir=/private/var/run/varco-dns-lock", source("Resources/dns-guard.sh"))
        self.assertIn("--identifier local.varcovpn.package", source("Build.command"))
        self.assertIn("Applications/VARCO.app", source("Build.command"))
        self.assertIn('.appendingPathComponent("VarcoVPN", isDirectory: true)', source("Sources/Model.swift"))
        self.assertIn('kSecAttrService as String: "local.varcovpn.client.openvpn"', source("Sources/Authentication.swift"))
        self.assertIn("<key>CFBundleIdentifier</key><string>local.varcovpn.client</string>", source("Info.plist"))
        for expected in ["/usr/sbin/pkgutil --forget local.varcovpn.package", "/bin/launchctl bootout \"$job\"",
                         "job=system/local.varcovpn.tunnelservice"]:
            self.assertIn(expected, root_steps(self.script))
        self.assertIn("/usr/bin/defaults delete local.varcovpn.client", self.script)
        self.assertIn("/usr/bin/security delete-generic-password -s local.varcovpn.client.openvpn", self.script)

    def test_list_removes_nothing(self):
        result = self.uninstall("", "--list")
        self.assertEqual(result.returncode, 0, result.stderr)
        for path in ["/Library/LaunchDaemons/local.varcovpn.tunnelservice.plist", "/Library/PrivilegedHelperTools/local.varcovpn.runtime",
                     "/Applications/VARCO.app", "/Library/Logs/VARCO", "local.varcovpn.package",
                     "~/Library/Application Support/VarcoVPN", "local.varcovpn.client.openvpn"]:
            self.assertIn(path, result.stdout)
        self.assertTrue(result.stdout.rstrip().endswith("Nothing was removed."))
        self.assertEqual(self.called(), [])
        self.assertTrue((self.data / "profiles.json").exists())

    def test_an_unknown_argument_is_refused(self):
        result = self.uninstall("y\ny\n", "--force")
        self.assertEqual(result.returncode, 2)
        self.assertIn("Usage:", result.stdout)
        self.assertEqual(self.called(), [])

    def test_no_is_the_default(self):
        for answers in ["", "\n", "n\n", "maybe\n", "no, yes\n"]:
            result = self.uninstall(answers)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Nothing was removed.", result.stdout)
            self.assertEqual(self.names(), ["pgrep"], "after the answer %r" % answers)
            self.calls.unlink()
        self.assertTrue((self.data / "profiles.json").exists())

    def test_a_running_app_must_be_quit_first(self):
        result = self.uninstall("y\ny\n", VARCO_RUNNING="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("VARCO is running. Quit it first", result.stdout)
        self.assertEqual(self.called(), [["pgrep", "-x", "VARCO"]])
        self.assertTrue((self.data / "profiles.json").exists())

    def test_a_home_that_is_no_absolute_path_is_refused(self):
        for home in ["", "relative/home", "/"]:
            result = self.uninstall("y\ny\n", HOME=home)
            self.assertEqual(result.returncode, 1, "HOME=%r" % home)
            self.assertIn("Nothing was removed.", result.stdout)
            self.assertEqual(self.called(), [])

    def test_the_system_part_is_one_sudo_call_and_keeps_the_user_data(self):
        result = self.uninstall("y\nn\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.called()
        self.assertEqual([call[0] for call in calls], ["pgrep", "sudo"])
        # Exactly the text of the script, handed to the system bash.
        self.assertEqual(calls[1][1:4], ["-p", "Password of %p, to remove VARCO: ", "/bin/bash"])
        self.assertEqual(calls[1][4], "-c")
        self.assertEqual("\n".join(calls[1][5:]), root_steps(self.script))
        self.assertIn("Your profiles, saved VPN logins and preferences were kept.", result.stdout)
        self.assertTrue((self.data / "profiles.json").exists())

    def test_user_data_goes_only_after_the_second_yes(self):
        other = self.home / "Library" / "Application Support" / "Other"
        other.mkdir()
        result = self.uninstall("Y\nyes\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.data.exists())
        self.assertTrue(other.exists(), "something else than the VARCO folder was removed")
        calls = self.called()
        self.assertEqual([call[0] for call in calls], ["pgrep", "sudo", "defaults", "security", "security", "security"])
        self.assertEqual(calls[2], ["defaults", "delete", "local.varcovpn.client"])
        for call in calls[3:]:
            self.assertEqual(call, ["security", "delete-generic-password", "-s", "local.varcovpn.client.openvpn"])
        self.assertIn("removed           " + str(self.data), result.stdout)
        self.assertIn("removed           2 saved VPN login(s) from the Keychain", result.stdout)

    def test_a_failed_system_part_leaves_the_user_data_alone(self):
        result = self.uninstall("y\ny\n", SUDO_RC="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Your profiles, logins and preferences were left alone.", result.stdout)
        self.assertEqual(self.names(), ["pgrep", "sudo"])
        self.assertTrue((self.data / "profiles.json").exists())

    def test_the_readme_describes_it(self):
        readme = (PROJECT / "README.md").read_text()
        self.assertTrue("\n## Uninstall\n" in readme, "README.md has no Uninstall section")
        self.assertTrue("bash Uninstall.command" in readme, "README.md does not say how to run the uninstaller")


class GateTests(unittest.TestCase):
    """Tests/check.sh is the one gate, and the three programs are listed once."""

    def setUp(self):
        self.gate = (PROJECT / "Tests" / "check.sh").read_text()
        self.build = (PROJECT / "Build.command").read_text()
        self.lists = (PROJECT / "SourceLists.sh").read_text()

    def test_the_gate_runs_every_check(self):
        checks = sorted(path.name for path in (PROJECT / "Tests").glob("*Check.swift"))
        self.assertIn("ServicePolicyCheck.swift", checks)
        for name in checks:
            if name == "KeychainCheck.swift":
                # Manual: it writes to the Keychain of whoever runs it (AI.md).
                self.assertNotIn(name, self.gate)
                continue
            self.assertEqual(self.gate.count("Tests/" + name), 1, name + " is not compiled once by Tests/check.sh")
        # Every executable that is built is run, and the Python tests are discovered.
        built = re.findall(r'-o "\$work/(check-[a-z]+)"', self.gate)
        self.assertEqual(len(built), len(checks) - 1)
        for name in built:
            self.assertIn('\n    "$work/%s"\n' % name, self.gate)
        self.assertIn("python3 -B -m unittest discover -s Tests", self.gate)

    def test_the_build_runs_the_gate_and_shares_its_source_lists(self):
        self.assertIn("bash Tests/check.sh", self.build)
        for script in [self.gate, self.build]:
            self.assertIn(". ./SourceLists.sh", script)
            for name in ["app_sources", "client_sources", "service_sources"]:
                self.assertIn('"${%s[@]}"' % name, script)
        # No second list of a program's sources next to the shared one.
        self.assertNotIn("Service/main.swift", self.build + self.gate)
        self.assertNotIn("Service/Client/main.swift", self.build + self.gate)
        self.assertNotIn("Sources/*.swift", self.build + self.gate)

    def test_every_service_source_is_listed(self):
        for path in sorted((PROJECT / "Service").rglob("*.swift")):
            name = str(path.relative_to(PROJECT))
            self.assertIn(name, self.lists, name + " is compiled into no program")
        for name in re.findall(r"S\w+/[\w/]+\.swift", self.lists):
            self.assertTrue((PROJECT / name).is_file(), "SourceLists.sh names " + name + ", which does not exist")

    def test_test_sandboxes_are_ignored_by_git(self):
        ignored = (PROJECT / ".gitignore").read_text().splitlines()
        for pattern in ["/tmp*/", "/varco-test-*/", "/dist/"]:
            self.assertIn(pattern, ignored)


class CaskTests(unittest.TestCase):
    """The Homebrew cask (.github/homebrew/varco.rb) and the script that fills it in."""

    TEMPLATE = PROJECT / ".github/homebrew/varco.rb"

    def test_the_cask_removes_what_the_uninstaller_removes(self):
        cask = self.TEMPLATE.read_text()
        script = UNINSTALL.read_text()
        paths = [removal.split()[-1] for removal in SYSTEM_REMOVALS]
        paths += [USER_REMOVALS[0].split('"')[1].replace("$HOME", "~"),
                  "~/Library/Preferences/local.varcovpn.client.plist"]
        for path in paths:
            self.assertIn('"%s"' % path, cask, "the cask does not remove " + path)
        for name in ["local.varcovpn.tunnelservice", "local.varcovpn.package", "local.varcovpn.client.openvpn",
                     "defaults delete local.varcovpn.client"]:
            self.assertIn(name, script, "Uninstall.command no longer removes " + name)
        for piece in ['launchctl: "local.varcovpn.tunnelservice"', '"local.varcovpn.package"',
                      "delete-generic-password ", "-s local.varcovpn.client.openvpn"]:
            self.assertIn(piece, cask)

    def test_the_cask_is_filled_in_from_the_built_packages(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            for arch, minos in [("arm64", "15.0"), ("x86_64", "14.0")]:
                (out / ("VARCO-1.2.3-%s.pkg" % arch)).write_bytes(arch.encode())
                (out / ("manifest-%s.json" % arch)).write_text(
                    '{"files": [{"path": "bin/wg", "minos": "%s"}, {"path": "lib/x.dylib", "minos": "11.0"}]}' % minos)
            done = subprocess.run(["python3", str(PROJECT / ".github/scripts/cask.py"), folder],
                                  capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        cask = done.stdout
        self.assertIn('version "1.2.3"', cask)
        for arch, key in [("arm64", "arm:   "), ("x86_64", "intel: ")]:
            self.assertIn('%s"%s"' % (key, hashlib.sha256(arch.encode()).hexdigest()), cask)
        self.assertIn('depends_on macos: :sequoia', cask, "the oldest macOS of both packages is the higher one")
        self.assertNotRegex(cask, r"@[A-Z0-9_]+@")


if __name__ == "__main__":
    unittest.main()
