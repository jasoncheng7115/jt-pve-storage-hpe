#!/usr/bin/env python3
"""A fake HPE MSA, over real HTTPS, that REFUSES what the real one refuses.

There is no MSA simulator (HPE community answer, 2021), so this is what the
real client, the real transport and - added with `pvesm add` - the real
pvestatd are driven against. It is NOT a model of an MSA: it knows only the
commands this plugin sends, and its value is entirely in its refusals. A
fixture that accepts anything restates the assumption under test; that is how
a logout that had never worked was confirmed for five releases (dellemc
lesson 79).

What it enforces, from the HPE MSA 2070/2072 CLI Reference Guide (ED4) unless
marked otherwise:

  sessions   login by sha256("user_password") or HTTP Basic; every command
             needs a live sessionKey header; /api/exit needs one too and is
             refused without it, the session kept (lesson 79); live sessions
             are capped (--max-sessions), as on the real controller.
  status     every answer is HTTP 200 with the verdict in a 'status' object.
  names      volume <= 32 bytes, no " , < \\ ${ ; snapshot <= 24 bytes, no
             " ' , : < > \\ ${ ; host <= 32, no " , . < \\ ${ ; volume and
             snapshot names unique across the system.
  parents    a 'show volumes' row's volume-parent is the parent's SERIAL
             number, a 'show snapshots' row's is its NAME (Table 151 against
             the snapshots basetype), so a client reading the wrong one fails.
  licence    'show license' reports base-max-snapshots 64 and the snapshots in
             use; a 'create snapshots' past the limit is refused
             (--max-snapshots). Linked clones count, as they are snapshots.
  sizes      aligned to 4 MiB by rounding DOWN; 'expand' is additive.
  volumes    'create volume' needs 'pool'; 'show volumes' has no 'type all'.
  DP+        pool A is one RAID6 disk group, pool B one MSA-DP+ group; a
             volume under 8 GiB in pool B is REFUSED ("For an MSA-DP+ disk
             group, the minimum volume size is 8GiB"). Whether the real array
             refuses or raises it is not documented; refusing is the stricter
             of the two, so the client has to raise it itself.
  delete     a volume or snapshot with child snapshots is refused; so is a
             mapped one (the ME rule dellemc observed).
  rollback   needs 'prompt yes'; the snapshot must be of that volume.
  hosts      'map'/'unmap' take '<host>.*' for a host and '<group>.*.*' for
             a group; a bare name is looked up as an INITIATOR and refused
             (rule 37). 'show host-groups' and 'show maps' answer as TREES,
             and every volume carries the 'all other initiators' placeholder
             row with access-numeric 0 (rules 33, 39). A LUN already used by
             that host is refused.

             An initiator is in one host only: a second one is refused, in
             Traditional Chinese, as the first real MSA answered.

The return codes are this fake's own, except -10389 (host name in use), which
dellemc observed on an ME4024, and -10388 (initiator already in a host), from
a real MSA 2070 on 2026-12-30. HPE publishes no list. Nothing here asserts a
real MSA's number.

Usage:

    openssl req -x509 -newkey rsa:2048 -keyout k.pem -out k.pem -days 2 \\
        -nodes -subj "/CN=127.0.0.1"
    python3 t/fake/msa.py --port 18443 --cert k.pem [--max-sessions 4]

Prints 'READY <port>' once listening (port 0 picks a free one). GET
/fake/state (no session needed) returns the live sessions, volumes and maps as
JSON, which is what a test asserts against. Not an HPE product.
"""
import argparse, base64, hashlib, json, re, secrets, ssl, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

MIB4 = 4 * 1024 * 1024
BLOCK = 512

USERS = {"manage": "Abcd_1234"}
SESSIONS = {}           # key -> {"user", "last"}
VOLUMES = {}            # name -> {...}; snapshots are volumes with a parent
HOSTS = {}              # name -> {"initiators": [...]}
MAPS = []               # {"volume", "host", "lun", "access"}
SERIAL = [0]
MAX_SESSIONS = [4]
MAX_SNAPSHOTS = [64]

DISK_GROUPS = [         # (name, pool, raidtype, raidtype-numeric)
    ("dgA01", "A", "RAID6", 11),
    ("dgB01", "B", "MSA-DP+", 2),
]
DP_PLUS_MIN = 8 * 2**30

RC_FAIL = -10000        # this fake's own generic refusal
RC_HOST_NAME_IN_USE = -10389
RC_INITIATOR_IN_HOST = -10388


