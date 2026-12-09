# Changelog

All notable changes to this project are documented here.
繁體中文版本：[CHANGELOG_zh-TW.md](CHANGELOG_zh-TW.md)

Versioning: the patch number increments per release and runs to .99 before
the minor number moves — 0.1.0, 0.1.1, … 0.1.99, then 0.2.0. Every 0.x
release is a prerelease; 1.0.0 is the on-hardware test pass.

## [0.8.0~beta1] - 2026-12-09

### Added
- **`hpenimble`, a storage type for HPE Nimble Storage and HPE Alletra
  5000/6000** (NimbleOS REST API), over iSCSI or Fibre Channel. Never run on
  a Nimble. iSCSI needs the group's Group Scoped Target; the plugin refuses
  to activate without it and never changes a group setting.
  - Delete and rollback: NimbleOS acts only on an offline volume. The
    plugin removes every mapping, waits for the array's own connection
    count to read 0 (a count it cannot read refuses), and takes the volume
    offline without force. A refused delete or restore sets it back online
    and says which state it is in.
  - A clone is created without its parent's mappings and checked for any; a
    clone that still carries one is deleted again, not handed out.
  - A snapshot is created never to expire, so a group that auto-deletes
    unmanaged snapshots does not delete PVE's.
  - Options `nimble-pool`, `nimble-folder`, `nimble-perfpolicy`,
    `nimble-subnet`; see docs/CONFIGURATION.md.

### Changed
- The shared `hpe-*` option descriptions are true for both families.
- postinst's stale-device report recognises Nimble maps, and no longer
  counts another vendor's failed paths into the HPE map above them.

### Fixed
- The test suite could write into `/etc/pve/priv/storage`, the cluster file
  system: the path was hard-coded, and a test of this release wrote one host
  file there before it was caught and removed. Every path into that
  directory now goes through one function that the suite redirects, every
  test file sets the redirection, and `t/11` fails on a literal path or a
  test without it.

## [0.7.0~beta1] - 2026-12-09

Groundwork for a second family: HPE Nimble Storage and HPE Alletra
5000/6000 (NimbleOS REST API). There is no Nimble storage type in this
release; nothing loads the new modules until the plugin works.

### Added
- `HPE::Nimble::API`: token login and logout, every write sent once (with
  one fresh login and one resend on 401), refusals recognised by the
  array's own codes, 202 jobs that succeed only when their result says so,
  and lookups that tell "absent" from "could not ask".
- `HPE::Nimble::Naming`: Nimble names have no underscore, so `_` is written
  as `.`; the encoding is one-to-one and every name decodes one way.
- `t/fake/nimble.py`, a fake Nimble over HTTPS that refuses what HPE's REST
  API Reference says the array refuses, and the tests that drive the client
  against it.

### Changed
- The device gate is a (vendor, product) pair per family. A storage gates
  on its own family's pair; a cleanup that names no family accepts any
  family's whole pair, never a vendor of one with the product of another.

### Fixed
- A response body that is not JSON put a Perl file and line number into the
  message. Reported to jt-pve-storage-dellemc, which has the same code.

## [0.6.1~beta1] - 2026-12-09

### Fixed
- An iSCSI port the array reported only by number as Error (2), Not Present
  (3) or Disconnected (6), or with a Fault health (2), was offered to the
  login loop as usable: the text field was read first and the number then
  compared as if it were text. Both fields are read now, and either one
  saying unusable is enough (HPE CLI Reference, port basetype).

## [0.6.0~beta1] - 2026-12-09

### Fixed
- **A snapshot with RAM could delete an earlier snapshot's RAM state.** The
  volume holding a snapshot's RAM state is named after the snapshot, and the
  name was truncated to fit 24 bytes: with a 6-character storage id,
  `before-upgrade` and `before-update` were one array volume. Allocating it,
  the plugin took the existing volume for the leftover of a failed attempt
  and deleted it, so a rollback to the first snapshot would have resumed the
  guest from the second one's memory. A snapshot name that does not fit is
  now replaced by a digest that fills the space exactly, which no unshortened
  name can equal, and an existing volume is reclaimed only under an
  unshortened name; under a digest it is refused, never deleted. Code that
  came over from jt-pve-storage-dellemc; reported to it.
- Snapshot rows whose `object-name` is `snapshot` rather than `snapshots` were
  ignored. HPE documents `object-name` only by example, and it is not always
  the basetype; ignoring the rows would have hidden every snapshot from PVE.
- A refused snapshot no longer carries a licence explanation guessed from the
  array's wording; the one from the array's own count (0.5.0) remains.
- The "no room in the pool" hint no longer suggests changing `msa-pool`, which
  cannot be changed, and the prefix-collision message names the shortening
  of the storage id as well as punctuation.

### Added
- The documentation: QUICKSTART, CONFIGURATION, TROUBLESHOOTING, FIRST_RUN,
  TESTING, RELEASE_TESTING, ARCHITECTURE and NAMING_CONVENTIONS, each in
  English and Traditional Chinese. TESTING lists every field the code reads
  from the array and what is not verified; FIRST_RUN is for the first person
  to run this on a real MSA.
