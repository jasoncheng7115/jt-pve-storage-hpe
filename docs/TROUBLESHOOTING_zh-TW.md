# 疑難排解

English: [TROUBLESHOOTING.md](TROUBLESHOOTING.md)

本外掛從未在 HPE MSA 上執行過。下面每一則面向儲存伺服器的訊息，都是依 HPE 的 CLI Reference Guide 寫成、再用假 MSA 測過的，所以訊息若和您看到的情況對不上，訊息本身就可能是缺陷。失敗若落在 [TESTING_zh-TW.md](TESTING_zh-TW.md) 列出的欄位或行為上，請先看那裡；能下定論的是儲存伺服器自己的 JSON 輸出（擷取方式見 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)）。

## 訊息在哪裡

本外掛的訊息有三種形式：

| 形式 | 來源 | 範例 |
|---|---|---|
| `[hpemsa:<storeid>] ...` | MSA 用戶端：登入、指令、儲存伺服器的回答 | `[hpemsa:msa1] command 'create volume ...' failed: ...` |
| `hpe: [ERROR\|WARNING\|INFO] storage '<storeid>' ...` | 狀態輪詢的健康紀錄 | `hpe: [ERROR] storage 'msa1' OUTAGE - ...` |
| `Storage '<storeid>': ...` 以及一般句子 | 外掛本身 | `Storage 'msa1': the array reports 930 volumes ...` |

輪詢路徑上的訊息寫進 `pvestatd` 的 journal；和單一操作有關的訊息（建立磁碟、快照、倒回）寫進該操作在 GUI 中的作業紀錄，以及 `pvedaemon` 的 journal。

```bash
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -iE 'hpe|<storeid>'
```

描述持續狀態的警告，每個儲存每小時只寫一次，不會每次輪詢都寫，所以一分鐘後沒再出現，不代表狀況已經解除。

---

## 出現 `Parameter verification failed (400)` 或 `No such storage`

該節點沒有安裝套件。叢集內**每一台**節點都要安裝：`/etc/pve/storage.cfg` 是全叢集共用的，外掛程式碼不是。

```bash
dpkg -l jt-pve-storage-hpe
```

安裝或升級之後，請在每台節點執行 `systemctl restart pvestatd pvedaemon pveproxy`。reload 無法可靠地替換已經載入的 Perl 模組。

---

## 儲存顯示 `inactive`

`inactive` 表示健康輪詢失敗。它**不會**影響執行中的 VM：那些 VM 的裝置仍然對應著，它們的 I/O 完全不經過管理網路。

```bash
journalctl -t pvestatd -n 100 | grep -i hpe
```

依值得檢查的順序：

1. **帳號密碼。** `authentication failed. The hashed login was refused (...) and so was HTTP Basic (...)`。外掛先試 HPE 的 SHA-256 登入，再試 HTTP Basic（SHA-256 方式不支援 LDAP 帳號）。請檢查 `hpe-username`、`/etc/pve/priv/storage/<storeid>.pw` 裡的密碼，以及帳號沒有被鎖定。HTTPS API 需要帳號 `interfaces` 中的哪一項，HPE 手冊沒有寫明（NOT VERIFIED）；請先用預設值 `cli,wbi`。
2. **管理網路。** `authentication failed: no management address is answering`。請從**那一台**節點確認 `hpe-portal` 裡每個位址都有 HTTPS 回應。MSA 沒有浮動的管理位址，所以兩個控制器都要列；只列一個的話，控制器容錯移轉時，即使資料路徑正常，儲存也會變成 `inactive`。
3. **儲存伺服器回應慢。** 健康路徑只給 `hpe-status-timeout` 秒（預設 5 秒），而且只試一次。儲存在某次輪詢變成 `inactive`、下一次又恢復，就是這個情況；若持續發生再調高逾時。
4. **沒有可用的資料路徑。** 見下面 iSCSI 與 FC 的段落。

失敗持續 30 秒之後，journal 會出現一行，帶著經過的時間與儲存伺服器最後的回答，之後最多每 30 秒重複一次：

