#!/usr/bin/env python3
"""A fake HPE Nimble / Alletra 5000-6000 group, over real HTTPS, that REFUSES
what the real one refuses.

There is no NimbleOS simulator this project can use (spec 13.8). This is what
the real client (Nimble::API) and the real transport (Common::REST) are driven
against. It is NOT a model of NimbleOS: it knows only the requests this
plugin sends, and its value is entirely in its refusals. A fixture that
accepts anything restates the assumption under test (dellemc lesson 79).

What it enforces, and where each rule comes from (development specification,
chapter 13, which cites HPE's NimbleOS REST API Reference, HPE's SDKs and the
Cinder driver). Every one of them is NOT VERIFIED against an array:

  tokens     POST /v1/tokens {"data":{username,password,app_name}} -> 201
             with session_token (32 alphanumerics) and id (13.1). Every other
             request needs a live X-Auth-Token; an unknown or expired one is
             401 SM_http_unauthorized. DELETE /v1/tokens/<id> needs a live
             token too, and is refused without one - the session kept (dellemc
             lesson 79). Live tokens are capped (--max-sessions), answered
             with SM_err_max_sessions_reached (Go SDK ns_error.go).
  envelope   every request body is {"data":{...}}; errors are
             {"messages":[{code,severity,text,arguments}]}; an argument the
             request does not know is SM_unexpected_arg (13.2.1).
  listings   ?name= and other field filters match exactly; paged with
             startRow/endRow/totalRows and a SMALL default page (--page-size),
             so a client that reads one page only sees a short listing; a
             pageSize above the maximum is SM_too_large_page_size (13.2.1).
  names      volumes and snapshots NsVolSnapName (<=215, [A-Za-z0-9:.-], not
             starting with - : .); igroups NsObjectName (<=64). Volume names
             unique in the group (SM_duplicate_vol), snapshot names unique per
             volume (SM_eexist), igroup names unique (SM_eexist) (13.4).
  sizes      volume size in whole MiB, integers only; a smaller size is
             SM_vol_size_decreased unless 'force' (13.2.2, Update).
  offline    'online': false is refused with SM_vol_has_connections while the
             volume has an ACR and a connection is simulated, unless 'force'
             (13.2.2; cinder always sends force - this plugin must not).
  delete     a volume must be offline, and so must every snapshot of it
             (SM_vol_has_online_snap); a volume one of whose snapshots was
             cloned is SM_vol_has_clone; a snapshot that was cloned is
             SM_snap_has_clone; a volume in a volume collection is
             SM_vol_assoc_volcoll (13.2.2, Delete).
  restore    the volume must be offline: SM_err_vol_not_offline_on_restore
             (Go SDK), or SM_ebusy with --restore-busy-code ("fiji and
             below", 13.5).
  ACRs       an ACR without initiator_group_id grants EVERY initiator (13.7,
             ACR Create) - accepted, as the array does, and recorded in
             violations['acr_without_igroup']; apply_to defaults to 'both'
             (13.3); the LUN is chosen by the fake. A second ACR of one
             volume for one igroup is SM_eexist.
  clones     POST /v1/volumes {clone:true, base_snap_id} copies the size and
             INHERITS the parent's ACRs unless inherit_acl is false (13.3);
             --old-inherit-acl answers inherit_acl with SM_unexpected_arg
             (13.9 question 6).
  snapshots  the listing needs a vol_id or vol_name filter (13.2.2, from HPE's
             tests and a community answer); expiry_after is accepted, or
             refused with SM_unexpected_arg under --old-expiry (13.7).
  folders    a folder_id must name a folder IN the volume's pool
             (FAKE_folder_not_in_pool: folder names are unique per pool only,
             folders.md); a perfpolicy_id must exist. Folder 'pve' exists in
             both pools.
  times      creation_time is strictly increasing across volumes and
             snapshots, so "the latest snapshot" always has an answer.
  initiators iSCSI needs iqn AND label; FC needs a wwpn in the colon form
             'aa:bb:..' (13.6.4); every initiator needs initiator_group_id. An
             initiator already in another igroup is SM_duplicate_initiator.
  jobs       with an operation listed in 'async' (control), the request
             answers 202 with arguments.job_id, and GET /v1/jobs/<id> reports
             state/result (13.2.1). 'fail' finishes done/failed WITHOUT
             applying the operation; 'stuck' never finishes; 'cancel' is
             canceled.

Codes whose name starts with FAKE_ are this fake's own: the documentation
does not say what the array answers (deleting an online volume, an invalid
name, a snapshot listing without a filter, a malformed body).

Recorded, so a test can assert the client never does them
(violations in GET /fake/state): force_sent, acr_without_igroup,
acr_apply_to (every apply_to value received, None for "not sent"),
acr_lun_sent, forbidden_create_fields (agent_type, force, reserve,
thinly_provisioned, limit, warn_level), initiator_ip_address,
initiator_alias, page_size_sent.

Control: POST /fake/control (no token) with a JSON object of
  connections {volume name: n}, expire_tokens true, async {op: mode},
  old_inherit_acl, old_expiry, restore_busy_code, name_filter
  ('exact' | 'ignore' | 'empty' | 'prefix'), partial_get, forbid [op],
  transform_names, volcoll [volume name], snap_online [snapshot name],
  page_size, hide_num_connections (the volume rows carry no
  num_connections), group {field: value} (change a group setting the
  group row already has).
where op is 'METHOD /collection' or 'POST /volumes/actions/restore', and
mode is 'ok', 'fail', 'stuck' or 'cancel'.

Usage:

    openssl req -x509 -newkey rsa:2048 -keyout k.pem -out k.pem -days 2 \\
        -nodes -subj "/CN=127.0.0.1"
    python3 t/fake/nimble.py --port 0 --cert k.pem [--max-sessions 4]

Prints 'READY <port>' once listening. GET /fake/state (no token) returns the
tokens, objects and violations as JSON. Not an HPE product.
"""
import argparse, json, re, secrets, ssl, string, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qsl