- `t/16-docs.t`: every option documented in both languages and no option
  documented that does not exist, both languages linked to each other, the
  field table complete in both, SAS never called merely unverified, every
  link on the site resolving. Shown to fail on five seeded defects.
- The documentation site links every document, with an og:image
  (`docs/og-image.png`, from `docs/scripts/gen_og_image.py`).

## [0.5.0~beta1] - 2026-12-09

### Added
- **MSA-DP+ minimum volume size.** HPE: "For an MSA-DP+ disk group, the
  minimum volume size is 8GiB." PVE's EFI disk (540672 bytes), TPM state and
  cloud-init disks (4 MiB) are all below it and all already aligned to the
  4 MiB granularity, so a check of the granularity alone passes them. The
  plugin asks `show disk-groups pool <pool>` whether the pool holds an
  MSA-DP+ group, on the allocation path only, remembered for five minutes,
  and raises a smaller volume to 8 GiB with a line in the task log. When the
  array cannot be asked, the minimum is applied anyway. HPE does not say
  whether the array refuses a smaller volume or raises it; the fake MSA
  refuses. NOT VERIFIED.
- **The snapshot licence.** When a snapshot is refused, the plugin asks
  `show license`, and names the licence only when the array's own count of
  snapshots in use has reached the licensed maximum. It is never inferred
  from the wording of the refusal. NOT VERIFIED.
- **1024 volumes per system.** `status()` sums the `volumes` count of every
  pool from the `show pools` listing it already reads, and warns once at 90%.
  No command is added to the poll.
- `create volume` carries `usage-type virtualization` (informational; in
  both the 2070 and 2060 guides).
- `t/20-msa-limits.t`: each limit through the real plugin, client and HTTPS
  transport against the fake MSA, which now has a RAID6 pool A and an
  MSA-DP+ pool B, enforces a snapshot licence and reports per-pool volume
  counts. It was shown to fail when five defects were put back.

### Fixed
- A test run by hand with `prove -Ilib t/`, rather than through `make unit`,
  wrote into the node's own `/var/lib/pve-storage-hpe` and
  `/var/run/pve-storage-hpe`: `t/06-blockbase.t` left a WWID record there
  that an installed plugin would read. Every test file now falls back to a
  temporary directory before it loads anything, and `t/11-imports.t` fails
  on one that does not.

## [0.4.0~beta1] - 2026-12-09

### Added
- The `hpemsa` storage plugin, ported from jt-pve-storage-dellemc's PowerVault
  ME plugin. **Installing this version registers a storage type.** Nothing in
  it has run against an HPE MSA.
- Options `msa-pool` (required, fixed once the storage exists),
  `msa-volume-group`, `msa-tier-affinity`, `msa-snapshot-retention` (default
  `never-delete`) and `msa-lun-id-base`.
- `t/19-msa-lifecycle.t`: a VM's whole life (disk, snapshot, resize, rollback,
  template, linked clone, snapshot read by vzdump, mapping, delete) driven
  through the real plugin, client and HTTPS transport against the fake MSA.
  It was shown to fail when four defects were put back.
- `t/15-pve-contract.t` registers this plugin beside every third-party
  storage plugin installed on the node, jt-pve-storage-dellemc's included,
  and builds PVE's storage schema with all of them in it: a duplicate option
  name there stops every storage on the node.
- `t/10-msa-plugin.t`, `t/13-hostile.t` and `t/14-parsing.t`, ported from
  dellemc for this family.

### How this plugin differs from the PowerVault ME one
- A PVE snapshot's array name does not carry its volume's name: the MSA 2070
  allows 24 bytes for a snapshot name. Which volume a snapshot belongs to is
  read from the array's `show snapshots` listing, and the name is recomputed
  from that answer before the snapshot is listed, purged with its volume or
  deleted. A snapshot an operator made by hand on a PVE disk is never listed
  to PVE and never deleted by this plugin.
- `volume-parent` is the parent's NAME in a `show snapshots` row and its
  SERIAL NUMBER in a `show volumes` row (HPE CLI Reference, two basetypes, one
  field name). Only the first is ever read; the fake MSA reports both the way
  HPE documents them, so reading the wrong one fails the tests.
- The multipath drop-in matches vendor `HP`/`HPE` and products MSA 1060, 2060,
  2062, 2070 and 2072 only; multipath-tools' built-in entry does not match a
  2062 or a 2072. NOT VERIFIED: the strings a real MSA sends.

### Fixed (found by the tests ported in this release; the same code is in jt-pve-storage-dellemc, which was told)
- **A corrupt temporary-clone record could release a real disk, unattended.**
  The background reaper accepted any name with this storage's prefix that
  contained the clone infix, `-t` on this family — which every TPM disk does,
  and every disk of a storage whose id starts with `t`. A temporary clone is
  now recognised only by its whole shape: a volume name, the infix, a token.
- Two storages on one array with one username shared one API client, and
  with it one storage's password, on every data-path call.
