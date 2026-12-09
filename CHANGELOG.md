# Changelog

All notable changes to this project are documented here.
繁體中文版本：[CHANGELOG_zh-TW.md](CHANGELOG_zh-TW.md)

Versioning: the patch number increments per release and runs to .99 before
the minor number moves — 0.1.0, 0.1.1, … 0.1.99, then 0.2.0. Every 0.x
release is a prerelease; 1.0.0 is the on-hardware test pass.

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