MIB = 1024 * 1024
USERS = {"admin": "Nimble_1234"}
LOCK = threading.RLock()

TOKENS = {}      # token -> {"id", "user", "last"}
VOLUMES = {}     # id -> row
SNAPS = {}       # id -> row
IGROUPS = {}     # id -> row
INITIATORS = {}  # id -> row
ACRS = {}        # id -> row
JOBS = {}        # id -> {"row", "mode", "polls"}
LOG = []         # recent requests
VIOLATIONS = {
    "force_sent": [], "acr_without_igroup": [], "acr_apply_to": [],
    "acr_lun_sent": [], "forbidden_create_fields": [],
    "initiator_ip_address": [], "initiator_alias": [], "page_size_sent": [],
}
CONF = {
    "max_sessions": 4, "page_size": 3, "max_page_size": 1000,
    "token_ttl": 0, "connections": {}, "async": {},
    "old_inherit_acl": False, "old_expiry": False, "restore_busy_code": False,
    "name_filter": "exact", "partial_get": False, "forbid": [],
    "transform_names": False, "volcoll": [], "snap_online": [],
    "hide_num_connections": False,
}

GROUP = {
    "id": "0001" + "a" * 38, "name": "fake-group",
    "group_target_enabled": True,
    "group_target_name": "iqn.2007-11.com.nimblestorage:fake-group-g00000000",
    "default_iscsi_target_scope": "group",
    "iscsi_enabled": True, "fc_enabled": True,
    "unique_name_enabled": False,
    "autoclean_unmanaged_snapshots_enabled": True,
    "group_snapshot_ttl": 24, "version_current": "6.1.2.0-fake",
}
POOLS = {
    "0a" + "1" * 40: {"id": "0a" + "1" * 40, "name": "default",
                      "capacity": 10 * 2**40, "usage": 2 * 2**40,
                      "free_space": 8 * 2**40, "usage_valid": True},
    "0a" + "2" * 40: {"id": "0a" + "2" * 40, "name": "pool2",
                      "capacity": 4 * 2**40, "usage": 2**40,
                      "free_space": 3 * 2**40, "usage_valid": False},
}
NETWORK_CONFIGS = [{
    "id": "17" + "3" * 40, "name": "active", "role": "active",
    "subnet_list": [
        {"label": "mgmt", "type": "mgmt", "allow_iscsi": False,
         "discovery_ip": "127.0.0.1"},
        {"label": "data1", "type": "data", "allow_iscsi": True,
         "discovery_ip": "127.0.0.20"},
        {"label": "data2", "type": "mgmt,data", "allow_iscsi": True,
         "discovery_ip": "127.0.0.30"},
    ],
    "array_list": [{"name": "fake-a", "nic_list": [
        {"name": "eth1", "data_ip": "127.0.0.5", "subnet_label": "mgmt"},
        {"name": "tg1a", "data_ip": "127.0.0.21", "subnet_label": "data1"},
        {"name": "tg1b", "data_ip": "127.0.0.22", "subnet_label": "data1"},
        {"name": "tg2a", "data_ip": "127.0.0.31", "subnet_label": "data2"},
    ]}],
}, {
    "id": "17" + "4" * 40, "name": "backup", "role": "backup",
    "subnet_list": [{"label": "data1", "type": "data", "allow_iscsi": True}],
    "array_list": [{"name": "fake-a", "nic_list": [
        {"name": "tg1a", "data_ip": "127.0.0.99", "subnet_label": "data1"}]}],
}]
# Folder names are unique per pool, not per group (folders.md): 'pve' exists
# in both pools, so a client that looks a folder up by name alone picks
# whichever comes first.
FOLDERS = {
    "2f" + "1" * 40: {"id": "2f" + "1" * 40, "name": "pve", "pool_id": "0a" + "1" * 40,
                      "pool_name": "default", "fqn": "/default/pve"},
    "2f" + "2" * 40: {"id": "2f" + "2" * 40, "name": "pve", "pool_id": "0a" + "2" * 40,
                      "pool_name": "pool2", "fqn": "/pool2/pve"},
    "2f" + "3" * 40: {"id": "2f" + "3" * 40, "name": "other", "pool_id": "0a" + "2" * 40,
                      "pool_name": "pool2", "fqn": "/pool2/other"},
}
PERF_POLICIES = {
    "03" + "1" * 40: {"id": "03" + "1" * 40, "name": "default", "block_size": 4096},
    "03" + "2" * 40: {"id": "03" + "2" * 40, "name": "VMware ESX 5", "block_size": 4096},
}
CLOCK = [1700000000]