- A volume mapped to this node read as already mapped to every other node,
  so the others never got their mapping, and a live migration would have
  arrived at a node that cannot see the disk.
- A refused exact lookup, followed by a fallback listing that was not a
  volumes listing, read as "the volume is gone", and a delete was reported
  for a volume still on the array.
- Adding this node's initiator to its host counted as done when the array's
  refusal contained "already", which a refusal for an initiator that belongs
  to ANOTHER host may say too. The host is now read back.
- A mapping to a bare initiator was unmapped as `<initiator>.*`, a host that
  does not exist, and refused.
- A lost race between two allocations failed instead of moving on to the
  next disk id: the MSA says "already in use", and the name is now checked
  on the array after a refused create.
- `pve-msa1-0100-d0` and `pve-msa1-100-d00` passed the ownership gate as
  `vm-100-disk-0`.
- IPv6 iSCSI portals were cut apart at the first colon; text such as `N/A`
  was accepted as a portal address; an empty `target-id` hid a valid `iqn`;
  a WWID could be built from text containing hex letters; `1.2.3GB` parsed
  as a size.

### Changed
- Common: BlockBase reads a snapshot row through one overridable method,
  `_decode_snapshot_row`, at the three places it used to decode the name
  directly. The default is unchanged.

## [0.3.0~beta1] - 2026-12-09

### Added
- `HPE::MSA::API`, the MSA client, ported from jt-pve-storage-dellemc's
  PowerVault ME client and checked command by command against the HPE MSA
  2070/2072 CLI Reference Guide. Still no storage plugin is installed, so the
  package registers no storage type. Nothing in it has run against an MSA.
- `HPE::MSA::Naming`. Every name the plugin generates fits in 24 bytes, the
  MSA 2070's limit for a snapshot name; a linked clone is created as a
  snapshot, so volume names are held to it too. A snapshot is named after a
  key of its volume rather than the volume's whole name, and the volume it
  belongs to is proved from the array's own `volume-parent`.
- `t/fake/msa.py`: a fake MSA over HTTPS that refuses what HPE's guide says
  the array refuses — a logout without its session key, a bare host name
  where `<host>.*` belongs, an undocumented `type all`, an over-long name, a
  delete with a child snapshot, a rollback without `prompt yes`.
  `t/18-fake-msa.t` drives the real client against it, and was shown to fail
  when three of those defects were put back.

### Differences from the PowerVault ME client
- A command that changes something on the array is sent exactly once. Every
  MSA command is an HTTP GET, including `create`, `delete` and `expand`, and
  the transport retried a GET after a 5xx or a timeout. `expand volume size`
  takes the amount to add, so a retry after a lost response would have grown
  the volume twice.
- Return codes from -1000 to -1999 mean "completed with a warning" in HPE's
  guide. Such a command counts as successful only when `response-type` says
  Warning, Info or Success; an Error, or no `response-type`, is a failure.
- `create volume` always names the pool, which HPE's guide requires.
- `show volumes` never sends `type all`, which HPE's guide does not list.
- iSCSI addresses are read from the port's embedded `port-details`, where the
  `iscsi-port` basetype puts them.
- `map volume` is sent in the one documented order, the volume last.
- The volume names PVE builds for EFI key enrollment and backup fleecing have
  their own short forms (`-ee`, `-f<n>`) and are recognised again when listed.

## [0.2.0~beta1] - 2026-12-08

### Added
- The host-side layer, ported from jt-pve-storage-dellemc (commit
  `c39f785`): iSCSI and Fibre Channel login, SCSI device handling,
  dm-multipath, per-node WWID tracking, outage and capacity reporting, and
  the abstract block plugin. Still no storage plugin is installed, so the
  package registers no storage type.
- Options are named `hpe-*`, state lives in `/var/lib/pve-storage-hpe` and
  `/var/run/pve-storage-hpe`, and journal lines start with `hpe:`. Nothing
  collides with jt-pve-storage-dellemc on the same node;
  `t/17-coexistence.t` checks this against the installed package.
- The device gate recognises a disk as an MSA disk only when the vendor is
  HP or HPE **and** the product is an MSA 1060, 2060, 2062, 2070 or 2072. A
  vendor alone would also match other HP storage. Not verified against an
  MSA: if the real strings differ, the gate matches nothing, so cleanup of
  this plugin's devices stops and no other storage's devices are touched.

### Not offered
- `hpe-protocol` accepts `iscsi` and `fc` only. SAS is not implemented.
- The VM configuration backup that dellemc's PowerStore family writes beside
  each snapshot. An MSA without an extra licence holds 64 snapshots, and the
  feature costs one extra volume per snapshot.

## [0.1.0~beta1] - 2026-12-08

### Added
- Project skeleton: Makefile, Debian packaging, CI workflows, README.
- No storage plugin is installed yet. The package registers no storage
  type, and its install script changes nothing on the node.
- `t/00-packaging.t`: `make uninstall` and the package's maintainer scripts
  may only touch this package's own files and state directories. This
  project is ported from jt-pve-storage-dellemc, which is likely installed on
  the same node, and a copied line there would remove it.
