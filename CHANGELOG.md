# Changelog

All notable changes to this project are documented here.
繁體中文版本：[CHANGELOG_zh-TW.md](CHANGELOG_zh-TW.md)

Versioning: the patch number increments per release and runs to .99 before
the minor number moves — 0.1.0, 0.1.1, … 0.1.99, then 0.2.0. Every 0.x
release is a prerelease; 1.0.0 is the on-hardware test pass.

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
