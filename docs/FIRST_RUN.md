# The first run on a real MSA

繁體中文：[FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)

No part of this plugin has run against an HPE MSA. There is no simulator: every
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

On any Linux machine that reaches the management address (`curl` and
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
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_<version>_all.deb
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

**Expected:** `hpemsa` among them, and no `implementing an older storage API`
warning. Report both lines if there is one.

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
| `Failed to create host ... already attached to a different host object` | an earlier registration owns this node's initiator; see [TROUBLESHOOTING.md](TROUBLESHOOTING.md) |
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

- the step 0 capture, secrets removed;
- for each step above, whether it matched **Expected**, and the output where
  it did not;
- the firmware version (`show versions`) and the model;
- `pveversion -v | head -5` and `dpkg -l jt-pve-storage-hpe`;
- `journalctl -t pvestatd -t pvedaemon --since <start of the run> | grep -i hpe`;
- the array's event log for the same period (`show events`): the plugin
  reports what the array told it, and the array usually said more.

A failure on a line of [TESTING.md](TESTING.md) is not a surprise; it is what
that line was waiting for.
