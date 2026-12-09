# Naming Conventions

繁體中文：[NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)

Implemented in `HPE::MSA::Naming`, which extends `HPE::Common::Naming`.
`t/01-naming.t` covers the round trips; `t/13-hostile.t` attacks the
ownership gate. Every example on this page was produced by that code, for a
storage called `msa1` unless it says otherwise.

## Why every name fits in 24 bytes

HPE's MSA 2070/2072 CLI Reference Guide allows 32 bytes for a volume name and
**24** for a snapshot name. The 2060 guide gives 32 for both; one storage type
covers both generations, so the stricter rule is the one used.

24 bytes changes the design in two places:

1. **Every name the plugin generates fits in 24, volumes included.** A linked
   clone on an MSA is a snapshot given a volume-shaped name — MSA snapshots are
   writable and mappable, so no data is copied — and it is created with
   `create snapshots`, so it is held to the snapshot limit. A disk that could
   exist as a volume but not as a clone would make "clone this VM" fail for
   some VMs only.
2. **A snapshot's name cannot contain its volume's name.** The PowerVault
   scheme this was ported from, `{volume}-s-{snapname}`, needs up to 24 bytes
   for the volume alone. So a snapshot is named after a short key of its
   volume instead (below).

Names use only `A-Z a-z 0-9 _ -`. The MSA's own rules exclude a different set
of characters for volumes, snapshots and hosts; keeping to this set satisfies
all three. There is **no dot** in any name: the MSA's `map` and `unmap` read
`<name>.*` as a host and `<name>.*.*` as a host group, so a dot inside a name
is ambiguous to the very commands that act on it.

## The storage prefix

Every volume this plugin creates is named `pve-{storage}-…`:

- **`pve`** is the name prefix. It is `pve` unless the storage sets
  `hpe-name-prefix`, which exists for one case: two Proxmox clusters attached
  to one array that both call a storage `msa1`. The namespace is otherwise the
  storage id, and they would share every volume name. It can only be chosen
  when the storage is created; changing it later would leave the plugin unable
  to find any volume it had already made, so `pvesm set` refuses it. With
  `hpe-name-prefix lab`, VM 100's first disk is `lab-msa1-100-d0`.
- **`{storage}`** is the storage id, **cut to its first 6 characters**, with
  every character outside `A-Z a-z 0-9 _` turned into `_` — hyphens included.

Six characters is what leaves room for the worst case: the largest VMID PVE
allows (nine digits) and a two-digit disk number, `pve-abcdef-999999999-d99`,
is exactly 24 bytes. A name prefix longer than `pve` leaves less, and
`pvesm add` refuses a combination of prefix and storage id whose names would
not fit.

| Storage id | Prefix in names |
|---|---|
| `msa1` | `pve-msa1-` |
| `msa1234` | `pve-msa123-` |
| `msa-1` | `pve-msa_1-` |
| `msa.1` | `pve-msa_1-` |

The hyphen becomes `_` so that one storage's prefix can never be the start of
another's: `ms` and `ms-a` would otherwise give `pve-ms-` and `pve-ms-a-`, and
storage `ms` would claim the other's volumes.

**That folding is lossy, and the plugin refuses the consequence.** `msa-1`
and `msa.1` both become `msa_1`; `msa1234` and `msa1235` both become
`msa123`. Two such storages on one array would share every volume name: each
would list the other's disks, and deleting a disk from one would delete it
from the other, with the ownership gate passing for both. There is no room in
24 bytes to fix that inside the name, so `pvesm add` refuses a storage whose
prefix matches an existing `hpemsa` storage's, naming the other storage. The
id is still free to change at that moment; a storage that already holds
volumes is not.

## Volumes

