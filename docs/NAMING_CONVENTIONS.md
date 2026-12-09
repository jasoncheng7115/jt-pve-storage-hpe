# Naming Conventions

繁體中文：[NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)

Every section up to "What the plugin never touches" describes the MSA
(`hpemsa`), implemented in `HPE::MSA::Naming`, which extends
`HPE::Common::Naming`. `t/01-naming.t` covers the round trips; `t/13-hostile.t`
attacks the ownership gate. Every example in those sections was produced by
that code, for a storage called `msa1` unless it says otherwise.

HPE Nimble / Alletra 5000/6000 (`hpenimble`) names its objects differently,
for reasons of its own: see [the last section](#hpe-nimble--alletra-50006000).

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

## HPE Nimble / Alletra 5000/6000

Implemented in `HPE::Nimble::Naming`, which extends `HPE::Common::Naming`.
`t/21-nimble-naming.t` covers it, with about 35 names built to break it and
16,000 random ones. Every example below was produced by that code, for a
storage called `nimble1` unless it says otherwise. The name rules come from
HPE's NimbleOS REST API Reference and are NOT VERIFIED on an array.

### What NimbleOS allows, and what that changes

| Object | NimbleOS rule |
|---|---|
| Volume, snapshot | at most **215** characters: letters, digits, `-`, `:` and `.`; must not start with `-`, `:` or `.` |
| Initiator group | at most **64** characters, the same set, the first an alphanumeric |

Two differences from the MSA decide everything else:

1. **There is room.** 215 characters hold any name PVE can produce, so
   nothing is shortened or replaced by a digest. The MSA's RAM-state digest,
   its 15-character snapshot names and its 6-character storage ids do not
   exist here. Shortening is what lost a snapshot's RAM state on the MSA
   (two names cut to the same text, and the second reclaimed the first's
   volume); with names kept whole that premise cannot arise. A name that would
   not fit is refused, never cut.
2. **There is no underscore.** Common's naming turns every character the array
   refuses into `_` and collapses runs of it. Both are wrong here: `_` is
   itself refused, and collapsing is not one-to-one (`a__b` and `a_b` would
   become one name, so two PVE snapshots would share one array snapshot).
   This family uses `.` instead, and never collapses.

`:` is never generated. A multi-tenant group may use it to separate a folder
from a name; that is a guess, so the character is simply avoided.

### The storage prefix

Every volume is named `pve-{storage}-…`, where `pve` is `hpe-name-prefix`
(as on the MSA) and `{storage}` is the storage id with `-`, `_` and `.` all
turned into `.`, up to 64 characters:

| Storage id | Prefix in names |
|---|---|
| `nimble1` | `pve-nimble1-` |
| `nim_a` | `pve-nim.a-` |
| `ms` | `pve-ms-` |
| `ms-a`, `ms_a`, `ms.a` | `pve-ms.a-` (the same) |

`-` is the field separator, so it cannot appear inside the storage field;
folding it to `.` keeps `ms` and `ms-a` apart (`pve-ms-` is not the start of
`pve-ms.a-`). The folding still maps `ms-a`, `ms_a` and `ms.a` onto one
prefix, and `pvesm add` refuses the second such storage, naming the first, as
it does on the MSA. The check compares against every storage of either type,
so an `hpemsa` storage `msa1234` (prefix `pve-msa123-`) and an `hpenimble`
storage `msa123` (also `pve-msa123-`) are refused as a pair even if they live
on different arrays.

With `hpe-name-prefix lab`, VM 100's first disk is `lab-nimble1-100-disk0`.

### Volumes

| PVE volume | Array volume | Example (VM 100) |
|---|---|---|
| `vm-{vmid}-disk-{n}` | `pve-{storage}-{vmid}-disk{n}` | `pve-nimble1-100-disk0` |
| `base-{vmid}-disk-{n}` (template) | `pve-{storage}-{vmid}-disk{n}` | `pve-nimble1-100-disk0` |
| `vm-{vmid}-cloudinit` | `pve-{storage}-{vmid}-cloudinit` | `pve-nimble1-100-cloudinit` |
| `vm-{vmid}-efidisk{n}` | `pve-{storage}-{vmid}-efidisk{n}` | `pve-nimble1-100-efidisk0` |
| `vm-{vmid}-tpmstate{n}` | `pve-{storage}-{vmid}-tpmstate{n}` | `pve-nimble1-100-tpmstate0` |
| `vm-{vmid}-efi-enroll` | `pve-{storage}-{vmid}-efienroll` | `pve-nimble1-100-efienroll` |
| `vm-{vmid}-fleece-{n}` | `pve-{storage}-{vmid}-fleece{n}` | `pve-nimble1-100-fleece0` |
| `vm-{vmid}-state-{snap}` (RAM state) | `pve-{storage}-{vmid}-state-{E(snap)}` | `pve-nimble1-100-state-before.up` (snapshot `before_up`) |

As on the MSA, a template keeps its volume's name, numbers are accepted only
in their canonical spelling (`pve-nimble1-0100-disk0` is not VM 100's disk),
and nothing decides "template or not" by reading a name.

### Snapshot names: `E`, and why only PVE's alphabet

A PVE snapshot name goes into an array name through one encoding, `E`: `_`
becomes `.`, every other character stays. `before_up` is `before.up`.

`E` accepts only what PVE itself allows in a snapshot name: a letter, then
letters, digits, `-` and `_`. PVE's names never contain `.`, so `E` is
one-to-one: `before.up` can only have come from `before_up`, and decodes back
to it. Anything outside that alphabet is **refused, not substituted**:
`before.up`, `_x`, `1abc` and `a b` are all refused with `The snapshot name
'...' cannot be stored on this array`. A substitution is how two names meet;
refusing keeps the encoding exact, and none of these can come from PVE.

The first character must be a letter for a second reason: without it,
`{volume}.pve-snap-.` would decode as a snapshot called `_`, which no PVE
could have made, and pass the ownership gate. It is not a name of ours.

Names are case-sensitive here (`Before_Up` and `before_up` are two
snapshots). Whether the array treats them as one is not documented (spec
13.9, question 18); if it does, the second create is refused as a duplicate,
never applied to the first.

### Snapshots and the template marker

| PVE object | Array object | Example |
|---|---|---|
| Snapshot `{snap}` of a volume | snapshot `{volume}.pve-snap-{E(snap)}` | `pve-nimble1-100-disk0.pve-snap-before.up` |
| Template marker | snapshot `{volume}.pve-base` | `pve-nimble1-100-disk0.pve-base` |

Unlike the MSA's, a snapshot's name carries its volume's whole name.

**Why snapshots exist only on volumes of a fixed kind.** `E` turns a PVE
snapshot called `x_pve-snap-y` into `x.pve-snap-y`, which contains the
snapshot infix `.pve-snap-` itself, and a RAM-state volume of that snapshot
contains it too. Common's decoder takes the last infix, and would cut such a
name in the wrong place. This family solves it by structure rather than by
choosing a rarer infix:

- Only a volume of a **fixed kind** — `disk`, `cloudinit`, `efidisk`,
  `tpmstate`, `efienroll`, `fleece` — can have a snapshot, a template marker
  or a temporary clone. Those are the kinds PVE snapshots; a RAM-state volume
  is never snapshotted, and the encoder refuses one
  (`'pve-nimble1-100-state-before.up' is not a disk volume this plugin
  names, so it cannot have a snapshot on this family`).
- A fixed-kind name contains no `.pve-snap-` (its only dots are in the
  storage field, which has no `-`), so in `{volume}.pve-snap-{E(s)}` the
  infix is always the first one. The decoder matches the volume's grammar and
  expects the infix straight after it; it never searches.
- A state volume's free text follows `-state-` directly after the VMID, where
  a snapshot has a fixed kind word.

So each of these decodes one way only:

| Array name | Decodes as |
|---|---|
| `pve-nimble1-100-disk0.pve-snap-x.pve-snap-y` | snapshot `x_pve-snap-y` of `pve-nimble1-100-disk0` |
| `pve-nimble1-100-state-x.pve-snap-y` | the RAM-state volume of snapshot `x_pve-snap-y` |
| `pve-nimble1-100-state-x.pve-snap-y.pve-snap-z` | the RAM-state volume of snapshot `x_pve-snap-y_pve-snap-z` |

**The name is not the only proof of ownership.** NimbleOS lists snapshots per
volume, by the volume's id. The plugin always asks through the volume the name
points at, and keeps only rows whose `vol_id` is that volume's; a snapshot is
deleted only when the name and the array's `vol_id` agree.

### Linked clones and temporary clones

| PVE object | Array object | Example |
|---|---|---|
| `base-100-disk-0/vm-101-disk-0` | a NimbleOS clone of the template marker | `pve-nimble1-101-disk0`, cloned from `pve-nimble1-100-disk0.pve-base` |
| Temporary clone (reading a snapshot through a device) | `{volume}-tmpsnap-{token}` | `pve-nimble1-100-disk0-tmpsnap-k3x9q2` |

A NimbleOS clone is a volume made from a snapshot, and its name is an
ordinary volume name. Whether a volume is a linked clone is read from the
array's row for it (`base_snap_name` names this storage's template marker,
and `parent_vol_name` the template), never from the name. The token of a
temporary clone is alphanumeric, chosen per attempt (`k3x9q2` above is an
example); there is room for it at any VMID.

### Initiator groups

| PVE object | Array object | Example |
|---|---|---|
| Node (`hpe-host-mode per-node`) | initiator group `pve-{cluster}-{node}` | `pve-pve-node1` |
| Cluster (`hpe-host-mode shared`) | one initiator group `pve-{cluster}-shared` | `pve-pve-shared` |

The leading `pve` here is fixed; `hpe-name-prefix` does not apply.
`{cluster}` is `hpe-cluster-name` (default `pve`), with the same `.` folding,
cut to 20 characters: `production-cluster-east-2` gives
`pve-production-cluster-e-node1`. 20 is what the plugin's own listing of its
initiator groups uses, so the two must agree.

The node part is kept as it is while it fits in 64 characters (`node_1` gives
`pve-pve-node.1`). A node name that does not fit, or one that is literally
`shared` and would otherwise be the shared group's name, is replaced by `h`
and a hex digest that fills the 64 characters exactly:

| Node name | Initiator group |
|---|---|
| `node1` | `pve-pve-node1` |
| 55 × `n` | `pve-pve-nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn` |
| 56 × `n` | `pve-pve-h65ff2f08535b7194b4780661e10302d05df32f35801c6e93b2ca00b` |
| `shared` | `pve-pve-h244ea46996cbb9e9d9dd6aebccee881b68ebdd7295235f730c77bea` |

No exact name is that long, so the two forms cannot meet.

An initiator group the plugin did not create is never changed: it is used only
when it holds exactly this node's initiators and nothing else, in per-node
mode, for this storage's protocol ([TROUBLESHOOTING.md](TROUBLESHOOTING.md)
has the refusals).

### What the plugin never touches

The gate is the same: `is_pve_managed_volume($name, $storeid)`, with the
storage id, and every shape matched whole.

| Name | For storage `nimble1` |
|---|---|
| `pve-nimble1-100-disk0` | ours |
| `pve-nimble1-100-disk0.pve-snap-before.up` | ours; deleted only after the array's `vol_id` agrees |
| `pve-nimble1-100-disk0.pve-base` | ours (template marker) |
| `pve-nimble1-100-disk0-tmpsnap-k3x9q2` | ours (temporary clone) |
| `pve-nimble1-100-state-x.pve-snap-y` | ours (RAM state) |
| `pve-nimble2-100-disk0` | another storage's |
| `pve-nimble1-0100-disk0` | not a name this plugin writes |
| `pve-nimble1-100-d0` | not this family's shape |
| `pve-nimble1-100-disk0.pve-snap-.` | not a name this plugin writes |
| `production-lun-7` | not ours |

Pools, folders, performance policies, volume collections and initiator groups
the operator made are left as they are.
