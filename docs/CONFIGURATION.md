# Configuration Reference

繁體中文：[CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md)

> **Beta, never run on an HPE MSA.** Every option below exists and is checked
> by the test suite, but everything that talks to the array is written from
> HPE's MSA 2070/2072 CLI Reference Guide and is **NOT VERIFIED** until it
> has run on real hardware. See [TESTING.md](TESTING.md) for the list.

The storage type for an HPE MSA is `hpemsa`; HPE Nimble / Alletra 5000/6000
is `hpenimble`, described in its own section below. The MSA's options carry
two prefixes:

- `hpe-` for the options every family of this project's shared layer uses
  (management address, account, data path, host objects, timeouts);
- `msa-` for the options that only mean something on an MSA (pool, volume
  group, tier affinity, snapshot retention, LUN numbering).

PVE registers every plugin's options in one schema on the node, and a name
declared twice stops every storage on the node, not only this one. That is
why the names are distinct from jt-pve-storage-dellemc's `dell-` and
`pvault-`: the two packages can be installed side by side.

## Before you start: the storage id

**Keep the storage id to 6 characters or fewer.** Every name this plugin
creates on the array fits in 24 bytes, which is the MSA 2070's limit for a
snapshot name, and a linked clone is created as a snapshot. Only the first 6
characters of the storage id therefore go into a volume name: a storage
called `msa1234` creates `pve-msa123-100-d0`. A longer id works, but what the
array shows is the shortened one.

A second storage whose id shortens to the same characters is refused when it
is added, because the two would own each other's volumes. Punctuation
counts as `_` for this comparison, so `msa-1`, `msa.1` and `msa_1` are the
same storage to the array. Choose ids that differ in letters or digits within
their first 6 characters.

## Shared options (`hpe-`)

| Option | Type | Required | Default | Description |
|---|---|---|---|---|
| `hpe-portal` | string | **yes, fixed** | — | Management address(es), comma-separated: `192.0.2.10,192.0.2.11`. An address may carry a port (`192.0.2.10:8443`). An MSA has no floating management address, so list **both controllers**; see *Management addresses* below. Cannot be changed after the storage is created |
| `hpe-username` | string | **yes** | — | Account on the array's management API. Needs the `standard` role or higher; see *A dedicated account* below |
| `hpe-password` | string | **yes** | — | Password for that account. Never written to `storage.cfg`; see *The password* below |
| `hpe-ssl-verify` | boolean | no | `0` | Verify the array's TLS certificate. With `0` the connection is still encrypted, but the certificate is not checked. Set `1` once the array carries a certificate this node trusts |
| `hpe-protocol` | `iscsi` \| `fc` | no | `iscsi` | Data path: Fibre Channel or iSCSI. **SAS is not implemented**: a SAS-attached MSA cannot be configured with this plugin |
| `hpe-host-mode` | `per-node` \| `shared` | no | `per-node` | One host object per PVE node, or one host object for the whole cluster. See *Host modes* below |
| `hpe-cluster-name` | string | no | the cluster's name | Middle part of the host object names, `pve-<cluster>-<node>`. Left unset, `pvesm add` reads the Proxmox cluster's name from `/etc/pve/corosync.conf` and writes it into the storage configuration; `pve` on a node that is not in a cluster. Decide it when the storage is created |
| `hpe-name-prefix` | string | no | `pve` | Leading part of every volume name this storage creates. Only needed when two Proxmox **clusters** share one array. 2 to 16 lowercase letters and digits, starting with a letter. Set at `pvesm add` time only; see *Two clusters on one array* below |
| `hpe-device-timeout` | 10–300 | no | `60` | Seconds to wait for a volume's block device to appear on the node after it has been mapped |
| `hpe-portal-probe-timeout` | 0–30 | no | `2` | iSCSI only. Seconds for a TCP check of each iSCSI portal before discovery and login. An array publishes every data port, and a node is often cabled to only some of them; each unreachable portal otherwise costs 30 seconds of discovery and 60 of login. `0` disables the check |
| `hpe-status-timeout` | 2–60 | no | `5` | API timeout, in seconds, on the pvestatd health path. See *The options that matter under load* |
| `hpe-activate-deadline` | 0–300 | no | `30` | iSCSI only. Wall-clock budget, in seconds, for the portal discovery and login loop. `0` disables it. See *The options that matter under load* |
| `hpe-rescan-interval` | 0–3600 | no | `300` | Minimum seconds between periodic SAN rescans. `0` rescans on every activation. See *The options that matter under load* |
| `hpe-rollback-any-snapshot` | boolean | no | `0` | Allow rolling back to a snapshot that is not the most recent one. Off because HPE does not document what a rollback does to the snapshots taken after the one being restored; on an array that discarded them, PVE would go on listing restore points that no longer exist. Turn it on only after checking the behaviour on your own array |

