# Release Test Plan

繁體中文：[RELEASE_TESTING_zh-TW.md](RELEASE_TESTING_zh-TW.md)

Every release runs this plan, in full, before it is published. Stages 1 to 4
need no array and must pass on every release without exception. Stage 5
needs an HPE MSA, and for the `hpenimble` type an HPE Nimble or Alletra
5000/6000. Until one is available it is recorded as **not run** in
the release notes, never skipped silently: what was tested and what was not
is part of what a release says.

Each step is judged by its **exit status**, not by searching its output for
a word that looks like success.

---

## Stage 1 — Automated checks

```bash
make release-check
```

It ends with `Stage 1 passed. The remaining stages are in
docs/RELEASE_TESTING.md.` and runs, all of which must pass:

| Check | What it catches |
|---|---|
| `make check-multipath-flush` | a node-wide multipath flush, or a node-wide map removal, anywhere in the tree. Prose that forbids one must say so (never / 不得 / 不要 / 不會 / 絕不 / 禁止) |
| `make syntax` | a module that does not compile |
| `make unit` | every unit test, with state under `.test-state/`, never the node's own `/var/lib/pve-storage-hpe` |
| `make unit-nopve` | the suite and the syntax check as they run without Proxmox VE, which is what CI is |
| version consistency | `Makefile` `VERSION`, `debian/changelog` and `our $VERSION` in `HPEMSAPlugin.pm` and `HPENimblePlugin.pm` disagreeing |
| changelogs | no entry for the version in `CHANGELOG.md` or `CHANGELOG_zh-TW.md` |
| READMEs | either README naming an older version |
| documentation site | `docs/index.html`'s badge, changelog entry and unit-test count disagreeing with the release |

`perl -c` compiles a call to an undefined subroutine without complaint, so
`make syntax` alone is not enough; `t/11-imports.t` covers what it misses.

Not part of `release-check`, but worth reading before a release:

```bash
make critic          # perlcritic at severity 4
```

---

## Stage 2 — Package

```bash
make deb
dpkg-deb -c ../jt-pve-storage-hpe_*_all.deb | grep perl5
```

Expected: `PVE/Storage/Custom/HPEMSAPlugin.pm`,
`PVE/Storage/Custom/HPENimblePlugin.pm` and the `PVE/Storage/Custom/HPE/`
tree (`Common/`, `MSA/` and `Nimble/`), and **nothing** under
`Custom/DellEMC/` or named `Dell*Plugin.pm`.

```bash
dpkg-deb -I ../jt-pve-storage-hpe_*_all.deb | grep -E 'Version|Depends'
```

Expected: the version matches `debian/changelog`; Depends lists `proxmox-ve`
(or `pve-manager`) 9.1 or later, `libwww-perl`, `liblwp-protocol-https-perl`,
`libjson-perl`, `liburi-perl`, `open-iscsi`, `multipath-tools`, `sg3-utils`
and `psmisc`.

Copy the package into `releases/`. Every release's `.deb` stays there; a new
one is added, never replaces an old one.

---

## Stage 3 — Install on a Proxmox VE node

Use a node that already has other storages, ideally including
jt-pve-storage-dellemc's. The point of this stage is that installing this
package changes nothing for them.

```bash
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_<version>_all.deb
pvesm status > /tmp/after.txt
diff /tmp/before.txt /tmp/after.txt
```

Expected: postinst prints the multipath safety rules and reloads the PVE
services without error, and **the diff shows no storage changing state**. A
duplicate property name in a plugin makes `PVE::SectionConfig::init` die,
which takes down every storage on the node, not only this one. This diff is
the most important check in the plan.

### 3.1 The type registers

```bash
perl -e 'use PVE::Storage;
  my $p = PVE::Storage::Plugin->private()->{plugins};
  print join(", ", grep { /hpe|dell/ } sort keys %$p), "\n";'
```

Expected: `hpemsa` and `hpenimble`, beside the `dell*` types if
jt-pve-storage-dellemc is installed.

### 3.2 Schema validation

```bash
pvesm add hpemsa t1 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p
# Expected: refused, missing value for required option 'msa-pool'

pvesm add hpemsa t2 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p \
    --msa-pool A --msa-tier-affinity bogus
# Expected: refused, 'bogus' is not in the enumeration

pvesm add hpemsa t3 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p \
    --msa-pool A --hpe-protocol sas
# Expected: refused; the protocol enumeration is iscsi and fc only

pvesm add hpenimble t4 --hpe-portal 192.0.2.2 --hpe-username u --hpe-password p
# Expected: refused, missing value for required option 'nimble-pool'

pvesm add hpenimble t5 --hpe-portal 192.0.2.2 --hpe-username u --hpe-password p \
    --nimble-pool default --msa-pool A
# Expected: refused; msa-pool is not an option of the hpenimble type
```