```
hpe: [ERROR] storage 'msa1' OUTAGE - the array API has been unreachable for 41s (3 failed attempt(s)). Last error: ...
hpe: [INFO] storage 'msa1' RECOVERED - the array API is reachable again after 95s.
```

它回報的是時間而不是輪詢次數，因為 PVE 會暫停輪詢已標為 inactive 的儲存。中斷紀錄存在期間，啟用會直接以 `Storage '<storeid>' is unreachable at <portal>; see the OUTAGE record in this log` 失敗，不再重新等一次逾時。

如果**其他**儲存也在同一時間變成 `inactive`，請懷疑是這個儲存太慢：PVE 依序輪詢各個儲存，一個慢的會拖累其他。`hpe-status-timeout` 就是用來限制這件事的。

---

## `Cannot reach the array at <portal> for storage '<storeid>': ...`

啟用時無法和儲存伺服器溝通。冒號後面是用戶端的訊息，通常是上面兩種 `authentication failed` 之一，或是 `command '...' failed:` 接著儲存伺服器自己的說法與 `(return code N)`。回傳碼是 HPE 的，外掛只讀取它，回報時請一併附上。

---

## Pool 與容量

**`pool 'X' does not exist on this array. Available pools: A, B`。** `msa-pool` 要寫成儲存伺服器上的 pool 名稱（虛擬儲存的 MSA 上是 `A` 或 `B`）。既有的儲存不能修改它，因為它是這個儲存身分的一部分。如果還沒有建立任何磁碟區，請移除這個儲存，再用正確的 pool 重新加入。

**`the array reported no pools. Create a pool before using this storage.`** 如字面：MSA 上還沒有虛擬 pool。

**`could not read usable capacity figures from 'show pools'`。** 外掛從 `pools` basetype 讀 `total-size` 與 `total-avail`（以及它們的 `-numeric` 形式）。這是還沒有在真正的 MSA 上核對過的欄位之一。請提供 `show pools` 的 JSON 輸出（見 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)）。

**`hpe: [WARNING] storage '<storeid>' capacity high - 91.2% used (>= 90% of the pool).`**，以及 95% 時的 `capacity CRITICAL`。最多每小時一次。請釋出空間或擴充 pool。

---

## Storage id 與名稱

本外掛在儲存伺服器上建立的每個名稱都在 **24 bytes** 以內，這是 MSA 2070 快照名稱的上限，而連結複製是以快照的形式建立的。所以磁碟區名稱只放得進 storage id 的**前 6 個字元**，其中的標點符號會轉成 `_`：

| Storage id | 磁碟區名稱前置字串 |
|---|---|
| `msa1` | `pve-msa1-` |
| `msa1234` | `pve-msa123-` |
| `msa123x` | `pve-msa123-`（相同） |
| `msa-1`、`msa.1` | `pve-msa_1-`（相同） |

### `Storage '<storeid>' would use the same volume-name prefix as the existing storage '<other>'`

同一節點上的兩個這種類型的儲存，會共用每一個磁碟區名稱：各自會列出對方的磁碟，從其中一個刪除磁碟，等於從另一個刪除。訊息解釋了標點符號的轉換；在這個系列上更常見的成因是上表的 6 字元截斷，訊息並沒有提到。請選一個 storage id，讓它的前 6 個字元（標點轉換之後）和其他 `hpemsa` 儲存都不同。

這項檢查只看得到本叢集 `storage.cfg` 裡的儲存。兩個 Proxmox 叢集以相同的 storage id 接到同一台 MSA，這裡偵測不到；請在建立時給每個叢集各自的 `hpe-name-prefix`。

### `Storage '<storeid>': the array already has N volume(s) under this storage's prefix`

`pvesm add` 時的警告。如果這個儲存以前就存在，或已在本叢集的另一台節點加入過，那些就是它自己的磁碟區。如果它們屬於**另一個**使用相同 storage id 的 Proxmox 叢集，兩個叢集現在在儲存伺服器上共用同一個命名空間：請移除這個儲存，換一個 id 再加入。