## MSA options (`msa-`)

| Option | Type | Required | Default | Description |
|---|---|---|---|---|
| `msa-pool` | string | **yes, fixed** | — | Pool new volumes are created in: `A` or `B` on a virtual-storage MSA. HPE's `create volume` requires a pool. Cannot be changed after the storage is created: every volume the storage has made is in this pool. `pvesm status` reports this pool's capacity |
| `msa-volume-group` | string | no | — | Put every new volume of this storage in this volume group. The group must already exist on the array. Applies to volumes created after it is set |
| `msa-tier-affinity` | `no-affinity` \| `archive` \| `performance` | no | `no-affinity` | Tier affinity for new volumes, on an array with tiered storage. What an array without tiers does with `archive` or `performance` is NOT VERIFIED |
| `msa-snapshot-retention` | `never-delete` \| `high` \| `medium` \| `low` | no | `never-delete` | Retention priority given to the snapshots of each new volume. See *Snapshots* below for why the default is `never-delete` |
| `msa-lun-id-base` | 1–200 | no | `1` | Lowest LUN id the plugin assigns when it maps a volume. The array requires a LUN whenever a host is named, so the plugin takes the lowest free one from this number up to 255. Raise it if LUN ids below it are reserved for something else on the same hosts |

## HPE Nimble / Alletra 5000/6000 (`hpenimble`, `nimble-`)

> **Never run on a NimbleOS array.** Written from HPE's NimbleOS REST API
> Reference, HPE's SDKs and the OpenStack Cinder driver (development
> specification, chapter 13). Everything array-facing is **NOT VERIFIED**.

The second storage type, `hpenimble`, is for HPE Nimble Storage and HPE
Alletra 5000/6000 groups. It takes the shared `hpe-` options above, with
`hpe-portal` set to the group's **one floating management address** (port
5392 is the default), and these of its own:

| Option | Type | Required | Default | Description |
|---|---|---|---|---|
| `nimble-pool` | string | **yes, fixed** | — | Pool new volumes are created in. Required although every group has one called `default`: a storage that silently used `default` would report and fill a pool nobody chose. `pvesm status` reports this pool's capacity |
| `nimble-folder` | string | no, fixed | — | Create every volume in this folder. It must already exist **in `nimble-pool`**; it is never created or changed |
| `nimble-perfpolicy` | string | no | the array's default | Performance policy for new volumes, by name. It sets the block size, which cannot be changed afterwards |
| `nimble-subnet` | string | no | every iSCSI data subnet | iSCSI only: log in only to the data addresses of the subnet with this label |

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images,rootdir
```

What the plugin requires of the group, and refuses without (it never changes
a group setting):

- **iSCSI through the Group Scoped Target only.** `group_target_enabled` must
  be on and the group must report a `group_target_name`. New volumes are
  created with `iscsi_target_scope group`, and a volume exported under a
  volume-scoped target is never mapped. Fibre Channel has no such condition.
- **`unique_name_enabled` off.** With it on the group rewrites new volume
  names, and the plugin finds every volume by the name it chose.

What it does differently from the MSA, because NimbleOS requires it:

- **Initiator groups.** Each node is an initiator group named
  `pve-<cluster>-<node>` (or one `pve-<cluster>-shared` with
  `hpe-host-mode shared`), with the protocol of `hpe-protocol`. An initiator
  group the plugin did not create is never changed. If this node's
  initiators are already in one, it is used only in `per-node` mode, only
  when it holds exactly this node's initiators and nothing else, and only for
  the same protocol; anything else is refused with the group named.
- **Delete and rollback** take the volume offline, which NimbleOS requires
  and refuses while an initiator is connected. The plugin removes every
  mapping, waits up to 30 seconds for the array's `num_connections` to read
  0, then sets it offline **without `force`**. A count the array does not
  report refuses the operation. If the delete or the restore is refused, the
  volume is set back online, and the message says which state it is in.
- **A volume with snapshots the plugin did not make is not deleted.**
  NimbleOS would delete them with it.
- **Clones** come only from snapshots (the template marker for a linked
  clone). A NimbleOS clone inherits its parent's mappings; the plugin asks
  for it without them and removes any it has before the clone is used.
- **Snapshots** are created with `expiry_after 0` (never expire), so a group
  with `autoclean_unmanaged_snapshots_enabled` does not delete PVE's
  snapshots. A firmware that refuses the field logs a warning once.

## Standard PVE options

`nodes`, `disable`, `content` and `shared`, all optional.

- `content` takes `images` (VM disks, the default) and `rootdir` (container
  root filesystems). Use `content images,rootdir` for both.
- `shared` is always `1` for this type: PVE treats it as shared storage
  whether or not the line is there.
- `nodes` limits the storage to the nodes that are on the fabric or can
  reach the iSCSI ports.

## Examples

Adding the storage. The password is given here and stored apart from
`storage.cfg`:

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol fc \
    --msa-pool A \
    --content images,rootdir
```

