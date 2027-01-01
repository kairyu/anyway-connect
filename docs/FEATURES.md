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
- [Split tunnel modes](#split-tunnel-modes)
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
| Disconnecting | `ellipsis.circle.fill`, as Connecting: the click is being acted on |

The geometry is deliberate rather than incidental, because a menu bar icon is
small enough that a fraction of a point is visible:

- The canvas is 27 × 19pt, and the globe's **ink** is exactly 15 × 15pt. Sizing
  by the symbol's reported box instead left it visibly smaller, because SF
  Symbols carry asymmetric padding around the glyph.
- The globe is centred by ink, not by box, both ways (ink x 6...21, y 2...17), and
  stays there in every state: the badge is drawn over its lower right without moving
  it. The canvas is 6pt wider than the globe on each side for that, since the badge
  hangs 6pt past the globe's right edge.
- The badge is a 12pt disc centred on an integer point, (21, 6), the globe's right edge. An even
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
2. **Profile** and, when connected, **Gateway: <host>**, the gateway it actually
   reached (a server-rack symbol, so it can't be taken for the public IP's globe).
   Then **Public IP** unless it is switched off, on two rows (**Direct IP** and
   **VPN IP**) with split routing — see [Public IP](#public-ip). The pair is one
   group: the globe on the Direct IP row only, the VPN IP row indented under it.
3. **Stop Connecting** — only while a connect is in flight (hidden while
   disconnecting, which cannot be cancelled safely), and the only enabled row
   then. Without it a connect that never finished left no way out but quitting.
4. **Disconnect** (⌘D) and **Reconnect** (⇧⌘D) when connected, otherwise a
   "Connect to" header. Both are greyed out while an operation is in flight.
   Reconnect is a Disconnect followed at once by a Connect to the session's own
   endpoint, in the profile the session was started with (even if another profile
   was made active meanwhile), so a changed mode, list or Local network takes
   effect. It takes the same path as switching endpoints: one busy state, one full
   teardown, then the normal connect and sign-in. It is greyed out, with the tooltip
   "The endpoint is no longer in any profile", when that endpoint was removed.
5. **Endpoints** — favourites if any are marked, otherwise all of them. An "All
   endpoints" submenu appears only when it would reveal something not already
   listed. Only the endpoint in use is marked, with a tick; one being connected
   shows an ellipsis; the rest are unmarked. Giving every row a globe filled the
   column with a glyph that said nothing, since each row *is* an endpoint.
6. **Profile** submenu, when more than one profile exists, ticking the active one.
7. **Show / Hide endpoint name**, **Refresh status** (⌘R), **Status…** (⌘I; see [Status
   window](#status-window)), **Settings…** (⌘,),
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

With split routing two destinations can see two addresses, so the menu shows both,
one per row so the menu stays as narrow as with one: `Direct IP: 219.104.140.147 (JP)`
and `VPN IP: 54.239.1.2 (US)` (each row's tooltip says which destinations see it; a
side reads `unavailable` or `not checked`). When a lookup changes the number of
addresses, the second row is inserted or removed in place. Each is asked for
from a connection bound to its interface (Network.framework's `requiredInterface`,
the same binding as `IP_BOUND_IF`): the physical interface with the default route for
the direct address, the utun for the VPN's. A lookup is then the two requests, asked
together; the rules above apply to it as one. Split routing means Include mode, or
Exclude mode with something in the list; a full tunnel (Exclude, empty list) and
disconnected show one address, as before.

A bound socket uses that interface's scoped routes, so each address can be asked for
only when its interface has a route covering 1.1.1.1. In Exclude mode under a full
tunnel the utun has the default, and the physical interface keeps a default scoped to
it (`default 10.0.1.1 UGScIg en0`), which macOS adds once the VPN's service is the
primary one. In Include mode the default stays physical, and the
[route owner](#domain-routing-anyway-dnsroute) holds a default route scoped to the
utun for the whole session (`route add -ifscope utunN default -interface utunN`),
with or without the Local VPN proxy. Only sockets bound to the utun use it; the system
default stays on the physical interface. The app asks for the VPN's address whenever
`netstat` shows a utun route covering 1.1.1.1. When it shows none (a session started
before the support files were updated, or the owner couldn't add the route) the VPN
side reads `VPN IP: not checked`, and the row's tooltip says that reconnecting in
Include mode adds the route. The [Status window](#status-window) shows the same
addresses, as **Public IP (direct)** and **Public IP (VPN)** rows.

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

Three panes: **General**, **Profiles**, **AI Assistants**. The tunnel log, which was
a fourth pane, is in the [Status window](#status-window) now.

Rows carry no descriptive text beneath them. A longer explanation sits in the
control's tooltip, or behind a **?** button whose popover shows the same text. State
stays visible: the detected openconnect binary is the field's placeholder, the
Privileged helper row shows its version, and a small line under it says what is
required and installed whenever an action is needed; the MCP server's state is a
status row of its own.

### General

| Row | Notes |
| --- | --- |
| Start up | "Open at login", with **Open Login Items…** (General > Login Items & Extensions) at the row's right. Reads and writes `SMAppService.mainApp` directly rather than storing a bool, so it cannot disagree with the system. Awaiting approval counts as on, and says so in the tooltip. |
| Notifications | "Show notifications" (`general.notificationsEnabled`, on by default; off, the app posts no banners), with **Open Notifications…** (Notifications > AnywayConnect). Banners go through `UNUserNotificationCenter`, which asks once on the first one. |
| Updates | "Check for updates automatically", on by default. It is Sparkle's own setting, kept in the app's defaults rather than the config file. **Check Now** beside it checks at once, like the menu's Check for Updates…, and is greyed out while a check is already running. In a build that does not update, the checkbox is disabled and Check Now is absent. See [In-app updates](#in-app-updates). |
| Active profile | |
| Menu bar | "Show endpoint name in the menu bar" — the same value the menu's toggle writes. "Show public IP in the menu", on by default. The "?" button beside it opens a popover (same text as its tooltip) saying it asks Cloudflare (1.1.1.1); see [Public IP](#public-ip). |
| Auto-reconnect | Enable, plus max retries and delay in seconds. |
| openconnect binary | Blank means automatic; the placeholder (and the tooltip) shows the path found, "Automatic: /opt/homebrew/bin/openconnect". |
| Authorization / Method | Which privileged backend to use. The **?** beside it explains the selected method and says which path connects will take. The daemon option is disabled in a build that has no Developer ID. |
| Privileged helper | A two-step status: is it installed, and has macOS been told to allow it. Install / Remove, plus **Open Login Items…** on the Authorization row (General > Login Items & Extensions) When all is well the installed protocol version follows the word in small grey type ("Installed  v4"). When something needs doing, one small line under the row says what is required, what is installed and why: "Protocol: required v4 · installed v4, older build", "… installed v3, older version", "… · support files changed", "… installed none", "… unknown until approved", "… no reply from daemon" (orange for a fault, grey for a next step). For the root helper it says what Update, Repair or Install will do. With nothing to say the line is collapsed, so no empty row is left under the helper; when it appears the window grows by that line. The full detail is the status's tooltip in every state. |

The helper status is deliberately two lights rather than one, because
registration and approval fail independently and the remedies differ. "Open
Login Items…" stays visible in every state: macOS can switch a background item
off without telling the app, so the route to the toggle must not depend on the
app having noticed.

The Method **?** (popover and tooltip) also says which path connects will actually
take — the privileged daemon, the root helper, or an interactive `sudo` prompt — so the
effect of installing (or not) is visible rather than implied. MCP `get_status` reports the same path from
the same function.

### Profiles

Per profile: name, and a table of endpoints. Per endpoint: label, host, protocol
(`anyconnect`, `nc`, `gp`, `pulse`, `f5`, `fortinet`, `array`), auth group,
posture/CSD handling, favourite, and LAN bypass settings.

Endpoints can be added by hand, discovered with **Auto-detect…**, or brought in
with **Import from File…** (Cisco AnyConnect / Secure Client profile XML; other
formats are not parsed, and the app says so rather than failing quietly).

The detail side has three inner tabs: **Gateway**, **Routing** and **Proxy** (see
[Local VPN proxy](#local-vpn-proxy)). The pane fills the window's height: making the
window taller makes the profile list, the Gateway tab's endpoint table, the Routing
tab's list and the Proxy tab's rule list taller. The auth group's
note is the field's tooltip, and the favourite star's is the ★ column header's.

The **Routing** tab has three rows: **Split tunnel:** (Exclude / Include, a **?**
describing both modes and saying that apps using the Local VPN proxy follow the Proxy
tab's rules instead, and at the line's right a notice when there is something to
say: an orange warning icon and a short title, **Reconnect required**, **Not applied**
or **Update required**, with the reason as its tooltip and in a popover on click),
**Local network:** (**Always direct**, see [LAN bypass](#lan-bypass)), the list,
labelled **Exclude:** or **Include:** after the mode, with + and − and a **?** for
the entry syntax. Each list row shows its own status icon (see
[Per-entry status](#per-entry-status)). The [Status window](#status-window) is
opened from the menu.

Removing an entry while connected with that profile, when the entry is applied: the
row stays, dimmed, with a spinner and the tooltip "Removing from the connected VPN…",
until the live update has finished, and then goes. If the update is refused (and not
being retried) or can't go live, the row comes back with a failed or reconnect icon
saying it is still routed and why; removing it again dismisses it. Disconnected, or
for an entry that wasn't applied, the row goes at once as before.
Clearing an entry's text is the same as removing it with −, so an emptied row never
keeps routing; a new row left blank is simply dropped.
A fresh install ships **zero** profiles and writes no config file until you
change something. An earlier version seeded an "Example" profile pointing at
`vpn.example.com`, which was worse than nothing — useless, and undeletable while
the pane insisted on keeping at least one profile.

### AI Assistants

| Part | Notes |
| --- | --- |
| MCP server | **Enable**, off by default (`general.mcpEnabled`; this checkbox writes only that value), with a **?** whose popover explains the rest: what it lets AI assistants do, local only (a socket on this Mac, nothing listening on the network), the three levels the first-use prompt offers and the prompt for a call outside the level, that the list shows each app's level with Custom… for tools one by one, that the list is a consent record which does not stop software already running as you, and that turning it off removes the socket and keeps the levels. |
| Status | A dot and a word, as General's Privileged helper: Running (green), Off, Couldn't start with its reason ("Couldn't start: address already in use", orange), or Unavailable in this build; the detail is the tooltip. **Show Config…** sits at the row's right. |
| Show Config… | Opens a sheet on the Settings window. **Client:** chooses Kiro, Claude Desktop, Claude Code, Cursor, VS Code or Codex CLI; a grey line says where the snippet goes (a file path, or "Run in Terminal"); a read-only, selectable monospaced code area shows the snippet with this bundle's `Contents/MacOS/anyway-mcp`; **Copy** puts exactly that text on the clipboard as a plain string and reads "Copied" for 1.5 s; **Done** (Return or Escape) closes it. The last client is remembered in the app's defaults (`MCPConfigLastClient`), not `config.json`; the default is Kiro. Disabled, with a tooltip, when the helper is missing or the app is running translocated. |
| Apps | Every app that has asked, newest first: **App** (its name, with the identity beneath in small grey type: `<team> · <signing identifier>`, `no team · <identifier>`, or "unsigned, identified by path"; the tooltip adds the executable's full path; at least 120 pt and takes the rest), **Access** (180 pt: a small popup per row, see below) and **Date** (64 pt, a short date with a two-digit year; the date and time are its tooltip). "No apps have asked yet." when empty. |
| Access | Each row's popup: **Not allowed**, **Read only**, **Read and change settings**, **Full control**, a separator, then **Custom…** (titled **Custom** when the app is on Custom; the popup's tooltip lists the tools the app may use). The row's context menu has the same five levels (the current one checked) and, after a separator, **Remove**. The change is stored in place (`MCPHostApprovals.setAccess`: same key, same signature requirement or path, the new access and today's date), the list re-sorts with the selection following the app, and the next tool call from that app gets the new level; nothing restarts. A change that allows nothing new (the new set of tools is within the old one) applies at once. A change that allows more first shows a sheet, "Change “Kiro” to Full control?", with what that level allows and the facts the first-use prompt shows: the identity line, the path, the interpreter warning when it applies, and for a signed app "Only this signature is allowed". **Cancel** is the default button (Return) and **Change** has no key equivalent, so a stray keystroke never grants; Cancel puts the popup back, and the change is applied only if the record still has the identity and access it had when the sheet opened. |
| Custom… | A sheet, "Tools “Kiro” may use", with the identity line, then three groups, **Read**, **Change settings** and **Control**, with one checkbox per tool (titled with the tool's title, the tool name as tooltip), starting from what the app may use now. **Cancel** (Return, also Escape) and **Save** (no key). Save stores Custom with the checked tools, keeping any tool names this build does not know; the sheet is the confirmation, with the same "record unchanged" check. Choosing Custom… on a Custom app reopens the sheet. |
| Remove, Remove All | Right-aligned under the list. **Remove** forgets the selected app; **Remove All** forgets every answer, with no confirmation (undoing it costs one prompt per app). Removing means "ask again next time". If the file cannot be written, the change holds for this run and a red hint beside the buttons says "Couldn't save the list: …". |

The pane uses General's layout and width: the same right-aligned label column (sized to
General's widest label), one 400 pt control column, and no paragraphs of text.
Everything shown comes from the store file, so it is treated as untrusted text: line
breaks, control and bidi characters are flattened and each value is clipped. In an
ad-hoc build the checkbox, Show Config…, the Access popups, Remove and Remove All are
disabled and the list says why. See [Approval](#approval-which-apps-may-use-it).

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

## Status window

**Status…** in the menu (always there, above Settings…; ⌘I while the menu is open)
opens a window titled "Status". It is resizable; ⌘W, Escape and ⌘. close it (⌘W comes
from the hidden main menu's File ▸ Close, which closes Settings too).
Four tabs fill the window, so the layout stays put whatever the connection shows and
each table takes the whole height. The last one used is remembered, on purpose, so
someone checking Logs or Routes repeatedly reopens on it (`StatusLastTab` in the
app's defaults; Overview the first time):
- **Overview**: a short form in the Settings style: Connection, Profile, Tunnel, VPN
  DNS, Routing, Local proxy and the public IP (**Public IP**, or **Public IP (direct)**
  and **Public IP (VPN)** with split routing, as in the menu), each shown only when it
  has a value. While connected, a **Reconnect** button at the right of the
  Connection row does what the menu's Reconnect does, under the same rules.

- **Routes**: the routes your settings put in place, with Destination, Path (VPN or
  Direct), Owner and State. Owners are a list entry as you wrote it (a domain's
  `/32` reads, for example, "*.honda-sdv.com (portal.honda-sdv.com)": the entry and
  the name looked up, then "+N more", with every name in the tooltip), an Exclude
  host name (its connect-time lookup), "Server", "VPN DNS", "VPN gateway", "Local
  network", and the utun's scoped default: "Scoped default" in Include mode (held for
  every session) or "Local proxy (scoped)" in Exclude mode; a route two of them asked for (a list network
  the server also pushes, two host names on one address) is one row naming both. State is "In place" when the system routing
  table (`netstat -rn -f inet`) has the route on the expected path and "Missing"
  otherwise. **Added** is when the route went in: a listed domain's `/32` when its
  first answer was routed, a list entry when the route owner installed it, and the
  session start for the server's routes, the VPN DNS and gateway routes and the scoped
  default. A route the owner adopted after a restart keeps its recorded time; one an
  older owner left without a time shows the adopt time, and the tooltip says so.
  **Last answer**, for a listed domain's routes only, is the last DNS answer that
  confirmed the address (kept in memory, so it starts again after an owner restart).
  Both show today's times as HH:mm:ss, older ones with the date, and the year too
  when it isn't the current one ("Dec 31 2025 23:55:00"); the tooltip has
  the full date and time and where the time comes from. A route nobody recorded (the
  local network, and without a current route owner the "Listed domain" rows) shows
  "—", with the reason, and Update named where an older route owner is the reason.
  Click **Owner**, **Added** or **Last answer** to sort by it (again to reverse; rows
  without a time stay last).
- **Server Routes**: what the server pushed and what the mode did with it (see
  [Server Routes](#server-routes)), with **Copy**.
- **Logs**: a sidebar picks the file, with the log beside it and
  **Refresh** and **Open in Console** below (which opens the picked file, and beeps
  instead when it does not exist yet). The sidebar is styled as Settings' profile
  list: a plain bordered list with 22 pt rows. It has a heading per log type, in small
  secondary text, which can't be picked, and that type's sessions indented under it;
  nothing collapses. The pick is remembered
  (`StatusLastLogType`, `StatusLastLogSession`), as the tab is; the older single choice
  carries over.
  - **Groups**: **Connection** (the default) and **Privileged helper**. Both keep one file
    per session: the current file, which holds the current session or the last one
    while disconnected, plus `.1` and `.2`, the two sessions before.
    - Connection: `~/.config/anyway-connect/state/openconnect.log`, written by the app,
      openconnect, the route wrapper and the DNS forwarder. The app rotates it at the
      start of each connect, where it used to clear it: by renaming (`.1` → `.2`, the
      current file → `.1`), then a new empty file with the old one's mode. Its first
      line is a header with the start time, mode and endpoint, for example
      `[anyway] session start 2026-12-28T17:42:10Z mode=include endpoint=vpn.example.com name=Office`.
      If it can't rotate (a symlink at the path, say), the session starts in an empty
      file as before, and a line says why.
    - Privileged helper: `/var/log/anyway-connect-helper.log`, the daemon's own log
      (root:wheel 0644). The daemon rotates it at the start of each tunnel session; the
      current file also holds what the daemon logged outside a session since then
      ("listening on", refusals). These files are read through their last 1 MiB only
      and never written by the app.
  - **Sessions**: every session by its start, newest first, with the year when it isn't
    this one: for example "Dec 30 03:16 (Current)", then "Dec 29 02:42". The row's
    tooltip has the full start time and, for Connection, the endpoint
    ("Started … · Singapore, SG"), which keeps the sidebar narrow. The start
    is the Connection header or the helper's first "tunnel started" line; else the
    file's first timestamped line; else, for the sessions before, the file's
    modification time. A current file with neither reads "Current". While the window is open the pick follows the session:
    Current stays on the newest file, and a session before is found again by its start
    after a connect rotates the files (now as `.2`). A picked session whose file is
    gone, or rotated out, falls back to Current.

Empty states: "Not connected." on Routes and Server Routes, "(no log yet — connect to
generate output)" on Connection's Current, "(no previous connection session)" on its
others, "(no privileged helper log)", "(no previous helper session)" and "(the
privileged helper log is empty)" on the helper views. While a connect runs, Connection reads "Working…", as the
menu does. The window refreshes every 2 s while it is open, reading the routes and the
session's files again on each refresh, and stops when it closes.

Everything comes from files the app can read without privileges: the root-written
`session`, `server-routes`, `dnsroute.ack`, `dnsroute.pid` and `routes.view` in
`/var/run/anyway-connect` (all 0644), the app's own record of the applied list
(`split-live.json`), the log's `pre-route` lines, and the kernel routing table. The
route owner's ledger (`routes.ledger`) stays root-only (0600); the owner writes
`routes.view` beside it with only each destination, its owners (`static`,
`domain:<listed domain>`, …), the names whose answers produced it, and a `time`
line per route (when it was added, and for a domain route the last answer that
confirmed it). It is 0644, so
every account on this Mac can read it: the destinations, the listed domains, the
names this user looked up under them, and when. The names and Last answer are kept in
memory, so after an owner restart a route lists none until it is answered again; the
added times are also in the ledger (`added <dest> <seconds> recorded|adopted` lines,
which an older owner skips as bad lines), so they survive a restart. Replies that
change the view are written together, at most once a second, so busy DNS doesn't
rewrite it per query. An app older than the `time` lines skips them; this app reads a
view without them as having no times.
A forwarder older than this view writes none: its domain `/32`s show as "Listed
domain", and a domain entry is never shown as "Not routed yet".

A domain entry (`x`, `*.x` or `.x`) on the Routing tab is active once the owner holds
a route for it, from the name itself or any name under it; its tooltip gives the
route count and up to three of those names. "Not routed yet" means no answer for the
domain or a name under it has produced a route. A wildcard's apex often has no
address of its own, so the connect-time lookup of it finding nothing doesn't count.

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
The bundle also holds `openconnect.log` with its `.1` and `.2`, copied **before any
probe runs** because they rotate on every connect, and `/var/log/anyway-connect-helper.log`
with its `.1` and `.2`, the only logs here that survive a reboot. Those two are the app's own logs and
name your endpoints, so glance over them before attaching the bundle anywhere
public.

Two findings it reports and explicitly attributes elsewhere, because anyone
hunting a VPN problem will otherwise suspect this app: the root-owned
`/etc/resolver/` files that pin corporate domains to VPN-only resolvers, and the
IP literals sitting in the Wi-Fi service's `SearchDomains`. Neither is written
by this app, which makes no `networksetup -setdnsservers` or `-setsearchdomains`
call at all.

## LAN bypass

**Local network: Always direct** keeps your own subnet reachable while connected, and
additional routes can be listed under "Exclude". Exception routes are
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
form, and disconnect withdraws both. Since protocol 1 of the route wrapper these
routes are added and deleted by the session's route owner, `anyway-dnsroute` (see
[Domain routing](#domain-routing-anyway-dnsroute)), with the same rules.

This section describes Exclude mode, the default. "Exclude" is the Exclude list;
Include mode and its own list are described next. **Always direct** is shown in
both modes because it is one setting the wrapper applies in both; in Include mode it
matters only when an Include entry covers the LAN (see "Include mode and the LAN"
below). Its **?** says which, for the selected mode. It applies at the next connect.

## Split tunnel modes

Each profile has a mode, chosen in **Settings ▸ Profiles ▸ Routing ▸ Split tunnel**:

- **Exclude** (the default): everything goes through the VPN except the list,
  which goes direct. This is the behaviour of every earlier version.
- **Include**: everything goes direct, and only the list goes through the VPN.

Each mode has its own list, and the table shows the active mode's: "Exclude:"
(`lanAccess.manualExceptionRoutes`, the same key as before) or "Include:"
(`lanAccess.includeRoutes`). Switching modes does not touch the other list. A
config written before the modes existed has neither `splitMode` nor `includeRoutes`
and decodes as Exclude, an empty Include list and the proxy off. An unknown
`splitMode` also decodes as Exclude, the full-tunnel direction.

### List entries

- An IPv4 address (`10.1.2.3`, routed as a `/32`) or CIDR (`10.0.0.0/8`; host bits
  are cleared, so `10.0.0.5/24` becomes `10.0.0.0/24`). IPv6 entries are rejected.
- A domain. `corp.example`, `*.corp.example` and `.corp.example` all mean the
  domain **and all its subdomains**. A `*` anywhere else is rejected, and so are
  regexes. Non-ASCII names must be entered in their `xn--` form.
- At most 512 entries per list and 256 domains. Settings beeps and reverts an
  invalid entry. A hand-edited invalid entry is skipped at connect and logged as
  `skipped invalid entry`; earlier versions refused the whole tunnel over it.

Static entries are installed by the session's route owner, `anyway-dnsroute`, not by
`vpnc-script`: `route-wrapper.sh` hands it the whole list in `dnsroute.conf` after
`vpnc-script` has run, and the owner records every route it adds in a root-only
ledger (`/var/run/anyway-connect/routes.ledger`), so disconnect deletes exactly
those. openconnect hands the connect-time environment to `reconnect` and
`disconnect` too, so those two take the user lists from the wrapper's record of the
list last handed over (`split.state`) instead, which is what lets a list edited while
connected survive a reconnect (see [Live changes while
connected](#live-changes-while-connected)). User entries win on conflict: in Exclude
mode a server include that lies wholly inside one of your excludes is dropped. With
no user entries, Exclude mode hands `vpnc-script` exactly what the server sent.

In Include mode the wrapper builds `vpnc-script`'s include list from the server's
includes (minus its `0.0.0.0/0`) and a `/32` for each VPN DNS server, drops the
server's excludes, and sets `CISCO_IPV6_SPLIT_INC` explicitly so IPv6 is not sent
into the tunnel. Your entries are not in that list: the route owner adds each one as
`route add -net X -interface utunN` (a `/32` as `-host`), the same form it uses for a
domain's answers, so an address moving between your list and a listed domain needs
no route command, and the form does not depend on the tunnel address, which can
change on a reconnect. An entry equal to a server include or a VPN DNS `/32` is left
to `vpnc-script`. It also hides the VPN DNS from `vpnc-script`, so your normal
connection's DNS stays the system resolver and no `networksetup` call is made. One
consequence: Include mode publishes no resolver for the VPN's own domain. A name is
looked up through the VPN DNS only when its domain is in the list, so **to reach
internal names, list their domain**. The Status window's Server Routes tab shows the
domain the server pushed.

**Include mode and the LAN.** Include entries inside your LAN are not filtered. An
entry broader than the LAN loses to the LAN's on-link route by longest-prefix match,
so the LAN stays direct (**Always direct** keeps it so: the route owner keeps the
LAN's on-link route, which makes the box a safeguard in Include mode rather than what
makes it work). An entry equal to the LAN
fails with "File exists" and leaves the LAN on-link. An entry inside the LAN sends
those neighbours through the VPN, because that is what was listed.

### Domain routing: `anyway-dnsroute`

Domain entries are routed by the IPs their names resolve to while you are connected.
A small root-run process, `anyway-dnsroute`, does this, and it is also the session's
**route owner**: the only writer of every user-list route (your static entries, the
LAN kept on-link, the utun's scoped default, and the domains' answers).
The wrapper starts it on every connect, with or without domains, and it runs until
disconnect. Its DNS listener and resolver entry exist only while domains are listed;
if they can't be set up the routes are still applied and the session reports domain
routing as failed.

- **One ledger.** Every route the owner adds is first written to
  `/var/run/anyway-connect/routes.ledger` (root-only, `anyway-ledger 1`), one line
  per destination naming its form and its owners (`static`, `lan`, `proxy`,
  `egress`, `domain:<name>`). A destination owned twice, say a listed domain's answer that is
  also a static entry, is one entry with two owners, so removing either one leaves
  the route in place. Routes it finds already in the table and didn't add are never
  recorded and never deleted, and the LAN's on-link route is never deleted by anyone.
- **Hand-over.** The wrapper writes the whole desired list into `dnsroute.conf`
  (version 2, root-only) with a fresh token, then sends SIGHUP to the running owner
  or starts one. The owner answers in `dnsroute.ack` with the same token: `accepted`
  once it has read the conf, then `ok`, `refused` or `stopping`, its DNS state, and
  how many routes it holds. The owner compares the list with its ledger and runs only
  the difference: removes first, then changed routes, then additions.
- **Disconnect.** The wrapper sends SIGTERM before `vpnc-script` runs and waits at
  most 3 s. The owner deletes exactly the routes in its ledger (the proxy's scoped
  default while the `utun` still exists) and removes the ledger. What doesn't fit in
  the 3 s finishes in the owner on its own. It also watches openconnect's pid, so a
  tunnel that dies without a disconnect is cleaned up too.
- **Crashes.** The kernel routes and the ledger survive an owner that dies; the
  resolver entry doesn't, so listed domains fall back to the normal resolver until it
  is back. The next live update or reconnect starts it again, and the app does not
  wait for either: while connected, its status poll checks `dnsroute.pid`, and when
  a session that started with a route owner has lost it, the app sends one live
  update with the unchanged list, which makes the wrapper start the owner. That
  resend happens once per loss and again only after the owner has been seen running,
  so a crash loop is not chased. A starting owner whose ledger names the same session
  adopts every route without a command (`adopted N routes from …routes.ledger`), and
  one whose ledger names another session deletes exactly what it lists first. A disconnect
  that finds no owner but a ledger starts one just to sweep it, and the next connect
  sweeps whatever is still left.

- **Scope.** It publishes a supplemental resolver entry for the listed domains only
  (`SupplementalMatchDomains`, order 100, pointing at `127.0.0.1:53`, or `:53530`
  when 53 is taken). Other names never reach it. Its listeners bind `127.0.0.1`
  only. The entry is a temporary dynamic-store value, so it disappears with the
  process.
- **Lookup order.** Include mode asks the VPN DNS first, then your normal DNS.
  Exclude mode asks your normal DNS first, then the VPN DNS. It moves to the next
  server on a timeout, SERVFAIL, REFUSED, NXDOMAIN or an empty answer. It never
  returns REFUSED, because mDNSResponder does not retry another server after one.
- **Route before reply.** For a listed name, a `/32` for every A record is installed
  before the answer is sent: through the tunnel in Include mode, via the physical
  gateway (plain plus `-ifscope` twin) in Exclude mode. Routes last for the session,
  up to 2000. Every route is recorded in the ledger before it is added, and only
  recorded routes are ever deleted. Addresses in the LAN, the tunnel's subnet, the
  VPN DNS servers and the VPN gateway are never routed.
- **CNAME chains.** mDNSResponder follows a CNAME by asking for the target's own
  name, through the resolver that matches the target, and a CDN target such as
  `e1234.a.akamaiedge.net` matches no listed domain. So for a listed name whose
  answer contains a CNAME, the forwarder returns only the final A or AAAA records, as
  records of the listed name, with the shortest TTL on the chain, and routes exactly
  those addresses. An empty or NXDOMAIN answer comes back without the CNAME. Replies
  without a CNAME, and every unlisted name, pass unchanged. A rebuilt reply is
  unsigned (no RRSIG, AD clear), which only matters to a DNSSEC-validating client.
  Other record types (TXT, MX, CNAME itself) asked for a name whose answer has a
  CNAME come back empty.
- **IPv6.** In Include mode, while the tunnel has no IPv6, AAAA and HTTPS answers for
  listed names come back empty, so those names are reached over IPv4 through the
  tunnel. IPv6 answers are never routed. Otherwise an HTTPS (type 65) record for a
  listed name is passed only when it is ServiceMode and points at the name itself
  (TargetName `.`), and its `ipv4hint` addresses are routed before the reply; any
  other HTTPS answer comes back empty, and browsers fall back to A and AAAA.

Limits that follow from routing by DNS answer:

- **CDNs and shared IPs.** Routing a name's IP moves every site on that IP. Listing a
  CDN-hosted name in Exclude mode sends other sites on the same CDN addresses
  direct; in Include mode it sends them through the VPN.
- **Caches and open connections.** Publishing the entry alone does not reliably
  flush mDNSResponder's cache, so the route owner flushes it explicitly at connect
  and after every live update that adds a domain: `/usr/bin/killall -HUP
  mDNSResponder` (Apple's documented flush; SIGHUP flushes the cache and does not
  restart mDNSResponder. `launchctl kill` is refused for this system service even
  as root) and `/usr/bin/dscacheutil -flushcache`, run with fixed arguments
  and no shell, at most once per 5 s (a burst of edits flushes once), one log line
  each (`flushed the system DNS cache (…)`). A failed flush is logged and never fails
  the update. It also looks up each such domain's own name on both the VPN and the
  physical DNS and routes every address either gives, before the update is
  confirmed, so an address an app cached from the physical DNS before the domain was
  listed is routed too (see "Added entries" below). Apps with their own DNS cache
  (Chrome keeps one for about a minute, the JVM longer) still use what they hold,
  and connections opened before the change keep their path until they are closed. A
  CNAME cached by an older forwarder build goes when the new one starts and
  republishes its entry.
- **`/etc/resolver` files.** A file for the same domain, or for a subdomain of it,
  wins over the forwarder's entry, so those names get no route. Settings shows
  "⚠ *domain* is handled by /etc/resolver/*file*, so it isn't routed by name", and
  every overlap is logged at connect.
- **No regex or IPv6 entries,** as above.

**Host names already in an Exclude list.** Before this change an Exclude entry
like `zoom.us` was looked up once at connect and its addresses bypassed the VPN.
That snapshot still happens, so no existing route is lost. Once the privileged
files are updated, the same entry also goes to the forwarder, which is an
intentional change in what it covers:

- it now covers subdomains too (`zoom.us` also bypasses `*.zoom.us`);
- a supplemental resolver entry for `zoom.us` appears in `scutil --dns`, ahead of
  any entry `vpnc-script` publishes for the same domain;
- lookups for it go to your normal DNS first, so an internal host that shares the
  public name can resolve to the public address where it used to resolve through the
  VPN.

Remove the entry, or replace it with the addresses you need, to keep the earlier
behaviour exactly. Configs with only IPv4 entries are unaffected.

### Live changes while connected

Editing the connected profile's list in **Settings ▸ Profiles ▸ Routing**, or through
the MCP [routing tools](#routing-tools), applies to the running tunnel, in both modes: adding or removing IPv4 addresses, CIDRs, domains
and host names, and switching the Local VPN proxy on or off. The app waits 1 s after
the last saved change, then sends one update, only when the routes, domains or proxy
setting differ from what was last applied. One update runs at a time; a change saved
during one is looked at when it finishes. A connect that completes also checks once,
so an edit made while connecting is not lost. An update that ran into a reconnect, a
disconnect or another update, or that the route owner didn't confirm, is tried once
more 5 s later. Each row of the Routing tab's list shows whether it is applied (see
[Per-entry status](#per-entry-status)); an added domain's tooltip goes on:
"Connections already open keep their current path. If a site still goes direct,
reload the page. In Chrome, also use Flush socket pools in
chrome://net-internals/#sockets and Clear host cache in chrome://net-internals/#dns."
Chrome keeps its own host cache and open sockets, so without both it can keep using
an old connection or address for a host that was just routed.

Not live, with the reason on the Split tunnel line's notice (Reconnect required, Not
applied or Update required; the reason is its tooltip, or click it for a popover) and
a reconnect icon on each row the VPN doesn't have yet:

- **Switching mode** (Exclude ⇄ Include): "Connected in Exclude mode. Switching to
  Include takes effect when you reconnect." (or the reverse). It changes the default
  route and the DNS setup `vpnc-script` owns. Nothing is sent, and the session keeps
  its own mode's list live; switching back resumes live updates.
- **Local network: Always direct** applies on the next connect: the wrapper sets the
  local subnet up at connect, and an update keeps the session's value. Changing it while
  connected shows Reconnect required ("Local network: Always direct was turned on after
  connecting; it takes effect when you reconnect."), alone or after the other notice.
  The session's record keeps the value it connected with (`localNetwork` in
  `split-live.json`); a session started by an earlier build has none, and says nothing.
- **Outdated privileged files:** "Click Update in Settings ▸ General to apply them live."
- **No daemon or root helper:** interactive sudo has no live path, so changes wait for
  a reconnect.
- **A session started by an earlier build:** "This session started before live
  updates; changes take effect when you reconnect."
- **A failed update:** "Couldn't apply the change to the running VPN: *reason*. It
  takes effect when you reconnect." (with "Retrying in 5 s." when it is retried). It is
  on the badge as well as on the rows the VPN lacks, because a refused removal or Local
  proxy toggle leaves no such row while the old route stays in place. The tunnel is never taken down by an update.

What an update does, run as `route-wrapper.sh` with `reason=update` through the
daemon (or the root helper when the daemon does not answer):

The wrapper runs no route command for your lists. It records the new list in
`split.state`, hands it to the route owner in `dnsroute.conf` with SIGHUP (starting
the owner if it is not running), and waits up to 5 s for `accepted` and 25 s for the
owner's answer.

- **Removed entries.** The owner deletes each removed static route the way
  disconnect does. A removed domain's `/32`s are deleted, unless a static entry still
  owns one, and the resolver entry is republished without it. Deleting the `/32`
  also cuts connections already open to it, so a removal takes effect at once. When no domains remain the DNS listener and resolver entry
  go, but the owner keeps running and keeps your static routes.
- **Added entries.** Static routes are installed at once. For a new domain the
  owner looks up the domain's own name (type A; IPv6 is never routed) on every VPN
  DNS and physical DNS server in parallel, at most 1 s per server and about 2 s in
  all, and routes the union of the answers as owner `domain:<name>` before it
  confirms the update: into the tunnel in Include mode, out the physical gateway in
  Exclude mode, with the same guards, cap and CNAME flattening as the forwarder's
  answers (`pre-route github.com: 3 addresses from 3 of 4 servers, 3 routes added`).
  Both servers are asked because an app's cached address came from the physical DNS,
  which in Include mode may differ from the VPN's answer. A lookup that fails or
  times out is only logged. Installing stops 1.5 s after the lookups end, so a long
  pasted list is still confirmed in time; an address left over is routed at its
  first query. Then the system DNS cache is flushed, and every later lookup of the
  domain or a name under it is routed as it resolves. Connect does the same for every
  listed domain, with one difference: the VPN DNS cannot answer before the connect
  is confirmed, because openconnect carries no tunnel traffic until the wrapper (its
  vpnc-script) has returned. So at connect only the physical DNS answers, and the
  lookups that got no reply are asked again 1 s, 3 s and 7 s after the confirmation
  (`pre-route (connect retry 1): …`) until they answer. Connections that are already
  open keep their path ("Caches and open connections" above).
- **Host names in Exclude mode.** Nothing is looked up again for a live update. A
  host name listed at connect keeps the addresses it got then for as long as it stays
  listed, and loses them when removed. One added while connected has no such
  snapshot: it is pre-routed like any added domain (its own name looked up on both
  DNS sets and the answers routed before the update is confirmed), and then routed
  by name through the forwarder.
- **An address listed both literally and under a listed domain.** It is one ledger
  entry with both owners. Adding the static entry, removing the domain, or both in
  one save changes only the owners and runs no route command; the route goes only
  when neither owns it any more.
- **Reconnect** uses the live list, from `split.state` (`using the live list (N
  routes, M domains)` in the log), and hands it over with `reason=reconnect`. When
  the physical gateway or interface changed, every gateway route is re-pointed: the
  old one is deleted and the new one added. Unchanged static routes are added again,
  because a Wi-Fi toggle can drop them from the kernel. Domain routes are re-added
  on their next lookup instead. The old LAN's on-link route is left alone and the
  new one added.

Each update logs `[anyway] live update: …` and the wrapper's
`[anyway-route] live update (mode M): routes +A -R, domains +A -R, proxy …` to
`openconnect.log`. The wrapper's exit status is the reason shown on failure: 10 no
live session (or the route owner refused the list as another session's), 11 mode
change needs a reconnect, 12 another update is running, 13 unsafe state directory,
14 interrupted (by a reconnect or disconnect), 15 domain routing isn't running (the
owner applied the routes but DNS forwarding for the listed domains failed), 16 no
physical network path was found (nothing was handed over), 17 the route owner
didn't confirm the change (it isn't running and couldn't be started, or didn't
answer in time; logged as `; route owner did not confirm`). After any of these the
app keeps its record of what is applied unchanged, so its next try sends the same
list again. After a disconnect `update.abort` stays in the state directory until the
next connect, so an update that arrives late is refused rather than recreating
files.

### Per-entry status

While connected on the profile shown, each row of the Routing tab's list has an icon;
its tooltip says why, and VoiceOver reads the kind and the tooltip. Not connected (or
connected on another profile), only the first two kinds show. Highest priority first:

| Icon | Means |
| --- | --- |
| Red ✕ (`xmark.circle.fill`) | Not a valid entry (a hand-edited config); skipped at connect. |
| Orange triangle | A domain handled by a file in `/etc/resolver`, so it isn't routed by name. |
| Red triangle | Failed: the route owner didn't start ("See Status"), domain routing isn't running, the update was refused, or a static route is missing from the system routing table or on the wrong path. |
| Orange ↻ (`arrow.clockwise.circle`) | Not applied to the connected VPN; it takes effect when you reconnect. |
| Clock | Being applied to the connected VPN. While a connect runs, only the profile being connected shows it ("Connecting; applied when the VPN is up."). |
| Dashed circle | A domain no lookup has returned an address for yet; it is routed when something looks it up. |
| Blue merge (`arrow.triangle.merge`) | Active, and overlaps a route the server pushed. |
| Green ✓ | Active: the static route is in place, or the domain is routed as it is looked up (with the number of addresses the lookup at apply time found). |

The per-domain count is the `pre-route` line's from the log (the connect-time lookup
for an Exclude host name), because the exact per-domain count is only in the route
owner's root-only ledger.

The Split tunnel line's orange badge appears when there is something to say: Include
selected with outdated privileged files ("Include mode needs updated privileged files.
Click Update in Settings ▸ General."), Exclude with domains and outdated files
("Domain routing needs updated privileged files; host names are only looked up at
connect time."), the connected VPN can't take the saved settings live, or the last
update failed (the reasons above).

### Gated on current privileged files

Include mode and domain routing need the wrapper, `vpnc-script` and `anyway-dnsroute`
from this version in `/usr/local/libexec/anyway-connect`. An older wrapper would
ignore the mode and silently run a full tunnel, so:

- The app refuses an Include connect **before sign-in** when the installed files do
  not match the bundle: "Include mode needs updated privileged files — click Update in
  Settings ▸ General". The Split tunnel line's badge shows the same warning.
- The daemon and the root helper read the installed wrapper's protocol marker
  (`ANYWAY_WRAPPER_PROTOCOL`). They refuse an Include tunnel when the marker is
  missing (every released wrapper, 1.0.8 and earlier, has none), or when the list has domains and the installed forwarder is
  missing or not root-owned. A daemon refusal is final; the app does not retry
  through sudo.
- Live list updates need marker 1 (the route owner), the XPC protocol 4 and the root
  helper's argument protocol 5 (this version's files). Both backends refuse a live
  update when the installed wrapper has no marker or `anyway-dnsroute` is
  missing, not root-owned or not executable, with or without domains in the list.
  Older files keep connecting; edits then apply on the next connect. After upgrading,
  click **Update** in Settings ▸ General ▸ Privileged helper to get live updates back.
- In Exclude mode the same checks only drop the domains, and the tunnel comes up as
  before: host names are looked up at connect, and the Split tunnel line's badge says
  domain routing needs updated files.

**Downgrading.** An older app still reads the Exclude list and LAN setting from the
same keys and connects as Exclude. Its next save re-encodes its own model, which
drops `splitMode`, `includeRoutes` and `localProxy` from the file. The Include list
is then gone, and upgrading again starts in Exclude mode with an empty Include list.

### Server Routes

Each connect logs one line to `openconnect.log` summarising what the server pushed
and what the mode did with it, for example:

```
server routes: full tunnel, 108 IPv4 excludes, 0 IPv4 includes, 0 IPv6; DNS 172.17.192.154 172.17.193.64; domain amazon.com; mode include: kept 0 server includes, dropped 108 excludes, added 3 of yours and 2 DNS routes
```

The full list goes to `/var/run/anyway-connect/server-routes`, removed on
disconnect. The [Status window](#status-window)'s **Server Routes** tab shows it
read-only, with Direction ("VPN" or "Direct", the words of the Routes tab's Path
column), Range and Applied columns ("Yes", "No — Include mode", "No — overridden by
your list"), and **Copy**. It works in any mode; with no tunnel up it says "Not
connected.".

While connected in Include mode the menu also shows "Split tunnel: Include". If the
route owner couldn't start or confirm the session (for example an Exclude connect
with no physical gateway), none of the list is applied and the menu shows "Your
routing list isn't applied — see Status". If only DNS forwarding for listed domains
failed, it shows "Domain routing isn't running — see Status". Either way the app posts
one notification per session and the tunnel stays up.

### Local VPN proxy

Settings ▸ Profiles ▸ **Proxy**. An optional switch, off by default and independent of
the mode: **Local proxy: [ ] Enable on 127.0.0.1: [11080]** with a **?**. The app runs
an unprivileged SOCKS5 proxy on that port (1024–65535, never picked at random; a typed
port outside that range is refused with a beep and the field reverts; a busy port
shows "Port 11080 is in use" rather than moving). It speaks SOCKS5 only: a SOCKS4
client gets SOCKS4's refusal, and anything else, an HTTP GET included, is closed
without an answer. There is no PAC file.

**Every connection follows the profile's proxy rules** (below), whatever app opened it:
curl, git, ssh, browsers. For each CONNECT the proxy takes the host the client sent
(the name, with `socks5h`, or the address) and the first matching rule decides; Default
covers the rest.

- **Proxy.** The outgoing socket is bound with `IP_BOUND_IF` to the VPN's `utun`, and a
  name is looked up on the VPN DNS from a socket bound to the `utun`, falling back to
  the system resolver; the connection itself is still bound to the tunnel. While the
  VPN is down the connection is refused (SOCKS "network unreachable") and never sent
  another way.
- **Direct.** The socket is bound to the physical interface (for example `en0`): the
  interface of the primary network service, or, under a full tunnel where the `utun`
  is primary, the first service in the service order that has a router. A name is
  looked up on that service's own DNS servers, from a socket bound to the same
  interface, never the VPN DNS; the system resolver is used only when it isn't the
  VPN's (the VPN is down, or Include mode) and for a name without a dot, which needs
  the search domains. Loopback addresses are bound to `lo0`. Direct works with the VPN
  up or down. With no physical service, or no route on it, the connection is refused:
  a Direct connection is never sent unbound, so it can't end up in the VPN.
- **Routes for bound sockets.** A bound socket uses the scoped routing table of its
  interface, so it needs a default route there (live check 4).
  - Direct: configd keeps a default route on every network service that has a router.
    In Include mode (and with no VPN) the physical service is primary and its default
    is the system default. Under a full tunnel vpnc-script makes the `utun` service
    primary (`OverridePrimary`), and the physical service keeps its router, so its
    default stays as a scoped route (flag I, for example `default 10.0.1.1 UGScIg en0`).
    The proxy picks only a service with a router, and the kernel refuses a bound socket
    with no route, so no fallback is needed in either mode.
  - Proxy: the `utun` needs its own (`route add -ifscope utunN default -interface
    utunN`). In Include mode the route owner holds one for every session, from connect
    to disconnect, whether the proxy is on or not (ledger owners `egress`, plus `proxy`
    while the proxy is on), so switching the proxy on or off while connected only
    changes the ledger's owners and runs no route command. In Exclude mode, when the
    server's split list leaves the default physical, the proxy's live update adds or
    removes it (owner `proxy`); under a full tunnel the default already goes through
    the `utun`. The route never changes the system default, and the owner deletes it
    on disconnect, while the utun still exists. A session started by older support
    files may lack it in Include mode; the Status row then reads "The VPN has no scoped
    default route. Reconnect to route all destinations." with an orange dot, the same
    text as its tooltip.
- **Log.** One line per connection at most, in the connection log:
  `[anyway-proxy] <host> → VPN (rule 2, utun10)`, `→ Direct (default, en0)`,
  `→ Direct (plain name, en0)` or `→ VPN (default, VPN down, refused)`. The same line
  is written once a minute at most, and no more than 30 lines a minute; the next line
  written says how many were left out.

The tab, top to bottom:

| Row | Notes |
| --- | --- |
| Local proxy | The switch and the port. The **?** says any app on this Mac can connect, each connection follows the rules (Proxy through the VPN, Direct over the normal connection), Proxy connections are refused while the VPN is down and Direct ones still work, and the rules work the same in Exclude and Include mode. |
| Status | A dot and "Off", "Port N is in use" or "Listening on 127.0.0.1:N · VPN connected / VPN down", refreshed by the app's poll while Settings is shown. **Show Config…** sits at the row's right, as on AI Assistants. |
| Rules | The rule table and + − ↑ ↓ **?** under it. |

**Rules.** Each profile has its own ordered list, independent of the Exclude/Include
lists (`lanAccess.localProxy.rules`, each `{"pattern", "action"}`, and
`lanAccess.localProxy.defaultAction`). For apps that use the proxy these rules decide
instead of the Routing tab. The table has the columns **Pattern** (editable; the same
syntax as the routing lists: an IPv4 address, an IPv4 network such as 10.0.0.0/8, or a
domain, which covers its subdomains in any of the forms `x`, `*.x` and `.x`),
**Action** (a pop-up: **Proxy** through the VPN, or **Direct**) and an icon column,
where an invalid pattern shows the red xmark with the reason as its tooltip, as in the
Routing list. **Default**, with only its own Action pop-up, covers everything no rule
matches. It is pinned under the table, outside the scrolling rules, so it stays in
view however many rules there are; it can't be edited, removed, moved, dragged or
selected, and every drop lands above it.

- **+** adds a blank rule above Default and starts editing it. Its action is the
  opposite of Default's, since a rule equal to Default would do nothing. Typed text is
  trimmed; an invalid pattern is refused with a beep and the row keeps what it had; a
  row left blank is dropped, and clearing a saved rule's text removes the rule, so it
  stops matching at once. Blank rows are never saved. At most 512 rules.
- **−** removes the selected rule; **↑** and **↓**, or dragging a row, reorder the rules
  above Default.
- **First match wins**, top to bottom, then Default, so the order matters. A network
  rule matches only a host the app sent as an address: the proxy never looks a name up
  to decide. Names without a dot and `localhost` always go direct. Invalid rules are
  skipped.
- **Proxy fails closed**, for a rule and for a Default of Proxy: while the VPN is down
  those connections are refused, and while the proxy is off or its port is taken the
  apps set to it can't connect at all. Nothing meant for the VPN leaks outside it.
- **Live.** Each edit is saved at once, and the next connection follows it.
  Connections already open keep their way. The proxy doesn't restart and the tunnel
  isn't touched: the rules aren't part of the routing state, so no live update or
  reconnect is needed. MCP clients edit the same list with the
  [proxy rule tools](#proxy-rule-tools); the tab picks their changes up.
- The (?) under the list says these rules decide instead of the Routing tab for apps
  that use the proxy, what Proxy, Direct and Default do, that the order matters, the
  entry syntax, the address-only networks, plain names and localhost, and that regular
  expressions and URL wildcards aren't supported. Both are possible later additions,
  as is a per-rule fallback.
- The Routing tab's Split tunnel (?) ends with "Apps that use the Local VPN proxy
  follow the Proxy tab's rules instead."
- **Separate on purpose.** The routing lists and the proxy rules are not one list.
  The routing lists become kernel routes, where the longest matching prefix wins and
  domains are routed as they resolve; the proxy rules are an ordered list matched
  against the host name an app asks for, where the first match wins. One list can't
  mean both.

**Migration.** `lanAccess.localProxy.rulesVersion` (currently 1) marks the rules
format. A profile saved before the rules existed (no `rulesVersion`, no `localProxy`
or no `lanAccess`) gets rules once, on load, so the proxy decides as its routing list
did:

| Saved mode | Rules | Default |
| --- | --- | --- |
| Include | each Include entry → Proxy | Direct |
| Exclude (or absent, or unknown) | each Exclude entry → Direct | Proxy |
| a v1 config file | each exception → Direct | Proxy |
| `rulesVersion` 1 or higher | as stored | as stored |
| a new profile | none | Direct |

Entries are trimmed, blank ones skipped, invalid ones kept as typed (shown with the
icon, skipped by the proxy), the order kept, and the list cut at 512. After that the
rules are their own: a later edit to the routing lists never changes them. An older
app drops the three keys when it saves; the next upgrade then migrates again from the
lists.

**Show Config…: the address and the examples.** It opens a sheet on the Settings window in two sections. The first has the **SOCKS5 proxy** address (`127.0.0.1:<port>`) in monospace with its own small **Copy**, which reads "Copied" for 1.5 s. A separator, then the examples, laid out as AI Assistants' Show Config… (which has the examples section only): **Use with:** chooses a tool, a grey line says where the example goes, and the example for the configured port is in a read-only, selectable monospaced code area. **Copy** puts exactly that text on the clipboard as plain text and reads "Copied" for 1.5 s; **Done** (Return or Escape) closes it. The last tool is remembered in the app's defaults (`LocalProxyLastClient`, apart from MCP's `MCPConfigLastClient`), not `config.json`; the default is the first entry, ZeroOmega / SwitchyOmega, an earlier build's saved `chrome` is read as it, and the removed `system` entry opens the default. The tools are grouped by how they are set up: browsers first, then, after a separator, the command line. `<host>` stands for the host to reach.

| Tool | Where it goes | Example |
| --- | --- | --- |
| ZeroOmega / SwitchyOmega | Chrome, Edge or Firefox: the extension's Options page | steps for a SOCKS5 Proxy Profile at 127.0.0.1:<port>; the Proxy tab's rules decide what goes through the VPN |
| Firefox (built-in) | Settings ▸ General ▸ Network Settings | manual SOCKS v5 with "Proxy DNS when using SOCKS v5" |
| Shell environment | Run in Terminal, or add to ~/.zshrc | `ALL_PROXY`, `https_proxy` and `http_proxy` set to `socks5h://127.0.0.1:<port>`, `no_proxy` for loopback; read by curl, git and other libcurl tools, which then fail while the proxy is off; tools that ignore them go direct, and some (Python requests, pip without PySocks) read `https_proxy` and fail on `socks5h://` |
| Git | Run in Terminal | `git config --global http.proxy socks5h://…`, or `http.https://<host>/.proxy` for one host |
| SSH | ~/.ssh/config, or Terminal | a `Host <host>` block with `ProxyCommand nc -X 5 -x 127.0.0.1:<port> %h %p`, and the same as a one-off `ssh -o` |
| curl | Run in Terminal | `--socks5-hostname 127.0.0.1:<port>`, or `-x socks5h://…` |

**Exposure.** The proxy listens on loopback only and has no authentication, so **any
process on this Mac**, run by any local user, can use the VPN through it while it is
on. In Include mode that is wider than the Include list alone. The Local proxy row's
(?) says so.

**The removed System proxy option.** Earlier builds had "Use for this Mac's automatic
proxy configuration" on this tab, which pointed the primary network service at the
PAC URL and saved the values it replaced under the UserDefaults key
`SystemProxyRestore`. The option, the PAC file and that state are gone. At launch, if
the saved state is still there, the app puts those values back once, exactly as
unticking did: macOS's administrator prompt, then the two automatic proxy
configuration keys on every service it was applied to (SystemProxyRestore.swift). With
nothing saved there is no prompt. After a restore the state is deleted. If the prompt
is cancelled or the write fails, the state is kept, a notification says why, and the
next launch asks again.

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

The daemon's own log, `/var/log/anyway-connect-helper.log` (its launchd
`StandardErrorPath`, root:wheel 0644), is rotated by the daemon once per tunnel
session, Linux style: in `startTunnel`, before it logs anything for the session, it
deletes `.2`, renames `.1` to `.2` and the current file to `.1`, creates a fresh file
with the old one's owner, group and mode, and points its stderr at it. The current file
and two previous sessions are kept. A session is one truncation of the app's
`openconnect.log` (the daemon compares that file's device, inode and birth time, read
with `lstat`), so the phase-2 attempts of one connect share a file. It renames, never
copies; a symlink, FIFO or hard link at the log path refuses the rotation, and the new
file is created with `O_CREAT|O_EXCL|O_NOFOLLOW` (not `O_NOFOLLOW_ANY`: `/var` is a
symlink to `/private/var`, and `/var/log` is root's). A failed rotation is logged and
never fails the connect. What the daemon logs outside a session ("listening on",
refusals) goes to the current file. The XPC interface and its version are unchanged; a
daemon built before this keeps one growing file until Settings ▸ General ▸ Update.

Both sides report a protocol version and the app refuses a daemon older than it
expects (or one running another build's code, see "The running daemon keeps the old
binary" below), falling back to sudo rather than calling it with arguments that mean
something else. The XPC protocol is **4** and the shell helper's argument
protocol **5**, each one above 1.0.8's 3 and 4, raised for split tunnelling: the
split mode, domain and local-proxy arguments, and the live list update
(`updateSplit` / `update-split`), which requires wrapper marker 1 and the owner
binary and may report exit 17. The daemon answers `updateSplit` off the
connection's queue: an XPC connection delivers one message at a time, so an update
that waited for the wrapper inside its handler would hold a Disconnect sent
meanwhile for up to 33 s; this way Disconnect is delivered at once. Before that
they were 3 and 4. 1.0.3 returned to the original arguments — restoring a default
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
pids, gateway, and `tunnel`'s three newer positional arguments (the mode
`exclude|include`, a comma-separated domain list or `-`, and the local proxy flag
`0|1`) — are validated against strict patterns, and the host is passed
after `--` so it can never be read as an option. `update-split <mode> <routes|-> <domains|-> <0|1>`, the live
list update, takes the same four split arguments, validated the same way, and execs
the installed wrapper with `reason=update`, so its exit status is the wrapper's.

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
creates no socket. Every tool call also needs a permission level, chosen by the user for
the app that started the helper, that includes the tool; see
[Approval](#approval-which-apps-may-use-it).

### Tools

| Tool | Arguments | readOnly | destructive | idempotent | openWorld | Result |
| --- | --- | --- | --- | --- | --- | --- |
| `get_status` | none | yes | no | yes | no | `state` (disconnected, connecting, connected, disconnecting), `endpoint` {key, label, host} or null, `profile`, `public_ip` {status, ip, country}, `public_ips` {direct, vpn} with split routing (each {status: checking, known, unavailable or not_measured, ip, country, reason}; `public_ip` stays the address a request to 1.1.1.1 gets), `privileged_helper` {method, ready, detail}, `app_version`, `app_build` |
| `list_endpoints` | none | yes | no | yes | no | `profile` (the active one's name), the active profile's `endpoints` (key, label, favorite, current) and all `profiles` as {id, name, active, endpoint_count}, exactly one active. Hosts are left out. |
| `switch_profile` | `profile`: id or exact name, 1–200 characters | no | no | yes | no | `changed`, `profile` {id, name, endpoint_count} (the now-active one), `message` |
| `connect` | `endpoint`: key or exact label, 1–200 characters | no | yes | no | yes | `started`, `action` (connect or switch), `endpoint`, `message`; or `already_connected` |
| `disconnect` | none | no | yes | yes | no | `stopping`, `message` |
| `refresh_public_ip` | none | yes | no | yes | yes | `public_ip`, and `public_ips` with split routing, as the menu's Refresh status looks them up |
| `get_logs` | `lines`: 1–500, default 50; `source`: `connection` (default), `helper` (`helper_previous`, deprecated: helper's session 1); `session`: `current` (default), `1`, `2` or a start time in ISO 8601 | yes | no | yes | no | `lines` (oldest first), `returned`, `redactions`, `truncated`, `source`, `session`, `session_start`, `sessions` |
| `get_routing` | `profile` (optional, id or exact name, 1–200 characters; default the active profile), `include_server_routes` (boolean, default false), `include_session_routes` (boolean, default false) | yes | no | yes | no | `profile` {id, name, active}, `mode`, `exclude`, `include`, `local_network`, `local_proxy` {enabled, port}, `max_entries_per_list` (512), `live_update`, `server_routes`, `session_routes` |
| `add_routing_entries` | `entries`: 1–20 strings of 1–255 characters (300 bytes); `mode` (optional, exclude or include; default the profile's mode); `profile` (optional) | no | no | yes | no | `changed`, `profile`, `mode`, `added`, `already_listed`, `list`, `list_active`, `live_update`, `message` |
| `remove_routing_entries` | as `add_routing_entries` | no | yes | yes | no | `changed`, `profile`, `mode`, `removed`, `not_found`, `list`, `list_active`, `live_update`, `message` |
| `set_routing_mode` | `mode`: exclude or include; `profile` (optional) | no | yes | yes | no | `changed`, `profile`, `mode`, `previous_mode`, `live_update`, `message` |
| `set_local_vpn_proxy` | `enabled`: boolean; `profile` (optional) | no | no | yes | no | `changed`, `profile`, `local_proxy` {enabled, port}, `live_update`, `message` |
| `get_proxy_rules` | `profile` (optional) | yes | no | yes | no | `profile` {id, name, active}, `local_proxy` {enabled, port}, `rules` (each {pattern, action, valid, problem?}), `default_action` (proxy or direct), `max_rules` (512) |
| `add_proxy_rules` | `rules`: 1–20 objects of exactly {`pattern`: 1–255 characters (300 bytes), `action`: proxy or direct}; `profile` (optional) | no | no | yes | no | `changed`, `profile`, `rules`, `default_action`, `added`, `already_listed`, `message` |
| `remove_proxy_rules` | `patterns`: 1–20 strings of 1–255 characters (300 bytes); `profile` (optional) | no | yes | yes | no | `changed`, `profile`, `rules`, `default_action`, `removed`, `not_found`, `message` |
| `move_proxy_rule` | `pattern`: 1–255 characters; `to`: integer 0–511, the 0-based index in the resulting list; `profile` (optional) | no | no | yes | no | `changed`, `profile`, `rules`, `default_action`, `from`, `to`, `message` |
| `set_proxy_default_action` | `action`: proxy or direct; `profile` (optional) | no | yes | yes | no | `changed`, `profile`, `rules`, `default_action`, `previous_default_action`, `message` |
| `check_route` | `host`: one host name or IPv4 address, 1–253 characters (lowercased, trailing dot dropped; no pattern, network or IPv6); `profile` (optional) | yes | no | yes | yes | `host`, `profile`, `mode`, `connected`, `path` (vpn, direct or mixed), `name_entry`, `addresses` (each {address, path, expected_path, decided_by, entry, route}), `local_proxy` {enabled, action, reason, rule?}, `resolve_error`?, `message` |

`tools/list` is the same for every client and is not filtered by the client's level:
the helper answers it without asking the app, levels can change in Settings at any time
while clients cache the list for an hour, and a hidden tool could never reach the prompt
that lets the user allow it. Each tool instead carries its permission category, in
`"_meta": {"me.kairyu.anywayconnect/category": "read" | "settings" | "control"}` and as
its description's last sentence, `AnywayConnect permission: <category>.` The server's
instructions say that each app has a level, that a call outside it asks again, and that
a permission error names the level needed.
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
`rate_limited`, `timeout`, `invalid`, and for the routing writes `invalid_entry` and
`list_full`. The approval codes, `approval_pending`, `approval_declined`,
`permission_required` and `host_unknown`, are passed through as the app's sentence
alone, without the `code:` prefix (an older helper prints `permission_required: <sentence>`,
still readable, so the wire version stays 1).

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

#### Routing tools

`get_routing` and the four writes work on one profile's split-tunnel settings, the ones
**Settings ▸ Profiles ▸ Routing** edits (`lanAccess` in the config): the mode, the
Exclude list (`manualExceptionRoutes`), the Include list (`includeRoutes`), "Local
network: Always direct" (`local_network`) and the Local VPN proxy. `profile` is matched
like `switch_profile`'s and defaults to the active profile. "Local network: Always
direct" and the proxy port are read-only
here; profiles, endpoints and the other settings are not reachable at all.

`check_route` answers "where does this host's traffic go now, and why" in one call,
so a client doesn't have to match list patterns and scan the session's routes itself.
The name is looked up as an app would (getaddrinfo, IPv4, at most 8 addresses, a 5 s
deadline), which for a listed domain goes through the route owner and installs its
route first, as the app's own first connection would. Then, for each address:

- **Connected on that profile:** the routing table decides. `path` is where the longest
  non-scoped route holding the address points (the session's utun or not; the scoped
  default the Local VPN proxy uses never counts), `route` is that route, and
  `decided_by` is the Status ▸ Routes owner behind it: `list` (with the entry as
  written), `server`, `vpn_dns`, `vpn_gateway`, `local_network`, or `default` when no
  route of the session's covers it. A listed domain's `/32` that the Routes tab hasn't
  picked up yet still reads as `list`. Expectations use the session's mode, not a mode
  switch saved since.
- **Not connected on it (or another profile):** what the saved settings would do:
  `list` when an entry of the current mode's list covers the name or holds the address,
  otherwise the mode's `default` (direct in Include, through the VPN in Exclude). The
  server's routes aren't known until connected, and the message says so.

`expected_path` is always the settings' answer, so a connected answer that differs is
visible; the message flags it only when no session route explains it (a route not yet
in place or not yet removed). A name that doesn't resolve still gets its entry's answer
and a `resolve_error`. `local_proxy` adds the Local VPN proxy's decision for the same
host (the matching rule, or the default), which only applies to apps set to use the
proxy. It is a Read tool; its `openWorldHint` is true because it does a DNS lookup.

- **Validation is Settings'.** Each entry has spaces and tabs trimmed and must pass
  `SplitTunnelRules.parse`, which is what `VPNRunner.isValidExceptionEntry` checks when
  an entry is typed in the Routing tab: an IPv4 address, an IPv4 CIDR, or a domain
  (`corp.example`, `*.corp.example` and `.corp.example` all mean the domain and its
  subdomains). One bad entry refuses the whole call with `invalid_entry`, naming each
  bad entry with Settings' reason (for example "IPv6 entries aren't supported; use an
  IPv4 address or network."), and nothing is saved. A list stops at 512 entries, the
  cap of Settings' **+** button (`list_full`). The wire check before that only bounds
  sizes: 1–20 entries per call, 255 characters and 300 bytes each, no control
  characters.
- **Duplicates.** An entry already listed, written the same way or another way
  (`GitHub.com`, `*.github.com` for `github.com`; `10.1.2.3/8` for `10.0.0.0/8`), is
  reported in `already_listed` and not added again. A remove takes every form of the
  same address, network or domain, or an entry that doesn't parse by its exact text;
  what isn't listed goes in `not_found`. `changed` is false when nothing changed.
- **The other mode's list.** An explicit `mode` may name the list of the mode the
  profile isn't using. That list is saved, but it routes nothing until the mode is
  switched, so the message adds "‘Work’ uses Include mode, so its Exclude list has no
  effect until the profile is switched to Exclude mode (set_routing_mode).",
  `list_active` is false, and the live update that follows reports `up_to_date`.
- **Which list to change.** The server's instructions spell out the action for each
  intent, since a client given only the definitions tends to add to the current list:
  to send a host through the VPN, add it to the include list in Include mode, or in
  Exclude mode remove the exclude entry that covers it; to send it direct, add it to
  the exclude list in Exclude mode, or in Include mode remove the include entry that
  covers it. An entry covers a domain and all its subdomains, so the instructions ask
  the client to tell the user when removing a broad entry changes other hosts.
- **The same save path.** A write that changes something saves through `ConfigStore`
  exactly as the Routing tab does, then calls the same `refresh()`. The config change
  restarts the same 1 s live-update debounce (see
  [Live changes while connected](#live-changes-while-connected)). The open Profiles pane
  takes the saved routing into its working copy straight away (`RoutingSync.merge`,
  which ignores the pane's own unsaved blank rows), so it shows the change and its next
  save can't write the old list back; an entry being typed in that profile's list at
  that moment is dropped. Settings' own edits are in the config the moment they are
  saved, which is what `get_routing` reads.
- **`live_update`.** The app counts saved config changes, and each live-update
  evaluation records the count it read the config at and what it found
  (`LiveSplit.outcome`, from the same decision the Routing tab's per-row status and
Split tunnel badge are made from). A
  write that changed something waits, without blocking the main thread, until an
  evaluation has covered its change or 7 s have passed. `state` is one of:
  `applied` (the update went through: "✓ Applied to the connected VPN.", with
  the open-connections hint after a domain was added), `up_to_date` (the evaluation
  that covered the write sent nothing, because the VPN already had it: also right after
  an `applied` one, so an edit that routes nothing never reports `applied`),
  `needs_reconnect` (a mode switch, a session from before live updates, outdated
  privileged files or no privileged path, each with the Split tunnel badge's sentence),
  `refused` (the privileged side refused or failed, with its reason; `will_retry` when
  the app tries once more 5 s later), `other_profile` (connected on another profile,
  named in the message), `not_connected` (saved for the next connect), or `pending`
  (not evaluated yet, or a connect or disconnect is running; poll `get_routing`). A
  write that lands while an earlier update is running is evaluated only after that one
  finishes plus the 1 s debounce, so with a slow update it can pass the 7 s and come
  back `pending`; `get_routing` then shows the outcome once it lands.
  `reconnect_required` is true exactly for `needs_reconnect`, and `session_profile_id`
  names the connected session's profile when known. A mode switch while connected
  always says it needs a reconnect. The proxy switch is applied live in the session's
  mode; the listener itself follows the active profile.
- **`server_routes`.** `{available: false}` without a live session; otherwise the
  session's mode, the gateway, DNS servers and domains the server pushed, and `counts`
  (`ipv4_vpn`, `ipv4_direct`, `ipv6_vpn`, `ipv6_direct`, `applied`,
  `dropped_include_mode`, `overridden_by_list`, `invalid`). With
  `include_server_routes: true` it adds `entries`, each {direction vpn|direct, family
  ipv4|ipv6, range, status}, the rows of the Status window's Server Routes tab (at
  most 4000).
- **`session_routes`.** The Status window's Routes tab for this profile:
  `{available: false}` without a live session or when the session uses another
  profile, otherwise `{available: true, count}`. With `include_session_routes: true`
  it adds `entries`, each {destination, path vpn|direct, owner, state
  in_place|missing|unknown, added, added_source, last_answer}. `added` and
  `last_answer` are ISO 8601 in UTC (`2026-12-30T05:02:11Z`) or null when not
  recorded; `added_source` is `first_answer` (a listed domain's first routed answer),
  `installed` (a list entry), `adopted` (the route owner restarted without a recorded
  time, so this is when it took the route over), `session_start` (the server's
  routes, VPN DNS, VPN gateway and the scoped default) or `unrecorded`. `last_answer`
  is set only for a listed domain's routes.
- **Gating.** The routing tools go through the same approval gate, rate limit and
  on/off check as every other tool. Each write that changes something logs an audit
  line, `AnywayConnect MCP: action add_routing_entries include 'github.com' profile <id>
  by <host key>`, with entries flattened to one line. `remove_routing_entries` and
  `set_routing_mode` are marked destructive, so clients ask before running them.
#### Proxy rule tools
`get_proxy_rules`, `add_proxy_rules`, `remove_proxy_rules`, `move_proxy_rule` and
`set_proxy_default_action` work on one profile's Local VPN proxy rules, the list
**Settings ▸ Profiles ▸ Proxy** edits (`lanAccess.localProxy.rules` and
`defaultAction`). They are separate from the Exclude/Include lists, and `profile` is
matched as for the routing tools. `get_routing`'s result is unchanged: its
`local_proxy` is still {enabled, port}, with no rules.
- **Order and Default.** Rules are checked top to bottom and the first one matching a
  connection decides; `default_action` covers everything else. `proxy` sends the
  connection through the VPN, refused while the VPN is down; `direct` sends it out over
  the physical network. The SOCKS proxy applies them to every app that uses it (see
  [Local VPN proxy](#local-vpn-proxy)). There is no `pac_url`.
- **Validation and duplicates are the routing lists'.** A pattern is trimmed and must
  pass `SplitTunnelRules.parse`; one invalid pattern refuses the whole call
  (`invalid_entry`, "Nothing was changed. '<pattern>': <reason>"). Rule objects have
  exactly `pattern` and `action`. `add_proxy_rules` appends above the Default; a pattern
  that is the same address, network or domain as a stored rule (or an earlier one in
  the call) is not added and comes back in `already_listed` with the stored rule, so
  changing a rule's action is a remove and an add. The list holds at most 512 rules
  (`list_full`, nothing changed). `remove_proxy_rules` removes every rule with the same
  match or exact text and reports the rest in `not_found`. `move_proxy_rule` moves the
  first matching rule to `to` in the resulting list (`not_found` without a match,
  `invalid` when `to` is past the last rule). Every rule object is {pattern, action,
  valid, problem?}; `problem` appears only for an invalid pattern a hand-edited config
  holds.
- **Answered at once.** A write that changes something saves through the same
  `mcpSaveRouting` path as the routing tools (an audit line such as `AnywayConnect MCP:
  action add_proxy_rules 'corp.example'=proxy profile <id> by <host key>`), and the
  proxy decides the next connection by the new rules. These writes never touch the tunnel,
  so they return straight away with no `live_update`. The message says what was saved,
  then one note: the proxy is off for that profile ("the rules take effect when it is
  turned on"), the profile isn't the active one ("its rules are served when it is"),
  or "New connections through the proxy follow the new rules now."
- **Annotations.** `remove_proxy_rules` and `set_proxy_default_action` are marked
  destructive; `get_proxy_rules` is read-only.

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
read-only ones included, is refused until the user has given that host a permission
level that includes the tool. `initialize`,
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

**Levels.** Each tool has a category, an exhaustive `switch` on `MCPOp` in
`MCPWire.swift` (a new tool does not compile without one), and the helper's tool list is
built from the same enum, so the list and the gate cannot disagree:
| Tool | Category | Lowest level that includes it |
| --- | --- | --- |
| `get_status`, `list_endpoints`, `get_routing`, `get_logs`, `get_proxy_rules`, `check_route` | Read | Read only |
| `switch_profile`, `add_routing_entries`, `remove_routing_entries`, `set_routing_mode`, `set_local_vpn_proxy`, `refresh_public_ip`, `add_proxy_rules`, `remove_proxy_rules`, `move_proxy_rule`, `set_proxy_default_action` | Change settings | Read and change settings |
| `connect`, `disconnect` | Control | Full control |
`refresh_public_ip` keeps `readOnlyHint: true` in its annotations (the hint is about
data; the category is about permission), and `get_logs` is Read although it shows
internal host names. The levels (stored as `not_allowed`, `read_only`,
`read_and_settings`, `full_control`, `custom`): **Not allowed** refuses every call;
**Read only** allows Read tools; **Read and change settings** Read and Change settings
tools; **Full control** every tool; **Custom** exactly the tools it lists. A Custom list
may hold names this build does not know (kept, never granting anything).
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

**The store** is `mcp-permissions.json`, mode `0600`, beside the socket in the `0700`
folder (tests pass a scratch path), with `approved-hosts.json` beside it as the
migration source and downgrade mirror. Not the keychain: annotate measured that a
foreign-signed binary could overwrite a keychain item silently, and a foreign read
blocked on a prompt. Version 2 holds exactly `version` (the integer 2), `knownTools`
(the tool names the file was written with) and `clients`, each with exactly `key`,
`kind`, `level`, `tools`, `decidedAt`, `name`, `path`, and for signed hosts `identifier`,
`team` and `requirement`. `tools` lists distinct names matching `^[a-z][a-z0-9_]{0,63}$`,
at most 64, and is empty unless `level` is `custom`; `knownTools` follows the same name
rule. Both files are read once at launch with `O_NOFOLLOW|O_NONBLOCK` and checked on the
descriptor, and **any** of these reads as empty, which means "ask again": absent, a
symlink, not a regular file (a FIFO cannot hang the read), another owner, any group or
other permission bit, over 1 MiB, not JSON, other top-level keys, the wrong version,
over 1000 records, a record with missing, extra or mistyped fields, an unknown level,
tools on a level other than Custom, a bad tool name, a bad path, identifier, team or
requirement, a key that does not match its own fields, or a duplicate key. Nothing
unreadable ever becomes an allow. The stored requirement is only compared with the one
read from the live parent, never compiled. `approved-hosts.json` keeps its version 1
format: `hosts`, each with `decision` (allowed or declined) in place of `level` and
`tools`.
At launch (nothing is written then):
1. No `mcp-permissions.json`: **migrate** from `approved-hosts.json`, allowed becoming
   Full control and declined Not allowed, identity and date kept; an unreadable v1 file
   reads as empty.
2. A valid `mcp-permissions.json`: use it, then **reconcile** with a readable
   `approved-hosts.json`. A v1 declined record always wins (the client becomes Not
   allowed with that record's identity and date); a v1 allowed record for a key the v2
   file lacks becomes Full control; anything else keeps the v2 record, so a v1 allow
   never raises a v2 level. With no older build involved this changes nothing, because
   the mirror is a projection of the v2 file.
3. An unusable `mcp-permissions.json`: empty; the v1 file is not used as a fallback.
4. Then the new-tool rule below, in memory.
Every change writes `approved-hosts.json` first as the projection (Full control as
allowed, Not allowed as declined, the other levels left out), then
`mcp-permissions.json`, with `knownTools` = this build's tools plus any names from the
loaded file this build does not know. Each goes to a `0600` temporary file in the
checked folder, `fsync`, then `rename`, all through the folder's descriptor; either
failure leaves the old file, keeps the change in memory for the run and shows "Couldn't
save the list: …" under the list. After launch the in-memory list is the truth and every
write writes all of it, so a failed write cannot bring back a removed entry. Turning the
setting off keeps both files.
**Downgrade.** The previous release reads only `approved-hosts.json`: Full control
clients stay allowed and Not allowed stay declined; Read only, Read and change settings
and Custom clients are absent there, so it asks again with its all-or-nothing prompt and
can never grant more than the user chose. Its answers go to `approved-hosts.json` only.
After upgrading again, its Don't Allow answers win, its Allow answers count only for
clients the new file does not have, and its Remove and Remove All are not seen (the new
file still has those clients). An old build never deletes `mcp-permissions.json`.
**New tools added later.** A tool this build has that the file's `knownTools` lacks is
new. Clients on a level get it by its category, with nothing stored. For a Custom
client, a new tool of category C is added to its list if and only if the client allows
every known tool of category C and there is at least one; otherwise it is not. So a
client that kept all Read tools gets a new Read tool, a client missing any known Control
tool never gains a new one silently, and a category with no known tool denies. The rule
is applied at load and saved with the next change.
**The first prompt.** The first call from an unknown host (or one whose stored
requirement no longer matches) opens a panel: "“Kiro” wants to use AnywayConnect", "It
asked to use get_status (Read).", the identity line ("Signed by team … as …", "Signed
as … (no team ID)", or "Unsigned, identified by path. Whatever program is at this path
later gets the same answer."), the path, a warning for shells and interpreters
("Allowing it allows everything it runs, now and later"), and an **Access:** popup with
**Read only** (selected), **Read and change settings** and **Full control** (each item's
tooltip names its tools). Custom is not offered here: it needs the checklist in
Settings. **Allow** stores the chosen level and **Don't Allow** stores Not allowed.
Return, the initial focus and Escape all mean Don't Allow, there is no close button, and
Allow stays disabled for one second after the panel appears, because the asking process
chooses that moment. The app brings itself forward for it. Calls from the same host
share one prompt; each is then allowed if the chosen level includes its tool, refused
with `approval_declined` for Don't Allow, and otherwise refused with
`permission_required` ("That level was just chosen") and a cooldown for that tool.
**A call outside the level.** For a stored level other than Not allowed that does not
include the tool, a second panel asks: "“Kiro” wants to use connect", "connect (Connect
to a VPN endpoint) is a Control tool. “Kiro” is set to Read only.", the identity line
and path, and "Always Allow This Tool changes “Kiro” to Custom: what it may use now,
plus connect." Buttons, left to right: **Always Allow This Tool**, **Allow Once** and
**Deny** (initial focus, Return and Escape); both allow buttons stay disabled for one
second. Not allowed never asks: it refuses every call.
- **Allow Once** allows the call or calls waiting on that panel (at most 2) and nothing
  after. If no call is still waiting (it gave up after 25 s while the panel stayed up),
  the allowance is kept for the next call of that tool from that app within 60 s. Every
  tool call is a fresh connection and hosts such as Kiro run for days, so there is no
  "session" to allow; Always Allow covers repeated use.
- **Always Allow This Tool** sets the app to Custom: the tools its level allowed, plus
  any earlier Custom tools (unknown names kept), plus this one. If the app was removed,
  or no longer matches its record, by the time of the answer, nothing is stored and the
  waiting calls get `permission_required` (not answered).
- **Deny** refuses the waiting calls and leaves the level as it is.
- Closing the panel without an answer, or a panel that could not be shown, refuses the
  waiting calls with `permission_required` (not answered).
| Timing | Value |
| --- | --- |
| A call waits for any prompt | 25 s |
| Allow, Allow Once and Always Allow This Tool are armed after | 1 s |
| No new prompt for the same app and tool after Deny, no answer, or a first-prompt level that does not include it | 60 s |
| After Allow Once or Always Allow This Tool | no cooldown |
| An Allow Once with no waiting call is kept for | 60 s, one call |
| Out-of-level prompts open per app | 1; a call for another tool meanwhile gets `approval_pending` at once |
| Prompts open overall (both kinds) | 3; calls waiting overall 2 |
Cooldowns and one-time allowances live in memory only: a relaunch clears them, and so
do Remove, Remove All and a level change in Settings for that app. Those also close
the app's open out-of-level prompt, and its waiting call is answered from the new level
(Not allowed: `approval_declined`; a level without the tool: `permission_required`,
not answered; a level with the tool: allowed). A prompt's answer counts only if the
app's level is still the one it asked about. Beyond the limits a
call gets `approval_pending` at once, though a new host is still asked. The call waits
on a worker thread, never on main.
| Code | When | Text (shortened) |
| --- | --- | --- |
| `permission_required` | Deny | “Kiro” is set to Read only in AnywayConnect, and connect is a Control tool. The user denied this call. To allow it, set “Kiro” to Full control, or to Custom with connect checked, in AnywayConnect's Settings ▸ AI Assistants, then call this tool again. |
| `permission_required` | no answer | the same, with "The request was not answered." |
| `permission_required` | within the cooldown | the same, with "AnywayConnect asked about this tool less than a minute ago and won't ask again for N s." |
| `permission_required` | the first prompt chose a level that does not include the tool | the same, with "That level was just chosen in AnywayConnect." |
| `approval_pending` | no answer within 25 s, or no free waiting slot | Waiting for approval in AnywayConnect. It is asking whether “Kiro” may use get_status; answer the prompt there, then call this tool again. |
| `approval_pending` | another out-of-level prompt for this app is open | AnywayConnect is already asking about another tool for “Kiro”. Answer that prompt in AnywayConnect, then call this tool again. |
| `approval_pending` | 3 prompts already open | AnywayConnect is already asking about other apps… |
| `approval_declined` | Not allowed | AnywayConnect is set to not allow “Kiro” (Not allowed since 2026-12-14). To change this, open AnywayConnect's Settings ▸ AI Assistants and choose an access level for “Kiro”, then call this tool again. |
| `host_unknown` | the parent has gone | …because that process is no longer running. Restart the MCP server in your AI client. |
| `host_unknown` | the parent's code changed on disk (`-67034`) | …its code changed on disk while it was running (for example, after an update). Restart that app… |
| `host_unknown` | any other signature failure | …couldn't verify the code signature … (status N), so it refused the request. |
The levels needed are Read only, Read and change settings and Full control for Read,
Change settings and Control tools. Turning the setting off while a prompt is open closes
it unanswered and the waiting call gets the usual "turn it on" error. The audit line of
each action names the host's key. The approval log lines name only keys, tool names and
levels: `approval <key> asked for <tool>`, `approval <key> set to <level> by user`,
`approval <key> <tool>: once|always|denied|unanswered|cooldown`, `approval <key> changed
to <level> in Settings` and `approval <key>: new tool <tool> allowed|denied by the
new-tool rule`; never arguments, entries or results.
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
- Any same-user process can edit `mcp-permissions.json` and `approved-hosts.json`. A
  forged allow for a signed key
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
by a second; Remove for the selected app as well as Remove All; a stored level can be
changed in place (a wider one confirmed), keeping the identity it was recorded with; and
access is per level or per tool rather than all or nothing.

### Logs

`get_logs` reads at most the last 512 KiB of `~/.config/anyway-connect/state/openconnect.log`
(`source: "connection"`, the default), or at most the last 1 MiB of the privileged
helper's log (`source: "helper"`, `/var/log/anyway-connect-helper.log`). `session`
picks the file, as the Logs tab's sidebar does: `"current"` (the default, the
current or last session), `"1"` or `"2"` (the `.1` and `.2` files, the two sessions
before; the numbers 0–2 are accepted too), or a session's start time in ISO 8601,
which picks the session that started that second (`not_found` when none did). The
result also has `source` and `session` as picked, `session_start` (ISO 8601 in UTC, or
null) and `sessions`, every session there is with its `start` and, for Connection, its
`endpoint`. `source: "helper_previous"` is **deprecated** and kept for older callers:
it is helper's session 1, and refuses a `session` other than current. Any other
`source` or `session` is refused, naming the field. It redacts each line in the app,
whichever the source, so a secret never crosses the socket. The app writes
only the cookie's length (`COOKIE=<N bytes>`) and phase-1 output never reaches the file,
but every line is treated as if it might hold a secret anyway. In order: `Cookie:` and
`Set-Cookie:` headers, `Authorization:` headers and bearer tokens, `COOKIE=…` to the end
of the line (except the app's own `COOKIE=<N bytes>`), named session values (`webvpn…`,
`strapkey`, `DSID`, `SAMLResponse`, `password`, and others), URL query strings, runs of
40 or more base64url or hex characters (long fingerprints included), and control
characters other than tab. Each line is cut to 1000 bytes and the whole reply to 512 KiB.
Internal host names and addresses are kept; the Status window's Logs tab shows them
too.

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
app compares them with what the new bundle carries. The scripts must be
byte-identical. The DNS forwarder `anyway-dnsroute` must carry the same signed code
(the same cdhash, and the installed copy must validate against it), not the same
bytes: each build re-signs it with a fresh timestamp, so a rebuild that left the
forwarder's sources alone differs in a few hundred bytes of signature and must not
count as a change. If installed files differ, or the running daemon reports an older
protocol version than this build needs, it asks once:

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
just as stale; after `brew upgrade` (which since 1.1.3 keeps the files) it asks as
after a Sparkle update.

When a connect is refused because the files are stale (Include mode on files that
predate it), the app asks there and then, whatever the build and whether the launch
prompt was already answered: **Couldn't connect: the privileged helper needs
updating**, with **Update and Connect** (the same installer, then the connect again),
**Open Settings** and **Cancel**. Re-registering with a tunnel up and a helper that was
never installed only offer Open Settings (`SupportFileRefresh.repair`). Every failed
connect also leaves a **Connect failed: …** row at the top of the menu (the full
message in its tooltip) until the next attempt, since the notification alone is easy
to miss and invisible when notifications are off.

Two known limits:

- **The running daemon keeps the old binary.** The daemon never exits on its own, so
  after an update it keeps running the previous version's code until it is
  re-registered or the Mac restarts. The app therefore counts a daemon as outdated
  when its protocol version is lower than this build needs **or** when the running
  process is not the code signed into the bundle's daemon binary (its cdhash, checked
  with `SecCodeCheckValidity`; `runningDaemonIsBundledBuild`). An unreleased build can
  answer the same number with different code: a dev daemon from `07d8abf` (protocol 4,
  which wanted wrapper marker 2) kept running under this branch's protocol 4 (marker 1)
  and dropped every listed domain. Such a daemon shows "Update required" with
  "installed v4, older build", connects fall back to sudo meanwhile, and the
  post-update prompt re-registers it. When the check can't read either side (an
  unsigned build), the version alone decides, as before.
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
- **The DNS forwarder**, `Contents/MacOS/anyway-dnsroute`, the fourth binary,
  compiled from `AnywayDNSRoute/` and signed `${APP_ID}.dnsroute` the same way, with no
  entitlements. Installing the privileged helper copies it root-owned into
  `/usr/local/libexec/anyway-connect`, next to the route wrapper, and only that copy
  is ever run.
- Signing is inner-to-outer with the hardened runtime: the daemon, the MCP helper, the DNS forwarder, then Sparkle's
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
- **The DNS forwarder** passes the same checks at `Contents/MacOS/anyway-dnsroute`
  with the `<app id>.dnsroute` identifier, and the wrapper's
  `ANYWAY_WRAPPER_PROTOCOL` marker agrees with `kRouteWrapperProtocol`.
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

`brew style` reports no offences. Up to 1.1.0 the uninstall guard was an
`uninstall_preflight` Ruby block; Homebrew 7 deprecates the flight blocks and warns
about them on every command that loads the cask, and the suggested
`uninstall_preflight_steps` (`mkdir_p`, `touch`, `move`, `symlink`, `set_ownership`)
can neither inspect the system nor abort. Since 1.1.1 the guard is
`scripts/cask-uninstall-guard.sh`, inlined as the uninstall stanza's `early_script:`
directive, which runs before every other uninstall directive. Upgrading *from* 1.1.0
still runs 1.1.0's block once, since brew uninstalls with the installed cask.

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

On `brew uninstall`, the `uninstall` stanza unregisters the launchd daemon and deletes
the root-owned files the app installed: `/etc/sudoers.d/anyway-connect`,
`/usr/local/sbin/anyway-root-helper.sh`, `/usr/local/libexec/anyway-connect`. That is
`scripts/cask-uninstall-teardown.sh`, inlined as the stanza's `script:`, rather than
brew's `launchctl:` and `delete:` directives, because those also run on `brew upgrade`
and `brew reinstall`. The script keeps everything on those: an upgrade replaces only
the bundle, as a Sparkle update does, and the new version's first launch offers to
refresh files that changed. So an upgrade needs no disconnect and no reinstall of the
helper afterwards. brew tells scripts nothing about the command it is running; both
scripts read it from their ancestors' command lines, brew running every command as
`…/Homebrew/brew.rb <command>`. A brew that ran differently would read as an uninstall,
which is the old, guarded behaviour. The script asks `sudo` itself, on uninstall only:
brew's `sudo: true` would ask for a password before every upgrade too. Moving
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
An uninstall is dangerous while a tunnel is up. Until 1.1.3, `brew upgrade` ran the
same teardown, so a routine version bump was enough to trigger it, with no warning.

`/usr/local/libexec/anyway-connect` holds `route-wrapper.sh`, `vpnc-script` and the
DNS forwarder `anyway-dnsroute`. The
wrapper is what openconnect was given as `--script`, and openconnect runs it at
disconnect to put the routing table and the resolvers back. Delete it from under a
live tunnel and there is nothing left to undo what the tunnel did: the routes and the
scoped resolvers outlive the interface they point at, and the machine loses the network
in a way that waiting does not fix. The teardown unregisters the daemon before deleting anything.

So the `early_script` refuses: brew feeds the guard to `/bin/sh -s`, and its non-zero
exit stops `brew uninstall` before anything is unregistered or deleted. An upgrade or
reinstall, which removes nothing privileged, is let through at once, with a line
saying so. It reads
`/var/run/anyway-connect.pid` and also runs
`pgrep -f -- --pid-file=/var/run/anyway-connect.pid`, because a live openconnect whose
pid file was already removed is a tunnel the pid file alone would miss. A pid is alive
when `ps -p` finds it, whoever owns it: openconnect runs as root, so a `kill -0` from
the user would fail for a live tunnel, and reading that as "the tunnel is gone" is the
single mistake that would make the guard worse than useless. Pids of 1 or less are
ignored.

The refusal names the live pids, says to disconnect and quit first, and advertises
`HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1`. The name has to start with
`HOMEBREW_`: brew clears every other variable from the environment before it runs cask
code, so 1.1.0's `ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN` never reached the guard. The
escape hatch is advertised rather than hidden because a pid file that outlives its process must not be able to wedge an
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

74 checks driving the connect flow against `test/mock-openconnect.sh` rather than
a real gateway, covering argument handling and cookie hygiene. They earn their
keep: they are what caught a FIFO at the log path blocking the root daemon
indefinitely.

The tests are hermetic — `mktemp`, the mock, no `HOME`, no sudo, no real
`openconnect` — which is what lets CI run them unchanged.
```
sh test/test-split-tunnel.sh
```
A Swift harness for split tunnelling: list parsing and matching, the proxy rules' decision, DNS
wire parsing, config decode and v1 migration (including `config/config.sample.json`),
the session and server-routes files, the connect payload, the `anyway-dnsroute`
forwarder against a recording route executor and a scripted transport (no port 53,
no `/sbin/route`), and the Local VPN proxy: its SOCKS5 parser, the rule decision per
CONNECT, the log limiter, the physical-network choice, a listener on `127.0.0.1:11999`
(an HTTP GET is closed unanswered) and one on `127.0.0.1:11997` whose seams stand in
for the utun and the physical interface (Proxy and Direct each bound to their
interface, Proxy refused while the VPN is down, Direct still working, live rule
updates). It compiles into `/tmp/anyway-scratch/a`, always that path,
because each distinct executable path costs a separate approval prompt locally. It
never touches the live config.

```
sh test/test-cask-guard.sh
```

Renders the cask with `scripts/make-cask.sh`, checks it with `ruby -c`, that it has no
flight block, that the guard is the first uninstall directive with a `HOMEBREW_` escape
hatch, and that it declares `auto_updates true`. It then evaluates the stanza's heredoc
as Ruby does, checks it is exactly the guard's code, and runs it through `/bin/sh -s`
against real processes: stale, garbled and live pid files, a stand-in openconnect found
only by the scan, a root-owned pid, and the escape hatch. Scratch pid files keep a real
tunnel on the machine out of it. It touches nothing live.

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
notifications, argument validation (the routing tools' entries, mode, enabled and
include_server_routes bounds and types included), an oversized line and a clean exit on
EOF.

```
sh test/test-mcp-unit.sh
```

A Swift harness for the MCP routing tools and for changing an answer, built into
`/tmp/anyway-scratch/a` from the Foundation-only sources and
`test/mcp-unit/main.swift`. It checks that `tools/list` and the wire ops agree, the
routing tools' schema bounds against `MCPArgs`, every argument rule, the wire round
trip, that an entry is accepted exactly when Settings' check accepts it (with
SplitEntryError's reason), the edits (trimming, explicit modes, duplicates in every
form, atomic refusal, the 512 cap, removal by form and by exact text), the round trip
through `AppConfig` decoded from literal JSON (the lists and mode land in the keys the
Routing tab edits; "Local network: Always direct", the port, endpoints and other profiles are
untouched), `RoutingSync.merge`, each `LiveSplit.outcome` state from real `decide()`
inputs (an edit that sends nothing right after an applied one is `up_to_date`), the
hint for an edit to the other mode's list, the timing a write waits on
(`LiveSplitScheduler`, `LiveOutcomeLog` and the real `decide`/`outcome` on a fake
clock: the debounce, coalesced saves, and a write during a running update coming back
`pending` until the next evaluation), the `live_update` view, the result shapes against the tools' outputSchemas,
the server-routes summary, profile selection, and permission levels with scratch store
files and a fake clock: the category table, every level against every tool, Custom lists
(unknown names kept, never granting), the v2 store's round trip and each rejection,
migration, reconcile and the v1 mirror a downgrade reads, the new-tool rule on a
synthetic tool list, `MCPHostApprovals.setAccess`, and the gate's flows (the first
prompt's answers, Allow Once with and without a waiting call, Always Allow, Deny, no
answer, the cooldown, one prompt per app, Not allowed never asking, a record removed
during a prompt) with the exact error texts. It never reads or writes the live config.
```
sh test/test-routing-status.sh
```
A Swift harness for the routing status model (`AnywayConnect/RoutingStatus.swift`),
built into `/tmp/anyway-scratch/a` from the Foundation-only sources and
`test/routing-status/main.swift`: the `netstat -rn -f inet` parser (headers, IPv6,
scoped and link-layer entries skipped, `default` and short destinations padded), the
CIDR containment helpers, the route owner's `dnsroute.ack` parser and its file checks
(root-owned, not group- or world-writable), the log's `pre-route` counts, every
per-entry status kind in both modes and their priority, the Split tunnel line's
notice, and the Status window's summary, route rows, server-routes lines and Copy
text, the public IP menu rows (one, or Direct IP and VPN IP), and General's Privileged
helper detail in every daemon and root-helper state. Every input is a literal fixture:
netstat isn't run, nothing under `/var/run` is read, and the live config is never read
or written.
```
sh test/test-window-keys.sh AnywayConnect.app
```
An AppKit harness, built from every app source but `main.swift` plus
`test/window-keys/main.swift` and linked against the built bundle's Sparkle: ⌘W
(File ▸ Close in the hidden main menu) closes the Status window, stopping its refresh,
and the Settings window; Status… is ⌘I in both menu layouts and no key runs two
actions; the public IP rows are retitled, inserted and removed in place, the globe
on the direct row and a shield on the VPN row, and the Gateway row labelled with a
server on a network line (externaldrive.connected.to.line.below); General's helper
detail line collapses when empty and the window refits; Reconnect's menu rows (⇧⌘D,
enabled per state), the Overview button, the plan (the session's endpoint and
profile, refused while busy) and the disconnect-then-connect order against a stubbed
runner. It never
activates the app, never reads the live config and never starts the helper poll.
```
sh test/test-mcp-permissions-ui.sh AnywayConnect.app
```
An AppKit harness built the same way from `test/mcp-permissions-ui/main.swift`, with
stores under `/tmp/anyway-scratch/mcp-ui`: the first prompt's Access popup (Read only by
default) and its answers, the out-of-level prompt's three buttons, Return and Escape on
the refusing button and the one-second arming; Settings' Access popups, a narrowing
change saved at once, a widening one confirmed or cancelled, the Custom… checklist and
Save going through the real gate, the context menu, Remove and Remove All. With
`SHOTS_DIR` set it copies four screenshots there. It never activates the app and never
reads the live config.
```
sh test/test-support-files.sh
```
Whether an installed root file counts as this build's (`SupportFileIdentity`). It
compiles `anyway-dnsroute` from its sources with `build-app.sh`'s flags, signs copies
as `build-app.sh` does, and checks that the same code signed again is current although
its bytes differ, while a changed source, another identifier, an unsigned bundled copy
and a tampered or missing installed copy are stale; a verbatim route wrapper is
current and a one-line change is stale. Without a Developer ID identity it signs ad
hoc, which has no timestamp, and skips the different-bytes case. Fixtures live in
`/tmp/anyway-scratch/sf` and are never run.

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
then recovering), `get_logs` redaction against `test/mcp-e2e/fixture.log` and its `.1`,
`session` by number and by start time, and, for `source` `helper` and the deprecated
`helper_previous`, `fixture-helper.log` and its `.1`, the rate
limit and round-trip latency.

For approval, helpers are started through copies of `test/mcp-e2e/launcher.swift` (a
spawn-and-wait stand-in host) signed as `…mcpe2e.launcher`, `…launcherb`, `…launcherp`
(Developer ID) and `…launcheradhoc` (ad-hoc); the driver resolves the helper's own pid
behind each launcher and asserts its parent, so the `lsof` checks look at the helper,
the host and the launcher separately. The host's prompt is driven through a control
file and its store is `/tmp/anyway-scratch/mcp-e2e/state/mcp-permissions.json` with
`approved-hosts.json` beside it, a 3-second wait and a 2-second cooldown. Suites: the first call asks once and returns "Waiting for approval"
without hanging, concurrent calls share the prompt, and Allow lets them run; answers
survive a host restart; a declined host gets the exact text, and every one of the seventeen
tools is refused for a declined host and pending for an unapproved one, with no action
run; a stored Not allowed changed to Full control through the control file (as Settings does)
lets the same helper's next call through at once with no prompt and no restart, and
changing it back declines the next call, both saved to the store; the routing tools
read the stub's routing, refuse invalid entries with Settings' reasons and save
nothing, report duplicates, save through the stub's save path with an audit line, and
report `not_connected`, `up_to_date`, `applied` (in the same call), `refused`,
`needs_reconnect` for a mode switch, and `other_profile`, with server routes while
connected; an edit to the other mode's list carries the no-effect hint and reports
`up_to_date` even right after an `applied` one; a write that lands while a 4-second
update saved from Settings is running comes back `pending` after the 7-second wait,
and polling `get_routing` then shows `applied`; the proxy rule tools read the stub's
rules (no `pac_url`), add (trimmed, in order, with an audit line and the stub's save),
refuse an invalid pattern with nothing changed, report a duplicate written another way
in `already_listed`, move, refuse a move past the end or of an unknown pattern, remove
with `not_found`, set the Default, edit another profile by name, all with no
`live_update`, while `get_routing` keeps its keys; the same path re-signed is not treated as approved (the running parent gives
`host_unknown` `-67034`, a new one is asked about under its new key), an ad-hoc copy is
asked about by path, and restoring the signature is allowed with no prompt; an unsigned
host is keyed by path, and a different unsigned binary at that path is still allowed;
a parent that is killed gives `host_unknown`, and a `/bin/sh` parent is asked about as
an interpreter; turning the setting off and on keeps the store byte-identical; and
suite P: a Read only client gets `get_status`, `get_proxy_rules` and the unfiltered tool
list, an out-of-level `add_proxy_rules` asks and a Deny refuses it with the exact text, an
out-of-level `add_routing_entries` asks (the log names the tool), Allow Once lets that
call run and the next one asks again, Deny gives the exact `permission_required` text,
an immediate retry gets the cooldown text with no new prompt, after the cooldown it asks
again, no answer gives the not-answered text, Always Allow makes the client Custom with
the Read tools plus that tool in `mcp-permissions.json` and absent from
`approved-hosts.json`, with no prompt next time, `connect` still asks, a Full control
client is never asked, and a new client answered Read only whose first call is
`connect` gets the level-chosen text. On exit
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
