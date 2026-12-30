# AnywayConnect

A generic, mostly-native macOS menu bar client for **OpenConnect**-compatible
SSL VPNs (AnyConnect/ocserv, Pulse, GlobalProtect, F5, Fortinet, etc.). Built
because the stock vendor clients don't always let you do what you want (e.g.
keep LAN access on).

The name is a wink at Cisco AnyConnect: it connects *anyway*, on your terms.

## What it is

- A native Swift menu bar app: a globe icon that gains a padlock when the tunnel
  is up, and no Dock icon in normal use.
- One menu for everything: connect, switch endpoint, disconnect, with your
  public IP and country (looked up from Cloudflare; can be switched off).
- A Settings window for profiles, endpoints, LAN bypass, auto-reconnect, launch
  at login and the privileged helper, and a **Status…** window with the
  connection, its routes and the tunnel log. See
  [Status window](docs/FEATURES.md#status-window).
- Split tunnelling per profile: **Exclude** (the default) sends a list around the
  VPN, **Include** sends only a list through it. Lists take IPv4 addresses, CIDRs
  and domains, and edits apply to a connected tunnel. An optional **Local VPN
  proxy** (SOCKS5 on `127.0.0.1`) lets chosen apps use the VPN. Its own ordered
  rules on Profiles ▸ Proxy decide, per connection, what goes through the VPN and
  what goes out directly, for every app that uses it. See
  [Split tunnel modes](docs/FEATURES.md#split-tunnel-modes).
- Reconnects by itself if the tunnel drops, and updates itself.
- An optional MCP server, off by default, so AI assistants can check and control
  the VPN once you approve them.

How all of it behaves is in **[docs/FEATURES.md](docs/FEATURES.md)**.

Requires macOS 14 or later.

## Install

```
brew tap kairyu/tap
brew trust --tap kairyu/tap
brew install --cask anyway-connect
```

`brew trust` is required because Homebrew 6.0 does not load casks from
third-party taps until you trust them. The cask also installs `openconnect` and
`xmlstarlet`.

Or download the notarized zip from
[Releases](https://github.com/kairyu/anyway-connect/releases), move
`AnywayConnect.app` to `/Applications`, and run
`brew install openconnect xmlstarlet`.

## First run

1. Launch it; a globe appears in the menu bar.
2. **Settings ▸ Profiles**: add a gateway by hand, or use **Auto-detect…** or
   **Import from File…** (Cisco AnyConnect profile XML).
3. **Settings ▸ General ▸ Privileged helper ▸ Install**, and approve the
   background item when macOS asks. Without it, each connect asks for your
   password.
4. Pick an endpoint from the menu. Sign-in opens in your browser.

## Updates

Release builds check for updates once a day and ask before installing. **Check
for Updates…** in the menu, or **Check Now** in **Settings ▸ General**, checks
straight away. The VPN stays connected while the app relaunches. Updates are
installed only if they're signed with the project's key.

Homebrew users are covered too: the cask declares `auto_updates true`, so brew
and the app don't fight over updates. See
[In-app updates](docs/FEATURES.md#in-app-updates).

## How it gets root

Building a tunnel needs root, for the `utun` interface and the routing table.
The preferred way is a privileged daemon inside the app, which only this signed
app can talk to. The fallback is a narrowly-scoped `sudo` helper. Settings shows
which one is in use; see
[Privileged backends](docs/FEATURES.md#privileged-backends).

## Config

`~/.config/anyway-connect/config.json`, editable from Settings or by hand.
`config/config.sample.json` documents the schema.

## AI assistants (MCP)

A bundled [Model Context Protocol](https://modelcontextprotocol.io) server lets
an AI client such as Kiro or Claude Desktop check the status, list and switch
profiles and endpoints, connect, disconnect, refresh the public IP and read
recent log lines (with secrets removed), and read or edit a profile's split
tunnel settings.

1. Turn it on in **Settings ▸ AI Assistants**. It's off by default.
2. Click **Show Config…**, pick your client (Kiro, Claude Desktop, Claude Code,
   Cursor, VS Code or Codex CLI), and copy the snippet to where the sheet says.
3. The first time a client uses a tool, AnywayConnect asks what it may do:
   **Read only** (status, endpoints, routing, logs), **Read and change settings**
   (also profiles, routing lists, the local proxy and its rules, and the public IP check) or
   **Full control** (also connect and disconnect). A call outside that level asks
   again, to allow it once, always, or not. **Settings ▸ AI Assistants** lists
   every app that has asked, where you can change its level, pick tools one by
   one (**Custom…**), or remove it.

The server is local only: nothing listens on the network, and only
AnywayConnect's own signed helper, running as you, can talk to the app. Your
client asks before `connect` and `disconnect`, and sign-in still happens in
your browser. The approval list records your consent; it doesn't stop malware
already running as you. Details, including that limit, are in
[AI assistants (MCP)](docs/FEATURES.md#ai-assistants-mcp).

## When the network goes unusable

```
sh scripts/anyway-diag.sh
```

Tells you in about twenty seconds whether the problem is AnywayConnect or
something else on the machine. It's read-only, needs no `sudo`, and saves a
redacted report to `~/Library/Logs/anyway-connect/`. See
[Diagnosing a wedged network](docs/FEATURES.md#diagnosing-a-wedged-network--scriptsanyway-diagsh).

## Building from source

```
brew install openconnect xmlstarlet
./build-app.sh
open AnywayConnect.app
sh scripts/verify-bundle.sh AnywayConnect.app
sh test/test-connect-flow.sh
```

A Developer ID signing identity is needed for the privileged daemon; without
one the app still works and uses `sudo`. Releases are driven by the `VERSION`
file and an approval step. How builds, CI and releases work is in
[Build pipeline](docs/FEATURES.md#build-pipeline) and
[CI and releases](docs/FEATURES.md#ci-and-releases).

## Compliance note

Keeping your local LAN (or other networks) reachable while connected to a
corporate VPN, using Include mode, or sharing the tunnel through the Local VPN
proxy may violate that organization's acceptable-use / split-tunnel
policy. This is a generic tool; **you are responsible for using it in
compliance with the policies of any network you connect to.**

## License

MIT — see [LICENSE](LICENSE).