What that leaves in `/etc/pve/storage.cfg` on a cluster called `mycluster`.
`hpe-cluster-name` was filled in by `pvesm add`; the password is not in the
file:

```
hpemsa: msa1
    hpe-portal 192.0.2.10,192.0.2.11
    hpe-username pveplugin
    hpe-protocol fc
    hpe-cluster-name mycluster
    msa-pool A
    content images,rootdir
```

iSCSI, on pool B, in a volume group that already exists on the array,
restricted to three nodes:

```
hpemsa: msa2
    hpe-portal 192.0.2.10,192.0.2.11
    hpe-username pveplugin
    hpe-protocol iscsi
    hpe-cluster-name mycluster
    msa-pool B
    msa-volume-group pve-vg
    nodes node1,node2,node3
    content images
```

There is no option for the iSCSI data addresses. The plugin reads them from
the array's port listing and logs in to each one this node can reach.

## The password

`hpe-password` is a sensitive property. PVE takes it out of the parameters
before the configuration is written, and the plugin stores it in
`/etc/pve/priv/storage/<storeid>.pw`, mode 0600, which is where PVE keeps the
secrets of its own storage types. It is not in `storage.cfg`, which every
node replicates and the web interface's API returns as it is.

To change it:

```bash
pvesm set msa1 --hpe-password '<new password>'
```

An update that does not mention the password leaves the file alone. A
storage configured with the password written into `storage.cfg` by hand is
moved over on the next `pvesm set --hpe-password`, and the clear-text copy is
removed from `storage.cfg` then.

The plugin logs in with the SHA-256 form HPE documents and, if the array
refuses it, with HTTP Basic authentication, which HPE gives as the form for
LDAP accounts.

## Management addresses: list both controllers

An MSA has one management address **per controller**, A and B, and no
address that moves to the survivor when a controller fails. `hpe-portal`
therefore takes both, comma-separated. When the address in use stops
answering, the plugin moves to the next one, logs in again (a session
belongs to the controller that issued it), and stays on the address that
answers.

- **`hpe-portal` cannot be changed after the storage is created.** List
  both controllers at `pvesm add` time; during an incident it is too late.
- **The data path needs none of this.** FC and iSCSI reach both
  controllers, and dm-multipath with ALUA handles a controller failover on
  its own. This is only about management: status, allocation, snapshots,
  deletion.
- With every address dead, a status poll costs one short timeout per
  address, and the other storages on the node are not held up behind it.

`show network-parameters` on the array lists both controllers' addresses.

## Names on the array

| Object | Name | Example |
|---|---|---|
| VM disk | `<prefix>-<storeid>-<vmid>-d<n>` | `pve-msa1-100-d0` |
| EFI disk | `<prefix>-<storeid>-<vmid>-e<n>` | `pve-msa1-100-e0` |
| TPM state | `<prefix>-<storeid>-<vmid>-t<n>` | `pve-msa1-100-t0` |
| cloud-init | `<prefix>-<storeid>-<vmid>-ci` | `pve-msa1-100-ci` |
| RAM state of a snapshot | `<prefix>-<storeid>-<vmid>-st-<snapshot>` | `pve-msa1-100-st-before` |
| snapshot | 8 characters derived from the volume, then `-<snapshot>` | `7up7fdo6-before-upgrade` |
| host object | `pve-<cluster>-<node>`, or `pve-<cluster>-shared` | `pve-mycluster-node1` |

Four consequences:

- **The storage id is cut to 6 characters** (see the top of this page), and
  punctuation in it becomes `_`.
- **A snapshot name keeps its first 15 characters.** A snapshot's array name
  does not contain its volume's name, which would not fit; the plugin asks
  the array which volume a snapshot belongs to. What is left for the PVE
  snapshot name is 15 characters, so `before-upgrade-2026` is stored as
  `before-upgrade`. Two snapshots of one disk whose names agree in their
  first 15 characters collide, and the array refuses the second one. Keep
  snapshot names short and make them differ early.
