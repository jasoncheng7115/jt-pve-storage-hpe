# Troubleshooting

繁體中文：[TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)

This plugin has never run against an HPE MSA or an HPE Nimble / Alletra
5000/6000. Every array-facing message below was written from HPE's
documentation and tested against a fake array, so a message that does not fit
what you see may itself be the defect. When a
failure lands on a field or behaviour listed in [TESTING.md](TESTING.md), that
is the first place to look, and the array's own JSON output is what settles it
([FIRST_RUN.md](FIRST_RUN.md) says how to capture it).

The array-facing sections are about the MSA (`hpemsa`) unless they say
otherwise; the `hpenimble` storage type has its own section,
[HPE Nimble / Alletra 5000/6000](#hpe-nimble--alletra-50006000). The host-side
sections (devices in use, stale maps, D state, the PVE 9.3 SAN views) apply to
both.

## Where the messages are

The plugin writes in three forms:

| Form | Source | Example |
|---|---|---|
| `[hpemsa:<storeid>] ...` | the MSA client: login, commands, the array's answers | `[hpemsa:msa1] command 'create volume ...' failed: ...` |
| `[hpenimble:<storeid>] ...` | the Nimble client: login, requests, jobs, the array's answers | `[hpenimble:nimble1] DELETE /volumes/<id> failed: HTTP 409: ... (SM_vol_has_clone)` |
| `hpe: [ERROR\|WARNING\|INFO] storage '<storeid>' ...` | the health record of the status poll | `hpe: [ERROR] storage 'msa1' OUTAGE - ...` |
| `Storage '<storeid>': ...` and plain sentences | the plugin itself | `Storage 'msa1': the array reports 930 volumes ...` |

Poll-path messages go to the journal of `pvestatd`; messages about one
operation (creating a disk, a snapshot, a rollback) go to that operation's task
log in the GUI, and to `pvedaemon`'s journal.

```bash
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -iE 'hpe|<storeid>'
```

A warning that describes a lasting condition is written once an hour per
storage, not on every poll, so its absence a minute later does not mean it
cleared.

---

## `Parameter verification failed (400)` or `No such storage`

The package is not installed on that node. Install it on **every** node of
the cluster: `/etc/pve/storage.cfg` is cluster-wide, the plugin code is not.

```bash
dpkg -l jt-pve-storage-hpe
```

After an install or an upgrade, `systemctl restart pvestatd pvedaemon pveproxy`
on every node. A reload does not reliably replace Perl modules that are already
loaded.

---

## The storage shows `inactive`

`inactive` means the health poll failed. It does **not** stop running VMs:
their devices stay mapped and their I/O does not go through the management
network at all.

```bash
journalctl -t pvestatd -n 100 | grep -i hpe
```

In the order worth checking:

1. **Credentials.** `authentication failed. The hashed login was refused (...)
   and so was HTTP Basic (...)`. The plugin tries HPE's SHA-256 login first and
   HTTP Basic second (the SHA-256 form does not work for LDAP accounts). Check
   `hpe-username`, the password in `/etc/pve/priv/storage/<storeid>.pw`, and
   that the account is not locked out. Which of the account's `interfaces`
   the HTTPS API requires is not stated in HPE's guide (NOT VERIFIED); the
   default, `cli,wbi`, is what to try first.
2. **Management network.** `authentication failed: no management address is
   answering`. Check from **that** node that every address in `hpe-portal`
   answers HTTPS. The MSA has no floating management address, so list both
   controllers; with one listed, a controller failover takes the storage
   `inactive` even though the data path is fine.
3. **A slow array.** The health path allows `hpe-status-timeout` seconds
   (default 5) and one attempt. A storage that flips to `inactive` for one poll
   and recovers on the next is this; raise the timeout if it persists.
4. **No usable data path.** See the iSCSI and FC entries below.

After 30 seconds of failures the journal carries one line with the elapsed
time and the array's last answer, repeated at most every 30 seconds:

```
hpe: [ERROR] storage 'msa1' OUTAGE - the array API has been unreachable for 41s (3 failed attempt(s)). Last error: ...
hpe: [INFO] storage 'msa1' RECOVERED - the array API is reachable again after 95s.
```

It reports time rather than a count of polls because PVE stops polling a
storage it has marked inactive. While an outage is recorded, activation fails
with `Storage '<storeid>' is unreachable at <portal>; see the OUTAGE record in
this log` instead of waiting for the timeout again.

If **other** storages went `inactive` at the same time, suspect that this one
was slow: PVE polls storages one after another, and one slow storage delays
the rest. `hpe-status-timeout` exists to bound that.

---

## `Cannot reach the array at <portal> for storage '<storeid>': ...`

Activation could not talk to the array. The text after the colon is the
client's message, usually one of the two `authentication failed` forms above,
or `command '...' failed:` followed by the array's own words and `(return code
N)`. Return codes are HPE's; the plugin only reads them, so quote them in a
report.

---

## Pool and capacity

**`pool 'X' does not exist on this array. Available pools: A, B`.** `msa-pool`
names a pool as the array spells it (on a virtual-storage MSA, `A` or `B`). It
cannot be changed on an existing storage because it is part of what the
storage is. If no volume has been created yet, remove the storage and add it
again with the right pool.

**`the array reported no pools. Create a pool before using this storage.`** As
it says: the MSA has no virtual pool yet.

**`could not read usable capacity figures from 'show pools'`.** The plugin
reads `total-size` and `total-avail` from the `pools` basetype (and their
`-numeric` forms). This is one of the field reads not yet checked against a
real MSA. Send the output of `show pools` in JSON (see
[FIRST_RUN.md](FIRST_RUN.md)).

**`hpe: [WARNING] storage '<storeid>' capacity high - 91.2% used (>= 90% of the pool).`**
and `capacity CRITICAL` at 95%. Once an hour at most. Free space, or expand
the pool.

---

## Storage ids and names

On an MSA, every name this plugin creates on the array fits in **24 bytes**, the MSA
2070's limit for a snapshot name, because a linked clone is created as a
snapshot. So only the **first 6 characters** of the storage id go into a
volume name, and punctuation in it is folded to `_`:

| Storage id | Volume name prefix |
|---|---|
| `msa1` | `pve-msa1-` |
| `msa1234` | `pve-msa123-` |
| `msa123x` | `pve-msa123-` (the same) |
| `msa-1`, `msa.1` | `pve-msa_1-` (the same) |

### `Storage '<storeid>' would use the same volume-name prefix as the existing storage '<other>'`

Two storages of this type on one node would share every volume name: each
would list the other's disks, and deleting a disk from one would delete it from
the other. The message explains the punctuation folding; on this family the
more common cause is the 6-character truncation shown above, which it does not
mention. Choose a storage id whose first 6 characters, punctuation folded,
differ from every other `hpemsa` storage's.

The check only sees storages in this cluster's `storage.cfg`. Two Proxmox
clusters attached to one MSA with the same storage id are not detected here;
give each cluster its own `hpe-name-prefix` at creation.

### `Storage '<storeid>': the array already has N volume(s) under this storage's prefix`

