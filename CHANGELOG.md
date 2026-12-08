# Changelog

All notable changes to this project are documented here.
繁體中文版本：[CHANGELOG_zh-TW.md](CHANGELOG_zh-TW.md)

Versioning: the patch number increments per release and runs to .99 before
the minor number moves — 0.1.0, 0.1.1, … 0.1.99, then 0.2.0. Every 0.x
release is a prerelease; 1.0.0 is the on-hardware test pass.

## [0.1.0~beta1] - 2026-12-08

### Added
- Project skeleton: Makefile, Debian packaging, CI workflows, README.
- No storage plugin is installed yet. The package registers no storage
  type, and its install script changes nothing on the node.
- `t/00-packaging.t`: `make uninstall` and the package's maintainer scripts
  may only touch this package's own files and state directories. This
  project is ported from jt-pve-storage-dellemc, which is likely installed on
  the same node, and a copied line there would remove it.
