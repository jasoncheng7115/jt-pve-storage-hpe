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

## One storage type: `hpemsa`

One type covers the MSA 2070/2072 and, expected but not verified, the
2060/2062/1060. The type string is written into every `storage.cfg` that uses
it and cannot be changed later, so the product line is in it (`hpemsa`, not
`hpe`), leaving room for another HPE product line without breaking existing
configurations.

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
        +-- Common::ISCSI        initiator, portal probing, session rescan
        +-- Common::FC           HBA discovery, WWPN normalisation
        +-- Common::Multipath    SCSI device lifecycle, dm-multipath maps,
        |                        the vendor gate
        +-- Common::Schema       the shared hpe-* options
        +-- Common::WwidState    WWID tracking, orphan grace periods
        +-- Common::Health       outage and capacity messages
```

### The BlockBase contract

BlockBase does the host-side work and asks the family for everything that
touches the array. `HPEMSAPlugin` implements:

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

_array_get_portals      iSCSI portals, read from 'show ports'
```

and overrides `naming`, `multipath_vendor`, `multipath_product`,
`multipath_defaults`, `capacity_scope` (always the pool: `create volume`
requires one), `supports_config_backup` (0, below) and
`_decode_snapshot_row`. That last hook exists because of the MSA: a snapshot's
name here does not carry its volume's name, so BlockBase asks the family to
turn a snapshot listing row into "snapshot of which volume", and the MSA
answers from the array's `volume-parent` field. See
[NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md).

### What was left out

- **The VM configuration backup volume** that dellemc's PowerStore family
  writes beside each snapshot. Without HPE's Advanced Data Services licence
  an MSA holds 64 snapshots in total, and a second object per snapshot spends
  that budget twice. The code is still in BlockBase, so the file stays
  diffable against dellemc's, but it is unreachable and its options are not
  declared: an option that does nothing is worse than no option.
- **SAS.** It would need the node's SAS addresses read from sysfs as
  initiators, and that code does not exist. `hpe-protocol` is `iscsi` or `fc`
  and nothing else; SAS is not implemented, not merely unverified.
- **A host-group host mode.** `hpe-host-mode` is `per-node` (one host object
  per node) or `shared` (one host object holding every node's initiators).
  A host group an operator already made is mapped through, never created or
  rearranged.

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

## Coexisting with jt-pve-storage-dellemc

The same node is likely to run both packages — a machine room with a Dell ME
and an HPE MSA. That is the first constraint on every name in this project,
because the failure is not local: PVE merges every installed plugin's
options into one schema, and `PVE::SectionConfig::init` **dies** on a
duplicate property name, taking every storage on the node down with it.

| | jt-pve-storage-dellemc | jt-pve-storage-hpe |
|---|---|---|
| Perl namespace | `PVE::Storage::Custom::DellEMC::*` | `PVE::Storage::Custom::HPE::*` |
| Plugin class | `DellPowerVaultPlugin` | `HPEMSAPlugin` |
| Shared option prefix | `dell-` | `hpe-` |
| Family option prefix | `pvault-` | `msa-` |
| State | `/var/lib/pve-storage-dellemc`, `/var/run/pve-storage-dellemc` | `/var/lib/pve-storage-hpe`, `/var/run/pve-storage-hpe` |
| Multipath drop-in | dellemc's own file names | `/etc/multipath/conf.d/hpemsa.conf` |
| Vendor gate | `DellEMC`, `DELL`, `EMC`, `DGC` | vendor `HP` or `HPE` **and** product `MSA <model>` |

- **The drop-in's name** is never `pve-*.conf`, which is PVE 9.3's own
  namespace in the same directory.
- **The vendor gate checks the product as well as the vendor.** HP and HPE
  sell many SCSI devices that are not MSAs; a gate on the vendor alone would
  let the orphan reaper consider them. Every device the plugin will touch —
  claim, flush, remove — must report a vendor of `HP` or `HPE` and a product
  naming one of the covered MSA models. The strings a real 2070 sends are
  `NOT VERIFIED`.
- **Removing either package leaves the other alone.** `apt purge` removes
  only this package's state directories, and `make uninstall` only this
  package's modules. A test (`t/00-packaging.t`) fails the build if either
  starts reaching for dellemc's paths, and `t/15-pve-contract.t` registers
  this plugin beside every third-party plugin installed on the node and runs
  PVE's own schema initialisation.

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
   volume that still has child snapshots.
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
- *Resize:* send the increment once, wait for the array to report the new
  size, then rescan each path of that one device and `multipathd resize map`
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
taken of. Hosts, host groups, pools and volumes an operator made are never
renamed, moved or deleted. [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md)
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
