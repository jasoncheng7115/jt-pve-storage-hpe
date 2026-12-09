# Troubleshooting

繁體中文：[TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)

This plugin has never run against an HPE MSA. Every array-facing message below
was written from HPE's CLI Reference Guide and tested against a fake MSA, so a
message that does not fit what you see may itself be the defect. When a
failure lands on a field or behaviour listed in [TESTING.md](TESTING.md), that
is the first place to look, and the array's own JSON output is what settles it
([FIRST_RUN.md](FIRST_RUN.md) says how to capture it).

## Where the messages are

The plugin writes in three forms:

| Form | Source | Example |
|---|---|---|
| `[hpemsa:<storeid>] ...` | the MSA client: login, commands, the array's answers | `[hpemsa:msa1] command 'create volume ...' failed: ...` |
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

Every name this plugin creates on the array fits in **24 bytes**, the MSA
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

**`Failed to create host 'pve-...' on the array. This node's initiator is most
likely already attached to a different host object`.** Somebody registered this
node before, usually when the fabric was zoned. Either remove that host in the
MSA's web interface (SMU) after unmapping what it carries, or set
`hpe-cluster-name` so the generated name matches the existing one.

**`Failed to attach this node's initiator(s) to host '...'`.** The host exists
but the initiators listed are attached to another host. Same remedy.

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
`no_path_retry 18`, `fast_io_fail_tmo 5` and `dev_loss_tmo 60`. Do not edit it
(the plugin rewrites it); remove whatever overrides it, then:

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

Before acting on a LUN there, look it up on the array. A volume of this plugin
is named `pve-<storeid>-...` (or `<hpe-name-prefix>-<storeid>-...`). On a node
with an `hpemsa` storage, a LUN whose vendor is HP or HPE and whose product is
an MSA should be assumed to be one until the array says otherwise.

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
cat /etc/multipath/conf.d/hpemsa.conf
iscsiadm -m session                       # or the FC commands above
sed 's/hpe-password.*/hpe-password ***/' /etc/pve/storage.cfg
```

And from the array, for the same period: the event log (`show events`) and the
JSON of whichever `show` command the message names. The plugin reports what
the array told it; the array usually said more.