A warning at `pvesm add`. If this storage existed before, or was added on
another node of this cluster, those are its own volumes. If they belong to a
**different** Proxmox cluster using the same storage id, the two clusters now
share one namespace on the array: remove this storage and add it under another
id.

### `'hpe-name-prefix X' does not fit` or `Generated name '...' is N bytes`

The longest name the storage could need (VMID 999999999, disk 99) does not fit
in 24 bytes. With a 6-character storage id the default prefix `pve` is the
longest that fits. Use a shorter prefix or a shorter storage id.

### Snapshot names are shortened to 15 characters

A PVE snapshot is named `{tag}{key}-{snapname}` on the array: 8 characters
that identify the storage and the volume, a hyphen, then the snapshot's own
name, shortened to the 15 characters left. `before-upgrade-2026` is stored as
`before-upgrade`. Lookups, rollbacks and deletes use the same shortened form,
so this works, with one consequence:

**`Snapshot 'before-upgrade-2' already exists for volume '...'`** when PVE
lists no such snapshot means an existing snapshot shares its first 15
characters (here `before-upgrade-1`). Choose names that differ within the
first 15 characters.

### `Volume 'pve-...-st-...' already exists on the array. Its name was shortened to fit the array's limit, so it may belong to another snapshot of VM N and is not reclaimed.`

The volume that holds a snapshot's RAM state is named
`pve-<storeid>-<vmid>-st-<snapname>` when the snapshot name fits in what the
24 bytes leave (8 characters on `msa1` with a 3-digit VMID, 6 on a
6-character storage id). A longer name is replaced by a hex digest of the
whole snapshot name that fills the space exactly, so two names that start
alike, such as `before-upgrade` and `before-update`, get different volumes.
See [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md).

When a RAM-state volume of the same array name is already there, the plugin
deletes and recreates it only if the name is in its exact form: that proves
it was made for this same snapshot name, and since PVE refuses a second
snapshot of the same name, it is a leftover of a failed attempt. A digest
name proves nothing of the kind, so it is refused instead. Before 0.6.0 the
names were truncated, and taking a second RAM snapshot whose name shared its
beginning with an earlier one deleted the earlier snapshot's RAM state.

Look at the volume on the array (`show volumes <name>`). If no snapshot of
that VM in PVE includes RAM under a name of that digest, it is a leftover:
delete it on the array and take the snapshot again. Otherwise, choose another
snapshot name.

---

## iSCSI

**`No iSCSI portal of storage '<storeid>' is reachable from this node.`** The
message lists what was unreachable (no TCP answer within
`hpe-portal-probe-timeout`) and what refused the login. Check the network
between this node's iSCSI interfaces and the array's host ports, or restrict
the storage to the nodes that can reach it with `pvesm set <storeid> --nodes`.

**`The array returned no iSCSI target portals for storage '<storeid>'.`** The
portals are read from `show ports`: the `iscsi-port` details embedded in each
port row (`port-details`), where HPE's guide puts `ip-address`. Either no host
port is configured for iSCSI, or the field is not where the guide says (NOT
VERIFIED). Send `show ports detail` in JSON.

**`skipping N iSCSI port(s) the array reports as not usable: ...`.** Ports the
array reports as down or without an address. Expected for unconnected ports;
disable them on the array to silence it.

**`Skipped N unreachable iSCSI portal(s)` / `Deferred login to N iSCSI
portal(s)`.** Some paths are down or slow; the storage works on the others.
Check `multipath -ll` for the path count you expect.

---

## Fibre Channel

**`Protocol 'fc' is configured but this node has no FC HBA.`** The node has no
`/sys/class/fc_host`. Install an HBA, or use `hpe-protocol iscsi`.

**`No online FC HBA ports found on this node.`** Every HBA port is down:

```bash
cat /sys/class/fc_host/host*/port_state
```

**`No FC target ports are visible from this node for storage '<storeid>': ...`.**
The message says what was seen: no remote ports at all points at the cable or
the switch; remote ports present but none an online target points at zoning.

```bash
cat /sys/class/fc_remote_ports/rport-*/port_state
cat /sys/class/fc_remote_ports/rport-*/roles
```

---

## Host objects

The plugin registers each node as a host named `pve-<cluster>-<node>` (with
`hpe-host-mode shared`, one `pve-<cluster>-shared`) holding the node's IQN or
WWPNs. An initiator belongs to one host on the MSA.

**`create host ... failed: ... (return code -10388)`.** An initiator of this
node is already in another host object on the array, usually from when the
fabric was zoned. The text in front of the code is in the language of the
array account. From 0.9.3 on, a host that holds only this node's initiators
is used as it is, so this should no longer appear; upgrade the package on
every node.

