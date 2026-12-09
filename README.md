# jt-pve-storage-hpe

HPE MSA storage plugin for Proxmox VE.

**[繁體中文說明](README_zh-TW.md)**

> ## ⚠️ BETA — NEVER RUN ON AN HPE MSA
>
> **This is 0.7.0~beta1.** Since 0.4.0, installing
> it registers the `hpemsa` storage type on the node. Nothing in it has run
> against an HPE MSA, and there is no simulator to run it against: everything
> array-facing is written from HPE's published CLI Reference Guide, tested
> against a fake MSA (`t/fake/msa.py`) that refuses what the guide says the
> array refuses, and marked `NOT VERIFIED` until it has run on real hardware.
>
> The plugin runs as root, creates and deletes volumes on the array, and
> manipulates block devices on every node. Use a test cluster, a test array,
> and independent backups.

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
| 3 | 0.4.0 | `hpemsa` plugin: volumes, mappings, snapshots, rollback, resize, clone, export/import | **done** (against the fake MSA) |
| 4 | 0.5.0 | MSA-specific limits: MSA-DP+ minimum size, snapshot retention, licence limits | **done** (against the fake MSA) |
| 5 | 0.6.0 | Documentation and documentation site | **done** |
| 6 | 0.x | Real MSA output replaces the test fixtures | needs a read-only MSA account |
| 7 | 1.0.0 | Full run on a real MSA | needs hardware |

## Trying it

Only on a test cluster with a test array. Install the package on **every**
node, then:

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username manage --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --msa-pool A \
    --content images
```

- **Keep the storage id to 6 characters.** Every name this plugin creates on
  the array fits in 24 bytes, the MSA 2070's limit for a snapshot name (a
  linked clone is created as a snapshot), so only the first 6 characters of
  the storage id go into a volume name: `msa1234` makes `pve-msa123-100-d0`.
  A second storage whose id shortens to the same 6 characters is refused when
  it is added, because the two would own each other's volumes.
- `hpe-portal` lists both controllers' management addresses: the MSA has no
  floating management address.
- `msa-pool` is required and cannot be changed later: it is part of what the
  storage is.
- `hpe-protocol` is `iscsi` or `fc`. SAS is not implemented.
- `msa-snapshot-retention` (default `never-delete`) is given to every new
  volume, so the array never deletes a snapshot PVE still lists when the
  pool's snapshot space runs out.
- **On an MSA-DP+ pool every volume is at least 8 GiB**, HPE's minimum
  there. PVE's EFI disk (528 KiB), TPM state and cloud-init disks (4 MiB)
  are created at 8 GiB, and the task log says so. The pool is virtual, so
  the difference takes no physical space until it is written.
- When a snapshot is refused and the array's own count says the snapshot
  licence is full (64 without HPE MSA Advanced Data Services, a linked clone
  among them), the error says so. `pvestatd`'s log warns when the array
  holds 90% of its 1024 volumes.
- `msa-volume-group`, `msa-tier-affinity` and `msa-lun-id-base` are
  optional. The options shared with the related projects (`hpe-host-mode`,
  `hpe-cluster-name`, the timeouts) behave as in jt-pve-storage-dellemc.
  Every option is in [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

**Never run `multipath -F`** (capital F) on a node: it flushes every unused
multipath map, including other vendors' storage. Flush one map at a time
with `multipath -f /dev/mapper/<wwid>`.

## Documentation

| Document | For |
|---|---|
| [QUICKSTART](docs/QUICKSTART.md) | Install and add a first storage |
| [CONFIGURATION](docs/CONFIGURATION.md) | Every option, its default and why it exists |
| [TROUBLESHOOTING](docs/TROUBLESHOOTING.md) | Keyed by the message you see |
| [FIRST_RUN](docs/FIRST_RUN.md) | For the first person to run it on a real MSA |
| [TESTING](docs/TESTING.md) | What is tested, and what is not verified |
| [RELEASE_TESTING](docs/RELEASE_TESTING.md) | The stages every release goes through |
| [ARCHITECTURE](docs/ARCHITECTURE.md) | How the layers fit, and the rules they keep |
| [NAMING_CONVENTIONS](docs/NAMING_CONVENTIONS.md) | What every name on the array means |

The same set is on the [documentation site](https://jasoncheng7115.github.io/jt-pve-storage-hpe/).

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
