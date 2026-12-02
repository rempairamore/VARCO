<p align="center">
  <img src="docs/varco-icon.png" width="112" height="112" alt="VARCO app icon">
</p>

<h1 align="center">VARCO</h1>

<p align="center"><strong>WireGuard, OpenVPN and port knocking, from the macOS menu bar.</strong></p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13%2B-24292f" alt="Requires macOS 13 or later">
  <img src="https://img.shields.io/badge/VPN-OpenVPN%20%7C%20WireGuard-176653" alt="Supports OpenVPN and WireGuard">
  <img src="https://img.shields.io/badge/license-GPL--3.0-e76f42" alt="License: GPL-3.0">
</p>

<p align="center">
  <img src="docs/popover-dark.png" width="376" alt="The VARCO menu bar popover: a connected WireGuard VPN with its time, other VPNs with grey switches, and two doors with their knock buttons">
</p>

VARCO is a small menu bar app for people who reach their own servers through a VPN. Import a WireGuard or OpenVPN profile, turn on its switch, and you are connected, without typing an administrator password each time. If the server hides behind port knocking, VARCO knocks first.

## Features

- **One switch per VPN.** WireGuard (`.conf`) and OpenVPN (`.ovpn`) profiles, one connection at a time.
- **Port knocking built in.** Knock before connecting, or open a protected port (a "door") on its own and keep an eye on it.
- **Always know where you are.** The menu bar icon shows connecting, connected and failed. When something goes wrong, the reason stays next to the profile, and VARCO notifies you if a VPN drops.
- **No password prompts.** A small background service starts the VPN for you. It obeys only the app it was built with, and checks every configuration before it runs it.
- **Logins in the Keychain.** OpenVPN usernames and passwords are never written to your files or shown again.

## Install

### With Homebrew

```sh
brew install --cask rempairamore/tap/varco
```

Homebrew also installs knock, for port knocking. Then open **VARCO** from Applications.

### Download

