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
TOOLS = ["get_status", "list_endpoints", "switch_profile", "connect", "disconnect", "refresh_public_ip", "get_logs"]
ANNOTATIONS = {
    "get_status":        (True, False, True, False),
    "list_endpoints":    (True, False, True, False),
    "switch_profile":    (False, False, True, False),
    "connect":           (False, True, False, True),
    "disconnect":        (False, True, True, False),
    "refresh_public_ip": (True, False, True, True),
    "get_logs":          (True, False, True, False),
}
UNSIGNED = "isn't signed with a Developer ID"
TURNED_ON = "is turned on"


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
    ok([t.get("name") for t in tools] == TOOLS, "tools/list names the seven tools in order")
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
    ok("root_helper_installed" not in json.dumps(tools), "tools/list has no root_helper_installed")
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
                       ("disconnect", {}), ("refresh_public_ip", {}), ("get_logs", {"lines": 5})]:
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
            ("get_status", {"x": 1}, "x"), ("connect", {"endpoint": "a", "extra": 1}, "extra"),
            ("switch_profile", {}, "profile"), ("switch_profile", {"profile": ""}, "profile"),
            ("switch_profile", {"profile": 5}, "profile"), ("switch_profile", {"profile": None}, "profile"),
            ("switch_profile", {"profile": ["Work"]}, "profile"), ("switch_profile", {"profile": "x" * 201}, "profile"),
            ("switch_profile", {"profile": "a\u0007"}, "profile"),
            ("switch_profile", {"profile": "Work", "extra": 1}, "extra"),
            ("switch_profile", {"name": "Work"}, "name")]:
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
        self.suite_modern()
        self.suite_d()
        self.suite_e()
        self.suite_f()
        self.suite_g()
        self.suite_h()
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
                  ("get_logs", {"lines": 5})]

    def declined_text(self, name):
        today = time.strftime("%Y-%m-%d", time.gmtime())
        return ("AnywayConnect is set to not allow \u201c%s\u201d (answered Don't Allow on %s). To change this, "
                "open AnywayConnect's Settings \u25b8 AI Assistants, remove \u201c%s\u201d from the list, and call "
                "this tool again to be asked again." % (name, today, name))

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
        ok(len(self.asks("key=%s " % kp)) == 1, "one ask for launcher-p across all seven calls")
        self.ctl("answer decline")
        added = self.log_text(size0)
        ok("stub: " not in added and "MCP: action" not in added,
           "none of the 14 gated calls ran: no 'stub: ' or 'MCP: action' line was logged")
        hb.close()
        hp.close()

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
        self.check_logs(self.call(h, "get_logs", {"lines": 20}))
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
            limit = 8.0 if name == "refresh_public_ip" else 1.0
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
