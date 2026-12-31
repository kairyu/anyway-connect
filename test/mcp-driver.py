#!/usr/bin/env python3
"""Drive the anyway-mcp helper over stdio with real JSON-RPC.

  python3 test/mcp-driver.py protocol <ad-hoc helper copy>
      CI-safe. The copy is ad-hoc signed, so it has no team and can never open a
      socket: every tools/call must come back as the fail-closed "isn't signed" result.

  python3 test/mcp-driver.py e2e --host-app ... (see test/mcp-e2e/run.sh)
      Local only. Talks to the stub host in /tmp/anyway-scratch/mcp-e2e/Host.app.

The callers (test-mcp-protocol.sh, mcp-e2e/run.sh) assert each helper copy's
signing identity before this script spawns it. This script re-checks it too, so it
can never run a copy that carries the production identity.

Python 3.9 compatible (the /usr/bin/python3 that macOS ships).
"""
import datetime
import json
import os
import select
import signal
import socket
import statistics
import subprocess
import sys
import time

PASS = 0
FAIL = 0
MODERN = "2026-07-28"
META_V = "io.modelcontextprotocol/protocolVersion"
META_C = "io.modelcontextprotocol/clientCapabilities"
META_S = "io.modelcontextprotocol/serverInfo"
TOOLS = ["get_status", "list_endpoints", "switch_profile", "connect", "disconnect", "refresh_public_ip", "get_logs",
         "get_routing", "add_routing_entries", "remove_routing_entries", "set_routing_mode", "set_local_vpn_proxy",
         "get_proxy_rules", "add_proxy_rules", "remove_proxy_rules", "move_proxy_rule", "set_proxy_default_action",
         "check_route"]
ROUTING_WRITES = ["add_routing_entries", "remove_routing_entries", "set_routing_mode", "set_local_vpn_proxy"]
# Proxy rule writes never touch the tunnel: no live_update, answered at once.
PROXY_RULE_WRITES = ["add_proxy_rules", "remove_proxy_rules", "move_proxy_rule", "set_proxy_default_action"]
ANNOTATIONS = {
    "get_status":        (True, False, True, False),
    "list_endpoints":    (True, False, True, False),
    "switch_profile":    (False, False, True, False),
    "connect":           (False, True, False, True),
    "disconnect":        (False, True, True, False),
    "refresh_public_ip": (True, False, True, True),
    "get_logs":          (True, False, True, False),
    "get_routing":            (True, False, True, False),
    "add_routing_entries":    (False, False, True, False),
    "remove_routing_entries": (False, True, True, False),
    "set_routing_mode":       (False, True, True, False),
    "set_local_vpn_proxy":    (False, False, True, False),
    "get_proxy_rules":          (True, False, True, False),
    "add_proxy_rules":          (False, False, True, False),
    "remove_proxy_rules":       (False, True, True, False),
    "move_proxy_rule":          (False, False, True, False),
    "set_proxy_default_action": (False, True, True, False),
    # Open world: it looks the name up in DNS.
    "check_route":              (True, False, True, True),
}
# Each tool's permission category (plan D1); tools/list carries it in _meta and in the
# description's last sentence.
META_CATEGORY = "me.kairyu.anywayconnect/category"
CATEGORIES = {
    "get_status": "read", "list_endpoints": "read", "get_routing": "read", "get_logs": "read",
    "switch_profile": "settings", "add_routing_entries": "settings", "remove_routing_entries": "settings",
    "set_routing_mode": "settings", "set_local_vpn_proxy": "settings", "refresh_public_ip": "settings",
    "connect": "control", "disconnect": "control",
    "get_proxy_rules": "read", "add_proxy_rules": "settings", "remove_proxy_rules": "settings",
    "move_proxy_rule": "settings", "set_proxy_default_action": "settings",
    "check_route": "read",
}
UNSIGNED = "isn't signed with a Developer ID"
TURNED_ON = "is turned on"


INACTIVE_HINT = "uses Include mode, so its Exclude list has no effect until the profile is switched to Exclude mode"
UNCHANGED = "This call changed nothing, so it sent nothing to the connected VPN."
def ok(cond, what):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("PASS: " + what)
    else:
        FAIL += 1
        print("FAIL: " + what)
    sys.stdout.flush()
    return cond


def die(msg):
    print("error: " + msg, file=sys.stderr)
    sys.exit(2)


def codesign_info(path):
    r = subprocess.run(["codesign", "-dvv", path], capture_output=True, text=True)
    info = {}
    for line in (r.stdout + r.stderr).splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            info.setdefault(k, v)
    return info


def assert_identity(path, identifier, adhoc):
    """Refuse to spawn anything that is not exactly the test identity expected."""
    info = codesign_info(path)
    good = info.get("Identifier") == identifier
    if adhoc:
        good = good and info.get("Signature") == "adhoc" and info.get("TeamIdentifier") == "not set"
    else:
        good = good and info.get("TeamIdentifier", "not set") != "not set"
    if not good:
        die("%s does not carry the test identity %s (%s): %s" % (
            path, identifier, "ad-hoc" if adhoc else "Developer ID", info))
    if not identifier.startswith("me.kairyu.anywayconnect.mcp") or identifier in (
            "me.kairyu.anywayconnect", "me.kairyu.anywayconnect.mcp"):
        die("refusing a non-test identifier: " + identifier)


def ps_field(pid, field):
    r = subprocess.run(["ps", "-o", field + "=", "-p", str(pid)], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


class Helper:
    """The helper over stdio. With `via` (an argv prefix such as [launcher] or
    ["/bin/sh", "-c", ...]) it is started through that process, which becomes its
    parent, the AI assistant host the app identifies. `pid` is then the helper's own
    pid, resolved from the launcher's children and checked by command line, so every
    per-process check (lsof, ppid) looks at the helper and never at the launcher."""

    def __init__(self, path, stderr_path=None, via=None):
        self.err = open(stderr_path, "ab") if stderr_path else subprocess.DEVNULL
        argv = (via + [path]) if via and via[0] != "/bin/sh" else (via or [path])
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.err, bufsize=0)
        self.buf = b""
        self.next_id = 1
        self.path = path
        self.launcher_pid = None
        self._pid = self.p.pid
        if via:
            self.launcher_pid = self.p.pid
            child = None
            # A freshly signed binary's first exec was measured at 0.75 s (code
            # signature assessment), so allow 5 s.
            deadline = time.time() + 5.0
            while time.time() < deadline and child is None:
                r = subprocess.run(["pgrep", "-P", str(self.launcher_pid)], capture_output=True, text=True)
                for c in r.stdout.split():
                    if ps_field(c, "command") == path:
                        child = int(c)
                if child is None:
                    time.sleep(0.05)
            if child is None:
                die("could not resolve the helper behind launcher pid %d (%s)" % (self.launcher_pid, argv))
            self._pid = child

    @property
    def pid(self):
        return self._pid

    def send_raw(self, data):
        self.p.stdin.write(data)
        self.p.stdin.flush()

    def send(self, obj):
        self.send_raw(json.dumps(obj).encode() + b"\n")

    def recv(self, timeout=20.0):
        deadline = time.time() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.time()
            if left <= 0:
                return None
            r, _, _ = select.select([self.p.stdout], [], [], left)
            if not r:
                return None
            chunk = os.read(self.p.stdout.fileno(), 65536)
            if not chunk:
                return None
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def request(self, method, params=None, rid=None):
        if rid is None:
            rid = self.next_id
            self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        resp = self.recv()
        if resp is None:
            ok(False, "%s got a reply" % method)
            return {}
        if resp.get("id") != rid:
            ok(False, "%s reply carries id %r (got %r)" % (method, rid, resp.get("id")))
        return resp

    def close(self, timeout=2.0):
        """stdin EOF must end the helper with status 0 within `timeout`."""
        try:
            self.p.stdin.close()
        except Exception:
            pass
        try:
            rc = self.p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
            rc = None
        if self.err is not subprocess.DEVNULL:
            self.err.close()
        return rc


def modern_meta(extra=None):
    m = {META_V: MODERN, META_C: {}}
    if extra:
        m.update(extra)
    return m


def err_code(resp):
    return (resp.get("error") or {}).get("code")


def tool_text(resp):
    r = resp.get("result") or {}
    c = r.get("content") or [{}]
    return c[0].get("text", "")


def is_error_result(resp):
    r = resp.get("result") or {}
    return r.get("isError") is True and "structuredContent" not in r


# ── Minimal JSON Schema check (type, enum, properties, required, items,
#    additionalProperties false) — enough for our own outputSchemas.

def schema_ok(value, schema, path="$"):
    t = schema.get("type")
    types = t if isinstance(t, list) else ([t] if t else [])
    def is_type(v, ty):
        return {
            "object": isinstance(v, dict),
            "array": isinstance(v, list),
            "string": isinstance(v, str),
            "boolean": isinstance(v, bool),
            "integer": isinstance(v, int) and not isinstance(v, bool),
            "null": v is None,
        }.get(ty, False)
    if types and not any(is_type(value, ty) for ty in types):
        return "%s: %r is not %s" % (path, value, types)
    if "enum" in schema and value not in schema["enum"]:
        return "%s: %r not in %s" % (path, value, schema["enum"])
    if isinstance(value, dict) and "properties" in schema:
        for k in schema.get("required", []):
            if k not in value:
                return "%s: missing %s" % (path, k)
        for k, v in value.items():
            if k not in schema["properties"]:
                if schema.get("additionalProperties") is False:
                    return "%s: unexpected key %s" % (path, k)
                continue
            e = schema_ok(v, schema["properties"][k], path + "." + k)
            if e:
                return e
    if isinstance(value, list) and "items" in schema:
        for i, v in enumerate(value):
            e = schema_ok(v, schema["items"], "%s[%d]" % (path, i))
            if e:
                return e
    return None


# ── Protocol test (ad-hoc copy, CI) ─────────────────────────────────────────