### `'hpe-name-prefix X' does not fit` 或 `Generated name '...' is N bytes`

這個儲存可能需要的最長名稱（VMID 999999999、磁碟 99）放不進 24 bytes。storage id 為 6 個字元時，預設前置字串 `pve` 已經是放得下的最長長度。請改用較短的前置字串或較短的 storage id。

### 快照名稱會縮短為 15 個字元

PVE 快照在儲存伺服器上的名稱是 `{tag}{key}-{snapname}`：前 8 個字元識別儲存與磁碟區，接一個連字號，再接快照本身的名稱，縮短到剩下的 15 個字元。`before-upgrade-2026` 會存成 `before-upgrade`。查詢、倒回與刪除都使用同樣的縮短形式，所以功能正常，只有一個後果：

**`Snapshot 'before-upgrade-2' already exists for volume '...'`**，而 PVE 並沒有列出這個快照，代表已經有一個快照的前 15 個字元與它相同（這裡是 `before-upgrade-1`）。請讓快照名稱在前 15 個字元內就有所不同。

### `Volume 'pve-...-st-...' already exists on the array. Its name was shortened to fit the array's limit, so it may belong to another snapshot of VM N and is not reclaimed.`

保存快照 RAM 狀態的磁碟區，在快照名稱放得進 24 bytes 剩下的空間時，名稱是 `pve-<storeid>-<vmid>-st-<snapname>`（`msa1` 搭配 3 位數 VMID 時是 8 個字元，6 個字元的 storage id 時是 6 個字元）。較長的名稱會以整個快照名稱的十六進位摘要取代，摘要剛好填滿這個空間，所以開頭相同的兩個名稱，例如 `before-upgrade` 與 `before-update`，會得到不同的磁碟區。詳見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

同一個儲存伺服器名稱的 RAM 狀態磁碟區已經存在時，只有名稱是原樣形式，外掛才會刪除並重建它：這證明它是為同一個快照名稱建立的；而 PVE 不允許同名的第二個快照，所以它是某次失敗留下的。摘要形式的名稱證明不了這一點，所以改為拒絕。0.6.0 之前名稱會被截短，拍第二個包含 RAM、而名稱開頭與先前某個快照相同的快照時，會刪掉先前那個快照的 RAM 狀態。

請在儲存伺服器上查看這個磁碟區（`show volumes <名稱>`）。如果 PVE 裡這台 VM 沒有任何包含 RAM 的快照對應到這個摘要，它就是殘留物：在儲存伺服器上刪除它，再拍一次快照。否則請換一個快照名稱。

---

## iSCSI

**`No iSCSI portal of storage '<storeid>' is reachable from this node.`** 訊息會列出哪些無法連線（在 `hpe-portal-probe-timeout` 內沒有 TCP 回應）、哪些拒絕登入。請檢查這台節點的 iSCSI 介面與儲存伺服器主機連接埠之間的網路，或用 `pvesm set <storeid> --nodes` 把儲存限定在連得到的節點。

**`The array returned no iSCSI target portals for storage '<storeid>'.`** portal 是從 `show ports` 讀出的：每個連接埠資料列內嵌的 `iscsi-port` 細節（`port-details`），HPE 手冊把 `ip-address` 放在那裡。可能是沒有任何主機連接埠設定為 iSCSI，也可能是欄位不在手冊說的位置（NOT VERIFIED）。請提供 `show ports detail` 的 JSON。

**`skipping N iSCSI port(s) the array reports as not usable: ...`。** 儲存伺服器回報為斷線或沒有位址的連接埠。沒接線的連接埠出現這行是正常的；在儲存伺服器上停用它們，這行就會消失。

**`Skipped N unreachable iSCSI portal(s)`／`Deferred login to N iSCSI portal(s)`。** 部分路徑斷線或回應慢；儲存靠其他路徑運作。請用 `multipath -ll` 確認路徑數量符合預期。