def tick():
    # Strictly increasing creation times, so two objects made in one second
    # still have an order (the plugin's latest-snapshot rule reads it).
    with LOCK:
        CLOCK[0] += 1
        return CLOCK[0]


FC_INTERFACES = [
    {"id": "12" + "5" * 40, "name": "fc1a", "wwpn": "56:c9:ce:90:00:00:00:01",
     "online": True, "array_name_or_serial": "fake-a"},
    {"id": "12" + "6" * 40, "name": "fc1b", "wwpn": "56:C9:CE:90:00:00:00:02",
     "online": True, "array_name_or_serial": "fake-a"},
    {"id": "12" + "7" * 40, "name": "fc2a", "wwpn": "56:c9:ce:90:00:00:00:03",
     "online": False, "array_name_or_serial": "fake-a"},
]

NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9:.-]{0,214}\Z")
OBJ_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9:.-]{0,63}\Z")
WWPN_RE = re.compile(r"\A[0-9a-f]{2}(?::[0-9a-f]{2}){7}\Z")
FORBIDDEN_CREATE = ("agent_type", "force", "reserve", "thinly_provisioned",
                    "limit", "warn_level")


class Refused(Exception):
    def __init__(self, http, code, text, **args):
        super().__init__(text)
        self.http, self.code, self.text, self.args_ = http, code, text, args


def new_id(kind):
    return kind + secrets.token_hex(20)


def new_token():
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(32))


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def is_bool(v):
    return isinstance(v, bool)


def check_fields(data, allowed):
    for k in data:
        if k not in allowed:
            raise Refused(400, "SM_unexpected_arg", f"Unexpected argument '{k}'",
                          arg=k)


def check_name(name, regex=NAME_RE):
    if not isinstance(name, str) or not regex.match(name):
        raise Refused(400, "FAKE_invalid_name", f"Invalid name '{name}'")


def vol_by_name(name):
    for v in VOLUMES.values():
        if v["name"] == name:
            return v
    return None


def connections(vol):
    return int(CONF["connections"].get(vol["name"], 0))


def acrs_of(vol_id):
    return [a for a in ACRS.values() if a["vol_id"] == vol_id]


def vol_row(v):
    row = dict(v)
    if CONF["hide_num_connections"]:
        row.pop("num_connections", None)
    else:
        row["num_connections"] = connections(v)
    snaps = [s for s in SNAPS.values() if s["vol_id"] == v["id"]]
    row["num_snaps"] = len(snaps)
    row["online_snaps"] = [{"id": s["id"], "name": s["name"]} for s in snaps
                           if snap_is_online(s)]
    row["access_control_records"] = [
        {"acr_id": a["id"], "initiator_group_id": a["initiator_group_id"],
         "initiator_group_name": a["initiator_group_name"],
         "apply_to": a["apply_to"], "lun": a["lun"]} for a in acrs_of(v["id"])]
    row["volcoll_id"] = ("0700" + "9" * 38) if v["name"] in CONF["volcoll"] else ""
    return row


def snap_is_online(s):
    return s["online"] or s["name"] in CONF["snap_online"]


def snap_row(s):
    row = dict(s)
    row["online"] = snap_is_online(s)
    return row


def igroup_row(g):
    row = dict(g)
    inits = [i for i in INITIATORS.values() if i["initiator_group_id"] == g["id"]]
    row["iscsi_initiators"] = [{"id": i["id"], "iqn": i["iqn"], "label": i["label"],
                                "ip_address": i.get("ip_address") or ""}
                               for i in inits if i["access_protocol"] == "iscsi"]
    row["fc_initiators"] = [{"id": i["id"], "wwpn": i["wwpn"]}
                            for i in inits if i["access_protocol"] == "fc"]
    row["volume_count"] = len({a["vol_id"] for a in ACRS.values()
                               if a["initiator_group_id"] == g["id"]})
    return row


def collection_rows(coll):
    if coll == "volumes":
        return [vol_row(v) for v in VOLUMES.values()]
    if coll == "snapshots":
        return [snap_row(s) for s in SNAPS.values()]
    if coll == "initiator_groups":
        return [igroup_row(g) for g in IGROUPS.values()]
    if coll == "initiators":
        return [dict(i) for i in INITIATORS.values()]
    if coll == "access_control_records":
        return [dict(a) for a in ACRS.values()]
    if coll == "pools":
        return [dict(p) for p in POOLS.values()]
    if coll == "folders":
        return [dict(f) for f in FOLDERS.values()]
    if coll == "performance_policies":
        return [dict(p) for p in PERF_POLICIES.values()]
    if coll == "groups":
        return [dict(GROUP)]
    if coll == "network_configs":
        return [json.loads(json.dumps(c)) for c in NETWORK_CONFIGS]
    if coll == "fibre_channel_interfaces":
        return [dict(f) for f in FC_INTERFACES]
    if coll == "jobs":
        return [dict(j["row"]) for j in JOBS.values()]
    return None


# ---------------------------------------------------------------------------
# Operations (applied immediately; a 202 wraps the result in a job)
# ---------------------------------------------------------------------------