def check_tools_list(resp, modern):
    r = resp.get("result") or {}
    tools = r.get("tools") or []
    ok([t.get("name") for t in tools] == TOOLS, "tools/list names the eighteen tools in order")
    for t in tools:
        n = t.get("name")
        for key in ("inputSchema", "outputSchema"):
            s = t.get(key) or {}
            ok(s.get("type") == "object" and s.get("additionalProperties") is False,
               "%s.%s is an object schema with additionalProperties false" % (n, key))
        a = t.get("annotations") or {}
        got = (a.get("readOnlyHint"), a.get("destructiveHint"), a.get("idempotentHint"), a.get("openWorldHint"))
        ok(got == ANNOTATIONS.get(n), "%s annotations %r" % (n, got))
        ok(isinstance(t.get("title"), str) and isinstance(t.get("description"), str),
           "%s has a title and description" % n)
        meta = t.get("_meta") or {}
        ok(meta == {META_CATEGORY: CATEGORIES.get(n)}, "%s _meta category %r" % (n, meta.get(META_CATEGORY)))
        ok((t.get("description") or "").endswith(" AnywayConnect permission: %s." % CATEGORIES.get(n)),
           "%s description ends with its permission sentence" % n)
    by = {t.get("name"): t for t in tools}
    sp = by.get("switch_profile") or {}
    ins = sp.get("inputSchema") or {}
    pp = (ins.get("properties") or {}).get("profile") or {}
    ok(list((ins.get("properties") or {}).keys()) == ["profile"] and ins.get("required") == ["profile"]
       and (pp.get("type"), pp.get("minLength"), pp.get("maxLength")) == ("string", 1, 200),
       "switch_profile inputSchema: one required string 'profile', 1-200 characters")
    out = sp.get("outputSchema") or {}
    prof = (out.get("properties") or {}).get("profile") or {}
    ok(out.get("required") == ["changed", "profile", "message"] and prof.get("additionalProperties") is False
       and sorted(prof.get("required", [])) == ["endpoint_count", "id", "name"],
       "switch_profile outputSchema: changed, profile {id, name, endpoint_count}, message")
    lp = (((by.get("list_endpoints") or {}).get("outputSchema") or {}).get("properties") or {}).get("profiles") or {}
    items = lp.get("items") or {}
    ok(lp.get("type") == "array" and items.get("additionalProperties") is False
       and sorted(items.get("required", [])) == ["active", "endpoint_count", "id", "name"],
       "list_endpoints outputSchema: profiles are {id, name, active, endpoint_count} objects")
    ph = (((by.get("get_status") or {}).get("outputSchema") or {}).get("properties") or {}).get("privileged_helper") or {}
    php = ph.get("properties") or {}
    ok(sorted(php.keys()) == ["detail", "method", "ready"] and ph.get("required") == ["method", "ready"]
       and ph.get("additionalProperties") is False
       and (php.get("method") or {}).get("enum") == ["daemon", "root_helper", "none"],
       "get_status outputSchema: privileged_helper is {method daemon|root_helper|none, ready, detail?}")
    for n in ("get_status", "refresh_public_ip"):
        os_ = (by.get(n) or {}).get("outputSchema") or {}
        pi = (os_.get("properties") or {}).get("public_ips") or {}
        ok(set((pi.get("properties") or {}).keys()) == {"direct", "vpn"} and "public_ips" not in (os_.get("required") or []),
           "%s outputSchema: optional public_ips {direct, vpn}" % n)
    ok("root_helper_installed" not in json.dumps(tools), "tools/list has no root_helper_installed")
    for n in ("add_routing_entries", "remove_routing_entries"):
        ins = (by.get(n) or {}).get("inputSchema") or {}
        props = ins.get("properties") or {}
        e = props.get("entries") or {}
        ok(sorted(props.keys()) == ["entries", "mode", "profile"] and ins.get("required") == ["entries"]
           and (e.get("type"), e.get("minItems"), e.get("maxItems")) == ("array", 1, 20)
           and (e.get("items") or {}).get("maxLength") == 255
           and (props.get("mode") or {}).get("enum") == ["exclude", "include"]
           and (props.get("profile") or {}).get("maxLength") == 200,
           "%s inputSchema: entries 1-20 strings of at most 255, optional mode exclude|include, optional profile" % n)
    gr = (by.get("get_routing") or {}).get("inputSchema") or {}
    ok(sorted((gr.get("properties") or {}).keys()) == ["include_server_routes", "include_session_routes", "profile"]
       and gr.get("required") == [],
       "get_routing inputSchema: optional profile, include_server_routes and include_session_routes")
    sm = (by.get("set_routing_mode") or {}).get("inputSchema") or {}
    ok(sm.get("required") == ["mode"] and ((sm.get("properties") or {}).get("mode") or {}).get("enum") == ["exclude", "include"],
       "set_routing_mode inputSchema: required mode exclude|include")
    gl = (by.get("get_logs") or {}).get("inputSchema") or {}
    src = (gl.get("properties") or {}).get("source") or {}
    ses = (gl.get("properties") or {}).get("session") or {}
    ok(sorted((gl.get("properties") or {}).keys()) == ["lines", "session", "source"] and gl.get("required") == []
       and src.get("enum") == ["connection", "helper", "helper_previous"] and src.get("default") == "connection"
       and ses.get("type") == "string" and ses.get("default") == "current",
       "get_logs inputSchema: optional lines, source connection|helper|helper_previous (default connection) "
       "and session (default current)")
    ok("deprecated" in (by.get("get_logs") or {}).get("description", ""),
       "get_logs description says helper_previous is deprecated")
    ok("privileged helper" in (by.get("get_logs") or {}).get("description", ""),
       "get_logs description names the privileged helper's log")
    sx = (by.get("set_local_vpn_proxy") or {}).get("inputSchema") or {}
    ok(sx.get("required") == ["enabled"] and ((sx.get("properties") or {}).get("enabled") or {}).get("type") == "boolean",
       "set_local_vpn_proxy inputSchema: required boolean enabled")
    gp = (by.get("get_proxy_rules") or {}).get("inputSchema") or {}
    ok(list((gp.get("properties") or {}).keys()) == ["profile"] and gp.get("required") == [],
       "get_proxy_rules inputSchema: optional profile only")
    ap = (by.get("add_proxy_rules") or {}).get("inputSchema") or {}
    rl = (ap.get("properties") or {}).get("rules") or {}
    it = rl.get("items") or {}
    ok(sorted((ap.get("properties") or {}).keys()) == ["profile", "rules"] and ap.get("required") == ["rules"]
       and (rl.get("type"), rl.get("minItems"), rl.get("maxItems")) == ("array", 1, 20)
       and it.get("required") == ["pattern", "action"] and it.get("additionalProperties") is False
       and ((it.get("properties") or {}).get("pattern") or {}).get("maxLength") == 255
       and ((it.get("properties") or {}).get("action") or {}).get("enum") == ["proxy", "direct"],
       "add_proxy_rules inputSchema: rules 1-20 objects of exactly {pattern (<=255), action proxy|direct}")
    rp = (by.get("remove_proxy_rules") or {}).get("inputSchema") or {}
    pt = (rp.get("properties") or {}).get("patterns") or {}
    ok(sorted((rp.get("properties") or {}).keys()) == ["patterns", "profile"] and rp.get("required") == ["patterns"]
       and (pt.get("type"), pt.get("minItems"), pt.get("maxItems")) == ("array", 1, 20)
       and (pt.get("items") or {}).get("maxLength") == 255,
       "remove_proxy_rules inputSchema: patterns 1-20 strings of at most 255")
    mp = (by.get("move_proxy_rule") or {}).get("inputSchema") or {}
    to = (mp.get("properties") or {}).get("to") or {}
    ok(sorted((mp.get("properties") or {}).keys()) == ["pattern", "profile", "to"] and mp.get("required") == ["pattern", "to"]
       and (to.get("type"), to.get("minimum"), to.get("maximum")) == ("integer", 0, 511),
       "move_proxy_rule inputSchema: pattern and to (integer 0-511)")
    sd = (by.get("set_proxy_default_action") or {}).get("inputSchema") or {}
    ok(sd.get("required") == ["action"] and ((sd.get("properties") or {}).get("action") or {}).get("enum") == ["proxy", "direct"],
       "set_proxy_default_action inputSchema: required action proxy|direct")
    for n in ["get_proxy_rules"] + PROXY_RULE_WRITES:
        props = ((by.get(n) or {}).get("outputSchema") or {}).get("properties") or {}
        ok("live_update" not in props and "rules" in props, "%s outputSchema: rules, no live_update" % n)
    gro = ((by.get("get_routing") or {}).get("outputSchema") or {}).get("properties") or {}
    ok("rules" not in gro and sorted(((gro.get("local_proxy") or {}).get("properties") or {}).keys()) == ["enabled", "port"],
       "get_routing outputSchema: local_proxy {enabled, port}, no rules")
    sro = gro.get("session_routes") or {}
    sre = ((sro.get("properties") or {}).get("entries") or {}).get("items") or {}
    ok(sorted(sre.get("required") or []) == ["added", "added_source", "destination", "last_answer", "owner", "path", "state"]
       and ((sre.get("properties") or {}).get("added") or {}).get("type") == ["string", "null"]
       and "ISO 8601" in (((sre.get("properties") or {}).get("last_answer") or {}).get("description") or ""),
       "get_routing outputSchema: session_routes entries with added and last_answer, ISO 8601 or null")
    for n in ["get_routing"] + ROUTING_WRITES:
        lu = (((by.get(n) or {}).get("outputSchema") or {}).get("properties") or {}).get("live_update") or {}
        st = (lu.get("properties") or {}).get("state") or {}
        ok(st.get("enum") == ["not_connected", "pending", "applied", "up_to_date", "needs_reconnect", "refused", "other_profile"]
           and "reconnect_required" in (lu.get("required") or []),
           "%s outputSchema: live_update with its seven states and reconnect_required" % n)
    if modern:
        ok(r.get("resultType") == "complete" and r.get("ttlMs") == 3600000 and r.get("cacheScope") == "private",
           "modern tools/list carries resultType, ttlMs 3600000, cacheScope private")
        ok((r.get("_meta") or {}).get(META_S, {}).get("name") == "anyway-connect", "modern tools/list carries serverInfo _meta")
    else:
        ok("resultType" not in r and "ttlMs" not in r, "legacy tools/list carries no resultType/ttlMs")
    return tools


def protocol(helper_path):
    assert_identity(helper_path, "me.kairyu.anywayconnect.mcpproto", adhoc=True)
    h = Helper(helper_path)

    # Before initialize: tools/* refused, ping answered, server/discover needs _meta.
    r = h.request("tools/list")
    ok(err_code(r) == -32602, "tools/list before initialize -> -32602")
    r = h.request("ping")
    ok(r.get("result") == {}, "ping before initialize -> {}")
    r = h.request("server/discover")
    ok(err_code(r) == -32602, "server/discover without _meta -> -32602")

    # Legacy flow.
    r = h.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                 "clientInfo": {"name": "driver", "version": "1"}})
    res = r.get("result") or {}
    ok(res.get("protocolVersion") == "2025-11-25", "initialize 2025-11-25 echoed")
    ok(res.get("capabilities") == {"tools": {}}, "capabilities are {tools:{}}")
    si = res.get("serverInfo") or {}
    ok(si.get("name") == "anyway-connect" and si.get("title") == "AnywayConnect" and si.get("version") == "0.0.0",
       "serverInfo name/title, version 0.0.0 for a bare copy: %r" % si)
    ok("browser" in res.get("instructions", ""), "instructions mention the browser sign-in")
    ins = res.get("instructions", "")
    ok(all(x in ins for x in ("permission level", "Read only", "Read and change settings", "Full control", "Custom")),
       "instructions mention the permission levels")
    for v in ("2024-11-05", MODERN):
        r = h.request("initialize", {"protocolVersion": v, "capabilities": {}, "clientInfo": {"name": "d", "version": "1"}})
        ok((r.get("result") or {}).get("protocolVersion") == "2025-11-25", "initialize %s answered with 2025-11-25" % v)
    r = h.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "d", "version": "1"}})
    ok((r.get("result") or {}).get("protocolVersion") == "2025-06-18", "initialize 2025-06-18 echoed")
    h.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    check_tools_list(h.request("tools/list"), modern=False)

    for name, args in [("get_status", {}), ("list_endpoints", {}),
                       ("switch_profile", {"profile": "__mcp_proto_no_such_profile__"}),
                       ("connect", {"endpoint": "__mcp_proto_no_such_endpoint__"}),
                       ("disconnect", {}), ("refresh_public_ip", {}), ("get_logs", {"lines": 5}),
                       ("get_routing", {}), ("add_routing_entries", {"entries": ["github.com"]}),
                       ("remove_routing_entries", {"entries": ["github.com"], "mode": "include"}),
                       ("set_routing_mode", {"mode": "include"}), ("set_local_vpn_proxy", {"enabled": False}),
                       ("get_proxy_rules", {}), ("add_proxy_rules", {"rules": [{"pattern": "a.example", "action": "proxy"}]}),
                       ("remove_proxy_rules", {"patterns": ["a.example"]}),
                       ("move_proxy_rule", {"pattern": "a.example", "to": 0}),
                       ("set_proxy_default_action", {"action": "direct"})]:
        r = h.request("tools/call", {"name": name, "arguments": args})
        ok(is_error_result(r) and UNSIGNED in tool_text(r), "tools/call %s -> isError 'isn't signed' (fail closed)" % name)
    r = h.request("tools/call", {"name": "get_status"})
    ok(is_error_result(r) and UNSIGNED in tool_text(r), "tools/call without arguments is treated as {}")
    # Era routing: a legacy client's _meta.progressToken stays legacy.
    r = h.request("tools/call", {"name": "get_status", "arguments": {}, "_meta": {"progressToken": 1}})
    ok(is_error_result(r) and UNSIGNED in tool_text(r) and "resultType" not in r.get("result", {}),
       "legacy tools/call with _meta.progressToken -> normal legacy result, not -32602")
    r = h.request("tools/call", {"name": "get_status", "arguments": {}, "_meta": 5})
    ok(is_error_result(r) and "resultType" not in r.get("result", {}), "legacy tools/call with a non-object _meta is legacy")
    r = h.request("ping")
    ok(r.get("result") == {}, "ping -> {}")

    # Notifications and client responses get no reply: the next line is ping id 99.
    h.send({"jsonrpc": "2.0", "method": "notifications/roots/list_changed"})
    h.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 7}})
    h.send({"jsonrpc": "2.0", "id": 5, "result": {}})
    h.send({"jsonrpc": "2.0", "id": 6, "error": {"code": 1, "message": "x"}})
    h.send({"jsonrpc": "2.0", "method": "tools/call", "params": {"name": "disconnect"}})
    h.send({"jsonrpc": "2.0", "id": 99, "method": "ping"})
    r = h.recv()
    ok(r is not None and r.get("id") == 99 and r.get("result") == {},
       "notifications and client responses produce no output (next line is ping id 99)")

    # Modern flow, in the same process after initialize: still modern.
    r = h.request("server/discover", {"_meta": modern_meta()})
    res = r.get("result") or {}
    ok(res.get("resultType") == "complete", "server/discover resultType complete")
    ok(res.get("supportedVersions") == [MODERN, "2025-11-25", "2025-06-18"], "supportedVersions %r" % res.get("supportedVersions"))
    ok(res.get("ttlMs") == 3600000 and res.get("cacheScope") == "private", "server/discover ttlMs/cacheScope")
    ok(res.get("capabilities") == {"tools": {}}, "server/discover capabilities")
    ok((res.get("_meta") or {}).get(META_S, {}).get("version") == "0.0.0", "server/discover serverInfo _meta")
    check_tools_list(h.request("tools/list", {"_meta": modern_meta()}), modern=True)
    r = h.request("tools/call", {"name": "get_status", "arguments": {}, "_meta": modern_meta()})
    ok(is_error_result(r) and r["result"].get("resultType") == "complete", "modern tools/call carries resultType")
    r = h.request("tools/list", {"_meta": {META_V: "1900-01-01", META_C: {}}})
    e = r.get("error") or {}
    ok(e.get("code") == -32022 and (e.get("data") or {}).get("supported") == [MODERN, "2025-11-25", "2025-06-18"]
       and (e.get("data") or {}).get("requested") == "1900-01-01", "unsupported version -> -32022 with data")
    r = h.request("tools/list", {"_meta": {META_V: "2025-11-25", META_C: {}}})
    ok(err_code(r) == -32022, "a legacy version in per-request _meta -> -32022 (legacy is reached via initialize)")
    r = h.request("tools/list", {"_meta": {META_V: MODERN}})
    ok(err_code(r) == -32602, "modern request without clientCapabilities -> -32602")
    r = h.request("tools/list", {"_meta": {META_V: 5, META_C: {}}})
    ok(err_code(r) == -32602, "modern request with a non-string version -> -32602")
    r = h.request("ping", {"_meta": modern_meta()})
    ok(err_code(r) == -32601, "ping with modern _meta -> -32601")
    r = h.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "d", "version": "1"},
                                 "_meta": modern_meta()})
    ok(err_code(r) == -32601, "initialize with modern _meta -> -32601 (modern routing wins)")

    # JSON-RPC errors.
    h.send_raw(b"this is not json\n")
    r = h.recv()
    ok(err_code(r) == -32700 and "id" not in r, "garbage -> -32700, id omitted")
    h.send_raw(b"[]\n")
    r = h.recv()
    ok(err_code(r) == -32600 and "id" not in r, "[] (batch) -> -32600")
    h.send_raw(b"5\n")
    ok(err_code(h.recv()) == -32600, "a bare number -> -32600")
    h.send({"jsonrpc": "1.0", "id": 1, "method": "ping"})
    r = h.recv()
    ok(err_code(r) == -32600 and r.get("id") == 1, "jsonrpc 1.0 -> -32600 with id")
    for bad in (1.5, True, None, {"a": 1}, 9223372036854775808):
        h.send({"jsonrpc": "2.0", "id": bad, "method": "ping"})
        r = h.recv()
        ok(err_code(r) == -32600 and "id" not in r, "id %r -> -32600, id omitted" % (bad,))
    h.send_raw(b'{"jsonrpc":"2.0","id":5.0,"method":"ping"}\n')
    ok(err_code(h.recv()) == -32600, "id 5.0 -> -32600")
    r = h.request("ping", rid="str-id")
    ok(r.get("id") == "str-id" and r.get("result") == {}, "string id echoed")
    r = h.request("ping", rid=9223372036854775807)
    ok(r.get("id") == 9223372036854775807, "Int64.max id echoed unchanged")
    h.send({"jsonrpc": "2.0", "id": 3, "method": 7})
    ok(err_code(h.recv()) == -32600, "non-string method -> -32600")
    r = h.request("no/such/method")
    ok(err_code(r) == -32601, "unknown method -> -32601")
    r = h.request("tools/call", {"name": "no_such_tool", "arguments": {}})
    ok(err_code(r) == -32602, "unknown tool -> -32602")
    r = h.request("tools/call", {"arguments": {}})
    ok(err_code(r) == -32602, "tools/call without name -> -32602")
    for a in (5, None, [1]):
        r = h.request("tools/call", {"name": "get_status", "arguments": a})
        ok(err_code(r) == -32602, "arguments %r -> -32602" % (a,))
    r = h.request("tools/list", {"cursor": "x"})
    ok(err_code(r) == -32602, "tools/list with a cursor -> -32602")
    r = h.request("ping", [1, 2])
    ok(err_code(r) == -32602, "non-object params -> -32602")
    r = h.request("initialize", {"capabilities": {}})
    ok(err_code(r) == -32602, "initialize without protocolVersion -> -32602")

    # Bad tool arguments: isError naming the field, before the identity check.
    for name, args, field in [
            ("connect", {}, "endpoint"), ("connect", {"endpoint": ""}, "endpoint"),
            ("connect", {"endpoint": "a\u0007"}, "endpoint"), ("connect", {"endpoint": "x" * 201}, "endpoint"),
            ("connect", {"endpoint": 5}, "endpoint"),
            ("get_logs", {"lines": 0}, "lines"), ("get_logs", {"lines": 501}, "lines"),
            ("get_logs", {"lines": "5"}, "lines"), ("get_logs", {"lines": True}, "lines"),
            ("get_logs", {"source": "both"}, "source"), ("get_logs", {"source": 5}, "source"),
            ("get_logs", {"source": None}, "source"), ("get_logs", {"source": "Helper"}, "source"),
            ("get_logs", {"source": "helper", "lines": 0}, "lines"),
            ("get_logs", {"session": "3"}, "session"), ("get_logs", {"session": "previous"}, "session"),
            ("get_logs", {"session": 3}, "session"), ("get_logs", {"session": None}, "session"),
            ("get_logs", {"source": "helper_previous", "session": "2"}, "session"),
            ("get_status", {"x": 1}, "x"), ("connect", {"endpoint": "a", "extra": 1}, "extra"),
            ("switch_profile", {}, "profile"), ("switch_profile", {"profile": ""}, "profile"),
            ("switch_profile", {"profile": 5}, "profile"), ("switch_profile", {"profile": None}, "profile"),
            ("switch_profile", {"profile": ["Work"]}, "profile"), ("switch_profile", {"profile": "x" * 201}, "profile"),
            ("switch_profile", {"profile": "a\u0007"}, "profile"),
            ("switch_profile", {"profile": "Work", "extra": 1}, "extra"),
            ("switch_profile", {"name": "Work"}, "name"),
            ("get_routing", {"profile": ""}, "profile"), ("get_routing", {"include_server_routes": 1}, "include_server_routes"),
            ("get_routing", {"include_server_routes": "yes"}, "include_server_routes"), ("get_routing", {"mode": "include"}, "mode"),
            ("get_routing", {"include_session_routes": "yes"}, "include_session_routes"),
            ("add_routing_entries", {}, "entries"), ("add_routing_entries", {"entries": []}, "entries"),
            ("add_routing_entries", {"entries": "github.com"}, "entries"),
            ("add_routing_entries", {"entries": ["a.example"] * 21}, "entries"),
            ("add_routing_entries", {"entries": [""]}, "entries"), ("add_routing_entries", {"entries": [5]}, "entries"),
            ("add_routing_entries", {"entries": ["x" * 256]}, "entries"),
            ("add_routing_entries", {"entries": ["a.example\n"]}, "entries"),
            ("add_routing_entries", {"entries": ["a.example"], "mode": "proxy"}, "mode"),
            ("add_routing_entries", {"entries": ["a.example"], "enabled": True}, "enabled"),
            ("remove_routing_entries", {"entries": None}, "entries"),
            ("remove_routing_entries", {"entries": ["a.example"], "profile": 5}, "profile"),
            ("set_routing_mode", {}, "mode"), ("set_routing_mode", {"mode": "both"}, "mode"),
            ("set_routing_mode", {"mode": "include", "entries": ["a"]}, "entries"),
            ("set_local_vpn_proxy", {}, "enabled"), ("set_local_vpn_proxy", {"enabled": 1}, "enabled"),
            ("set_local_vpn_proxy", {"enabled": "on"}, "enabled"), ("set_local_vpn_proxy", {"enabled": None}, "enabled"),
            ("get_proxy_rules", {"mode": "include"}, "mode"), ("get_proxy_rules", {"profile": ""}, "profile"),
            ("add_proxy_rules", {}, "rules"), ("add_proxy_rules", {"rules": []}, "rules"),
            ("add_proxy_rules", {"rules": ["a.example"]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "a.example", "action": "proxy"}] * 21}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "a.example"}]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "a.example", "action": "proxy", "x": 1}]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "", "action": "proxy"}]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "x" * 256, "action": "proxy"}]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "a.example\n", "action": "proxy"}]}, "rules"),
            ("add_proxy_rules", {"rules": [{"pattern": "a.example", "action": "vpn"}]}, "action"),
            ("add_proxy_rules", {"entries": ["a.example"]}, "entries"),
            ("remove_proxy_rules", {}, "patterns"), ("remove_proxy_rules", {"patterns": "a.example"}, "patterns"),
            ("remove_proxy_rules", {"patterns": [5]}, "patterns"), ("remove_proxy_rules", {"patterns": [""]}, "patterns"),
            ("move_proxy_rule", {"to": 0}, "pattern"), ("move_proxy_rule", {"pattern": "a.example"}, "to"),
            ("move_proxy_rule", {"pattern": "a.example", "to": -1}, "to"),
            ("move_proxy_rule", {"pattern": "a.example", "to": 512}, "to"),
            ("move_proxy_rule", {"pattern": "a.example", "to": "1"}, "to"),
            ("move_proxy_rule", {"pattern": "a.example", "to": 1.5}, "to"),
            ("move_proxy_rule", {"pattern": "a.example", "to": True}, "to"),
            ("set_proxy_default_action", {}, "action"), ("set_proxy_default_action", {"action": "DIRECT"}, "action"),
            ("set_proxy_default_action", {"action": "direct", "enabled": True}, "enabled")]:
        r = h.request("tools/call", {"name": name, "arguments": args})
        ok(is_error_result(r) and ("'%s'" % field) in tool_text(r) and UNSIGNED not in tool_text(r),
           "%s %s -> isError naming '%s'" % (name, json.dumps(args)[:40], field))
    h.send_raw(b'{"jsonrpc":"2.0","id":77,"method":"tools/call","params":{"name":"get_logs","arguments":{"lines":5.0}}}\n')
    r = h.recv()
    ok(is_error_result(r) and "'lines'" in tool_text(r), "get_logs {lines: 5.0} -> isError naming 'lines'")
    r = h.request("tools/call", {"name": "connect", "arguments": {"endpoint": "x" * 200}})
    ok(is_error_result(r) and UNSIGNED in tool_text(r), "a 200-character endpoint passes validation")
    r = h.request("tools/call", {"name": "switch_profile", "arguments": {"profile": "x" * 200}})
    ok(is_error_result(r) and UNSIGNED in tool_text(r), "a 200-character profile passes validation")
    r = h.request("tools/call", {"name": "add_routing_entries", "arguments": {"entries": ["x" * 255] * 20, "profile": "x" * 200}})
    ok(is_error_result(r) and UNSIGNED in tool_text(r), "20 entries of 255 characters pass the wire check")

    # Oversized line, then still alive.
    h.send_raw(b'{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":"' + b"a" * 70000 + b'"}}\n')
    r = h.recv()
    ok(err_code(r) == -32600 and "65536" in (r.get("error") or {}).get("message", ""), "70 000-byte line -> -32600")
    ok(h.request("ping").get("result") == {}, "ping still answers after the oversized line")
    h.send_raw(b"a" * 200000)  # no newline yet: answered once, discarded to the newline
    h.send_raw(b"\n")
    r = h.recv()
    ok(err_code(r) == -32600, "200 000 bytes without a newline -> one -32600")
    ok(h.request("ping").get("result") == {}, "ping still answers after the discarded line")

    t0 = time.time()
    rc = h.close()
    ok(rc == 0 and time.time() - t0 < 2.0, "stdin EOF -> exit status 0 within 2 s (rc=%r)" % rc)