def status(ok=True, msg=None, code=None, kind=None):
    kind = kind or ("Success" if ok else "Error")
    numeric = {"Success": 0, "Error": 1, "Info": 2, "Warning": 3}[kind]
    return {"object-name": "status", "response-type": kind,
            "response-type-numeric": numeric,
            "response": msg or ("Command completed successfully." if ok else "Error"),
            "return-code": 0 if ok and code is None else (code if code is not None else RC_FAIL),
            "time-stamp": time.strftime("%Y-%m-%d %H:%M:%S")}


class Refused(Exception):
    def __init__(self, msg, code=RC_FAIL):
        super().__init__(msg)
        self.code = code


def check_free(initiators, host=None):
    for i in initiators:
        for name, h in HOSTS.items():
            if name != host and i.lower() in (x.lower() for x in h["initiators"]):
                raise Refused("\u555f\u52d5\u5668\u50c5\u80fd\u5c6c\u65bc"
                              "\u55ae\u4e00\u4e3b\u6a5f\u3002", RC_INITIATOR_IN_HOST)


def check_name(name, limit, excluded, what):
    if not name:
        raise Refused(f"The {what} name is empty.")
    if len(name.encode()) > limit:
        raise Refused(f"The {what} name '{name}' exceeds {limit} bytes.")
    for ch in excluded:
        if ch in name:
            raise Refused(f"The {what} name '{name}' contains an invalid character.")
    if "${" in name:
        raise Refused(f"The {what} name '{name}' contains an invalid character.")