def op_volume_create(d):
    if "clone" in d or "base_snap_id" in d or "inherit_acl" in d:
        return op_volume_clone(d)
    check_fields(d, ("name", "size", "pool_id", "description",
                     "iscsi_target_scope", "perfpolicy_id", "folder_id",
                     "online") + FORBIDDEN_CREATE)
    for k in FORBIDDEN_CREATE:
        if k in d:
            VIOLATIONS["forbidden_create_fields"].append(k)
            if k == "force":
                VIOLATIONS["force_sent"].append("POST /volumes")
    name = d.get("name")
    check_name(name)
    size = d.get("size")
    if not is_int(size) or size <= 0:
        raise Refused(400, "SM_invalid_arg_value", "size must be a positive integer (MiB)")
    pool_id = d.get("pool_id")
    if pool_id is not None and pool_id not in POOLS:
        raise Refused(404, "SM_pool_not_found", "No such pool")
    pool_id = pool_id or "0a" + "1" * 40
    scope = d.get("iscsi_target_scope", GROUP["default_iscsi_target_scope"])
    if scope not in ("group", "volume"):
        raise Refused(400, "SM_invalid_arg_value", "invalid iscsi_target_scope")
    extra = {}
    if "folder_id" in d:
        folder = FOLDERS.get(d["folder_id"])
        if not folder:
            raise Refused(404, "SM_enoent", "No such folder")
        # FAKE_: the documentation does not say what the array answers for a
        # folder of another pool; that it is refused is the safe reading.
        if folder["pool_id"] != pool_id:
            raise Refused(400, "FAKE_folder_not_in_pool",
                          "The folder is not in the volume's pool")
        extra["folder_id"] = folder["id"]
    if "perfpolicy_id" in d:
        if d["perfpolicy_id"] not in PERF_POLICIES:
            raise Refused(404, "SM_enoent", "No such performance policy")
        extra["perfpolicy_id"] = d["perfpolicy_id"]
    return make_volume(name, size, pool_id, d.get("description", ""), scope, **extra)


def make_volume(name, size, pool_id, desc, scope, **extra):
    if CONF["transform_names"]:
        name = name + ".x1"
    if vol_by_name(name):
        raise Refused(409, "SM_duplicate_vol", f"Duplicate volume name '{name}'")
    vid = new_id("06")
    v = {"id": vid, "name": name, "size": size, "pool_id": pool_id,
         "pool_name": POOLS[pool_id]["name"], "description": desc,
         "serial_number": secrets.token_hex(16), "online": True,
         "vol_state": "online", "clone": False, "parent_vol_id": "",
         "base_snap_id": "", "iscsi_target_scope": scope,
         "target_name": GROUP["group_target_name"] if scope == "group"
                        else f"iqn.2007-11.com.nimblestorage:{name}-v{vid[:8]}",
         "vol_usage_mapped_bytes": 0, "total_usage_bytes": 0,
         "offline_reason": "", "creation_time": tick(),
         "base_snap_name": "", "parent_vol_name": ""}
    v.update(extra)
    VOLUMES[vid] = v
    return vol_row(v)


def op_volume_clone(d):
    check_fields(d, ("name", "clone", "base_snap_id", "inherit_acl",
                     "description", "online", "pool_id") + FORBIDDEN_CREATE)
    for k in FORBIDDEN_CREATE:
        if k in d:
            VIOLATIONS["forbidden_create_fields"].append(k)
    if "inherit_acl" in d and CONF["old_inherit_acl"]:
        raise Refused(400, "SM_unexpected_arg", "Unexpected argument 'inherit_acl'",
                      arg="inherit_acl")
    if d.get("clone") is not True:
        raise Refused(400, "SM_invalid_arg_value", "base_snap_id needs clone true")
    snap = SNAPS.get(d.get("base_snap_id"))
    if not snap:
        raise Refused(404, "SM_enoent", "No such snapshot")
    name = d.get("name")
    check_name(name)
    if "size" in d:
        raise Refused(400, "SM_unexpected_arg", "size cannot be given for a clone")
    parent = VOLUMES[snap["vol_id"]]
    row = make_volume(name, parent["size"], parent["pool_id"],
                      d.get("description", ""), parent["iscsi_target_scope"],
                      clone=True, parent_vol_id=parent["id"],
                      parent_vol_name=parent["name"],
                      base_snap_id=snap["id"], base_snap_name=snap["name"])
    if d.get("inherit_acl") is not False:
        for a in acrs_of(parent["id"]):
            make_acr(row["id"], a["initiator_group_id"], a["apply_to"])
    return vol_row(VOLUMES[row["id"]])


def op_volume_update(vid, d):
    v = VOLUMES.get(vid)
    if not v:
        raise Refused(404, "SM_enoent", "No such volume")
    check_fields(d, ("name", "size", "online", "force", "description",
                     "volcoll_id"))
    force = d.get("force") is True
    if "force" in d:
        VIOLATIONS["force_sent"].append("PUT /volumes")
    if "name" in d:
        check_name(d["name"])
        other = vol_by_name(d["name"])
        if other and other["id"] != vid:
            raise Refused(409, "SM_eexist", "Object exists")
    if "size" in d:
        if not is_int(d["size"]) or d["size"] <= 0:
            raise Refused(400, "SM_invalid_arg_value", "size must be a positive integer (MiB)")
        if d["size"] < v["size"] and not force:
            raise Refused(400, "SM_vol_size_decreased",
                          "Volume size decreased. Use force option to proceed")
    if "online" in d:
        if not is_bool(d["online"]):
            raise Refused(400, "SM_invalid_arg_value", "online must be a boolean")
        if (d["online"] is False and v["online"] and acrs_of(vid)
                and connections(v) > 0 and not force):
            raise Refused(409, "SM_vol_has_connections",
                          "Initiators are connected to volume")
    if "name" in d:
        v["name"] = d["name"]
    if "size" in d:
        v["size"] = d["size"]
    if "online" in d:
        v["online"] = d["online"]
        v["vol_state"] = "online" if d["online"] else "offline"
    if "description" in d:
        v["description"] = d["description"]
    return vol_row(v)