# ── End-to-end with the stub host (local) ──────────────────────────────────

class E2E:
    def __init__(self, a):
        self.a = a
        self.helper = a["helper"]
        self.sock = a["sock"]
        self.host_log = a["host_log"]
        self.host_pid = int(a["host_pid"])
        self.last_call = 0.0
        self.latency = {}
        self.tools = {}
        self.burst_started = False

    def pace(self):
        wait = 0.7 - (time.time() - self.last_call)
        if wait > 0:
            time.sleep(wait)
        self.last_call = time.time()

    def call(self, h, name, args=None, modern=False):
        self.pace()
        params = {"name": name}
        if args is not None:
            params["arguments"] = args
        if modern:
            params["_meta"] = modern_meta()
        t0 = time.time()
        r = h.request("tools/call", params)
        self.latency.setdefault(name, []).append(time.time() - t0)
        res = r.get("result") or {}
        if "rate_limited" in tool_text(r) and not self.burst_started:
            ok(False, "unexpected rate_limited before the burst test: " + name)
        if modern:
            ok(res.get("resultType") == "complete" and META_S in (res.get("_meta") or {}),
               "modern %s carries resultType complete and serverInfo" % name)
        if res.get("isError") is False:
            schema = (self.tools.get(name) or {}).get("outputSchema")
            if schema:
                e = schema_ok(res.get("structuredContent"), schema)
                ok(e is None, "%s structuredContent matches its outputSchema%s" % (name, "" if e is None else ": " + e))
        return r

    def sc(self, r):
        return (r.get("result") or {}).get("structuredContent") or {}

    def settle(self, h, modern=False):
        deadline = time.time() + 6
        state = None
        while time.time() < deadline:
            state = self.sc(self.call(h, "get_status", {}, modern)).get("state")
            if state in ("connected", "disconnected"):
                return state
        return state

    def stub_actions(self):
        """The stub's connect/disconnect lines in host.log: switch_profile must add none."""
        try:
            with open(self.host_log, errors="replace") as f:
                return sum(1 for l in f if "stub: connect" in l or "stub: disconnect" in l)
        except OSError:
            return -1

    def switch(self, h, profile, modern=False):
        before = self.stub_actions()
        r = self.call(h, "switch_profile", {"profile": profile}, modern)
        ok(self.stub_actions() == before and before >= 0,
           "switch_profile %r called neither the stub's connect nor its disconnect" % profile)
        return r

    def deny_lines(self):
        try:
            with open(self.host_log, errors="replace") as f:
                return [l for l in f if "MCP: DENY" in l]
        except OSError:
            return []

    def stat(self, path):
        r = subprocess.run(["stat", "-f", "%Lp %HT", path], capture_output=True, text=True)
        return (r.stdout.strip(), r.returncode)

    def wait_socket(self, present, timeout=3.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if os.path.exists(self.sock) == present:
                return True
            time.sleep(0.1)
        return os.path.exists(self.sock) == present

    def legacy_init(self, h, expect_version=True):
        r = h.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                     "clientInfo": {"name": "e2e", "version": "1"}})
        if expect_version:
            ok((r.get("result") or {}).get("serverInfo", {}).get("version") == "9.9.9",
               "serverInfo.version is the host's 9.9.9 (Bundle.main is the enclosing app)")
        h.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        tl = h.request("tools/list")
        self.tools = {t["name"]: t for t in (tl.get("result") or {}).get("tools", [])}

    def run(self):
        h = self.suite_off_on()
        self.suite_a(h)
        self.suite_b(h)
        self.suite_legacy(h)
        self.suite_routing()
        self.suite_modern()
        self.suite_d()
        self.suite_e()
        self.suite_f()
        self.suite_g()
        self.suite_h()
        self.suite_p()
        print("--- I: security, updated code and the rate limit, through the approved launcher ---")
        self.suite_security()
        self.suite_updated_rate()

    # ── Approval plumbing ──

    LAUNCH_ID = "me.kairyu.anywayconnect.mcpe2e.launcher"

    def key(self, ident):
        return "v1:team:%s:%s" % (self.a["team"], ident)

    def log_size(self):
        return os.path.getsize(self.host_log)

    def log_text(self, start=0):
        with open(self.host_log, "rb") as f:
            f.seek(start)
            return f.read().decode(errors="replace")

    def asks(self, sub=""):
        return [l for l in self.log_text().splitlines() if "stub-prompt: ask" in l and sub in l]

    def ctl(self, *lines):
        tmp = self.a["ctl"] + ".tmp"
        with open(tmp, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, self.a["ctl"])
        os.kill(self.host_pid, signal.SIGUSR2)
        time.sleep(0.3)

    def spawn(self, name, ident=None, adhoc=False, init=True):
        """A helper started through bin/<name>, whose identity is asserted first."""
        path = os.path.join(self.a["bin"], name)
        if ident is None:
            ident = {"launcher": self.LAUNCH_ID, "launcher-b": self.LAUNCH_ID + "b",
                     "launcher-p": self.LAUNCH_ID + "p", "launcher-adhoc": self.LAUNCH_ID + "adhoc"}[name]
            adhoc = name == "launcher-adhoc"
        assert_identity(path, ident, adhoc=adhoc)
        h = Helper(self.helper, self.a.get("helper_err"), via=[path])
        if init:
            self.legacy_init(h, expect_version=False)
        return h

    def gated(self, h, name, args=None):
        """A tools/call that may be refused by the gate: paced, not counted for latency."""
        self.pace()
        t0 = time.time()
        r = h.request("tools/call", {"name": name, "arguments": {} if args is None else args})
        return r, time.time() - t0

    def store(self):
        try:
            with open(self.a["store"]) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def sha(self):
        r = subprocess.run(["shasum", "-a", "256", self.a["store"]], capture_output=True, text=True)
        return r.stdout.split()[0] if r.returncode == 0 else None

    def resign(self, ident, adhoc=False):
        """A copy of the pristine launcher build, signed as `ident`, ready to mv into place."""
        tmp = os.path.join(self.a["bin"], ".next")
        subprocess.run(["cp", self.a["launcher_build"], tmp], check=True)
        sign = ["codesign", "-f", "-s", "-" if adhoc else self.a["sign_id"], "--identifier", ident]
        if not adhoc:
            sign += ["--timestamp=none", "--options", "runtime"]
        r = subprocess.run(sign + [tmp], capture_output=True, text=True)
        if r.returncode != 0:
            die("codesign %s failed: %s" % (ident, r.stderr.strip()))
        assert_identity(tmp, ident, adhoc=adhoc)
        return tmp

    def cdhash(self, path):
        out = subprocess.run(["codesign", "-dvvv", path], capture_output=True, text=True).stderr
        return [l for l in out.splitlines() if l.startswith("CDHash=")]

    def restart_host(self):
        old = self.host_pid
        os.kill(old, signal.SIGTERM)
        deadline = time.time() + 5
        while time.time() < deadline and ps_field(old, "pid"):
            time.sleep(0.1)
        ok(not ps_field(old, "pid"), "old host pid %d exited" % old)
        argv = json.loads(self.a["host_cmd"])
        err = open(self.host_log, "ab")
        self.host_proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=err)
        err.close()
        new = None
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                with open(self.a["host_pid_file"]) as f:
                    cand = int(f.read().strip() or 0)
            except (OSError, ValueError):
                cand = 0
            if cand and cand != old and ("host: started pid=%d, setting on" % cand) in self.log_text() \
                    and os.path.exists(self.sock):
                new = cand
                break
            time.sleep(0.1)
        ok(new is not None, "restarted host reported 'host: started pid=%s, setting on' and the socket exists" % new)
        if new is None:
            die("the host did not restart")
        self.host_pid = new
        print("    host restarted: pid %d -> %d" % (old, new))

    TOOL_CALLS = [("get_status", {}), ("list_endpoints", {}), ("switch_profile", {"profile": "Home"}),
                  ("connect", {"endpoint": "office"}), ("disconnect", {}), ("refresh_public_ip", {}),
                  ("get_logs", {"lines": 5}), ("get_routing", {}), ("add_routing_entries", {"entries": ["gated.example"]}),
                  ("remove_routing_entries", {"entries": ["corp.example"]}), ("set_routing_mode", {"mode": "exclude"}),
                  ("set_local_vpn_proxy", {"enabled": True}), ("get_proxy_rules", {}),
                  ("add_proxy_rules", {"rules": [{"pattern": "gated.example", "action": "proxy"}]}),
                  ("remove_proxy_rules", {"patterns": ["corp.example"]}),
                  ("move_proxy_rule", {"pattern": "corp.example", "to": 0}),
                  ("set_proxy_default_action", {"action": "proxy"})]

    def declined_text(self, name):
        today = time.strftime("%Y-%m-%d", time.gmtime())
        return ("AnywayConnect is set to not allow \u201c%s\u201d (Not allowed since %s). To change this, "
                "open AnywayConnect's Settings \u25b8 AI Assistants and choose an access level for \u201c%s\u201d, "
                "then call this tool again." % (name, today, name))

    # ── A ──
    def suite_a(self, h):
        print("--- A: first use asks once; concurrent calls share the prompt ---")
        self.ctl("mode hold")
        k = self.key(self.LAUNCH_ID)
        r, dt = self.gated(h, "get_status")
        print("    pending after %.2f s: %s" % (dt, tool_text(r)))
        ok(is_error_result(r) and tool_text(r).startswith("Waiting for approval in AnywayConnect"),
           "first call from an unknown host -> 'Waiting for approval in AnywayConnect'")
        ok(3.0 <= dt <= 4.5, "it waited the 3 s approval wait and did not hang (%.2f s)" % dt)
        a = self.asks()
        ok(len(a) == 1 and ("key=%s kind=signed" % k) in a[0], "exactly one ask, key=%s kind=signed" % k)
        if a:
            print("    host.log: " + a[0].split("stub-prompt: ", 1)[-1])
        h2, h3 = self.spawn("launcher"), self.spawn("launcher")
        for x in (h2, h3):
            x.send({"jsonrpc": "2.0", "id": 900, "method": "tools/call", "params": {"name": "get_status", "arguments": {}}})
        time.sleep(1.0)
        self.ctl("answer allow")
        r2, r3 = h2.recv(), h3.recv()
        ok(all(x is not None and (x.get("result") or {}).get("isError") is False for x in (r2, r3)),
           "two concurrent calls both succeed after Allow")
        ok(len(self.asks()) == 1, "still one ask: the concurrent calls shared the prompt")
        ok(self.sc(self.call(h, "get_status", {})).get("state") == "disconnected", "a further call succeeds")
        ok(len(self.asks()) == 1, "and asks nothing")
        st, sd = self.stat(self.a["store"])[0], self.stat(os.path.dirname(self.a["store"]))[0]
        print("    stat store -> %s, state/ -> %s" % (st, sd))
        ok(st == "600 Regular File" and sd == "700 Directory", "store 600 Regular File in a 700 Directory")
        j = self.store() or {}
        hs = j.get("hosts") or []
        ok(j.get("version") == 1 and len(hs) == 1 and hs[0].get("kind") == "signed" and hs[0].get("decision") == "allowed"
           and hs[0].get("key") == k, "store holds one signed, allowed record for the launcher")
        ok(h2.close() == 0 and h3.close() == 0, "the extra helpers exit 0")

    # ── B ──
    def suite_b(self, h):
        print("--- B: answers persist across a restart of the host ---")
        n = len(self.asks())
        self.restart_host()
        ok(self.sc(self.call(h, "get_status", {})).get("state") == "disconnected", "after the restart: allowed")
        ok(len(self.asks()) == n, "no ask after the restart")

    # ── D ──
    def suite_d(self):
        print("--- D: decline, and every tool is gated ---")
        self.ctl("mode decline")
        kb = self.key(self.LAUNCH_ID + "b")
        hb = self.spawn("launcher-b")
        r, dt = self.gated(hb, "get_status")
        want = self.declined_text("launcher-b")
        print("    declined: " + tool_text(r))
        ok(is_error_result(r) and tool_text(r) == want, "first call -> approval_declined, exact text naming Settings \u25b8 AI Assistants")
        ok(len(self.asks("key=%s kind=signed" % kb)) == 1, "asked once about launcher-b")
        r, dt = self.gated(hb, "get_status")
        ok(is_error_result(r) and tool_text(r) == want and dt < 1.0, "the next call is refused at once (%.2f s)" % dt)
        ok(len(self.asks("key=%s " % kb)) == 1, "no new ask for a stored decline")
        size0 = self.log_size()
        for name, args in self.TOOL_CALLS:
            r, _ = self.gated(hb, name, args)
            ok(is_error_result(r) and tool_text(r) == want, "declined host: %s -> approval_declined" % name)
        self.ctl("mode hold")
        kp = self.key(self.LAUNCH_ID + "p")
        hp = self.spawn("launcher-p")
        for name, args in self.TOOL_CALLS:
            r, dt = self.gated(hp, name, args)
            ok(is_error_result(r) and tool_text(r).startswith("Waiting for approval in AnywayConnect") and 2.9 <= dt <= 4.5,
               "unapproved host: %s -> approval_pending after %.2f s" % (name, dt))
        ok(len(self.asks("key=%s " % kp)) == 1, "one ask for launcher-p across all %d calls" % len(self.TOOL_CALLS))
        self.ctl("answer decline")
        added = self.log_text(size0)
        ok("stub: " not in added and "MCP: action" not in added,
           "none of the %d gated calls ran: no 'stub: ' or 'MCP: action' line was logged" % (2 * len(self.TOOL_CALLS)))
        hb.close()
        hp.close()
        self.suite_decide(kb)

    # ── D2 ──
    def suite_decide(self, kb):
        print("--- D2: a stored level changed in place (Settings' Access popup), no restart ---")
        self.ctl("mode hold")
        pid0 = self.host_pid
        hb = self.spawn("launcher-b")
        n = len(self.asks())
        want = self.declined_text("launcher-b")
        r, _ = self.gated(hb, "get_status")
        ok(is_error_result(r) and tool_text(r) == want, "launcher-b is declined (from D)")
        ok("choose an access level for \u201clauncher-b\u201d" in want,
           "the declined error points at changing the level in place, not at removing it")
        self.ctl("decide %s allow" % kb)
        r, dt = self.gated(hb, "get_status")
        ok((r.get("result") or {}).get("isError") is False and dt < 1.0,
           "after Allow: the same helper's next call succeeds at once (%.2f s)" % dt)
        r, _ = self.gated(hb, "get_routing")
        ok((r.get("result") or {}).get("isError") is False, "and the routing tools are allowed too")
        ok(len(self.asks()) == n, "nothing was asked")
        rec = [x for x in (self.store() or {}).get("hosts", []) if x.get("key") == kb]
        ok(len(rec) == 1 and rec[0].get("decision") == "allowed" and rec[0].get("kind") == "signed"
           and rec[0].get("requirement"), "the store holds the changed answer with its signature requirement")
        self.ctl("decide %s decline" % kb)
        r, dt = self.gated(hb, "get_status")
        ok(is_error_result(r) and tool_text(r) == want and dt < 1.0,
           "after Don't Allow: the next call is declined at once (%.2f s)" % dt)
        r, _ = self.gated(hb, "add_routing_entries", {"entries": ["decline.example"]})
        ok(is_error_result(r) and tool_text(r) == want, "a routing write from it is declined too")
        rec = [x for x in (self.store() or {}).get("hosts", []) if x.get("key") == kb]
        ok(len(rec) == 1 and rec[0].get("decision") == "declined", "the store holds the decline again")
        ok(self.host_pid == pid0 and ps_field(pid0, "pid"), "the host was never restarted")
        ok(len([l for l in self.log_text().splitlines() if "approval %s changed to" % kb in l]) == 2,
           "the host logged both changes ('approval <key> changed to … in Settings')")
        hb.close()

    # ── P ──
    LEVEL_NAMES = {"not_allowed": "Not allowed", "read_only": "Read only",
                   "read_and_settings": "Read and change settings", "full_control": "Full control", "custom": "Custom"}
    CATEGORY_NAMES = {"read": ("Read", "Read only"), "settings": ("Change settings", "Read and change settings"),
                      "control": ("Control", "Full control")}

    def permission_text(self, name, level, tool, reason):
        cat, needed = self.CATEGORY_NAMES[CATEGORIES[tool]]
        return ("\u201c%s\u201d is set to %s in AnywayConnect, and %s is a %s tool. %s To allow it, set "
                "\u201c%s\u201d to %s, or to Custom with %s checked, in AnywayConnect's Settings \u25b8 AI Assistants, "
                "then call this tool again." % (name, self.LEVEL_NAMES[level], tool, cat, reason, name, needed, tool))

    DENIED = "The user denied this call."
    UNANSWERED = "The request was not answered."
    LEVEL_CHOSEN = "That level was just chosen in AnywayConnect."

    def escalations(self, key, tool=""):
        return [l for l in self.log_text().splitlines()
                if ("stub-prompt: escalate key=%s tool=%s" % (key, tool)) in l]

    def permissions(self):
        try:
            with open(os.path.join(os.path.dirname(self.a["store"]), "mcp-permissions.json")) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def permission_record(self, key):
        recs = [c for c in (self.permissions() or {}).get("clients", []) if c.get("key") == key]
        return recs[0] if len(recs) == 1 else None

    def suite_p(self):
        print("--- P: permission levels: out-of-level prompts, cooldown, Always Allow, level chosen at first use ---")
        self.ctl("mode hold", "escalate hold")
        kp = self.key(self.LAUNCH_ID + "p")
        self.ctl("decide %s read_only" % kp)
        ok(any(("approval %s changed to read_only in Settings" % kp) in l for l in self.log_text().splitlines()),
           "decide read_only logged 'approval <key> changed to read_only in Settings'")
        rec = self.permission_record(kp)
        ok(rec is not None and rec.get("level") == "read_only" and rec.get("tools") == [],
           "mcp-permissions.json holds launcher-p as read_only with no tools")
        ok(not [x for x in (self.store() or {}).get("hosts", []) if x.get("key") == kp],
           "approved-hosts.json (the v1 mirror) no longer lists the Read only client")
        n_ask = len(self.asks())
        hp = self.spawn("launcher-p")
        names = list(self.tools)
        ok(names == list(CATEGORIES) or sorted(names) == sorted(CATEGORIES),
           "tools/list for a Read only client still names all eighteen tools (unfiltered)")
        ok(all((self.tools[n].get("_meta") or {}).get(META_CATEGORY) == CATEGORIES[n] for n in names),
           "and each tool carries its _meta category")
        r, _ = self.gated(hp, "get_status")
        ok((r.get("result") or {}).get("isError") is False, "Read only: get_status succeeds")
        ok(not self.escalations(kp) and len(self.asks()) == n_ask, "and nothing was asked")
        r, _ = self.gated(hp, "get_proxy_rules")
        ok((r.get("result") or {}).get("isError") is False, "Read only: get_proxy_rules succeeds")
        ok(not self.escalations(kp), "and asks nothing")
        self.ctl("escalate deny")
        r, _ = self.gated(hp, "add_proxy_rules", {"rules": [{"pattern": "perm-proxy.example", "action": "proxy"}]})
        ok(is_error_result(r) and tool_text(r) == self.permission_text("launcher-p", "read_only", "add_proxy_rules", self.DENIED),
           "Read only: add_proxy_rules escalates; Deny -> permission_required, exact text")
        ok(len(self.escalations(kp, "add_proxy_rules")) == 1 and "perm-proxy.example" not in self.log_text(),
           "one escalation about add_proxy_rules, and the rule never reached the stub")

        tool = "add_routing_entries"
        # Allow once: the waiting call runs, the next call asks again.
        self.ctl("escalate once")
        r, _ = self.gated(hp, tool, {"entries": ["perm-once.example"]})
        ok((r.get("result") or {}).get("isError") is False, "out-of-level %s, Allow Once -> that call succeeds" % tool)
        e = self.escalations(kp, tool)
        ok(len(e) == 1, "one escalation asked, naming the tool (stub-prompt: escalate key=… tool=%s)" % tool)
        if e:
            print("    host.log: " + e[0].split("stub-prompt: ", 1)[-1])
        # Deny: permission_required, exact text.
        self.ctl("escalate deny")
        r, _ = self.gated(hp, tool, {"entries": ["perm-deny.example"]})
        want = self.permission_text("launcher-p", "read_only", tool, self.DENIED)
        print("    denied: " + tool_text(r))
        ok(is_error_result(r) and tool_text(r) == want, "the next call asks again; Deny -> permission_required, exact text")
        ok(len(self.escalations(kp, tool)) == 2, "Allow Once did not carry over: a second escalation was asked")
        # Immediate retry: cooldown, no new ask.
        r, dt = self.gated(hp, tool, {"entries": ["perm-deny.example"]})
        t = tool_text(r)
        print("    rate-limited: " + t)
        secs = [w for w in ("1", "2") if
                t == self.permission_text("launcher-p", "read_only", tool,
                                          "AnywayConnect asked about this tool less than a minute ago "
                                          "and won't ask again for %s s." % w)]
        ok(is_error_result(r) and len(secs) == 1 and dt < 1.0,
           "an immediate retry -> permission_required with the cooldown text (%s s left, %.2f s)" % (secs, dt))
        ok(len(self.escalations(kp, tool)) == 2, "the rate-limited call raised no new 'stub-prompt: escalate' line")
        # After the 2 s cooldown: asks again; unanswered.
        time.sleep(2.2)
        self.ctl("escalate unanswered")
        r, _ = self.gated(hp, tool, {"entries": ["perm-unanswered.example"]})
        ok(is_error_result(r) and tool_text(r) == self.permission_text("launcher-p", "read_only", tool, self.UNANSWERED),
           "after the cooldown it asks again; unanswered -> permission_required (not answered)")
        ok(len(self.escalations(kp, tool)) == 3, "a third escalation was asked after the cooldown")
        # Always allow: Custom = read tools + the tool, the mirror drops it, next call asks nothing.
        time.sleep(2.2)
        self.ctl("escalate always")
        r, _ = self.gated(hp, tool, {"entries": ["perm-always.example"]})
        ok((r.get("result") or {}).get("isError") is False, "Always Allow This Tool -> the call succeeds")
        ok(len(self.escalations(kp, tool)) == 4, "a fourth escalation was asked")
        rec = self.permission_record(kp)
        reads = sorted(n for n, c in CATEGORIES.items() if c == "read")
        print("    mcp-permissions.json: level=%s tools=%s" % ((rec or {}).get("level"), (rec or {}).get("tools")))
        ok(rec is not None and rec.get("level") == "custom" and sorted(rec.get("tools") or []) == sorted(reads + [tool]),
           "mcp-permissions.json: launcher-p is Custom with the read tools plus %s" % tool)
        ok(not [x for x in (self.store() or {}).get("hosts", []) if x.get("key") == kp],
           "approved-hosts.json does not list the Custom client")
        self.ctl("escalate deny")
        r, _ = self.gated(hp, tool, {"entries": ["perm-after.example"]})
        ok((r.get("result") or {}).get("isError") is False and len(self.escalations(kp, tool)) == 4,
           "the next %s call succeeds with no ask" % tool)
        # A Control tool still escalates for the Custom client.
        r, _ = self.gated(hp, "connect", {"endpoint": "office"})
        ok(is_error_result(r) and tool_text(r) == self.permission_text("launcher-p", "custom", "connect", self.DENIED),
           "connect still escalates for the Custom client; Deny -> permission_required naming Custom")
        ok(len(self.escalations(kp, "connect")) == 1, "one escalation asked about connect")
        ok("stub: connect" not in self.log_text().split("escalate key=%s tool=connect" % kp)[-1],
           "the denied connect never reached the stub")
        hp.close()

        # A Full control client asks nothing.
        kl = self.key(self.LAUNCH_ID)
        n_ask, n_esc = len(self.asks()), len(self.escalations(kl))
        hf = self.spawn("launcher")
        for name, args in (("get_status", {}), ("refresh_public_ip", {}), ("get_logs", {"lines": 5})):
            r, _ = self.gated(hf, name, args)
            ok((r.get("result") or {}).get("isError") is False, "Full control: %s succeeds" % name)
        ok(len(self.asks()) == n_ask and len(self.escalations(kl)) == n_esc, "Full control: nothing was asked")
        hf.close()

        # First prompt answered with Read only, first call to connect -> level chosen.
        iq = self.LAUNCH_ID + "q"
        kq = self.key(iq)
        os.replace(self.resign(iq), os.path.join(self.a["bin"], "launcher-q"))
        self.ctl("mode level read_only", "escalate hold")
        hq = self.spawn("launcher-q", ident=iq)
        r, _ = self.gated(hq, "connect", {"endpoint": "office"})
        print("    level chosen: " + tool_text(r))
        ok(is_error_result(r) and tool_text(r) == self.permission_text("launcher-q", "read_only", "connect", self.LEVEL_CHOSEN),
           "first prompt answered Read only, first call connect -> permission_required (level chosen)")
        ok(len(self.asks("key=%s kind=signed" % kq)) == 1 and not self.escalations(kq),
           "one first prompt for launcher-q and no escalation")
        rec = self.permission_record(kq)
        ok(rec is not None and rec.get("level") == "read_only", "mcp-permissions.json holds launcher-q as read_only")
        r, _ = self.gated(hq, "get_status")
        ok((r.get("result") or {}).get("isError") is False and len(self.asks("key=%s " % kq)) == 1,
           "launcher-q's get_status then succeeds with no ask")
        hq.close()
        self.ctl("mode hold", "escalate hold")

    # ── R ──
    def suite_routing(self):
        print("--- routing tools ---")
        h = self.spawn("launcher")
        g = self.sc(self.call(h, "get_routing", {}))
        ok(g.get("profile") == {"id": "p-work", "name": "Work", "active": True} and g.get("mode") == "include"
           and g.get("include") == ["corp.example"] and g.get("exclude") == ["192.168.1.0/24"]
           and g.get("local_network") is True and g.get("local_proxy") == {"enabled": False, "port": 11080}
           and g.get("max_entries_per_list") == 512, "get_routing {}: the active profile's routing")
        lu = g.get("live_update") or {}
        ok(lu.get("state") == "not_connected" and lu.get("reconnect_required") is False,
           "get_routing while disconnected: live_update not_connected")
        ok(g.get("server_routes") == {"available": False}, "no session: server_routes {available: false}")
        ok(g.get("session_routes") == {"available": False}, "no session: session_routes {available: false}")
        c = self.sc(self.call(h, "check_route", {"host": "wiki.corp.example"}))
        ok(c.get("connected") is False and c.get("path") == "vpn" and c.get("name_entry") == "corp.example"
           and [a.get("decided_by") for a in c.get("addresses") or []] == ["list"]
           and "would go through the VPN" in c.get("message", ""),
           "check_route while disconnected: what the settings would do: %r" % c.get("message"))
        c = self.sc(self.call(h, "check_route", {"host": "nowhere.invalid"}))
        ok(c.get("addresses") == [] and "resolve_error" in c and c.get("path") == "direct",
           "check_route: a name that doesn't resolve still answers from its entry: %r" % c.get("message"))
        size0 = self.log_size()
        a = self.sc(self.call(h, "add_routing_entries", {"entries": [" github.com "]}))
        ok(a.get("changed") is True and a.get("mode") == "include" and a.get("added") == ["github.com"]
           and a.get("already_listed") == [] and a.get("list") == ["corp.example", "github.com"],
           "add_routing_entries ' github.com ': trimmed, into the Include list of the current mode")
        ok((a.get("live_update") or {}).get("state") == "not_connected" and "next connect" in a.get("message", ""),
           "while disconnected the write says it applies on the next connect: %r" % a.get("message"))
        added = self.log_text(size0)
        ok("stub: routing saved p-work mode=include include=corp.example,github.com" in added,
           "the save went through the app's save path (the stub's mcpSaveRouting)")
        ok("MCP: action add_routing_entries include 'github.com' profile p-work by v1:team:" in added,
           "and was audited like the other state-changing tools")
        size1 = self.log_size()
        r = self.call(h, "add_routing_entries", {"entries": ["ok.example", "fd00::/8", "a.*.b"]})
        t = tool_text(r)
        ok(is_error_result(r) and t.startswith("invalid_entry: Nothing was changed.")
           and "IPv6 entries aren't supported" in t and "A wildcard is only allowed at the start" in t,
           "an invalid entry refuses the call with Settings' reasons: %r" % t)
        ok("stub: routing saved" not in self.log_text(size1), "and nothing was saved")
        a = self.sc(self.call(h, "add_routing_entries", {"entries": ["*.GitHub.com"]}))
        ok(a.get("changed") is False and a.get("added") == [] and a.get("already_listed") == ["*.GitHub.com"],
           "'*.GitHub.com' is already listed as github.com")
        g = self.sc(self.call(h, "get_routing", {}))
        ok(g.get("include") == ["corp.example", "github.com"], "get_routing shows the one add")
        a = self.sc(self.call(h, "add_routing_entries", {"entries": ["10.1.0.0/16"], "mode": "exclude"}))
        ok(a.get("mode") == "exclude" and a.get("list") == ["192.168.1.0/24", "10.1.0.0/16"],
           "mode exclude: added to the Exclude list")
        ok("\u2018Work\u2019 %s" % INACTIVE_HINT in a.get("message", ""),
           "an add to the other mode's list says it has no effect yet: %r" % a.get("message"))
        a = self.sc(self.call(h, "add_routing_entries", {"entries": ["github.com"]}))
        ok(INACTIVE_HINT not in a.get("message", ""), "an edit to the current mode's list carries no such hint")
        ok(self.sc(self.call(h, "get_routing", {})).get("mode") == "include", "an explicit list never switches the mode")
        rm = self.sc(self.call(h, "remove_routing_entries", {"entries": ["10.1.0.0/16", "nope.example"], "mode": "exclude"}))
        ok(rm.get("changed") is True and rm.get("removed") == ["10.1.0.0/16"] and rm.get("not_found") == ["nope.example"]
           and rm.get("list") == ["192.168.1.0/24"], "remove_routing_entries: removed and not_found")
        ok(INACTIVE_HINT in rm.get("message", ""), "a remove from the other mode's list says so too")
        r = self.call(h, "get_routing", {"profile": "Lab"})
        ok(is_error_result(r) and tool_text(r).startswith("ambiguous:"), "profile 'Lab' -> ambiguous")
        r = self.call(h, "set_routing_mode", {"profile": "nope", "mode": "include"})
        ok(is_error_result(r) and tool_text(r).startswith("not_found:"), "profile 'nope' -> not_found")
        g = self.sc(self.call(h, "get_routing", {"profile": "Home"}))
        ok(g.get("profile") == {"id": "p-home", "name": "Home", "active": False} and g.get("mode") == "exclude"
           and g.get("exclude") == ["8.8.8.8"], "get_routing 'Home': another profile, by name")

        print("--- routing tools while connected ---")
        ok(self.sc(self.call(h, "connect", {"endpoint": "office"})).get("started") is True, "connect office (Work)")
        ok(self.settle(h) == "connected", "settles to connected")
        time.sleep(1.0)
        g = self.sc(self.call(h, "get_routing", {"include_server_routes": True}))
        lu = g.get("live_update") or {}
        ok(lu.get("state") == "up_to_date" and lu.get("session_profile_id") == "p-work",
           "connected: live_update up_to_date for the session's profile")
        sr = g.get("server_routes") or {}
        ok(sr.get("available") is True and sr.get("session_mode") == "include" and sr.get("gateway") == "198.51.100.1"
           and (sr.get("counts") or {}).get("ipv4_vpn") == 1 and (sr.get("counts") or {}).get("dropped_include_mode") == 2
           and len(sr.get("entries") or []) == 3, "server_routes: counts and, when asked, every entry")
        sr = self.sc(self.call(h, "get_routing", {})).get("server_routes") or {}
        ok(sr.get("available") is True and "entries" not in sr and "counts" in sr, "server_routes without the full list by default")
        def iso(t):
            return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        ss = self.sc(self.call(h, "get_routing", {"include_session_routes": True})).get("session_routes") or {}
        se = ss.get("entries") or []
        ok(ss.get("available") is True and ss.get("count") == 3 and len(se) == 3,
           "session_routes: the session's routes, when asked")
        ok(len(se) == 3 and se[0].get("added") == iso(1798000065) and se[0].get("last_answer") == iso(1798000600)
           and se[0].get("added_source") == "first_answer" and se[0].get("path") == "vpn",
           "a domain route: added and last_answer as ISO 8601: %r" % (se[:1],))
        ok(len(se) == 3 and se[1].get("added_source") == "adopted" and se[1].get("last_answer") is None
           and se[2].get("added_source") == "session_start" and se[2].get("added") == iso(1798000000),
           "adopted and session start; last_answer null for a non-domain route")
        ss = self.sc(self.call(h, "get_routing", {})).get("session_routes") or {}
        ok(ss == {"available": True, "count": 3}, "session_routes: only the count by default")
        c = self.sc(self.call(h, "check_route", {"host": "wiki.corp.example"}))
        ad = (c.get("addresses") or [{}])[0]
        ok(c.get("connected") is True and ad.get("route") == "52.20.0.1/32" and ad.get("path") == "vpn"
           and ad.get("decided_by") == "list", "check_route connected: the domain's /32 on the utun: %r" % ad)
        c = self.sc(self.call(h, "check_route", {"host": "10.1.2.3"}))
        ad = (c.get("addresses") or [{}])[0]
        ok(ad.get("decided_by") == "server" and ad.get("path") == "vpn" and ad.get("expected_path") == "direct",
           "check_route connected: a server route through the VPN, unlike the settings: %r" % ad)
        c = self.sc(self.call(h, "check_route", {"host": "example.org"}))
        ok((c.get("addresses") or [{}])[0].get("decided_by") == "default" and c.get("path") == "direct",
           "check_route connected: an unlisted host goes direct by default")
        c = self.sc(self.call(h, "check_route", {"host": "wiki.corp.example", "profile": "Home"}))
        ok(c.get("connected") is False, "check_route for another profile than the session's: settings only")
        ss = self.sc(self.call(h, "get_routing", {"profile": "Home", "include_session_routes": True})).get("session_routes")
        ok(ss == {"available": False}, "another profile than the session's: session_routes unavailable")
        rm = self.sc(self.call(h, "remove_routing_entries", {"entries": ["github.com"]}))
        ok((rm.get("live_update") or {}).get("state") == "applied" and "Removed github.com" in rm.get("message", "")
           and "Applied to the connected VPN" in rm.get("message", ""),
           "remove github.com while connected -> applied, in the same call: %r" % rm.get("message"))
        t0 = time.time()
        a = self.sc(self.call(h, "add_routing_entries", {"entries": ["github.com"]}))
        dt = time.time() - t0
        ok((a.get("live_update") or {}).get("state") == "applied" and a.get("list") == ["corp.example", "github.com"],
           "re-add github.com while connected -> applied")
        ok(0.5 <= dt < 3.0, "the write waited for the live update and returned in %.2f s" % dt)
        # A write that changes nothing right after one that applied: it says so, and never
        # echoes the earlier write's applied as its own.
        t0 = time.time()
        x = self.sc(self.call(h, "add_routing_entries", {"entries": ["github.com"]}))
        dt = time.time() - t0
        lu = x.get("live_update") or {}
        ok(x.get("changed") is False and lu.get("state") == "up_to_date"
           and "Already in" in x.get("message", "") and UNCHANGED in x.get("message", "")
           and "Applied" not in x.get("message", ""),
           "right after an applied add, re-adding it -> changed false, up_to_date, not applied: %r" % x.get("message"))
        ok(dt < 0.5, "and it does not wait for a live update (%.2f s)" % dt)
        x = self.sc(self.call(h, "remove_routing_entries", {"entries": ["gone.example"]}))
        lu = x.get("live_update") or {}
        ok(x.get("changed") is False and x.get("not_found") == ["gone.example"] and lu.get("state") == "up_to_date"
           and UNCHANGED in x.get("message", "") and "Applied" not in x.get("message", ""),
           "removing an entry that isn't listed -> changed false, up_to_date, not applied: %r" % x.get("message"))
        # An edit that sends nothing to the tunnel right after one that applied: up_to_date,
        # never the previous applied.
        x = self.sc(self.call(h, "add_routing_entries", {"entries": ["10.2.0.0/16"], "mode": "exclude"}))
        lu = x.get("live_update") or {}
        ok(x.get("changed") is True and lu.get("state") == "up_to_date"
           and "already has these settings" in x.get("message", "") and "Applied" not in x.get("message", ""),
           "right after an applied add, an add to the inactive Exclude list -> up_to_date, not applied: %r"
           % x.get("message"))
        ok(INACTIVE_HINT in x.get("message", ""), "and the message says the Exclude list has no effect in Include mode")
        x = self.sc(self.call(h, "remove_routing_entries", {"entries": ["10.2.0.0/16"], "mode": "exclude"}))
        ok((x.get("live_update") or {}).get("state") == "up_to_date" and INACTIVE_HINT in x.get("message", ""),
           "removing it again -> up_to_date, with the hint")
        # A write that lands while an earlier, slow update is running: it is evaluated only
        # after that one, so it can come back pending, and get_routing shows the outcome.
        print("--- a write during a running update ---")
        self.ctl("apply-delay 4", "settings-add p-work slow.example")
        time.sleep(0.7)
        t0 = time.time()
        b = self.sc(self.call(h, "add_routing_entries", {"entries": ["late.example"]}))
        dt = time.time() - t0
        # The full 7 s wait is this check's point, not a slow round trip: kept out of the
        # latency limits below and checked here instead.
        self.latency["add_routing_entries"].pop()
        lu = b.get("live_update") or {}
        ok(b.get("changed") is True and b.get("list") == ["corp.example", "github.com", "slow.example", "late.example"],
           "the write is saved next to the entry Settings saved")
        ok(lu.get("state") == "pending" and "get_routing" in lu.get("message", "") and 6.5 <= dt < 8.5,
           "a write during a 4 s update -> pending after the 7 s wait (%.2f s): %r" % (dt, lu.get("message")))
        st, polls, t1 = None, 0, time.time()
        while time.time() - t1 < 10:
            polls += 1
            st = (self.sc(self.call(h, "get_routing", {})).get("live_update") or {}).get("state")
            if st != "pending":
                break
        ok(st == "applied", "polling get_routing: applied after %d poll(s), %.1f s" % (polls, time.time() - t1))
        self.ctl("apply-delay 0")
        x = self.sc(self.call(h, "remove_routing_entries", {"entries": ["slow.example", "late.example"]}))
        ok((x.get("live_update") or {}).get("state") == "applied" and x.get("list") == ["corp.example", "github.com"],
           "removing both again -> applied in the same call")
        a = self.sc(self.call(h, "add_routing_entries", {"entries": ["refuse.example"]}))
        lu = a.get("live_update") or {}
        ok(lu.get("state") == "refused" and "stub refuses" in lu.get("message", "") and lu.get("will_retry") is False,
           "a refused update -> refused, with the reason: %r" % lu.get("message"))
        g = self.sc(self.call(h, "get_routing", {}))
        ok((g.get("live_update") or {}).get("state") == "refused", "get_routing still reports it (the way to poll)")
        rm = self.sc(self.call(h, "remove_routing_entries", {"entries": ["refuse.example"]}))
        ok((rm.get("live_update") or {}).get("state") in ("applied", "up_to_date"), "removing it again clears the refusal")
        m = self.sc(self.call(h, "set_routing_mode", {"mode": "exclude"}))
        lu = m.get("live_update") or {}
        ok(m.get("changed") is True and m.get("mode") == "exclude" and m.get("previous_mode") == "include",
           "set_routing_mode exclude: changed, previous_mode include")
        ok(lu.get("state") == "needs_reconnect" and lu.get("reconnect_required") is True
           and "takes effect when you reconnect" in m.get("message", ""),
           "a mode switch while connected says it needs a reconnect: %r" % m.get("message"))
        g = self.sc(self.call(h, "get_routing", {}))
        ok(g.get("mode") == "exclude" and (g.get("live_update") or {}).get("reconnect_required") is True,
           "get_routing: mode exclude, reconnect_required")
        m = self.sc(self.call(h, "set_routing_mode", {"mode": "include"}))
        ok((m.get("live_update") or {}).get("reconnect_required") is False, "switching back: no reconnect needed")
        m = self.sc(self.call(h, "set_routing_mode", {"mode": "include"}))
        ok(m.get("changed") is False, "set_routing_mode to the current mode: changed false")
        p = self.sc(self.call(h, "set_local_vpn_proxy", {"enabled": True}))
        ok(p.get("changed") is True and p.get("local_proxy") == {"enabled": True, "port": 11080}
           and (p.get("live_update") or {}).get("state") == "applied", "set_local_vpn_proxy on -> applied")
        p = self.sc(self.call(h, "set_local_vpn_proxy", {"enabled": True}))
        ok(p.get("changed") is False and (p.get("live_update") or {}).get("state") == "up_to_date"
           and UNCHANGED in p.get("message", "") and "Applied" not in p.get("message", ""),
           "on again, right after applied: changed false, up_to_date, not applied: %r" % p.get("message"))
        p = self.sc(self.call(h, "set_local_vpn_proxy", {"enabled": False}))
        ok(p.get("changed") is True and p.get("local_proxy", {}).get("enabled") is False, "set_local_vpn_proxy off")
        o = self.sc(self.call(h, "add_routing_entries", {"profile": "Home", "entries": ["home.example"]}))
        lu = o.get("live_update") or {}
        ok(lu.get("state") == "other_profile" and "\u2018Work\u2019" in lu.get("message", ""),
           "editing another profile while connected on Work -> other_profile: %r" % lu.get("message"))
        self.call(h, "remove_routing_entries", {"profile": "Home", "entries": ["home.example"]})
        ok(self.sc(self.call(h, "disconnect", {})).get("stopping") is True, "disconnect")
        ok(self.settle(h) == "disconnected", "settles to disconnected")
        g = self.sc(self.call(h, "get_routing", {}))
        ok((g.get("live_update") or {}).get("state") == "not_connected" and g.get("server_routes") == {"available": False},
           "after the disconnect: not_connected, no server routes")
        self.proxy_rules_scenario(h)
        ok(h.close() == 0, "routing helper exits 0")
    def proxy_rules_scenario(self, h):
        print("--- proxy rule tools ---")
        def pats(o):
            return [(x.get("pattern"), x.get("action")) for x in o.get("rules") or []]
        g = self.sc(self.call(h, "get_proxy_rules", {}))
        ok(g.get("profile") == {"id": "p-work", "name": "Work", "active": True}
           and g.get("local_proxy") == {"enabled": False, "port": 11080}
           and "pac_url" not in g and g.get("rules") == []
           and g.get("default_action") == "direct" and g.get("max_rules") == 512,
           "get_proxy_rules {}: the active profile's rules, no pac_url, Default direct, max 512: %r" % g)
        size0 = self.log_size()
        a = self.sc(self.call(h, "add_proxy_rules", {"rules": [{"pattern": " corp.example ", "action": "proxy"},
                                                              {"pattern": "10.0.0.0/8", "action": "direct"}]}))
        ok(a.get("changed") is True and pats(a) == [("corp.example", "proxy"), ("10.0.0.0/8", "direct")]
           and [x.get("pattern") for x in a.get("added") or []] == ["corp.example", "10.0.0.0/8"]
           and a.get("already_listed") == [] and "live_update" not in a,
           "add_proxy_rules two rules: trimmed, appended in order, no live_update")
        ok("is off for \u2018Work\u2019" in a.get("message", ""), "the message says the proxy is off: %r" % a.get("message"))
        ok("stub: routing saved p-work" in self.log_text(size0) and "proxy_rules=2" in self.log_text(size0),
           "saved through mcpSaveRouting (stub logged proxy_rules=2)")
        ok("MCP: action add_proxy_rules 'corp.example'=proxy,'10.0.0.0/8'=direct profile p-work" in self.log_text(size0),
           "audit line for add_proxy_rules")
        r = self.call(h, "add_proxy_rules", {"rules": [{"pattern": "ok.example", "action": "proxy"},
                                                       {"pattern": "fd00::/8", "action": "direct"}]})
        ok(is_error_result(r) and "invalid_entry" in tool_text(r) and "Nothing was changed." in tool_text(r)
           and "fd00::/8" in tool_text(r), "an invalid pattern -> invalid_entry, nothing changed: %r" % tool_text(r))
        d = self.sc(self.call(h, "add_proxy_rules", {"rules": [{"pattern": "*.corp.example", "action": "direct"}]}))
        ok(d.get("changed") is False and d.get("added") == []
           and [(x.get("pattern"), x.get("action")) for x in d.get("already_listed") or []] == [("corp.example", "proxy")]
           and pats(d) == [("corp.example", "proxy"), ("10.0.0.0/8", "direct")],
           "a duplicate written another way -> already_listed with the stored rule, nothing added")
        m = self.sc(self.call(h, "move_proxy_rule", {"pattern": "10.0.0.0/8", "to": 0}))
        ok(m.get("changed") is True and m.get("from") == 1 and m.get("to") == 0
           and pats(m) == [("10.0.0.0/8", "direct"), ("corp.example", "proxy")] and "live_update" not in m,
           "move_proxy_rule 10.0.0.0/8 to 0: from 1, to 0")
        r = self.call(h, "move_proxy_rule", {"pattern": "corp.example", "to": 5})
        ok(is_error_result(r) and "to must be from 0 to 1" in tool_text(r), "move past the end -> invalid: %r" % tool_text(r))
        r = self.call(h, "move_proxy_rule", {"pattern": "nope.example", "to": 0})
        ok(is_error_result(r) and "No proxy rule 'nope.example'." in tool_text(r), "move of an unknown pattern -> not_found")
        rm = self.sc(self.call(h, "remove_proxy_rules", {"patterns": [".corp.example", "nope.example"]}))
        ok(rm.get("changed") is True and [x.get("pattern") for x in rm.get("removed") or []] == ["corp.example"]
           and rm.get("not_found") == ["nope.example"] and pats(rm) == [("10.0.0.0/8", "direct")],
           "remove_proxy_rules: by another spelling, not_found reported")
        sd = self.sc(self.call(h, "set_proxy_default_action", {"action": "proxy"}))
        ok(sd.get("changed") is True and sd.get("default_action") == "proxy" and sd.get("previous_default_action") == "direct"
           and "live_update" not in sd, "set_proxy_default_action proxy: changed, previous direct")
        sd = self.sc(self.call(h, "set_proxy_default_action", {"action": "proxy"}))
        ok(sd.get("changed") is False and "already proxy" in sd.get("message", ""), "the same Default again: changed false")
        o = self.sc(self.call(h, "add_proxy_rules", {"profile": "Home", "rules": [{"pattern": "home.example", "action": "direct"}]}))
        ok(o.get("changed") is True and (o.get("profile") or {}).get("id") == "p-home",
           "add_proxy_rules on another profile by name")
        self.call(h, "remove_proxy_rules", {"profile": "Home", "patterns": ["home.example"]})
        g = self.sc(self.call(h, "get_proxy_rules", {}))
        ok(pats(g) == [("10.0.0.0/8", "direct")] and g.get("default_action") == "proxy",
           "get_proxy_rules reads the saved rules and Default back")
        gr = self.sc(self.call(h, "get_routing", {}))
        ok(sorted(gr.keys()) == sorted(["profile", "mode", "exclude", "include", "local_network", "local_proxy",
                                         "max_entries_per_list", "live_update", "server_routes", "session_routes"])
           and gr.get("local_proxy") == {"enabled": False, "port": 11080},
           "get_routing still has no rules key and local_proxy {enabled, port}")
        self.call(h, "remove_proxy_rules", {"patterns": ["10.0.0.0/8"]})
        self.call(h, "set_proxy_default_action", {"action": "direct"})

    # ── E ──
    def suite_e(self):
        print("--- E: same path, different signature ---")
        self.ctl("mode decline")
        binl = os.path.join(self.a["bin"], "launcher")
        kc = self.key(self.LAUNCH_ID + "c")
        h1 = self.spawn("launcher")
        ok(self.sc(self.call(h1, "get_status", {})).get("state") == "disconnected", "H1 via the approved launcher works")
        n0 = len(self.asks())
        before = self.cdhash(binl)
        os.replace(self.resign(self.LAUNCH_ID + "c"), binl)
        print("    bin/launcher re-signed as %s: %s -> %s" % (self.LAUNCH_ID + "c", before, self.cdhash(binl)))
        r, _ = self.gated(h1, "get_status")
        t = tool_text(r)
        if "changed on disk" in t and len(self.asks()) == n0:
            seen = "host_unknown -67034 (changed on disk), no ask"
        elif self.asks("key=%s kind=signed" % kc) and "set to not allow" in t:
            seen = "asked as %s, then approval_declined" % kc
        else:
            seen = None
        print("    H1 after the replacement: %s | %s" % (seen, t))
        ok(is_error_result(r) and seen is not None, "the running parent replaced on disk is NOT treated as approved (%s)" % seen)
        hn = self.spawn("launcher", ident=self.LAUNCH_ID + "c")
        r, _ = self.gated(hn, "get_status")
        ok(is_error_result(r) and tool_text(r) == self.declined_text("launcher"), "a new helper via the re-signed copy -> approval_declined")
        ok(len(self.asks("key=%s kind=signed" % kc)) == 1, "the re-signed copy was asked about under its own key %s" % kc)
        hn.close()
        os.replace(self.resign(self.LAUNCH_ID + "adhocc", adhoc=True), binl)
        ha = self.spawn("launcher", ident=self.LAUNCH_ID + "adhocc", adhoc=True)
        r, _ = self.gated(ha, "get_status")
        line = self.asks("key=v1:path:/private/tmp/anyway-scratch/mcp-e2e/bin/launcher kind=unsigned")
        ok(is_error_result(r) and "set to not allow" in tool_text(r), "an ad-hoc copy at the same path -> not allowed")
        ok(len(line) == 1 and 'label="unsigned, identified by path"' in line[0],
           "asked as key=v1:path:\u2026/bin/launcher kind=unsigned, labelled 'unsigned, identified by path'")
        ha.close()
        os.replace(self.resign(self.LAUNCH_ID), binl)
        n1 = len(self.asks())
        hr = self.spawn("launcher")
        ok(self.sc(self.call(hr, "get_status", {})).get("state") == "disconnected" and len(self.asks()) == n1,
           "original signing restored (new CDHash): allowed with no ask, the requirement has no cdhash")
        hr.close()
        h1.close()

    # ── F ──
    def suite_f(self):
        print("--- F: an unsigned host is keyed by its path ---")
        self.ctl("mode allow")
        p = os.path.join(self.a["bin"], "launcher-adhoc")
        ku = "v1:path:/private/tmp/anyway-scratch/mcp-e2e/bin/launcher-adhoc"
        hu = self.spawn("launcher-adhoc")
        r, _ = self.gated(hu, "get_status")
        ok((r.get("result") or {}).get("isError") is False, "unsigned host allowed after Allow")
        line = self.asks("key=%s kind=unsigned" % ku)
        ok(len(line) == 1, "one ask with kind=unsigned for %s" % ku)
        if line:
            print("    host.log: " + line[0].split("stub-prompt: ", 1)[-1])
        rec = [x for x in (self.store() or {}).get("hosts", []) if x.get("key") == ku]
        ok(len(rec) == 1 and rec[0].get("kind") == "unsigned" and rec[0].get("requirement") is None
           and rec[0].get("decision") == "allowed", "store: kind unsigned, path key, null requirement")
        hu.close()
        before = self.cdhash(p)
        os.replace(self.resign(self.LAUNCH_ID + "adhoc2", adhoc=True), p)
        after = self.cdhash(p)
        print("    ad-hoc copy re-signed with another identifier: %s -> %s" % (before, after))
        ok(before and after and before != after, "the replacement has a different CDHash")
        n = len(self.asks())
        hu2 = self.spawn("launcher-adhoc", ident=self.LAUNCH_ID + "adhoc2", adhoc=True)
        r, _ = self.gated(hu2, "get_status")
        ok((r.get("result") or {}).get("isError") is False and len(self.asks()) == n,
           "the different unsigned binary at the same path is still allowed (documented path-key behaviour)")
        hu2.close()

    # ── G ──
    def suite_g(self):
        print("--- G: parent changes ---")
        self.ctl("mode decline")
        hg = self.spawn("launcher")
        ok(self.sc(self.call(hg, "get_status", {})).get("state") == "disconnected", "helper via the approved launcher works")
        n = len(self.asks())
        os.kill(hg.launcher_pid, signal.SIGKILL)
        deadline = time.time() + 3
        while time.time() < deadline and ps_field(hg.pid, "ppid") != "1":
            time.sleep(0.05)
        ok(ps_field(hg.pid, "ppid") == "1", "launcher killed: the helper is reparented to launchd")
        r, _ = self.gated(hg, "get_status")
        ok(is_error_result(r) and "no longer running" in tool_text(r) and len(self.asks()) == n,
           "next call -> host_unknown (parent gone), no ask")
        print("    " + tool_text(r))
        hg.close()
        hs = Helper(self.helper, self.a.get("helper_err"), via=["/bin/sh", "-c", "'%s'; exit $?" % self.helper])
        ok(ps_field(hs.pid, "ppid") == str(hs.launcher_pid), "helper's parent is /bin/sh (pid %d)" % hs.launcher_pid)
        self.legacy_init(hs, expect_version=False)
        r, _ = self.gated(hs, "get_status")
        line = [l for l in self.asks("key=v1:id:com.apple.") if "interpreter=yes" in l]
        ok(is_error_result(r) and "set to not allow" in tool_text(r) and len(line) == 1,
           "an Apple shell parent is asked about as v1:id:com.apple.* with the interpreter flag")
        if line:
            print("    host.log: " + line[0].split("stub-prompt: ", 1)[-1])
        hs.close()

    # ── H ──
    def suite_h(self):
        print("--- H: off and on keeps the approvals ---")
        before = self.sha()
        os.kill(self.host_pid, signal.SIGUSR1)
        ok(self.wait_socket(False), "off: socket gone")
        ok(self.sha() == before and before, "off: the store is unchanged (sha256 %s)" % (before or "")[:16])
        os.kill(self.host_pid, signal.SIGUSR1)
        ok(self.wait_socket(True), "on: socket back")
        n = len(self.asks())
        hh = self.spawn("launcher")
        ok(self.sc(self.call(hh, "get_status", {})).get("state") == "disconnected" and len(self.asks()) == n,
           "on again: the approved host is allowed with no ask")
        ok(self.sha() == before, "the store is byte-identical")
        hh.close()

    def suite_off_on(self):
        sockdir = os.path.dirname(self.sock)
        # ── Off ──
        print("--- security: setting off ---")
        ok(not os.path.exists(self.sock), "setting off: no socket file (%s)" % self.sock)
        ok(not os.path.exists(sockdir), "setting off: no mcp directory either (fresh run)")
        print("    stat socket: %r" % (self.stat(self.sock),))
        h = self.spawn("launcher", init=False)
        ok(ps_field(h.pid, "ppid") == str(h.launcher_pid) and ps_field(h.pid, "command") == self.helper,
           "the helper (pid %d) is a child of launcher pid %d, so the gate sees the intended parent" % (h.pid, h.launcher_pid))
        self.legacy_init(h)
        r = self.call(h, "get_status", {})
        ok(is_error_result(r) and TURNED_ON in tool_text(r), "setting off: helper says to turn it on in Settings")
        print("    helper said: " + tool_text(r))

        # ── On ──
        os.kill(self.host_pid, signal.SIGUSR1)
        ok(self.wait_socket(True), "SIGUSR1: socket appears")
        ds, s_s = self.stat(sockdir)[0], self.stat(self.sock)[0]
        print("    stat -f '%%Lp %%HT' %s -> %s" % (sockdir, ds))
        print("    stat -f '%%Lp %%HT' %s -> %s" % (self.sock, s_s))
        ok(ds == "700 Directory", "socket directory is 700 Directory")
        ok(s_s == "600 Socket", "socket is 600 Socket")
        return h

    def suite_legacy(self, h):
        # ── Legacy flow ──
        print("--- legacy flow ---")
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("state") == "disconnected" and st.get("endpoint") is None, "get_status: disconnected, endpoint null")
        ok(st.get("profile") == "Work" and st.get("app_version") == "9.9.9", "get_status: profile Work, app 9.9.9")
        ph = st.get("privileged_helper") or {}
        ok(sorted(ph.keys()) == ["detail", "method", "ready"] and ph.get("method") == "none"
           and ph.get("ready") is False and "Settings" in (ph.get("detail") or ""),
           "get_status: privileged_helper {method none, ready false, detail naming Settings}")
        le = self.sc(self.call(h, "list_endpoints", {}))
        ok([e["key"] for e in le.get("endpoints", [])] == ["office", "dc2", "dup1", "dup2"]
           and not any(e["current"] for e in le.get("endpoints", [])), "list_endpoints: Work endpoints, none current")
        ok(le.get("profiles") == [
            {"id": "p-work", "name": "Work", "active": True, "endpoint_count": 4},
            {"id": "p-home", "name": "Home", "active": False, "endpoint_count": 2},
            {"id": "lab-a", "name": "Lab", "active": False, "endpoint_count": 1},
            {"id": "lab-b", "name": "Lab", "active": False, "endpoint_count": 1}],
           "list_endpoints: profile objects, Work the only active one")
        c = self.sc(self.call(h, "connect", {"endpoint": "Office"}))
        ok(c.get("started") is True and c.get("action") == "connect" and c.get("endpoint", {}).get("key") == "office",
           "connect 'Office' (label) -> started, action connect")
        ok("browser" in c.get("message", ""), "connect message points at the browser sign-in")
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("state") == "connecting" and (st.get("endpoint") or {}).get("key") == "office", "poll: connecting to office")
        ok(self.settle(h) == "connected", "settles to connected")
        st = self.sc(self.call(h, "get_status", {}))
        ok((st.get("endpoint") or {}).get("key") == "office" and (st.get("endpoint") or {}).get("host") == "vpn-office.example.com",
           "connected to office with its host")
        c = self.sc(self.call(h, "connect", {"endpoint": "office"}))
        ok(c.get("started") is False and c.get("already_connected") is True, "connect 'office' again -> already_connected")
        c = self.sc(self.call(h, "connect", {"endpoint": "dc2"}))
        ok(c.get("started") is True and c.get("action") == "switch", "connect 'dc2' while connected -> action switch")
        r = self.call(h, "connect", {"endpoint": "office"})
        ok(is_error_result(r) and tool_text(r).startswith("busy:"), "connect during the switch -> busy")
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("state") == "connecting" and (st.get("endpoint") or {}).get("key") == "dc2",
           "during the switch: connecting, endpoint dc2")
        ok(self.settle(h) == "connected", "switch settles to connected")
        ok((self.sc(self.call(h, "get_status", {})).get("endpoint") or {}).get("key") == "dc2", "now connected to dc2")
        r = self.call(h, "connect", {"endpoint": "Dup"})
        ok(is_error_result(r) and tool_text(r).startswith("ambiguous:") and "dup1" in tool_text(r) and "dup2" in tool_text(r),
           "connect 'Dup' -> ambiguous, listing dup1 and dup2")
        r = self.call(h, "connect", {"endpoint": "home"})
        ok(is_error_result(r) and tool_text(r).startswith("not_found:") and "'Home'" in tool_text(r),
           "connect 'home' -> not_found naming profile Home")
        r = self.call(h, "connect", {"endpoint": "nope"})
        ok(is_error_result(r) and tool_text(r).startswith("not_found:"), "connect 'nope' -> not_found")

        # ── switch_profile ──
        print("--- switch_profile ---")
        sp = self.sc(self.switch(h, "Work"))
        ok(sp.get("changed") is False and sp.get("profile") == {"id": "p-work", "name": "Work", "endpoint_count": 4},
           "switch_profile 'Work' (already active) -> changed false, no-op")
        r = self.switch(h, "work")
        ok(is_error_result(r) and tool_text(r).startswith("not_found:") and "p-work (Work)" in tool_text(r),
           "switch_profile 'work' -> not_found (exact, case-sensitive), listing profiles")
        r = self.switch(h, "nope")
        ok(is_error_result(r) and tool_text(r).startswith("not_found:"), "switch_profile 'nope' -> not_found")
        r = self.switch(h, "Lab")
        ok(is_error_result(r) and tool_text(r).startswith("ambiguous:") and "lab-a" in tool_text(r)
           and "lab-b" in tool_text(r), "switch_profile 'Lab' -> ambiguous, listing lab-a and lab-b")
        c = self.sc(self.call(h, "connect", {"endpoint": "office"}))
        ok(c.get("action") == "switch", "connect 'office' (Work) from dc2 -> switch")
        ok(self.settle(h) == "connected", "settles to connected on Work's office")
        sp = self.sc(self.switch(h, "p-home"))
        ok(sp.get("changed") is True and sp.get("profile") == {"id": "p-home", "name": "Home", "endpoint_count": 2},
           "switch_profile 'p-home' (by id) while connected -> changed, Home with 2 endpoints")
        ok("Office" in sp.get("message", "") and "unchanged" in sp.get("message", ""),
           "switch_profile message says the tunnel to Office is unchanged: %r" % sp.get("message"))
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("state") == "connected" and st.get("profile") == "Home"
           and st.get("endpoint") == {"key": "office", "label": "Office", "host": "vpn-office.example.com"},
           "get_status after the switch: still Work's office (label Office, its host), active profile Home: %r"
           % (st.get("endpoint"),))
        le = self.sc(self.call(h, "list_endpoints", {}))
        ok(le.get("profile") == "Home" and [e["key"] for e in le.get("endpoints", [])] == ["home", "office"],
           "list_endpoints now lists Home's endpoints")
        ok(not any(e["current"] for e in le.get("endpoints", [])),
           "Home's same-key 'office' is not marked current (the tunnel is on Work's)")
        ok([p["id"] for p in le.get("profiles", []) if p.get("active")] == ["p-home"],
           "exactly one profile is active, and it is Home")
        c = self.sc(self.call(h, "connect", {"endpoint": "office"}))
        ok(c.get("started") is True and c.get("action") == "switch" and c.get("endpoint", {}).get("label") == "Home Office",
           "connect 'office' now means Home's office: a switch, not already_connected")
        ok(self.settle(h) == "connected", "settles to connected on Home's office")
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("endpoint") == {"key": "office", "label": "Home Office", "host": "vpn-homeoffice.example.com"},
           "get_status: Home's office with its own host")
        both = {"direct": {"status": "known", "ip": "198.51.100.7", "country": "JP"},
                "vpn": {"status": "not_measured", "reason": "no route through the VPN"}}
        ok(st.get("public_ips") == both and st.get("public_ip", {}).get("ip") == "198.51.100.7",
           "get_status connected with split routing: public_ips beside public_ip")
        p = self.sc(self.call(h, "refresh_public_ip", {}))
        ok(p.get("public_ips") == both, "refresh_public_ip connected: public_ips")
        d = self.sc(self.call(h, "disconnect", {}))
        ok(d.get("stopping") is True, "disconnect -> stopping")
        sp = self.sc(self.switch(h, "Work"))
        ok(sp.get("changed") is True and sp.get("profile", {}).get("id") == "p-work",
           "switch_profile 'Work' (by name) while busy disconnecting -> allowed, like the menu")
        st = self.sc(self.call(h, "get_status", {}))
        ok(st.get("state") == "disconnecting" and st.get("profile") == "Work",
           "still disconnecting after the switch, so it happened while busy")
        ok(self.settle(h) == "disconnected", "settles to disconnected")
        ok(self.sc(self.call(h, "get_status", {})).get("profile") == "Work", "active profile is Work again")
        d = self.sc(self.call(h, "disconnect", {}))
        ok(d.get("stopping") is False and d.get("message") == "Already disconnected", "disconnect again -> Already disconnected")
        p = self.sc(self.call(h, "refresh_public_ip", {}))
        ok(p.get("public_ip") == {"status": "known", "ip": "198.51.100.7", "country": "JP"}, "refresh_public_ip -> 198.51.100.7 JP")
        ok("public_ips" not in p, "refresh_public_ip disconnected: one address, no public_ips")
        ok("public_ips" not in self.sc(self.call(h, "get_status", {})), "get_status disconnected: no public_ips")
        self.check_logs(self.call(h, "get_logs", {"lines": 20}))
        self.check_helper_logs(h)
        ok(h.request("ping").get("result") == {}, "ping -> {}")
        ok(h.close() == 0, "legacy helper exits 0 on stdin EOF")

    def suite_modern(self):
        # ── Modern flow ──
        print("--- modern flow (after 10 s) ---")
        time.sleep(10)
        h = self.spawn("launcher", init=False)
        r = h.request("server/discover", {"_meta": modern_meta()})
        ok((r.get("result") or {}).get("_meta", {}).get(META_S, {}).get("version") == "9.9.9", "server/discover serverInfo 9.9.9")
        tl = h.request("tools/list", {"_meta": modern_meta()})
        ok((tl.get("result") or {}).get("resultType") == "complete", "modern tools/list resultType complete")
        self.tools = {t["name"]: t for t in (tl.get("result") or {}).get("tools", [])}
        ok(self.sc(self.call(h, "get_status", {}, True)).get("state") == "disconnected", "modern get_status")
        ok(len(self.sc(self.call(h, "list_endpoints", {}, True)).get("endpoints", [])) == 4, "modern list_endpoints")
        ok(self.sc(self.switch(h, "p-work", True)).get("changed") is False, "modern switch_profile 'p-work' -> no-op")
        ok(self.sc(self.call(h, "connect", {"endpoint": "office"}, True)).get("started") is True, "modern connect office")
        ok(self.settle(h, True) == "connected", "modern: settles to connected")
        ok(self.sc(self.call(h, "disconnect", {}, True)).get("stopping") is True, "modern disconnect")
        ok(self.settle(h, True) == "disconnected", "modern: settles to disconnected")
        ok(self.sc(self.call(h, "refresh_public_ip", {}, True)).get("public_ip", {}).get("ip") == "198.51.100.7", "modern refresh_public_ip")
        lg = self.sc(self.call(h, "get_logs", {}, True))
        ok(lg.get("returned") == 50 and len(lg.get("lines", [])) == 50, "modern get_logs {} -> default 50 lines")
        ok(h.close() == 0, "modern helper exits 0")

    def suite_security(self):
        h = self.spawn("launcher")
        # ── Unsigned peers ──
        print("--- security: unsigned peers ---")
        before = len(self.deny_lines())
        line = b'{"v":1,"op":"get_status","args":{}}\n'
        nc = subprocess.run(["nc", "-U", self.sock], input=line, capture_output=True, timeout=10)
        print("    nc -U output: %r" % nc.stdout.decode(errors="replace").strip())
        time.sleep(0.5)
        denies = self.deny_lines()
        ok(len(denies) > before and "status=-67050" in denies[-1], "nc -U rejected: host logs DENY status=-67050")
        if len(denies) > before:
            print("    host.log: " + denies[-1].strip())
        before = len(denies)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(10)
        s.connect(self.sock)
        s.sendall(line)
        s.shutdown(socket.SHUT_WR)
        got = b""
        while True:
            b = s.recv(65536)
            if not b:
                break
            got += b
        s.close()
        print("    python3 client received: %s" % got.decode(errors="replace").strip())
        ok(b'"code":"unauthorized"' in got, "python3 unsigned client receives unauthorized")
        time.sleep(0.3)
        denies = self.deny_lines()
        ok(len(denies) > before and "status=-67050" in denies[-1], "python3 client: host logs DENY status=-67050")
        if len(denies) > before:
            print("    host.log: " + denies[-1].strip())
        adhoc = self.a["adhoc_helper"]
        assert_identity(adhoc, "me.kairyu.anywayconnect.mcpproto", adhoc=True)
        before = len(self.deny_lines())
        ah = Helper(adhoc)
        ah.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "x", "version": "1"}})
        r = ah.request("tools/call", {"name": "get_status", "arguments": {}})
        ok(is_error_result(r) and UNSIGNED in tool_text(r), "ad-hoc helper copy -> 'isn't signed'")
        ah.close()
        time.sleep(0.3)
        ok(len(self.deny_lines()) == before, "ad-hoc helper never connected (no new host log line)")

        # ── No TCP ──
        print("--- security: no network listener ---")
        # Each process by its own pid: the helper is resolved behind its launcher.
        ok(ps_field(h.pid, "command") == self.helper and ps_field(h.pid, "ppid") == str(h.launcher_pid),
           "helper pid %d is anyway-mcp, child of launcher pid %d" % (h.pid, h.launcher_pid))
        procs = (("host", self.host_pid), ("helper", h.pid), ("launcher", h.launcher_pid))
        lsof = subprocess.run(["lsof", "-nP", "-iTCP", "-sTCP:LISTEN"], capture_output=True, text=True).stdout
        mine = [l for l in lsof.splitlines()[1:] if l.split()[1:2] in [[str(pid)] for _, pid in procs]]
        print("    lsof -nP -iTCP -sTCP:LISTEN lines for host pid %d / helper pid %d / launcher pid %d: %r"
              % (self.host_pid, h.pid, h.launcher_pid, mine))
        ok(not mine, "no TCP listener from the host, the helper or the launcher")
        for name, pid in procs:
            r = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-i"], capture_output=True, text=True)
            print("    lsof -nP -a -p %d -i (%s): %r" % (pid, name, r.stdout.strip()))
            ok(r.stdout.strip() == "", "%s has no network sockets at all" % name)
        r = subprocess.run(["lsof", "-nP", "-a", "-p", str(self.host_pid), "-U"], capture_output=True, text=True)
        ok(self.sock in r.stdout, "host holds the Unix socket (lsof -U)")

        # ── Off again ──
        os.kill(self.host_pid, signal.SIGUSR1)
        ok(self.wait_socket(False, 2.0), "SIGUSR1 off: socket file disappears within 2 s")
        r = self.call(h, "get_status", {})
        ok(is_error_result(r) and TURNED_ON in tool_text(r), "off again: helper says to turn it on")
        os.kill(self.host_pid, signal.SIGUSR1)
        ok(self.wait_socket(True), "SIGUSR1 on again: socket back")
        ok(h.close() == 0, "legacy helper exits 0 on stdin EOF")

    def suite_updated_rate(self):
        # ── Updated code ──
        print("--- updated-code cases (after 10 s) ---")
        time.sleep(10)
        h = self.spawn("launcher", init=False)
        self.legacy_init(h, expect_version=False)
        ok(self.sc(self.call(h, "get_status", {})).get("state") == "disconnected", "helper process up and answering")
        before = len(self.deny_lines())
        ok(self.replace_helper(), "helper executable replaced on disk (different CDHash)")
        r = self.call(h, "get_status", {})
        ok(is_error_result(r) and "Restart the MCP server" in tool_text(r), "old helper process -> 'Restart the MCP server'")
        time.sleep(0.3)
        denies = self.deny_lines()
        ok(len(denies) > before and "status=-67034" in denies[-1], "host logs DENY status=-67034 (errSecCSStaticCodeChanged)")
        if len(denies) > before:
            print("    host.log: " + denies[-1].strip())
        os.replace(self.a["work"] + "/helper.orig", self.helper)
        ok(subprocess.run(["codesign", "--verify", "--strict", self.helper]).returncode == 0,
           "original helper restored")
        ok(self.sc(self.call(h, "get_status", {})).get("state") == "disconnected", "same process works again after the restore")
        res = self.a["resource"]
        with open(res, "ab") as f:
            f.write(b"!")
        ok(self.sc(self.call(h, "get_status", {})).get("state") == "disconnected",
           "resource modified while running: get_status still succeeds (validity covers code, not resources)")
        with open(res, "rb") as f:
            data = f.read()
        with open(res, "wb") as f:
            f.write(data[:-1])

        # ── Rate limit, last ──
        print("--- rate limit burst (after 10 s) ---")
        time.sleep(10)
        self.burst_started = True
        results = []
        for i in range(25):
            r = h.request("tools/call", {"name": "get_status", "arguments": {}})
            results.append("rate_limited" if "rate_limited" in tool_text(r) else
                           ("ok" if (r.get("result") or {}).get("isError") is False else tool_text(r)))
        ok(all(x == "ok" for x in results[:20]), "burst: calls 1-20 succeed")
        ok(any(x == "rate_limited" for x in results[20:]), "burst: at least one of calls 21-25 is rate_limited")
        print("    burst results: %s" % results)
        ok(h.close() == 0, "helper exits 0")

        # ── Latency ──
        print("--- latency (tools/call round trips) ---")
        for name, ts in sorted(self.latency.items()):
            print("    %-18s n=%-3d median=%.1f ms max=%.1f ms" % (name, len(ts), statistics.median(ts) * 1000, max(ts) * 1000))
            # Routing writes wait for the live update; proxy rule writes answer at once (1 s).
            limit = 8.0 if name == "refresh_public_ip" else (3.0 if name in ROUTING_WRITES else 1.0)
            ok(max(ts) < limit, "%s round trips under %.0f s" % (name, limit))

    def replace_helper(self):
        """Swap the helper on disk for a copy with a different CDHash, the way an update
        replaces it under a running process. The copy is re-signed with the same TEST
        identifier (no hardened runtime, hence a different CDHash) and checked first."""
        ident = "me.kairyu.anywayconnect.mcpe2e.mcp"
        # Outside the bundle, so the extra copies never sit inside the sealed Host.app.
        orig, new = self.a["work"] + "/helper.orig", self.a["work"] + "/helper.new"
        for dst in (orig, new):
            if subprocess.run(["cp", "-p", self.helper, dst]).returncode != 0:
                return False
        r = subprocess.run(["codesign", "-f", "-s", self.a["sign_id"], "--timestamp=none",
                            "--identifier", ident, new], capture_output=True, text=True)
        if r.returncode != 0:
            print("    codesign failed: " + r.stderr.strip())
            return False
        assert_identity(new, ident, adhoc=False)
        def cdhash(p):
            out = subprocess.run(["codesign", "-dvvv", p], capture_output=True, text=True).stderr
            return [l for l in out.splitlines() if l.startswith("CDHash=")]
        a, b = cdhash(orig), cdhash(new)
        print("    CDHash before %s, after %s" % (a, b))
        if not a or a == b:
            return False
        os.replace(new, self.helper)
        return True

    def check_logs(self, r):
        lg = self.sc(r)
        lines = lg.get("lines", [])
        text = "\n".join(lines)
        print("    get_logs {lines: 20} returned %d lines, redactions=%s, truncated=%s" % (
            len(lines), lg.get("redactions"), lg.get("truncated")))
        for l in lines[-10:]:
            print("      | " + l)
        ok(lg.get("returned") == 20 and len(lines) == 20, "get_logs returned 20 lines")
        for secret in ("ABC@123@DEF", "MOCK1", "abc def ghi", "SECRET1", "eyJhbGciOi", "SAMLRequest=abc",
                       "RelayState=xyz", "0123456789abcdef0123456789abcdef0123456789abcdef"):
            ok(secret not in text, "get_logs hides %s" % secret)
        ok("COOKIE=<redacted>" in lines, "'cookie=abc def ghi' became exactly COOKIE=<redacted>")
        ok(any(l.endswith("COOKIE=<1234 bytes> FINGERPRINT=present") for l in lines), "the app's COOKIE=<N bytes> marker is kept")
        ok("[anyway]   HOST=10.9.9.9 RESOLVE=vpn-office.example.com:10.9.9.9 FINGERPRINT=present COOKIE=<1234 bytes>" in lines,
           "the app's real phase-1 line is kept unchanged")
        ok("https://sso.example/saml?<redacted>" in text, "URL query string redacted, URL kept")
        ok("Set-Cookie: <redacted>" in lines and "Authorization: <redacted>" in lines, "header names kept, values redacted")
        ok((lg.get("redactions") or 0) >= 6, "redactions >= 6")
        ok(lg.get("truncated") is False, "truncated is false")


    def check_helper_logs(self, h):
        # fixture-helper.log stands in for this session's helper log, .1 for the one before.
        time.sleep(10)  # a fresh rate-limit window: the legacy flow has used most of it
        lg = self.sc(self.call(h, "get_logs", {"source": "helper"}))
        lines = lg.get("lines", [])
        text = "\n".join(lines)
        for l in lines:
            print("      | " + l)
        ok(lg.get("source") == "helper" and lg.get("returned") == 4 and len(lines) == 4,
           "get_logs {source: helper}: the whole current file, 4 lines")
        ok(lines[:1] == ["[2026-12-14 10:01:00] [anyway-helper] tunnel started pid=4242 host=10.9.9.9 mode=include"],
           "a plain helper line is kept unchanged")
        for secret in ("HELPERSECRET1", "HELPERSECRET2", "HELPERSECRET3"):
            ok(secret not in text, "get_logs {source: helper} hides %s" % secret)
        ok("https://sso.example/x?<redacted>" in text and (lg.get("redactions") or 0) >= 3,
           "the helper's lines go through the same redaction")
        pv = self.sc(self.call(h, "get_logs", {"source": "helper_previous", "lines": 1}))
        pl = pv.get("lines", [])
        ok(pv.get("source") == "helper_previous" and pv.get("returned") == 1 and len(pl) == 1
           and pl[0].startswith("[2026-12-14 09:59:58]") and "PREVSECRET1" not in pl[0],
           "get_logs {source: helper_previous, lines: 1}: the .1 file's last line, redacted")
        cn = self.sc(self.call(h, "get_logs", {"lines": 20, "source": "connection"}))
        ok(cn.get("source") == "connection" and cn.get("session") == "current" and cn.get("returned") == 20,
           "source connection: the current file, as before, now with source and session")
        listed = cn.get("sessions") or []
        ok([e.get("session") for e in listed] == ["current", "1"]
           and listed[1].get("start") == "2026-12-13T08:00:00Z" and listed[1].get("endpoint") == "Data Center 2",
           "sessions: current and fixture.log.1 with its header's start and endpoint")
        c1 = self.sc(self.call(h, "get_logs", {"session": "1"}))
        c1l = c1.get("lines", [])
        ok(c1.get("session") == "1" and c1.get("session_start") == "2026-12-13T08:00:00Z" and len(c1l) == 4
           and "Set-Cookie: <redacted>" in c1l and "CONNPREVSECRET1" not in "\n".join(c1l),
           "get_logs {session: 1}: the .1 file, redacted the same way")
        bt = self.sc(self.call(h, "get_logs", {"session": "2026-12-13T17:00:00+09:00", "lines": 1}))
        ok(bt.get("session") == "1" and bt.get("returned") == 1, "get_logs by the session's ISO start (another offset)")
        nf = self.call(h, "get_logs", {"session": "2026-01-01T00:00:00Z"})
        ok(is_error_result(nf) and "No connection log session started at" in tool_text(nf),
           "get_logs at a time no session started: an error naming it")
        c2 = self.sc(self.call(h, "get_logs", {"session": 2}))
        ok(c2.get("session") == "2" and c2.get("returned") == 0 and c2.get("message") == "No previous connection session",
           "get_logs {session: 2} with no .2: a message")
        h1 = self.sc(self.call(h, "get_logs", {"source": "helper", "session": "1", "lines": 1}))
        ok(h1.get("source") == "helper" and h1.get("session") == "1" and h1.get("lines") == pl
           and h1.get("session_start") == pv.get("session_start"),
           "source helper, session 1: the same as the deprecated helper_previous")
def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "protocol":
        protocol(sys.argv[2])
    elif len(sys.argv) >= 2 and sys.argv[1] == "e2e":
        a = {}
        it = iter(sys.argv[2:])
        for k in it:
            a[k.lstrip("-").replace("-", "_")] = next(it)
        assert_identity(a["helper"], "me.kairyu.anywayconnect.mcpe2e.mcp", adhoc=False)
        E2E(a).run()
    else:
        die("usage: mcp-driver.py protocol <helper> | e2e --helper ... --sock ... --host-pid ...")
    print("\n%d passed, %d failed" % (PASS, FAIL))
    sys.exit(0 if FAIL == 0 else 1)


if __name__ == "__main__":
    main()
