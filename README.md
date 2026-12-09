# jt-pve-storage-hpe

HPE MSA storage plugin for Proxmox VE.

**[繁體中文說明](README_zh-TW.md)**

> ## ⚠️ IN DEVELOPMENT — NOT USABLE YET
>
> **This is 0.3.0~beta1.** The host-side layer and the MSA client are in
> place; there is still no storage plugin, so the package registers no
> storage type. Nothing in it has run against an HPE
> MSA, and there is no simulator to run it against: everything array-facing
> will be written from HPE's published CLI Reference Guide and marked
> `NOT VERIFIED` until it has run on real hardware.
>
> When it does ship, a storage plugin runs as root, creates and deletes
> volumes on the array, and manipulates block devices on every node. Use a
> test cluster, a test array, and independent backups.

## Scope

The name covers HPE; the plugin covers **HPE MSA only**. The product line is
in the storage type, `hpemsa`, so another HPE product line could be added
later without changing what existing configurations say.

| Model | Generation | This project |
|---|---|---|
| MSA 2070 / 2072 | Gen7 | **primary target** |
| MSA 2060 / 2062 / 1060 | Gen6 | expected to work, not verified |
| MSA 2050 / 1050 and older | Gen5 and older | not supported |
| HPE Alletra, Nimble, 3PAR, Primera | — | out of scope (a different API entirely) |

| Data path | This project |
|---|---|
| Fibre Channel | supported (primary) |
| iSCSI | supported |
| SAS | **not implemented** |

One VM disk is one MSA volume. The array's own snapshots, rollback and copies
act on the unit an operator actually thinks about.

## Coexistence with jt-pve-storage-dellemc

HPE MSA and Dell PowerVault ME4/ME5 share a controller platform, and this
plugin is ported from the PowerVault family of
[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc).
The two packages are designed to be installed on the same node: every option
name, Perl module, state directory and multipath drop-in is distinct, and
neither package's removal touches the other's files.

## Project status

| Phase | Version | Content | State |
|---|---|---|---|
| 0 | 0.1.0 | Skeleton: Makefile, `debian/`, CI, README | **done** |
| 1 | 0.2.0 | Shared host-side layer, ported from jt-pve-storage-dellemc | **done** |
| 2 | 0.3.0 | `HPE::MSA::API`: sessions, commands, JSON, return codes | **done** |
| 3 | 0.4.0 | `hpemsa` plugin: volumes, mappings, snapshots, rollback, resize, clone, export/import | not started |
| 4 | 0.5.0 | MSA-specific limits: MSA-DP+ minimum size, snapshot retention, licence limits | not started |
| 5 | 0.6.0 | Documentation and documentation site | not started |
| 6 | 0.x | Real MSA output replaces the test fixtures | needs a read-only MSA account |
| 7 | 1.0.0 | Full run on a real MSA | needs hardware |

## Building

```bash
make test     # syntax + unit tests + the multipath-flush guard
make deb      # builds ../jt-pve-storage-hpe_<version>_all.deb
```

## Related projects

- [jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) — Dell EMC PowerStore, PowerVault ME, PowerFlex, Unity XT
- [jt-pve-storage-netapp](https://github.com/jasoncheng7115/jt-pve-storage-netapp) — NetApp ONTAP
- [jt-pve-storage-purestorage](https://github.com/jasoncheng7115/jt-pve-storage-purestorage) — Pure Storage FlashArray
- [jt-pve-storage-synology](https://github.com/jasoncheng7115/jt-pve-storage-synology) — Synology
- [jt-pve-storage-qnap](https://github.com/jasoncheng7115/jt-pve-storage-qnap) — QNAP

## Disclaimer

HPE and MSA are trademarks of Hewlett Packard Enterprise. This project is not
affiliated with or endorsed by Hewlett Packard Enterprise.

This software is provided "as is", without warranty of any kind. See
[LICENSE](LICENSE) (MIT).