def op_volume_delete(vid):
    v = VOLUMES.get(vid)
    if not v:
        raise Refused(404, "SM_enoent", "No such object")
    if v["name"] in CONF["volcoll"]:
        raise Refused(409, "SM_vol_assoc_volcoll",
                      "Volume is associated with a volume collection")
    snaps = [s for s in SNAPS.values() if s["vol_id"] == vid]
    if any(c["base_snap_id"] in {s["id"] for s in snaps} for c in VOLUMES.values()):
        raise Refused(409, "SM_vol_has_clone", "Volume has clones")
    if v["online"]:
        raise Refused(409, "FAKE_vol_online",
                      "The volume as well as all of its snapshots must be offline")
    if any(snap_is_online(s) for s in snaps):
        raise Refused(409, "SM_vol_has_online_snap", "Volume has online snapshots")
    for s in snaps:
        del SNAPS[s["id"]]
    for a in acrs_of(vid):
        del ACRS[a["id"]]
    del VOLUMES[vid]
    return {}


def op_restore(vid, d):
    v = VOLUMES.get(vid)
    if not v:
        raise Refused(404, "SM_enoent", "No such volume")
    check_fields(d, ("id", "base_snap_id"))
    if d.get("id") != vid:
        raise Refused(400, "SM_invalid_arg_value", "id does not match the path")
    snap = SNAPS.get(d.get("base_snap_id"))
    if not snap or snap["vol_id"] != vid:
        raise Refused(404, "SM_enoent", "No such snapshot of this volume")
    if v["online"]:
        if CONF["restore_busy_code"]:
            raise Refused(409, "SM_ebusy", "Device or resource busy")
        raise Refused(409, "SM_err_vol_not_offline_on_restore",
                      "Volume must be offline to restore")
    v["restored_from"] = snap["name"]
    return vol_row(v)


def op_snapshot_create(d):
    allowed = ["name", "vol_id", "description", "online", "writable", "app_uuid",
               "metadata", "agent_type"]
    if not CONF["old_expiry"]:
        allowed.append("expiry_after")
    check_fields(d, tuple(allowed))
    if "agent_type" in d:
        VIOLATIONS["forbidden_create_fields"].append("agent_type")
    vol = VOLUMES.get(d.get("vol_id"))
    if not vol:
        raise Refused(404, "SM_enoent", "No such volume")
    name = d.get("name")
    check_name(name)
    if any(s["name"] == name and s["vol_id"] == vol["id"] for s in SNAPS.values()):
        raise Refused(409, "SM_eexist", "Object exists")
    if "expiry_after" in d and not is_int(d["expiry_after"]):
        raise Refused(400, "SM_invalid_arg_value", "expiry_after must be an integer")
    sid = new_id("04")
    s = {"id": sid, "name": name, "vol_id": vol["id"], "vol_name": vol["name"],
         "online": d.get("online") is True, "writable": d.get("writable") is True,
         "expiry_after": d.get("expiry_after", 24), "is_unmanaged": True,
         "is_manually_managed": False, "size": vol["size"] * MIB,
         "serial_number": secrets.token_hex(16),
         "description": d.get("description", ""), "creation_time": tick()}
    SNAPS[sid] = s
    return snap_row(s)


def op_snapshot_delete(sid):
    s = SNAPS.get(sid)
    if not s:
        raise Refused(404, "SM_enoent", "No such object")
    if any(v["base_snap_id"] == sid for v in VOLUMES.values()):
        raise Refused(409, "SM_snap_has_clone", "Snapshot has clones")
    if snap_is_online(s):
        raise Refused(409, "FAKE_snap_online", "Snapshot must be offline")
    del SNAPS[sid]
    return {}


def op_igroup_create(d):
    check_fields(d, ("name", "access_protocol", "description", "target_subnets",
                     "iscsi_initiators", "fc_initiators", "host_type"))
    name = d.get("name")
    check_name(name, OBJ_RE)
    if d.get("access_protocol") not in ("iscsi", "fc"):
        raise Refused(400, "SM_invalid_arg_value", "access_protocol must be iscsi or fc")
    if any(g["name"] == name for g in IGROUPS.values()):
        raise Refused(409, "SM_eexist", "Object exists")
    gid = new_id("02")
    IGROUPS[gid] = {"id": gid, "name": name, "full_name": name,
                    "access_protocol": d["access_protocol"],
                    "description": d.get("description", ""),
                    "target_subnets": d.get("target_subnets", [])}
    return igroup_row(IGROUPS[gid])


def op_igroup_delete(gid):
    if gid not in IGROUPS:
        raise Refused(404, "SM_enoent", "No such object")
    if any(a["initiator_group_id"] == gid for a in ACRS.values()):
        raise Refused(409, "SM_ebusy", "Initiator group is in use")
    for i in [i for i in INITIATORS.values() if i["initiator_group_id"] == gid]:
        del INITIATORS[i["id"]]
    del IGROUPS[gid]
    return {}