1. From the [latest release](https://github.com/rempairamore/VARCO/releases/latest), download the package for your Mac: `arm64` for Apple silicon, `x86_64` for Intel. The release says which macOS version each package needs and which engines it holds: Homebrew no longer builds new versions for Intel, so the Intel package may hold older ones.
2. Open it. The package is not signed with an Apple Developer ID, so macOS stops it the first time: open **System Settings → Privacy & Security**, click **Open Anyway**, and open the package again.
3. Follow the installer, which asks for an administrator password once, then open **VARCO** from Applications. Its icon appears in the menu bar.

To open doors with port knocking, also install [Homebrew](https://brew.sh) and run `brew install knock`.

### Build it yourself

On macOS 13 or later, with [Homebrew](https://brew.sh) and the Xcode Command Line Tools (`xcode-select --install`):

```sh
# 1. The engines you need: all of them, or only some
brew install openvpn wireguard-tools wireguard-go knock

# 2. Get the code and build the installer
git clone https://github.com/rempairamore/VARCO.git
cd VARCO
bash Build.command
```

`Build.command` first runs the project's checks (a few minutes; nothing is installed and no VPN is started), then builds `dist/VARCO.pkg` and opens it in the installer.

> [!NOTE]
> macOS may ask you to allow VARCO's background service under **System Settings → General → Login Items**. VARCO tells you when, with a button that takes you there.

## Quick start

### Connect a VPN

1. Click the VARCO icon in the menu bar, then **Manage profiles**.
2. Choose **Add or import… → Import VPN profile…** and pick your `.conf` or `.ovpn` file, or drag the file onto the window.
3. Turn on the switch next to the profile, in the window or in the menu bar.

If the OpenVPN server asks for a login, select the profile, click **Edit…** and fill in **Auth Username** and **Auth Password**.

### Open a door with port knocking

1. Choose **Add or import… → New knocking profile…**.
2. Enter the host, the port sequence (for example `1234:tcp, 5678:udp`) and the TCP port the knock opens.
3. Click the hand: red means closed, orange means checking or knocking, green means open.

Turn on **Check periodically** to keep watching the door and, if you like, reopen it when it closes. **Open when VARCO starts** knocks every time VARCO opens.

### Knock before a VPN

Edit a VPN profile and turn on **Knock before connecting**. VARCO checks the protected port first and knocks only when it is closed. If the VPN later loses its server, VARCO knocks again, at most once a minute.

The check is `/usr/bin/nc -zv -G 1 -w 1 HOST PORT`, so the protected port must be TCP. For a WireGuard or OpenVPN server on UDP, choose a TCP service behind the same firewall rule.

## A quick tour

<p align="center">
  <img src="docs/window-dark.png" width="760" alt="The VARCO profiles window: a sidebar with the VPN and door knocking profiles and the VARCO settings, and the details of a connected WireGuard profile">
</p>

- **The popover** shows the current session and its time at the top, then your VPNs and your doors, six per page. While one VPN is on, the other switches are grey.
- **The profiles window** is laid out like System Settings: your profiles on the left, with **General**, **VPN service**, **Engines and knock** and **Logs** under them, and the details of the selected profile on the right.
- **Appearance**, under **General**, follows macOS or keeps VARCO always light or always dark. Dark uses the [Dracula](https://draculatheme.com) colours.
- **Logs** keeps the last 1,000 VPN and knocking events since VARCO opened. You can search, copy and export them. The background service writes its own log to `/Library/Logs/VARCO/tunnel-service.log` and never records keys or passwords.
- **The menu bar icon** is a tunnel: still when idle, moving while VARCO connects, lit when the VPN is up, and with a small badge when the last connection failed.

<p align="center">
  <img src="Preview.png" width="640" alt="The VARCO icon and its menu bar states in the light and dark appearances">
</p>

## Update

Run `brew upgrade --cask rempairamore/tap/varco`, install the package of a newer release over the old one or, if you build VARCO yourself, quit it and run `bash Build.command` again. Your profiles, logins and settings are kept.

If you build it yourself, rebuild also after `brew upgrade` of OpenVPN or WireGuard. VARCO runs its own copy of the engines, taken when it was built, and **Engines and knock** tells you when Homebrew has a newer version.

## Uninstall

With Homebrew, `brew uninstall --cask rempairamore/tap/varco` removes VARCO; add `--zap` to remove your profiles, preferences and saved VPN logins too.

Otherwise dragging the app to the Trash is not enough. Quit VARCO and run:

```sh
bash Uninstall.command
```

It shows what it will remove and asks before it starts: the app, the background service, the engines and the log. A second question decides whether your profiles, preferences and Keychain logins go too; the default keeps them. `bash Uninstall.command --list` only shows the list.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| *macOS is not running the VPN service of VARCO* | Allow VARCO under **System Settings → General → Login Items**. |
| *The installed VPN service is from another build of VARCO* | Install the package again: the app and the service must come from the same build. |
| The Keychain asks for your password after an update | Choose **Always Allow**. Each build is signed ad hoc, so macOS sees it as a new app. |
| *The VPN server did not answer* (OpenVPN) | The network may block OpenVPN over UDP. Try the TCP version of the profile, another server or another network. |
| A profile is refused on import | VARCO names the file and the line. Scripts, plugins, unsupported options and missing certificate files are refused. |
| Doors do nothing | Install knock with `brew install knock`, then look at **Engines and knock**. |

## Good to know

- VARCO connects one VPN at a time.
- Logins that need you during the connection, such as one-time codes or a passphrase on a private key, are not supported.
- VARCO is signed ad hoc and not notarized, so macOS asks you to confirm the package the first time. Each package holds Homebrew's OpenVPN and WireGuard for one processor, and runs on the macOS version its release names or later.

<details>
<summary><strong>What the installer puts on your Mac</strong></summary>

- `/Applications/VARCO.app`, the menu bar app.
- A background service that runs as root: `/Library/LaunchDaemons/local.varcovpn.tunnelservice.plist`. It starts and stops the VPN. It accepts requests only from the app it was built with and from the user at the Mac's screen, and it checks every configuration against a fixed list of what a VPN profile may contain before it runs anything.
- A protected copy of the VPN engines and the libraries they need: `/Library/PrivilegedHelperTools/local.varcovpn.runtime`. The service runs this copy, never the one in Homebrew. `manifest.json` in that folder records what was packaged.
- The service log: `/Library/Logs/VARCO/tunnel-service.log`.

Your profiles and private copies of their configurations live in `~/Library/Application Support/VarcoVPN`.

</details>

<details>
<summary><strong>Build options</strong></summary>

- `VARCO_NO_OPEN=1` builds the package without opening the installer.
- `VARCO_SKIP_CHECKS=1` skips the checks, for a second build of the same code.
- `VARCO_SIGN_IDENTITY="Developer ID Application: …"` signs the app, its XPC client and the service with a code-signing identity you have. The packaged engines stay signed ad hoc and the package stays unsigned.

</details>

## For developers

- `bash Tests/check.sh` runs every offline check: no VPN is started and nothing is installed.
- Every push to `main` runs the [release workflow](.github/workflows/release.yml): the checks, then the packages for Apple silicon and Intel on GitHub's Macs, published on the release of the version in `Info.plist`. The same version gets its packages replaced; raise `CFBundleShortVersionString` and `CFBundleVersion` for a new release.
- After each release, the [VirusTotal workflow](.github/workflows/virustotal.yml) sends the packages to [VirusTotal](https://www.virustotal.com) and adds what its antivirus engines found to the release notes. It needs the API key of a VirusTotal account in the repository secret `VT_API_KEY`; without it the scan is skipped.
- [AI.md](AI.md) is the developer guide: where everything is, the rules the code keeps, and the manual test plan.
- `Sources/` holds the app, `Service/` the privileged service with its XPC client and installer scripts, `Resources/` the scripts the service runs, `Tests/` the checks and `Artwork/` the tools that draw the icon.

## License

VARCO is free software, released under the [GNU General Public License v3.0](LICENSE).

The packages also contain OpenVPN, the WireGuard tools and the libraries they use, built by Homebrew, each under its own license; every release carries their source code. OpenVPN is a registered trademark of OpenVPN Inc., and WireGuard is a registered trademark of Jason A. Donenfeld. VARCO is not affiliated with either; their marks appear only to name the protocols.
