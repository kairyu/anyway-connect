# AnywayConnect — features in detail

Companion to the [README](../README.md), which covers what the app is, how to
install it and how to build it. This document describes how it actually behaves,
and why, in the places where the reasoning is not obvious from the outside.

- [Menu bar](#menu-bar)
- [The menu](#the-menu)
- [When macOS hides the icon](#when-macos-hides-the-icon)
- [Settings](#settings)
- [Profiles and endpoints](#profiles-and-endpoints)
- [Connecting](#connecting)
- [Auto-reconnect](#auto-reconnect)
- [LAN bypass](#lan-bypass)
- [Privileged backends](#privileged-backends)
- [The session cookie](#the-session-cookie)
- [Only one copy runs at a time](#only-one-copy-runs-at-a-time)
- [Icons](#icons)
- [Config](#config)
- [AI assistants (MCP)](#ai-assistants-mcp)
- [In-app updates](#in-app-updates)
- [Build pipeline](#build-pipeline)
- [CI and releases](#ci-and-releases)
- [Homebrew](#homebrew)
- [Tests](#tests)

## Menu bar

The app is an `NSStatusItem` and, in normal use, nothing else — no Dock icon, no
window until you open Settings.

The icon is a globe with a state badge:

| State | Badge |
| --- | --- |
| Disconnected | none |
| Connecting | `ellipsis.circle.fill` |
| Connected | a padlock in a filled disc |

The geometry is deliberate rather than incidental, because a menu bar icon is
small enough that a fraction of a point is visible:

- The canvas is 21 × 19pt, and the globe's **ink** is exactly 15 × 15pt. Sizing
  by the symbol's reported box instead left it visibly smaller, because SF
  Symbols carry asymmetric padding around the glyph.
- The globe is centred vertically by ink, not by box.
- The badge is a 12pt disc centred on an integer point, (15, 6). An even
  diameter needs an integer centre or its edges land mid-pixel and blur.
- The padlock is knocked out of the disc at 0.72 of its height. The stock
  `lock.circle.fill` gives its padlock only about half the disc — narrower than
  the ellipsis it has to be told apart from, which made the most important state
  the least legible one. Above 0.72 the lock's top corners start merging with
  the ring.
- Ink is measured at 16× resolution. The measuring grid becomes the placement
  error, and at 4× the resulting 0.25pt grid was itself the misalignment.

Optionally the connected endpoint's name appears beside the icon, truncated to
18 characters.

## The menu

Every row carries a symbol in one column, which is what keeps the titles on a
single left edge. This matters more than it sounds: macOS 26 supplies a gear for
"Settings…" whether asked to or not, and a menu reserves its image column *per
section between separators* — so one silently decorated row indented four of its
neighbours and nothing else, which looked arbitrary.

Layout, top to bottom:

1. **Status** — a coloured dot with the state: green connected, amber working,
   grey disconnected, followed by the endpoint name when connected. The dot is
   drawn rather than taken from SF Symbols, centred in the same 16pt box the
   symbols occupy, so the column keeps one geometry.
2. **Profile** and, when connected, the **gateway host** it actually reached.
   Then **Public IP** unless it is switched off — see [Public IP](#public-ip).
3. **Stop Connecting** — only while a connect is in flight (hidden while
   disconnecting, which cannot be cancelled safely), and the only enabled row
   then. Without it a connect that never finished left no way out but quitting.
4. **Disconnect** when connected, otherwise a "Connect to" header. It is greyed
   out while an operation is in flight.
5. **Endpoints** — favourites if any are marked, otherwise all of them. An "All
   endpoints" submenu appears only when it would reveal something not already
   listed. Only the endpoint in use is marked, with a tick; one being connected
   shows an ellipsis; the rest are unmarked. Giving every row a globe filled the
   column with a glyph that said nothing, since each row *is* an endpoint.
6. **Profile** submenu, when more than one profile exists, ticking the active one.
7. **Show / Hide endpoint name**, **Refresh status**, **Settings…**,
   **About AnywayConnect**, then **Check for Updates…** in release builds.
8. **Quit AnywayConnect**.

"Check for Updates…" reads **Update Available: 1.0.6…** while Sparkle is holding
back a scheduled update you have not answered yet; clicking it brings that update's
window back. It is greyed out while a check is already running, and absent, not
greyed out, in builds that do not update (see [Which builds
update](#which-builds-update)), like the other rows this menu hides when they cannot
do anything. With no profiles configured it follows "Refresh status" instead.

The name toggle is worded as the action it performs rather than checkmarked —
the same pattern as "Show/Hide Sidebar" — because with a symbol in every row
there is no checkmark column left to report state in.

Endpoint rows are disabled while a connect is in flight. The parent of the "All
endpoints" submenu is disabled too: left enabled it still opened, revealing a
submenu where nothing could be clicked, which reads as the app ignoring you.

### Public IP

An informational row, e.g. `Public IP: 54.240.199.105 (SG)`. It reads
`Public IP: checking…` until the first answer arrives and `Public IP: unavailable`
when the lookup fails.

The address comes from Cloudflare's trace page, `https://1.1.1.1/cdn-cgi/trace`,
which is addressed by IP so it still answers when DNS is broken. Only its `ip=`
and `loc=` lines are used. The request is HTTPS with normal certificate checks, on
an ephemeral session with no cookies or cache, a 5-second timeout and a 4 KB cap
on the response. The ip must be a valid IPv4 or IPv6 address, and the country is
dropped unless it is two capital letters. The response body is never logged.

When it looks:

- once after a connect completes, and once after a disconnect completes;
- when the menu opens, if there is no result yet or the last one is over 60
  seconds old;
- when the setting is switched on;
- when you pick **Refresh status**, however recent the last result. The address
  shown stays until the new answer arrives.

It never looks on the 8-second status poll. At most one request is in flight, and
an answer that arrives after a newer connect or disconnect has started is
discarded, so the menu cannot show the previous network's address. If the poll
notices the tunnel change by itself (a drop, say), the old address is cleared and
the next menu open looks again. An answer that arrives while the menu is open
updates the row in place.

A network change the app does not drive, such as switching Wi-Fi or waking from
sleep with the tunnel down, is not noticed by itself: for up to 60 seconds after
the last answer, opening the menu still shows the previous address. Use **Refresh
status** to look again at once.

The address is the one Cloudflare sees. With split routing, destinations that
bypass the tunnel go out directly and may see a different address.

To turn it off, untick **Settings ▸ General ▸ Menu bar ▸ Show public IP in the
menu** (`general.menubar.showPublicIP` in the config). Off removes the row and the
app makes no requests to Cloudflare at all.

## When macOS hides the icon

macOS decides where a status item goes, and it can place one off-screen. Observed
parked at `{0, -22}` — the window's top edge exactly at the bottom of the primary
display — while the item reported itself visible with its image set, so nothing
in the app's own state hinted at it.

Ruled out individually by test: the icon itself, `isVisible`, item creation, the
delegate lifecycle, disk space, the saved "NSStatusItem Preferred Position"
(absent, valid and deleted all behaved alike), menu bar capacity, Control
Centre's state, and the launch method. A standalone probe placed its icon
correctly on the same machine in every one of those configurations. The state
appears to be keyed to the **bundle identifier**: identical probe code placed its
icon under one identifier and parked it under another.

Because the icon is the entire interface, the app does not merely log this:

1. At startup, a remembered position that lands on no current display is
   discarded. Unplugging a monitor can leave one pointing at empty air — observed
   with a saved x of 5596 on a desktop reaching about 3331.
2. Six seconds in — late enough that layout has settled — it checks whether the
   item made it onto a screen. If not, it tears the item down and builds a new
   one, which asks macOS for a slot afresh.
3. If that fails too, it switches to a **Dock icon** carrying the same menu, on
   right-click and in a menu bar of its own, and says once why it changed shape.
   Connect, Disconnect, Settings and ⌘Q all stay reachable.

The Dock fallback shares `buildMenu()` with the status item, so the two cannot
drift apart.

## Settings

Four panes: **General**, **Profiles**, **AI Assistants**, **Logs**.

### General

| Row | Notes |
| --- | --- |
| Start up | "Launch AnywayConnect at login". Reads and writes `SMAppService.mainApp` directly rather than storing a bool, so it cannot disagree with the system. Awaiting approval counts as on, and says so in the tooltip. |
| Updates | "Check for updates automatically", on by default. It is Sparkle's own setting, kept in the app's defaults rather than the config file. **Check Now** beside it checks at once, like the menu's Check for Updates…, and is greyed out while a check is already running. In a build that does not update, the checkbox is disabled and Check Now is absent. See [In-app updates](#in-app-updates). |
| Active profile | |
| Menu bar | "Show endpoint name in the menu bar" — the same value the menu's toggle writes. "Show public IP in the menu", on by default. The "?" button beside it opens a popover (same text as its tooltip) saying it asks Cloudflare (1.1.1.1); see [Public IP](#public-ip). |
| Auto-reconnect | Enable, plus max retries and delay in seconds. |
| openconnect binary | Blank means automatic; the detected path is shown beneath. |
| Authorization / Method | Which privileged backend to use. The daemon option is disabled, with an explanation, in a build that has no Developer ID. |
| Privileged helper | A two-step status: is it installed, and has macOS been told to allow it. Install / Remove, plus **Open Login Items…** |

The helper status is deliberately two lights rather than one, because
registration and approval fail independently and the remedies differ. "Open
Login Items…" stays visible in every state: macOS can switch a background item
off without telling the app, so the route to the toggle must not depend on the
app having noticed.

The status line also says which path connects will actually take — the privileged
daemon, the root helper, or an interactive `sudo` prompt — so the effect of installing
(or not) is visible rather than implied. MCP `get_status` reports the same path from
the same function.

### Profiles

Per profile: name, and a table of endpoints. Per endpoint: label, host, protocol
(`anyconnect`, `nc`, `gp`, `pulse`, `f5`, `fortinet`, `array`), auth group,
posture/CSD handling, favourite, and LAN bypass settings.

Endpoints can be added by hand, discovered with **Auto-detect…**, or brought in
with **Import from File…** (Cisco AnyConnect / Secure Client profile XML; other
formats are not parsed, and the app says so rather than failing quietly).

A fresh install ships **zero** profiles and writes no config file until you
change something. An earlier version seeded an "Example" profile pointing at
`vpn.example.com`, which was worse than nothing — useless, and undeletable while
the pane insisted on keeping at least one profile.

### AI Assistants

| Part | Notes |
| --- | --- |
| MCP server | "Allow AI assistants to control AnywayConnect", off by default (`general.mcpEnabled`; this checkbox writes only that value), with a **?** whose popover explains the rest: local socket only, the first-use prompt, that the list is a consent record which does not stop software already running as you, and that turning it off removes the socket and keeps the answers. Beneath it one grey line gives the state: "Off.", "On, local only.", "Couldn't start: …", or that the build is ad-hoc signed. |
| Show Config… | Opens a sheet on the Settings window. **Client:** chooses Kiro, Claude Desktop, Claude Code, Cursor, VS Code or Codex CLI; a grey line says where the snippet goes (a file path, or "Run in Terminal"); a read-only, selectable monospaced code area shows the snippet with this bundle's `Contents/MacOS/anyway-mcp`; **Copy** puts exactly that text on the clipboard as a plain string and reads "Copied" for 1.5 s; **Done** (Return or Escape) closes it. The last client is remembered in the app's defaults (`MCPConfigLastClient`), not `config.json`; the default is Kiro. Disabled, with a tooltip, when the helper is missing or the app is running translocated. |
| Apps | Every app that has asked, newest first: **App** (its name, with the identity beneath in small grey type: `<team> · <signing identifier>`, `no team · <identifier>`, or "unsigned, identified by path"; the tooltip adds the executable's full path), **Decision** (Allowed / Not allowed) and **Date**. "No apps have asked yet." when empty. |
| Remove, Remove All | Right-aligned under the list. **Remove** forgets the selected app; **Remove All** forgets every answer, with no confirmation (undoing it costs one prompt per app). Removing means "ask again next time". If the file cannot be written, the change holds for this run and a red hint beside the buttons says "Couldn't save the list: …". |

The pane uses General's layout and width: the same right-aligned label column (sized to
General's widest label), one 400 pt control column, and no paragraphs of text.
Everything shown comes from the store file, so it is treated as untrusted text: line
breaks, control and bidi characters are flattened and each value is clipped. In an
ad-hoc build the checkbox, Show Config…, Remove and Remove All are disabled and the
list says why. See [Approval](#approval-which-apps-may-use-it).

The snippets come from `MCPClientConfig.swift`, a pure function of the client and the
helper path (Foundation only, so the unit harness covers it). JSON is built with
`JSONSerialization` (pretty-printed, sorted keys), the TOML string escapes backslashes,
quotes and control characters, and the Claude Code command single-quotes a path that
holds anything a shell treats specially. The formats follow each client's docs:
[Kiro](https://kiro.dev/docs/mcp/configuration/),
[Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers),
[Claude Code](https://code.claude.com/docs/en/mcp),
[Cursor](https://docs.grok.com/build/agents-window/mcp),
[VS Code](https://code.visualstudio.com/docs/copilot/reference/mcp-configuration)
(the portable `mcpServers` format in `~/.copilot/mcp-config.json`; VS Code now calls
the `servers` format in `.vscode/mcp.json` deprecated for new servers) and
[Codex CLI](https://learn.chatgpt.com/docs/extend/mcp?surface=cli). The code area's
font steps down from 12 pt to 10 pt until the longest snippet fits inside the
Settings window; a longer path widens the sheet, and past 760 pt it scrolls sideways.

### Logs

The tunnel log, refreshed on a timer, with **Open in Console**.

## Profiles and endpoints

A profile is a named set of endpoints plus shared defaults; an endpoint is a
gateway you can connect to. Favourites are how endpoints get pinned to the top
level of the menu — with none marked, the menu lists them all rather than an
arbitrary slice.

An auth group rejected by the gateway is handled specially, because it has a
known remedy: the app offers the groups the gateway actually advertises and
saves your choice **onto that endpoint**, not the profile, since the list came
from that one host.

## Connecting

Two phases, because the credential and the tunnel need different privileges:

1. **Auth**, as your user. `openconnect --authenticate` runs browser SSO and any
   posture/CSD check, and prints a session cookie, the gateway node it
   authenticated against (`HOST`) and `RESOLVE=<hostname>:<ip>`.
2. **Tunnel**, as root. `openconnect --cookie-on-stdin` builds the `utun`.

The cookie is bound to the **exact gateway node** that issued it. Many gateways
sit behind a rotating DNS pool, so re-resolving the hostname in phase 2 can land
on a different node, which rejects the cookie:

```
Got inappropriate HTTP CONNECT response: HTTP/1.1 401 Unauthorized
Cookie was rejected by server; exiting.
```

So phase 2 pins the authenticated node. It tries, in order: the node's IP
addressed directly (trust comes from `--servercert=<fingerprint>`, so hostname
validation isn't needed), then the hostname with `--resolve=<hostname>:<ip>`
pointing at that same node, then a plain lookup as a last resort. Every attempt
is recorded in `~/.config/anyway-connect/state/openconnect.log`. If none confirm,
the tunnel is torn down and the previous default route restored.

A watchdog clears the busy state if a connect (240s) or a disconnect (60s) never
completes, so the menu cannot
be left permanently stuck. **Stop Connecting** kills the authentication child,
which is what unblocks the reader waiting on its pipes.

## Auto-reconnect

Off by default. When on, a dropped tunnel is redialled up to the configured
number of times with the configured delay. A disconnect you asked for is never
redialled — the two are distinguished explicitly rather than inferred.

## Diagnosing a wedged network — `scripts/anyway-diag.sh`

When the machine comes back from sleep with no usable network, the first question
is not *how do I fix it* but **is this AnywayConnect's fault at all**. Twice that
question has cost a reboot, and the second time a full read-only investigation
found the answer was no: Cisco Secure Client's socket filter extension was
failing every socket write with errno 49 while this app's routing and DNS were
provably clean. The script exists to answer that in half a minute instead of a
day.

```sh
sh scripts/anyway-diag.sh            # ~20s, full
sh scripts/anyway-diag.sh --quick    # ~10s, skips the unified-log queries
sh scripts/anyway-diag.sh --no-pmset # skips the slow power-log read
```

It is **read-only and needs no sudo**, so it is safe to run mid-incident without
reading it first — no `route`/`scutil`/`networksetup`/`ifconfig` writes, no
`launchctl` load/unload, no signals to the app, the daemon or `openconnect`, and
it never reads `config.json`. It reports, in order: whether a long sleep
preceded a recent wake (the carry-home signature); the app's, daemon's and
`openconnect`'s state, including whether the tunnel is parented to the daemon or
to a `sudo` chain; every default route with its gateway, interface and
`-ifscope` flag, judged by the script's own on-link check, plus the count
and list of routes whose gateway is on-link for no live interface; resolver #1
and whether any `State:/Network/Service/utun*/{IPv4,DNS}` override is present;
four separately-reported probes so the failing layer is visible; per-extension
error counts for the five third-party network/endpoint extensions on this
machine; and mDNSResponder's sent-versus-answered ratio.

Then one plain verdict: *this app's fault* (and what to do), *not this app*
(naming the extension, with a recovery cheaper than a reboot and what to capture
first), *nothing wrong here*, or *cannot tell* — which it will say rather than
guess. Exit status mirrors it: `0` clean, `1` this app, `2` not this app, `3`
cannot tell.

Everything it collected is written to
`~/Library/Logs/anyway-connect/diag-<timestamp>/`, which survives a reboot (the
ten newest are kept), and the path is printed. Of the app's state files it
records the `/var/run/anyway-connect.pid` pid file. The report and the captures are redacted for sharing — MAC
addresses, configd service UUIDs, the SSID, and the names of the
`/etc/resolver/` files and search domains are stripped, while addresses,
subnets, gateways and route destinations are kept because they are the evidence.
The bundle also holds `openconnect.log`, copied **before any probe runs**
because it is truncated on every connect, and `/var/log/anyway-connect-helper.log`,
the only log here that survives a reboot. Those two are the app's own logs and
name your endpoints, so glance over them before attaching the bundle anywhere
public.

Two findings it reports and explicitly attributes elsewhere, because anyone
hunting a VPN problem will otherwise suspect this app: the root-owned
`/etc/resolver/` files that pin corporate domains to VPN-only resolvers, and the
IP literals sitting in the Wi-Fi service's `SearchDomains`. Neither is written
by this app, which makes no `networksetup -setdnsservers` or `-setsearchdomains`
call at all.

## LAN bypass

"My local network" keeps your own subnet reachable while connected, and
additional routes can be listed under "Also bypass". Exception routes are
validated in Settings rather than at connect time: the root helper refuses the
whole tunnel over one bad entry, and that failure would only be visible in the
log.

One caveat found the hard way: the bundled `vpnc-script` sets `OverridePrimary`
unconditionally — its own `#if`/`#fi` guard is commented out — and removing that
silently converts a full tunnel into a split tunnel. Worth knowing before
treating it as a knob.

On-link routes — the local subnet, and any exception inside it — are added
unscoped only, as `route add -net X -interface <if>`. Versions up to 1.0.2 also
added an `-ifscope <if>` copy, and nothing removed it: disconnect leaves on-link
routes alone. The copy outlived leaving the network and stayed bound to the
address the interface had when it was added. Private Wi-Fi Address rotation
hands out a new address on almost every return, so traffic through the stale
copy failed with errno 49 — the router included — until it was deleted by hand.
The drain that runs before each on-link add still removes a copy an older
version left, the next time that subnet is connected on; to remove one by hand,
use your own subnet and interface in
`sudo route -n delete -net 10.0.1.0/24 -ifscope en0`. After upgrading from
1.0.2 or earlier, **Settings ▸ General ▸ Privileged helper ▸ Update** replaces
the root-owned `route-wrapper.sh` that still adds the copy. Exception routes
reached through a router are still added in both the plain and the `-ifscope`
form, and disconnect withdraws both.

## Privileged backends

Building a tunnel needs root: creating the `utun` and editing the routing table.
Two mechanisms exist; Settings shows which is in use.

### 1. Privileged daemon over XPC (preferred)

An `SMAppService`-registered launchd daemon,
`me.kairyu.anywayconnect.privhelper`, shipped inside the app bundle and run as
root on demand.

The reason to prefer it is *authentication*, not convenience. A `sudoers`
NOPASSWD rule can be invoked by anything running as your user, so its safety
rests entirely on argument checking. The XPC listener instead refuses any peer
that isn't this app, signed by this team:

```
anchor apple generic
  and identifier "<the app's bundle id>"
  and certificate leaf[subject.OU] = "<the team id>"
```

The app applies the mirror-image requirement to the daemon, so a hijacked Mach
name cannot impersonate it. Both are enforced with
`NSXPCConnection.setCodeSigningRequirement`.

Neither the team ID nor the bundle identifier is hardcoded. Each side reads its
own signature at runtime (`SecCodeCopySigningInformation`) and requires the peer
to match: the app expects the daemon's identifier to be its own plus
`.privhelper`, and the daemon expects the reverse. `anchor apple generic` pins
the chain to Apple's roots, so a self-signed binary claiming the identifier is
rejected. If the identity cannot be read — an ad-hoc build has no team — both
sides **fail closed**: the daemon refuses the connection and the app falls back
to sudo rather than talking to an unauthenticated peer with root powers.

The daemon takes **no path arguments it will trust**. It owns the route-wrapper
and `vpnc-script` paths and verifies both are root-owned before use, because
`openconnect` runs `--script` as root.

The one path it is handed, the tunnel log, is not taken on trust either. A
same-user attacker could otherwise replace that file with a symlink and redirect
a root write anywhere on the filesystem. So the daemon:

- derives the caller's home from their uid with `getpwuid` rather than believing
  the path it was given;
- resolves symlinks in that home prefix **only** — components below it must not
  be followed;
- opens with `O_NOFOLLOW_ANY`, trying `O_CREAT|O_EXCL` first;
- checks after opening that the result is a regular file with exactly one link,
  owned by the caller, and `fchown`s by file descriptor rather than by path;
- passes `O_NONBLOCK` for the open and clears it afterwards, because a FIFO left
  at that path would otherwise hang the daemon as root, indefinitely.

Both sides report a protocol version and the app refuses a daemon older than it
expects, falling back to sudo rather than calling it with arguments that mean
something else. The XPC protocol is **3** and the shell helper's argument
protocol **4**. 1.0.3 returned to the original arguments — restoring a default
route takes a gateway and an interface, and there is no reconcile — and both
numbers moved above 1.0.2's 2 and 3, because the check accepts any version at or
above the expected one and reusing the old numbers would accept a 1.0.2 install
whose arguments mean something else.

The consequence is visible: until the backends are reinstalled from
**Settings ▸ General ▸ Privileged helper**, an installed older daemon shows
"Update required" and an older shell helper is not used at all, so privileged
work falls through to the password prompt. Reinstalling is the whole fix.

Registration is judged by the state macOS ends in, not by what `register()`
returned: the call can throw and still have created the registration, which
produced a "Couldn't install" alert over a daemon that was installed and merely
waiting for approval. Re-registration is also never attempted for a daemon that
is already current — `unregister()` succeeds, `register()` is then refused
because the background item's disposition is `disabled`, and a working daemon
becomes no daemon at all.

### 2. sudoers helper (fallback)

The original path, kept so the app is never simply unable to connect. A single
narrowly-scoped root helper is installed with a `sudoers.d` rule granting
passwordless sudo to *only that helper*.

The rule means anything running as your user — including malware — can invoke it
as root without a password. The grant is therefore only as narrow as the helper's
argument handling, and two rules follow:

1. **Every path it executes is hardcoded, never an argument.** An earlier version
   accepted the `--script`, `vpnc-script` and pid-file paths as arguments, which
   was a plain root-code-execution hole:
   `sudo anyway-root-helper.sh tunnel anyconnect - - /tmp/evil.sh …` would have
   run `/tmp/evil.sh` as root.
2. **Everything it executes must be root-owned and not group/other-writable**,
   checked at runtime. This is why `vpnc-script` is *copied* to `libexec` rather
   than used from Homebrew: `/opt/homebrew` is owned by the desktop user, so
   running its copy as root would hand the same hole back. The cost is that
   `brew upgrade openconnect` will not update the copy.

Remaining arguments — protocol, host, fingerprint, resolve, exception routes,
pids, gateway — are validated against strict patterns, and the host is passed
after `--` so it can never be read as an option.

To install the sudoers path from a terminal instead of from Settings:

```
sudo ./scripts/install-privileged.sh
```

Once the daemon works, the sudo grant can be removed. Leave
`/usr/local/libexec/anyway-connect/` in place, because the daemon uses it too:

```
sudo rm /etc/sudoers.d/anyway-connect
sudo rm /usr/local/sbin/anyway-root-helper.sh
```

## The session cookie

The cookie is a reusable credential for the life of the session, so it stays off
the filesystem wherever possible.

On the daemon path it goes over XPC straight into `openconnect`'s stdin and never
touches disk. The sudo paths cannot do that — the shell helper is a separate
process — so there it is staged in a file created `0600` with
`O_CREAT|O_EXCL|O_NOFOLLOW`, and the shell unlinks it immediately after reading
and before `exec`ing `openconnect`:

```sh
C=path; trap 'rm -f "$C"' EXIT; exec < "$C"; rm -f "$C"; exec sudo …
```

Strays left behind by an earlier crash are swept at startup. This was a real
leak, not a theoretical one: six live cookies were found on disk when it was
found.

## Only one copy runs at a time

Two instances would mean two menu bar icons, two auto-reconnect timers racing to
redial the same tunnel, and two writers clobbering `config.json`. The app takes an
advisory `flock` on `~/.config/anyway-connect/state/instance.lock`.

A lock is used rather than a PID file — the kernel releases it even on `kill -9`,
so it cannot go stale — or a bundle-identifier check, which would not catch the
binary being run directly, outside the `.app`.

A redundant launch does not fail silently, and what happens depends on how it was
started, because the two cases are genuinely different:

- **Double-clicking the app** never starts a second process. macOS sends a reopen
  Apple Event to the copy already running, which offers **Open Settings**,
  **Quit**, or Cancel. Quit is there because the app *is* its menu bar icon: with
  the icon hidden there is otherwise no way to quit it short of Activity Monitor.
  Note that `applicationShouldHandleReopen` is **not** called for an accessory
  app — only the raw `kAEReopenApplication` event arrives, so that is what the app
  handles.
- **Running the binary directly** does start a second process, which finds the
  lock held and offers **Open Settings**, **Restart**, or Cancel. "Restart"
  counts as successful only when it manages to take the lock, since the kernel
  drops it when the holder dies — so a stale pid cannot produce a false success.

The decision is made in `applicationDidFinishLaunching`, not in `main.swift`: an
`NSAlert` cannot present before AppKit has finished launching, and running it
earlier reproduced the very "launching does nothing" symptom the dialog exists to
cure.

To run a second copy deliberately, for a harness alongside the installed app:

```
ANYWAY_SINGLE_INSTANCE=0 ./AnywayConnect.app/Contents/MacOS/AnywayConnect
```

## Icons

Both the app icon and the menu bar icon are **drawn in code**. The app icon lives
in `AnywayConnect/AppIcon.swift`, which `build-app.sh` also compiles into a
throwaway generator to bake `Contents/Resources/AnywayConnect.icns` — one drawing,
so the icon Finder shows and the one the app uses for its About panel and alerts
cannot drift apart.

Details worth keeping:

- Each iconset size is rendered natively rather than downscaled from one large
  raster, into a bitmap of exactly N pixels declared as N points.
  `NSImage.lockFocus` adopts the deepest screen's scale, so on a Retina display it
  would quietly produce double-size reps and every entry would be wrong.
- The plate covers 80.47% of the canvas with a corner radius of 22.37% of its own
  side — Apple's proportions. The remainder is the transparent margin the Dock
  expects.
- Drawing is clipped to the plate. The badge is also inset to clear the corner
  *arc* rather than just the straight edges, but the clip means a later tweak to
  either cannot leak white into the margin, which is what the first draft did.
- The badge is dropped below 64px. At 32 it renders as roughly nine pixels holding
  a five-pixel padlock, which reads as dirt; the globe grows slightly instead.
- `NSApp.applicationIconImage` is set at launch as well. That covers the About
  panel, the app's alerts and the Dock fallback — but **not** Finder or the Dock's
  own slot, which read the bundle. Only the `.icns` fixes those.

## Config

`~/.config/anyway-connect/config.json`. A fresh install ships zero profiles and
writes no file until you change something. `config/config.sample.json` documents the
current schema (version 2) if you would rather hand-write a profile; it is a
reference only and the app never installs it.

State lives alongside it in `~/.config/anyway-connect/state/`: the tunnel log, the
instance lock, and any transient cookie file.

## AI assistants (MCP)

`Contents/MacOS/anyway-mcp` is a [Model Context Protocol](https://modelcontextprotocol.io)
server that an AI client launches over stdio. It is a thin bridge: it reads no config,
runs no VPN logic and never launches the app. Each tool call becomes one request over a
Unix socket to the running app, which runs it through the same functions the menu
calls, so busy guards, watchdogs and notifications are the menu's. Off by default
(**Settings ▸ AI Assistants**, `general.mcpEnabled`); off means the app
creates no socket. Every tool call also needs the user's approval of the app that
started the helper; see [Approval](#approval-which-apps-may-use-it).

### Tools

| Tool | Arguments | readOnly | destructive | idempotent | openWorld | Result |
| --- | --- | --- | --- | --- | --- | --- |
| `get_status` | none | yes | no | yes | no | `state` (disconnected, connecting, connected, disconnecting), `endpoint` {key, label, host} or null, `profile`, `public_ip` {status, ip, country}, `privileged_helper` {method, ready, detail}, `app_version`, `app_build` |
| `list_endpoints` | none | yes | no | yes | no | `profile` (the active one's name), the active profile's `endpoints` (key, label, favorite, current) and all `profiles` as {id, name, active, endpoint_count}, exactly one active. Hosts are left out. |
| `switch_profile` | `profile`: id or exact name, 1–200 characters | no | no | yes | no | `changed`, `profile` {id, name, endpoint_count} (the now-active one), `message` |
| `connect` | `endpoint`: key or exact label, 1–200 characters | no | yes | no | yes | `started`, `action` (connect or switch), `endpoint`, `message`; or `already_connected` |
| `disconnect` | none | no | yes | yes | no | `stopping`, `message` |
| `refresh_public_ip` | none | yes | no | yes | yes | `public_ip`, as the menu's Refresh status looks it up |
| `get_logs` | `lines`: 1–500, default 50 | yes | no | yes | no | `lines` (oldest first), `returned`, `redactions`, `truncated` |

`privileged_helper` names only the method connects use now, the one the General
pane's "Currently:" line names: `method` is `daemon`, `root_helper` or `none`, and
`ready` is false only for `none`, where connects fall back to a `sudo` prompt. The
unused alternative is not listed, so it cannot be mistaken for a fault. `detail` is
present only when not ready and says what to do:

```
{"method": "daemon", "ready": true}
{"method": "none", "ready": false,
 "detail": "The privileged daemon is waiting for approval, so connects fall back to a sudo prompt. Allow AnywayConnect in System Settings > General > Login Items & Extensions."}
```

Every tool has an `inputSchema` and `outputSchema` with `additionalProperties: false`.
A failed call is a result with `isError: true`, a text `"<code>: <message>"` and no
`structuredContent`. Codes: `busy`, `no_profile`, `not_found`, `ambiguous`, `disabled`,
`rate_limited`, `timeout`, `invalid`. The three approval codes, `approval_pending`,
`approval_declined` and `host_unknown`, are passed through as the app's sentence alone,
without the `code:` prefix.

`connect` returns at once with "Complete sign-in in your browser, then poll get_status
until state is connected", because SSO happens in the browser. It refuses while the app
is busy. The selector is matched exactly and case-sensitively against the active
profile, keys first, then labels; two endpoints with the same label give `ambiguous`,
and an endpoint in another profile gives `not_found` naming that profile (switch to it
with `switch_profile` first). Connecting to the endpoint already in use returns
`already_connected` instead of reconnecting, unlike clicking it in the menu, so an
assistant that retries cannot drop a working tunnel. `connect` while connected switches
through the menu's own switch path and drops the current tunnel first; both it and
`disconnect` carry `destructiveHint: true`, which is what makes clients ask before
running them. An app-side confirmation was considered and left out: an alert from a menu
bar app either sits unfocused behind the user's window or steals focus, and an
actionable notification would need a move to `UNUserNotificationCenter`. Each accepted
action is logged (`AnywayConnect MCP: action …`) and raises the menu's usual
notification.

`switch_profile` runs the menu's own Profile switch (`AppDelegate.activateProfile`, which
the menu item calls too): it saves the new active profile, refreshes the menu and posts
"Active profile: <name>". The selector is matched like `connect`'s: an id first, then an
exact, case-sensitive name; two profiles with that name give `ambiguous` listing their
ids, and no match gives `not_found` listing the profiles. Switching to the profile that
is already active returns `changed: false` and does nothing. It is allowed while the app
is busy connecting or disconnecting, because the menu's Profile items are too: a switch
never touches the tunnel, it only changes which endpoints the menu and the next `connect`
use. A tunnel that is up stays up on its endpoint, and `get_status` keeps reporting that
endpoint with its own label and host even though it now belongs to an inactive profile
(keys are unique only within a profile, so the endpoint is matched by key and host).
There are no tools to create, edit or delete profiles or endpoints; that stays in
Settings.

### Protocol

Hand-written, dual-era, per the 2026-07-28 specification
([versioning](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning),
[server/discover](https://modelcontextprotocol.io/specification/2026-07-28/server/discover),
[tools](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)), with
the legacy handshake of
[2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle)
that clients still send. One rule decides the era of each request: it is **modern** if
and only if `params._meta` is an object holding `io.modelcontextprotocol/protocolVersion`.

- Modern (`2026-07-28`): `server/discover`, `tools/list`, `tools/call`, served
  statelessly with `resultType: "complete"`. Any other version gives `-32022` with
  `data.supported` = `["2026-07-28", "2025-11-25", "2025-06-18"]` (the legacy ones are
  reached through `initialize`); a missing `clientCapabilities` gives `-32602`; `ping`
  and `initialize` give `-32601`. A modern request after `initialize` is still modern.
- Legacy (`2025-11-25`, `2025-06-18`): `initialize` (answered with the requested legacy
  version, or `2025-11-25`), `notifications/initialized`, `ping`, then `tools/list` and
  `tools/call`, which need a prior `initialize`. Other `_meta` keys such as
  `progressToken`, and a `_meta` that is not an object, are ignored, so a legacy client
  is never mistaken for a malformed modern one.

Notifications and responses from the client never get a reply. Batches, a non-object
message, a bad `id` (null, a float, a bool, beyond 64 bits) and lines over 64 KiB give
`-32600`; invalid JSON gives `-32700`. Unknown tools and malformed `arguments` give
`-32602`; arguments that fail validation give an `isError` result naming the field. The
official Swift SDK was not used: this project builds with bare `swiftc` and no SwiftPM,
and its dependencies would each need pinning like Sparkle.

### The socket and who may use it

`~/Library/Application Support/<app id>/mcp/mcp.sock`, `AF_UNIX` only; nothing listens
on TCP or UDP. The home folder comes from the password database, never from `$HOME`,
which the client could set. The app creates the folder `0700` (repairing group or other
bits, refusing a symlink or another owner) and the socket `0600`; a live socket from
another copy of the app is left alone, a stale one is replaced, and on quit the app
removes only its own.

Both ends check each other on every connection:

1. `getpeereid`: the peer runs as the same user.
2. `LOCAL_PEERTOKEN`: the peer's audit token, which names the process race-free.
3. `SecCodeCopyGuestWithAttributes` then `SecCodeCheckValidity` against
   `anchor apple generic and identifier "<app id>.mcp" and certificate leaf[subject.OU] = "<team>"`
   (the app checking the helper), or the same with `"<app id>"` (the helper checking
   the app). Identifier and team are read from each side's own signature, never
   hardcoded.

Any step that cannot run refuses the connection. An ad-hoc build has no team, so its app
never opens the socket and its helper answers every call with "isn't signed with a
Developer ID". A helper process whose executable was replaced on disk, as an update
does, is refused (`errSecCSStaticCodeChanged`) and told to restart. Verified on macOS 27
only; on a release without `LOCAL_PEERTOKEN` the helper says peer verification is
unavailable.

Requests are one JSON line, `{"v":1,"op":…,"args":{…}}`, with exactly those keys, at most
16 KiB, read against a 2-second deadline. The app validates the arguments with the same
`MCPArgs` code the helper uses. At most four connections are in flight, and at most 20
approved requests are served per 10 seconds. The helper waits up to 40 seconds for a
reply: 2 to read the request, 25 for an approval prompt and 10 for the action.

### Approval: which apps may use it

The checks above prove the peer is our helper, but any process running as you can start
that helper. So the app also asks who started it. The helper's live **parent** process
is the AI assistant host (Kiro, Claude Desktop, a script), and every tool call, the
read-only ones included, is refused until the user has allowed that host. `initialize`,
`tools/list` and `ping` never reach the app, so a client can always list the tools. The
model is the one kairyu/annotate ships (its ADR 0017, `PeerAuthority`,
`HostApprovalStore`, `HostApprovalPrompt`), adapted as noted below.

**Who the host is** (`MCPHostIdentity.swift`, on every connection, 3 to 22 ms). From the
helper's audit token: `sysctl(KERN_PROC_PID)` gives its start time and parent pid; the
token must still resolve afterwards (so the read described this helper, not a successor
with a recycled pid); a parent pid of 1 or less means the host has exited. The parent
must not have started after the helper, and its start time must be unchanged after its
signature has been read, which is the defence against a recycled parent pid, since the
parent has no public generation number. `SecCodeCopyGuestWithAttributes` by pid then
gives its identifier, team and designated requirement. If it satisfies
`anchor apple generic` it is **signed**: its key is `v1:team:<TEAM>:<identifier>`
(or `v1:id:<identifier>` without a team, as for Apple's own binaries), and the record
keeps its own designated requirement, which must still be satisfied by the live parent.
Otherwise it is **unsigned**, keyed `v1:path:<path>` by the kernel's path to its
executable. Flags are always `[]`, never revocation checks that could reach the network.

What real hosts look like (read-only, 2026-12-14): Kiro 1.7.25 starts stdio servers
directly from its `Kiro Helper (Plugin)` processes, so the parent is
`dev.kiro.desktop.com.github.Electron.helper.Plugin`, team `94KV3E626L`, shown as
"Kiro"; its requirement carries no version or cdhash, so updates keep the answer.
Claude Desktop 1.11847.5 was not running; its candidates (`Claude`, its helper apps and
`Contents/Helpers/disclaimer`) are all signed by team `Q6L2SF6YDW`.

**Unsigned hosts** are those not signed by an Apple-issued identity: ad-hoc,
linker-signed (every `swiftc`, Go or Rust binary, every Homebrew bottle), self-signed or
enterprise certificates, or none. They can be approved, and are identified by path,
which the prompt and the list say ("unsigned, identified by path"). The path is the
real, versioned one (symlinks resolved), so after an upgrade that changes it (for
example `brew upgrade node`) AnywayConnect asks again; remove the old entry from the
list. Whatever executable sits at that path later gets the same answer: a reinstall,
or another program overwriting it. The cdhash is deliberately not part of the key,
since it would ask again after every rebuild and replacing the file is no harder than
editing the store.

**The store** is `approved-hosts.json`, mode `0600`, beside the socket in the `0700`
folder (tests pass a scratch path). Not the keychain: annotate measured that a
foreign-signed binary could overwrite a keychain item silently, and a foreign read
blocked on a prompt. Version 1 holds `hosts`, each with exactly `key`, `kind`, `decision`
(allowed or declined), `decidedAt`, `name`, `path`, and for signed hosts `identifier`,
`team` and `requirement`. It is read once at launch with `O_NOFOLLOW|O_NONBLOCK` and
checked on the descriptor, and **any** of these reads as empty, which means "ask
again": absent, a symlink, not a regular file (a FIFO cannot hang the read), another
owner, any group or other permission bit, over 1 MiB, not JSON, other top-level keys, a
version other than the integer 1, over 1000 records, a record with missing, extra or
mistyped fields, a bad path, identifier, team or requirement, a key that does not match
its own fields, or a duplicate key. Nothing unreadable ever becomes an allow. The stored
requirement is only compared with the one read from the live parent, never compiled.
Writes go to a `0600` temporary file in the checked folder, `fsync`, then `rename`, all
through the folder's descriptor; a failed write leaves the old file and keeps the answer
in memory for the run. After launch the in-memory list is the truth and every write
writes all of it, so a failed write cannot bring back a removed entry. Turning the
setting off keeps the file.

**The prompt.** The first call from an unknown host (or one whose stored requirement no
longer matches) opens a panel: "“Kiro” wants to control AnywayConnect", what the tools
can do, the identity line ("Signed by team … as …", "Signed as … (no team ID)", or
"Unsigned, identified by path. Whatever program is at this path later gets the same
answer."), the path, a warning for shells and interpreters ("Allowing it allows
everything it runs, now and later"), and where to change the answer. **Allow** and
**Don't Allow** are both remembered. Return, the initial focus and Escape all mean Don't
Allow, there is no close button, and Allow stays disabled for one second after the panel
appears, because the asking process chooses that moment. The app brings itself forward
for it. The call waits on a worker thread, never on main, for up to 25 seconds; calls
from the same host share one prompt. At most 3 prompts are open and 2 calls wait at
once; beyond that a call gets `approval_pending` at once, though a new host is still
asked.

| Code | When | Text (shortened) |
| --- | --- | --- |
| `approval_pending` | no answer within 25 s, or no free waiting slot | Waiting for approval in AnywayConnect. It is asking whether “Kiro” may control it; answer the prompt there, then call this tool again. |
| `approval_pending` | 3 prompts already open | AnywayConnect is already asking about other apps… |
| `approval_declined` | stored Don't Allow | AnywayConnect is set to not allow “Kiro” (answered Don't Allow on 2026-12-14). To change this, open AnywayConnect's Settings ▸ AI Assistants, remove “Kiro” from the list, and call this tool again… |
| `host_unknown` | the parent has gone | …because that process is no longer running. Restart the MCP server in your AI client. |
| `host_unknown` | the parent's code changed on disk (`-67034`) | …its code changed on disk while it was running (for example, after an update). Restart that app… |
| `host_unknown` | any other signature failure | …couldn't verify the code signature … (status N), so it refused the request. |

Turning the setting off while a prompt is open closes it unanswered and the waiting
call gets the usual "turn it on" error. The audit line of each action names the host's
key.

**Residual risk.** This is a record of your consent and makes first use by a new app
visible. It does not defend against malware running as you. Approval stops a same-user
process from getting silent control by running the helper directly, unless it starts the
helper through an approved host or execs into an approved host's binary; both are easy
for code that already runs as you.

- Kiro 1.7.25 ships with Electron's RunAsNode fuse on (fuse wire `101100011`: RunAsNode,
  `NODE_OPTIONS` and `--inspect` on), so any local process can run
  `ELECTRON_RUN_AS_NODE=1 ".../Kiro Helper (Plugin)" -e "…spawn('<anyway-mcp>')…"`. The
  parent is then genuinely Kiro's helper, every check passes, and no prompt appears.
  Claude 1.11847.5 has those fuses off (`010011011`), but `disclaimer`, if it is the
  parent, is a plain spawn-and-wait launcher anyone can run.
- Exec into an approved binary works for every signed host: start the helper, then
  `execve` into the approved executable. Its pid and start time survive the exec, and no
  public kernel interface exposes an exec generation.
- Any same-user process can edit `approved-hosts.json`. A forged allow for a signed key
  only helps code that really carries that identity, because the requirement is
  compared with the live one. For an unsigned path key, planting the entry and the file
  together gives silent access after the next launch.
- The name in the prompt is a hint and can be faked; the identity line is what to trust.
- Prompt injection that steers an approved agent, and a compromised host, are not
  addressed.

The setting is still off by default, connects still need browser sign-in, and code
running as you can already edit `config.json` and reach the network itself.

Different from annotate: the call waits for the answer instead of being refused first;
unsigned hosts are keyed by path rather than pinned by cdhash; the parent is resolved on
every connection with no cache; the store is read through `O_NOFOLLOW|O_NONBLOCK` and
`fstat` rather than `lstat` then a read; there is no close button and Allow is delayed
by a second; Remove for the selected app as well as Remove All.

### Logs

`get_logs` reads at most the last 512 KiB of `~/.config/anyway-connect/state/openconnect.log`
and redacts each line in the app, so a secret never crosses the socket. The app writes
only the cookie's length (`COOKIE=<N bytes>`) and phase-1 output never reaches the file,
but every line is treated as if it might hold a secret anyway. In order: `Cookie:` and
`Set-Cookie:` headers, `Authorization:` headers and bearer tokens, `COOKIE=…` to the end
of the line (except the app's own `COOKIE=<N bytes>`), named session values (`webvpn…`,
`strapkey`, `DSID`, `SAMLResponse`, `password`, and others), URL query strings, runs of
40 or more base64url or hex characters (long fingerprints included), and control
characters other than tab. Each line is cut to 1000 bytes and the whole reply to 512 KiB.
Internal host names and addresses are kept; the Logs pane shows them too.

## In-app updates

Release builds update themselves with [Sparkle](https://sparkle-project.org) 2,
pinned to one version and SHA-256 in `scripts/sparkle.sh`. Sparkle checks once a day
(its default interval) without asking permission first, and when a newer release
exists it shows its own window: **Install Update**, **Remind Me Later** or **Skip This
Version**. Nothing is downloaded or installed until you choose Install Update.
Automatic installation is not offered at all (`SUAllowsAutomaticUpdates` is false).
"Check for Updates…" in the menu, or **Check Now** in **Settings ▸ General ▸ Updates**,
checks at once; the checkbox on that row turns the daily check off, after which the app
makes no update requests.

Installing quits the app, replaces the bundle and relaunches it. The tunnel is not
stopped: quitting never disconnects (see [Why uninstalling is
guarded](#why-uninstalling-is-guarded)), and the relaunched app finds the running
openconnect the same way it does after any restart. If a connect or disconnect is
still running when you click **Install and Relaunch**, the relaunch waits until it
finishes.

### The feed

Every copy reads `https://github.com/kairyu/anyway-connect/releases/latest/download/appcast.xml`.
`latest` is whichever release GitHub marks Latest, so the feed moves to a new version
exactly when that version is promoted, and only the approval step promotes anything:

1. The release job publishes a final version as a GitHub **prerelease**. Latest, and
   so the feed, still point at the previous release.
2. Approving the `homebrew-tap` deployment runs `publish-tap`, which signs the
   appcast, attaches it to the release, makes the release Latest, confirms that the
   live feed URL serves the file it just published, and only then pushes the cask to
   the tap.

A rejected or expired approval therefore leaves a prerelease that reached nobody,
through either channel. Each appcast has exactly one item, its own release. Release
candidates never get one (`scripts/make-appcast.sh` refuses hyphenated versions),
and the app also ignores any rc item that reaches a feed anyway.

Releases before the first one with Sparkle (1.0.4 and earlier) cannot update
themselves. Their users reach it through `brew upgrade` or a manual download, as
before.

### Which builds update

The app decides at launch from its own Info.plist (`UpdaterPolicy` in
`AnywayConnect/Updater.swift`). A build that does not update creates no updater at
all, so it makes no request and schedules nothing.

| `CFBundleVersion` | Public key | Updates |
| --- | --- | --- |
| `1.0.5` (a final release) | real | yes |
| `1.0.1-dev`, `1.0.4-3-gabc1234-dirty` (local development) | any | no |
| `0.0.0-pr12.34` (pull-request build) | any | no |
| `1.0.5-rc.40` (release candidate) | any | no |
| `0.0.0` (a source build with no tags) | any | no |
| `1.0.5` | placeholder or missing | no |

A local build exactly at a release tag is release-shaped and updates normally: it is
the same source as that release.

### Trust model

An update is installed only if both of these hold:

- the appcast carries a valid EdDSA signature by the public key built into the
  running app (`SURequireSignedFeed`), and
- the downloaded archive's EdDSA signature verifies before it is extracted
  (`SUVerifyUpdateBeforeExtraction`).

After extraction Sparkle also rejects an app whose code signature is present but
invalid. So GitHub serving a tampered file cannot make the app install anything.
With the private key stored as a `homebrew-tap` environment secret, neither a
tampered download nor a stolen GitHub token can produce a signed update without the
environment's approval. A repository secret is readable by any workflow a token
holder can push.

Two keys can authorize an update:

- **The EdDSA key** is the everyday root of trust. Its public half is
  `config/sparkle-public-ed-key.txt`, which `build-app.sh` writes into
  `SUPublicEDKey`; nothing else defines a key. The private half is the secret
  `SPARKLE_ED_PRIVATE_KEY`.
- **The Developer ID signing identity** is the second. When an archive's EdDSA check
  fails, Sparkle's key-rotation fallback accepts an archive that is itself Developer
  ID signed by the running app's team. A zip cannot carry a code signature, so the
  zips this project ships can only get in through EdDSA. A Developer-ID-signed DMG
  could get in through the fallback. That certificate is already guarded as the
  notarization identity (`APPLE_CERT_P12`).

Keep an offline backup of the EdDSA private key. If it is lost, a Developer-ID-signed
DMG through that fallback is the only way to rotate it; otherwise in-app updates stop
and users update with `brew upgrade` or a manual download.

The private key reaches Sparkle's `sign_update` only on stdin (`--ed-key-file -`),
never in argv, a file or a log, and only in the one approval-gated step that names
it. `scripts/make-appcast.sh` derives the public key from it and refuses to publish
when that differs from the `SUPublicEDKey` inside the released zip, since a mismatched
pair would sign feeds no installed copy accepts.

### Setting up the signing key

Releases are refused until this has been done once. The committed key file holds a
placeholder, and the release workflow's gate refuses a final version with a message
naming what is missing. Release candidates and pull-request builds are unaffected:
they simply have updates disabled.

1. Generate the key pair. Keychain-free:

   ```
   swift scripts/sparkle-key.swift generate sparkle-private.txt sparkle-public.txt
   ```

   or with Sparkle's `generate_keys` (in the Sparkle download's `bin/`), which stores
   the key in the login keychain, followed by `generate_keys -x sparkle-private.txt`
   to export it. Either way the private file holds the base64 of the 32-byte seed.
2. Put the contents of `sparkle-public.txt` (or the public key `generate_keys`
   printed) on the only non-comment line of `config/sparkle-public-ed-key.txt`, and
   merge that through a pull request like any other change on `main`.
3. Store the private key as the secret `SPARKLE_ED_PRIVATE_KEY`, preferably in the
   approval environment, so GitHub releases it to a job only after the approval:

   ```
   gh secret set SPARKLE_ED_PRIVATE_KEY --env homebrew-tap < sparkle-private.txt
   ```

   A repository secret (`gh secret set SPARKLE_ED_PRIVATE_KEY < sparkle-private.txt`)
   also works with no change to the workflow, with the weaker guarantee described
   under [Trust model](#trust-model).
4. Tell the gate it is set:

   ```
   gh variable set SPARKLE_SIGNING_CONFIGURED --body true
   ```

5. Keep an offline backup of `sparkle-private.txt`, then delete it.
6. Optionally, restrict the `homebrew-tap` environment's deployment branches to
   `main` (Settings ▸ Environments ▸ homebrew-tap ▸ Deployment branches), so only
   runs from `main` can request the secret at all.

**Why a variable as well as the secret.** The gate runs before the approval and
cannot see the secret: `GITHUB_TOKEN` cannot read secrets, and naming the secret in a
gate step would send its value to that runner. So the gate relies on the repository
variable `SPARKLE_SIGNING_CONFIGURED`, which is a person's assertion rather than
proof. If the variable is true but the secret is missing, the release is built and
tagged as a prerelease, then fails after approval at "Sign and publish the appcast".
Nothing reaches users. Set the secret and re-run `publish-tap` within 30 days, which
is how long GitHub allows a re-run; after that a new `VERSION` is needed.

### After an update: root-owned files

An update replaces the app bundle, but not the copies of `route-wrapper.sh` and
`vpnc-script` in `/usr/local/libexec/anyway-connect`, which are root-owned, nor a
daemon launchd already has registered. So on the first launch of each new version
(the defaults key `SupportFilesCheckedBuild` records which build was checked), the
app compares them with what the new bundle carries. If installed files differ, or the
running daemon reports an older protocol version than this build needs, it asks
once:

> **Update AnywayConnect's privileged files?** This version of AnywayConnect changed
> the route and DNS scripts in /usr/local/libexec/anyway-connect, but this Mac is
> still using the copies installed by an earlier version. An app update can't replace
> root-owned files by itself. Updating asks for an administrator password once. Your
> VPN connection is not interrupted.

**Update…** runs the same installer Settings ▸ General uses; **Not Now** leaves
Settings' Update button as the way back. Files that were never installed are not
asked about. Re-registering an outdated daemon waits until the tunnel is down: the
app defers the prompt while connected and asks again on the first poll that finds it
disconnected and idle. Only release builds ask. The check runs after any in-place
replacement, not only a Sparkle update, because a copied-over app leaves the files
just as stale; after `brew upgrade` the cask's uninstall stanza has already removed
them, so nothing is stale and nothing is asked.

Two known limits:

- **The running daemon keeps the old binary.** The daemon never exits on its own, so
  after an update it keeps running the previous version's code until it is
  re-registered or the Mac restarts. The prompt re-registers it only when the
  protocol version says it is outdated, so a daemon change that does not bump
  `PrivilegedProtocol`'s version takes effect only after **Install** again in Settings
  ▸ General or a restart. Contributors: bump the protocol version for any daemon change
  that must reach users at update time.
- A sudo-helper version bump without a support-file change is not prompted for;
  connects fall back to a password prompt until Install is run again in Settings ▸
  General.

## Build pipeline

`./build-app.sh` produces `AnywayConnect.app`. Beyond compiling:

- **One identity.** Everything derives from a single `APP_ID` line — the bundle
  identifier, the daemon's launchd label, its plist filename, its `MachServices`
  key, `BundleProgram`, and both `codesign --identifier` values. Set
  `ANYWAY_BUNDLE_ID` to fork it.
- **Staged output.** The build assembles `AnywayConnect.app.staging` and swaps it
  over the real bundle only after signing and verification pass. It used to delete
  its output first, which — when a full disk stopped it from finishing — left no
  app at all, and for a menu bar app that means no way to reach the VPN.
- **A patched `vpnc-script`.** Upstream calls
  `networksetup -setdnsservers "$ACTIVE_NETWORK_SERVICE" …` with an empty service
  name, because by that point `ACTIVE_INTERFACE` is the `utun` and the lookup
  yields nothing. The build guards both call sites, and **fails** unless it finds
  exactly the two unguarded ones it expects, so a future upstream change cannot
  silently skip the fix. Patching at build time was chosen over vendoring the
  script, which would mean losing upstream security fixes to something that runs
  as root.
- **A baked icon**, as above. The build fails if `iconutil` produces nothing,
  since an `Info.plist` promising an icon that isn't there gets the same blank page
  as no icon at all.
- **A pinned Sparkle.** `scripts/sparkle.sh` holds the version, the release URL and
  the archive's SHA-256, with no environment override. The archive is cached in
  `~/Library/Caches/anyway-connect-build` (or `$ANYWAY_BUILD_CACHE`) and re-hashed on
  every use; a cached copy that does not match is downloaded once more, and a
  download that does not match stops the build with "SHA-256 mismatch". The framework
  goes into `Contents/Frameworks` without its XPC services, which exist for sandboxed
  apps only. The build prints one `updates:` line saying whether this build will
  update (see [Which builds update](#which-builds-update)); that is information, not
  an error.
- **The MCP helper**, `Contents/MacOS/anyway-mcp`, compiled from
  `PrivilegedProtocol.swift`, `MCPWire.swift` and `AnywayConnectMCP/` with Foundation
  and Security only, and signed `${APP_ID}.mcp` with the same identity and hardened
  runtime as the daemon and no entitlements. Notarization covers it as part of the
  bundle, and Sparkle replaces it with the rest of the app.
- Signing is inner-to-outer with the hardened runtime: the daemon, the MCP helper, then Sparkle's
  `Autoupdate`, `Updater.app` and the framework (Sparkle's documented order, with no
  `--deep`), then the app. Library validation only lets the app load a framework
  signed by its own team, which is why Sparkle is re-signed with the app's identity.

Without a Developer ID the build warns and signs ad-hoc. The app still runs, but
the daemon cannot register and the app uses its sudo path. An ad-hoc signature has
no Team ID, so an ad-hoc build also carries the
`com.apple.security.cs.disable-library-validation` entitlement, without which it
would abort at launch on mapping Sparkle. Developer ID builds carry no entitlements,
and `verify-bundle.sh` fails one that does.

## CI and releases

Two workflows, split by what they publish: `ci.yml` publishes artifacts and release
candidates, `release.yml` publishes releases and the cask.

### Versioning — the `VERSION` file

A file at the repository root holding **dotted integers and nothing else**. The
format is *enforced*, not conventional: a leading `v`, an `-rc` suffix, a trailing
space, a CRLF line ending, an empty component or an empty file each **fail** the
gate job rather than warn.

Shipping is "edit `VERSION` and merge":

- **A same-repo pull request whose `VERSION` differs from its base** publishes
  `v<VERSION>-rc.<run_number>` as a GitHub **prerelease**, carrying the notarized
  bundle that run already built. The tap is never touched and no approval is
  requested.
- **That same change reaching `main`** creates the **annotated** tag `v<VERSION>`
  and runs the real release, which stops at the `homebrew-tap` approval.
- **An unchanged `VERSION` releases nothing**, which is the ordinary case, and says
  nothing in the run summary either.

The change is detected from the **file's contents at two commits**, never from a
commit message, a pull request title or a label. On a pull request the payload names
both sides (`base.sha` and `head.sha`). On a push to `main` the base is
`github.event.before` — `main`'s tip before this push — rather than the tip's first
parent, which is what makes every merge strategy behave identically: "rebase and
merge" pushes N commits at once, and against the first parent a bump sitting in any
but the last commit would compare equal and release nothing, silently. Absence of
the file at the base counts as a change; deleting it is a refusal.

`VERSION` and the git tag cannot drift, by five mechanisms rather than one: the tag
is computed from the file and never typed; `EXPECT_VERSION` makes
`verify-bundle.sh` assert the built bundle agrees before anything is published; an
existing tag is refused rather than moved; a version that has already been released
is refused new release candidates; and a hand-pushed tag is checked against the file
at its own commit.

Monotonicity is **not** enforced. `1.0.1` → `0.9` passes, and once merged and
approved would put a lower version in the tap. The gate refuses values that are
*unusable* or *already used*; a deliberate downgrade — including correcting a
mistakenly-high number before anything shipped — is a decision a human is allowed to
make, and a gate that second-guessed it would block the legitimate case too.

Local builds are unaffected: `./build-app.sh` still derives its version from
`git describe`, which describes where the working tree sits relative to the last tag
that actually shipped. `ANYWAY_VERSION="v$(cat VERSION)" ./build-app.sh` asks for the
file's value explicitly.

#### Trigger matrix

`R` = release created, `P` = prerelease, `T` = tag created by the workflow,
`A` = approval requested, `TAP` = cask pushed to the tap. "Until approval" means a
final version is created as a prerelease and becomes the Latest release, with its
update feed, only when the approved `publish-tap` job promotes it (see [The
feed](#the-feed)).

| Event | R | P | T | A | TAP |
| --- | --- | --- | --- | --- | --- |
| push to `main`, `VERSION` changed | yes | until approval | yes, annotated `v<VERSION>` | **yes** | after approval |
| push to `main`, `VERSION` unchanged | no | — | no | no | no |
| same-repo PR, `VERSION` changed | yes | **yes** | yes, lightweight, at the PR head | no | no |
| same-repo PR, `VERSION` unchanged | no | — | no | no | no |
| fork PR, either way | no | — | no | no | no |
| tag pushed by hand, `v1.0.3` | yes | until approval | no — it already exists | **yes** | after approval |
| tag pushed by hand, `v1.0.3-rc.1` | yes | **yes** | no | no | no |
| `workflow_dispatch` on a `v*` tag | yes | per hyphen | no | per hyphen | per hyphen |
| `workflow_dispatch` on a branch | no | — | no | no | no — the gate fails with an explanation |

#### Refusals

Each of these is a **red, failing job** with an `::error::` annotation, and each
yields no release, no tag, no approval and no tap push:

- `VERSION` is not dotted integers, is empty, or has a leading/trailing/doubled dot.
- A pull request or a push deletes `VERSION` while the other side has one.
- `v<VERSION>` already exists on `origin` — a released version does not get new
  release candidates, and a tag is never moved.
- The computed tag exists at a **different** commit.
- A hand-pushed tag disagrees with `VERSION` at that commit.
- `workflow_dispatch` is run against a branch rather than a tag.
- A push to `main` whose base commit is not in the clone, which is what a
  force-pushed `main` looks like. Recover by pushing the `v<VERSION>` tag by hand.
- A final version while `config/sparkle-public-ed-key.txt` still holds the
  placeholder, or while the repository variable `SPARKLE_SIGNING_CONFIGURED` is not
  `true`: such a release could never update itself. See [Setting up the signing
  key](#setting-up-the-signing-key). Hyphenated tags are not affected.
- A VERSION-driven release whose build is **not notarized**: no tag is created and
  nothing is published, so the version number is not spent on a build Gatekeeper
  would refuse and the same value can be retried.

A fork pull request is **skipped, not failed** — it gets no certificate and no
notary key by GitHub's design, so the fork test runs before the file is even read.

### CI — `.github/workflows/ci.yml`

Runs on pull requests, on pushes to `main`, and on demand. (Which pushes run CI
matters more than it looks: pushing a branch starts nothing, so the first run a
branch gets is its pull request's.) **Four jobs.**

**`changes`** — runs first, on `ubuntu-latest`, read-only and with no secrets, and
decides whether anything but documentation changed (`scripts/ci-changes.sh`, tested by
`test/test-ci-changes.sh`). A change is **docs-only** when every changed file is one
of: a `*.md` file anywhere outside `.github/`, anything under `docs/`, `LICENSE`, or
`anyway-connect.code-workspace`. Anything else counts as code, and so does every case
where the answer is not certain: a `workflow_dispatch`, an all-zero or missing base
commit, a git error, an empty diff. A pull request is compared from where it left its
base (`base...head`), a push from `github.event.before`.

On a docs-only change `build` **still runs and still reports** `build (macos-15)` and
`build (macos-26)`, because those are the required checks on `main`. It runs on
`ubuntu-latest` instead of macOS, skips every real step, and writes "Docs-only change:
build skipped" to its log and summary. `version-gate` and `signed-build` are skipped.
The tempting alternatives both leave a docs-only pull request unmergeable: a
workflow-level `paths-ignore` stops the workflow from running, and GitHub then leaves
its required checks pending; a job-level `if:` on the matrix is evaluated before the
matrix expands, so the skipped job is reported as plain `build` and the two required
names never appear. `release.yml` needs no rule of its own: its `gate` already does
nothing on a push that leaves `VERSION` alone.

**`build`** — the matrix, on `macos-15` and `macos-26`, and the **only one that
gates a merge**. Both images are worth covering: `build-app.sh` pins a macOS 14
deployment floor, so the older image catches use of an API newer than that target,
while the newer one is what development actually happens on. It also caught a real
portability bug, which is why it is kept byte-identical through changes like this
one.

It needs **no secrets**, which is what lets it run on forks and pull requests. With
no Developer ID in the keychain `build-app.sh` warns and signs ad-hoc — a valid
bundle that simply cannot register the privileged daemon. Ad-hoc signing tolerates
`--timestamp` and `--options runtime`, so the build script needs no special case.

**`version-gate`** — secret-free, read-only, `ubuntu-latest`. Decides from the
`VERSION` file's own contents whether this run publishes a release candidate, and at
which commit. Quiet by default: when `VERSION` did not move it writes nothing at
all.

**`signed-build`** — needs the certificate, builds on `macos-15` to match the
release exactly, notarizes, staples, Gatekeeper-checks, and uploads
**`AnywayConnect-installable`**: the only artifact on the run that will launch on a
machine other than the runner, and the only one that can register the privileged
daemon. When `version-gate` says there is a release candidate, this job also
attaches those same bytes to a prerelease — the artifact a human installs and the
bundle on the release are then the same bytes, not two builds that ought to be
equivalent.

It carries `continue-on-error: true`, because notarization is an external Apple
queue and must never be what stops a merge. The honest cost: **a failure here is
reported as a *success*** by the run conclusion, the commit status and the pull
request's checks summary. The mitigation is the run summary — the job writes a
`:rotating_light:` banner into it under `if: failure()`, which is the one surface on
the run that says so. "No `AnywayConnect-installable` artifact" remains the
corroborating signal.

It installs `openconnect` purely for its `vpnc-script`. A missing one is only a
warning to `build-app.sh`, so without that step the DNS patch — and the check that
the patch still applies to current upstream — would be skipped silently, which is
the single most valuable thing the job verifies.

Then it runs `scripts/verify-bundle.sh`, the tests, and uploads the bundle as an
artifact (packaged with `ditto`, not `zip`, so symlinks and the signature survive).

### `scripts/verify-bundle.sh`

Worth running locally too. Each check stands for a way the bundle has actually been
wrong, or could silently become wrong, in a way that only appears at run time — a
build can pass signing and still fail all of them:

- `CFBundleIconFile` is set **and** the `.icns` exists and holds all ten sizes. It
  round-trips the file back through `iconutil` to count them, because an
  `Info.plist` promising an icon that isn't there produces the same blank page as no
  icon at all.
- The daemon's launchd label, plist filename, `MachServices` key, `BundleProgram` and
  binary name are all the same string, and `AssociatedBundleIdentifiers` matches the
  app.
- **The helper suffix agrees between `build-app.sh` and `PrivilegedProtocol.swift`.**
  Everything else derives from one variable, but that suffix is spelled out
  independently in both, and a disagreement means the app derives a Mach name the
  daemon never listens on — so every connect would quietly fall back to sudo. This is
  the only place the two are compared.
- The bundled `vpnc-script` really does have both `networksetup` calls guarded.
- **The MCP helper** is present and executable at `Contents/MacOS/anyway-mcp`, its
  identifier is `<app id>.mcp` and that suffix agrees with
  `kMCPHelperIdentifierSuffix` in `MCPWire.swift`, it verifies `--strict`, has the
  hardened runtime and the app's Team ID, carries no entitlements when signed with a
  certificate, and links no `@rpath` library. The app accepts a socket peer only with
  that identifier and team, so any of these going wrong would surface only as "Can't
  reach AnywayConnect".
- **Sparkle.** The framework is the pinned version, laid out with `Versions/Current`
  → `B`, carries `Autoupdate` and `Updater.app` and no XPC services. The app links
  `@rpath/Sparkle.framework/…` and has the `@executable_path/../Frameworks` rpath.
  The framework, `Autoupdate` and `Updater.app` each verify, have the hardened runtime
  and the app's Team ID. A Developer ID app must not carry
  `disable-library-validation`. The Info.plist has an https `SUFeedURL`, a
  `SUPublicEDKey`, daily checks on, automatic installation off, verification before
  extraction and a signed feed required, and no Sparkle XPC-service keys or
  `NSAppTransportSecurity` exceptions. With `EXPECT_UPDATES=true`, which the release
  job sets for final versions, the key must be a real EdDSA key and the build version
  a release version; otherwise those two are reported as information.
- The signature verifies `--deep --strict`, and both executables carry the hardened
  runtime. That last one is a notarization prerequisite and is easier to lose than to
  notice: nothing complains at run time and the submission fails much later.

Signing authority and notarization status are reported but never failed on, since an
unsigned CI build is expected to be both ad-hoc and unnotarized.

### Release — `.github/workflows/release.yml`

Three triggers, and they do different things:

- **a push to `main`** releases only when the `VERSION` file's value changed in that
  push. This is what shipping is;
- **a hand-pushed `v*` tag** releases under that name, and is the escape hatch when
  `main`'s history has been rewritten or a release has to be made from a commit
  `main` has moved past;
- **`workflow_dispatch`** against a `v*` tag, for re-running a release. Against a
  branch it fails at the gate with an explanation, rather than building for several
  minutes and then being rejected by `EXPECT_VERSION`.

**Three jobs**, `gate` → `release` → `publish-tap`, and the manual approval sits on
`publish-tap` only.

`gate` (`ubuntu-latest`, `contents: read`) decides what is being released and under
which tag, and creates nothing. For a final version it also runs
`scripts/require-sparkle-keys.sh`, which refuses while the committed public key is the
placeholder or `SPARKLE_SIGNING_CONFIGURED` is not `true` (it reads the variable,
never the secret), and records the current Latest release, which the release notes
start from.

`release` imports the certificate into a throwaway keychain, builds, refuses to
continue unless the signature really is a Developer ID one, verifies the bundle
against the tag through `EXPECT_VERSION`, tests, notarizes, staples, confirms
Gatekeeper reports `source=Notarized Developer ID`, **then** creates the annotated
tag, and attaches the zip plus its SHA-256 and the rendered cask to a GitHub
release. Every release it creates is a **prerelease**, final versions included, so
Latest and the update feed do not move until the approval; release notes start from
the Latest release the gate recorded, given explicitly because GitHub's own choice of
start tag is not "the previous Latest". For a final version the bundle must also pass
`verify-bundle.sh` with `EXPECT_UPDATES=true`. The tag is created last on purpose: everything that could refuse the
release has already had its chance, so a tag only ever appears on a commit that
produced a releasable bundle. On the VERSION-driven path the tag is additionally
gated on notarization, because there the tag *is* the version number and spending it
on a build Gatekeeper refuses would burn it.

The keychain is deleted in an `if: always()` step, so a failed release does not leave
a private key on the runner. A run summary names the release, the tag, the prerelease
flag, the assets, the zip's SHA-256, and in one line whether the tap is going to
change.

`publish-tap` (`macos-15`, because Sparkle's `sign_update` is a macOS binary) is
everything that changes what other people get, and it sits behind the `homebrew-tap`
environment and its required reviewer: the job reaches *Waiting* and stays there
until the owner approves it on the run page. In order, it fetches the pinned Sparkle
tools, signs and attaches the appcast and promotes the release to Latest
(`scripts/publish-appcast.sh`, the only step that names `SPARKLE_ED_PRIVATE_KEY`),
confirms that the live feed URL serves that appcast, and only then copies the cask
into `kairyu/homebrew-tap`, so the tap never offers a version the in-app channel is
not already serving.

Every step is safe to re-run, and re-running the job is how a failure is recovered.
An appcast already attached with the same bytes is not uploaded again (the output is
reproducible: deterministic signatures, no timestamps), a release that is already
Latest is not edited again, and if a newer release is already Latest the job changes
nothing, skips the tap push and reports `superseded`, so a re-run of an older release
never moves users backwards. The failure summary says whether the appcast was
uploaded, the release promoted and the tap pushed.

It is skipped outright, with no prompt, for a prerelease (a hyphen in the version) or
an unnotarized build. An absent `HOMEBREW_TAP_DEPLOY_KEY` degrades rather than fails:
the cask is already attached to the release, so the tap is simply left alone and the
run summary says so.

Secrets required:

| Secret | What it is |
| --- | --- |
| `APPLE_CERT_P12` | Developer ID Application certificate **and private key**, exported as `.p12`, base64 encoded |
| `APPLE_CERT_PASSWORD` | the password set during that export |
| `APPLE_API_KEY` | App Store Connect API key (`.p8`), base64 encoded |
| `APPLE_API_KEY_ID` | its Key ID |
| `APPLE_API_ISSUER_ID` | the issuer UUID |
| `HOMEBREW_TAP_DEPLOY_KEY` | private half of an SSH deploy key with write access to the tap (optional) |
| `SPARKLE_ED_PRIVATE_KEY` | base64 of the 32-byte Ed25519 seed that signs the appcast and the zip; preferably an environment secret of `homebrew-tap` (see [Setting up the signing key](#setting-up-the-signing-key)) |

Plus one repository **variable**, `SPARKLE_SIGNING_CONFIGURED`, set to `true` once
that secret is stored; the gate refuses final releases without it.

`APPLE_CERT_PASSWORD` is only needed if the `.p12` was exported with one — an empty
export password is a valid answer and the workflow treats a missing secret as such.

The signing identity is not among them — `build-app.sh` finds it in the keychain.
The keychain password is generated per run rather than stored, since it protects
nothing beyond the life of the job.

### Notarization

The app is signed with a Developer ID, the hardened runtime and a secure timestamp,
which is everything notarization *requires*. A local build lacks only the
submission, so there is no stapled ticket:

```
AnywayConnect.app does not have a ticket stapled to it.
AnywayConnect.app: rejected
source=Unnotarized Developer ID
```

That `rejected` does not affect the machine that built it. Gatekeeper only consults
an assessment for a bundle carrying `com.apple.quarantine`, and locally built files
never get one — which is also why the privileged daemon registers happily:
`SMAppService` wants a valid Developer ID signature, not a ticket.

It matters the moment the app travels. Any copy that arrives quarantined gets
"cannot be opened because Apple cannot check it for malicious software", with only
the right-click-Open bypass.

`scripts/notarize.sh` does it by hand. It is kept out of `build-app.sh` because it
needs credentials and the network and waits on Apple for minutes — paying that on
every build, including the many that never leave the machine, would be the wrong
default. It refuses an ad-hoc or non-hardened bundle up front rather than letting
Apple reject it minutes later, fetches the notarization log automatically on
failure, and **re-packages after stapling**: the zip made for submission predates
the ticket, so shipping that one would hand out an unnotarized copy despite
everything having succeeded.

Credentials live in the keychain, set up once:

```
xcrun notarytool store-credentials anyway-notary \
    --key ~/private_keys/AuthKey_XXXXXXXXXX.p8 \
    --key-id XXXXXXXXXX \
    --issuer aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
```

An API key is preferred over an Apple ID with an app-specific password: it carries
no 2FA, can be scoped, and can be revoked without touching the account.

## Homebrew

Distribution is a **cask**, not a formula: formulae build command-line software from
source, casks install prebuilt macOS applications.

`scripts/make-cask.sh <version> <sha256>` renders it, and the release workflow uses
that same script — so the cask attached to a release and the one pushed to the tap
are produced identically.

`brew style` reports exactly one offence, and it is deliberate: `Cask/InstallSteps`
wants `uninstall_preflight_steps` in place of the `uninstall_preflight` block. That
replacement is a declarative DSL — `mkdir_p`, `touch`, `move`, `symlink`,
`set_ownership` — with no way to inspect the system and no way to abort, so it cannot
express the refusal described below, which is the only reason the block exists. The
offence is a convention rather than an error and the legacy block still runs. If a
future Homebrew removes it, the guard moves to `uninstall early_script:`, which runs
ahead of every other uninstall directive.

Two stanzas are doing real work rather than filling in a template.

`depends_on formula: "openconnect"` — the app is a UI and lifecycle manager around an
external binary and cannot connect without one. Declaring it means
`brew install --cask anyway-connect` leaves a working installation rather than an app
that launches and then fails at the first connect, and it brings `vpnc-script` along
with it. It also brings thirteen transitive formulae of its own — `gnutls`, `p11-kit`,
`ca-certificates` and so on — which is why those show up in the dependency tree without
being named in the cask.

`depends_on formula: "xmlstarlet"` covers a gap in the `openconnect` formula rather
than a need of this app's own. openconnect's `libexec/openconnect/csd-post.sh`, which
this app runs for gateways demanding a posture check, calls `xmlstarlet` — and the
formula does not declare it. Without it the script writes "xmlstarlet not found in
path; CSD token extraction may not work" to stderr and the connect fails for a reason
the user never sees. It is a leaf formula with no dependencies of its own, so declaring
it is cheap insurance on the one code path that needs it.

The `uninstall` stanza unregisters the launchd daemon and deletes the root-owned
files the sudo backend may have installed — `/etc/sudoers.d/anyway-connect`,
`/usr/local/sbin/anyway-root-helper.sh`, `/usr/local/libexec/anyway-connect`. Moving
the app to the Trash would leave a registered root daemon and a passwordless sudo
rule behind, which is the sort of residue an uninstaller exists to prevent. `zap`
additionally takes `~/.config/anyway-connect`, the preferences domain,
`~/Library/Caches/me.kairyu.anywayconnect` (where Sparkle keeps downloaded updates)
and `~/Library/HTTPStorages/me.kairyu.anywayconnect` (the URL session store that
Sparkle's downloads and the public-IP lookup create).

`auto_updates true` tells Homebrew the app updates itself (see [In-app
updates](#in-app-updates)). With current Homebrew (checked against 7.0.11, where this
is on by default unless `HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS` is set), a plain
`brew upgrade` compares the installed bundle's own version with the tap's: it
upgrades the cask when the bundle is older, and leaves it alone once the bundle is
equal or newer. So once Sparkle has updated the app, brew does not reinstall it; if
brew gets there first it upgrades as before, through the same uninstall guard, and
Sparkle then finds nothing newer. `brew upgrade --greedy` always reinstalls. brew's
own recorded version can lag the installed one, which is expected. `livecheck`
follows GitHub's Latest release, so it reports the previous version until a new
release's approval promotes it.

### Why uninstalling is guarded

That same `uninstall` stanza is dangerous while a tunnel is up, and `brew upgrade`
runs it — so a routine version bump was enough to trigger it, with no warning.

`/usr/local/libexec/anyway-connect` holds `route-wrapper.sh` and `vpnc-script`. The
wrapper is what openconnect was given as `--script`, and openconnect runs it at
disconnect to put the routing table and the resolvers back. Delete it from under a
live tunnel and there is nothing left to undo what the tunnel did: the routes and the
scoped resolvers outlive the interface they point at, and the machine loses the network
in a way that waiting does not fix. The daemon is unregistered by the `launchctl:`
directive in the same stanza, one step earlier.

So `uninstall_preflight` refuses. It reads `/var/run/anyway-connect.pid` and also runs
`pgrep -f -- --pid-file=/var/run/anyway-connect.pid`, because a live openconnect whose
pid file was already removed is a tunnel the pid file alone would miss. A
pid is treated as alive when `kill(0)` succeeds **and** when it fails with `EPERM` —
openconnect runs as root, and reading a permission failure as "the tunnel is gone" is
the single mistake that would make the guard worse than useless. `ESRCH` is the only
answer that means dead. Pids of 1 or less are ignored, since `kill(0, 0)` signals the
whole process group.

The refusal names the live pids, says to disconnect and quit first, and advertises
`ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1`. The escape hatch is advertised rather than
hidden because a pid file that outlives its process must not be able to wedge an
uninstall permanently.

Only the uninstall side is guarded. A plain install deletes nothing — it replaces the
bundle, which an orphaned tunnel survives, and the wrapper stays where openconnect
expects it.

Quitting the app is deliberately **not** made to disconnect. The tunnel is designed to
outlive the app process: liveness is established by scanning for openconnect rather
than by holding a child handle, which is what lets a relaunched app re-attach to a
tunnel it did not start. Tearing down on quit would also drop the tunnel during the
single-instance handoff, where a second launch signals the first copy to exit.

### What it requires

- **A public repository.** Release assets on a private repo need authentication, and
  `brew` fetches anonymously.
- **A notarized build.** Homebrew quarantines cask downloads, has deprecated
  `--no-quarantine`, and ended support for casks that fail Gatekeeper checks as of
  1 September 2026. An unnotarized app would be blocked on first launch. This is the
  concrete reason to finish the notarization setup rather than leave it optional.
- **A versioned, immutable URL and a SHA-256**, which the release workflow produces.

### Own tap, not homebrew/cask

The official `homebrew/cask` has a notability threshold — for a self-submission by the
repository owner, at least 90 forks, 90 watchers or 225 stars. A personal tap has no
such requirement and works immediately:

```
brew tap kairyu/tap
brew trust --tap kairyu/tap
brew install --cask anyway-connect
```

The `brew trust` step is not optional and not a formality. Homebrew 6.0 stopped
evaluating code from third-party taps until they are explicitly trusted, since a tap
is arbitrary unsandboxed Ruby that runs on the user's machine. Skip it and the tap is
present but its cask is never loaded, which reads as the tap being broken. Trust is
recorded in `~/.homebrew/trust.json`, or under `$XDG_CONFIG_HOME/homebrew/` when that
is set, and `brew untrust` reverses it.

This is worth mentioning in install instructions rather than leaving users to hit it,
and it is also an argument for keeping the cask small and readable: anyone can check
what they are trusting in one file.

The tap is a separate repository named `homebrew-tap`, holding
`Casks/anyway-connect.rb`. Without a credential for it the cask is still rendered and
attached to the release, and only the push is skipped, so a release never fails over a
tap that does not exist yet.

That credential is an **SSH deploy key** on the tap, not a personal access token,
chosen for how little it can do: a deploy key grants git access to exactly one
repository and cannot reach the API, read other repositories, or create releases, even
if it leaks. A classic PAT with `repo` scope would hand over write access to
everything the account owns in order to publish one text file. A fine-grained PAT
scoped to the tap would be closer, but still expires and still carries API rights.

A GitHub App was considered and rejected for this job. Its installation tokens are
ephemeral, which is a genuine advantage, but its private key mints real API tokens for
every repository the App is installed on — more capability than "push one file to one
repo" needs, for more setup. The App becomes the right answer if the tap should be
updated by pull request rather than direct push, or once several repositories are
involved.

The workflow pins GitHub's SSH host keys from `api.github.com/meta` rather than
accepting them on first use, so the push cannot be aimed at an impostor host.

## Tests

```
sh test/test-connect-flow.sh
```

16 checks driving the connect flow against `test/mock-openconnect.sh` rather than
a real gateway, covering argument handling and cookie hygiene. They earn their
keep: they are what caught a FIFO at the log path blocking the root daemon
indefinitely.

The tests are hermetic — `mktemp`, the mock, no `HOME`, no sudo, no real
`openconnect` — which is what lets CI run them unchanged.

```
sh test/test-cask-guard.sh
```

Renders the cask with `scripts/make-cask.sh`, checks it with `ruby -c`, and drives
its uninstall guard against fake pid files and a fake `pgrep` through
`test/cask-guard-harness.rb`, and that it declares `auto_updates true`. It touches
nothing live.

```
sh test/test-sparkle-release.sh
```

The release side of in-app updates, which otherwise runs for real only after an
approval: `release.yml`'s structure as parsed YAML (the signing secret named in exactly
one step of `publish-tap`, nothing secret in the gate, Latest moved only in
`publish-tap`, every release created as a prerelease, step order), the gate's "Find the
previous release" step against a stub `gh`, the refusal table of
`require-sparkle-keys.sh`, `sparkle-key.swift`, what `make-appcast.sh` accepts and
refuses, and `publish-appcast.sh` against a recording stub `gh` for every re-run case.
Keys are throwaway pairs in a temporary directory; nothing talks to GitHub except the
download of the pinned Sparkle archive. CI's build matrix runs it.

```
sh test/test-ci-changes.sh
```

`scripts/ci-changes.sh`, the docs-only rule, against a throwaway repository under
`/tmp`: each allowlisted path alone, mixed changes, `VERSION`, a workflow file, a `.md`
under `.github/`, renames in both directions, an empty commit, a base that moved on
after the branch left it, an all-zero, empty or missing base, unrelated history, other
events, and running outside a repository. CI's build matrix runs it.

```
sh test/sparkle-e2e/run.sh
```

A real update, end to end, on the local machine. **Local only**: it needs a Developer
ID identity and a logged-in GUI session, so CI does not run it. It uses a stand-in
app, `AnywayE2E.app` (bundle id `me.kairyu.anywayconnect.e2e`), built from
`AnywayConnect/Updater.swift`, the real updater configuration, plus
`test/sparkle-e2e/host.swift`, and nothing else. The real app cannot be used, because
at launch it reads the real config, talks to the privileged daemon and polls the
tunnel, and an update relaunches it outside any harness. The stand-in is embedded and
signed with `scripts/sparkle.sh` exactly as `build-app.sh` does it, and reads a feed
served by `python3 -m http.server` on `127.0.0.1:8743` only. Plain http is allowed in
the stand-in's Info.plist only. The scenarios:

- **E1:** a 1.0.0 host is offered 1.0.1 by the real `make-appcast.sh`, installs it and
  relaunches. A child process detached the way openconnect is started survives, and
  the old process is gone before the new one starts.
- **E2:** a feed signed with another key is rejected and nothing is offered.
- **E3:** an archive signed with another key is offered, then refused at install. The
  log shows the Developer ID fallback failing because a zip is not code signed.
- **E4:** feeds with release-candidate items offer nothing newer than a release, and a
  feed with only the installed version offers nothing.
- **E5, E6:** a development build and a build with the placeholder key make no request
  in 15 seconds.
- **E7:** a busy app postpones the relaunch.

Everything lives under `/tmp/anyway-scratch/e2e`. The throwaway keys are made by
`sparkle-key.swift`, never in the keychain. On exit the script stops what it started
(each pid checked first), unregisters the stand-in from LaunchServices, deletes its
defaults, caches and HTTP storage, and removes the scratch directories.
`E2E_EVIDENCE_DIR=<dir>` keeps the results, logs and screenshots.

```
sh test/test-mcp-protocol.sh AnywayConnect.app
```

The MCP helper over real stdio JSON-RPC, in CI on both runners. It copies the
bundle's helper to `/tmp/anyway-scratch/mcp-proto/anyway-mcp` and re-signs it ad-hoc
as `me.kairyu.anywayconnect.mcpproto`, and refuses to run it unless `codesign` shows
exactly that identifier, an ad-hoc signature and no Team ID. Without a team the copy
can never reach any app, so every `tools/call` takes the fail-closed path.
`test/mcp-driver.py` then checks both protocol eras, the routing rule and its
ambiguous cases, the tool schemas and annotations, JSON-RPC errors, silent
notifications, argument validation, an oversized line and a clean exit on EOF.

```
sh test/mcp-e2e/run.sh AnywayConnect.app
```

The helper against a stub host, end to end. **Local only**: it needs a Developer ID,
because the signature checks are what it tests. The host,
`/tmp/anyway-scratch/mcp-e2e/Host.app` (`me.kairyu.anywayconnect.mcpe2e`), is
`MCPServer.swift` and its dependencies plus `test/mcp-e2e/host.swift`, an in-memory
stand-in for the app with no config, tunnel or daemon. Its helper is the built one,
re-signed `me.kairyu.anywayconnect.mcpe2e.mcp`. Each identity is asserted before
anything runs, and because the socket path comes from the signing identifier the test
uses its own socket and never the real app's. It covers the setting off (no socket,
the "turn it on" error), the folder and socket modes, both protocol flows against the
stub, `switch_profile` (by id and name, `not_found`, `ambiguous`, the no-op, allowed
while busy, never calling connect or disconnect) and `get_status` staying on the
tunnel's endpoint after a switch to a profile with a same-key endpoint, `nc -U`, a
`python3` client and an ad-hoc helper being refused, `lsof` showing
no network socket, the helper replaced on disk while running (refused with `-67034`,
then recovering), `get_logs` redaction against `test/mcp-e2e/fixture.log`, the rate
limit and round-trip latency.

For approval, helpers are started through copies of `test/mcp-e2e/launcher.swift` (a
spawn-and-wait stand-in host) signed as `…mcpe2e.launcher`, `…launcherb`, `…launcherp`
(Developer ID) and `…launcheradhoc` (ad-hoc); the driver resolves the helper's own pid
behind each launcher and asserts its parent, so the `lsof` checks look at the helper,
the host and the launcher separately. The host's prompt is driven through a control
file and its store is `/tmp/anyway-scratch/mcp-e2e/state/approved-hosts.json`, with a
3-second wait. Suites: the first call asks once and returns "Waiting for approval"
without hanging, concurrent calls share the prompt, and Allow lets them run; answers
survive a host restart; a declined host gets the exact text, and every one of the seven
tools is refused for a declined host and pending for an unapproved one, with no action
run; the same path re-signed is not treated as approved (the running parent gives
`host_unknown` `-67034`, a new one is asked about under its new key), an ad-hoc copy is
asked about by path, and restoring the signature is allowed with no prompt; an unsigned
host is keyed by path, and a different unsigned binary at that path is still allowed;
a parent that is killed gives `host_unknown`, and a `/bin/sh` parent is asked about as
an interpreter; turning the setting off and on keeps the store byte-identical. On exit
it removes the host (including a restarted one), the helpers, the launchers, the
scratch directories and the `mcpe2e` Application Support folder.

There is no unit-test target for the AppKit code. Behaviour there is verified by
compiling throwaway harnesses against the real sources: copy every file in
`AnywayConnect/` except `main.swift` into a scratch directory, add your own
`main.swift` as the entry point (Swift only allows top-level statements in a file
with that name), and build with `swiftc -O`.

Two rules learned the hard way:

- **Never let a harness reach `ConfigStore.shared`.** It resolves
  `~/.config/anyway-connect/config.json` in a private initialiser with no override,
  so a harness that touches it reads — and can write — the real config. Decode and
  encode `AppConfig` from literal JSON instead. Likewise `VPNRunner.shared`, whose
  initialiser sweeps the real state directory.
- Run with `ANYWAY_SINGLE_INSTANCE=0`, or the harness hands off to the installed
  app and exits. Show windows with `orderFrontRegardless()` rather than activating,
  so a test run doesn't steal focus.

A harness is ad-hoc signed, so anything gated on the Developer ID signature —
`currentCodeIdentity()`, the XPC code requirement, `SMAppService` — will correctly
refuse. That's the fail-closed behaviour working, not a defect.