---

## Fibre Channel

**`Protocol 'fc' is configured but this node has no FC HBA.`** 節點上沒有 `/sys/class/fc_host`。請安裝 HBA，或改用 `hpe-protocol iscsi`。

**`No online FC HBA ports found on this node.`** 所有 HBA 連接埠都斷線：

```bash
cat /sys/class/fc_host/host*/port_state
```

**`No FC target ports are visible from this node for storage '<storeid>': ...`。** 訊息會說明看到了什麼：完全沒有遠端連接埠，要查線路或交換器；有遠端連接埠但沒有一個是上線的 target，要查 zoning。

```bash
cat /sys/class/fc_remote_ports/rport-*/port_state
cat /sys/class/fc_remote_ports/rport-*/roles
```

---

## 主機物件

外掛把每台節點註冊為名為 `pve-<cluster>-<node>` 的主機（`hpe-host-mode shared` 時則是一個 `pve-<cluster>-shared`），帶著該節點的 IQN 或 WWPN。在 MSA 上，一個 initiator 只能屬於一台主機。

**`Failed to create host 'pve-...' on the array. This node's initiator is most likely already attached to a different host object`。** 之前有人註冊過這台節點，通常是當初做 fabric zoning 的時候。請先解除該主機上的對應，再到 MSA 的網頁介面（SMU）移除它；或設定 `hpe-cluster-name`，讓產生的名稱與既有的一致。

**`Failed to attach this node's initiator(s) to host '...'`。** 主機存在，但列出的 initiator 已屬於另一台主機。處理方式同上。

**`The array already has a host named '...', but this plugin cannot read it back from 'show host-groups'`**（錯誤）或 **`... does not report it in 'show host-groups'`**（警告，對應仍可運作）。`show host-groups` 回答的是群組、主機、initiator 的樹狀結構，而外掛在裡面找不到這台主機。請回報韌體版本（`show versions`）與 `show host-groups` 的 JSON。

**`host '...' already uses every LUN from 1 to 255.`** 外掛自行配發 LUN ID，範圍從 `msa-lun-id-base`（預設 1）到 255；Linux 搭配部分 FC 驅動不會掃描 255 以上。請解除該主機不再需要的磁碟區對應。

---

## `The device for volume '...' (WWID ...) did not appear within 60s`

磁碟區已建立也已對應，但在 `hpe-device-timeout` 秒（預設 60）內，這台節點上始終沒有出現裝置。訊息帶著失敗當下的主機端狀態（multipathd 的視角、map 是否存在、udev 是否建立了節點、iSCSI session 狀態）；請先讀它，再考慮重現。