def op_initiator_create(d):
    check_fields(d, ("access_protocol", "initiator_group_id", "label", "iqn",
                     "ip_address", "wwpn", "alias", "override_existing_alias"))
    gid = d.get("initiator_group_id")
    if not gid or gid not in IGROUPS:
        raise Refused(400, "SM_invalid_arg_value", "initiator_group_id is required")
    g = IGROUPS[gid]
    proto = d.get("access_protocol")
    if proto != g["access_protocol"]:
        raise Refused(400, "SM_invalid_arg_value", "protocol differs from the group's")
    if "ip_address" in d:
        VIOLATIONS["initiator_ip_address"].append(d["ip_address"])
    if "alias" in d:
        VIOLATIONS["initiator_alias"].append(d["alias"])
    if proto == "iscsi":
        iqn, label = d.get("iqn"), d.get("label")
        if not isinstance(iqn, str) or not iqn:
            raise Refused(400, "SM_invalid_initiator_iqn", "iqn is required")
        if not isinstance(label, str) or not label:
            raise Refused(400, "SM_invalid_initiator_label", "label is required")
        for i in INITIATORS.values():
            if i["access_protocol"] == "iscsi" and i["iqn"].lower() == iqn.lower():
                raise Refused(409, "SM_duplicate_initiator", "Duplicate initiator")
        row = {"iqn": iqn, "label": label, "ip_address": d.get("ip_address", "")}
    elif proto == "fc":
        wwpn = d.get("wwpn")
        if not isinstance(wwpn, str) or not WWPN_RE.match(wwpn):
            raise Refused(400, "SM_invalid_initiator_wwpn", "Invalid WWPN")
        for i in INITIATORS.values():
            if i["access_protocol"] == "fc" and i["wwpn"] == wwpn:
                raise Refused(409, "SM_duplicate_initiator", "Duplicate initiator")
        row = {"wwpn": wwpn, "alias": d.get("alias", "")}
    else:
        raise Refused(400, "SM_invalid_arg_value", "access_protocol must be iscsi or fc")
    iid = new_id("0d")
    row.update({"id": iid, "access_protocol": proto, "initiator_group_id": gid,
                "initiator_group_name": g["name"]})
    INITIATORS[iid] = row
    return dict(row)


def make_acr(vol_id, gid, apply_to, lun=None):
    v = VOLUMES[vol_id]
    if gid:
        if any(a["vol_id"] == vol_id and a["initiator_group_id"] == gid
               for a in ACRS.values()):
            raise Refused(409, "SM_eexist", "Object exists")
        used = {a["lun"] for a in ACRS.values() if a["initiator_group_id"] == gid}
        if lun is None:
            lun = next(n for n in range(0, 2048) if n not in used)
    aid = new_id("0e")
    a = {"id": aid, "vol_id": vol_id, "vol_name": v["name"],
         "initiator_group_id": gid or "",
         "initiator_group_name": IGROUPS[gid]["name"] if gid else "",
         "apply_to": apply_to, "lun": lun if lun is not None else 0,
         "snap_id": "", "access_protocol":
             IGROUPS[gid]["access_protocol"] if gid else "iscsi"}
    ACRS[aid] = a
    return dict(a)


def op_acr_create(d):
    check_fields(d, ("vol_id", "initiator_group_id", "apply_to", "lun", "snap_id",
                     "chap_user_id", "pe_id"))
    if d.get("vol_id") not in VOLUMES:
        raise Refused(404, "SM_enoent", "No such volume")
    gid = d.get("initiator_group_id") or ""
    VIOLATIONS["acr_apply_to"].append(d.get("apply_to"))
    if "lun" in d:
        VIOLATIONS["acr_lun_sent"].append(d["lun"])
    if not gid:
        # The array accepts it and grants the volume to every initiator.
        VIOLATIONS["acr_without_igroup"].append(d["vol_id"])
    elif gid not in IGROUPS:
        raise Refused(404, "SM_enoent", "No such initiator group")
    apply_to = d.get("apply_to", "both")
    if apply_to not in ("volume", "snapshot", "both", "pe", "vvol_volume",
                        "vvol_snapshot"):
        raise Refused(400, "SM_invalid_arg_value", "invalid apply_to")
    lun = d.get("lun")
    if lun is not None and not is_int(lun):
        raise Refused(400, "SM_invalid_arg_value", "lun must be an integer")
    return make_acr(d["vol_id"], gid, apply_to, lun)


def op_acr_delete(aid):
    if aid not in ACRS:
        raise Refused(404, "SM_enoent", "No such object")
    del ACRS[aid]
    return {}


# ---------------------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------------------

