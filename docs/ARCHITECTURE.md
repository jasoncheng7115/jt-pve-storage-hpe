# Architecture

繁體中文：[ARCHITECTURE_zh-TW.md](ARCHITECTURE_zh-TW.md)

## A port, not a new design

HPE MSA and Dell PowerVault ME4/ME5 run the same controller firmware lineage
(Seagate, formerly Dot Hill) and the same CLI-over-HTTPS management API. The
PowerVault family of
[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc)
has run on a real ME4024, and what it learned there — about sessions, the
CLI's grammar, listings that are trees, the placeholder row in every mapping
listing — is expected to hold on an MSA. So this project is that family and
its shared host-side layer, ported, with the differences HPE's own CLI
Reference Guide shows.

It is a separate repository rather than a fourth family inside dellemc,
because an HPE product inside a package named after Dell is one nobody would
find, and because the two have their own release cadence and their own field
reports.

The cost is that the shared layer exists twice. Every fix dellemc makes to it
is evaluated here before a release, and every fix made here is reported back.
To keep that cheap, `HPE::Common` is kept as close to dellemc's
`DellEMC::Common` as possible: code only the other families used was
stripped, and nothing was refactored. A diff between the two should show
renamed namespaces, removed families and the MSA-specific fixes, and little
else.

The second family, HPE Nimble Storage and HPE Alletra 5000/6000, is not a
port of anything: NimbleOS has a JSON REST API of its own. It reuses the same
host-side layer, and takes its shape from dellemc's PowerStore family, which
is also JSON REST with objects addressed by id and asynchronous jobs. See
[the second family](#the-second-family-hpe-nimble--alletra-50006000) below.

## Two storage types: `hpemsa` and `hpenimble`

`hpemsa` covers the MSA 2070/2072 and, expected but not verified, the
2060/2062/1060. `hpenimble` (since 0.8.0) covers HPE Nimble Storage and HPE
Alletra 5000/6000, which run NimbleOS. The type string is written into every
`storage.cfg` that uses it and cannot be changed later, so the product line
is in it (`hpemsa`, not `hpe`). That is what let a second product line arrive
without touching a single existing configuration, and it leaves room for a
third. `hpenimble` is not `hpealletra`: the Alletra 9000 and Alletra MP run a
different operating system (the 3PAR / Primera lineage), and a name covering
them would mislead.

Neither type has run against its array. Everything array-facing is written
from HPE's documentation and is `NOT VERIFIED`
([TESTING.md](TESTING.md)).

The type is chosen at `pvesm add` time and never probed from the array.
`storage.cfg` is parsed constantly by pvestatd, pvedaemon, pveproxy, `qm` and
`pct`, including while the array is unreachable; a parse that depended on a
call to the array would take out the node's whole storage list. Differences
between models are read after `activate_storage`, where a failure can
degrade.

## Layers

```
HPEMSAPlugin.pm                  type, options, and the _array_* methods,
        |                        expressed as MSA CLI commands
HPENimblePlugin.pm               the same, expressed as NimbleOS REST
        |                        requests
        v
HPE::Common::BlockBase           everything array-independent: activation,
        |                        allocation, device discovery and teardown,
        |                        snapshots, templates, clones, the multipath
        |                        drop-in, the orphan reaper
        |
        +-- HPE::MSA::API        the MSA client: login, logout, commands,
        |       |                return codes, JSON listings
        |       v
        |   HPE::Common::REST    HTTP transport: portals, timeouts, retries
        |
        +-- HPE::MSA::Naming     MSA names (24 bytes), over Common::Naming
        +-- HPE::Nimble::API     the NimbleOS client: tokens, JSON bodies,
        |                        message codes, jobs, paged listings
        |                        (over Common::REST)
        +-- HPE::Nimble::Naming  NimbleOS names (215 characters, no '_')
        +-- Common::ISCSI        initiator, portal probing, session rescan
        +-- Common::FC           HBA discovery, WWPN normalisation
        +-- Common::Multipath    SCSI device lifecycle, dm-multipath maps,
        |                        the device gate, one pair per family
        +-- Common::Schema       the shared hpe-* options
        +-- Common::WwidState    WWID tracking, orphan grace periods
        +-- Common::Health       outage and capacity messages

bin/pve-hpe-api-probe            read-only capture for a first tester
        |
        v
HPE::Probe                       captures, the plugin's view, the node's
        |                        view, redaction
        +-- HPE::Probe::MSA      the MSA and Nimble clients, subclassed so
        +-- HPE::Probe::Nimble   that every request but a read, the login
                                 and its own logout is refused unsent
```

### The BlockBase contract

BlockBase does the host-side work and asks the family for everything that
touches the array. Both plugins implement:

```
_array_ping             cheap reachability check for the health path
_array_get_capacity     the pool's ($total, $used, $avail) in bytes

_array_get_volume       _array_list_volumes    _array_create_volume
_array_delete_volume    _array_resize_volume   _array_rename_volume
_array_get_wwid

_array_snapshot_create  _array_snapshot_get    _array_snapshot_delete
_array_snapshot_list    _array_snapshot_rollback
_array_clone

_array_ensure_host      _array_list_hosts
_array_map_to_host      _array_unmap_from_host
_array_is_mapped        _array_mapped_hosts

_array_get_portals      iSCSI portals
```

`HPEMSAPlugin` expresses them as MSA CLI commands (portals from
`show ports`) and overrides `naming`, `multipath_vendor`, `multipath_product`,
`multipath_defaults`, `capacity_scope` (always the pool: `create volume`
requires one), `supports_config_backup` (0, below) and
`_decode_snapshot_row`. That last hook exists because of the MSA: a snapshot's
name here does not carry its volume's name, so BlockBase asks the family to
turn a snapshot listing row into "snapshot of which volume", and the MSA
answers from the array's `volume-parent` field. See
[NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md). What `HPENimblePlugin`
does with the same contract is in
[the second family](#the-second-family-hpe-nimble--alletra-50006000).

### What was left out

- **The VM configuration backup volume** that dellemc's PowerStore family
  writes beside each snapshot. Without HPE's Advanced Data Services licence
  an MSA holds 64 snapshots in total, and a second object per snapshot spends
  that budget twice. The code is still in BlockBase, so the file stays
  diffable against dellemc's, but it is unreachable and its options are not
  declared: an option that does nothing is worse than no option. The Nimble
  plugin does not offer it either; there the MSA's reason does not apply,
  and the feature is simply not ported.
- **SAS.** It would need the node's SAS addresses read from sysfs as
  initiators, and that code does not exist. `hpe-protocol` is `iscsi` or `fc`
  and nothing else; SAS is not implemented, not merely unverified.
- **A host-group host mode.** `hpe-host-mode` is `per-node` (one host object
  per node) or `shared` (one host object holding every node's initiators).
  On an MSA, a host group an operator already made is mapped through, never
  created or rearranged. On a Nimble the host object is an initiator group,
  and one the plugin did not create is never changed.

## The MSA client

Every MSA command, including `create`, `delete`, `expand` and `map`, is an
HTTPS `GET`, and the array answers HTTP 200 whether the command succeeded or
not; the outcome is in the response's `status` object. Three consequences
shape `HPE::MSA::API`:

- **Success is read from the status object**, never from the HTTP code.
  HPE's guide describes the return code three ways in one book, so a non-zero
  code counts as success only when `response-type` agrees.
- **A command that changes something is sent once.** The transport retries
  `GET` after a timeout or a 5xx, which is right for `show` and wrong for
  `expand volume size`, whose size is an *increment*: a retry would grow the
  volume twice. Only `show` commands are retried.
- **A session is a scarce slot.** Logging out requires the `sessionKey`
  header — without it nothing ends, and the slot is held until the idle
  timeout. The plugin logs out, reuses one client per storage and credential
  within a long-lived daemon rather than logging in per call, and works best
  with a dedicated account with a short timeout
  ([QUICKSTART.md](QUICKSTART.md)).

`hpe-portal` lists both controllers because an MSA has no floating management
address; the client moves to the next portal when one does not answer. The
data path needs none of this — dm-multipath handles controller failover on
its own.

Listings come back as JSON organised by basetype, and relations are nested:
`show maps` nests mappings under volumes, `show host-groups` nests hosts
under groups and initiators under hosts. Every such listing is walked, and a
row is kept only if it identifies itself as the kind of object asked for.
Field names come from the guide's basetype pages, not from column headings,
and every one of them is `NOT VERIFIED` until a real MSA has answered; the
list is in [TESTING.md](TESTING.md).

## The second family: HPE Nimble / Alletra 5000/6000

> Written from HPE's NimbleOS REST API Reference, HPE's SDKs and the
> OpenStack Cinder driver. No Nimble or Alletra 5000/6000 has run any of it.
> [TESTING.md](TESTING.md) lists what only an array can answer.

### Why it sits on the same BlockBase

Nothing about the host changes with the array: the node still logs in to
iSCSI targets or sees FC LUNs, still builds a dm-multipath map per volume,
and still has to tear devices down without hanging. That is all BlockBase,
and it is the part the related projects paid for in production. So the
Nimble plugin is a second implementation of the same `_array_*` contract,
not a second host-side layer.

The array side has nothing in common with the MSA's. NimbleOS speaks JSON
REST on port 5392, addresses objects by id, and runs some requests as
asynchronous jobs. That is the shape of dellemc's PowerStore family, which
is the reference for this client; the MSA client is not.

### How the contract maps onto NimbleOS

| BlockBase hook | `HPENimblePlugin` / `HPE::Nimble::API` |
|---|---|
| `_array_ping` | one `GET /v1/groups/detail` on the short-timeout client. The group settings it returns are kept for the checks that follow in the same poll, so the group is read once per activation |
| `_array_get_capacity` | the configured pool's one row (`capacity`, `usage`, `free_space`), on the health client. Never a per-volume request, and never a name lookup that could fall back to reading every volume (rule 18) |
| `_array_create_volume` | `POST /v1/volumes` with the pool id, a description, `iscsi_target_scope: "group"` on iSCSI, and the folder and performance policy ids when `nimble-folder` / `nimble-perfpolicy` are set; then waits until the volume is listed. A name the group transformed is deleted again and the create fails |
| `_array_get_volume`, `_array_list_volumes` | by name; the listing is the whole group filtered by this storage's prefix, because volume names are unique in the group and a volume an operator moved to another pool is still this storage's |
| `_array_delete_volume` | the sequence below |
| `_array_resize_volume` | `PUT` with the new **total** size in MiB. NimbleOS takes an absolute size, not an increment; never smaller, never `force` |
| `_array_rename_volume` | refused while the volume has snapshots: a snapshot's name is built from its volume's, and renamed out from under them they would decode to a volume that no longer exists |
| `_array_get_wwid` | `'2' . lc(serial_number)`, only from exactly 32 hex digits. `NOT VERIFIED` |
| `_array_snapshot_create` | `POST /v1/snapshots`, offline, `expiry_after: 0` (below) |
| `_array_snapshot_get`, `_array_snapshot_list`, `_array_snapshot_delete` | always through the volume's own snapshot listing, filtered by its id and checked row by row against it, so the array's `vol_id` proves which volume a snapshot belongs to |
| `_array_snapshot_rollback` | the sequence below |
| `_array_rollback_precheck` | refuses, while PVE can still refuse cheaply, a volume in a volume collection (whose schedules and replication are the operator's) and a volume with an online snapshot |
| `_array_clone` | a NimbleOS clone of one of this plugin's snapshots (the template marker for a linked clone), stripped of inherited mappings (below) |
| `_array_ensure_host`, `_array_list_hosts` | an initiator group (igroup) of this storage's protocol |
| `_array_map_to_host`, `_array_unmap_from_host`, `_array_is_mapped`, `_array_mapped_hosts` | access control records (ACRs). A record with no initiator group grants the volume to every initiator; the plugin never makes one, but one made by hand is still listed, as `acr:<record id>`, so that a delete removes it |
| `_array_get_portals` | the data addresses of the active network configuration, on subnets that carry iSCSI (optionally only the `nimble-subnet` label), each as `<ip>:3260` with the group's `group_target_name` |
| `_decode_snapshot_row` | a snapshot is this plugin's only if its name decodes to a volume AND that is the volume it was listed under |
| `_name_taken_after_refusal` | a volume this plugin created, could not finish and could not remove again is not "taken by another worker"; moving on to the next disk id would create another one and lose the message about the first |
| `multipath_family` | `nimble`: the device gate's pair below |

### The device gate is per family

Every device the plugin claims, flushes or removes must report a SCSI vendor
AND product, and both halves come from the SAME family
(`Common::Multipath`'s `%FAMILY`): `HP`/`HPE` with `MSA <model>` for the
MSA, `Nimble` with `Server` for NimbleOS. A storage uses its own class's
pair. A call that names no family accepts any family's whole pair, never the
vendor of one with the product of another. The Nimble strings come from
multipath-tools' hardware table and HPE's host libraries and are
`NOT VERIFIED`.

The drop-in is `/etc/multipath/conf.d/hpenimble.conf`. It writes
`no_path_retry 30` and `dev_loss_tmo 180`, not the `no_path_retry queue` of
multipath-tools' built-in entry for these arrays nor the
`dev_loss_tmo infinity` HPE recommends: both are values this project does
not write, because with every path down they leave I/O queued forever.

### The transport

- **Every POST, PUT and DELETE is sent once** (this project's lesson 1). A
  timeout or a 5xx is not proof that the request did not run, and a create
  sent twice is two volumes. `GET` keeps the transport's ordinary retry.
- **A 401 is answered by one fresh login and one resend** (`reauth_401`).
  NimbleOS documents 401 as refused before anything ran, so even a create
  may be resent once. A second 401 is final, and the message says the
  account's role may not do this, not that the session expired: on NimbleOS
  a 401 also means a role refusal with a token that is still valid.
- **Refusals are recognised by their codes.** Every `messages[].code` of the
  error body is collected into a set and compared; the text is never read
  for a decision.
- **A 202 is followed to its job.** `GET /v1/jobs/<id>` until the job is
  `done`, and it succeeded only if its `result` is `succeeded`; anything
  else, including no answer within 300 s, is reported as "not known whether
  it took effect". HPE's own SDK returns a failed job as done; that is not
  copied.
- **"Absent" needs the array's own word.** A 404 means absent only when it
  carries the array's JSON error body; a 404 from anything else says
  nothing. A `?name=` filter that returns nothing is confirmed against the
  unfiltered listing, because how the filter matches is not documented. A
  successful `GET` that also carries messages is a partial answer and is not
  used.
- **The session is given back.** Login is `POST /v1/tokens`; logout is
  `DELETE /v1/tokens/<id>` carrying that session's `X-Auth-Token`. The
  array's session limit is real, and HPE's Cinder driver never logs out.

### Delete and rollback: offline, and the connection count

NimbleOS deletes or restores a volume only while it is offline, and refuses
to take it offline while initiators are connected, unless asked to `force`
it. The plugin never sends `force`: that would take a volume offline under
a host that is using it. So both operations become sequences, and the
array's own connection count, `num_connections`, is the safety signal next to
the node's in-use check. It counts every host, PVE or not.

**Delete**, after BlockBase's `free_image` steps (in-use check, unmap from
every host, local device cleanup, this plugin's own snapshots purged):

1. No access control record may remain. A volume deleted while still mapped
   is a dead device on every host it was mapped to.
2. No snapshot this plugin did not make may remain. NimbleOS documents only
   that snapshots must be offline for a delete, which reads as "deleted with
   it"; an operator's snapshot is not this plugin's to delete.
3. `num_connections` must read 0 within 30 s. A count the array does not
   report refuses: "cannot tell" is not "none".
4. Offline, without `force`.
5. Delete. If the array refuses, the volume is set back online and the
   message says so, or says that it could not be and is offline.

**Rollback:**

1. The volume and the snapshot exist; the precheck passes.
2. Nothing on this node uses the device, and an unknown answer refuses. The
   host cache is flushed before the array restores.
3. This node's device is removed; if it cannot be, nothing on the array is
   changed.
4. The volume is unmapped from every host, so that the count can reach 0.
5. `num_connections` 0 within 30 s, offline without `force`, restore, online.
   The volume is brought back online whether or not the restore succeeded,
   and the message names the state it is in.
6. It is not remapped. The next `activate_volume` maps it to the node that
   starts the guest, and finds a device built after the restore.

Whether a live iSCSI session under the group-scoped target still counts as a
connection after the volume's last ACR is gone, and how long the count takes
to reach 0, is one of the questions only an array can answer. The 30 s is a
guess with a refusal behind it, not a measurement.

### Clones without their parent's mappings

A NimbleOS clone is a new volume made from a snapshot, and it **inherits
its parent's access control records**. A linked clone would be mapped to
every host its template is mapped to the moment it exists. The plugin asks
for `inherit_acl: false`, then removes whatever records the clone has anyway
and reads them back. If any remain, or removing them fails, the clone is
deleted again and the operation fails. An array that does not know
`inherit_acl` (refused with `SM_unexpected_arg`) gets the clone without it,
and the log says once that clones briefly carry their parent's mappings.

A clone is only made from a snapshot. A full clone of a running volume would
need a snapshot made for it, which the clone then depends on for its whole
life and which nothing would ever delete; it is not offered.

### Snapshots the array would delete

A group can delete unmanaged snapshots after a TTL
(`autoclean_unmanaged_snapshots_enabled`), and every PVE snapshot is
unmanaged. Each snapshot is therefore created with `expiry_after: 0`, never
expires. An array that refuses the field gets the snapshot without it, and
the log says once that the group may delete PVE's snapshots. Nothing in the
snapshot path reads the group: it runs inside PVE's guest filesystem freeze,
so the warning uses the settings the last poll read.

### iSCSI through the Group Scoped Target only

NimbleOS exports a volume either under a target of its own (Volume Scoped
Target, LUN 0, one login per volume) or under one target for the whole group
(Group Scoped Target, GST). BlockBase's model is "log in once per (portal,
target) in `activate_storage`, then rescan", which is exactly GST. A volume
scoped target would need a login and a logout per volume, a different data
path. So:

- `activate_storage` refuses a group without `group_target_enabled` or
  without a `group_target_name`;
- every volume is created with `iscsi_target_scope: "group"`, which affects
  only that volume;
- a volume whose scope is not `group` is never mapped.

### What the plugin never changes on the group

Before activation changes anything on the node (an iSCSI login, the
drop-in, an initiator group), the group is read and the storage is refused
if: `unique_name_enabled` is on (it transforms new volume names into
something not documented, and this plugin finds every volume by the name it
chose); the protocol in `hpe-protocol` is disabled on the group; on iSCSI,
the Group Scoped Target is not enabled. Each of these is a group-wide setting
that also affects every other host of the group. The refusal names the
setting and leaves it to the array's operator; the plugin never turns one
on. HPE's Cinder driver enables GST itself, and that is the example not
followed.

The same rule holds for initiator groups. The plugin creates its own
(`pve-<cluster>-<node>` or `pve-<cluster>-shared`) and only adds initiators
to it. An operator's group is used only when, in `per-node` mode, it is the
one group holding this node's initiators and holds exactly them and nothing
else, for this storage's protocol; then a mapping to it reaches this node
and no other host. Anything else is refused, naming the group, because a
mapping to a group reaches every initiator in it.

### One schema, two families

PVE merges every plugin's options into one schema, and a property may be
declared once. The shared `hpe-*` options are declared by whichever of the
two plugins PVE asks first, so their descriptions are shown for both types
whichever declared them, and each must be true of both families: an MSA
needs both controllers in `hpe-portal`, a Nimble group gives its one
floating management address. Each family's own options carry its prefix,
`msa-` or `nimble-`.

## Coexisting with jt-pve-storage-dellemc

The same node is likely to run both packages — a machine room with a Dell ME
and an HPE MSA or Nimble. That is the first constraint on every name in this project,
because the failure is not local: PVE merges every installed plugin's
options into one schema, and `PVE::SectionConfig::init` **dies** on a
duplicate property name, taking every storage on the node down with it.

| | jt-pve-storage-dellemc | jt-pve-storage-hpe |
|---|---|---|
| Perl namespace | `PVE::Storage::Custom::DellEMC::*` | `PVE::Storage::Custom::HPE::*` |
| Plugin class | `DellPowerVaultPlugin` | `HPEMSAPlugin`, `HPENimblePlugin` |
| Shared option prefix | `dell-` | `hpe-` |
| Family option prefix | `pvault-` | `msa-`, `nimble-` |
| State | `/var/lib/pve-storage-dellemc`, `/var/run/pve-storage-dellemc` | `/var/lib/pve-storage-hpe`, `/var/run/pve-storage-hpe` |
| Multipath drop-in | dellemc's own file names | `/etc/multipath/conf.d/hpemsa.conf`, `/etc/multipath/conf.d/hpenimble.conf` |
| Vendor gate | `DellEMC`, `DELL`, `EMC`, `DGC` | vendor `HP` or `HPE` **and** product `MSA <model>`; vendor `Nimble` **and** product `Server` |

- **The drop-in's name** is never `pve-*.conf`, which is PVE 9.3's own
  namespace in the same directory.
- **The vendor gate checks the product as well as the vendor.** HP and HPE
  sell many SCSI devices that are not MSAs; a gate on the vendor alone would
  let the orphan reaper consider them. Every device the plugin will touch —
  claim, flush, remove — must report a vendor of `HP` or `HPE` and a product
  naming one of the covered MSA models — or, for a `hpenimble` storage,
  vendor `Nimble` and product `Server`. No Nimble product is a Dell one, but
  both halves are checked there too. The strings a real 2070 or Nimble sends
  are `NOT VERIFIED`.
- **Removing either package leaves the other alone.** `apt purge` removes
  only this package's state directories, and `make uninstall` only this
  package's modules. A test (`t/00-packaging.t`) fails the build if either
  starts reaching for dellemc's paths, and `t/15-pve-contract.t` registers
  both of this package's plugins beside every third-party plugin installed
  on the node and runs PVE's own schema initialisation. `t/17-coexistence.t`
  checks that every option either plugin declares is `hpe-*`, `msa-*` or
  `nimble-*`.

## Operation order

The order of the steps in the destructive paths is the design; each rule
below exists because the other order has lost data or hung a node somewhere.

**Deleting a disk** (`free_image`):

1. Resolve the WWID, then check whether the device is in use, and **refuse
   when that cannot be established** — a check that cannot answer is not
   read as "not in use".
2. Record the multipath map's paths while they can still be enumerated.
3. Unmap the volume from every host. A failed mapping query stops the delete:
   a volume deleted while still mapped leaves every node it was mapped to with
   a device that answers nothing, and anything that touches it hangs.
4. Remove the local devices, then any residual SCSI paths.
5. Delete the volume's own snapshots. PVE does not do this first
   (`qm destroy` frees the disk directly), and an MSA refuses to delete a
   volume that still has child snapshots. On a Nimble, the delete then
   continues with the offline sequence described
   [above](#delete-and-rollback-offline-and-the-connection-count).
6. Delete the volume. "The array said it is not there" is a completed delete;
   "the array did not answer" is a failure. PVE removes the disk from the VM
   configuration when this returns success, so confusing the two would lose
   the only reference to a volume that is still on the array.
7. The template marker goes last, and only once the array allows it.
8. Stop tracking the WWID only when the device is verifiably gone.

**Cleaning up after a failed create or clone** unmaps first, then deletes,
for the same reason as step 3.

**Keeping the host's cache consistent with the array:**

- *Snapshot:* flush the node's buffers first. PVE also freezes the guest's
  filesystems around the call, so nothing slow belongs in it: every second
  spent there is a second the guest does no I/O.
- *Rollback:* refuse while the device is in use, or when that is unknown.
  Flush before, invalidate after. The flush before is the one easily left
  out: dirty pages written back after the array restored the snapshot put
  pre-rollback content on top of it, and it looks as though the rollback
  half worked. Rolling back to anything but the most recent snapshot is off
  unless `hpe-rollback-any-snapshot` is set, because HPE does not document
  what a rollback does to the snapshots taken after it.
- *Resize:* send the size once (an increment on the MSA, the new total on a
  Nimble), wait for the array to report the new size, then rescan each path of that one device and `multipathd resize map`
  it. A host-wide scan discovers new devices; it does not refresh the size of
  existing ones.

## Why the plugin is careful about the host

The node is shared. PVE runs other vendors' storage beside this one, and an
operator's own multipath maps beside that. Three failure modes drove most of
the host-side design, and all three are lessons the related projects learned
in production.

1. **Uninterruptible sleep.** A process that reads an unresponsive device
   enters D state, which no signal clears, and holds whatever kernel lock it
   took. So every sysfs read and write runs in a forked child with a timeout,
   every command under an alarm, and even a file test on a `/dev` path is
   bounded, because `-b` on a dead multipath device is the same sleep. A
   timeout protects the caller, not the kernel: an operation that can spend
   minutes in the kernel is not issued at all. iSCSI hosts are enumerated
   from `/sys/class/iscsi_host` and FC hosts from `/sys/class/fc_host`, never
   from `scsi_host`, because a scan written to a RAID controller's host can
   block for ten minutes.
2. **Blast radius.** Every multipath operation names the one map or the one
   path it acts on. `multipath -F` is never issued — it flushes every unused
   map on the node, other vendors' included — and neither is the same thing
   under another name, never issued: `multipathd remove maps`. The build
   fails if either appears. A map is flushed only after `multipathd disablequeueing map` and
   `dmsetup message <map> 0 fail_if_no_path`, because with queueing on and
   every path down the flush waits forever. `no_path_retry` is a number,
   never `queue`. `multipathd reconfigure`, the one node-wide command, runs
   in exactly one place: after the plugin's own drop-in changed.
3. **The sequential poll.** PVE polls storages one after another, and calls
   `activate_storage` for every storage about every ten seconds on every
   node. A slow array therefore starves its neighbours. The health path uses
   a short timeout (`hpe-status-timeout`) and a single attempt — the next
   poll is the retry. `activate_storage` changes nothing on the unchanged
   path; rescans are gated on a real change and on `hpe-rescan-interval`.
   No per-object array call runs inside anything a status poll reaches: that
   is objects × nodes requests every ten seconds, which is how an array's
   management controller is overwhelmed. Expensive periodic work, such as the
   orphan reaper, runs in a detached background pass.

## What the plugin owns

The plugin acts only on array objects whose names it generated for the
storage it is running for. The ownership gate is
`is_pve_managed_volume($name, $storeid)`, always with the storage id; a
snapshot is additionally proved against the volume the array says it was
taken of (`volume-parent` on the MSA, the volume's own filtered listing and
`vol_id` on a Nimble). Hosts, host groups, initiator groups, pools, folders
and volumes an operator made are never renamed, moved or deleted, and
nothing on a Nimble group's settings is changed. One exception is deliberate
and the same on both families: before a delete, every mapping on this
plugin's own volume is removed, including one an operator added by hand. [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md)
covers both.

## Testing without an array

HPE publishes no MSA simulator. `t/fake/msa.py` is a fake MSA over real
HTTPS that drives the real client, the real transport and, added with
`pvesm add`, the real `pvestatd`. It is only worth having because it
**refuses** what the guide says the array refuses: a logout without the
session key, a host named without its `.*` suffix, a delete of a volume that
has snapshots or is still mapped, a name over the length limit, a snapshot
past the licence limit, a volume under 8 GiB on an MSA-DP+ pool. It rounds a
size down to 4 MiB as the guide says the array does, so a client that does
not round up first loses space. A fake that accepts everything confirms the
assumption under test rather than the code.
What it cannot tell is whether the guide is right; that is
[TESTING.md](TESTING.md)'s list.

There is no NimbleOS simulator either. `t/fake/nimble.py` is a fake group
built the same way, from spec chapter 13's reading of HPE's REST reference,
SDKs and the Cinder driver. It tracks live tokens and refuses a logout
without one; refuses an offline while an initiator is connected unless
`force` (and records `force` as a violation); refuses to delete or restore an
online volume, to delete a volume whose snapshot was cloned or a snapshot a
clone was made from, and to list snapshots without naming a volume; makes a
clone inherit its parent's mappings unless told not to; accepts an ACR
without an initiator group, as the array does, and records it; pages its
listings small, so a client that reads one page sees a short list; and can
answer any request as a 202 job that succeeds, fails without taking effect,
or never finishes. Switches make it behave like an older NimbleOS that
refuses `inherit_acl` or `expiry_after`.

| Test | What it proves |
|---|---|
| `t/21-nimble-naming.t` | every generated name decodes back to exactly the input that made it, with adversarial and random names |
| `t/22-nimble-api.t` | the client's request shapes against a stub: writes sent once, 401, codes not text, jobs, paging, name filters, ACR body, clone body |
| `t/23-fake-nimble.t` | the client over HTTPS against the fake, and each of the fake's refusals proven by sending the mistake on purpose |
| `t/24-nimble-parsing.t` | missing, renamed and wrongly typed fields fail safe |
| `t/25-nimble-plugin.t` | the plugin's call ORDER for delete, rollback, clone and host handling, against a stubbed client |
| `t/26-nimble-lifecycle.t` | a whole VM's life with the real plugin, client and transport against the fake |
| `t/27-probe.t` | `pve-hpe-api-probe`: every write method refused unsent on both families, redaction, the node view against a fake `/sys` |
