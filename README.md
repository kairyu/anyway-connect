# AnywayConnect

A generic, mostly-native macOS menu bar client for **OpenConnect**-compatible
SSL VPNs (AnyConnect/ocserv, Pulse, GlobalProtect, F5, Fortinet, etc.). Built
because the stock vendor clients don't always let you do what you want (e.g.
keep LAN access on).

The name is a wink at Cisco AnyConnect: it connects *anyway*, on your terms.

## What it is

- A native Swift `NSStatusItem` app: a globe icon that gains a padlock when the
  tunnel is up, and no Dock icon in normal use.
- One menu for everything — connect, switch endpoint, disconnect — with the
  endpoint you're on ticked and a coloured status dot.
- Your public IP and country in the menu, looked up from Cloudflare
  (`https://1.1.1.1/cdn-cgi/trace`). That is a request to a third party, so it
  can be switched off under **Settings ▸ General ▸ Menu bar**; off means no
  requests at all. See [Public IP](docs/FEATURES.md#public-ip).
- A Settings window for profiles, endpoints, LAN bypass, auto-reconnect, launch
  at login, installing the privileged helper, and AI assistant access (MCP).
- Reconnects by itself if the tunnel drops.
- An optional MCP server, off by default, so AI assistants can check and control
  the VPN, after you approve each assistant app. See
  [AI assistants (MCP)](#ai-assistants-mcp).

For how any of that actually behaves, see **[docs/FEATURES.md](docs/FEATURES.md)**.

Requires macOS 14 or later.

## Install

```
brew tap kairyu/tap
brew trust --tap kairyu/tap
brew install --cask anyway-connect
```

`brew trust` is needed because Homebrew 6.0 does not evaluate code from a
third-party tap until you say so. Without it the tap is present but its cask is
never loaded. Inspect what you are trusting first if you like — it is one file,
[`Casks/anyway-connect.rb`](https://github.com/kairyu/homebrew-tap/blob/main/Casks/anyway-connect.rb).

The cask declares `openconnect` and `xmlstarlet` as dependencies, so installing
it also brings the VPN binary, `vpnc-script` and the posture-check tooling —
nothing to install by hand. Uninstalling unregisters the privileged daemon and
removes the root-owned files it installed, which dragging the app to the Trash
would not.

Alternatively, download the notarized zip from
[Releases](https://github.com/kairyu/anyway-connect/releases) and move
`AnywayConnect.app` to `/Applications` — you will need `openconnect` yourself in
that case (`brew install openconnect xmlstarlet`).

More on the tap, including why it isn't in `homebrew/cask` and what the cask's
uninstall stanza cleans up, is in
[docs/FEATURES.md](docs/FEATURES.md#homebrew).

## Updates

Release builds update themselves with [Sparkle](https://sparkle-project.org). Once
a day the app asks GitHub whether a newer release exists and, if one does, asks you
before downloading or installing anything. **Check for Updates…** in the menu, or
**Check Now** in **Settings ▸ General ▸ Updates**, checks straight away, and the same
Settings row turns the daily check off.
Installing quits and relaunches the app; the VPN connection stays up.

An update is installed only if both the feed and the download carry a valid
signature from the project's update key, which is built into the app.
Development, pull-request and release-candidate builds never check for updates.

If you installed with Homebrew, nothing changes for you. The cask declares
`auto_updates true`, so `brew upgrade` leaves the app alone once it has updated
itself, and still upgrades it if brew gets there first. `brew upgrade --greedy`
always reinstalls.

An update cannot replace the root-owned files the privileged helper installed. When
a new version changes them, the app asks once, after relaunching, whether to update
them, which takes an administrator password.

How the feed, the signing key and the release approval fit together is in
[docs/FEATURES.md](docs/FEATURES.md#in-app-updates).

## AI assistants (MCP)

AnywayConnect ships a small [Model Context Protocol](https://modelcontextprotocol.io)
server, so an AI client such as Kiro or Claude Desktop can check and control the VPN.
It is off until you turn it on.

What an assistant can do:

- `get_status`: connection state, the current endpoint, the active profile, the
  public IP, the privileged method connects use (`daemon`, `root_helper` or `none`)
  and whether it is ready, and the app version.
- `list_endpoints`: the active profile's endpoints, and every profile with its id,
  name, endpoint count and whether it is the active one.
- `switch_profile`: make another profile active, by id or name, as the menu's
  **Profile** item does. The tunnel is left alone.
- `connect`: connect to an endpoint of the active profile by key or label, switching
  if already connected.
- `disconnect`: disconnect.
- `refresh_public_ip`: look the public IP up again, like **Refresh status**.
- `get_logs`: recent tunnel log lines, with cookies, tokens and passwords removed.

To set it up:

1. Turn on **Settings ▸ AI Assistants ▸ Allow AI assistants to control
   AnywayConnect**.
2. Click **Show Config…**, choose your client (Kiro, Claude Desktop, Claude Code,
   Cursor, VS Code or Codex CLI) and click **Copy**. The sheet says where the snippet
   goes, and the snippet already holds this app's own helper path. For an app in
   `/Applications`, Kiro's is:

   ```json
   {
     "mcpServers": {
       "anyway-connect": {
         "command": "/Applications/AnywayConnect.app/Contents/MacOS/anyway-mcp"
       }
     }
   }
   ```

   | Client | Where it goes |
   | --- | --- |
   | [Kiro](https://kiro.dev/docs/mcp/configuration/) | `~/.kiro/settings/mcp.json`, under `mcpServers` |
   | [Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers) | `~/Library/Application Support/Claude/claude_desktop_config.json`, under `mcpServers` |
   | [Claude Code](https://code.claude.com/docs/en/mcp) | a `claude mcp add --transport stdio --scope user …` command to run in Terminal |
   | [Cursor](https://docs.grok.com/build/agents-window/mcp) | `~/.cursor/mcp.json`, under `mcpServers`, with `"type": "stdio"` |
   | [VS Code](https://code.visualstudio.com/docs/copilot/reference/mcp-configuration) | `~/.copilot/mcp-config.json` (Copilot's portable format), under `mcpServers`, with `"type": "stdio"` and `"tools": ["*"]` |
   | [Codex CLI](https://learn.chatgpt.com/docs/extend/mcp?surface=cli) | `~/.codex/config.toml`, as an `[mcp_servers.anyway-connect]` table |

3. The first time your client uses a tool, AnywayConnect asks
   **“Kiro” wants to control AnywayConnect** with **Allow** and **Don't Allow**. The
   tool call waits up to 25 seconds for your answer; if you take longer, the assistant
   is told to wait for approval and call again. Both answers are remembered.

The **Apps** list on the same tab shows every app that has asked, with what you answered
and when. **Remove** forgets the selected app and **Remove All** forgets them all, which means they
are asked again the next time they call a tool. Turning the setting off removes the
socket but keeps the list, so turning it back on does not ask again. An app you
declined gets an error saying where to change that.

Which app is asking is decided by AnywayConnect, not by the assistant: it is the
process that started the helper (for Kiro, its `Kiro Helper (Plugin)` process), checked
by its code signature on every call. The prompt shows the team ID and signing
identifier, or **unsigned, identified by path** for a program that is not signed with
an Apple-issued identity (ad-hoc, linker-signed, self-signed or enterprise
certificates, or none: most scripts, Homebrew `node` and `python`, your own builds).
Such a program is remembered by its exact path, so whatever program is at that path
later gets the same answer, and a path that changes on upgrade (for example after
`brew upgrade node`) is asked about again; remove the old entry from the list. The
name in the prompt is only a hint; the identity line is what to trust. Approving a
shell or an interpreter such as `node` or `python` approves everything it runs, and
the prompt says so.

`connect` cannot finish on its own: sign-in still happens in your browser, so the
assistant starts the connect and then checks `get_status` until it says `connected`.
Your client asks before running `connect` or `disconnect`, because both are marked as
destructive (a connect while connected drops the current tunnel first).
Profiles and endpoints can only be created, edited or deleted in Settings, not by an
assistant.

How it is kept local and limited to you:

- The helper talks to the running app over a Unix socket in
  `~/Library/Application Support/me.kairyu.anywayconnect/mcp/` (folder `0700`, socket
  `0600`). Nothing listens on the network.
- The socket exists only while the setting is on. With it off, or the app not running,
  the assistant gets an error telling you where to turn it on. The helper never
  launches the app.
- On every request the app checks that the other end is your user and is the helper
  signed with AnywayConnect's own Developer ID, and the helper checks the app the same
  way. An ad-hoc build cannot use this at all.
- Every call is also checked against your answer for the app that started the
  helper, as above.
- The list is a record of your consent and makes first use by a new app visible. It
  does not defend against malware running as you. Such a program can start the helper
  through an app you approved, or replace itself with one; Kiro 1.7.25 ships with
  Electron's RunAsNode fuse on, so any local program can run Kiro's helper as Node and
  borrow Kiro's approval (Claude Desktop 1.11847.5 has it off). It can also edit the
  list file, which sits beside the socket. Leave the setting off if that matters to
  you.

After AnywayConnect updates, restart the MCP server in your client. Log lines keep
internal host names and addresses, which is what makes them useful. The details are in
[docs/FEATURES.md](docs/FEATURES.md#ai-assistants-mcp).

## First run

1. Launch it; a globe appears in the menu bar.
2. **Settings ▸ Profiles** — add a gateway by hand, or use **Auto-detect…** or
   **Import from File…** (Cisco AnyConnect profile XML).
3. **Settings ▸ General ▸ Privileged helper ▸ Install**, then approve the
   background item when macOS asks. This is what lets connects run without a
   password prompt. Skipping it is fine — connects will prompt for `sudo`.
4. Pick your endpoint from the menu. Authentication opens in your browser.

## How it gets root

Building a tunnel needs root: creating the `utun` interface and editing the
routing table. There are two mechanisms, and Settings shows which is in use.

**A privileged XPC daemon** (preferred). Registered with `SMAppService`, shipped
inside the app bundle, run by launchd as root on demand. It authenticates its
peer by code-signing requirement, so only this app — signed by this team — can
ask it for anything. The tunnel cookie goes over XPC straight into
`openconnect`'s stdin and never touches disk.

**A sudoers helper** (fallback). A single narrowly-scoped root script with a
`NOPASSWD` rule for only that script. Anything running as your user can invoke
it, so its safety rests entirely on argument validation — every path it executes
is hardcoded rather than passed in, and everything it runs must be root-owned.

Both are described properly, including the threat model each is built against, in
[docs/FEATURES.md](docs/FEATURES.md#privileged-backends).

To install the sudoers path from a terminal instead of from Settings:

```
sudo ./scripts/install-privileged.sh
```

Once the daemon works, the sudo grant can be removed:

```
sudo rm /etc/sudoers.d/anyway-connect
sudo rm /usr/local/sbin/anyway-root-helper.sh
```

Leave `/usr/local/libexec/anyway-connect/` in place — the daemon uses it too.

## Config

`~/.config/anyway-connect/config.json`, editable from Settings or by hand. A
fresh install ships zero profiles and writes no file until you change something.
`config/config.sample.json` documents the schema.

## Building from source

The app is a UI and lifecycle manager: it **relies on an external `openconnect`
binary**, which the cask would normally install for you.

```
brew install openconnect         # provides openconnect + vpnc-script
brew install xmlstarlet          # for gateways needing the CSD/posture step
./build-app.sh
open AnywayConnect.app
```

Paths are auto-detected, and configurable in Settings if yours differ.

The repository root carries a `VERSION` file holding the **next intended
release** — dotted integers, nothing else — and the workflows pass it to
`build-app.sh` as `ANYWAY_VERSION`. A plain local `./build-app.sh` does not read
it: it derives its version from `git describe`, which says where your working
tree sits relative to the last tag that actually shipped. That is deliberately
not the same thing as `VERSION`, because a development build at an arbitrary
commit claiming to be `1.0.2` would be advertising a version that does not exist
yet. To build locally with the version a release would carry:

```
ANYWAY_VERSION="v$(cat VERSION)" ./build-app.sh
```

The build stages into `AnywayConnect.app.staging` and swaps it over the real
bundle only once signing and verification pass, so a build that dies partway
leaves the working app alone.

To check a build for more than "it compiled":

```
sh scripts/verify-bundle.sh AnywayConnect.app
sh test/test-connect-flow.sh
```

The first asserts what signing cannot — that the icon is present at all ten
sizes, that the daemon's launchd identity is internally consistent, that the
bundled `vpnc-script` carries its patch, and that the hardened runtime is on both
executables. The second drives the connect flow against a mock `openconnect`,
covering argument handling and cookie hygiene.

A **Developer ID** signing identity is needed for the preferred privileged
backend. Without one the build still works and the app still connects — it falls
back to `sudo`.

A local build is **signed but not notarized**. That's fine on the machine that
built it, since locally built files carry no quarantine flag, but a copy that
travels — zipped, downloaded, AirDropped — will be stopped by Gatekeeper. To
notarize one by hand:

```
sh scripts/notarize.sh AnywayConnect.app
```

CI's build matrix needs **no secrets**, which is what lets it run on forks, and
it is the job that gates a merge. A second job does need the certificate, and
produces the one artifact that will launch on another machine.

Shipping is four beats, and pushing a tag is not one of them:

1. **Edit `VERSION`** to the version you intend to release.
2. **Open a pull request.** Its run publishes a notarized
   `v<VERSION>-rc.<run>` prerelease you can install and test. The Homebrew tap
   is untouched and nobody is asked to approve anything.
3. **Merge.** That is what creates the annotated `v<VERSION>` tag and the
   release, which stays a prerelease for now.
4. **Approve the publish step.** Nothing reaches users until you do: the
   approval publishes the signed update feed, makes the release Latest, and pushes
   the cask to `kairyu/homebrew-tap`.

A final release also needs the update signing key set up once; until it is, the
release workflow refuses with a message saying what is missing (see
[In-app updates](docs/FEATURES.md#in-app-updates)).

Leaving `VERSION` alone releases nothing, which is the ordinary case. A
hand-pushed `v*` tag still works as an escape hatch. See
[docs/FEATURES.md](docs/FEATURES.md#ci-and-releases) for the secrets all of that
needs.

## When the network goes unusable

```
sh scripts/anyway-diag.sh
```

Answers one question in about twenty seconds: **is this AnywayConnect's fault,
or something else on this machine?** It is read-only, needs no sudo, and never
hangs, so it is safe to run mid-incident without reading it first. It checks the
default routes with its own on-link check, looks for
leftover VPN routes and tunnel DNS overrides, probes each network layer
separately, and counts recent errors from the other network extensions
installed here — then gives one plain verdict, including "cannot tell" when that
is the honest answer. Everything it collected is saved to
`~/Library/Logs/anyway-connect/diag-<timestamp>/`, which survives a reboot (the
ten newest are kept), redacted so it can be attached to a bug report.
`--quick` halves the runtime by skipping the log queries; see
[docs/FEATURES.md](docs/FEATURES.md#diagnosing-a-wedged-network--scriptsanyway-diagsh)
for what each section means.

**The on-link route fix in 1.0.3.** Versions up to 1.0.2 also added an
`-ifscope` copy of each on-link route (the local subnet, and any exception
inside it), and nothing removed it. On a return to the same network it stayed
bound to the interface's old address, which Private Wi-Fi Address rotation
changes, so everything on that network, the router included, failed with errno
49. 1.0.3 no longer adds the copy. After upgrading, open **Settings ▸ General ▸
Privileged helper** and click **Update** (or **Install**), so the root-owned
`route-wrapper.sh` is replaced. A leftover copy is removed the next time you
connect on that network with "My local network" on, or by hand:

```
sudo route -n delete -net 10.0.1.0/24 -ifscope en0
```

Use your own subnet and interface.

## Compliance note

Keeping your local LAN (or other networks) reachable while connected to a
corporate VPN may violate that organization's acceptable-use / split-tunnel
policy. This is a generic tool; **you are responsible for using it in
compliance with the policies of any network you connect to.**

## License

MIT — see [LICENSE](LICENSE).