- **The RAM state of a snapshot gets less room still.** Its volume name
  carries the VM id, so on a 6-character storage id and a three-digit VM id
  only the first 6 characters of the snapshot name are left.
- **Host names are cut to fit 32 bytes**: 13 characters each for the
  cluster name and the node name.

A name a snapshot would only reach in altered form, such as one ending in
`-`, is refused with the name it would have become, rather than stored under
a name that does not match the VM configuration.

## Two clusters on one array

Volume names are built from the storage id, so the storage id is the
namespace. **Two Proxmox clusters that both call a storage `msa1` share every
volume name**: each lists the other's disks, and deleting from one can
delete from the other. Within one cluster the plugin refuses two storages
that would collide, but it reads the local `storage.cfg` and cannot see
another cluster. Adding a storage also asks the array whether volumes already
exist under its prefix, and warns if they do.

Two ways to keep them apart, and the first costs nothing:

```bash
# Give each cluster its own storage id
pvesm add hpemsa msae ...
pvesm add hpemsa msaw ...

# Or keep the id and give each cluster its own prefix
pvesm add hpemsa msa1 --hpe-name-prefix east ...   # east-msa1-100-d0
pvesm add hpemsa msa1 --hpe-name-prefix west ...   # west-msa1-100-d0
```

**The prefix has to fit the 24-byte budget.** When `hpe-name-prefix` is set,
`pvesm add` checks the longest names the storage could need and refuses one
that does not fit, with the numbers. In practice the prefix and the
(shortened) storage id together may be **at most 8 characters**: `east` with
`msa1` fits, `east` with `msa12` does not. Setting `hpe-name-prefix pve`
explicitly is held to the same rule, so leave it unset if `pve` is what you
want.

**It cannot be changed afterwards.** The prefix is part of the name of every
volume the storage has created; changing it would not rename them, it would
make the plugin unable to find any of them. An update that changes it is
refused. Create a new storage with the prefix you want and move the disks.

## Pool and the MSA-DP+ minimum

HPE: *"For an MSA-DP+ disk group, the minimum volume size is 8GiB."* PVE
creates several disks far smaller than that: the EFI disk (528 KiB), TPM
state and cloud-init disks (4 MiB each). They are already aligned to the
MSA's 4 MiB granularity, so a granularity check alone lets them through.

The plugin asks the array (`show disk-groups pool <pool>`) whether the pool
holds an MSA-DP+ disk group, on the allocation path only, and remembers the
answer for five minutes. On an MSA-DP+ pool a smaller volume is created at
8 GiB, and the task log says so. When the array cannot be asked, the minimum
is applied anyway. MSA pools are virtual, so the difference takes no physical
space until it is written.

HPE does not say whether the array refuses a smaller volume or raises it
itself. NOT VERIFIED.

Every size is rounded **up** to the 4 MiB granularity before it is sent: the
array rounds down, which would make a disk smaller than PVE asked for.

## Snapshots

**Retention.** When a pool's snapshot space is full and its limit policy is
`delete`, the array deletes snapshots by their retention priority. PVE is
not told, and goes on listing a snapshot that is gone. `msa-snapshot-retention
never-delete`, the default, is given to every new volume so that its
snapshots are never chosen. The array's own default limit policy is
`notify-only`. The option applies to volumes created after it is set.

**The licence.** Without HPE MSA Advanced Data Services, an MSA holds 64
snapshots in total. A linked clone counts as one, and so does the temporary
snapshot a container backup in snapshot mode takes. When a snapshot is refused,
the plugin asks the array (`show license`) and names the licence in the error
only if the array's own count says the limit is reached. NOT VERIFIED.

**Rollback** goes to the most recent snapshot only, unless
`hpe-rollback-any-snapshot` is on; see the options table.

## The volume ceiling

An MSA holds at most 1024 volumes per system. Every VM disk, template marker
and linked clone is one, and whether snapshots count too is NOT VERIFIED.
The plugin adds up the volume counts of the pools it already reads for
`pvesm status`, and writes one warning to the pvestatd log once the array
holds 90% of the maximum. No command is added to the status poll for it.

## Host modes

`per-node` (the default) registers one host object per PVE node, named
`pve-<cluster>-<node>`, holding that node's FC WWPNs or iSCSI IQN. Every
volume is mapped to every node, so a live migration does not have to wait for
a mapping, and the array can show which node a path belongs to.