第一次上機時，最可能的成因是**廠商閘門**。外掛只會處理 SCSI vendor 為 `HP` 或 `HPE`、**而且** product 以 `MSA 1060`、`2060`、`2062`、`2070` 或 `2072` 開頭的裝置。這些字串取自 multipath-tools 內建的表格，不是來自真正的儲存伺服器（NOT VERIFIED）：

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX          # 主機看到的 WWID
cat /etc/multipath/conf.d/hpemsa.conf     # 本外掛寫出的 drop-in
```

WWID 必須是 `3` 接上 `show volumes` 中該磁碟區的 `wwn`。字串或 WWID 只要有一個不同，請回報；在它們一致之前，其他一切都不可能運作。

其他情況：`rescan` 只會對核心回報為 `LOGGED_IN` 的 iSCSI session 發出，所以停在 `FAILED` 或 `REOPEN` 的 session，等再久也送不來 LUN。

```bash
iscsiadm -m session
cat /sys/class/iscsi_session/session*/state
```

---

## MSA 自己的限制

### `Volume '...': raising 528 KiB to 8 GiB, the smallest volume an MSA-DP+ pool allows`

預期中的行為，出現在作業紀錄裡。HPE：「For an MSA-DP+ disk group, the minimum volume size is 8GiB.」PVE 的 EFI 磁碟（540672 bytes）、TPM 狀態與 cloud-init 磁碟（4 MiB）都比這小。pool 是虛擬的，多出來的部分在寫入之前不佔實體空間。HPE 沒有說儲存伺服器遇到較小的磁碟區時是拒絕還是默默放大；外掛先自己放大，讓大小是 PVE 知道的那個。

**`Storage '<storeid>': cannot tell whether pool 'A' is MSA-DP+ (...)`。** 外掛會問 `show disk-groups pool <pool>`，讀 `raidtype`／`raidtype-numeric`。判斷不出來時，照樣套用 8 GiB 下限。在不是 MSA-DP+ 的 pool 上，這只會讓小磁碟變得比需要的大；請提供 `show disk-groups` 的 JSON，讓讀取方式得以修正。

### `The array reports 64 of 64 licensed snapshots in use: the snapshot licence limit is reached.`

沒有 HPE MSA Advanced Data Services 授權時，一台 MSA 總共只能有 64 個快照。一個連結複製算一個，一個範本保留一個，容器以 `snapshot` 模式備份時，在執行期間也佔一個。快照被拒絕之後，外掛會問 `show license`，只有在儲存伺服器自己的數字（`in-use-snapshots` 對 `max-snapshots`，或 `base-max-snapshots`）顯示已滿時，才會提到授權。請刪除快照或連結複製，或安裝授權。

### `Storage '<storeid>': the array reports N volumes in its pools, of the 1024 an MSA allows per system.`

從 90% 開始出現。每個 PVE 磁碟、範本標記與連結複製，在 MSA 上都是一個磁碟區；快照是否也算進 1024 個裡，NOT VERIFIED。到達上限後，新磁碟、複製與快照都會被拒絕。請刪除這台儲存伺服器上不用的磁碟區、範本或快照（同一台上的所有儲存共用這個上限）。

### PVE 列出的快照在儲存伺服器上不見了

會以 `Snapshot '...' of volume '...' is not on the array`、`can't rollback, snapshot '...' does not exist` 或 `Cannot roll back: snapshot ... is not on the array` 的形式出現。

當 pool 的快照空間用完、而 `limit-policy` 是 `delete` 時，MSA 會自行刪除快照。本外掛建立的每個磁碟區，都會依 `msa-snapshot-retention`（預設 `never-delete`）設定 `snapshot-retention-priority`，讓這件事永遠不會動到 PVE 的快照。請確認磁碟區與 pool 實際的設定：

```
show volumes details <volume>        # snapshot-retention-priority
show snapshot-space
```

在這個選項之前建立、或手動建立的磁碟區，可以用 `set volume snapshot-retention-priority never-delete <volume>` 補上。真的已經消失的快照無法救回；請用 `qm delsnapshot <vmid> <snap> --force` 把它從 VM 設定中移除。

---

## `Cannot delete volume ... device is still in use`

外掛會拒絕刪除已掛接、有 holder、或被行程開啟的磁碟區，並列出它找到什麼。它在**無法判斷**時也會拒絕（`whether device ... is still in use could not be determined`）：拿不到的答案不會被當成「沒有使用」。

最常見的成因不是執行中的 VM，而是主機端的 LVM 自動啟用了位於客體磁碟內部的 volume group：

```bash
lsblk /dev/mapper/<wwid>
vgs -o vg_name,vg_uuid,pv_name
vgchange -an <guest_vg_name>
```

要避免再次發生，請在 `/etc/lvm/lvm.conf` 的 `devices` 區段，為本外掛的裝置在 `global_filter` 加一個拒絕項目，並保留原有的項目。MSA 磁碟區的 WWID 預期以 `3600c0ff` 開頭（控制器廠商的 OUI，與 Dell PowerVault ME 相同；NOT VERIFIED，請先用 `multipath -ll` 確認）：

```
global_filter = [ "r|/dev/zd.*|", "r|/dev/rbd.*|", "r|/dev/mapper/3600c0ff.*|" ]
```

