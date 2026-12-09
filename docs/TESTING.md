# Testing and Hardware Verification Status

繁體中文：[TESTING_zh-TW.md](TESTING_zh-TW.md)

**No HPE MSA has run any of this plugin.** There is no MSA simulator (HPE's
community answer, 2021), and no MSA has been available to the project.
Everything the plugin sends to an array and everything it reads back was
written from HPE's documentation:

- *HPE MSA 2070/2072 CLI Reference Guide*, ED4, September 2026
- *HPE MSA 1060/2060/2062 CLI Reference Guide*, ED5, September 2023
- *HPE MSA 2070/2072 Storage Management Guide*, ED1

Every command and every field name below is **NOT VERIFIED** until a real MSA
has answered it, and stays so in this document until the answer is recorded
here together with the model and firmware it came from.

This document is the register of what is unverified. If you have an MSA, even
with a read-only account, the section
[How a first tester can help](#how-a-first-tester-can-help) is the most useful
thing you can do for this project.

---

## Where the expectations come from

HPE MSA and Dell PowerVault ME4/ME5 run the same controller firmware lineage
and the same CLI-over-HTTPS management API. This plugin is a port of the
PowerVault ME family of
[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc),
which has run end to end on a Dell **ME4024** (firmware `GT280R011-01`, Fibre
Channel). Chapter 3 of the development specification compares the MSA 2070
guide with that code command by command and found the commands, fields and
grammar the same.

So there are three levels of evidence in this project, and they are not the
same thing:

| Level | Meaning | Example |
|---|---|---|
| Read in HPE's guide | the MSA 2070 guide documents it | `create volume` needs `pool`; `expand volume size` is additive |
| Observed on a Dell ME4024 | the related project saw it on real hardware of the same lineage | `show host-groups` and `show maps` answer as trees; `-10389` means "host name already in use" |
| Observed on an MSA | — | **nothing yet** |

The ME4024 observations the code depends on, each carried over by
expectation and NOT VERIFIED on an MSA:

| Observed on the ME4024 | Where this plugin relies on it |
|---|---|
| `show host-groups` carries only `host-group` at the top level; hosts nest under `host`, initiators under `initiator` | `MSA::API::_collect_hosts` |
| `show pools` reports free space as `total-avail` / `total-avail-numeric`; there is no `avail` | `get_managed_capacity` |
| `-10389` is "The specified host name is already in use" | `host_create_or_exists` |
| `map` / `unmap` take `<name>.*` for a host; a bare name is looked up as an initiator and refused with `-10386` | `_host_arg` |
| `show maps` nests: `volume-view` at the top, rows under `volume-view-mappings`, rows calling themselves `host-view` | `mapping_list` |
| Every volume carries a default-mapping placeholder row with `access-numeric 0` and `identifier` `all other initiators` (HPE's 2070 guide documents this one too) | `_is_real_mapping` |
| A `*` percent-encoded in the URL path is decoded before the CLI sees it | `_escape_token` |
| A host object accepts WWPNs as bare hex, comma-separated | `_initiator_ids` (FC) |
| The hashed login answers with `return-code` 1 | `_status_ok` |

The only real array responses in this repository are three ME4024 answers in
`t/fixtures/me4024/`. `t/fixtures/msa/` does not exist yet: it is waiting for
the first real MSA output.

---

## What runs without hardware

```bash
make test            # syntax + unit tests + the multipath-flush guard
make unit            # prove -Ilib t/*.t, with state under .test-state/
make unit-nopve      # the suite as CI runs it, on a machine without Proxmox VE
make release-check   # all of the above, plus version consistency
```

`make unit` runs about 7,200 tests on a Proxmox VE node (7,208 at 0.8.0; the
run prints the exact figure, and `make release-check`
compares the documentation site's figure against it). None of them needs an
array or a device. Tests that load `PVE::Storage::Plugin` skip themselves on
a machine without Proxmox VE; `make unit-nopve` runs the suite that way, as
CI does.

| File | What it protects |
|---|---|
| `t/00-packaging.t` | `debian/postrm` and `make uninstall` never reach jt-pve-storage-dellemc's files or state directories |
| `t/01-naming.t` | name round trips and the ownership gate |
| `t/02-rest.t` | the transport's retry policy, sessions, the strict logout, and that a command which changes something is sent once |
| `t/03-multipath.t` | the multipath helpers that do not touch the kernel; the vendor gate needs vendor **and** product |
| `t/04-fc.t`, `t/05-state.t` | WWPN handling; WWID tracking and health state, in a temporary directory |
| `t/06-blockbase.t` | operation order: unmap before delete, and the cleanup after a failed map (snapshot purge before a delete is in `t/10` and `t/19`) |
| `t/09-msa-api.t` | the shape of every request the MSA client sends, against a fake user agent |
| `t/10-msa-plugin.t` | the plugin, one method at a time |
| `t/11-imports.t` | source rules Perl does not enforce, full-width punctuation in the Chinese documents, and that no test loads an installed dellemc module |
| `t/12-adverse.t` | a real HTTP server that misbehaves on purpose: accepts and never answers, stops mid-body, answers 200 with HTML. Every case fails quickly, names the storage, never hangs |
| `t/13-hostile.t` | corrupt state files, objects this storage does not own, storage ids carrying path traversal or shell metacharacters, sixteen-way concurrent allocation |
| `t/14-parsing.t` | missing, renamed and wrongly typed fields in every parser. A wrong field name must fail safe, not be acted on |
| `t/15-pve-contract.t` | the installed `PVE::Storage::Plugin`, read rather than remembered; this plugin registered beside every installed third-party plugin |
| `t/16-docs.t` | documentation drift, including the field table below |
| `t/17-coexistence.t` | option names, state directories and node paths that must not collide with jt-pve-storage-dellemc |
| `t/18-fake-msa.t` | the real client over HTTPS against the fake MSA, and that the fake **refuses** the mistakes this family has made before |
| `t/19-msa-lifecycle.t` | a whole VM's life: create, map, snapshot, rollback, template, linked clone, resize, delete, against the fake MSA |
| `t/20-msa-limits.t` | the MSA's own limits: MSA-DP+ minimum size, snapshot licence, 1024 volumes, snapshot retention, 24-byte names |

What these tests cannot tell you: whether the MSA accepts the commands as
written, whether the field names are the ones it sends, or whether a device
ever appears on the node. Only an MSA can, and none has yet.

### The fake MSA

`t/fake/msa.py` is a fake MSA over real HTTPS. It drives the real client and
the real transport, and its value is entirely in what it refuses: a fake that
accepts everything restates the assumption under test. The related project
confirmed for five releases a logout that never worked, because its fixture
answered every logout with success without reading the headers.

What the fake refuses, each from HPE's 2070 guide unless stated:

| Refusal | Why it is there |
|---|---|
| A command or a logout (`/api/exit`) without a live `sessionKey`; the session is kept | a logout that does not carry the key ends nothing, and sessions are scarce |
| More live sessions than `--max-sessions` | the real controller caps sessions; the number is not documented |
| A volume name over 32 bytes, a snapshot name over 24 bytes, a host name over 32, or a name with a forbidden character; a name already used by any volume or snapshot | the 2070's snapshot limit is 24 bytes, and a linked clone is created as a snapshot |
| `create volume` without `pool`; `show volumes type all` | `pool` is required on the MSA; `type all` is not in the 2070 guide |
| A volume under 8 GiB in its MSA-DP+ pool (pool B) | HPE does not say whether the real array refuses or raises it. Refusing is the stricter reading, so the client must raise the size itself |
| A `create snapshots` past the licence limit (64 by default; linked clones count) | the licence message must come from the array's own count |
| Deleting a volume or snapshot with child snapshots, or one that is mapped | the ME rule the related project observed |
| `rollback volume` without `prompt yes`, or with a snapshot of another volume | without `prompt yes` a script is left at a prompt |
| `map` / `unmap` naming a host without `.*`; a LUN already used by that host | a bare name is an initiator to the CLI |

It also answers the way HPE documents, so that a client reading the wrong
thing fails: `show host-groups` and `show maps` are trees, every volume
carries the `all other initiators` placeholder row, sizes are rounded **down**
to 4 MiB, `expand` is additive, and `volume-parent` is a serial number in a
`show volumes` row and a name in a `show snapshots` row.

What the fake does **not** know, and therefore does not test:

- **Return codes.** All are the fake's own except `-10389`, which comes from
  the ME4024. HPE publishes no list.
- How a host that belongs to no host group appears in `show host-groups`.
  The fake puts it under a placeholder group.
- The `object-name` a real row carries (see register item 10).
- The language of the `response` text, which follows the account's locale.
- Anything below the management interface: LUNs, paths, devices.

The fake has already been wrong once in the client's favour: its first
version read `pattern` as a prefix match where HPE says "contain", and the
client passed because the fake agreed with it. When the fake and a real MSA
disagree, the MSA wins and the fake is corrected.

---

## NOT VERIFIED register

Each item names what the code does until an MSA answers, which is always
chosen to fail safe rather than to act on a guess.

| # | Question | Why it matters | Meanwhile | How to answer it |
|---|---|---|---|---|
| 1 | The SCSI vendor and product strings an MSA 2070/2072 sends | the vendor gate and the multipath drop-in depend on them. multipath-tools 0.11 ships `product "MSA [12]0[4567]0 (SAN\|SAS\|FC\|iSCSI)"`, which does not match a 2072 or a 2062 | the gate requires vendor `HP`/`HPE` **and** a product starting `MSA 1060/2060/2062/2070/2072`; the drop-in `/etc/multipath/conf.d/hpemsa.conf` names the same models | `sg_inq /dev/sdX`; `multipathd show config` |
| 2 | The multipath WWID is `3` + the volume's `wwn` | a wrong rule means a device that is waited for and never found | the rule from the related project's ME client; on the ME4024 the WWID matched `multipath -ll` | `/lib/udev/scsi_id -g -u /dev/sdX` against `show volumes` |
| 3 | Return codes | expected refusals are recognised by code, never by wording | only `-10389` (host name in use) is used, from the ME4024. If the MSA's code differs, creating an existing host fails loudly; it never maps to a wrong host | the code in any refusal; the *Event Descriptions Reference Guide* |
| 3a | The warning range, `-1000` to `-1999` | HPE's guide gives three readings of `return-code` | a warning-range code is success only when `response-type` also says Warning, Info or Success; an Error, or no `response-type`, is a failure | any command that completes with a warning |
| 4 | Whether snapshots count toward the 1024 volumes per system | if they do, a large cluster reaches the ceiling sooner | the pools' `volumes` fields are summed and a warning is logged at 90% | compare `show pools` with `show volumes` and `show snapshots` counts |
| 5 | On an MSA-DP+ pool, whether a volume under 8 GiB is refused or raised | PVE's EFI disk (540672 bytes), TPM state and cloud-init disks (4 MiB) are all under it | the plugin raises the size to 8 GiB itself, and applies 8 GiB also when it cannot tell whether the pool is DP+ | create a 4 MiB volume in a DP+ pool by hand |
| 5a | `raidtype-numeric` 2 / `raidtype` `MSA-DP+` in `show disk-groups pool <pool>` | the DP+ detection | either value is enough; a row naming another pool is dropped | `show disk-groups pool <pool>` |
| 6 | The session limit, the answer when it is reached, and whether `/api/exit` ends a session | the related project's customer met the ME4024's limit at about 190 | the client logs out with `sessionKey` and re-logs in every 15 minutes at most | `show sessions` before and after (needs the `standard` role) |
| 7 | The FC initiator form for `create host`: bare hex WWPNs | the ME4024 accepted bare hex | bare hex, comma-separated | `create host` on a test host |
| 8 | The iSCSI address sits in `port-details` (the embedded `iscsi-port` basetype), not on the port row | without it there is no portal to log in to | both are read, the port row first; an IPv6 address is bracketed | `show ports detail` on an iSCSI MSA |
| 9 | The licence fields `in-use-snapshots`, `max-snapshots`, `base-max-snapshots`, and whether `max-snapshots` is 0 without a licence | the snapshot-limit message | the licence is named only when the array's own numbers say the limit is reached; `base-max-snapshots` stands in for a zero `max-snapshots` | `show license`, with and without the licence |
| 10 | The `object-name` of a `show snapshots` row | `MSA::API::snapshot_parent` ignores a row whose `object-name` is present and is not `snapshots`, so that a `show volumes` row (whose `volume-parent` is a serial) is never read as one. HPE documents `object-name` only by example, and the example shows it differing from the basetype (basetype `port`, `object-name` `ports`). If an MSA answers `snapshot`, every snapshot is ignored: snapshots do not list, and snapshot deletes are refused. This fails safe, and it would break snapshots | `snapshots` | `show snapshots` with one snapshot present |
| 11 | `show volumes details <name>` finds a snapshot by name | the existence check before a snapshot delete, and the wait for a new linked clone to appear, use it | the 2070 guide lists `snapshot` as a volume type | `show volumes details <snapshot-name>` |
| 12 | How a host in no host group appears in `show host-groups` | a single-node install's host is in no group | every row whose `object-name` says `host` is collected at any depth; if the host cannot be read back, its initiators are attached by name and the journal asks for the firmware version | `show host-groups` with an ungrouped host |
| 13 | What `show maps <volume>` answers for a volume with no mapping | the unmap path asks it. HPE: without a parameter, "volumes that are not mapped are not shown", and `not-mapped` rows appear only with `all` | an empty answer, or only the placeholder row, reads as "not mapped" | `show maps <unmapped-volume>` |
| 14 | Capacity in 512-byte blocks in `total-size-numeric` / `total-avail-numeric` | `pvesm status` | the `-numeric` field first; the formatted string (`1996.7GB`, decimal units) only when it is missing | `show pools`, against the web interface |
| 15 | `create volume ... snapshot-retention-priority never-delete ... usage-type virtualization` | every volume is created with both | the parameters in the guide's order | the first `pvesm alloc` |
| 16 | `rollback volume prompt yes snapshot <snap> <volume>`, and a snapshot used as a linked clone is writable and mappable | rollback and linked clones | as the guide documents | `qm rollback`; `qm clone` from a template |
| 17 | Names: 24 bytes for a snapshot on the 2070 (32 on the 2060), 32 for a volume; a dot in a volume name | every name this plugin creates fits in 24 bytes, so storage ids are cut to 6 characters | no dot is ever generated | the first allocation and snapshot |
| 18 | `pattern` matches names that *contain* the string | a listing must not return another storage's volumes as ours | every listing is checked locally as well | `show volumes pattern <prefix>*` |
| 19 | The text of a refused or expired session, in the account's locale | the client re-logs in when the `response` text says the session is invalid, and that match is in English | the client also re-logs in on its own every 15 minutes; keep the plugin account's locale English until this is answered | let a session expire with the account's timeout set short |
| 20 | Access values in `show maps` | the placeholder row is recognised by `access-numeric 0` | HPE documents 0 not-mapped, 1 no-access, 2 read-only, 3 read-write. The related project recorded `1` as read-only on the ME4024; a `no-access` mapping an operator made by hand is treated as a mapping | `show maps` after mapping read-write |
| 21 | MSA 2060, 2062 and 1060 | expected to work; the guide for them (ED5) shows the same commands | none is treated differently | any of them |

**SAS is not implemented**, which is not the same as unverified:
`hpe-protocol` accepts only `iscsi` and `fc`, so a storage cannot be
configured for it. The CLI side would be unchanged, but the host side
(initiator identifiers, discovery) would have to be written, and nothing
should be written for it without an array to check it against.

### If `pvesm status` says it could not read usable capacity figures

That message comes from `get_managed_capacity` when no pool row carries a
capacity field it recognises (item 14). Run `show pools` on the array and
compare the field names with the pools rows in the table below. Please report
what the array sent: that is a field name this project has wrong.

---

## Field names the code reads

Every field the plugin reads from an MSA response, where it comes from, and
what it is used for. **Every row is NOT VERIFIED on an MSA.** "Documented"
means the field is in HPE's 2070 guide (the basetype tables of chapter 4,
which list the property names the JSON carries; the column headings a command
prints are a different list). "Fallback" means it is not in the guide and is
read only when the documented field is missing.

`-numeric` fields count 512-byte blocks unless stated; the plain field is a
formatted string and is parsed only when the `-numeric` one is absent.
`t/16-docs.t` fails when the code reads a field this table does not name.

**The trap:** `volume-parent` means two different things. In the `volumes`
basetype (Table 151) it is the parent's **serial number**; in the
`snapshots` basetype (Table 121) it is the parent's **name**. The plugin reads
it only from `show snapshots` rows. Read from a `show volumes` row it would
compare a serial number with names and refuse every snapshot delete. Lesson:
grep every basetype for a field name, not only the first one found.

### Every command: the status object

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `status` | every command except `exit` | the array of status objects; the **last** one is the verdict. HTTP 200 does not mean success | documented (Table 126); "there can be more than one status object" |
| `response-type`, `response-type-numeric` | `status` | `Error` / `1` is a failure whatever the code; `Warning`, `Info` or `Success` lets a warning-range code count as success | documented |
| `return-code` | `status` | `0` success; `-1000`..`-1999` see register 3a; an expected refusal (`-10389`) is recognised by this code | documented; the values are not published |
| `response` | `status` | the session key on login (hex); on a failure, the message shown to the operator, and the session-expiry match (register 19) | documented |

### `show system`, `show pools`, `show disk-groups`, `show license`

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `system` | `show system` / `system` | the activation check: a system row must be present | documented |
| `pools` | `show pools` / `pools` | the pool rows | documented |
| `name` | `pools` | the pool's name, compared with `msa-pool` without case | documented |
| `name-numeric` | `pools` | the name when `name` is missing | fallback |
| `total-size`, `total-size-numeric` | `pools` | pool capacity | documented |
| `total`, `total-numeric` | `pools` | capacity when `total-size` is missing | fallback |
| `total-avail`, `total-avail-numeric` | `pools` | free space. `Avail` is the printed heading, not a property; reading it made every pool look full on the ME4024 | documented |
| `avail`, `avail-numeric`, `avail-size`, `avail-size-numeric`, `available-size`, `available-size-numeric`, `available`, `available-numeric` | `pools` | free space when `total-avail` is missing | fallback |
| `volumes` | `pools` | "the number of volumes in the pool", summed over every pool for the 1024-volume warning (register 4) | documented |
| `disk-groups` | `show disk-groups pool <pool>` / `disk-groups` | the disk-group rows | documented |
| `pool` | `disk-groups` | the row's pool, to check that the filter filtered | documented |
| `raidtype-numeric` | `disk-groups` | `2` is MSA-DP+ (8 GiB minimum volume) | documented |
| `raidtype` | `disk-groups` | `MSA-DP+`; either this or `raidtype-numeric` is enough | documented |
| `license` | `show license` / `license` | the licence row | documented |
| `in-use-snapshots` | `license` | snapshots in use | documented |
| `max-snapshots` | `license` | snapshots the installed licence allows | documented |
| `base-max-snapshots` | `license` | the unlicensed limit, used when `max-snapshots` is 0 or missing | documented |

### `show volumes`, `show snapshots`

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `volumes` | `show volumes details` / `volumes` | the volume rows. An answer without this array is not proof of absence: the existence check dies rather than report a delete | documented |
| `volume-name` | `volumes` | the volume's name | documented |
| `name` | `volumes`, `snapshots` | the name on a `show snapshots` row, and on a volume row without `volume-name`. Both spellings are compared, not the first one present | documented in `snapshots` |
| `size`, `size-numeric` | `volumes` | the volume's capacity, which is what PVE calls its size | documented |
| `total-size`, `total-size-numeric` | `volumes`, `snapshots` | size when `size` is missing; on a `show snapshots` row the only size field | documented |
| `allocated-size`, `allocated-size-numeric` | `volumes` | space in use | documented |
| `alloc-size`, `alloc-size-numeric`, `storage-size`, `storage-size-numeric` | `volumes` | space in use when `allocated-size` is missing (`Alloc Size` is a printed heading) | fallback |
| `wwn` | `volumes` | the multipath WWID: `3` + `wwn` (register 2) | documented |
| `volume-wwn` | `volumes` | the WWN when `wwn` is missing | fallback |
| `serial-number` | `volumes`, host rows | **never** used to build a WWID; on host rows, to tell two rows apart | documented |
| `volume-type` | `volumes` | the volume's type in the listing (`base`, `snapshot`) | documented |
| `type` | `volumes` | the type when `volume-type` is missing | fallback |
| `creation-date-time-numeric` | `volumes`, `snapshots` | creation time, seconds since 1970 | documented |
| `snapshots` | `show snapshots` / `snapshots` | the snapshot rows | documented |
| `volume-parent` | `snapshots` **only** | the NAME of the volume the snapshot was taken of; the ownership proof before a snapshot delete. In `volumes` it is a SERIAL and is never read | documented in both, with different meanings |
| `object-name` | every row | a snapshot row is read for its parent only if this is absent or `snapshots` (register 10); a host row is a host if this says `host`, `hosts` or `host-view` | the guide documents it only by example |

### `show maps`

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `volume-view`, `volume-group-view` | `show maps [<volume>]` | the top level of the answer, one entry per volume | `volume-view` documented (Table 149) |
| `volume-view-mappings`, `host-view-mappings` | nested in the above | the mapping rows; also read at the top level if a firmware puts them there | `volume-view-mappings` documented (Table 150) |
| `volume-name`, `volume-serial` | `volume-view` | which volume a nested row belongs to, carried down to each row and used to check that `show maps <volume>` filtered | documented |
| `nickname` | `volume-view-mappings` | `<host>.*` for a host, `<group>.*.*` for a group, an initiator's nickname, or blank. The suffix is dropped before comparing | documented |
| `identifier` | `volume-view-mappings` | the initiator's WWPN or IQN, or `all other initiators` on the placeholder row | documented |
| `access-numeric` | `volume-view-mappings` | `0` (not-mapped) marks the default-mapping placeholder, which is not a mapping and must not be unmapped | documented: 0 not-mapped, 1 no-access, 2 read-only, 3 read-write |
| `access` | `volume-view-mappings` | `not-mapped`, the same test when `access-numeric` is missing | documented |
| `lun` | `volume-view-mappings` | LUNs already in use by a host, so a new mapping takes a free one. A row at host-group level counts as used | documented |
| `host-id`, `host` | `volume-view-mappings` | further names a row may give for whom it belongs to. Not in the basetype. In the `initiator` basetype `host-id` is a host's SERIAL number, so it never matches a name | fallback |

### `show host-groups`

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `host`, `hosts`, `host-view` | `show host-groups` | keys host rows arrive under, at any depth (the answer is a tree: `host-group` → `host` → `initiator`) | `host` documented as embedded in `host-group` |
| `object-name` | `host`, `host-group` | the row's own type decides: a group is never returned as a host | see above |
| `name` | `host` | the host's name, compared exactly and then without case (the array's uniqueness check ignores case) | documented (Table 61) |
| `host-name` | `host-view` | the host's name in that basetype | fallback |
| `durable-id` | `host` | the same host reached down two branches is one host | documented |
| `serial-number` | `host` | the same, when `durable-id` is missing | documented |
| (any value) | `host` and everything nested in it | whether this node's IQN or WWPN is already a member: every value under the host is compared, because the initiator rows' shape is not certain | — |

### `show ports`

| Field | Command / basetype | Read for | State |
|---|---|---|---|
| `port` | `show ports` / `port` | the port rows | documented |
| `media` | `port` | `iSCSI` or `FC(P)` / `FC(L)` / `FC(-)` | documented |
| `port-type` | `port` | `iSCSI` or `FC`; read together with `media` | documented |
| `target-id` | `port` | the iSCSI target's IQN | documented |
| `iqn` | `port` | the IQN when `target-id` is missing or empty | fallback |
| `port-details` | `port` | embedded `iscsi-port` object, where the address is (register 8) | documented |
| `ip-address` | `port`, `iscsi-port` | the iSCSI portal address; `0.0.0.0`, `::` and anything not an address are skipped | documented in `iscsi-port` |
| `primary-ip-address` | `port`, `iscsi-port` | the address when `ip-address` is missing | fallback |
| `status` | `port` | `Not Present`, `Disconnected` or `Error` drops the port | documented |
| `status-numeric` | `port` | read beside `status`: 2 Error, 3 Not Present, 6 Disconnected mean unusable, whichever field says so | documented |
| `health-numeric` | `port` | read beside `health`: 2 Fault means unusable | documented |
| `health` | `port` | `Fault` drops the port | documented |

`show initiators` (rows under `initiator`) is implemented in the client and
not called by the plugin.

---

## Field names the code reads: HPE Nimble / Alletra 5000/6000

The `hpenimble` plugin (`HPE/Nimble/API.pm`, `HPENimblePlugin.pm`) reads
NimbleOS REST v1 objects. **Every row is NOT VERIFIED on an array.**
"Documented" means the field is in HPE's NimbleOS REST API Reference, as the
Python SDK's object documentation reproduces it (spec chapter 13); "SDK
test" means HPE's own SDK tests use it. Nothing here has been read off an
array. `t/16-docs.t` fails when the code reads a field this table does not
name.

### Every request: the envelope

| Field | Object | Read for | State |
|---|---|---|---|
| `data` | every answer | the object, or the rows of a `/detail` listing | documented |
| `totalRows` | a listing | paging: rows are read until this many arrived; a listing that stops short, or whose total changes while it is read, is refused | documented |
| `startRow` | (sent) | the next page's first row | documented |
| `messages` | an error answer | the list of `{code, text, arguments}`; the **code** decides, never the text (rule 30) | documented |
| `code` | `messages[]` | `SM_eexist`, `SM_enoent`, `SM_ealready`, `SM_vol_has_connections` and the rest, matched as codes | documented; the full list is not |
| `text`, `arguments` | `messages[]` | shown to the operator only | documented |
| `session_token` | `tokens` (login) | the `X-Auth-Token` of every later request | documented |
| `job` (202 answer), `object_id`, `state`, `result`, `response` | `jobs` | an asynchronous request: polled until `state` is `done`, and only `result` `succeeded` counts; `object_id` names what was created | documented |

### Group, pools, folders, performance policies

| Field | Object | Read for | State |
|---|---|---|---|
| `group_target_enabled`, `group_target_name` | `groups` | iSCSI needs the Group Scoped Target; `activate_storage` refuses without it, and never changes it | documented |
| `default_iscsi_target_scope` | `groups` | logged with the group settings | documented |
| `iscsi_enabled`, `fc_enabled` | `groups` | refuse a protocol the group reports as disabled | documented |
| `unique_name_enabled` | `groups` | true is refused: the group would transform new volume names | documented |
| `autoclean_unmanaged_snapshots_enabled`, `group_snapshot_ttl` | `groups` | named in the warning when `expiry_after` is refused | documented |
| `version_current` | `groups` | logged once per storage, never branched on | documented |
| `name` | every object | lookup by name, compared exactly on every row (the `?name=` filter is not trusted alone) | documented |
| `capacity`, `usage`, `free_space` | `pools` | `pvesm status`: total, used, free, from one pool row | documented |
| `usage_valid` | `pools` | false: the figures are not reported, and that poll fails rather than show wrong ones | documented |
| `pool_id` | `folders` | `nimble-folder` must be a folder of `nimble-pool`; folder names are unique per pool only | documented |

### Volumes, snapshots, clones

| Field | Object | Read for | State |
|---|---|---|---|
| `size` | `volumes` | the volume's size, in MiB | documented |
| `vol_usage_mapped_bytes`, `total_usage_bytes` | `volumes` | space in use, the first one present | documented |
| `serial_number` | `volumes` | the multipath WWID: `2` + the serial (13.6.1) | documented; the `2` prefix is NOT VERIFIED |
| `online` | `volumes` | whether to take it offline before a delete or a restore | documented |
| `num_connections` | `volumes` | must read 0 before offline; absent means "cannot tell" and refuses | documented |
| `num_snaps` | `volumes` | an empty snapshot listing is checked against it; 0 skips the volume when listing template markers | documented |
| `iscsi_target_scope` | `volumes` | `group` is required before mapping on iSCSI; sent as `group` on create | documented |
| `access_control_records` | `volumes` | checked when the ACR listing is empty | documented |
| `creation_time` | `volumes`, `snapshots` | the snapshot order for the latest-only rollback rule | documented |
| `volcoll_id`, `volcoll_name` | `volumes` | a volume in a volume collection is not rolled back | documented |
| `online_snaps` | `volumes` | a volume with an online snapshot is not rolled back | documented |
| `base_snap_name`, `parent_vol_name` | `volumes` | a clone of this storage's template marker is listed as a linked clone | documented |
| `perfpolicy_id`, `folder_id` | (sent) | on create, from `nimble-perfpolicy` and `nimble-folder` | documented |
| `vol_id`, `vol_name` | `snapshots` | the snapshot listing is filtered by volume, and every row is checked to belong to it | documented; the listing needing a volume is SDK test |

### Initiator groups, access control records, data path

| Field | Object | Read for | State |
|---|---|---|---|
| `access_protocol` | `initiator_groups` | must match `hpe-protocol` | documented |
| `iscsi_initiators`, `fc_initiators` | `initiator_groups` | the members, compared with this node's | documented |
| `iqn` | `iscsi_initiators[]` | an iSCSI member, compared without case | documented |
| `wwpn` | `fc_initiators[]` | an FC member, compared without separators or case | documented |
| `initiator_group_id`, `initiator_group_name` | `access_control_records` | which igroup a record grants; a record with neither grants every initiator | documented |
| `lun` | `access_control_records` | reported, never sent | documented |
| `apply_to` | `access_control_records` | sent as `volume`; read back for the report | documented |
| `snap_id` | `access_control_records` | a record for a snapshot is not a volume mapping | documented |
| `role` | `network_configs` | only the `active` configuration is read | documented |
| `subnet_list`, `label`, `type`, `allow_iscsi` | `network_configs` | which subnets carry iSCSI; `nimble-subnet` names a `label` | documented |
| `array_list`, `nic_list`, `data_ip`, `subnet_label` | `network_configs` | the iSCSI portals | documented |

## How a first tester can help

Phase 6 of this project is replacing the test fixtures with real MSA output.
That needs **an account with the `monitor` role on any MSA 2060, 2062 or
2070** — a reseller's demo unit, a customer's array, an HPE pre-sales lab.
Nothing below changes anything on the array.

The capture is the same HTTPS interface the plugin uses, so the answers are
exactly what the plugin would read. From any Linux machine that can reach the
management port:

```bash
MSA=https://<management-ip>
HASH=$(printf '%s' '<user>_<password>' | sha256sum | cut -d' ' -f1)
KEY=$(curl -sk -H 'dataType: json' "$MSA/api/login/$HASH" \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"][-1]["response"])')

for c in system versions pools disk-groups volumes/details snapshots maps \
         host-groups initiators ports/detail license inquiry sessions; do
    curl -sk -H "sessionKey: $KEY" -H 'dataType: json' "$MSA/api/show/$c" \
        > "show-${c//\//-}.json"
done

curl -sk -H "sessionKey: $KEY" "$MSA/api/exit"     # end the session
```

The last line matters: the array has a limited number of sessions, and one
that is not ended stays until it times out. `show sessions` needs the
`standard` role; with a `monitor` account that file holds a refusal, which is
also useful (it shows a refusal's `return-code`).

If you can, also run on a Linux host that sees one of the array's LUNs:

```bash
multipath -ll
/lib/udev/scsi_id -g -u /dev/sdX          # one of the MSA's sd devices
sg_inq /dev/sdX | head -8
```

Those answer register items 1 and 2 directly, and the JSON answers 4, 6, 8,
9, 10, 12, 13 and 14.

Before sharing, replace what you consider private (system name, contact,
location, IP addresses, serial numbers) **with a consistent placeholder
instead of deleting the field**: the field names and the shape of the answer
are what this project needs, not the values. Keep one volume's `wwn` and the
matching `scsi_id` line unchanged, or changed in the same way, so the WWID
rule can be checked. Send the files through an issue on
[GitHub](https://github.com/jasoncheng7115/jt-pve-storage-hpe/issues), with
the model and the firmware version from `show versions`.

The answers go into `t/fixtures/msa/`, every parser is tested against them,
and each item above is moved out of this register with the firmware it was
observed on.

---

## Manual test matrix

For the first run on an MSA. [FIRST_RUN.md](FIRST_RUN.md) is the
step-by-step version. Record the model, firmware, protocol and plugin version
with each result. **Nothing below has been run.**

| # | Test | Pass criteria | Result |
|---|---|---|---|
| 1 | Install on every node | `pvesm status` unchanged for the other storages | not run |
| 2 | `pvesm add hpemsa` | storage active; host object created as `pve-<cluster>-<node>` | not run |
| 3 | Capacity | matches the MSA's web interface within 1% | not run |
| 4 | Array unreachable | storage goes inactive within `hpe-status-timeout`; other storages unaffected | not run |
| 5 | Create a disk | volume on the array; multipath device on the node with every path | not run |
| 6 | Write and read back | `dd` through `/dev/mapper`, checksums match | not run |
| 7 | Grow a disk | guest sees the new size; the volume grew by the difference, not twice | not run |
| 8 | Snapshot, rollback, delete snapshot | data back at the snapshot state; snapshot gone on the array | not run |
| 9 | Template and linked clone | clone in seconds; the template cannot be deleted while the clone exists | not run |
| 10 | EFI disk, TPM state, cloud-init on an MSA-DP+ pool | each created at 8 GiB, and the task log says so | not run |
| 11 | Delete a disk | volume gone; no device, map or sd path left on any node | not run |
| 12 | Live migration | no I/O interruption; the volume mapped on the target node | not run |
| 13 | Pull one path | I/O continues; the path shows failed and comes back | not run |
| 14 | Node reboot | devices reappear without intervention | not run |
| 15 | `vzdump --mode snapshot` and restore | both succeed; no temporary object left on the array | not run |
| 16 | 65 snapshots without the licence | the 65th is refused, and the message names the licence | not run |
| 17 | Both iSCSI and Fibre Channel | items 2 to 15 on each | not run |

## Before 1.0.0

1.0.0 is the on-hardware release. It needs: the full matrix above on an MSA
2070 (or 2060) over both FC and iSCSI; an answer for every item in the
register; coexistence with jt-pve-storage-dellemc verified on the same node;
and every NOT VERIFIED in these documents still true, or removed.