def as_job(op, run):
    """Run the operation now, or wrap it in a job if 'async' names it."""
    mode = CONF["async"].get(op)
    if not mode:
        return None, run()
    jid = new_id("3c")
    row = {"id": jid, "name": op, "op": op, "state": "inprogress",
           "result": "", "object_id": "", "response": ""}
    if mode == "ok":
        try:
            obj = run()
            row["object_id"] = obj.get("id", "") if isinstance(obj, dict) else ""
            row["result_mode"] = "succeeded"
        except Refused as e:
            row["result_mode"] = "failed"
            row["response"] = json.dumps({"messages": [msg(e)]})
    elif mode == "fail":
        row["result_mode"] = "failed"
        row["response"] = json.dumps({"messages": [{
            "code": "SM_enospc", "severity": "error",
            "text": "No space left", "arguments": {}}]})
    elif mode == "cancel":
        row["result_mode"] = "cancel"
    elif mode == "noresult":
        row["result_mode"] = ""
    else:
        row["result_mode"] = "stuck"
    JOBS[jid] = {"row": row, "polls": 0}
    return jid, None


def job_view(jid):
    j = JOBS[jid]
    j["polls"] += 1
    row = dict(j["row"])
    mode = row.pop("result_mode")
    if j["polls"] >= 2 and mode != "stuck":
        if mode == "cancel":
            row["state"] = "canceled"
        else:
            row["state"] = "done"
            row["result"] = mode
    return row