請維持這麼窄的範圍。範圍更大的規則，例如所有 `/dev/mapper/3*`，也會把 PVE 自己在 SAN 上運作的 LVM 儲存的 LUN 一起藏起來。

## `Cannot delete volume '...': the array did not answer ...`

可能是磁碟區是否還存在，或它對應到哪些主機。刪除被拒絕，是因為在這種情況下回報成功，PVE 會把磁碟從 VM 設定中移除，而磁碟區其實還在儲存伺服器上；刪除一個仍有對應的磁碟區，則會讓每一台對應到它的節點留下一個不會回應的裝置。請等儲存伺服器可以連線之後再試。

## 刪除範本、快照或磁碟區被拒絕

在 MSA 上，有子快照的磁碟區必須先刪掉子快照才能刪除。範本的標記快照是所有由它衍生的連結複製的來源：

- **`Cannot delete snapshot '...' of volume '...': the array reports it is still the source of one or more thin clones.`** 請先刪除那些複製。
- **`Failed to delete volume '...'. The array refused it.`** 後面接著儲存伺服器的理由；常見成因是由這個磁碟區做出的連結複製、外掛無法移除的快照，或仍然存在的對應。

## `Refusing to delete snapshot '...': the array does not say which volume it was taken of`

在這個系列上，快照名稱不包含它所屬磁碟區的名稱（24 bytes），所以刪除之前，外掛會用 `show snapshots` 的 `volume-parent` 證明快照屬於誰；HPE 把這個欄位記載為父磁碟區的**名稱**（在 `show volumes` 裡，同名欄位卻是序號）。另一種形式 `... the array says it was taken of 'X', which is not a volume of storage ...` 代表父磁碟區不是這個儲存的磁碟區。兩者都是拒絕，從不會刪除；請提供訊息所指快照的 `show snapshots` JSON。

## `The name is already taken. Volume and snapshot names share one namespace`

磁碟區與快照的名稱在整台 MSA 上必須唯一。有別的東西（其他工具、手動建立的快照）佔用了這個名稱。一般磁碟的話，外掛會自己換下一個磁碟編號；這則訊息出現在名稱由 PVE 指定的場合。

## `The account lacks the role this command needs`

MSA 的角色有 `monitor`、`standard`、`manage` 與 `diagnostic`。例如 `map volume` 至少需要 `standard`；`monitor` 只能讀取。請使用 `standard` 或 `manage` 角色的帳號。

## 倒回被拒絕

- **`Cannot roll back '...' to '...': it is not the most recent snapshot`。** HPE 沒有記載倒回對「還原點之後拍的快照」會做什麼，所以外掛選擇拒絕，而不是讓 PVE 繼續列出儲存伺服器可能已經丟掉的還原點。請倒回到最近的快照，或先刪除較新的快照。如果您確認了自己的儲存伺服器怎麼做，可以用 `hpe-rollback-any-snapshot 1` 解除限制；也請回報您的發現。
- **`Cannot roll back volume '...': device ... is still in use. Stop the VM first.`** 如字面；而且和刪除一樣，無法判斷時也會拒絕。

## 調整大小

- **`Cannot shrink volume ...`。** 外掛從不縮小磁碟區：那會截斷客體的檔案系統。
- **`The array has not yet reported the new size for '...' after Ns`。** 主機端照樣會更新。`expand volume size` 帶的是要**增加**的量，所以外掛只送一次、絕不重送：如果客體看到的仍是舊大小，請等儲存伺服器顯示新大小之後再重新掃描，不要再調整一次大小。
- **`Storage '...': the device for '...' is N bytes but the array reports M. Another node resized it`。** 僅供參考：這台節點會更新它的視角。

---

## 所有路徑都失效的殘留 multipath 裝置

從其他節點刪掉的磁碟區，會在這台節點留下一個指向已不回應的 LUN 的 map。外掛的 orphan 清理機制會自動移除它們，但必須同時滿足：該 WWID 已追蹤超過 10 分鐘的寬限期、連續三次都沒在儲存伺服器上出現，而且裝置處於閒置。這些條件存在的理由是：移除一個仍在使用的裝置，等於毀掉一台執行中 VM 的磁碟。

