# The first run on real hardware

繁體中文：[FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)

This page has two parts, one per storage type: the HPE MSA (`hpemsa`) first,
then [HPE Nimble / Alletra 5000/6000](#hpe-nimble--alletra-50006000)
(`hpenimble`). Neither has run on its array. The two parts share the
installation steps (1 and 2) and nothing else.

## HPE MSA

No disk has ever been created by this plugin on an HPE MSA. One MSA 2070 has
answered its login and one refused command (2026-12-30), and nothing more. There is no simulator: every
command, field name and refusal it relies on was read from HPE's MSA 2070/2072
CLI Reference Guide and exercised against a fake MSA written from the same
guide. The PowerVault ME code it was ported from has run on a Dell ME4024,
which shares the controller firmware lineage, and every reading in between is
an inference. **Every step on this page is NOT VERIFIED**; the point of the
first run is to change that.

So the first run is not a formality. This page is the order to do it in, what
to look at after each step, and what to send back. Work through it top to
bottom, on a test array, from one node, with one test VM, before anything else
uses the storage.

The data paths are Fibre Channel and iSCSI. **SAS is not implemented**: a
SAS-attached MSA cannot be configured at all, so there is nothing to try on
one.

Have ready:

- a test MSA 2070 or 2072 (a 2060, 2062 or 1060 is useful too; say which),
  with a virtual pool and nothing on it you need;
- a node you can afford to reboot;
- two array accounts: one with the `monitor` role for step 0, and one with
  `standard` or `manage` for the plugin;
- both controllers' management addresses, and the SMU open beside you;
- an hour.

[TESTING.md](TESTING.md) lists every field the plugin reads and every behaviour
it assumes. Keep it open: each answer below closes one of its lines.

---

## Step 0: capture the array's own answers (read-only)

This step changes nothing on the array and needs no plugin installed. It is
the most valuable thing a first tester can send, and it is worth doing even if
you go no further: it answers the field-name questions that no amount of
reading the guide can.

### With the probe

`pve-hpe-api-probe`, which this package installs, makes every capture of this
step in one command. Installing the package adds no storage and changes
nothing until one is added (step 1 checks exactly that). Where you would
rather not install it yet, run it from a copy of the source on any Linux
machine with `libwww-perl`, `libjson-perl` and `liburi-perl`:
`perl -Ilib bin/pve-hpe-api-probe ...`.

```bash
pve-hpe-api-probe --family msa --portal 192.0.2.10,192.0.2.11 --username monitor-user
```

It asks for the password, or reads the first line of `--password-file FILE`;
it never takes one on the command line, where `ps` and the shell history
would keep it. It makes the captures listed under *By hand* below, gives the
session back, and writes `hpe-msa-probe-<UTC time>/` and the same as a
`.tar.gz`. Read `summary.txt`, then send the archive. Beyond what curl can
capture, it records two things:

- `plugin-view.json`: what the plugin's own client makes of the answers. It
  uses the same login and the same parsers as the plugin, and reports the
  pools, the capacity, whether a pool is MSA-DP+, the snapshot licence, each
  volume's WWID, the iSCSI portals and target name, the FC ports, and every
  warning the client logged. A field name that is wrong shows up here as a
  failed check or an empty result.
- `host-view.json`: what this node sees, when it is connected to the array.
  For every SCSI device whose vendor is HP, HPE or Nimble, it records the
  vendor and model strings, whether the plugin's device gate accepts them,
  the WWID, the multipath map, and the array volume the WWID belongs to. For
  each target name the array reported, it records whether an iSCSI session
  on this node carries exactly that name ([TESTING.md](TESTING.md), MSA
  row 22). `--no-host` leaves this file out.

**It cannot change anything on the array.** Its client is the plugin's own,
subclassed so that every request other than a `show` command, the login and
the logout of its own session is refused before it is sent. `t/27-probe.t`
calls every write method on it against the fake array to prove it. On the
node it writes only its output directory, which it creates and never reuses.

Session keys, the password and the login hash are replaced with `REDACTED`
in every file, and the client addresses in `show_sessions` with
`REDACTED-ADDRESS`. WWNs, serial numbers, IQNs and WWPNs are kept on purpose:
matching them against what the node sees is the point.

Exit status: 0 done; 3 no session could be opened (the files say why, and
are worth sending too); 2 a usage error; 1 anything else.

| Option | Meaning |
|---|---|
| `--family msa\|nimble` | which array: `msa` for the MSA 2060/2062/2070/2072, `nimble` for Nimble and Alletra 5000/6000 |
| `--portal ADDR[,ADDR]` | management address; with both MSA controllers listed, the second is tried when the first does not answer |
| `--port PORT` | default 443 on the MSA, 5392 on a Nimble |
| `--username USER` | an account with a read-only role is enough |
| `--password-file FILE` | read the password from the file's first line instead of asking |
| `--output DIR` | the directory to create, default `./hpe-<family>-probe-<UTC time>`; an existing one is refused |
| `--volume NAME` | Nimble only: a volume that has snapshots, for the snapshot listing and the name-filter checks (default: the first volume listed) |
| `--no-host` | do not write `host-view.json` |
| `--verify-ssl` | verify the array's TLS certificate; off by default, as `hpe-ssl-verify` is |
| `--timeout SECONDS` | per request, 1 to 300, default 15 |

### By hand

When nothing can be installed anywhere, these commands make the array half
of the same captures. On any Linux machine that reaches the management address (`curl` and
`python3` are all it needs):

```bash
MSA=192.0.2.10                       # one controller's management address
read -rp 'MSA user (monitor role is enough): ' U
read -rsp 'Password: ' P; echo
HASH=$(printf '%s_%s' "$U" "$P" | sha256sum | cut -d' ' -f1); unset P

KEY=$(curl -sk -H 'dataType: json' "https://$MSA/api/login/$HASH" |
      python3 -c 'import json,sys; print(json.load(sys.stdin)["status"][0]["response"])')
unset HASH

mkdir -p msa-capture && cd msa-capture
for cmd in "show system" "show versions" "show pools" "show disk-groups" \
           "show volumes details" "show snapshots" "show maps" "show host-groups" \
           "show initiators" "show ports detail" "show license" \
           "show snapshot-space" "show sessions" "show inquiry"; do
    curl -sk -H 'dataType: json' -H "sessionKey: $KEY" \
        "https://$MSA/api/${cmd// //}" > "${cmd// /_}.json"
done

# Return the session. Without the sessionKey header the array ends nothing,
# and the session holds one of a limited number of slots for 30 minutes.
curl -sk -H 'dataType: json' -H "sessionKey: $KEY" "https://$MSA/api/exit" >/dev/null
unset KEY
ls -l
```

**Expected:** every file is JSON with a `status` object whose `return-code` is
`0`. A file holding HTML or an error says something too; keep it.

If the login does not return a key, the account may be LDAP-backed (HPE: the
SHA-256 login does not work for LDAP accounts); use a local account.

Before sending, remove what is secret: the `sessionKey` and any address column
of `show sessions`, and anything your site considers confidential. **Keep the
WWNs, serial numbers, IQNs and WWPNs**: comparing them against what the host
sees is what the capture is for. Replace a value consistently if you must hide
it, so that the same value still matches across files.

From a node that already sees an MSA LUN, if there is one, add:

```bash
multipath -ll
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
```

These answer the four questions only hardware can (vendor and product strings,
how the WWID is formed, the session limit, the initiator id format) and decide
whether the rest of this page can work.

---

## Before the storage exists

### 1. Install, and check nothing else moved

```bash
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/jt-pve-storage-hpe_all.deb
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_all.deb
systemctl restart pvestatd pvedaemon pveproxy     # on EVERY node
pvesm status > /tmp/after.txt
diff /tmp/before.txt /tmp/after.txt
```

**Expected:** no storage changes state. If every storage on the node went
`inactive` or vanished, the package broke the storage schema for the whole
node: remove it, restart `pvestatd`, and report it. If jt-pve-storage-dellemc
is installed on the node, its storages are in that diff too; this package is
built to sit beside it, and any change to them is a defect.

`restart` is not optional; a reload can leave the old Perl in memory. Confirm
the PID changed:

```bash
systemctl show -p MainPID pvestatd
```

### 2. Check the type registered

```bash
perl -e 'use PVE::Storage;
  my $p = PVE::Storage::Plugin->private()->{plugins};
  print join(", ", grep { /hpe|dell/ } sort keys %$p), "\n";'
perl -MPVE::Storage -e 'print PVE::Storage::APIVER, " ", PVE::Storage::APIAGE, "\n"'
```

**Expected:** `hpemsa` and `hpenimble` among them, and no `implementing an
older storage API` warning. Report both lines if there is one.

---

## Adding the storage

### 3. Add it, and watch the array

Keep the SMU open on the hosts page. Use a storage id of **at most 6
characters**: every name this plugin creates fits in 24 bytes, so only the
first 6 characters of the id reach the array.

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol fc \
    --msa-pool A \
    --content images
```

List both controllers in `hpe-portal`: the MSA has no floating management
address. `msa-pool` cannot be changed later.

**Expected:** the command returns, and a host named `pve-<cluster>-<node>`
(`pve-pve-<node>` unless `hpe-cluster-name` is set) appears on the array,
holding this node's WWPNs or IQN.

| What you see | What it means |
|---|---|
| `Cannot reach the array at ...` | address, credentials or TLS; the array's words follow in the message |
| `pool 'A' does not exist on this array. Available pools: ...` | the pool name as the array spells it is in the message |
| `This node's initiator(s) are already in host '...'` | an existing host object holds this node's initiators together with others; do not delete it; see [TROUBLESHOOTING.md](TROUBLESHOOTING.md) |
| the host appears without this node's initiators | the initiator id format the array accepts differs from the guide's; send `show initiators` and `show host-groups` |

### 4. `pvesm status`, and the things everything else depends on

```bash
time pvesm status
```

**Expected:** `active`, the capacity within about 1% of what the SMU shows for
the pool, and a couple of seconds for the whole command. Tens of seconds is a
problem to report: a slow storage holds up every other storage's poll.

A wrong capacity, or `could not read usable capacity figures`, means the
`pools` field names (`total-size`, `total-avail`, and their `-numeric` forms
in 512-byte blocks) are not what a real MSA sends.

---

## The first disk

### 5. A disk

```bash
pvesm alloc msa1 999 '' 8G
pvesm list msa1
```

**Expected:** a volume named `pve-msa1-999-d0` in pool A, mapped to this
node's host with a LUN id from 1 upwards, and a device under `/dev/mapper`.

Then check the four unverified things the host side depends on:

```bash
# 1. The vendor and product strings every device action is gated on
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model   # expect HP or HPE / MSA 2070 ...

# 2. The WWID the host sees, against 3 + the volume's wwn from 'show volumes'
/lib/udev/scsi_id -g -u /dev/sdX

# 3. The paths, and that this plugin's settings apply to the map
multipath -ll
cat /etc/multipath/conf.d/hpemsa.conf

# 4. On iSCSI: the portals the array published, and what this node reached
iscsiadm -m session
```

If 1 does not match `HP`/`HPE` and a product starting `MSA 1060`, `2060`,
`2062`, `2070` or `2072`, **no device will ever be recognised**: this is the
single most likely first-run failure. If 2 is not `3` followed by the `wwn`,
the plugin waits for a device that never appears.

| What you see | What it means |
|---|---|
| `The device for volume ... did not appear within 60s` | mapped, but no device arrived; the message carries the host-side state |
| the volume is created and deleted again | mapping failed and the plugin rolled back; the array's refusal is in the message |
| the device appears, but `multipath -ll` shows one path | the drop-in did not match; check 1 and `multipathd show config` |

On the array, check what the plugin asked for:

```
show volumes details pve-msa1-999-d0     # snapshot-retention-priority never-delete, wwn
show maps pve-msa1-999-d0                # one mapping, to pve-<cluster>-<node>.*, LUN >= 1
```

### 6. Write to it, and read it back

```bash
dd if=/dev/urandom of=/tmp/fr.bin bs=1M count=100
dd if=/tmp/fr.bin of=/dev/mapper/<wwid> bs=1M oflag=direct
dd if=/dev/mapper/<wwid> bs=1M count=100 iflag=direct | md5sum; md5sum /tmp/fr.bin
```

The two sums must match. This is the first proof that the device found is the
volume created; if it is not, the plugin would be writing to whatever else
answered.

### 7. The MSA-DP+ minimum (only if the pool is MSA-DP+)

```bash
pvesm alloc msa1 999 '' 4M
```

**Expected** on an MSA-DP+ pool: the task log says `raising 4 MiB to 8 GiB, the
smallest volume an MSA-DP+ pool allows`, and the array shows an 8 GiB volume.
On any other pool: a 4 MiB volume and no such line. A raise on a pool that is
not MSA-DP+, or the warning `cannot tell whether pool ... is MSA-DP+`, means
`raidtype` in `show disk-groups` is not what the guide says; send it.

HPE does not say whether the array itself refuses a smaller volume on MSA-DP+
or enlarges it. If you can, ask it directly in the CLI, on the test array only:
`create volume pool <dp-pool> size 4MB fr-small`, then `show volumes fr-small`,
then `delete volumes fr-small`. Report which it did.

### 8. Resize

```bash
pvesm free msa1:vm-999-disk-1     # the 4M one from step 7, if you made it
qm create 999 --name firstrun --scsi0 msa1:vm-999-disk-0 --scsihw virtio-scsi-single
qm resize 999 scsi0 +1G
```

**Expected:** the array reports **9 GiB**, not 10. `expand volume size` takes
the amount to add, so a command sent twice grows the volume twice; the plugin
sends it once. Then `blockdev --getsize64 /dev/mapper/<wwid>` on this node
shows the new size.

---

## Snapshots and clones

### 9. A snapshot, and a rollback

Note `in-use-snapshots` in `show license` first, then:

```bash
qm snapshot 999 before
qm listsnapshot 999
qm rollback 999 before
```

**Expected:** a snapshot appears in `show snapshots` named with 8
characters, then `-before` (for example `7up7fdo6-before`); a PVE snapshot's array
name does not carry its volume's name, because the MSA 2070 allows 24 bytes for
it. The row's **`volume-parent` must be the volume's name**, `pve-msa1-999-d0`.
That is how the plugin proves a snapshot is its own before deleting it, and
HPE documents the same field as a serial number in `show volumes`. If it is a
serial number here too, every snapshot delete is refused (safely); report it
at once.

`show license` afterwards should show `in-use-snapshots` one higher; if it does
not change, or the field is missing, the licence message cannot work.

Rolling back to anything other than the most recent snapshot is refused on
purpose: HPE does not document what a rollback does to the snapshots taken
after it. If you establish it, `hpe-rollback-any-snapshot 1` lifts the
refusal; please report what you found.

Then take two snapshots with RAM whose names start alike, on a running VM:
`qm snapshot <vmid> before-upgrade --vmstate 1` and
`qm snapshot <vmid> before-update --vmstate 1`. **Expected:** two different
`-st-` volumes on the array, and a rollback to `before-upgrade` resumes the
guest where that snapshot left it. Before 0.6.0 the second one deleted the
first one's RAM state; see [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md).

### 10. A container backup in snapshot mode (needs `rootdir`)

A container's snapshot-mode backup is the path that reads a storage snapshot
through a temporary clone. Allow containers on the storage, then:

```bash
pvesm set msa1 --content images,rootdir
pct create 998 local:vztmpl/<template> --rootfs msa1:8 --hostname firstrun-ct
vzdump 998 --mode snapshot --storage local
pct destroy 998
```

**Expected:** the backup completes. While it runs, a snapshot of the
container's volume and a volume named `pve-msa1-998-d0-t<token>`, mapped to
this node, exist on the array; afterwards both are gone. If the clone stays
behind, the journal says why, and the plugin removes it on a later pass once
the process that made it is gone.

### 11. A template and a linked clone

```bash
qm template 999
qm clone 999 1000 --name clone-of-firstrun
qm start 1000
```

**Expected:** the clone takes seconds. On the array it is a snapshot with a
volume-shaped name, `pve-msa1-1000-d0`, mapped like any volume. If it takes
minutes, it was a full copy.

Then the deletion order:

```bash
qm stop 1000
qm destroy 999      # expected to FAIL while the clone exists
qm destroy 1000     # the clone first
qm destroy 999      # now the template
```

The first must fail with a message naming the dependent clone. If it succeeds,
the array allowed a volume with dependents to be deleted; report that.

### 12. Count the volumes

Compare `volumes` in `show pools` (summed over all pools) with the number of
volumes **and** snapshots the SMU lists. It answers an open question: whether
snapshots count towards the MSA's 1024 volumes per system. The plugin warns at
90% of 1024 based on that sum.

### 13. Delete everything, and look for what was left

```bash
qm destroy 1000; qm destroy 999
pvesm list msa1
multipath -ll
ls -l /dev/disk/by-id/ | grep -i <wwid>
```

**Expected:** nothing of this storage left on the array (`show volumes
pattern pve-msa1-` and `show snapshots`), no multipath map, and no residual
`sd` paths. Leftover `sd` devices are silent until multipathd re-reads its
configuration; see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### 14. A second node (when one is available)

Add the package on a second node, `qm create` a VM there on `msa1`, and
`qm migrate <vmid> <node> --online`. **Expected:** the migration completes,
and `show maps` lists the volume mapped to both nodes' hosts. In the default
`per-node` host mode the plugin maps every volume to every node registered on
the array, so a guest can move without waiting for a mapping.

---

## While it runs

Leave the storage configured for a day and watch:

```bash
journalctl -t pvestatd -f | grep -i hpe
```

**Expected:** silence. The lines worth knowing:

- `hpe: [ERROR] storage 'msa1' OUTAGE - the array API has been unreachable for
  Ns` and the matching `RECOVERED`. Unplug one controller's management cable
  to see failover between the two `hpe-portal` addresses; the storage should
  stay `active`.
- `orphan cleanup: ... is not tracked by any HPE MSA storage on this node` — a
  device this plugin does not recognise. It is reported, never removed.

And on the array, `show sessions` an hour apart: the count of the plugin
account's sessions must stay flat. The plugin returns every session it opens;
a growing count is a defect to report, with the output of
`ps -eo pid,ppid,etimes,cmd | grep [p]vestatd` taken while it grows.

---

## What to send back

- the probe's archive, or the step 0 capture with secrets removed;
- for each step above, whether it matched **Expected**, and the output where
  it did not;
- the firmware version (`show versions`) and the model;
- `pveversion -v | head -5` and `dpkg -l jt-pve-storage-hpe`;
- `journalctl -t pvestatd -t pvedaemon --since <start of the run> | grep -i hpe`;
- the array's event log for the same period (`show events`): the plugin
  reports what the array told it, and the array usually said more.

A failure on a line of [TESTING.md](TESTING.md) is not a surprise; it is what
that line was waiting for.

---

## HPE Nimble / Alletra 5000/6000

The `hpenimble` storage type, since 0.8.0. **It has never run on a NimbleOS
group.** Everything that talks to the array was written from HPE's NimbleOS
REST API Reference, HPE's own SDKs and the OpenStack Cinder driver, and
exercised against `t/fake/nimble.py`, a fake group written from the same
sources. Unlike the MSA part, no related project's hardware run stands behind
any of it: the dellemc PowerStore code it is shaped after talks to a
different array. **Every step below is NOT VERIFIED.**

The data paths are iSCSI, through the group's Group Scoped Target only, and
Fibre Channel. **SAS is not implemented.**

Have ready:

- a test group (Nimble Storage, or Alletra 5000 or 6000) with a pool that may
  hold test volumes and nothing on it you need; note the model and the
  NimbleOS version;
- the group's management address: one floating address, REST on TCP port
  5392;
- two accounts: one with the least privilege that can read, for step N0, and
  one for the plugin. NimbleOS is understood to have administrator,
  poweruser, operator and guest roles, but those names are not confirmed
  from HPE's documentation, and neither is the least role the plugin needs.
  Say which roles you used;
- for iSCSI, the Group Scoped Target enabled on the group
  (`group_target_enabled`). The plugin supports nothing else on iSCSI and
  never enables it itself: it is a group-wide setting that also changes how
  every other host's new volumes are exported;
- a node you can afford to reboot, **without the Nimble Linux Toolkit
  (NLT)**: HPE's CSI driver documents NLT as incompatible, and it manages
  iSCSI sessions and multipath settings itself, which is this plugin's job
  on a PVE node;
- the NimbleOS GUI open beside you, and an hour.

Steps 1 and 2 of the MSA part apply as they are. The steps below follow the
open questions of the development specification (13.9) in order of risk:

| Question (13.9) | Step |
|---|---|
| 1. The iSCSI LUN number of an ordinary volume under GST | N3 |
| 2. When the connection count reads 0 after an unmap | N4, N9 |
| 3. Is the host's WWID `2` + `serial_number` | N0, N3, N12 |
| 4. What a restore does to newer snapshots, and whether it makes one | N9 |
| 5. Whether a volume's remaining snapshots are deleted with it | N10 |
| 6. Whether a clone inherits access control records, and `inherit_acl` | N11, N12 |
| 7. Snapshot autoclean, and `expiry_after` | N0, N8 |
| 8. Token lifetime, session limit, the least role | N0, N1, "While it runs" |
| 9. One initiator in two initiator groups | N1 |
| 11. SCSI vendor and product strings, block sizes | N0, N3 |
| 12. `size` in MiB or MB, the smallest volume | N6 |
| 13. Which operations answer 202 (a job) | N8, N14 |
| 14. The error body | N0, N12, N14 |
| 15. `unique_name_enabled` | N0, N1 |
| 16. iSCSI redirection and rebalancing | N0, "While it runs" |
| 17. Controller failover time | N16 |
| 18. Is `?name=` exact, and does case matter | N0 |

Questions 10, 19 and 20 (the initiator `label`'s rules, the scope of a
snapshot name, a group that enforces encryption) are not exercised here;
anything you can tell about them is welcome.

### N0. Capture the group's own answers (read-only)

This changes nothing on the group. As on the MSA, it is the most valuable
thing a first tester can send.

**With the probe** (step 0 describes it; everything said there applies):

```bash
pve-hpe-api-probe --family nimble --portal 192.0.2.20 --username <user> \
    --volume <a volume that has snapshots>
```

It makes every capture below, `versions` included, and on a node that is
connected to the group, `host-view.json` answers questions 3 and 11 and the
target-name question ([TESTING.md](TESTING.md), N29) in the same run.

**By hand**, on any Linux machine that reaches the management address
(`curl` and `python3`):

```bash
NIM=192.0.2.20                      # the group's management address

# Log in: POST /v1/tokens. python3 builds the body from the environment and
# curl reads it on stdin, so the password is never on a command line.
nimlogin() {
    read -rp 'NimbleOS user: ' U; read -rsp 'Password: ' P; echo
    LOGIN=$(U=$U P=$P python3 -c '
import json, os
print(json.dumps({"data": {"username": os.environ["U"],
                           "password": os.environ["P"],
                           "app_name": "first-run-capture"}}))' |
        curl -sk -X POST -H 'Content-Type: application/json' --data-binary @- \
             "https://$NIM:5392/v1/tokens")
    unset P
    TOKEN=$(printf '%s' "$LOGIN" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["session_token"])')
    TID=$(printf '%s' "$LOGIN" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["id"])')
    unset LOGIN
}

# Give the session back: DELETE /v1/tokens/<id>, where <id> is the login's
# data.id, not the token, and the request carries the token it ends.
nimlogout() {
    curl -sk -X DELETE -H "X-Auth-Token: $TOKEN" -o /dev/null \
         -w 'logout: HTTP %{http_code}\n' "https://$NIM:5392/v1/tokens/$TID"
    unset TOKEN TID
}

# One GET, pretty-printed. Used again in the later steps.
nimget() {
    curl -sk -H "X-Auth-Token: $TOKEN" "https://$NIM:5392$1" | python3 -m json.tool
}

# One GET into a file, with its HTTP status recorded.
capture() {
    curl -sk -H "X-Auth-Token: $TOKEN" -o "$1.json" \
         -w "%{http_code} $2\n" "https://$NIM:5392$2" >> http-status.txt
}

mkdir -p nimble-capture && cd nimble-capture
nimlogin

SNAPVOL=<a volume that has snapshots>      # any existing one
capture versions                 /versions
capture groups                   /v1/groups/detail
capture arrays                   /v1/arrays/detail
capture pools                    /v1/pools/detail
capture folders                  /v1/folders/detail
capture volumes                  '/v1/volumes/detail?pageSize=20'
capture snapshots                "/v1/snapshots/detail?vol_name=$SNAPVOL"
capture access_control_records   /v1/access_control_records/detail
capture initiator_groups         /v1/initiator_groups/detail
capture initiators               /v1/initiators/detail
capture network_configs          '/v1/network_configs/detail?role=active'
capture subnets                  /v1/subnets/detail
capture fibre_channel_interfaces /v1/fibre_channel_interfaces/detail
capture performance_policies     /v1/performance_policies/detail
capture jobs                     '/v1/jobs/detail?pageSize=20'
capture tokens                   /v1/tokens
capture name-filter              "/v1/volumes/detail?name=$SNAPVOL"
capture name-filter-case         "/v1/volumes/detail?name=$(printf %s "$SNAPVOL" | tr a-z A-Z)"
capture not-found                "/v1/volumes/$(printf '%042d' 0)"   # 42 digits, no such volume

nimlogout
cat http-status.txt; ls -l
```

**Expected:** `http-status.txt` shows `200` for every line except
`not-found`, which should be `404`, and the logout prints `HTTP 200`. Every
`200` file holds `{"data": ...}`; the listings also carry `startRow`,
`endRow` and `totalRows`. `not-found.json` holds the array's error body,
`{"messages": [{"code", "severity", "text", "arguments"}, ...]}`: its shape
is question 14, and the plugin takes a 404 as "absent" only when such a body
comes with it.

What the files answer at once:

- `groups.json`: `group_target_enabled` and `group_target_name` (iSCSI needs
  both), `unique_name_enabled` (the plugin refuses a group where it is true),
  `autoclean_unmanaged_snapshots_enabled` and `group_snapshot_ttl`,
  `iscsi_enabled`, `fc_enabled`, `version_current`;
- `access_control_records.json`: the `lun` of existing records. Several
  iSCSI records under GST, all with `lun` 0, is question 1 answered the bad
  way, before anything is installed;
- `name-filter*.json`: whether `?name=` matches exactly, and whether it
  ignores case (question 18);
- `tokens.json`: what a session looks like, and how many there are.

If the login prints a Python traceback, the answer was not a token. Run the
`curl` by hand and keep what came back: an error body is wanted too. A `401`
on a GET after a good login means the account's role may not read that
collection; say which.

**Before sending**, remove the session tokens: `tokens.json` may list every
live session's `session_token`, and each is a credential for as long as it
lives. This replaces every one of them, in every file:

```bash
python3 - *.json <<'PY'
import json, sys
def scrub(o):
    if isinstance(o, dict):
        return {k: ('REDACTED' if k == 'session_token' else scrub(v)) for k, v in o.items()}
    if isinstance(o, list):
        return [scrub(v) for v in o]
    return o
for f in sys.argv[1:]:
    try:
        d = json.load(open(f))
    except ValueError:
        continue                   # not JSON: keep it as it is
    json.dump(scrub(d), open(f, 'w'), indent=1)
PY
```

Remove anything else your site considers confidential, replacing a value
consistently so that it still matches across files. **Keep the serial
numbers, `vpd_ieee0`/`vpd_ieee1`, WWPNs, IQNs, `target_name` and
`group_target_name`**: comparing them with what the host sees is what the
capture is for.

From a Linux host that already sees a volume of this group, if there is one:

```bash
multipath -ll
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
sg_inq -p 0x83 /dev/sdX                       # package sg3-utils
cat /sys/block/sdX/queue/logical_block_size /sys/block/sdX/queue/physical_block_size
iscsiadm -m session -P 1                      # on iSCSI
```

These answer the strings every device action is gated on (question 11), how
the WWID is formed (question 3: compare with the volume's `serial_number`),
the block sizes, and which portals and target the sessions use (part of
question 16).

### N1. Add the storage, and watch the group

```bash
pvesm add hpenimble nim1 \
    --hpe-portal 192.0.2.20 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images
```

`hpe-portal` is the group's one floating management address. `nimble-pool`
is required even on a group whose only pool is `default`, and cannot be
changed later; nor can `nimble-folder`. The storage id has no 6-character
limit here: names on this array hold 215 characters.

**Expected:** the command returns, and:

- the journal says once `Storage 'nim1': NimbleOS <version> on group
  '<name>'. This plugin has not been verified against any NimbleOS release.`
  (`journalctl -t pvedaemon -t pvestatd | grep NimbleOS`);
- an initiator group `pve-<cluster>-<node>` (`pve-pve-<node>` unless
  `hpe-cluster-name` is set) appears, with access protocol `iscsi`, holding
  this node's IQN, labelled with the IQN itself (question 10);
- on iSCSI, `iscsiadm -m session` shows sessions to the group's
  `group_target_name` on each data address of the active network
  configuration;
- `/etc/multipath/conf.d/hpenimble.conf` exists.

| What you see | What it means |
|---|---|
| `the group does not have the group-scoped iSCSI target enabled (group_target_enabled is false)` | GST is off. Enabling it is the array operator's decision; on a test group, enable it and retry, or use `hpe-protocol fc` |
| the same, ending `is not reported)` | the group row has no such field: compare with `groups.json` and send it |
| `the group has unique_name_enabled set` | question 15. Report the value; leave the group as it is |
| `could not read the group's settings` | the array's answer is in the message |
| `authentication failed: the array refused the login` | credentials, or a locked account |
| `The array refused the request with 401 after a fresh login` | the plugin account's role may not do what was asked: say which role it has (question 8) |
| `This node's initiator(s) are in initiator group '...'` | an initiator group made by hand already holds this node's IQN or WWPNs (question 9); see [TROUBLESHOOTING.md](TROUBLESHOOTING.md) |
| `not using N data address(es) whose subnet the array does not report as carrying iSCSI` | compare with `subnets.json` and `network_configs.json` |

### N2. `pvesm status`

```bash
time pvesm status
```

**Expected:** `active`, the capacity of `nimble-pool` within about 1% of what
the GUI shows, and a couple of seconds for the whole command. `could not
read capacity figures for pool ... (capacity, usage)` means the `pools`
field names are not what a real group sends; `the array reports the usage
figures of pool ... as not valid right now` means `usage_valid` was false.

### N3. Two disks: LUN numbers, the WWID, the device strings (questions 1, 3, 11)

```bash
pvesm alloc nim1 999 '' 8G
pvesm alloc nim1 999 '' 8G
pvesm list nim1
```

**Expected:** volumes `pve-nim1-999-disk0` and `pve-nim1-999-disk1` in the
pool, each described as `Proxmox VE storage nim1`, each with one access
control record to `pve-<cluster>-<node>` with `apply_to` `volume`, and **two
different LUN numbers**. Two devices under `/dev/mapper`.

On the group, with the step N0 functions (`nimlogin` first, `nimlogout`
after):

```bash
nimget '/v1/volumes/detail?name=pve-nim1-999-disk0'
# serial_number, online, num_connections, iscsi_target_scope ('group' on iSCSI),
# access_control_records, and the id for the next line
nimget '/v1/access_control_records/detail?vol_id=<id>'      # lun, apply_to
```

On the node:

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model   # expect Nimble / Server
/lib/udev/scsi_id -g -u /dev/sdX            # expect 2 followed by serial_number, lower case
sg_inq -p 0x83 /dev/sdX                     # expect an EUI-64 designator and no NAA one
cat /sys/block/sdX/queue/logical_block_size /sys/block/sdX/queue/physical_block_size
multipath -ll
```

| What you see | What it means |
|---|---|
| both records on iSCSI with `lun` 0 | question 1 answered the bad way: under GST an ordinary volume would always be LUN 0, and the plugin cannot work over iSCSI on this group. Report it at once, with both records |
| vendor or model not exactly `Nimble` / `Server` | **no device will ever be recognised**: the device gate needs both. The single most likely first-run failure |
| the WWID starts with `3`, or is not `2` + the serial | page 0x83 carries an NAA designator, or the rule is different; the plugin waits for a device that never appears (`The device for volume ... did not appear within 60s`) |
| logical block size 4096 | the host sees 4Kn, which the PVE EFI disk and some guests do not handle; report it |
| `volume '...' is exported under a volume-scoped iSCSI target` | `iscsi_target_scope` on the new volume is not `group`, although the plugin asked for it |
| the device appears, but `multipath -ll` shows one path | the drop-in did not match; check the strings and `multipathd show config` |

### N4. Delete a disk: the connection count after an unmap (question 2)

```bash
time pvesm free nim1:vm-999-disk-1
```

The plugin removes this node's device, removes every access control record
of the volume, waits up to **30 seconds** for the group's own
`num_connections` to read 0, takes the volume offline (never with `force`)
and deletes it.

**Expected:** the volume is gone within a few seconds. Report how long it
took. Under the Group Scoped Target, this node's iSCSI sessions stay logged
in to the group's target after the record is gone, and whether NimbleOS
still counts them as connections to the volume is not documented:

| What you see | What it means |
|---|---|
| `the array still counts N connection(s) to volume '...' 30s after every mapping this plugin knows of was removed` | a session to the group target counts as a connection even without a record. The delete and rollback design depends on this answer: report it, with `nimget '/v1/volumes/detail?name=...'` taken during the wait and `iscsiadm -m session -P 3` |
| `the array does not report how many initiators are connected` | `num_connections` is missing from the volume row; nothing can be deleted until that is understood |
| `The array refused to delete volume '...'. It has been set back online` | the delete itself was refused; the array's code is in the message |

### N5. Write to it, and read it back

As step 6 of the MSA part, on `pve-nim1-999-disk0`'s device. The two sums
must match.

### N6. Size units and the smallest volume (question 12)

```bash
pvesm alloc nim1 999 '' 4M
blockdev --getsize64 /dev/mapper/<wwid of the new volume>
qm create 999 --name firstrun --scsi0 nim1:vm-999-disk-0 --scsihw virtio-scsi-single
qm set 999 --bios ovmf --efidisk0 nim1:1,efitype=4m
```

**Expected:** the 4M volume shows `size` 4 on the group and 4194304 bytes on
the node. The plugin sends sizes in whole MiB, rounded up; HPE's SDK
documents `size` in mebibytes, and the REST reference says megabytes. If the
node shows 4000000 bytes, every size the plugin asks for is wrong; report it
at once.

The EFI disk is 540672 bytes in PVE, which the plugin rounds up to 1 MiB:
**expected** a 1 MiB volume `pve-nim1-999-efidisk0`. NimbleOS documents no
smallest size, and the plugin applies none on this family; a refusal here
(for example `SM_too_small`) is a minimum to report, with the message.

### N7. Resize

```bash
qm resize 999 scsi0 +1G
```

**Expected:** the group reports `size` 9216 (9 GiB), and `blockdev
--getsize64 /dev/mapper/<wwid>` on this node shows the new size. On NimbleOS
the request carries the new total, not an amount to add, so a request sent
twice could not grow the volume twice; the plugin still sends it once.

### N8. A snapshot, and the group's autoclean (questions 7, 13)

```bash
time qm snapshot 999 before_up
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

**Expected:** a snapshot `pve-nim1-999-disk0.pve-snap-before.up` (PVE's `_`
becomes `.`; see [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md)), offline,
with `expiry_after` 0, and no journal line `the array refused 'expiry_after'`.
The command takes about as long as on any storage; on a running guest it
runs inside PVE's filesystem freeze, so a snapshot that became an
asynchronous job would show here as seconds of frozen guest.

If the journal does say `the array refused 'expiry_after'`, this NimbleOS
does not take the field at creation. On a group where
`autoclean_unmanaged_snapshots_enabled` is true, the group will then delete
PVE's snapshots after `group_snapshot_ttl`, while PVE still lists them:
report it, and turn autoclean off on the test group before going on.

### N9. Rollback: offline, restore, newer snapshots (questions 2, 4)

```bash
qm snapshot 999 second
qm rollback 999 before_up      # expected to be REFUSED
time qm rollback 999 second
```

**Expected:** the first rollback is refused with `it is not the most recent
snapshot, and these would be at risk: ...`, on purpose. The second completes.
On the group the volume went offline and came back online (the GUI's event
or audit log shows it), and afterwards it has no access control record until
the VM starts again: the plugin removed every mapping so that the connection
count could reach 0, and leaves the remapping to the next start.

Then:

```bash
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

Is there a snapshot whose name this plugin did not give (one not ending in
`.pve-snap-...` or `.pve-base`)? NimbleOS documents snapshots "created by
system at the time of volume restore or resize"; report whether the restore
made one.

To answer question 4, on the test storage only:

```bash
pvesm set nim1 --hpe-rollback-any-snapshot 1
qm rollback 999 before_up
pvesm set nim1 --hpe-rollback-any-snapshot 0
qm listsnapshot 999
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

Is `second` still on the group after the rollback to the older snapshot?
Report either way: if the group discarded it, `hpe-rollback-any-snapshot`
must stay 0 on that NimbleOS.

| What you see | What it means |
|---|---|
| `the array still counts N connection(s)` | as in step N4 |
| `The array refused to restore volume '...' to snapshot '...'; its contents are unchanged. It has been set back online.` | the restore itself was refused; the code is in the message. Send it: the code for an online volume is spelled two ways in HPE's own sources |
| `... is OFFLINE on the array: set it online there` | the plugin could not bring it back; set it online in the GUI before starting the VM, and report the message |

### N10. Delete with snapshots the plugin did not make (question 5)

```bash
qm delsnapshot 999 second; qm delsnapshot 999 before_up
pvesm free nim1:<the 4M volume of step N6>     # pvesm list nim1 shows its name
```

**Expected:** both snapshots gone from the group. If step N9 left a snapshot
the group made itself on `pve-nim1-999-disk0`, the delete of that volume (the
last `qm destroy 999` of step N12) is **expected to be refused** with
`it has snapshot(s) this plugin did not make: <name>`: NimbleOS documents
only that a volume's snapshots must be offline for it to be deleted, which
reads as "deleted with it", and a snapshot this plugin did not make is not
its to delete. Delete that snapshot in the GUI (it was the group's own) and
retry.

To answer question 5 directly, by hand on the test group only: create a
volume `fr-q5` in the GUI, snapshot it, set the volume and the snapshot
offline, and delete the volume. Was it refused, or did the snapshot go with
it? Report which.

### N11. A container backup in snapshot mode (needs `rootdir`)

As step 10 of the MSA part, on `nim1`. **Expected:** while it runs, a
snapshot of the container's volume and a clone of it,
`pve-nim1-998-disk0-tmpsnap-<token>`, exist on the group, the clone mapped to
this node. Afterwards both are gone.

### N12. A template and a linked clone (questions 3, 6, 14)

A NimbleOS clone inherits its parent's access control records unless told
not to, and the plugin maps every new clone to this cluster's initiator
groups itself, so an inherited record to the same groups would look like the
plugin's own. To tell them apart, give the template's volume a record the
plugin would never make: after `qm template 999`, in the GUI, create an
empty initiator group `fr-q6` and give `pve-nim1-999-disk0` an access control
record to it. Then:

```bash
qm clone 999 1000 --name clone-of-firstrun
qm start 1000
nimget '/v1/volumes/detail?name=pve-nim1-1000-disk0'
```

**Expected:** the clone takes seconds. On the group it is a volume
`pve-nim1-1000-disk0` with `clone` true and `base_snap_name`
`pve-nim1-999-disk0.pve-base`, with access control records to this cluster's
initiator groups and **none to `fr-q6`**. The journal has no line
`the array refused 'inherit_acl'`. On the node the clone's WWID is `2` + its
own `serial_number`. Afterwards remove the record from
`pve-nim1-999-disk0`, then `fr-q6`.

| What you see | What it means |
|---|---|
| `the array refused 'inherit_acl' on a clone` | this NimbleOS does not know the argument; each new clone carries its template's mappings until the plugin removes them. Report the version |
| `Clone '...' was created with its parent's mappings, and ...` | the plugin could not remove them and deleted the clone again; send the whole message |

Then the deletion order:

```bash
qm stop 1000
qm destroy 999      # expected to FAIL while the clone exists
qm destroy 1000     # the clone first
qm destroy 999      # now the template
```

The first must fail, and its message carries the array's code
(`SM_snap_has_clone` or `SM_vol_has_clone`) with the text the array sent:
send it verbatim, it is the error body as the plugin saw it (question 14). If
it succeeds, the group deleted a volume a clone depends on; report that.

### N13. Delete everything, and look for what was left

```bash
pvesm list nim1
multipath -ll
ls -l /dev/disk/by-id/ | grep -i <wwid>
nimget '/v1/volumes/detail'  | grep '"name": "pve-nim1-'
```

**Expected:** nothing of this storage left on the group, no multipath map,
no residual `sd` paths. The initiator group `pve-<cluster>-<node>` stays: the
plugin never deletes one.

### N14. Jobs and error bodies (questions 13, 14)

```bash
journalctl -t pvedaemon -t pvestatd --since <start of the run> | grep -i 'array job'
nimget '/v1/jobs/detail?pageSize=50'
```

**Expected:** no `array job` line. The plugin follows an answer of `202` to
its job and counts it as done only when the job's result is `succeeded`; a
line here names the operation that became a job. `jobs/detail` shows what
the group itself recorded; send it.

### N15. A second node (when one is available)

As step 14 of the MSA part. **Expected:** the migration completes, and the
volume has access control records to both nodes' initiator groups.

### N16. Controller failover (question 17), test group only

Write to a test volume (`dd if=/dev/zero of=/dev/mapper/<wwid> bs=1M
oflag=direct` on a disk that holds nothing), and fail the group over to its
standby controller from the GUI. Watch `journalctl -u multipathd -f`, and
time how long every path is down.

**Expected:** I/O pauses and resumes. The drop-in queues for
`no_path_retry 30` checks, about 150 seconds at multipath-tools' default
5-second polling interval, and then fails the I/O; it never queues forever.
Report the time every path was down: it decides that number. On iSCSI, also
compare `iscsiadm -m session -P 1` before and after.

### While it runs

Leave the storage configured for a day and watch `journalctl -t pvestatd -f
| grep -i hpe`. **Expected:** silence. Worth reporting:

- `OUTAGE` and `RECOVERED`, as on the MSA. The group has one floating
  management address, so a controller failover should not cause either;
- any line that ends `Please report it.`: the group read one of the
  documented filters (`?name=`, `pool_id`, `vol_id`, the access control
  record listing) differently, and the plugin fell back to reading the whole
  listing. It works, slower; the line is the answer to a question;
- `SM_err_max_sessions_reached`, or a 401 on a storage that worked before.

And sessions: with the step N0 functions, an hour apart, count the plugin's
sessions (question 8):

```bash
nimget /v1/tokens | grep -c '"app_name": "jt-pve-storage-hpe"'
```

The count must stay flat; the plugin gives back every session it opens. A
growing count is a defect to report, with
`ps -eo pid,ppid,etimes,cmd | grep [p]vestatd` taken while it grows.

On iSCSI, `iscsiadm -m session -P 1` an hour apart, and
`journalctl -k | grep -i iscsi`: if the group's connection rebalancing is on,
whether it drops the sessions this plugin made to each data address is
question 16.

### What to send back

- the probe's archive, or the step N0 capture with session tokens removed;
- for each step above, whether it matched **Expected**, and the output where
  it did not;
- the model and `version_current` from `groups.json`;
- `pveversion -v | head -5` and `dpkg -l jt-pve-storage-hpe`;
- `journalctl -t pvestatd -t pvedaemon --since <start of the run> | grep -i hpe`;
- the group's audit and event logs for the same period.
