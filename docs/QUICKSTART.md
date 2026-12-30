# Quick Start

繁體中文：[QUICKSTART_zh-TW.md](QUICKSTART_zh-TW.md)

> **Read this first.** This is a beta, and nothing in it has run against an
> HPE MSA, a Nimble Storage or an Alletra 5000/6000. There is no simulator:
> everything array-facing is written from HPE's documentation and tested
> against a fake array that refuses what the documentation says the array
> refuses. Use a non-production cluster
> and a non-production array, keep independent backups, and read
> [TESTING.md](TESTING.md) before you begin — it lists what is `NOT VERIFIED`.

Sections 1 to 8 are for an HPE MSA (`hpemsa`). For HPE Nimble Storage or
Alletra 5000/6000 (`hpenimble`), install the package as in section 2, check
multipath as in section 3, then follow
[HPE Nimble / Alletra 5000/6000](#hpe-nimble--alletra-50006000) below.

## 1. Prerequisites

On every PVE node:

- Proxmox VE 9.1 or later
- HTTPS reachability to **both** controllers' management addresses
- For iSCSI: reachability to the array's iSCSI host ports. For Fibre Channel:
  HBAs zoned to the array's FC host ports
- `open-iscsi`, `multipath-tools`, `sg3-utils` and `psmisc`. The package
  depends on them, so `apt` installs whatever is missing

On the array:

- An MSA 2070 or 2072. The 2060, 2062 and 1060 are expected to work and are
  not verified; the 2050, 1050 and older are not supported
- A virtual pool (`A` or `B`) with space in it
- A management user with the **standard** role or higher (see below)
- For iSCSI: the iSCSI host ports configured with IP addresses. The plugin
  reads them from the array and logs in to them itself; nothing has to be set
  up with `iscsiadm` on the nodes
- For Fibre Channel: zoning in place

SAS is **not implemented**. `hpe-protocol` accepts `iscsi` and `fc` only, so a
SAS-attached MSA cannot be configured with this plugin.

### A dedicated account for the plugin

A management session on an MSA is a scarce slot that lives until its idle
timeout, 1800 seconds by default. The plugin logs out after itself, but a
process that is killed before it can do so leaves its session behind until
the array times it out. The timeout is set per user, so give the plugin an
account of its own with the shortest one the array accepts, and keep the
default for people:

```
create user roles standard interfaces wbi timeout 120 pveplugin
```

- **`roles standard`** can create volumes, snapshots, hosts and mappings. It
  cannot manage users, which the plugin never does.
- **`timeout 120`** is the minimum; the range is 120 to 43200 seconds.
- **Leave the account's language at English**, the default. The array answers
  in the account's language, and the plugin still recognises an expired
  session by its English text.
- **`interfaces wbi`** keeps the account off the CLI and SFTP. This is the
  form the PowerVault ME this plugin was ported from accepted for the same
  HTTPS API. On an MSA it is **NOT VERIFIED**: if the plugin's login is
  refused with this account and accepted with your own, compare the two
  accounts' interfaces first.
- **Leave the password off the command line**, and the CLI prompts for it.
  The MSA CLI does not use shell quoting: `password 'secret'` makes the quotes
  part of the password. The password may not contain a space or any of
  `" ' , < > \`.

`show sessions` then names the plugin's sessions by this user, apart from a
person's.

## 2. Install on every node

Take the `.deb` from the
[release page](https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases)
— that is the build the release was tested with — and verify it before
installing. The latest release:

```bash
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/jt-pve-storage-hpe_all.deb
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing      # must say OK
apt install ./jt-pve-storage-hpe_all.deb
```

`latest` always points at the newest release. `jt-pve-storage-hpe_all.deb`
is the same file as the one named with its version, and `SHA256SUMS` lists
both. For a particular version, replace `latest/download` with
`download/<tag>`, for example `download/v0.9.3-beta1`.

The versioned file name spells the version with a dot
(`..._0.9.3.beta1-1_all.deb`) because GitHub will not serve an asset name
containing `~`. The version inside the package is unchanged, and
`SHA256SUMS` names the file as served.

Use `apt install ./file.deb` rather than `dpkg -i`: `dpkg -i` does not install
dependencies, and a missing binary surfaces much later as a failure inside the
plugin.

Install it on **every** node. A node without the package answers
`Parameter verification failed (400)` or `No such storage` for this storage,
and cannot be a migration target.

The package can be installed beside
[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc):
every option name, Perl module, state directory and multipath drop-in is
distinct, and removing either package leaves the other's files alone. See
[ARCHITECTURE.md](ARCHITECTURE.md).

## 3. Check the multipath configuration

The installer prints the safety rules and warns about dangerous settings it
finds. Confirm two of them by hand:

```bash
grep -rE 'no_path_retry|dev_loss_tmo|queue_if_no_path' \
    /etc/multipath.conf /etc/multipath/conf.d/ 2>/dev/null
```

`no_path_retry queue` and `dev_loss_tmo infinity` must not apply to these
devices. With every path down, queued I/O that can never complete puts
processes into uninterruptible sleep, and the node has to be power-cycled.

On PVE 9.3 and later, also look in the cluster-wide `/etc/pve/multipath.cfg`:
an entry there for one of this plugin's WWIDs overrides the plugin's own
settings, so do not add any.

The plugin writes its own drop-in, `/etc/multipath/conf.d/hpemsa.conf`
(`hpenimble.conf` for a Nimble storage), on first activation. It carries a version marker; remove the marker and the
plugin treats the file as yours and never touches it again.

## 4. Add the storage

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol iscsi \
    --msa-pool A \
    --content images,rootdir
```

Run this once, on any node: `/etc/pve/storage.cfg` is cluster-wide, and the
storage is shared by every node that has the package.

- **Keep the storage id to 6 characters or fewer.** Every name the plugin
  creates on the array fits in 24 bytes, the MSA 2070's limit for a snapshot
  name, and a linked clone is created as a snapshot. Only the first 6
  characters of the storage id go into a name. See
  [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md).
- **`--hpe-portal` lists both controllers' management addresses.** An MSA has
  no floating management address, and `hpe-portal` cannot be changed after
  the storage exists.
- **`--msa-pool` is required** and cannot be changed later either.
- For Fibre Channel use `--hpe-protocol fc`. If only some nodes are on the
  fabric, add `--nodes node1,node2`.
- `--content images` alone is also fine; `rootdir` adds container volumes.

Full parameter reference: [CONFIGURATION.md](CONFIGURATION.md).

## 5. Verify

```bash
pvesm status
```

The storage should appear as `active` with the pool's capacity. On the array,
`show host-groups` should now list one host per node that has activated the
storage, named `pve-pve-<node>`: `pve-`, then `hpe-cluster-name` (default
`pve`), then the node name.

If it shows `inactive`, the reason is in the journal:

```bash
journalctl -t pvestatd -n 50 | grep hpe
```

If the array already has a host object holding exactly a node's initiators,
the plugin uses that one instead (since 0.9.3) and the journal names it. When
it cannot, the message says why; see
[CONFIGURATION.md](CONFIGURATION.md#host-objects-the-array-already-has). Do
not delete a host object that is in use.

## 6. Create a disk and confirm the path

```bash
qm create 999 --name msa-test --memory 1024
qm set 999 --scsi0 msa1:8            # 8 GiB
```

Then check both ends:

```bash
# On the node: one multipath map with several paths
multipath -ll | grep -A6 MSA

# On the array
show volumes pve-msa1-999-d0
show maps pve-msa1-999-d0
```

`pvesm list msa1` should show `msa1:vm-999-disk-0`.

On a pool backed by an MSA-DP+ disk group every volume is at least 8 GiB,
HPE's minimum there. A smaller disk (an EFI disk, TPM state, cloud-init) is
created at 8 GiB and the task log says so; the pool is virtual, so the extra
space takes nothing until it is written.

## 7. Try a snapshot

```bash
qm snapshot 999 before-change
qm listsnapshot 999
qm delsnapshot 999 before-change
```

On the array the snapshot is called `7uf5qosn-before-change`, not
`pve-msa1-999-d0-…`: an MSA snapshot name is at most 24 bytes, which is not
enough to carry the volume's name as well. `show snapshots` reports which
volume it was taken of (`volume-parent`), and that is what the plugin checks
before it acts on a snapshot. [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md)
explains the scheme.

Without HPE's Advanced Data Services licence an MSA holds 64 snapshots in
total, and a linked clone counts as one. When a snapshot is refused and the
array's own figures say that limit is reached, the error says so.

## 8. Clean up the test

```bash
qm destroy 999
```

Confirm that the volume is gone from the array (`show volumes pve-msa1-999-d0`
finds nothing) and that no device is left on the node:

```bash
multipath -ll | grep -c MSA
```

**Never run `multipath -F`** (capital F) to tidy up: it flushes every unused
map on the node, including other vendors' storage. Flush one map at a time,
as [TROUBLESHOOTING.md](TROUBLESHOOTING.md) describes.

## HPE Nimble / Alletra 5000/6000

> **Never run on a NimbleOS group.** The storage type `hpenimble` (0.8.0) is
> written from HPE's NimbleOS REST API Reference, HPE's SDKs and the
> OpenStack Cinder driver, and tested against a fake group
> (`t/fake/nimble.py`). Everything array-facing is NOT VERIFIED. If you have
> a group to test on, [FIRST_RUN.md](FIRST_RUN.md#hpe-nimble--alletra-50006000)
> is the procedure, and its step N0 needs only a read-only account.

### N1. Prerequisites

On every PVE node, what section 1 lists, plus:

- HTTPS reachability to the group's **management address** on port 5392
  (the NimbleOS REST API). A group has one floating management address,
  which stays with the group through a controller failover.
- For iSCSI: reachability to the group's iSCSI data addresses. For Fibre
  Channel: HBAs zoned to the group's FC target ports.
- **No Nimble Linux Toolkit (NLT).** It manages iSCSI sessions and multipath
  settings itself, and HPE's CSI driver documents it as incompatible. This
  plugin does that work instead.

On the group:

- A pool with space in it. Every group has one called `default`; the plugin
  still makes you name it.
- For iSCSI: **the Group Scoped Target** (`group_target_enabled`). The
  plugin logs in once to the group's target on each data address and checks
  that the group has one; it never turns it on. A group that exports volumes
  through volume-scoped targets only is refused.
- **`unique_name_enabled` off**: with it on, the group rewrites new volume
  names.
- An account for the plugin alone, so its sessions can be told apart from a
  person's. Which NimbleOS role the plugin needs at least is NOT VERIFIED;
  it creates and deletes volumes, snapshots, clones, initiator groups and
  access control records.

The plugin checks each of these when the storage activates, says which one
is missing, and never changes a group setting: they are group-wide, so they
are the array operator's to decide.

### N2. Add the storage

iSCSI:

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images,rootdir
```

Fibre Channel, in a folder that already exists in the pool:

```bash
pvesm add hpenimble nimfc \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol fc \
    --nimble-pool default \
    --nimble-folder pve \
    --content images
```

- **`--hpe-portal` is the group's management address**, without a port: 5392
  is the default for this type. It cannot be changed afterwards.
- **`--nimble-pool` is required**, and it and `--nimble-folder` cannot be
  changed afterwards: they are where the storage's volumes are.
- The storage id is not shortened on a Nimble, so it need not be short;
  `-`, `_` and `.` in it all become `.` on the group, so `nim-a` and `nim_a`
  cannot both exist.
- `--nimble-perfpolicy` (a performance policy by name; it sets the block
  size, which cannot be changed afterwards) and `--nimble-subnet` (iSCSI:
  only this subnet's data addresses) are optional.

Every option: [CONFIGURATION.md](CONFIGURATION.md).

### N3. Verify

```bash
pvesm status
journalctl -t pvestatd -n 50 | grep hpe
```

The storage should appear as `active` with the pool's capacity. On the group,
each node that has activated the storage has an initiator group named
`pve-<cluster>-<node>` holding its IQN or WWPNs; on iSCSI, `iscsiadm -m
session` shows one session to the group target per data address.

If this node's initiators are already in an initiator group someone else
made, the plugin uses it only when it holds exactly this node's initiators,
for the same protocol, in `per-node` mode; otherwise it refuses and names the
group. It never changes an initiator group it did not create.

### N4. Create a disk, snapshot it, remove it

```bash
qm create 999 --name nimble-test --memory 1024
qm set 999 --scsi0 nimble1:8                 # 8 GiB
multipath -ll | grep -A6 Nimble
qm snapshot 999 before_change
qm listsnapshot 999
qm delsnapshot 999 before_change
qm destroy 999
```

On the group the disk is the volume `pve-nimble1-999-disk0` and the snapshot
`pve-nimble1-999-disk0.pve-snap-before.change` (NimbleOS names carry no `_`,
so it becomes `.`); [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md) has the
rest. The snapshot is created offline and never to expire.

`qm destroy` takes longer than on an MSA: NimbleOS deletes only an offline
volume, and refuses to take one offline while an initiator is connected. The
plugin removes every mapping, waits up to 30 seconds for the group to count
no connection, then takes the volume offline without `force` and deletes it.
A volume that has snapshots the plugin did not make is not deleted, because
NimbleOS would delete them with it. When something refuses,
[TROUBLESHOOTING.md](TROUBLESHOOTING.md#hpe-nimble--alletra-50006000) starts
from the message.

Afterwards no map should be left on the node (`multipath -ll | grep -c
Nimble`). **Never run `multipath -F`** here either.

## Next

- [CONFIGURATION.md](CONFIGURATION.md) — every option
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — symptoms and what to do
- [TESTING.md](TESTING.md) — what has and has not been verified
- [ARCHITECTURE.md](ARCHITECTURE.md) — how the plugin is put together, and why
- [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md) — the names it gives array objects