外掛不認得的裝置只會被回報，從不會被移除：

```
orphan cleanup: /dev/mapper/3... (WWID 3...) is not on this storage's array and
is not tracked by any HPE MSA storage on this node. It may be a hand-attached
LUN or a leftover. It will NOT be removed automatically.
```

確認沒有任何東西在使用之後，要手動移除，請**一次處理一個 map**。先關閉排隊：排隊開著、所有路徑又都斷了的時候，`multipath -f` 會永遠等待那些不可能完成的 I/O。

```bash
multipathd disablequeueing map <wwid>
dmsetup message <wwid> 0 fail_if_no_path
multipath -f /dev/mapper/<wwid>
# 只有在上一步失敗時才用：
dmsetup remove --force --retry <wwid>
```

**絕對不要執行 `multipath -F`**（大寫 F），也絕不要用 `multipathd remove maps`。兩者都會清掉節點上所有未使用的 map，包括旁邊其他廠商儲存的 map。

### 殘留的 sd 路徑

把 map 清掉並不是全部。一顆 LUN 每條路徑都會在節點上形成一個 `/dev/sd*`，而在儲存伺服器不再提供它之後，這些裝置仍留在核心裡。它們平時是安靜的，直到 multipathd 重新讀取設定：此時它會試著為每一個建立 map，journal 就會出現：

```
device-mapper: table: multipath: error getting device (-EBUSY)
multipathd: dm_addmap: libdm task=0 error: Device or resource busy
```

外掛會清理自己刪除的磁碟區留下的路徑；在儲存伺服器上手動解除對應的 LUN、或整個儲存下架，都不在這個範圍內。請在**每一台**節點上：

```bash
# 先確認沒有任何東西在使用它。
grep -rl '<wwid>' /etc/pve/qemu-server/ /etc/pve/lxc/ 2>/dev/null   # 預期沒有輸出
mount | grep '<wwid>'                                              # 預期沒有輸出

while ls /dev/disk/by-id/scsi-<wwid> >/dev/null 2>&1; do
    dev=$(readlink -f /dev/disk/by-id/scsi-<wwid>)
    echo 1 > /sys/block/$(basename $dev)/device/delete
    sleep 0.5
done
```

每移除一條，by-id 連結就會指向下一條路徑，所以迴圈會跑到全部清完為止。

---

## 行程卡在 D state、節點無回應

不可中斷睡眠無法被任何訊號清除，包括 SIGKILL。一旦 PVE 服務進入這個狀態，節點只能重新開機。

成因幾乎都是「對沒有可用路徑的裝置持續排隊 I/O」：這些裝置從某處得到了 `no_path_retry queue` 或 `queue_if_no_path`。

```bash
grep -rE 'no_path_retry|queue_if_no_path|dev_loss_tmo' \
    /etc/multipath.conf /etc/multipath/conf.d/ /etc/pve/multipath.cfg 2>/dev/null
multipath -ll     # 找出所有路徑都失效的 map
```

本外掛寫出的 drop-in `/etc/multipath/conf.d/hpemsa.conf` 設定的是 `no_path_retry 18`、`fast_io_fail_tmo 5` 與 `dev_loss_tmo 60`。請不要修改它（外掛會重寫它）；請移除蓋過它的設定，然後：

```bash
systemctl restart multipathd     # 是 restart，不是 reload
```

reload 只會重讀檔案，不會重新套用 device-mapper 狀態。

---

## 管理工作階段在儲存伺服器上累積

`show sessions` 看到數量持續增加。HPE 沒有記載工作階段（session）的上限；相關專案的 PowerVault ME4024（同一條控制器系譜）大約在 190 個時碰到上限。到達上限之後，每一次登入都會失敗，SMU 也一樣。