None of these may leave an entry in `/etc/pve/storage.cfg`.

### 3.3 An unreachable array fails cleanly

```bash
pvesm add hpemsa blackhole --hpe-portal 192.0.2.1 --msa-pool A \
    --hpe-username u --hpe-password p --hpe-status-timeout 2 \
    --content images --disable 1
pvesm set blackhole --disable 0
time pvesm status
journalctl -u pvestatd --since -3min | grep hpe
pvesm remove blackhole
```

Expected: every other storage stays `active`; `pvesm status` grows by about
the timeout and no more; the journal carries one outage line naming the
storage, with the real elapsed time. A slow storage must not starve its
neighbours; `hpe-status-timeout` is what prevents it. (On the related
project's node this measured 1.22 s before and 3.12 s after.)

The same for the `hpenimble` type, whose client speaks NimbleOS REST on port
5392 (the plugin's default). Nothing listens at the documentation address
192.0.2.2, so this measures the timeout, not a refusal:

```bash
pvesm add hpenimble blackhole2 --hpe-portal 192.0.2.2 --nimble-pool default \
    --hpe-username u --hpe-password p --hpe-status-timeout 2 \
    --content images --disable 1
pvesm set blackhole2 --disable 0
time pvesm status
journalctl -u pvestatd --since -3min | grep hpe
pvesm remove blackhole2
```

Expected: the same as for the MSA. The other storages stay `active`,
`pvesm status` grows by about the timeout and no more, and the journal
carries one outage line naming `blackhole2`. Nothing reaches the group, so
none of the group checks (Group Scoped Target, `unique_name_enabled`) is
reached either; the activation stops at the first request.

---

## Stage 4 — Coexistence with jt-pve-storage-dellemc

The same node is likely to run both packages. Both descend from the same
code, so a missed rename damages the other package rather than this one.

| Check | Expected |
|---|---|
| `prove -Ilib t/15-pve-contract.t t/17-coexistence.t` on a node with both installed | both plugins registered in one process and the schema built; no shared option name |
| `make uninstall` from this tree | `/usr/share/perl5/PVE/Storage/Custom/DellEMC/` and `DellPowerVaultPlugin.pm` still present |
| `apt purge jt-pve-storage-hpe` | `/var/lib/pve-storage-dellemc`, `/var/run/pve-storage-dellemc` and dellemc's modules still present; `pvesm status` unchanged for dellemc's storages |
| reinstall this package, then `apt purge jt-pve-storage-dellemc` | `/var/lib/pve-storage-hpe`, `/var/run/pve-storage-hpe` and this package's modules still present |
| reinstall dellemc afterwards | both packages installed, `pvesm status` as it was at the start of stage 3 |
| `/etc/multipath/conf.d/` | this package writes `hpemsa.conf` and `hpenimble.conf` only (each when a storage of that type is active), never a `pve-*.conf` (Proxmox VE 9.3's) or dellemc's file |

`t/00-packaging.t` checks the uninstall and purge paths statically on every
run. This stage checks them on the node, because a static test cannot see
what `dpkg` does.

### The audit before a release

Before stage 5 and before publishing, the change since the previous release
is read against the project's audit checklist and data-safety questions:
does "could not determine" reach a destructive action as "safe"; is "the
array did not answer" kept apart from "the array said no"; is every
multipath operation scoped to one named map or path; is anything on the
`status()` or `activate_storage` path making a per-object array call or
changing node state; is an expected refusal recognised by its return code
rather than its wording. A release whose change touches a destructive path
and has not had that reading is not ready.

---

## Stage 5 — On hardware

Only meaningful with a real array. **No MSA and no Nimble or Alletra
5000/6000 has been available to this project; this stage has never run, for
either type.** Record it as *not run*, per type, in the release notes until
it has.

The full matrix is in [TESTING.md](TESTING.md); the first time an MSA is
available, run it in full, then [FIRST_RUN.md](FIRST_RUN.md). For a later
release that only changes shared code, the subset below.

### 5.1 Subset for a shared-code change

| # | Test | Pass criteria |
|---|---|---|
| 1 | `pvesm status` | capacity matches the MSA's web interface within 1% |
| 2 | Create a disk | volume on the array; device on the node with every path |
| 3 | Write and read back | `dd` in and out through `/dev/mapper`, checksums match |
| 4 | Snapshot, then roll back | data returns to the snapshot state |
| 5 | Linked clone from a template | completes in seconds |
| 6 | Delete the disk | volume gone; no device, map or sd path left behind |
| 7 | Live migration | completes with no I/O interruption |
| 8 | Pull one path | I/O continues; the path shows failed |
| 9 | Reboot a node | devices reappear without intervention |

### 5.2 MSA-specific

| # | Test | Pass criteria |
|---|---|---|
| 10 | Create a UEFI VM with a TPM on an MSA-DP+ pool | the EFI disk (540672 bytes) and TPM state are created at 8 GiB, and the task log says so. Then by hand: what the array does with a 4 MiB `create volume` in that pool, refuse or raise. Record which |
| 11 | Snapshot past 64 without the Advanced Data Services licence | refused, and the message names the licence; `show license` agrees |
| 12 | Count volumes and snapshots, compare with `show pools` `volumes` | answers whether snapshots count toward the 1024 per system |
| 13 | `show volumes details <volume>` on a new disk | `snapshot-retention-priority` is `never-delete` (or the configured `msa-snapshot-retention`) |
| 14 | Add a second storage whose id shares its first 6 characters with the first | refused at `pvesm add`, naming the collision |
| 15 | `sg_inq` on an MSA device; `/lib/udev/scsi_id -g -u` against the volume's `wwn` | the vendor/product strings and the WWID rule recorded in TESTING.md |
| 16 | `show sessions` (standard role) before and after a day of polling | the session count does not grow |

### 5.3 Nimble-specific

**Not run: no Nimble or Alletra 5000/6000 has been available.** The
`hpenimble` type has never met an array, so its first run is the whole of
[FIRST_RUN.md's Nimble part](FIRST_RUN.md#hpe-nimble--alletra-50006000),
starting with its read-only capture, rather than a subset. Its stages follow
the questions of spec chapter 13.9 in order of risk: the LUN a group-scoped
iSCSI mapping gets, whether the connection count reaches 0 after an unmap,
the WWID rule, what a restore does to newer snapshots, and the rest. Until
that has run, rows 1 to 9 above say nothing about `hpenimble`.

After a first run, a later release that changes `HPENimblePlugin.pm` or
`HPE/Nimble/` repeats rows 1 to 9 on a Nimble, plus:

| # | Test | Pass criteria |
|---|---|---|
| N1 | Delete a disk whose VM is stopped | deleted without `force`; the task log shows no refusal over connections |
| N2 | Roll back a disk | restored, the volume online again, and the guest starts on its device |
| N3 | Linked clone from a template | the clone carries none of the template's access control records; the journal has no `inherit_acl` warning |
| N4 | Snapshot on a group with `autoclean_unmanaged_snapshots_enabled` | the snapshot carries `expiry_after` 0, or the journal carries the warning |
| N5 | Management sessions (`GET /v1/tokens`) before and after a day of polling | the count does not grow |

### 5.4 Soak, before 1.0.0 only

- 72 hours of `pvestatd` polling with no false `inactive` and no error
  accumulating in the journal
- management network cut for 10 minutes and restored: the storage returns to
  `active` on its own and running VMs see no I/O interruption

---

## Stage 6 — Publish

Only after stages 1 to 4 pass and stage 5 is either done or recorded as not
run.

```bash
# 1. Version. The patch number increments per release and runs to .99
#    before the minor number moves. Every 0.x is a prerelease.
#    Debian version 0.5.1~beta1; git tag v0.5.1-beta1 ('~' is not legal in a tag).
#    In step:
#      Makefile                                   VERSION
#      debian/changelog                           a new entry at the top
#      lib/PVE/Storage/Custom/HPEMSAPlugin.pm     our $VERSION
#      lib/PVE/Storage/Custom/HPENimblePlugin.pm  our $VERSION
#    and by hand:
#      README.md, README_zh-TW.md
#      CHANGELOG.md, CHANGELOG_zh-TW.md
#      docs/index.html   badge, changelog entry, unit-test count
#
# 2. Re-run the checks with the new version in place
make release-check

# 3. Build, and keep the package
make deb
cp ../jt-pve-storage-hpe_<version>-1_all.deb releases/

# 4. Commit, tag, push
git add -A && git commit
git tag -a v<version> -m 'Release <version>'
git push origin main --tags
```

The tag triggers a GitHub release with the same `.deb` attached. The workflow
refuses to publish when the tag and `debian/changelog` disagree.

### After publishing

```bash
apt install ./jt-pve-storage-hpe_<version>-1_all.deb   # the published file
pvesm status                                           # every storage still active
```