def size_bytes(text):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)(B|KB|MB|GB|TB|KiB|MiB|GiB|TiB)?", text)
    if not m:
        raise Refused(f"Invalid size '{text}'.")
    mult = {"B": 1, None: 1, "KB": 10**3, "MB": 10**6, "GB": 10**9, "TB": 10**12,
            "KiB": 2**10, "MiB": 2**20, "GiB": 2**30, "TiB": 2**40}[m.group(2)]
    raw = int(float(m.group(1)) * mult)
    # "if the resulting size would be greater than 4.2 MB it will be
    # decreased to the nearest 4.2 MB boundary"
    return (raw // MIB4) * MIB4


def new_serial():
    SERIAL[0] += 1
    return "00c0ff%026x" % SERIAL[0]


def children(name):
    return [v for v in VOLUMES.values() if v.get("parent") == name]


def volume_row(v):
    blocks = v["size"] // BLOCK
    return {"object-name": "volume", "volume-name": v["name"], "durable-id": v["id"],
            "storage-pool-name": v["pool"], "serial-number": v["serial"],
            "wwn": v["wwn"], "size": f"{v['size'] / 1e9:.1f}GB",
            "size-numeric": blocks, "total-size-numeric": blocks,
            "allocated-size-numeric": 0,
            # The volumes basetype's volume-parent is the parent's SERIAL
            # NUMBER (Table 151); only the snapshots basetype has its name.
            "volume-parent": VOLUMES[v["parent"]]["serial"] if v.get("parent") else "",
            "volume-type": "snapshot" if v.get("parent") else "base",
            "snapshot-retention-priority": v.get("retention", "medium")}


def snapshot_row(v):
    root = v
    while root.get("parent"):
        root = VOLUMES[root["parent"]]
    return {"object-name": "snapshots", "name": v["name"],
            "serial-number": v["serial"], "storage-pool-name": v["pool"],
            "volume-parent": v["parent"], "base-volume": root["name"],
            "num-children": len(children(v["name"])),
            "creation-date-time-numeric": v["ctime"],
            "total-size-numeric": v["size"] // BLOCK}


def resolve_target(arg):
    """'<host>.*' is a host; a bare name is an initiator (rule 37)."""
    if arg.endswith(".*.*"):
        raise Refused(f"The specified host group '{arg[:-4]}' was not found.")
    if arg.endswith(".*"):
        host = arg[:-2]
        if host not in HOSTS:
            raise Refused(f"The specified host '{host}' was not found.")
        return host
    for host, h in HOSTS.items():
        if arg in h["initiators"]:
            raise Refused("this fake maps hosts only; the plugin never maps an initiator")
    raise Refused("The specified initiator nickname or identifier was not found in"
                  " the system.", -10386)


def parse(tokens, positional_after, keywords, flags=()):
    """Keyword arguments, in any order, then the positional ones."""
    opts, rest, i = {}, [], 0
    while i < len(tokens):
        t = tokens[i]
        if t in flags:
            opts[t] = True
            i += 1
        elif t in keywords:
            if i + 1 >= len(tokens):
                raise Refused(f"Missing value for '{t}'.")
            opts[t] = tokens[i + 1]
            i += 2
        else:
            rest.append(t)
            i += 1
    allowed = positional_after if isinstance(positional_after, tuple) else (positional_after,)
    if len(rest) not in allowed:
        raise Refused("Invalid or missing parameter: " + " ".join(tokens))
    return opts, rest


def cmd(tokens):
    if len(tokens) < 2:
        raise Refused("Unrecognized command.")
    verb, obj, args = tokens[0].lower(), tokens[1].lower(), tokens[2:]

    if (verb, obj) == ("show", "system"):
        return {"system": [{"object-name": "system", "system-name": "FAKE-MSA",
                            "product-id": "MSA 2070 FAKE"}]}

    if (verb, obj) == ("show", "pools"):
        used = sum(v["size"] for v in VOLUMES.values() if not v.get("parent"))
        total = 10 * 2**40
        return {"pools": [{"object-name": "pools", "name": p,
                           "total-size-numeric": total // BLOCK,
                           "total-avail-numeric": (total - used) // BLOCK,
                           "volumes": sum(1 for v in VOLUMES.values() if v["pool"] == p)}
                          for p in ("A", "B")]}

    if (verb, obj) == ("show", "license"):
        in_use = sum(1 for v in VOLUMES.values() if v.get("parent"))
        return {"license": [{"object-name": "license", "license-key": "",
                             "platform-max-snapshots": 1024,
                             "base-max-snapshots": 64, "max-snapshots": MAX_SNAPSHOTS[0],
                             "in-use-snapshots": in_use}]}

    if (verb, obj) == ("show", "disk-groups"):
        opts, rest = parse(args, (0, 1), ("pool",), ("detail",))
        rows = [{"object-name": "disk-group", "name": n, "pool": p,
                 "raidtype": rt, "raidtype-numeric": rn, "storage-type": "Virtual"}
                for n, p, rt, rn in DISK_GROUPS
                if "pool" not in opts or p == opts["pool"]]
        return {"disk-groups": rows}

    if (verb, obj) == ("show", "volumes"):
        opts, rest = parse(args, (0, 1), ("pattern", "pool", "type"), ("details",))
        if "type" in opts and opts["type"] not in (
                "base", "standard", "snapshot", "primary-volume", "secondary_volume"):
            raise Refused(f"Invalid type '{opts['type']}'.")
        rows = list(VOLUMES.values())
        if "pattern" in opts:
            # "Shows volumes whose names CONTAIN the specified string" --
            # a substring match, wildcards allowed; not a prefix match.
            rx = re.compile(re.escape(opts["pattern"]).replace(r"\*", ".*")
                            .replace(r"\?", "."))
            rows = [v for v in rows if rx.search(v["name"])]
        if "pool" in opts:
            rows = [v for v in rows if v["pool"] == opts["pool"]]
        if rest:
            names = rest[0].split(",")
            missing = [n for n in names if n not in VOLUMES]
            if missing:
                raise Refused(f"The volume '{missing[0]}' was not found.")
            rows = [VOLUMES[n] for n in names]
        return {"volumes": [volume_row(v) for v in rows]}

    if (verb, obj) == ("create", "volume"):
        opts, rest = parse(args, 1, ("pool", "size", "snapshot-retention-priority",
                                     "tier-affinity", "usage-type", "volume-group",
                                     "access", "lun", "initiator", "ports"))
        if opts.get("usage-type", "other") not in (
                "database", "virtualization", "email", "files", "other"):
            raise Refused(f"Invalid usage-type '{opts['usage-type']}'.")
        name = rest[0]
        if "pool" not in opts:
            raise Refused("The 'pool' parameter is required.")
        if "size" not in opts:
            raise Refused("The 'size' parameter is required.")
        check_name(name, 32, '",<\\', "volume")
        if name in VOLUMES:
            raise Refused(f"The name '{name}' is already in use.")
        size = size_bytes(opts["size"])
        if size < MIB4:
            raise Refused("The volume size is too small.")
        if any(p == opts["pool"] and rn == 2 for _, p, _, rn in DISK_GROUPS) \
                and size < DP_PLUS_MIN:
            raise Refused("For an MSA-DP+ disk group, the minimum volume size is 8GiB.")
        serial = new_serial()
        VOLUMES[name] = {"name": name, "id": f"V{SERIAL[0]}", "pool": opts["pool"],
                         "size": size, "serial": serial, "wwn": "600C0FF" + serial[6:31].upper(),
                         "parent": None, "ctime": int(time.time()),
                         "retention": opts.get("snapshot-retention-priority", "medium")}
        return {}

    if (verb, obj) == ("expand", "volume"):
        opts, rest = parse(args, 1, ("size",))
        v = VOLUMES.get(rest[0])
        if not v:
            raise Refused(f"The volume '{rest[0]}' was not found.")
        v["size"] += size_bytes(opts["size"])
        return {}

    if (verb, obj) == ("delete", "volumes"):
        _, rest = parse(args, 1, ())
        for name in rest[0].split(","):
            v = VOLUMES.get(name)
            if not v:
                raise Refused(f"The volume '{name}' was not found.")
            if children(name):
                raise Refused(f"The volume '{name}' has child snapshots and cannot be deleted.")
            if any(m["volume"] == name for m in MAPS):
                raise Refused(f"The volume '{name}' is mapped and cannot be deleted.")
        for name in rest[0].split(","):
            del VOLUMES[name]
        return {}

    if (verb, obj) == ("set", "volume"):
        opts, rest = parse(args, 1, ("name", "snapshot-retention-priority"))
        v = VOLUMES.get(rest[0])
        if not v:
            raise Refused(f"The volume '{rest[0]}' was not found.")
        if "name" in opts:
            new = opts["name"]
            check_name(new, 32, '",<\\', "volume")
            if new in VOLUMES:
                raise Refused(f"The name '{new}' is already in use.")
            del VOLUMES[v["name"]]
            for c in children(v["name"]):
                c["parent"] = new
            for m in MAPS:
                if m["volume"] == v["name"]:
                    m["volume"] = new
            v["name"] = new
            VOLUMES[new] = v
        return {}

    if (verb, obj) == ("create", "snapshots"):
        opts, rest = parse(args, 1, ("volumes",))
        sources = opts.get("volumes", "").split(",")
        names = rest[0].split(",")
        if len(sources) != len(names):
            raise Refused("The number of snapshot names does not match the number of volumes.")
        in_use = sum(1 for v in VOLUMES.values() if v.get("parent"))
        if in_use + len(names) > MAX_SNAPSHOTS[0]:
            raise Refused("Unable to create the snapshot because the maximum number"
                          " of snapshots has been reached.")
        for src, name in zip(sources, names):
            if src not in VOLUMES:
                raise Refused(f"The volume '{src}' was not found.")
            check_name(name, 24, "\"',:<>\\", "snapshot")
            if name in VOLUMES:
                raise Refused(f"The name '{name}' is already in use.")
        for src, name in zip(sources, names):
            s = VOLUMES[src]
            serial = new_serial()
            VOLUMES[name] = {"name": name, "id": f"V{SERIAL[0]}", "pool": s["pool"],
                             "size": s["size"], "serial": serial,
                             "wwn": "600C0FF" + serial[6:31].upper(), "parent": src,
                             "ctime": int(time.time()), "retention": s.get("retention")}
        return {}

    if (verb, obj) == ("show", "snapshots"):
        opts, rest = parse(args, 0, ("pattern", "pool", "type", "volume"))
        rows = [v for v in VOLUMES.values() if v.get("parent")]
        if "pattern" in opts:
            rx = re.compile(re.escape(opts["pattern"]).replace(r"\*", ".*")
                            .replace(r"\?", "."))
            rows = [v for v in rows if rx.search(v["name"])]
        if "volume" in opts:
            rows = [v for v in rows if v["parent"] == opts["volume"]]
        if "pool" in opts:
            rows = [v for v in rows if v["pool"] == opts["pool"]]
        return {"snapshots": [snapshot_row(v) for v in rows]}

    if (verb, obj) == ("delete", "snapshot"):
        _, rest = parse(args, 1, ())
        for name in rest[0].split(","):
            v = VOLUMES.get(name)
            if not v or not v.get("parent"):
                raise Refused(f"The snapshot '{name}' was not found.")
            if children(name):
                raise Refused(f"The snapshot '{name}' has child snapshots and cannot be deleted.")
            if any(m["volume"] == name for m in MAPS):
                raise Refused(f"The snapshot '{name}' is mapped and cannot be deleted.")
        for name in rest[0].split(","):
            del VOLUMES[name]
        return {}

    if (verb, obj) == ("rollback", "volume"):
        opts, rest = parse(args, 1, ("prompt", "snapshot"))
        if opts.get("prompt", "").lower() != "yes":
            # A script cannot answer the prompt; the real CLI waits for it.
            raise Refused("The command requires confirmation: add 'prompt yes'.")
        vol, snap = rest[0], opts.get("snapshot")
        if vol not in VOLUMES or snap not in VOLUMES:
            raise Refused("The volume or snapshot was not found.")
        node = VOLUMES[snap]
        while node.get("parent") and node["parent"] != vol:
            node = VOLUMES[node["parent"]]
        if node.get("parent") != vol:
            raise Refused(f"'{snap}' is not a snapshot of '{vol}'.")
        return {}

    if (verb, obj) == ("create", "host"):
        opts, rest = parse(args, 1, ("initiators", "host-group", "profile"))
        name = rest[0]
        check_name(name, 32, '",.<\\', "host")
        if name.lower() in (h.lower() for h in HOSTS):
            raise Refused("The specified host name is already in use.", RC_HOST_NAME_IN_USE)
        if "initiators" not in opts:
            raise Refused("The 'initiators' parameter is required.")
        check_free(opts["initiators"].split(","))
        HOSTS[name] = {"initiators": opts["initiators"].split(",")}
        return {}

    if (verb, obj) == ("add", "host-members"):
        opts, rest = parse(args, 1, ("initiators",))
        h = HOSTS.get(rest[0])
        if not h:
            raise Refused(f"The host '{rest[0]}' was not found.")
        check_free(opts.get("initiators", "").split(","), rest[0])
        for i in opts.get("initiators", "").split(","):
            if i and i not in h["initiators"]:
                h["initiators"].append(i)
        return {}

    if (verb, obj) == ("show", "host-groups"):
        # Hosts nest inside a group, initiators inside a host (rule 33). A
        # host in no group is shown under a placeholder group here; how the
        # real MSA presents one is NOT known.
        hosts = [{"object-name": "host", "durable-id": f"H{i}", "name": n,
                  "member-count": len(h["initiators"]),
                  "initiator": [{"object-name": "initiator", "id": ini,
                                 "nickname": "", "durable-id": f"I{i}_{j}"}
                                for j, ini in enumerate(h["initiators"])]}
                 for i, (n, h) in enumerate(sorted(HOSTS.items()))]
        return {"host-group": [{"object-name": "host-group", "durable-id": "UNGROUPEDHOSTS",
                                "name": "-ungrouped-", "member-count": len(hosts),
                                "host": hosts}]}

    if (verb, obj) == ("show", "initiators"):
        return {"initiator": [{"object-name": "initiator", "id": i, "nickname": ""}
                              for h in HOSTS.values() for i in h["initiators"]]}

    if (verb, obj) == ("map", "volume"):
        opts, rest = parse(args, 1, ("access", "initiator", "lun", "ports"))
        vol = rest[0]
        if vol not in VOLUMES:
            raise Refused(f"The volume '{vol}' was not found.")
        if "initiator" not in opts or "lun" not in opts:
            raise Refused("'initiator' and 'lun' are required.")
        host = resolve_target(opts["initiator"])
        lun = opts["lun"]
        for m in MAPS:
            if m["host"] == host and m["lun"] == lun and m["volume"] != vol:
                raise Refused("The specified LUN overlaps a previously defined LUN.", -3177)
        MAPS[:] = [m for m in MAPS if not (m["host"] == host and m["volume"] == vol)]
        MAPS.append({"volume": vol, "host": host, "lun": lun,
                     "access": opts.get("access", "read-write")})
        return {}

    if (verb, obj) == ("unmap", "volume"):
        opts, rest = parse(args, 1, ("initiator",))
        if "initiator" not in opts:
            # On the ME this removes the DEFAULT mapping, from every host.
            raise Refused("this fake refuses an unmap without 'initiator'")
        host = resolve_target(opts["initiator"])
        vol = rest[0]
        before = len(MAPS)
        MAPS[:] = [m for m in MAPS if not (m["host"] == host and m["volume"] == vol)]
        if len(MAPS) == before:
            raise Refused(f"The volume '{vol}' is not mapped to '{host}'.")
        return {}

    if (verb, obj) == ("show", "maps"):
        _, rest = parse(args, (0, 1), ())
        names = rest[0].split(",") if rest else sorted(VOLUMES)
        views = []
        for name in names:
            v = VOLUMES.get(name)
            if not v:
                raise Refused(f"The volume '{name}' was not found.")
            rows = [{"object-name": "host-view", "durable-id": f"{v['id']}_{m['host']}",
                     "parent-id": v["id"], "lun": m["lun"], "access": "read-write",
                     "access-numeric": 3, "identifier": "00c0ff" + m["host"],
                     "nickname": m["host"] + ".*", "ports": "0,1,2,3"}
                    for m in MAPS if m["volume"] == name]
            # Every volume carries its default-mapping placeholder (rule 39).
            rows.append({"object-name": "host-view", "durable-id": f"{v['id']}_all",
                         "parent-id": v["id"], "lun": "", "access": "not-mapped",
                         "access-numeric": 0, "identifier": "all other initiators",
                         "nickname": "", "ports": ""})
            views.append({"object-name": "volume-view", "durable-id": v["id"],
                          "volume-serial": v["serial"], "volume-name": name,
                          "volume-view-mappings": rows})
        return {"volume-view": views, "volume-group-view": []}

    if (verb, obj) == ("show", "ports"):
        return {"port": [
            {"object-name": "port", "port": p, "port-type": "iSCSI", "media": "iSCSI",
             "target-id": "iqn.2015-11.com.hpe:storage.msa2070.fake", "status": "Up",
             "health": "OK", "port-details": [{"object-name": "iscsi-port",
                                               "ip-version": "IPv4", "ip-address": ip}]}
            for p, ip in (("A1", "127.0.0.11"), ("B1", "127.0.0.12"))]}

    raise Refused("Unrecognized command: " + " ".join(tokens))


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def _send(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _session(self):
        key = self.headers.get("sessionKey")
        s = SESSIONS.get(key) if key else None
        if s:
            s["last"] = time.time()
        return key if s else None

    def _login(self, path):
        user = None
        auth = self.headers.get("Authorization", "")
        if path.rstrip("/") == "/api/login" and auth.startswith("Basic "):
            u, _, p = base64.b64decode(auth[6:]).decode().partition(":")
            if USERS.get(u) == p:
                user = u
        else:
            digest = path.split("/api/login/", 1)[-1].strip("/").lower()
            for u, p in USERS.items():
                if hashlib.sha256(f"{u}_{p}".encode()).hexdigest() == digest:
                    user = u
        if not user:
            return self._send({"status": [status(False, "Authentication Unsuccessful", 2)]})
        if len(SESSIONS) >= MAX_SESSIONS[0]:
            return self._send({"status": [status(False, "The maximum number of"
                                                 " sessions has been reached.", 3)]})
        key = secrets.token_hex(16)
        SESSIONS[key] = {"user": user, "last": time.time()}
        return self._send({"status": [status(True, key, 1)]})

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/fake/state":
            return self._send({"sessions": len(SESSIONS), "volumes": VOLUMES,
                               "hosts": HOSTS, "maps": MAPS})
        if path.startswith("/api/login"):
            return self._login(path)

        key = self._session()
        if path.rstrip("/") == "/api/exit":
            if not key:
                # Refused, and the session it did not name is kept.
                return self._send({"status": [status(False, "Invalid session key", 2)]})
            del SESSIONS[key]
            return self._send({})
        if not key:
            return self._send({"status": [status(False, "Invalid session key", 2)]})

        if not path.startswith("/api/"):
            return self._send({"status": [status(False, "Unrecognized command.")]})
        tokens = [unquote(t) for t in path[len("/api/"):].split("/") if t != ""]
        try:
            data = cmd(tokens)
            data["status"] = [status(True)]
        except Refused as e:
            data = {"status": [status(False, str(e), e.code)]}
        return self._send(data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--cert", required=True)
    ap.add_argument("--max-sessions", type=int, default=4)
    ap.add_argument("--max-snapshots", type=int, default=64)
    a = ap.parse_args()
    MAX_SESSIONS[0] = a.max_sessions
    MAX_SNAPSHOTS[0] = a.max_snapshots

    srv = ThreadingHTTPServer(("127.0.0.1", a.port), H)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(a.cert)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    print(f"READY {srv.server_address[1]}", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