| PVE volume | Array volume | Example (VM 100) |
|---|---|---|
| `vm-{vmid}-disk-{n}` | `pve-{storage}-{vmid}-d{n}` | `pve-msa1-100-d0` |
| `base-{vmid}-disk-{n}` (template) | `pve-{storage}-{vmid}-d{n}` | `pve-msa1-100-d0` |
| `vm-{vmid}-cloudinit` | `pve-{storage}-{vmid}-ci` | `pve-msa1-100-ci` |
| `vm-{vmid}-efidisk{n}` | `pve-{storage}-{vmid}-e{n}` | `pve-msa1-100-e0` |
| `vm-{vmid}-tpmstate{n}` | `pve-{storage}-{vmid}-t{n}` | `pve-msa1-100-t0` |
| `vm-{vmid}-efi-enroll` | `pve-{storage}-{vmid}-ee` | `pve-msa1-100-ee` |
| `vm-{vmid}-fleece-{n}` | `pve-{storage}-{vmid}-f{n}` | `pve-msa1-100-f0` |
| `vm-{vmid}-state-{snap}` (RAM state) | `pve-{storage}-{vmid}-st-{snap or digest}` | `pve-msa1-100-st-before` |

A container's root disk is a `vm-{vmid}-disk-{n}` like any other.
`cloudinit`, `efi-enroll`, `fleece` and `state` are names PVE constructs
itself and hands to the plugin; each has a short form here, because PVE's
spelling does not fit. Each decodes back to the name PVE gave, except a RAM
state name that had to be replaced by a digest (below).

Numbers are decoded in their canonical spelling only. `pve-msa1-0100-d0` and
`pve-msa1-100-d00` are not names this plugin wrote, and they are not treated
as VM 100's disk 0: a hand-made volume that decoded as a second copy of a real
disk would pass the ownership gate, and freeing it would free the real one.

**A template keeps its volume's name.** `base-100-disk-0` and `vm-100-disk-0`
are the same array volume; what makes it a template is the marker snapshot
below, never the name. Nothing decides "template or not" by reading a name.

**A RAM state name either fits as it is or is replaced by a digest.** The
room left for the snapshot name is 15 − (characters of the storage id used)
− (digits of the VMID): 8 for storage `msa1` and VM 100. A snapshot name that
is *shorter* than that and needs no character changed is used as it is:
`vm-100-state-before` is `pve-msa1-100-st-before`. Any other name is replaced
by a hex digest of it that fills the room exactly: `before-upgrade` gives
`pve-msa1-100-st-5b6aec9e` and `before-update` gives
`pve-msa1-100-st-16a5095e`.

Cutting long names short is what this replaces, and it was not safe: PVE
dictates a RAM state volume's name, and the plugin reclaims one it finds
already on the array as the leftover of a failed attempt. Two snapshots whose
names were cut to the same text would have shared one volume, and taking the
second would have deleted the first one's RAM state. The two forms are kept
apart by length — a name used as it is is always shorter than the room, a
digest always fills it — so a digest can never equal a name. The digest has
fewer digits when the storage id and VMID are long, and with a 6-character
storage id and a 9-digit VMID no room is left at all: a snapshot that
includes RAM is then refused.

And only an exact name is ever reclaimed. A short digest can still collide,
and an existing volume under a digest name cannot be proved to be this
snapshot's leftover, so allocating over it is refused rather than deleting
it ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) has the message).

## Snapshots and the template marker

| PVE object | Array object | Example |
|---|---|---|
| Snapshot `{snap}` of a volume | snapshot `{tag}{key}-{snap}` | `7up7fdo6-before` |
| Template marker | snapshot `{tag}{key}_b` | `7up7fdo6_b` |

The examples are for `pve-msa1-100-d0`.

- **`{tag}`** is 2 base32 characters derived from the storage's prefix
  (`pve-msa1-` gives `7u`). It is the same for every snapshot of the storage.
- **`{key}`** is 6 base32 characters derived from the volume's full name
  (`pve-msa1-100-d0` gives `p7fdo6`; `pve-msa1-100-d1` gives `y4am4l`).
- **`{snap}`** is the PVE snapshot name, up to 15 characters. A longer name is
  cut to 15: `a-very-long-snapshot-name-2026` becomes `a-very-long-sna`. The
  cut is deterministic, so every later lookup, delete and rollback finds it
  again. Two snapshots of one disk that agree in their first 15 characters
  cannot both exist: the second is refused because the name is taken, never
  created over the first.
- A name the array would **change** rather than shorten is refused instead,
  with the name that would be used: `trailing-` would be stored as `trailing`,
  and then listed under a name the VM configuration does not have.