def msg(e):
    return {"code": e.code, "severity": "error", "text": e.text,
            "arguments": e.args_}


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def _reply(self, code, obj):
        body = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(code)
        if body:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _refuse(self, e):
        return self._reply(e.http, {"messages": [msg(e)]})

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        if not raw:
            return None
        try:
            obj = json.loads(raw)
        except ValueError:
            raise Refused(400, "FAKE_bad_request", "Body is not JSON")
        if not isinstance(obj, dict) or not isinstance(obj.get("data"), dict) \
                or set(obj) - {"data"}:
            raise Refused(400, "FAKE_bad_request", "Body is not {\"data\":{...}}")
        return obj["data"]

    def _token(self):
        tok = self.headers.get("X-Auth-Token")
        t = TOKENS.get(tok) if tok else None
        if t and CONF["token_ttl"] and time.time() - t["last"] > CONF["token_ttl"]:
            del TOKENS[tok]
            t = None
        if not t:
            raise Refused(401, "SM_http_unauthorized", "Unauthorized")
        t["last"] = time.time()
        return tok

    def _handle(self, method):
        url = urlsplit(self.path)
        path, query = url.path, dict(parse_qsl(url.query, keep_blank_values=True))
        with LOCK:
            try:
                body = self._body() if method in ("POST", "PUT", "DELETE") else None
                LOG.append({"method": method, "path": path, "query": query,
                            "body": body,
                            "token": bool(self.headers.get("X-Auth-Token"))})
                del LOG[:-1000]
                if path == "/fake/state" and method == "GET":
                    return self._reply(200, self._state())
                if path == "/fake/control" and method == "POST":
                    return self._control(body)
                if not path.startswith("/v1/"):
                    raise Refused(404, "SM_enoent", "No such resource")
                parts = [p for p in path[len("/v1/"):].split("/") if p]
                return self._route(method, parts, query, body)
            except Refused as e:
                return self._refuse(e)

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PUT(self):
        self._handle("PUT")

    def do_DELETE(self):
        self._handle("DELETE")

    def _state(self):
        return {"sessions": len(TOKENS), "tokens": list(TOKENS),
                "volumes": list(VOLUMES.values()), "snapshots": list(SNAPS.values()),
                "igroups": [igroup_row(g) for g in IGROUPS.values()],
                "initiators": list(INITIATORS.values()), "acrs": list(ACRS.values()),
                "jobs": [j["row"] for j in JOBS.values()],
                "violations": VIOLATIONS, "log": LOG[-200:]}

    def _control(self, body):
        for k, v in (body or {}).items():
            if k == "expire_tokens":
                TOKENS.clear()
            elif k == "reset_log":
                LOG.clear()
            elif k == "group":
                # Group settings a test needs to change: GST, unique names,
                # autoclean. Only fields the group already has.
                for f, val in (v or {}).items():
                    if f not in GROUP:
                        raise Refused(400, "FAKE_bad_request", f"unknown group field '{f}'")
                    GROUP[f] = val
            elif k in CONF:
                CONF[k] = v
            else:
                raise Refused(400, "FAKE_bad_request", f"unknown control '{k}'")
        return self._reply(200, {"data": {k: CONF[k] for k in CONF}})

    def _route(self, method, parts, query, body):
        if parts == ["tokens"] and method == "POST":
            return self._login(body or {})
        if len(parts) == 2 and parts[0] == "tokens" and method == "DELETE":
            tok = self._token()
            for k, t in list(TOKENS.items()):
                if t["id"] == parts[1]:
                    del TOKENS[k]
                    return self._reply(200, {})
            raise Refused(404, "SM_enoent", "No such token")

        self._token()

        op = f"{method} /{parts[0]}" if parts else method
        if op in CONF["forbid"]:
            raise Refused(401, "SM_http_unauthorized", "Unauthorized")

        if method == "GET":
            return self._get(parts, query)

        data = body if body is not None else {}
        if method == "POST" and parts == ["volumes"]:
            return self._run(op, lambda: op_volume_create(data), 201)
        if method == "PUT" and len(parts) == 2 and parts[0] == "volumes":
            return self._run(op, lambda: op_volume_update(parts[1], data), 200)
        if method == "DELETE" and len(parts) == 2 and parts[0] == "volumes":
            return self._run(op, lambda: op_volume_delete(parts[1]), 200)
        if method == "POST" and len(parts) == 4 and parts[0] == "volumes" \
                and parts[2:] == ["actions", "restore"]:
            return self._run("POST /volumes/actions/restore",
                             lambda: op_restore(parts[1], data), 200)
        if method == "POST" and parts == ["snapshots"]:
            return self._run(op, lambda: op_snapshot_create(data), 201)
        if method == "DELETE" and len(parts) == 2 and parts[0] == "snapshots":
            return self._run(op, lambda: op_snapshot_delete(parts[1]), 200)
        if method == "POST" and parts == ["initiator_groups"]:
            return self._run(op, lambda: op_igroup_create(data), 201)
        if method == "DELETE" and len(parts) == 2 and parts[0] == "initiator_groups":
            return self._run(op, lambda: op_igroup_delete(parts[1]), 200)
        if method == "POST" and parts == ["initiators"]:
            return self._run(op, lambda: op_initiator_create(data), 201)
        if method == "POST" and parts == ["access_control_records"]:
            return self._run(op, lambda: op_acr_create(data), 201)
        if method == "DELETE" and len(parts) == 2 and parts[0] == "access_control_records":
            return self._run(op, lambda: op_acr_delete(parts[1]), 200)
        raise Refused(404, "SM_enoent", "No such resource")

    def _run(self, op, run, code):
        jid, obj = as_job(op, run)
        if jid:
            return self._reply(202, {"messages": [{
                "code": "SM_async_job_id", "severity": "info",
                "text": f"Job id: {jid}", "arguments": {"job_id": jid}}]})
        return self._reply(code, {"data": obj} if obj else {})

    def _login(self, d):
        check_fields(d, ("username", "password", "app_name", "source_ip"))
        if USERS.get(d.get("username")) != d.get("password") or not d.get("password"):
            raise Refused(401, "SM_http_unauthorized", "Unauthorized")
        if len(TOKENS) >= CONF["max_sessions"]:
            raise Refused(403, "SM_err_max_sessions_reached",
                          "Maximum number of sessions reached")
        tok, tid = new_token(), new_id("1f")
        TOKENS[tok] = {"id": tid, "user": d["username"], "last": time.time()}
        return self._reply(201, {"data": {
            "id": tid, "session_token": tok, "username": d["username"],
            "app_name": d.get("app_name", ""), "creation_time": int(time.time())}})

    def _get(self, parts, query):
        if len(parts) == 2 and parts[0] == "jobs":
            if parts[1] not in JOBS:
                raise Refused(404, "SM_enoent", "No such object")
            return self._reply(200, {"data": job_view(parts[1])})
        coll = parts[0] if parts else ""
        rows = collection_rows(coll)
        if rows is None:
            raise Refused(404, "SM_enoent", "No such resource")
        if len(parts) == 2 and parts[1] != "detail":
            for r in rows:
                if r.get("id") == parts[1]:
                    return self._reply(200, {"data": r})
            raise Refused(404, "SM_enoent", "No such object")
        if len(parts) > 2:
            raise Refused(404, "SM_enoent", "No such resource")

        start = query.pop("startRow", "0")
        size = query.pop("pageSize", None)
        query.pop("fields", None)
        if size is not None:
            VIOLATIONS["page_size_sent"].append(size)
            if not size.isdigit() or int(size) > CONF["max_page_size"]:
                raise Refused(400, "SM_too_large_page_size", "Page size too large")
            size = int(size)
        else:
            size = int(CONF["page_size"])
        if not start.isdigit():
            raise Refused(400, "SM_invalid_arg_value", "startRow")
        start = int(start)

        if coll == "snapshots" and not ({"vol_id", "vol_name"} & set(query)):
            raise Refused(400, "FAKE_missing_filter",
                          "Snapshot listing needs vol_id or vol_name")

        for k, v in query.items():
            if k == "name":
                mode = CONF["name_filter"]
                if mode == "ignore":
                    continue
                if mode == "empty":
                    rows = []
                    continue
                if mode == "prefix":
                    rows = [r for r in rows if str(r.get("name", "")).startswith(v)]
                    continue
            rows = [r for r in rows if str(r.get(k, "")) == v
                    or (isinstance(r.get(k), bool) and str(r[k]).lower() == v)]

        rows.sort(key=lambda r: r.get("id", ""))
        page = rows[start:start + size]
        out = {"startRow": start, "endRow": start + len(page),
               "totalRows": len(rows), "data": page}
        if CONF["partial_get"]:
            out["messages"] = [{"code": "SM_partial_response", "severity": "warning",
                                "text": "partial", "arguments": {}}]
        return self._reply(200, out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--cert", required=True)
    ap.add_argument("--max-sessions", type=int, default=4)
    ap.add_argument("--page-size", type=int, default=3)
    ap.add_argument("--token-ttl", type=int, default=0)
    ap.add_argument("--old-inherit-acl", action="store_true")
    ap.add_argument("--old-expiry", action="store_true")
    ap.add_argument("--restore-busy-code", action="store_true")
    a = ap.parse_args()
    CONF["max_sessions"] = a.max_sessions
    CONF["page_size"] = a.page_size
    CONF["token_ttl"] = a.token_ttl
    CONF["old_inherit_acl"] = a.old_inherit_acl
    CONF["old_expiry"] = a.old_expiry
    CONF["restore_busy_code"] = a.restore_busy_code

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
