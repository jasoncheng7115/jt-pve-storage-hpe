# Testing and Hardware Verification Status

繁體中文：[TESTING_zh-TW.md](TESTING_zh-TW.md)

**No disk has ever been created by this plugin on an HPE MSA, or on an HPE
Nimble or Alletra 5000/6000.** One MSA 2070 FC has answered its login and
refused its `create host` (2026-12-30); the table below says what that
showed. No Nimble has answered anything. There is no MSA simulator (HPE's community answer, 2021), no
NimbleOS simulator this project can use, and the project has neither array
itself. Everything the plugin sends to an array and
everything it reads back was written from HPE's documentation. For the MSA
(`hpemsa`):

- *HPE MSA 2070/2072 CLI Reference Guide*, ED4, September 2026. Its revision
  history says "Updates for IN320R001"; ED2 (July 2025) was the edition for
  IN300R004. The project has not read ED2 or ED3, so on an array still on the
  IN300 firmware line (IN300R007, for example) a command or field added for
  IN320 may be missing. A step 0 capture shows which.
- *HPE MSA 1060/2060/2062 CLI Reference Guide*, ED5, September 2023
- *HPE MSA 2070/2072 Storage Management Guide*, ED1

For HPE Nimble Storage and HPE Alletra 5000/6000 (`hpenimble`, since 0.8.0):

- HPE's *NimbleOS REST API Reference* (the online pages of versions 3.1.0.0,
  4.4.0.0 and 5.2.1.0)
- HPE's own code: the Python and Go SDKs (whose object documentation is
  generated from the REST schema, and whose tests were written against real
  arrays), the Ansible modules, `common-host-libs`
- the OpenStack Cinder driver for Nimble, written largely by Nimble's own
  engineers
- multipath-tools' built-in device table

Chapter 13 of the development specification gives the source of every
NimbleOS fact the code uses, and its 13.9 the questions only an array can
answer.

Every command and every field name below is **NOT VERIFIED** until a real
array has answered it, and stays so in this document until the answer is
recorded here together with the model and firmware it came from.