A key is one-way: the snapshot's name no longer says which volume it belongs
to. **The array does.** `show snapshots` reports `volume-parent`, "the name of
the volume of which the snapshot was taken" (snapshots basetype), and the
plugin proves the pair by recomputing the name from it
(`snapshot_belongs_to`). Only a name that recomputes exactly is accepted — not
another volume whose key happens to match, and not a name of the right shape
that someone typed by hand.

`volume-parent` is read only from `show snapshots`. The same field name in a
`show volumes` row is the parent's **serial number**, not its name, and
reading it there would refuse every snapshot delete.

The tag is what lets the name-only ownership gate refuse another storage's
snapshots without asking the array. It is 10 bits, enough for that and not
enough to authorise a delete on its own, so every path that deletes a
snapshot also asks the array for its parent and proves it. A key collision
between two volumes of one storage (30 bits) produces a refusal when the
second snapshot is created, never a snapshot of the wrong volume.

## Linked clones

A linked clone is a snapshot of the template marker, given a volume-shaped
name:

| PVE volume | Array object |
|---|---|
| `base-100-disk-0/vm-101-disk-0` | `pve-msa1-101-d0`, a snapshot of `7up7fdo6_b` |

`parse_volname` returns the leaf, `vm-101-disk-0`, as the volume name, as
PVE's RBD plugin does: PVE builds the target's name from it when a disk moves
to a storage of another type. A linked clone has snapshots of its own like any
volume (`7ughe477-before` for `pve-msa1-101-d0`).

Linked clones count against the MSA's snapshot licence: 64 in total without
HPE's Advanced Data Services licence.

## Temporary clones

To read a snapshot through a block device (exporting a snapshot, for
example) the plugin creates a short-lived clone of it:

| Object | Name | Example |
|---|---|---|
| Temporary clone | `{volume}-t{token}` | `pve-msa1-100-d0-t2345123` |

The token is what is left of a process-and-time value after the name is cut to
24 bytes; it only has to tell concurrent attempts apart. With a 6-character
storage id and a VMID of 7 digits or more there is no room left for it, and
reading a snapshot of that VM through a device is refused.

`-t` is also how a TPM state disk ends (`pve-msa1-100-t0`), so the two shapes
are told apart carefully: a name is first decoded whole, and only if that
fails is it split at the **last** `-t`, and what stands in front of it must
decode as one of this storage's volumes. `pve-msa1-100-t0` is a TPM disk;
`pve-msa1-100-t0-t2345123` is a temporary clone of one. The temporary-clone
reaper acts only on clones recorded in the plugin's own state file, and only
on a recorded name that has the temporary-clone shape.

## Hosts

| PVE object | Array object | Example |
|---|---|---|
| Node (`hpe-host-mode per-node`) | host `pve-{cluster}-{node}` | `pve-pve-node1` |
| Cluster (`hpe-host-mode shared`) | one host `pve-{cluster}-shared` | `pve-pve-shared` |

`{cluster}` is `hpe-cluster-name`, `pve` by default. A host name may have 32
bytes, so the cluster and node parts are each cut to 13 characters, and dots
become `_`. Shared mode makes a single host object holding every node's
initiators; it is not a host group.

An initiator belongs to one host object only. If a node's initiator is
already attached to a host the operator created, creating `pve-pve-node1`
fails, and the message says so; the plugin does not move the initiator or
change that host. A host that is already in a host group stays there, and the
plugin maps through the group, because a host in a group cannot be mapped any
other way.

## What the plugin never touches

The ownership gate for every list, delete and cleanup path is
`is_pve_managed_volume($name, $storeid)`, always called with the storage id.
Without it the check would prove only that a name looks like some PVE
storage's, which does not authorise deleting it.

| Name | For storage `msa1` |
|---|---|
| `pve-msa1-100-d0` | ours |
| `pve-msa1-100-t0` | ours (TPM disk) |
| `pve-msa1-100-d0-t2345123` | ours (temporary clone) |
| `7up7fdo6-before` | ours by its tag; deleted only after `volume-parent` proves it |
| `pve-msa2-100-d0` | another storage's |
| `pve-msa1-0100-d0` | not a name this plugin writes |
| `pve-msa1-100-disk0` | not this family's shape |
| `production-lun-7` | not ours |

Anything that is not ours is never read into PVE, renamed, unmapped or
deleted. Pools, host groups and hosts the operator made are left as they are.