`shared` registers **one host object** for the whole cluster,
`pve-<cluster>-shared`, with every node's initiators in it. Fewer objects on
the array, but the array can no longer tell the nodes apart. It is not an
array host group.

**A host already in a host group is left there.** A host belongs to at most
one host group and is mapped through it, so moving it would take away every
volume that group maps. Whatever the mode, the plugin maps through a host
group that already exists.

Choose the mode and `hpe-cluster-name` when the storage is created. Both are
part of the host object's name, and an initiator can belong to only one host
object: after a change the plugin looks for host objects under the new name,
and the array refuses to create them while the initiators are still in the
old ones.

### Host objects the array already has

The array often has a host object for each node before this plugin runs,
created by whoever set up the fabric, holding that node's initiators under a
name of its own. The plugin does not take such a host object over. It
creates `pve-<cluster>-<node>`, and when the array refuses that, the error
says the initiator is most likely in another host object already. Remove the
old host object in the MSA's web interface, or set `hpe-cluster-name` so the
name the plugin generates is the existing one.

## The options that matter under load

Most defaults can be left alone. These three are worth understanding before
a storage misbehaves.

### `hpe-status-timeout`

PVE polls every storage roughly every ten seconds, **one after another**. A
storage that takes 30 seconds to answer delays every storage polled after
it, and those show as `inactive` in the web interface while nothing is wrong
with them.

The health path therefore uses a short timeout and makes a **single
attempt**. Losing the retry costs nothing: the next poll is the retry. Raise
this only if the array's management network is slow, and expect the whole
poll cycle to slow with it.

### `hpe-activate-deadline`

Each iSCSI portal has its own timeouts, but the loop over all of them does
not. An array publishing eight portals, three of which accept a TCP
connection and then never answer, can hold `activate_storage` for minutes.

Once the budget is spent **and at least one path is up**, the remaining
portals are left to a later activation and a warning names them. The budget
is never applied while no path is up: with no path, the storage must fail
rather than report success.

### `hpe-rescan-interval`

`activate_storage` runs on every poll. Rescanning the SAN every time would
mean a node-wide multipath reconfiguration and a udev trigger six times a
minute on every node, keeping device-mapper in flux exactly while a VM start
or a backup is trying to find a device.

A rescan still happens **immediately** whenever this node logs in to a new
portal, so newly mapped volumes are not delayed. The interval only bounds the
periodic pass that picks up volumes mapped by other means.

## A dedicated account

`hpe-username` needs the `standard` role or higher. HPE's guide gives
`standard` as the minimum role for `create volume`, `create host` and
`map volume`; `monitor` can only read. A `monitor` account lets the storage
show as active and then fails at the first disk it creates.

A management session occupies one of a limited number of slots on the array
and lives until its idle timeout, 1800 seconds by default. The plugin ends
its own sessions, but a process that is killed before it cleans up leaves one
behind until the array times it out. The timeout is set per user, so the
plugin can have an account whose sessions expire quickly while the
administrators keep the default:

```
create user roles standard interfaces wbi timeout 120 pveplugin
```

- **120 seconds is the minimum** the MSA accepts; the range is 120–43200.
- **`interfaces wbi`** is meant to keep the account off the CLI and SFTP/FTP.
  HPE describes `wbi` as the web interface and does not say which interface
  value its HTTPS API counts as; on the PowerVault ME, which shares this
  controller platform, `wbi` is the one that carries it. NOT VERIFIED on an
  MSA: if the plugin cannot log in with it, add `cli`.
- **Leave the password off the command line** and let the CLI prompt for it.
  The array's CLI does not use shell quoting: `password 'secret'` makes the
  quotes part of the password. HPE's rules for a password are 8 to 64
  characters, no space and none of `" ' , < > \`, and an all-ASCII password
  needs an uppercase letter, a lowercase letter, a digit and one other
  character.

Then point the storage at the account. This side **is** a shell, so quote as
usual:

```bash
pvesm set msa1 --hpe-username pveplugin --hpe-password '<the password>'
systemctl restart pvestatd
```

`show sessions` on the array then tells the plugin's sessions from a
person's by the user name. On the MSA 2070, `clear sessions user pveplugin`
ends the plugin's sessions without touching anyone else's (the MSA 2060
guide does not list `clear sessions`).

## Verifying a configuration

```bash
pvesm status                        # capacity of the pool, and whether the storage is active
pvesm list msa1                     # the volumes PVE knows about
journalctl -t pvestatd | grep hpe:  # what the plugin is saying
```

When something does not work, [TROUBLESHOOTING.md](TROUBLESHOOTING.md)
starts from the message you see.