外掛開出的每個工作階段，都會用 `/api/exit` 並帶著 `sessionKey` 標頭歸還（沒有這個標頭，儲存伺服器什麼都不會結束）。無法歸還的工作階段，會在帳號的逾時後到期，預設 1800 秒。無論如何都有幫助的做法有兩個：

- 給外掛一個逾時較短的專用帳號：`set user <name> timeout 300`；
- 在 MSA 2070 上，從**另一個**具備 `manage` 角色的帳號執行 `clear sessions user <name>`。它也會結束外掛正在進行中的操作，所以請在沒有任何操作時執行。

如果工作階段仍持續累積，請回報 `show sessions`（移除 `sessionKey` 欄位）、套件版本與 `pveversion`。

---

## 完整複製很慢

預期中的行為。PVE 的完整複製是「建立新磁碟區＋`qemu-img` 逐區塊複製」，完全不會詢問外掛。要使用儲存伺服器本身的即時複製，請用**連結複製**。

---

## PVE 9.3：SAN 頁面把本外掛的磁碟區列為未使用

有兩種操作會毀掉 LUN，而 Proxmox VE 9.3 會把本外掛的 LUN 列為兩者的候選：

- **抹除**：節點 → 磁碟 → SAN 的**抹除**（Wipe）按鈕；
- **在上面建立 LVM volume group**，不論從哪裡：資料中心 → SAN → **新增共用 LVM**（引導式的 Shared LVM on iSCSI 設定）、在命令列執行 `pvesm add lvm --base <lun>`、節點 → 磁碟 → **LVM** 或 **LVM-Thin**，以及建立 **Ceph OSD**。檢查寫在 PVE 的 `lvm_create_volume_group` 本身裡，所以每一條路徑問的都是同一個問題、得到同一個錯誤的答案；這不是某一個精靈的問題。

不要對本外掛的磁碟區做其中任何一項；每一項都會毀掉儲存伺服器上的客體磁碟。PVE 依自己的儲存判斷「使用中」，無法詢問第三方外掛，所以本外掛的磁碟區只有在同一台節點上有行程以寫入模式開啟它時才算使用中。為了讓客體可以遷移，磁碟區會一直對應到每一台節點，所以除了客體正在執行的那台以外，其他節點連執行中客體的磁碟都會列為 `unused`；停機客體的磁碟、範本，以及備份時讀取用的複製，則在每一台節點上都是 `unused`。

在那裡動任何 LUN 之前，請先到儲存伺服器上查。本外掛的磁碟區名稱是 `pve-<storeid>-...`（或 `<hpe-name-prefix>-<storeid>-...`）。在有 `hpemsa` 儲存的節點上，vendor 是 HP 或 HPE、product 是 MSA 的 LUN，在儲存伺服器確認之前，都應該當作是本外掛的磁碟區。

資料中心 → SAN 也負責管理 PVE 自己 SAN 儲存的 multipath，而那裡有一項設定會蓋過本外掛：針對單一 WWID 的項目可以把 **No Path Retry** 設為 `queue`，而單一 WWID 的項目優先於本外掛的 `devices` 區段。那顆 LUN 在所有路徑都斷掉時就會無限期排隊 I/O，上面的客體會卡住，而不是收到錯誤。請不要為本外掛的 LUN 新增項目。本外掛自己的拆除流程不受影響：移除 map 之前，它會在執行期間對那個 map 關閉排隊。

---

## 回報問題時要收集的資訊

```bash
pveversion -v | head -5
dpkg -l jt-pve-storage-hpe jt-pve-storage-dellemc 2>/dev/null | grep ^ii
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -iE 'hpe|<storeid>'
multipath -ll
cat /etc/multipath/conf.d/hpemsa.conf
iscsiadm -m session                       # 或上面的 FC 指令
sed 's/hpe-password.*/hpe-password ***/' /etc/pve/storage.cfg
```

再加上儲存伺服器同一時段的資料：事件紀錄（`show events`），以及訊息所提到的那個 `show` 指令的 JSON。外掛回報的是儲存伺服器告訴它的內容；儲存伺服器通常說得更多。