**`This node's initiator(s) are already in host '...' on the array, which also
holds ...`**, **`... are spread over several host objects`** and similar. The
plugin found the host and does not use it, for the reason given. What to do
in each case is in [CONFIGURATION](CONFIGURATION.md#host-objects-the-array-already-has).
**Do not delete a host object that is in use:** its volumes disappear from
the servers using them.

**`Failed to create host '...' on the array: it says an initiator of this node
is already in another host object, and 'show host-groups' did not show this
plugin which one`.** Please report the `show host-groups` JSON and the
firmware version.

**`Failed to attach this node's initiator(s) to host '...'`.** The plugin's own
host exists, but the initiators listed are in another one, which the message
names when it can be read. Remove them from that host once nothing uses its
volumes through them.

**`The array already has a host named '...', but this plugin cannot read it
back from 'show host-groups'`** (an error) or **`... does not report it in
'show host-groups'`** (a warning, mapping still works). `show host-groups`
answers with a tree of groups, hosts and initiators, and the plugin did not
find the host in it. Please report the firmware version (`show versions`) and
the `show host-groups` JSON.

**`host '...' already uses every LUN from 1 to 255.`** The plugin assigns LUN
ids itself, from `msa-lun-id-base` (default 1) to 255; Linux with some FC
drivers does not scan above 255. Unmap volumes the host no longer needs.

---

## `The device for volume '...' (WWID ...) did not appear within 60s`

The volume exists and is mapped, but no device arrived on this node within
`hpe-device-timeout` seconds (default 60). The message carries the host-side state at the moment of failure (multipathd's
view, whether a map exists, whether udev created the node, iSCSI session
states); read it before reproducing anything.

On a first run the most likely cause is the **vendor gate**. The plugin only
ever acts on a device whose SCSI vendor is `HP` or `HPE` **and** whose product
starts `MSA 1060`, `2060`, `2062`, `2070` or `2072`. Those strings are taken
from multipath-tools' built-in table, not from a real array (NOT VERIFIED):

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX          # the WWID the host sees
cat /etc/multipath/conf.d/hpemsa.conf     # the drop-in this plugin wrote
```

The WWID must be `3` followed by the volume's `wwn` from `show volumes`. If
either the strings or the WWID differ, report them; nothing else can work
until they match.

The other cases: a `rescan` is only issued on iSCSI sessions the kernel
reports as `LOGGED_IN`, so a session in `FAILED` or `REOPEN` cannot deliver a
LUN however long you wait.

```bash
iscsiadm -m session
cat /sys/class/iscsi_session/session*/state
```

---

## The MSA's own limits

### `Volume '...': raising 528 KiB to 8 GiB, the smallest volume an MSA-DP+ pool allows`

Expected, in the task log. HPE: "For an MSA-DP+ disk group, the minimum volume
size is 8GiB." PVE's EFI disk (540672 bytes), TPM state and cloud-init disk
(4 MiB) are all smaller. The pool is virtual, so the difference takes no
physical space until it is written. HPE does not say whether the array would
refuse a smaller volume or enlarge it silently; the plugin enlarges it first so
the size is one PVE was told about.

**`Storage '<storeid>': cannot tell whether pool 'A' is MSA-DP+ (...)`.** The
plugin asks `show disk-groups pool <pool>` and reads `raidtype` /
`raidtype-numeric`. When it cannot tell, it applies the 8 GiB minimum anyway.
On a pool that is not MSA-DP+ that only makes small disks larger than needed;
send the `show disk-groups` JSON so the read can be fixed.

### `The array reports 64 of 64 licensed snapshots in use: the snapshot licence limit is reached.`

Without the HPE MSA Advanced Data Services licence an MSA holds 64 snapshots
in total. A linked clone is one, a template keeps one, and a container
backup in `snapshot` mode takes one for its duration. The plugin asks `show license`
after a snapshot is refused and names the licence only when the array's own
count (`in-use-snapshots` against `max-snapshots`, or `base-max-snapshots`)
says it is full. Delete snapshots or linked clones, or install the licence.

### `Storage '<storeid>': the array reports N volumes in its pools, of the 1024 an MSA allows per system.`

From 90%. Every PVE disk, template marker and linked clone is a volume on the
MSA; whether snapshots count towards the 1024 too is NOT VERIFIED. Once the
ceiling is reached, new disks, clones and snapshots are refused. Delete unused
volumes, templates or snapshots on this array (all storages on it share the
ceiling).

### A snapshot PVE lists is missing on the array

Seen as `Snapshot '...' of volume '...' is not on the array`, `can't rollback,
snapshot '...' does not exist`, or `Cannot roll back: snapshot ... is not on the
array`.

The MSA can delete snapshots by itself when the pool's snapshot space is full
and `limit-policy` is `delete`. Every volume this plugin creates is given
`snapshot-retention-priority` from `msa-snapshot-retention` (default
`never-delete`) so that this never touches a PVE snapshot. Check what the
volume and the pool actually carry:

```
show volumes details <volume>        # snapshot-retention-priority
show snapshot-space
```

A volume created before the option, or by hand, can be given it with
`set volume snapshot-retention-priority never-delete <volume>`. A snapshot that
is really gone cannot be brought back; remove it from the VM configuration
with `qm delsnapshot <vmid> <snap> --force`.

---

## `Cannot delete volume ... device is still in use`

The plugin refuses to delete a volume whose device is mounted, has holders, or
is open by a process, and lists what it found. It also refuses when it
**cannot tell** (`whether device ... is still in use could not be
determined`): an answer it could not get is not treated as "free".

The most common cause is not a running VM. It is the host's LVM having
auto-activated a volume group that lives inside a guest disk:

```bash
lsblk /dev/mapper/<wwid>
vgs -o vg_name,vg_uuid,pv_name
vgchange -an <guest_vg_name>
```

To stop it recurring, add a reject entry for this plugin's devices to
`global_filter` in the `devices` section of `/etc/lvm/lvm.conf`, keeping the
entries already there. An MSA volume's WWID is expected to start `3600c0ff`
(the controller vendor's OUI, as on Dell PowerVault ME; NOT VERIFIED, check
`multipath -ll` first):

```
global_filter = [ "r|/dev/zd.*|", "r|/dev/rbd.*|", "r|/dev/mapper/3600c0ff.*|" ]
```

Keep the pattern that narrow. A broader one, such as every `/dev/mapper/3*`,
also hides the LUNs of an LVM storage PVE itself runs on a SAN.

## `Cannot delete volume '...': the array did not answer ...`

Either whether the volume still exists, or which hosts it is mapped to. The
delete is refused because reporting success would make PVE drop the disk from
the VM configuration while the volume is still on the array, and deleting a
still-mapped volume leaves every node it was mapped to with a device that
answers nothing. Retry once the array is reachable.

## Deleting a template, a snapshot or a volume is refused

An MSA volume with child snapshots cannot be deleted until the children are.
A template's marker snapshot is the source of every linked clone made from it:

- **`Cannot delete snapshot '...' of volume '...': the array reports it is still
  the source of one or more thin clones.`** Delete those clones first.
- **`Failed to delete volume '...'. The array refused it.`** The array's reason
  follows; the usual causes are a linked clone made from this volume, a
  snapshot the plugin could not remove, or a mapping still in place.

## `Refusing to delete snapshot '...': the array does not say which volume it was taken of`

On this family a snapshot's name does not contain its volume's (24 bytes), so
before deleting one the plugin proves whose it is from `volume-parent` in
`show snapshots`, which HPE documents as the parent volume's **name** (in `show
volumes` the same field is a serial number). The variant `... the array says it
was taken of 'X', which is not a volume of storage ...` means the parent is not
one of this storage's volumes. Either is a refusal, never a deletion; send the
`show snapshots` JSON for the snapshot named.

## `The name is already taken. Volume and snapshot names share one namespace`

Volume and snapshot names are unique across the whole MSA. Something else
(another tool, a hand-made snapshot) holds the name. For an ordinary disk the
plugin moves on to the next disk id by itself; this message appears where the
name is dictated by PVE.

## `The account lacks the role this command needs`

The MSA's roles are `monitor`, `standard`, `manage` and `diagnostic`. `map
volume`, for one, needs at least `standard`; `monitor` can only read. Use an
account with `standard` or `manage`.

## Rollback refused

- **`Cannot roll back '...' to '...': it is not the most recent snapshot`.**
  HPE does not document what a rollback does to snapshots taken after the one
  restored, so the plugin refuses rather than let PVE keep listing restore
  points the array may have discarded. Roll back to the most recent snapshot,
  or delete the newer ones first. If you establish what your array does,
  `hpe-rollback-any-snapshot 1` lifts it; please report what you found.
- **`Cannot roll back volume '...': device ... is still in use. Stop the VM
  first.`** As it says; and, as with delete, refused when it cannot tell.

## Resizing

- **`Cannot shrink volume ...`.** The plugin never shrinks a volume: it would
  truncate the guest's filesystem.
- **`The array has not yet reported the new size for '...' after Ns`.** The
  host side is refreshed anyway. `expand volume size` takes the amount to
  **add**, so the plugin sends it exactly once and never retries it: if the
  guest still sees the old size, rescan once the array shows the new one,
  rather than resizing again.
- **`Storage '...': the device for '...' is N bytes but the array reports M.
  Another node resized it`.** Informational: this node refreshes its view.

---

## Stale multipath devices with all paths failed

A volume deleted from another node leaves this node with a map pointing at a
LUN that no longer answers. The plugin's orphan reaper removes those
automatically, but only when the WWID has been tracked past a 10-minute grace
period, has been missing from the array for three consecutive passes, and the
device is idle. Those conditions exist because removing a device that is in use
destroys a running VM's disk.

Devices the plugin does not recognise are reported, never removed:

```
orphan cleanup: /dev/mapper/3... (WWID 3...) is not on this storage's array and
is not tracked by any HPE MSA storage on this node. It may be a hand-attached
LUN or a leftover. It will NOT be removed automatically.
```

To remove one by hand, after confirming nothing uses it, **one map at a
time**. Turn queueing off first: with queueing on and every path down,
`multipath -f` waits forever for I/O that can never complete.

```bash
multipathd disablequeueing map <wwid>
dmsetup message <wwid> 0 fail_if_no_path
multipath -f /dev/mapper/<wwid>
# only if that fails:
dmsetup remove --force --retry <wwid>
```

**Never run `multipath -F`** (capital F), and never `multipathd remove maps`.
Both flush every unused map on the node, including maps belonging to other
vendors' storage beside this one.

### Residual sd paths

Flushing the map is not the whole job. A LUN reaches the node once per path,
as one `/dev/sd*` each, and those stay in the kernel after the array stops
serving them. They are silent until multipathd re-reads its configuration, at
which point it tries to build a map for each and the journal fills with:

```
device-mapper: table: multipath: error getting device (-EBUSY)
multipathd: dm_addmap: libdm task=0 error: Device or resource busy
```

The plugin removes these for volumes it deleted itself; a LUN unmapped on the
array by hand, or a whole storage removed, is outside that. On **every** node:

```bash
# Confirm first that nothing uses it.
grep -rl '<wwid>' /etc/pve/qemu-server/ /etc/pve/lxc/ 2>/dev/null   # expect nothing
mount | grep '<wwid>'                                              # expect nothing

while ls /dev/disk/by-id/scsi-<wwid> >/dev/null 2>&1; do
    dev=$(readlink -f /dev/disk/by-id/scsi-<wwid>)
    echo 1 > /sys/block/$(basename $dev)/device/delete
    sleep 0.5
done
```

Each removal makes the by-id link point at the next path, so the loop runs
until every path is gone.

---

## Processes stuck in D state, node unresponsive

Uninterruptible sleep cannot be cleared by any signal, SIGKILL included. Once
PVE daemons are in it, the node needs a reboot.

The cause is almost always I/O queued to a device with no working path: these
devices are getting `no_path_retry queue` or `queue_if_no_path` from somewhere.

```bash
grep -rE 'no_path_retry|queue_if_no_path|dev_loss_tmo' \
    /etc/multipath.conf /etc/multipath/conf.d/ /etc/pve/multipath.cfg 2>/dev/null
multipath -ll     # maps with every path failed
```

The drop-in this plugin writes, `/etc/multipath/conf.d/hpemsa.conf`, sets
`no_path_retry 18`, `fast_io_fail_tmo 5` and `dev_loss_tmo 60`;
`/etc/multipath/conf.d/hpenimble.conf` sets `no_path_retry 30`,
`fast_io_fail_tmo 5` and `dev_loss_tmo 180`. Do not edit them
(the plugin rewrites them); remove whatever overrides them, then:

```bash
systemctl restart multipathd     # restart, not reload
```

A reload re-reads the file without reapplying device-mapper state.

---

## Management sessions accumulating on the array

`show sessions` shows the count climbing. HPE does not document a session
limit; a related project's PowerVault ME4024, the same controller lineage, hit
it at about 190. Once it is reached, every login fails, including the SMU's.

The plugin returns every session it opens with `/api/exit`, carrying the
`sessionKey` header (without it the array ends nothing). Sessions it could not
return expire after the account's timeout, 1800 seconds by default. Two things
help regardless:

- a dedicated account for the plugin with a short timeout:
  `set user <name> timeout 300`;
- on the MSA 2070, `clear sessions user <name>`, from **another** account with
  the `manage` role. It also ends any operation the plugin has in flight, so do
  it when nothing is running.

If sessions keep accumulating, report `show sessions` (with the `sessionKey`
column removed), the package version and `pveversion`.

---

## Full clone is slow

Expected. PVE implements a full clone as a new volume plus a block-by-block
`qemu-img` copy, and never asks the plugin. Use **Linked Clone** for the
array's own instant clone.

---

## HPE Nimble / Alletra 5000/6000

Everything above this section is about the MSA unless it says otherwise; the
sections on the host side (devices in use, stale maps, D state, the PVE 9.3
SAN views) apply to both types. This section is the `hpenimble` storage type.
**No NimbleOS array has run any of it.** Every message here was written from
HPE's NimbleOS REST API Reference, HPE's SDKs and the OpenStack Cinder driver,
and tested against a fake NimbleOS group (`t/fake/nimble.py`).
[TESTING.md](TESTING.md) lists what is NOT VERIFIED; a message that does not
fit what the array shows may itself be the defect, and the array's JSON is
what settles it ([FIRST_RUN.md](FIRST_RUN.md) says how to capture it).

The client's own messages start `[hpenimble:<storeid>]`. Where a refusal
carries one of the array's message codes (`SM_...`), the code is quoted in
brackets after the array's text and a hint follows on the next line. The
plugin decides by those codes, never by the text: quote both in a report.

Once an hour per storage, activation logs `Storage '<storeid>': NimbleOS
<version> on group '<group>'. This plugin has not been verified against any
NimbleOS release.` That line is for reports, not a fault; it is the first
thing to quote.

To look at the array the way the plugin does, log in to the REST API on port
5392 (documented by HPE; the commands are NOT VERIFIED on an array), and give
the session back when done:

```bash
G=https://<group-management-address>:5392
read -r TOKEN ID < <(curl -sk -X POST "$G/v1/tokens" \
    -d '{"data":{"username":"<user>","password":"<password>"}}' |
    python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(d["session_token"], d["id"])')

# One volume, the fields the plugin decides on
curl -sk -H "X-Auth-Token: $TOKEN" "$G/v1/volumes/detail?name=<volume>" |
    python3 -c 'import json,sys
for v in json.load(sys.stdin)["data"]:
    print({k: v.get(k) for k in ("id","name","online","num_connections","num_snaps","volcoll_name","iscsi_target_scope","serial_number")})'

# The session holds one of a limited number of slots: give it back
curl -sk -X DELETE -H "X-Auth-Token: $TOKEN" "$G/v1/tokens/$ID"
```

### Activation refused: the group's settings

The plugin reads the group once per activation and refuses before it changes
anything on the node (no iSCSI login, no multipath drop-in, no initiator
group). Every one of these is a **group-wide** setting: changing it affects
every host attached to the group, not only this cluster. The plugin never
changes it; that is the array operator's decision.

**`Storage '<storeid>': the group does not have the group-scoped iSCSI target
enabled (group_target_enabled is false). This plugin supports iSCSI through the
Group Scoped Target only.`** (or `... is not reported`). With a volume-scoped
target every volume has its own iSCSI target, always at LUN 0, and a host has
to log in and out per volume; this plugin's iSCSI data path logs in once per
storage, which is the Group Scoped Target. If the group has Fibre Channel,
`hpe-protocol fc` does not need it. "Not reported" means the group row carried
no `group_target_enabled` at all: send the `GET /v1/groups/detail` JSON.

**`... reports the group-scoped iSCSI target as enabled but gives no
group_target_name, so there is no target to log in to.`** The group says GST
is on but names no target. Send the groups JSON.

**`... the group has unique_name_enabled set, which transforms the names of new
volumes.`** The plugin finds every volume by the name it chose; what the group
turns names into is not documented (spec 13.9, question 15). Use a group with
the setting off. The same condition caught after a create reads `the array
created the volume as 'X', not 'Y'. The group transforms new volume names
(unique_name_enabled) ...`, followed by `The volume was deleted again.` or
`It could NOT be deleted again: delete 'X' on the array.` In the second case,
delete it there; it is the volume that create just made.

**`... the group reports iSCSI as disabled (iscsi_enabled) ...`** / **`...
Fibre Channel as disabled (fc_enabled) ...`.** The storage's `hpe-protocol`
names a protocol the group has turned off. Use the other protocol, or enable
it on the group.

**`Storage '<storeid>': could not read the group's settings, which this plugin
checks before it uses the array: ...`.** The reason follows. The usual ones:

- `authentication failed: the array refused the login (...)`: check
  `hpe-username`, the password in `/etc/pve/priv/storage/<storeid>.pw`, and
  that the account is not locked out.
- `... answered 404 without the array's error body; cannot tell whether the
  object exists`: something other than NimbleOS answered, typically a wrong
  port in `hpe-portal` (the API is on 5392) or a proxy.
- `the array listed N groups; a NimbleOS management address answers for
  exactly one`: `hpe-portal` is not a group's management address.
- `GET ... answered with messages (...); a partial answer is not used`: the
  array answered a read with messages attached, which HPE's SDK treats as a
  partial answer. Send the response.

`hpe-portal` is the group's one floating management address. Unlike the MSA,
a Nimble group has one; there is no second controller address to list.

### Initiator groups

Each node is an initiator group `pve-<cluster>-<node>` (`hpe-host-mode
shared`: one `pve-<cluster>-shared`) holding this node's IQN or WWPNs, created
for `hpe-protocol`'s protocol. Initiators are added to it when a node gains
new ones; none is ever removed. An initiator group the plugin did not create
is never changed. Whether one initiator can be in two groups is not documented
(spec 13.9, question 9), and an access control record gives a volume to
**every** initiator of its group, so a group the plugin cannot account for is
refused rather than used.

**`Initiator group 'pve-...' exists on the array for 'fc', and this storage
uses 'iscsi'.`** (or the reverse). One cluster's group names are the same for
both protocols, and a group has one protocol. Give one of the storages another
`hpe-cluster-name`, or use the same protocol for both.

**`This node's initiator(s) are in initiator group 'X' on the array, which this
plugin did not create and which does not hold exactly this node's
initiators.`** Someone registered this node by hand, in a group that also
holds other initiators (or misses some of this node's). A volume mapped to it
would be visible to every initiator in it. Either make that group hold exactly
this node's initiators, or remove this node's initiators from it so that
`pve-<cluster>-<node>` can be created. The variant `... which is for 'fc', not
'iscsi'` means the group holds exactly this node but for the other protocol.

**`This node's initiator(s) are in initiator group(s) 'X', 'Y' on the array,
which this plugin did not create. They are spread over several groups.`** /
**`... In 'hpe-host-mode shared' the cluster's group is 'pve-<cluster>-shared',
and an initiator already in another group cannot be added to it.`** In shared
mode an operator's group is never adopted, because the cluster's group must
hold every node. Remove the initiators from those groups, or use
`hpe-host-mode per-node` with one group per node holding exactly that node's
initiators.

**`Initiator '<iqn-or-wwpn>' is already registered in another initiator group
on the array. Remove it there, or use that group.`** The array refused to add
this node's initiator (`SM_duplicate_initiator` or `SM_eexist`), and reading
the group back showed it is not in this plugin's group. The refusal is not
read as "already there" for that reason.

**`Storage '<storeid>': this node's initiators are already in initiator group
'X', which holds exactly them and nothing else. It is used as this node's
group and is not changed.`** Informational, once an hour: an operator's group
is being used, in per-node mode, because it holds exactly this node and the
protocol matches. Mappings go to that group.

**`Storage '<storeid>': initiator group 'pve-...' also holds <initiators>,
which this node does not have. Every volume mapped to this node is visible to
them too.`** A warning, once an hour, in per-node mode. Usually an old HBA's
WWPN or a reinstalled node's previous IQN. The plugin never removes members;
remove them on the array if they are no longer this node.

**`initiator group 'X' is for 'fc', this storage for 'iscsi'`** when mapping,
or the array's `SM_multi_protocol_access_not_supported`: a group of the other
protocol. Same remedy as the first entry.

**`volume 'X' is exported under a volume-scoped iSCSI target ('volume'); this
plugin supports the group-scoped target only`.** Every volume this plugin
creates is created with `iscsi_target_scope` `group`. A volume that reads
`volume` was either changed on the array or the array did not take the
setting: send that volume's JSON.

**`The array has no free LUN for this initiator group.`** (`SM_no_available_lun`).
The array chooses the LUN; the plugin never sends one. Unmap volumes this
node no longer needs. How the array numbers LUNs under the Group Scoped
Target is spec 13.9's first question.

### Deleting a volume is refused

`qm destroy`, removing a disk, and deleting a template all end in the same
sequence. NimbleOS deletes only an **offline** volume, and refuses to take a
volume offline while initiators are connected unless asked to force it, which
this plugin never does: a forced offline pulls the disk from under whatever
host still has it open. So, after unmapping it from every host and removing
this node's device (as on the MSA), the plugin:

1. checks that no access control record is left;
2. checks that it has no snapshot this plugin did not make;
3. waits up to 30 seconds for the array's own connection count
   (`num_connections`) to read 0;
4. takes it offline, without force;
5. deletes it; if the array refuses, puts it back online.

The task log reads `Failed to delete volume '...'. The array refused it.`,
then `Array error:` and one of the reasons below. Where the reason starts
`Cannot delete volume`, it is the plugin's check, not the array's answer. The
disk stays in the VM configuration in every case; the volume is unmapped from
every host, and the next start of the guest maps it again.

**`Cannot delete volume 'X': it is still mapped (...) after this plugin
unmapped it from every host it knows of.`** An access control record came
back or could not be removed (`every initiator (a record with no initiator
group)` names a record someone made by hand with no group, which grants the
volume to every initiator). Remove the records on the array, then retry.

**`Cannot delete volume 'X': it has snapshot(s) this plugin did not make:
...`.** NimbleOS would delete them with the volume (spec 13.9, question 5),
and they are not this plugin's. Some may have been made by the array itself
during a restore or a resize: those are safe to delete on the array. Delete
or keep the others there, then retry.

**`Cannot delete volume 'X': the array still counts N connection(s) to volume
'X' 30s after every mapping this plugin knows of was removed.`** A host the
array still counts as connected may be using the volume. See which initiators
are connected in the array's management interface. If none should be, this
may be how NimbleOS counts an iSCSI session that outlives its mapping under
the Group Scoped Target, which is not documented (spec 13.9, question 2):
retry after a minute, and if it never reaches 0 on an unused volume, report
it. Never set the volume offline with force.

**`Cannot delete volume 'X': the array does not report how many initiators are
connected to volume 'X' (num_connections), so whether a host is still using it
cannot be established.`** The volume row carried no usable
`num_connections`. "Cannot tell" refuses, as everywhere in this plugin. Send
the volume's JSON.

**`Cannot delete volume 'X': the array refused to take it offline, so it was
not deleted and is still online.`** The array's reason follows (for example
`SM_vol_has_connections`). Nothing was changed.

**`The array refused to delete volume 'X'. It has been set back online and is
otherwise unchanged.`** The array's code follows. The common ones:
`SM_vol_has_clone` (a linked clone or a temporary clone depends on it: delete
the clone first), `SM_vol_has_online_snap` (a snapshot is online: set it
offline on the array), `SM_vol_assoc_volcoll` (an operator put the volume in a
volume collection: remove it from the collection on the array; the plugin
never does).

**`... It could NOT be set back online and is OFFLINE on the array: set it
online there before using it (...)`.** The delete failed **and** the volume
stayed offline. It is intact, but no host can use it until it is online again:
see [A volume left offline](#a-volume-left-offline) below.

**`... It was already offline before this attempt and is left so.`** The
volume was offline before the plugin touched it; it is left as it was.

### Rollback refused

A restore on NimbleOS also needs the volume offline, so a PVE rollback is a
sequence: the volume and snapshot exist; the volume is not in a volume
collection and has no online snapshot; this node's device is not in use
(undecidable refuses); the host cache is flushed; this node's device is
removed; the volume is unmapped from every host; the connection count reaches
0; offline; restore; online. It is not mapped again afterwards: the next start
of the guest does that, and finds a device built after the restore.

The "most recent snapshot only" rule and `hpe-rollback-any-snapshot` are the
same as on the MSA (above): what a NimbleOS restore does to newer snapshots is
not documented (spec 13.9, question 4).

| Message (after the `Cannot roll back ...` or `Failed to roll back ...` prefix) | Meaning |
|---|---|
| `volume 'X' belongs to a volume collection ('C'), which this plugin never sets up.` | Its schedules and replication are the operator's; a restore would cut across them. Remove the volume from the collection on the array first |
| `volume 'X' has an online snapshot. Set it offline on the array first.` | As it says |
| `whether device ... is in use could not be determined` / `device ... is still in use. Stop the VM first.` | As for a delete. Refused before anything changed |
| `this node's device ... for it could not be removed (...). Nothing on the array was changed.` | The local map could not be flushed; see the stale-map section above |
| `the array did not answer which hosts it is mapped to. This node's device was removed; nothing on the array was changed` | Retry once the array answers; the next start of the guest brings the device back |
| `unmapping it from 'H' failed, so the array would refuse to take it offline. Nothing was restored` | The array's error follows |
| `the array still counts N connection(s) ...` / `does not report how many initiators are connected` | As for a delete |
| `the array refused to take it offline, so nothing was restored. It is unmapped from every host; the next start of the guest maps it again.` | The array's reason follows |

**`The array refused to restore volume 'X' to snapshot 'S'; its contents are
unchanged. It has been set back online.`** The array's code follows. A
restore can be refused when the snapshot limit is reached
(`SM_limit_snap_vol`, `_pool`, `_group`): HPE's documentation suggests a
restore takes a snapshot of its own first (spec 13.5), which is NOT VERIFIED.
An online volume is refused with a code HPE spells two ways
(`SM_err_vol_not_offline_on_restore` and `SM_vol_not_offline_on_restore`),
or `SM_ebusy` on older NimbleOS; the plugin takes the volume offline first, so
seeing one of them means the offline did not hold.

**`... It could NOT be set back online and is OFFLINE on the array: set it
online there (...)`** and **`Volume 'X' was restored to snapshot 'S', but could
not be set back online and is OFFLINE on the array: set it online there before
starting the guest (...)`.** The second means the restore **did** happen. In
both cases see the next entry.

### A volume left offline

A refused delete or restore leaves the volume offline only when bringing it
back online also failed, and the message says so in capitals. To see it, use
the array's management interface, or the REST call at the top of this section:
`online` is `false`. To bring it online, set it online in the management
interface, or with the documented REST call (NOT VERIFIED on an array), using
the volume's `id` from that listing:

```bash
curl -sk -X PUT -H "X-Auth-Token: $TOKEN" "$G/v1/volumes/<id>" \
    -d '{"data":{"online":true}}'
```

Never add `force`, here or for taking a volume offline: it acts on a volume
with connected initiators, which is the case the plugin's checks exist for.
Give the session back afterwards (`DELETE /v1/tokens/<id>`, as above). Then
start the guest; its disk is mapped again on start.

### Snapshots and clones

**`Storage '<storeid>': the array refused 'expiry_after' when snapshot 'S' was
created, so it was created without it.`** Every snapshot is created with
`expiry_after` 0, "never expires". A group with
`autoclean_unmanaged_snapshots_enabled` deletes unmanaged snapshots after its
`group_snapshot_ttl`, and every PVE snapshot is unmanaged. This NimbleOS does
not accept the field (`SM_unexpected_arg`), so the snapshot was made without
it; the message says whether this group's autoclean is on. It is not logged
when the group reports autoclean off. When it is, the
array **will** delete PVE's snapshots while PVE still lists them: turn
autoclean off on the group, or do not rely on snapshots of this storage. A
snapshot that is really gone cannot be brought back; remove it from the VM
configuration with `qm delsnapshot <vmid> <snap> --force`. Whether 6.x ships
with autoclean on is spec 13.9, question 7.

**`Clone 'T' was created with its parent's mappings, and the array still lists
N of them.`** (or `removing them failed (...)`). A NimbleOS clone inherits its
parent's access control records unless created with `inherit_acl` false, and
the plugin removes whatever it has anyway before handing it out. These records
would not go, so the clone was not handed out: a linked clone mapped to every
host its template is mapped to is not one to use. `The clone was deleted
again.` ends it. `It could NOT be deleted again: delete 'T' on the array.`
means the clone is still on the array and may still carry the template's
mappings: delete it there.

**`Storage '<storeid>': the array refused 'inherit_acl' on a clone, so each new
clone briefly carries its parent's mappings until this plugin removes them.`**
A warning, once an hour. Older NimbleOS does not know the field
(`SM_unexpected_arg`). Clones still work; for the moment between creation and
removal of the records, the new clone is visible to the template's hosts.
Which releases accept the field is spec 13.9, question 6.

**`Cannot rename volume 'X': it has N snapshot(s), and on this array a
snapshot's name is built from its volume's. Delete the snapshots first.`** PVE
renames a volume when a disk is reassigned to another VM. A renamed volume's
snapshots would decode to a volume that no longer exists: PVE would stop
seeing them and nothing would delete them.

**`The snapshot name '...' cannot be stored on this array`.** Only PVE's own
snapshot alphabet is accepted (a letter, then letters, digits, `-`, `_`). See
[NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md).

**`the array reports N snapshot(s) of volume 'X' but lists none; the snapshot
listing is not trusted`.** The volume's `num_snaps` and the snapshot listing
disagree even after the second documented filter was tried. Refused, because
"no snapshots" ahead of a delete is what lets a volume go with snapshots still
on it. Send both JSONs.

### Jobs, sessions and permissions

**`array job <id> did not finish within 300s (last state: ...); whether the
operation took effect is not known. Check on the array before retrying.`**
NimbleOS answers some requests with 202 and a job. The plugin waits up to 300
seconds for the job and accepts only a result of `succeeded`. This message,
and `could not read the state of array job ...`, `array job <id> is no longer
listed`, `... accepted for asynchronous processing (202) without a job id`,
mean exactly what they say: the outcome is **not known**. Look on the array
(the volume, snapshot or mapping named in the task log) before retrying;
every create, delete and change is sent once, and a retry that assumes failure
can make a second volume. Which requests return 202 is spec 13.9, question
13.

**`array job <id> finished with result '<result>' (<codes>); the operation is
not treated as done`** / **`array job <id> was canceled`.** The array says the
job did not succeed. Its codes and hints follow.

**`The array refused the request with 401 after a fresh login: the account's
role does not allow this operation, or the array would not issue a usable
token.`** A 401 on NimbleOS means an invalid token **or** an action the
account's role may not perform. The plugin logs in again once on a 401 and
resends once; a second 401 is not an expired session. Check the account's
role. Which role the plugin needs at least is not established (spec 13.9,
question 8); a dedicated account is recommended
([CONFIGURATION.md](CONFIGURATION.md)).

**`The array's limit on management sessions is reached.`** (`SM_err_max_sessions_reached`).
The limit is not documented. The plugin gives every session back with
`DELETE /v1/tokens/<id>` carrying its token. Sessions held by other tools or left by them occupy the slots; end
them on the array. `the login answered without a token id; this session cannot
be ended from here` means the plugin could not give one back: report it.

**`The group enforces encryption, which this plugin does not configure.`**
(`SM_encryption_group_cipher_override`). Not supported in this version.

### Messages that ask to be reported

These are warnings, logged once per API client rather than on every call, from checks that guard against a filter
the array reads differently than documented. The plugin works around each one
correctly; the warning exists so that the first tester tells us which it was.
Please send the line and the package version.

| Warning | What the plugin did |
|---|---|
| `the array's '?name=' filter on <collection> did not return '<name>', but the unfiltered listing does.` | Lookups read the whole listing instead (correct, slower) |
| `the array's 'pool_id' filter on volumes returned nothing, but N volume(s) of that pool are listed without it` | Filtered locally |
| `the array's 'vol_id' filter on snapshots returned nothing for a volume with snapshots; 'vol_name' found them.` | Used `vol_name` |
| `the array's access control record listing returned nothing for a volume whose own row lists N` | Used the volume's own records |

**`not using N data address(es) whose subnet the array does not report as
carrying iSCSI: ...`.** Only data addresses on a subnet whose `type` includes
`data`, or whose `allow_iscsi` is true, are used as iSCSI portals. Expected
when a subnet is management-only; if the addresses listed should carry iSCSI,
send the `network_configs` JSON.

**`Storage '<storeid>': the array reports no iSCSI data address on a subnet
labelled 'L' (nimble-subnet).`** `nimble-subnet` names a subnet label that
none of the active network configuration's data addresses carries. Labels are
compared exactly. Check the label in the array's network configuration.

**`The array accepted the request but 'X' was still not listed after 30s.`**
The create was accepted and the volume did not appear. Check on the array
whether it exists before retrying.

### Capacity

**`Pool 'X' (nimble-pool) does not exist on the array.`** / **`pool 'X' does not
exist on this array`.** `nimble-pool` is the pool's name as the array spells
it. It is fixed; with no volume created yet, remove the storage and add it
again. **`Folder 'F' (nimble-folder) does not exist in pool 'X'`** and
**`Performance policy 'P' (nimble-perfpolicy) does not exist`**: the folder
must already exist in that pool, and the policy by that name; neither is ever
created.

**`could not read capacity figures for pool 'X' (capacity, usage)`.** The
fields read are `capacity`, `usage` and `free_space` (NOT VERIFIED). Send the
`GET /v1/pools/detail` JSON. **`the array reports the usage figures of pool
'X' as not valid right now`**: the pool's `usage_valid` is false; it clears
when the array has finished computing usage.

### The device never appears

Read the section above on `The device for volume '...' (WWID ...) did not
appear within 60s` first; for a Nimble two things differ:

- The **vendor gate** is vendor `Nimble` **and** product `Server`, the strings
  multipath-tools' table gives for Nimble and Alletra 5000/6000 (NOT
  VERIFIED).
- The **WWID** is expected to be `2` followed by the volume's
  `serial_number` in lower case, 33 characters (from HPE's host library, not
  from documentation; NOT VERIFIED). A `3` instead means the array also
  reports an NAA identifier, which `scsi_id` prefers.

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
sg_inq -p 0x83 /dev/sdX
cat /etc/multipath/conf.d/hpenimble.conf
```

If either differs from the above, report it with the volume's
`serial_number`: nothing can work until they match. If `rollback` warns
`the array reported no usable serial number for it`, the same applies.

There is no documented fixed leading part of a Nimble WWID, so the LVM
`global_filter` advice above has no ready pattern for this family: derive a
narrow one from `multipath -ll` on your own nodes, never a bare
`/dev/mapper/2.*`.

### Multipath for Nimble

The drop-in this plugin writes, `/etc/multipath/conf.d/hpenimble.conf`, is:

```
devices {
    device {
        vendor               "^Nimble"
        product              "^Server"
        path_grouping_policy group_by_prio
        prio                 alua
        failback             immediate
        path_selector        "service-time 0"
        path_checker         tur
        fast_io_fail_tmo     5
        no_path_retry        30
        dev_loss_tmo         180
    }
}
```

Two values differ on purpose from what you will find elsewhere:

- multipath-tools' built-in entry for these arrays has `no_path_retry
  queue`, and
- HPE's own recommended configuration has `dev_loss_tmo infinity`.

Neither is used. With `queue`, I/O to a device whose every path is down waits
forever, and every process that touches it (QEMU, `vgs`, PVE's daemons) ends
in uninterruptible sleep; see the D-state section above. `no_path_retry 30` is
HPE's own number (30 × the default 5-second polling interval, 150 seconds of
queueing), and `dev_loss_tmo 180` is above it so the paths outlive the retry
window. How long a controller failover actually interrupts the paths is not
known (spec 13.9, question 17): if a failover outlasts 150 seconds, guests see
I/O errors instead of a pause. Report what you measure rather than raising
the values to `queue`. Nimble iSCSI connection rebalancing may also briefly
drop paths (spec 13.9, question 16).

Do not edit the file (the plugin rewrites it), and do not add per-WWID
`multipaths` entries or Datacenter → SAN settings for these LUNs (see the PVE
9.3 section below).

**Do not install the Nimble Linux Toolkit (NLT, including its connection
manager NCM) on PVE nodes.** It manages iSCSI sessions and multipath settings
itself, and HPE's own CSI driver documentation says it is incompatible and
must not be installed alongside. It would compete with this plugin for the
same sessions and the same configuration.

---

## PVE 9.3: the SAN views list this plugin's volumes as unused

Two operations destroy a LUN, and Proxmox VE 9.3 offers this plugin's LUNs to
both:

- **wiping it**: the **Wipe** button of Node → Disks → SAN;
- **creating an LVM volume group on it**, by any route: Datacenter → SAN →
  **Add Shared LVM** (the guided Shared LVM on iSCSI setup), `pvesm add lvm
  --base <lun>` from a shell, Node → Disks → **LVM** or **LVM-Thin**, and
  creating a **Ceph OSD**. The check is inside PVE's
  `lvm_create_volume_group` itself, so every one of these routes asks the
  same question and gets the same wrong answer; it is not a property of one
  wizard.

Do not do either to a volume of this plugin; each destroys the guest disk on
the array. PVE decides "in use" from its own storages and cannot ask a
third-party plugin, so a volume of this plugin counts as in use
only while a process on the same node has it open for writing. Volumes stay
mapped to every node so guests can migrate, so on every node but the one
running it, even a running guest's disk is listed as `unused`; a stopped
guest's disk, a template and the clone a backup reads through are `unused`
everywhere.

**On iSCSI, set `target`** (0.9.1, once every node runs it): PVE then
refuses both operations for every LUN this node reaches through the array's
target, and the SAN page shows the storage under Used By. See
[CONFIGURATION](CONFIGURATION.md#target-iscsi-pve-93). If the plugin logged
`'target' is not set` or `'target' is '...', but the array serves`, that
line carries the exact `pvesm set` command. On FC there is no equivalent:
the rest of this section is the only protection.

Before acting on a LUN there, look it up on the array. A volume of this plugin
is named `pve-<storeid>-...` (or `<hpe-name-prefix>-<storeid>-...`). On a node
with an `hpemsa` storage, a LUN whose vendor is HP or HPE and whose product is
an MSA should be assumed to be one until the array says otherwise; on a node
with an `hpenimble` storage, the same holds for a LUN whose vendor is Nimble
and whose product is Server.

Datacenter → SAN also manages multipath for PVE's own SAN storage, and one
setting there overrides this plugin: a per-WWID entry can set **No Path Retry**
to `queue`, and a per-WWID entry takes precedence over this plugin's `devices`
section. That LUN then queues I/O forever when every path is down, and the
guest hangs instead of getting an error. Do not add entries for this plugin's
LUNs. The plugin's own teardown is not affected: before it removes a map it
turns queueing off for that map at runtime.

---

## Collecting information for a report

```bash
pveversion -v | head -5
dpkg -l jt-pve-storage-hpe jt-pve-storage-dellemc 2>/dev/null | grep ^ii
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -iE 'hpe|<storeid>'
multipath -ll
cat /etc/multipath/conf.d/hpemsa.conf     # or hpenimble.conf
iscsiadm -m session                       # or the FC commands above
sed 's/hpe-password.*/hpe-password ***/' /etc/pve/storage.cfg
```

And from the array, for the same period: on an MSA, the event log (`show
events`) and the JSON of whichever `show` command the message names; on a
Nimble, the group's event log and the JSON of the object the message names
(`GET /v1/volumes/detail?name=...` and so on). The plugin reports what
the array told it; the array usually said more.