This document is the register of what is unverified, one register per
family. If you have an MSA, even with a read-only account, the section
[How a first tester can help](#how-a-first-tester-can-help) is the most useful
thing you can do for this project. On a Nimble or an Alletra 5000/6000, it is
step N0 of [FIRST_RUN.md](FIRST_RUN.md#hpe-nimble--alletra-50006000).

Either way, `pve-hpe-api-probe` (installed with the package; see
[FIRST_RUN.md step 0](FIRST_RUN.md#step-0-capture-the-arrays-own-answers-read-only))
makes that capture in one command, without changing anything on the array.
It adds what the plugin's own client makes of the answers and what the node
sees: the SCSI vendor and model strings, the WWIDs, and whether an iSCSI
session carries exactly the target name the array reports. That one run
answers many of the rows below. It has run only against the fake arrays so
far, so no row has been changed by it yet.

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
| Observed on an MSA | one MSA 2070 FC, reported firmware bundle IN300R007, 2026-12-30, from the error a tester sent | the login; `create host initiators <wwpn>,<wwpn> <name>` with bare hex WWPNs is understood; an initiator already in a host is refused with `-10388`; the text of a refusal is in the account's language |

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

**The Nimble family has no such lineage.** Its client is shaped after the
related project's PowerStore family (JSON REST, objects addressed by id,
asynchronous jobs), but no array of the NimbleOS line has run any code of
either project. Its levels of evidence are therefore weaker, and the register
for it says which one each assumption rests on:

| Level | Meaning | Example |
|---|---|---|
| Read in HPE's REST reference | an online page of HPE's NimbleOS REST API Reference documents it | a volume must be offline to be deleted; a clone inherits its parent's access control records |
| HPE's code | HPE's SDKs, Ansible modules or host libraries do it, or HPE's SDK tests (run against real arrays) expect it | the WWID is `2` + the serial number; the restore of an online volume fails |
| Cinder | the OpenStack driver does it | an initiator group is created first and its initiators added one by one |
| Observed on a NimbleOS array | — | **nothing yet** |

---

## What runs without hardware

```bash
make test            # syntax + unit tests + the multipath-flush guard
make unit            # prove -Ilib t/*.t, with state under .test-state/
make unit-nopve      # the suite as CI runs it, on a machine without Proxmox VE
make release-check   # all of the above, plus version consistency
```

`make unit` runs about 7,400 tests on a Proxmox VE node (7,456 at 0.9.3; the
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
| `t/03-multipath.t` | the multipath helpers that do not touch the kernel; the vendor gate needs vendor **and** product, from the same family (an MSA vendor with a Nimble product is nobody's) |
| `t/04-fc.t`, `t/05-state.t` | WWPN handling; WWID tracking and health state, in a temporary directory |
| `t/06-blockbase.t` | operation order: unmap before delete, and the cleanup after a failed map (snapshot purge before a delete is in `t/10` and `t/19`) |
| `t/09-msa-api.t` | the shape of every request the MSA client sends, against a fake user agent |
| `t/10-msa-plugin.t` | the plugin, one method at a time |
| `t/11-imports.t` | source rules Perl does not enforce, full-width punctuation in the Chinese documents, and that no test loads an installed dellemc module |
| `t/12-adverse.t` | a real HTTP server that misbehaves on purpose: accepts and never answers, stops mid-body, answers 200 with HTML. Every case fails quickly, names the storage, never hangs. One section for each family's client |
| `t/13-hostile.t` | corrupt state files, objects this storage does not own, storage ids carrying path traversal or shell metacharacters, sixteen-way concurrent allocation |
| `t/14-parsing.t` | missing, renamed and wrongly typed fields in every parser. A wrong field name must fail safe, not be acted on |
| `t/15-pve-contract.t` | the installed `PVE::Storage::Plugin`, read rather than remembered; both plugins registered beside every installed third-party plugin |
| `t/16-docs.t` | documentation drift, including both field tables below |
| `t/17-coexistence.t` | option names, state directories and node paths that must not collide with jt-pve-storage-dellemc |
| `t/18-fake-msa.t` | the real client over HTTPS against the fake MSA, and that the fake **refuses** the mistakes this family has made before |
| `t/19-msa-lifecycle.t` | a whole VM's life: create, map, snapshot, rollback, template, linked clone, resize, delete, against the fake MSA |
| `t/20-msa-limits.t` | the MSA's own limits: MSA-DP+ minimum size, snapshot licence, 1024 volumes, snapshot retention, 24-byte names |
| `t/21-nimble-naming.t` | Nimble names: every generated name is one the array accepts, decodes back to the input that made it, and is exactly one of volume, snapshot, template marker or temporary clone. About 35 names built to break it, and 16,000 random ones |
| `t/22-nimble-api.t` | the shape of every request the Nimble client sends, against a stub user agent: a write sent once, one fresh login on a 401, refusals recognised by code, a failed job never read as done, every page of a listing, a name filter confirmed, no access control record without an initiator group, `inherit_acl` false on a clone |
| `t/23-fake-nimble.t` | the real client over HTTPS against the fake Nimble; and that the fake **refuses** what NimbleOS is documented to refuse, each refusal proven by sending the mistake on purpose |
| `t/24-nimble-parsing.t` | missing, renamed and wrongly typed fields in every Nimble row: an unknown size is undef, not 0; an unreadable `online` is "not known"; a WWID only from a real serial number; a job with a junk result is not a success |
| `t/25-nimble-plugin.t` | the plugin against a stub client, by the ORDER of its calls: unmap everywhere, a connection count of 0, offline without force, act, back online on a refusal; clone mapping removal; initiator group adoption and refusal; activation refusals |
| `t/26-nimble-lifecycle.t` | a whole VM's life against the fake Nimble, over HTTPS: create, map, snapshot, rollback, template, linked clone, resize, delete. The fake records what must never happen (`force`, an access control record without an initiator group, an inherited mapping left on a clone), and the test asserts none did |
| `t/27-probe.t` | `pve-hpe-api-probe` against both fakes. Every write method of both clients, called on the probe's client with a real object to act on, dies with nothing sent (the fake Nimble's request log and the fake MSA's volumes, hosts and maps prove it); the captures; the session given back; no password, session key or login hash in any file, including when an answer echoes them; the final leak scan on its own; the node view against a fake `/sys`; every command-line option passed |

What these tests cannot tell you: whether the MSA or the NimbleOS group
accepts the requests as written, whether the field names are the ones it
sends, or whether a device ever appears on the node. Only an array can, and
none has yet.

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

### The fake Nimble

`t/fake/nimble.py` is the same idea for NimbleOS: a fake group over real
HTTPS, driven by the real client and transport (`t/23`, `t/26`, and the
Nimble section of `t/12`). It is not a model of NimbleOS; it knows only the
requests this plugin sends, and its value is in what it refuses and in what
it records.

What it refuses, each from spec chapter 13 (and so from HPE's REST
reference, HPE's SDKs or Cinder):

| Refusal | Why it is there |
|---|---|
| Any request without a live `X-Auth-Token` (`401`, `SM_http_unauthorized`); a logout (`DELETE /v1/tokens/<id>`) without one, the session kept; more live sessions than `--max-sessions` (`SM_err_max_sessions_reached`) | a logout that does not carry the token ends nothing, and the array's session limit is real |
| A request argument it does not know (`SM_unexpected_arg`); `inherit_acl` under `--old-inherit-acl`, `expiry_after` under `--old-expiry` | older NimbleOS releases may not know either; the client must fall back and say so |
| A `pageSize` above its maximum (`SM_too_large_page_size`); and it answers listings in small pages | a client that reads one page sees a short listing, which reads as "absent" |
| A name outside the documented rules (215 characters, `[A-Za-z0-9:.-]`, not starting with `-`, `:` or `.`; 64 for an initiator group); a duplicate name | there is no underscore on NimbleOS |
| A size that is not whole MiB; a smaller size without `force` (`SM_vol_size_decreased`) | sizes are MiB and absolute |
| Taking a volume offline while it has a mapping and a simulated connection (`SM_vol_has_connections`), unless `force` | cinder always sends `force`; this plugin must not, and the fake records it if it does |
| Deleting a volume that is online, has an online snapshot (`SM_vol_has_online_snap`), has a cloned snapshot (`SM_vol_has_clone`) or is in a volume collection (`SM_vol_assoc_volcoll`); deleting a cloned snapshot (`SM_snap_has_clone`) | HPE's Delete page: the volume and all its snapshots must be offline |
| Restoring an online volume (`SM_err_vol_not_offline_on_restore`, or `SM_ebusy` with `--restore-busy-code`) | HPE's own tests show the restore of an online volume failing |
| A snapshot listing without a volume filter | HPE's SDK tests always give one |
| An initiator without `initiator_group_id`; an iSCSI initiator without `label`; an FC WWPN not in the colon form; an initiator already in another group (`SM_duplicate_initiator`) | the documented request bodies |
| A folder not in the volume's pool; a performance policy that does not exist | folder names are unique per pool only |
| An operation set to `fail` in its control interface answers `202` and its job finishes `done` / `failed` without having run | HPE's SDK reads a failed job as success; this client must not |

What it does that a careless client would not notice, and records: a clone
**inherits** its parent's access control records unless `inherit_acl` is
false; an access control record without an initiator group is **accepted**
and grants every initiator; `apply_to` defaults to `both`. Between them,
`t/23` and `t/26` assert that none of these was ever sent or left in place,
nor `force`, a `lun`, an `agent_type`, a `pageSize`, or an initiator's
`ip_address` or alias.

What it does **not** know, and therefore does not test:

- **Codes for refusals HPE does not document.** Those whose name starts with
  `FAKE_` are the fake's own (deleting an online volume, an invalid name, a
  snapshot listing without a filter).
- **What a connection is.** The fake counts connections only where a test
  sets them; whether a GST session counts after its record is gone is
  register item N2.
- The LUN the array chooses, the job a real group would make of a request,
  the token's real lifetime, the order of messages in a real error body.
- Anything below the management interface: LUNs, paths, devices.

When the fake and a real group disagree, the group wins and the fake is
corrected.

---

## NOT VERIFIED register

Each item names what the code does until an MSA answers, which is always
chosen to fail safe rather than to act on a guess.

| # | Question | Why it matters | Meanwhile | How to answer it |
|---|---|---|---|---|
| 1 | The SCSI vendor and product strings an MSA 2070/2072 sends | the vendor gate and the multipath drop-in depend on them. multipath-tools 0.11 ships `product "MSA [12]0[4567]0 (SAN\|SAS\|FC\|iSCSI)"`, which does not match a 2072 or a 2062 | the gate requires vendor `HP`/`HPE` **and** a product starting `MSA 1060/2060/2062/2070/2072`; the drop-in `/etc/multipath/conf.d/hpemsa.conf` names the same models | `sg_inq /dev/sdX`; `multipathd show config` |
| 2 | The multipath WWID is `3` + the volume's `wwn` | a wrong rule means a device that is waited for and never found | the rule from the related project's ME client; on the ME4024 the WWID matched `multipath -ll` | `/lib/udev/scsi_id -g -u /dev/sdX` against `show volumes` |
| 3 | Return codes | expected refusals are recognised by code, never by wording | `-10388` (an initiator is already in a host) was **observed on an MSA 2070**, 2026-12-30, with its text in Traditional Chinese. `-10389` (host name in use) is from the ME4024. If the MSA's code differs, creating an existing host fails loudly; it never maps to a wrong host | the code in any refusal; the *Event Descriptions Reference Guide* |
| 3a | The warning range, `-1000` to `-1999` | HPE's guide gives three readings of `return-code` | a warning-range code is success only when `response-type` also says Warning, Info or Success; an Error, or no `response-type`, is a failure | any command that completes with a warning |
| 4 | Whether snapshots count toward the 1024 volumes per system | if they do, a large cluster reaches the ceiling sooner | the pools' `volumes` fields are summed and a warning is logged at 90% | compare `show pools` with `show volumes` and `show snapshots` counts |
| 5 | On an MSA-DP+ pool, whether a volume under 8 GiB is refused or raised | PVE's EFI disk (540672 bytes), TPM state and cloud-init disks (4 MiB) are all under it | the plugin raises the size to 8 GiB itself, and applies 8 GiB also when it cannot tell whether the pool is DP+ | create a 4 MiB volume in a DP+ pool by hand |
| 5a | `raidtype-numeric` 2 / `raidtype` `MSA-DP+` in `show disk-groups pool <pool>` | the DP+ detection | either value is enough; a row naming another pool is dropped | `show disk-groups pool <pool>` |
| 6 | The session limit, the answer when it is reached, and whether `/api/exit` ends a session | the related project's customer met the ME4024's limit at about 190 | the client logs out with `sessionKey` and re-logs in every 15 minutes at most | `show sessions` before and after (needs the `standard` role) |
| 7 | The FC initiator form for `create host`: bare hex WWPNs | the ME4024 accepted bare hex, and an MSA 2070 recognised two of them as initiators it already had in a host (2026-12-30) | bare hex, comma-separated | `create host` on a test host |
| 8 | The iSCSI address sits in `port-details` (the embedded `iscsi-port` basetype), not on the port row | without it there is no portal to log in to | both are read, the port row first; an IPv6 address is bracketed | `show ports detail` on an iSCSI MSA |
| 9 | The licence fields `in-use-snapshots`, `max-snapshots`, `base-max-snapshots`, and whether `max-snapshots` is 0 without a licence | the snapshot-limit message | the licence is named only when the array's own numbers say the limit is reached; `base-max-snapshots` stands in for a zero `max-snapshots` | `show license`, with and without the licence |
| 10 | The `object-name` of a `show snapshots` row | `MSA::API::snapshot_parent` ignores a row whose `object-name` is present and is not `snapshots`, so that a `show volumes` row (whose `volume-parent` is a serial) is never read as one. HPE documents `object-name` only by example, and the example shows it differing from the basetype (basetype `port`, `object-name` `ports`). If an MSA answers `snapshot`, every snapshot is ignored: snapshots do not list, and snapshot deletes are refused. This fails safe, and it would break snapshots | `snapshots` | `show snapshots` with one snapshot present |
| 11 | `show volumes details <name>` finds a snapshot by name | the existence check before a snapshot delete, and the wait for a new linked clone to appear, use it | the 2070 guide lists `snapshot` as a volume type | `show volumes details <snapshot-name>` |
| 12 | How a host in no host group appears in `show host-groups`, whether its `initiator` rows carry the WWPN in `id`, and whether `member-count` is their number | a single-node install's host is in no group; since 0.9.3 an existing host is used only when its members can be read exactly | every row whose `object-name` says `host` is collected at any depth; if the host cannot be read back, its initiators are attached by name and the journal asks for the firmware version | `show host-groups` with an ungrouped host |
| 13 | What `show maps <volume>` answers for a volume with no mapping | the unmap path asks it. HPE: without a parameter, "volumes that are not mapped are not shown", and `not-mapped` rows appear only with `all` | an empty answer, or only the placeholder row, reads as "not mapped" | `show maps <unmapped-volume>` |
| 14 | Capacity in 512-byte blocks in `total-size-numeric` / `total-avail-numeric` | `pvesm status` | the `-numeric` field first; the formatted string (`1996.7GB`, decimal units) only when it is missing | `show pools`, against the web interface |
| 15 | `create volume ... snapshot-retention-priority never-delete ... usage-type virtualization` | every volume is created with both | the parameters in the guide's order | the first `pvesm alloc` |
| 16 | `rollback volume prompt yes snapshot <snap> <volume>`, and a snapshot used as a linked clone is writable and mappable | rollback and linked clones | as the guide documents | `qm rollback`; `qm clone` from a template |
| 17 | Names: 24 bytes for a snapshot on the 2070 (32 on the 2060), 32 for a volume; a dot in a volume name | every name this plugin creates fits in 24 bytes, so storage ids are cut to 6 characters | no dot is ever generated | the first allocation and snapshot |
| 18 | `pattern` matches names that *contain* the string | a listing must not return another storage's volumes as ours | every listing is checked locally as well | `show volumes pattern <prefix>*` |
| 19 | The text of a refused or expired session, in the account's locale | the client re-logs in when the `response` text says the session is invalid, and that match is in English | the client also re-logs in on its own every 15 minutes; keep the plugin account's locale English until this is answered | let a session expire with the account's timeout set short |
| 20 | Access values in `show maps` | the placeholder row is recognised by `access-numeric 0` | HPE documents 0 not-mapped, 1 no-access, 2 read-only, 3 read-write. The related project recorded `1` as read-only on the ME4024; a `no-access` mapping an operator made by hand is treated as a mapping | `show maps` after mapping read-write |
| 21 | MSA 2060, 2062 and 1060 | expected to work; the guide for them (ED5) shows the same commands | none is treated differently | any of them |
| 22 | The `target-id` of an iSCSI port is the exact target name the kernel's session reports | `target` (0.9.1) protects a LUN from PVE 9.3's SAN code only if it equals the session's target name, character for character | the plugin compares `target` with `target-id` and advises; PVE compares it with the session. `t/15` runs PVE's own check with a stubbed session | `show ports` against `iscsiadm -m session`; then the SAN page's Used By column |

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

## NOT VERIFIED register: HPE Nimble / Alletra 5000/6000

Every item is an assumption the `hpenimble` code makes about a NimbleOS
group. Items N1 to N20 are the questions of the development specification's
13.9, in its order of risk; the rest are what the code assumes besides.
Each says what the code does until an array answers, which is always chosen
to fail safe. The steps named in the last column are in
[FIRST_RUN.md](FIRST_RUN.md#hpe-nimble--alletra-50006000).

| # | Question | Why it matters | Meanwhile | How to answer it |
|---|---|---|---|---|
| N1 | The iSCSI LUN of an ordinary volume (`agent_type` `none`) under the Group Scoped Target. HPE's ACR page says an iSCSI LUN "will be 0", and documents 0–2047 only for OpenStackV2 volumes | if every volume is LUN 0 under GST, iSCSI cannot work at all (Cinder switched to `openstackv2` for GST, perhaps for this reason) | no `lun` is sent; the array chooses and the plugin reads it back. `agent_type` is never sent, so it stays `none` | existing records' `lun` (step N0), then step N3 |
| N2 | Under GST, whether an iSCSI session that stays logged in to the group's target counts in a volume's `num_connections` after the volume's last access control record is gone, and how long the count takes to fall | the delete and rollback sequences wait for 0 before taking the volume offline | after removing every record, wait up to 30 seconds for `num_connections` to read 0; refuse if it does not, or if it is not reported. Never `force` | steps N4 and N9 |
| N3 | The host's WWID is `2` + the lower-case `serial_number` (33 characters), from page 0x83's EUI-64 designator, with no NAA designator; the same for snapshots and clones | a wrong rule means a device that is waited for and never found | the WWID is built only from exactly 32 hex digits. Every device action is confirmed by the kernel's identification of the device, so a wrong rule finds nothing; it never finds the wrong device | `scsi_id -g -u`, `sg_inq -p 0x83`, against `serial_number` (steps N0, N3, N12) |
| N4 | What a restore does to snapshots newer than the one restored, and whether the restore makes a snapshot of its own (so that it fails when the snapshot limit is reached) | PVE would go on listing snapshots the group may have discarded | `hpe-rollback-any-snapshot` is 0 by default: only the most recent snapshot can be rolled back to | step N9 |
| N5 | Whether deleting a volume deletes its remaining snapshots (including ones the group made itself) and its access control records | the plugin must not delete an operator's snapshot along with a volume | the delete is refused while the volume has any snapshot this plugin did not make; every record is removed first, by the plugin | step N10 |
| N6 | Whether a clone inherits its parent's access control records, and which NimbleOS releases accept `inherit_acl` | a linked clone would be mapped to every host its template is mapped to | `inherit_acl` false is sent; on `SM_unexpected_arg` the clone is made without it and a warning is logged once. Either way every record on the new clone is removed and the listing read again; a clone that still has one is deleted again, and the clone fails | step N12 |
| N7 | Whether `autoclean_unmanaged_snapshots_enabled` is on by default, and whether `expiry_after` 0 is accepted when a snapshot is created (HPE's 5.2.1.0 Create page does not list it) | every PVE snapshot is unmanaged, so autoclean would delete them after `group_snapshot_ttl` | `expiry_after` 0 is always sent; on `SM_unexpected_arg` the snapshot is made without it and a warning, naming the group's autoclean setting and TTL, is logged once | `groups.json` (step N0), step N8 |
| N8 | The token's idle lifetime; the session limit and the answer when it is reached; whether a refused role is 401 or 403, and its code; the least role the plugin needs | sessions are scarce; a 401 means "invalid token" **or** "the role may not do this" (HPE's Errors page) | a new login every 600 seconds at most; one fresh login and one resend on a 401, and a second 401 is reported as the role or the token, never as an expired session; every session is given back with `DELETE /v1/tokens/<id>` carrying the token; `SM_err_max_sessions_reached` is explained | sessions counted an hour apart ("While it runs"); a test account with a smaller role |
| N9 | Whether one IQN or WWPN can be in two initiator groups; what returns `SM_acl_scope_overlap` | decides what to do when an operator already made an initiator group for the node | an initiator group this plugin did not create is never changed. It is used only in `per-node` mode, when it holds exactly this node's initiators and has this storage's protocol; anything else is refused, naming it. A refusal that might mean "already there" is checked by reading the group back | step N1, on a node an operator already registered |
| N10 | The length, characters and uniqueness scope of an iSCSI initiator's `label` | it is required | the IQN itself, as Cinder does | `initiators.json` after step N1 |
| N11 | The SCSI vendor and product strings, `Nimble` and `Server`, on Nimble Storage and Alletra 5000/6000, FC and iSCSI; the logical and physical block sizes | the device gate and the multipath drop-in need both strings; a 4Kn device breaks PVE's EFI disk | the gate requires vendor `Nimble` **and** product `Server` (multipath-tools' table and HPE's host libraries); nothing is set about block size beyond `nimble-perfpolicy` | `/sys/block/sdX/device/{vendor,model}`, `/sys/block/sdX/queue/*` (steps N0, N3) |
| N12 | `size` is MiB (HPE's SDK says mebibytes, the REST reference megabytes); the smallest volume; whether PVE's EFI disk (540672 bytes, rounded up to 1 MiB) can be created | every size | whole MiB, rounded up; no minimum is applied on this family | step N6 |
| N13 | Which operations answer `202` (create, clone, snapshot, resize, map, delete) | a snapshot runs inside PVE's guest filesystem freeze, so a job there is time the guest is frozen | every `202` is followed to its job; it counts as done only when `state` is `done` **and** `result` is `succeeded`; a job not finished after 300 seconds, or one that cannot be read, is "outcome not known", never success | steps N8 and N14 |
| N14 | The real error body: the order of `messages`, `code` and `severity`, where the protocol code and the detail code sit | expected refusals are recognised by code | the codes of **every** message are collected into a set and matched there, never the text; a 404 means "absent" only with the array's own `messages` body; a GET answered with `messages` is refused as partial | `not-found.json` (step N0); every refusal message |
| N15 | What `unique_name_enabled` does to a name, and when | the plugin finds every volume by the name it chose | activation is refused while it is true; a volume created under another name than the one asked for is deleted again and the create fails | `groups.json` |
| N16 | Whether `iscsi_automatic_connection_method` and `iscsi_connection_rebalancing` redirect or cut sessions logged in directly to each data address | dropped sessions are path failures | the plugin logs in to each data address of the active network configuration on subnets that carry iSCSI (`type` with `data`, or `allow_iscsi`), never to the discovery address; `no_path_retry` is a number | "While it runs" |
| N17 | How long a controller failover interrupts every path, on iSCSI and FC | decides `no_path_retry` | the drop-in `hpenimble.conf` writes `no_path_retry 30` and `dev_loss_tmo 180`. multipath-tools' built-in `no_path_retry queue` and HPE's recommended `dev_loss_tmo infinity` are not used (rule 4: queued I/O with every path down hangs processes) | step N16 |
| N18 | Whether `?name=` matches exactly, and whether it ignores case; whether names are case-sensitive | lookups by name | every row is compared exactly; a miss is confirmed against the unfiltered listing, and a hit there is logged once ("Please report it") | `name-filter*.json` (step N0) |
| N19 | Whether a snapshot name is unique per volume or per group | a duplicate refusal | this plugin's snapshot names carry their volume's name, so no two of them are the same in either scope | — |
| N20 | What a group that enforces encryption answers to a create without a cipher | creates fail | nothing is sent about encryption; `SM_encryption_group_cipher_override` is explained in the message | a create on such a group |
| N21 | The refusal of a restore of an online volume: `SM_err_vol_not_offline_on_restore` (HPE's Go SDK), `SM_vol_not_offline_on_restore` (HPE's own SDK test), or `SM_ebusy` on older NimbleOS | explaining a refused restore | the volume is always taken offline first, so none of them is expected; both spellings carry the same hint, and no decision depends on any of them | the first restore refused on a real group |
| N22 | The name rules: at most 215 characters for a volume or snapshot, `[A-Za-z0-9:.-]`, not starting with `-`, `:` or `.`; at most 64 for an initiator group; no underscore | every name this plugin creates | `_` becomes `.`, `:` is never generated, nothing is shortened; a PVE snapshot name outside PVE's own alphabet is refused, not substituted. See [NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md) | the first allocation and snapshot |
| N23 | The filters `pool_id`, `vol_id` (volumes, snapshots, access control records) and `role` filter as documented; a snapshot listing needs a volume | a filter that returns nothing reads as "absent" | each filtered answer is checked row by row; an empty one is read again unfiltered (volumes), against `num_snaps` and with `vol_name` (snapshots), or against the volume row's own `access_control_records`, and a difference is logged once ("Please report it") | the journal while it runs |
| N24 | The login answer: `201`, `data.session_token` of 31–32 alphanumerics, `data.id`; the logout by id | sessions | a token of 8–256 alphanumerics is accepted; without an id the session cannot be given back, which is logged once | step N0 |
| N25 | A volume's `online`, `num_connections`, `online_snaps`, `volcoll_id` are what HPE documents | the delete and rollback sequences | an `online` that cannot be read counts as online (the volume is taken offline anyway); a missing `num_connections` refuses; a volume in a volume collection, or with an online snapshot, is not rolled back | step N3, N9 |
| N26 | FC: an initiator is added as a WWPN in the colon form `aa:bb:...`; the group's FC target exports every volume | the FC data path | the colon form is sent, and WWPNs are compared without separators or case on both sides | an FC group |
| N27 | Which NimbleOS releases and models carry what this plugin uses: GST, `inherit_acl`, `expiry_after`; HPE's SDKs cover NimbleOS 5.0 and later; Alletra 5000/6000 run NimbleOS 6.x | older CS-series arrays may lack them | nothing branches on the version: the code reads fields and codes. `version_current` is logged once per storage | `groups.json` from as many releases as possible |
| N28 | The field names in the table below | every row the plugin reads | an unreadable value is "not known", and a destructive path refuses on it (`t/24`) | step N0 |
| N29 | `group_target_name` is the exact target name the kernel's session reports under GST | as row 22 of the MSA register: `target` protects nothing if the two differ | as row 22 | `groups.json` against `iscsiadm -m session`; the SAN page's Used By column |

Not supported, rather than unverified: a Volume Scoped Target (iSCSI through
per-volume targets), multi-tenant access on port 443, Peer Persistence
(synchronous replication), and volume collections, which the plugin never
creates: it refuses to roll back a member of one, and the array refuses to
delete one (`SM_vol_assoc_volcoll`).

**SAS is not implemented** on this family either.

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
| `initiator`, `initiators` / `id`, `member-count` | `show host-groups`, inside a host row | who is in an existing host: it is used only when every member is this node's. A member without an `id`, or a number of members other than `member-count`, and the host is not used | `initiator`, `id` and `member-count` documented (Tables 61 and 66); `initiators` is not |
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

**The shortest way, on either family:** `pve-hpe-api-probe`, described in
step 0 of [FIRST_RUN.md](FIRST_RUN.md#step-0-capture-the-arrays-own-answers-read-only).
One command, read-only, with the redaction done for you; send the archive it
writes. The commands below are the same capture by hand, for when nothing can
be installed.

**On a Nimble Storage or Alletra 5000/6000 group:** step N0 of
[FIRST_RUN.md](FIRST_RUN.md#hpe-nimble--alletra-50006000) is the read-only
capture, over the same REST interface the plugin uses. It answers register
items N1 (from existing records), N3, N11, N14, N15, N18, N24 and N28, and
part of N7 and N16, without installing anything. The rest of this section is
about the MSA.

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

For the first run on a Nimble Storage or Alletra 5000/6000 group
([FIRST_RUN.md](FIRST_RUN.md#hpe-nimble--alletra-50006000) has the steps).
**Nothing below has been run.**

| # | Test | Pass criteria | Result |
|---|---|---|---|
| N1 | `pvesm add hpenimble` | storage active; initiator group `pve-<cluster>-<node>` with this node's initiators; on iSCSI, sessions to `group_target_name` | not run |
| N2 | Capacity | matches the pool in the GUI within 1% | not run |
| N3 | Group unreachable | storage goes inactive within `hpe-status-timeout`; other storages unaffected | not run |
| N4 | Create two disks | two volumes with different LUNs; a multipath device for each, every path present | not run |
| N5 | Write and read back | `dd` through `/dev/mapper`, checksums match | not run |
| N6 | Delete a disk | volume gone within 30 seconds of the unmap; no device, map or sd path left | not run |
| N7 | Size units, EFI disk | a 4 MiB volume is 4194304 bytes on the node; the EFI disk is created | not run |
| N8 | Grow a disk | guest sees the new size | not run |
| N9 | Snapshot | snapshot offline, `expiry_after` 0, no warning | not run |
| N10 | Rollback | data back at the snapshot state; volume online afterwards; newer snapshots' fate recorded | not run |
| N11 | Template and linked clone | clone in seconds; no inherited access control record; the template cannot be deleted while the clone exists | not run |
| N12 | `vzdump --mode snapshot` and restore | both succeed; no temporary clone left | not run |
| N13 | Live migration | no I/O interruption; records to both nodes' initiator groups | not run |
| N14 | Controller failover | I/O resumes; time with every path down recorded | not run |
| N15 | Sessions over a day | the plugin's session count stays flat | not run |
| N16 | Both iSCSI and Fibre Channel | N1 to N14 on each | not run |

## Before 1.0.0

1.0.0 is the on-hardware release. It needs: the full matrix above on an MSA
2070 (or 2060) over both FC and iSCSI; an answer for every item in the
register; coexistence with jt-pve-storage-dellemc verified on the same node;
and every NOT VERIFIED in these documents still true, or removed.

For `hpenimble`, verification on hardware means the same: its matrix on a
Nimble Storage or Alletra 5000/6000 group over FC and iSCSI, and an answer
for every item in its register.
