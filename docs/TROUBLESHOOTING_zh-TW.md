# 疑難排解

English: [TROUBLESHOOTING.md](TROUBLESHOOTING.md)

本外掛從未在 HPE MSA 或 HPE Nimble／Alletra 5000/6000 上執行過。下面每一則面向儲存伺服器的訊息，都是依 HPE 的文件寫成、再用假的儲存伺服器測過的，所以訊息若和您看到的情況對不上，訊息本身就可能是缺陷。失敗若落在 [TESTING_zh-TW.md](TESTING_zh-TW.md) 列出的欄位或行為上，請先看那裡；能下定論的是儲存伺服器自己的 JSON 輸出（擷取方式見 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)）。

面向儲存伺服器的各節，除非另外註明，說的都是 MSA（`hpemsa`）；`hpenimble` 儲存區類型有自己的一節「HPE Nimble／Alletra 5000/6000」。主機端的各節（使用中的裝置、殘留的 map、D state、PVE 9.3 的 SAN 頁面）兩者都適用。

## 訊息在哪裡

本外掛的訊息有三種形式：

| 形式 | 來源 | 範例 |
|---|---|---|
| `[hpemsa:<storeid>] ...` | MSA 用戶端：登入、指令、儲存伺服器的回答 | `[hpemsa:msa1] command 'create volume ...' failed: ...` |
| `[hpenimble:<storeid>] ...` | Nimble 用戶端：登入、請求、job、儲存伺服器的回答 | `[hpenimble:nimble1] DELETE /volumes/<id> failed: HTTP 409: ... (SM_vol_has_clone)` |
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

在 MSA 上，本外掛在儲存伺服器上建立的每個名稱都在 **24 bytes** 以內，這是 MSA 2070 快照名稱的上限，而連結複製是以快照的形式建立的。所以磁碟區名稱只放得進 storage id 的**前 6 個字元**，其中的標點符號會轉成 `_`：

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

**`create host ... failed: ... (return code -10388)`。** 這台節點的 initiator 已經屬於儲存伺服器上的另一個主機物件，通常是當初做 fabric zoning 時建立的。回傳碼前面的文字，會是儲存伺服器帳號設定的語言。從 0.9.3 起，只含這台節點 initiator 的主機會直接拿來使用，所以不應該再出現這個訊息；請在每一台節點升級套件。

**`This node's initiator(s) are already in host '...' on the array, which also holds ...`**、**`... are spread over several host objects`** 等等。外掛找到了那個主機，但因為訊息所說的原因而不使用它。各種情況的處理方式見 [CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md) 的「儲存伺服器上原本就有的 host 物件」。**不要刪除使用中的主機物件**：使用它的伺服器會立刻看不到那些磁碟區。

**`Failed to create host '...' on the array: it says an initiator of this node is already in another host object, and 'show host-groups' did not show this plugin which one`。** 請回報 `show host-groups` 的 JSON 與韌體版本。

**`Failed to attach this node's initiator(s) to host '...'`。** 外掛自己的主機存在，但列出的 initiator 屬於另一台主機；讀得到時，訊息會寫出它的名稱。請先確認沒有任何東西透過它們使用那台主機的磁碟區，再把它們從那台主機移除。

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

本外掛寫出的 drop-in `/etc/multipath/conf.d/hpemsa.conf` 設定的是 `no_path_retry 18`、`fast_io_fail_tmo 5` 與 `dev_loss_tmo 60`；`/etc/multipath/conf.d/hpenimble.conf` 設定的是 `no_path_retry 30`、`fast_io_fail_tmo 5` 與 `dev_loss_tmo 180`。請不要修改它們（外掛會重寫它們）；請移除蓋過它們的設定，然後：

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

## HPE Nimble／Alletra 5000/6000

本節以上的內容，除非另外註明，都是關於 MSA；主機端的各節（使用中的裝置、殘留的 map、D state、PVE 9.3 的 SAN 頁面）兩種類型都適用。本節說明的是 `hpenimble` 這個儲存區類型。**沒有任何一台 NimbleOS 儲存伺服器跑過這裡的任何東西。** 這裡的每一則訊息，都是依 HPE 的 NimbleOS REST API Reference、HPE 的 SDK 與 OpenStack Cinder 驅動寫成，再用假的 NimbleOS 群組（`t/fake/nimble.py`）測過。[TESTING_zh-TW.md](TESTING_zh-TW.md) 列出哪些是 NOT VERIFIED；訊息若和儲存伺服器顯示的情況對不上，訊息本身就可能是缺陷，能下定論的是儲存伺服器的 JSON（擷取方式見 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)）。

用戶端自己的訊息以 `[hpenimble:<storeid>]` 開頭。拒絕帶有儲存伺服器的訊息碼（`SM_...`）時，碼會以括號接在儲存伺服器的文字後面，下一行再接提示。外掛依據的是這些碼，從不看文字：回報時請兩者都附上。

啟用時，每個儲存每小時會記錄一次 `Storage '<storeid>': NimbleOS <version> on group '<group>'. This plugin has not been verified against any NimbleOS release.`。這一行是給回報用的，不是故障；回報時第一個要附上的就是它。

要用外掛的方式查看儲存伺服器，請登入連接埠 5392 上的 REST API（HPE 有文件；這些指令沒有在儲存伺服器上驗證過，NOT VERIFIED），用完後把工作階段歸還：

```bash
G=https://<group-management-address>:5392
read -r TOKEN ID < <(curl -sk -X POST "$G/v1/tokens" \
    -d '{"data":{"username":"<user>","password":"<password>"}}' |
    python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(d["session_token"], d["id"])')

# 一個磁碟區，外掛據以判斷的欄位
curl -sk -H "X-Auth-Token: $TOKEN" "$G/v1/volumes/detail?name=<volume>" |
    python3 -c 'import json,sys
for v in json.load(sys.stdin)["data"]:
    print({k: v.get(k) for k in ("id","name","online","num_connections","num_snaps","volcoll_name","iscsi_target_scope","serial_number")})'

# 工作階段佔用的是數量有限的名額：用完歸還
curl -sk -X DELETE -H "X-Auth-Token: $TOKEN" "$G/v1/tokens/$ID"
```

### 啟用被拒絕：群組的設定

外掛每次啟用時讀一次群組設定，並在改變節點上任何東西之前（不登入 iSCSI、不寫 multipath drop-in、不建 initiator group）就拒絕。下面每一項都是**群組層級**的設定：改了會影響接到這個群組的每一台主機，不只是這個叢集。外掛從不更改它們；那是儲存伺服器操作人員的決定。

**`Storage '<storeid>': the group does not have the group-scoped iSCSI target enabled (group_target_enabled is false). This plugin supports iSCSI through the Group Scoped Target only.`**（或 `... is not reported`）。Volume Scoped Target 下，每個磁碟區有自己的 iSCSI target，LUN 一律是 0，主機必須逐一磁碟區登入、登出；本外掛的 iSCSI 資料路徑是每個儲存區登入一次，也就是 Group Scoped Target。群組有 Fibre Channel 的話，`hpe-protocol fc` 不需要它。「not reported」代表群組的資料列完全沒有 `group_target_enabled`：請提供 `GET /v1/groups/detail` 的 JSON。

**`... reports the group-scoped iSCSI target as enabled but gives no group_target_name, so there is no target to log in to.`** 群組說 GST 開著，卻沒有給 target 名稱。請提供群組的 JSON。

**`... the group has unique_name_enabled set, which transforms the names of new volumes.`** 外掛以自己取的名稱找到每一個磁碟區；群組會把名稱改成什麼，沒有文件（規格 13.9 第 15 題）。請使用關閉這項設定的群組。建立之後才發現同一個狀況時，訊息是 `the array created the volume as 'X', not 'Y'. The group transforms new volume names (unique_name_enabled) ...`，接著是 `The volume was deleted again.` 或 `It could NOT be deleted again: delete 'X' on the array.`。後者請到儲存伺服器上刪除它；它就是那次建立剛做出來的磁碟區。

**`... the group reports iSCSI as disabled (iscsi_enabled) ...`**／**`... Fibre Channel as disabled (fc_enabled) ...`。** 儲存區的 `hpe-protocol` 指定了群組已關閉的協定。請改用另一個協定，或在群組上啟用它。

**`Storage '<storeid>': could not read the group's settings, which this plugin checks before it uses the array: ...`。** 後面接著原因。常見的有：

- `authentication failed: the array refused the login (...)`：請檢查 `hpe-username`、`/etc/pve/priv/storage/<storeid>.pw` 裡的密碼，以及帳號沒有被鎖定。
- `... answered 404 without the array's error body; cannot tell whether the object exists`：回答的不是 NimbleOS，通常是 `hpe-portal` 的連接埠錯了（API 在 5392），或中間有代理伺服器。
- `the array listed N groups; a NimbleOS management address answers for exactly one`：`hpe-portal` 不是群組的管理位址。
- `GET ... answered with messages (...); a partial answer is not used`：儲存伺服器回答讀取時附帶了訊息，HPE 的 SDK 把這視為不完整的回答。請提供該回應。

`hpe-portal` 填群組唯一的浮動管理位址。和 MSA 不同，Nimble 群組有這樣一個位址；沒有第二個控制器位址要列。

### Initiator group

每台節點是一個 initiator group `pve-<cluster>-<node>`（`hpe-host-mode shared` 時是單一的 `pve-<cluster>-shared`），裡面放這台節點的 IQN 或 WWPN，依 `hpe-protocol` 的協定建立。節點多了新的 initiator 時會加進去；從不移除任何一個。外掛沒有建立的 initiator group 從不被修改。同一個 initiator 能否同時在兩個群組裡，沒有文件（規格 13.9 第 9 題），而一筆存取控制紀錄（ACR）會把磁碟區給群組裡的**每一個** initiator，所以外掛無法完全掌握的群組，一律拒絕使用。

**`Initiator group 'pve-...' exists on the array for 'fc', and this storage uses 'iscsi'.`**（或反過來）。同一個叢集的群組名稱在兩種協定下相同，而一個群組只有一種協定。請給其中一個儲存區另一個 `hpe-cluster-name`，或讓兩者使用相同的協定。

**`This node's initiator(s) are in initiator group 'X' on the array, which this plugin did not create and which does not hold exactly this node's initiators.`** 有人手動註冊過這台節點，放在一個也包含其他 initiator（或缺少這台節點部分 initiator）的群組裡。對應給它的磁碟區，群組裡的每一個 initiator 都看得到。請讓那個群組只包含這台節點的 initiator，或把這台節點的 initiator 從裡面移除，讓 `pve-<cluster>-<node>` 可以建立。另一種形式 `... which is for 'fc', not 'iscsi'` 代表群組剛好只有這台節點，但協定是另一種。

**`This node's initiator(s) are in initiator group(s) 'X', 'Y' on the array, which this plugin did not create. They are spread over several groups.`**／**`... In 'hpe-host-mode shared' the cluster's group is 'pve-<cluster>-shared', and an initiator already in another group cannot be added to it.`** shared 模式下從不採用操作人員的群組，因為叢集的群組必須包含每一台節點。請把這些 initiator 從那些群組移除，或改用 `hpe-host-mode per-node`，每台節點一個只包含該節點 initiator 的群組。

**`Initiator '<iqn-or-wwpn>' is already registered in another initiator group on the array. Remove it there, or use that group.`** 儲存伺服器拒絕加入這台節點的 initiator（`SM_duplicate_initiator` 或 `SM_eexist`），而重新讀取群組後，它並不在本外掛的群組裡。正因為如此，這個拒絕不會被當成「已經在裡面」。

**`Storage '<storeid>': this node's initiators are already in initiator group 'X', which holds exactly them and nothing else. It is used as this node's group and is not changed.`** 僅供參考，每小時一次：在 per-node 模式下，因為操作人員的群組剛好只包含這台節點、而且協定相符，所以拿來使用。對應會建在那個群組上。

**`Storage '<storeid>': initiator group 'pve-...' also holds <initiators>, which this node does not have. Every volume mapped to this node is visible to them too.`** per-node 模式下的警告，每小時一次。通常是舊 HBA 的 WWPN，或重新安裝的節點先前的 IQN。外掛從不移除成員；如果它們已經不屬於這台節點，請到儲存伺服器上移除。

對應時出現 **`initiator group 'X' is for 'fc', this storage for 'iscsi'`**，或儲存伺服器的 `SM_multi_protocol_access_not_supported`：群組是另一種協定。處理方式同第一則。

**`volume 'X' is exported under a volume-scoped iSCSI target ('volume'); this plugin supports the group-scoped target only`。** 本外掛建立的每一個磁碟區，都以 `iscsi_target_scope` `group` 建立。讀到 `volume` 的磁碟區，不是在儲存伺服器上被改過，就是儲存伺服器沒有採用這個設定：請提供該磁碟區的 JSON。

**`The array has no free LUN for this initiator group.`**（`SM_no_available_lun`）。LUN 由儲存伺服器挑選，外掛從不指定。請解除這台節點不再需要的磁碟區對應。Group Scoped Target 下儲存伺服器怎麼編 LUN，是規格 13.9 的第 1 題。

### 刪除磁碟區被拒絕

`qm destroy`、移除磁碟、刪除範本，最後都走同一個流程。NimbleOS 只刪除**離線**的磁碟區，而有 initiator 連著時，除非要求強制，否則拒絕讓磁碟區離線；本外掛從不強制：強制離線會把磁碟從仍開著它的主機底下抽走。所以在解除所有主機的對應、移除這台節點的裝置之後（與 MSA 相同），外掛會：

1. 確認沒有留下任何存取控制紀錄；
2. 確認沒有非本外掛建立的快照；
3. 最多等 30 秒，讓儲存伺服器自己的連線數（`num_connections`）變成 0；
4. 讓它離線，不強制；
5. 刪除；儲存伺服器拒絕時，把它設回上線。

作業紀錄會是 `Failed to delete volume '...'. The array refused it.`，接著 `Array error:` 與下面其中一個原因。原因以 `Cannot delete volume` 開頭的，是外掛自己的檢查，不是儲存伺服器的回答。不論哪一種，磁碟都還留在 VM 設定裡；磁碟區已從所有主機解除對應，客體下次啟動時會再對應回來。

**`Cannot delete volume 'X': it is still mapped (...) after this plugin unmapped it from every host it knows of.`** 有一筆存取控制紀錄又出現了，或移除不掉（`every initiator (a record with no initiator group)` 指的是有人手動建立、沒有指定群組的紀錄，它把磁碟區給所有 initiator）。請到儲存伺服器上移除那些紀錄，再重試。

**`Cannot delete volume 'X': it has snapshot(s) this plugin did not make: ...`。** NimbleOS 會把它們和磁碟區一起刪掉（規格 13.9 第 5 題），而它們不屬於本外掛。其中有些可能是儲存伺服器在倒回或擴充時自己建立的：那些可以在儲存伺服器上放心刪除。其他的請在儲存伺服器上決定刪除或保留，再重試。

**`Cannot delete volume 'X': the array still counts N connection(s) to volume 'X' 30s after every mapping this plugin knows of was removed.`** 儲存伺服器仍認為有主機連著，那台主機可能正在使用這個磁碟區。請在儲存伺服器的管理介面查看連著的是哪些 initiator。如果不該有任何一個，這可能是 Group Scoped Target 下，NimbleOS 把一條比對應活得更久的 iSCSI session 也算進去，而這件事沒有文件（規格 13.9 第 2 題）：請過一分鐘再試；如果一個沒人使用的磁碟區始終降不到 0，請回報。絕對不要以強制方式讓磁碟區離線。

**`Cannot delete volume 'X': the array does not report how many initiators are connected to volume 'X' (num_connections), so whether a host is still using it cannot be established.`** 磁碟區的資料列沒有可用的 `num_connections`。和本外掛其他地方一樣，「無法判斷」就拒絕。請提供該磁碟區的 JSON。

**`Cannot delete volume 'X': the array refused to take it offline, so it was not deleted and is still online.`** 後面接著儲存伺服器的理由（例如 `SM_vol_has_connections`）。沒有任何東西被改變。

**`The array refused to delete volume 'X'. It has been set back online and is otherwise unchanged.`** 後面接著儲存伺服器的碼。常見的有：`SM_vol_has_clone`（有連結複製或暫時複製依賴它：先刪除那個複製）、`SM_vol_has_online_snap`（有快照在線上：到儲存伺服器上讓它離線）、`SM_vol_assoc_volcoll`（操作人員把磁碟區放進了 volume collection：到儲存伺服器上把它從 collection 移出；外掛從不這樣做）。

**`... It could NOT be set back online and is OFFLINE on the array: set it online there before using it (...)`。** 刪除失敗，**而且**磁碟區仍是離線。資料完好，但在重新上線之前沒有主機能使用它：見下面的「離線遺留的磁碟區」。

**`... It was already offline before this attempt and is left so.`** 外掛動它之前，磁碟區就已經離線；維持原狀。

### 倒回被拒絕

NimbleOS 的還原也需要磁碟區離線，所以 PVE 的倒回是一個流程：磁碟區與快照存在；磁碟區不在 volume collection 裡、沒有上線的快照；這台節點的裝置沒有在使用（無法判斷就拒絕）；寫回主機快取；移除這台節點的裝置；從所有主機解除對應；連線數降到 0；離線；還原；上線。之後不會重新對應：客體下次啟動時才對應，找到的是還原之後建立的裝置。

「只能倒回最近的快照」與 `hpe-rollback-any-snapshot` 和 MSA 相同（見上方）：NimbleOS 的還原對較新的快照會做什麼，沒有文件（規格 13.9 第 4 題）。

| 訊息（接在 `Cannot roll back ...` 或 `Failed to roll back ...` 之後） | 意思 |
|---|---|
| `volume 'X' belongs to a volume collection ('C'), which this plugin never sets up.` | 它的排程與複寫屬於操作人員；還原會打亂它們。請先在儲存伺服器上把磁碟區從 collection 移出 |
| `volume 'X' has an online snapshot. Set it offline on the array first.` | 如字面 |
| `whether device ... is in use could not be determined`／`device ... is still in use. Stop the VM first.` | 與刪除相同。在任何東西改變之前就拒絕 |
| `this node's device ... for it could not be removed (...). Nothing on the array was changed.` | 本地的 map 清不掉；見上面殘留 map 的段落 |
| `the array did not answer which hosts it is mapped to. This node's device was removed; nothing on the array was changed` | 等儲存伺服器有回應再試；客體下次啟動時裝置會回來 |
| `unmapping it from 'H' failed, so the array would refuse to take it offline. Nothing was restored` | 後面接著儲存伺服器的錯誤 |
| `the array still counts N connection(s) ...`／`does not report how many initiators are connected` | 與刪除相同 |
| `the array refused to take it offline, so nothing was restored. It is unmapped from every host; the next start of the guest maps it again.` | 後面接著儲存伺服器的理由 |

**`The array refused to restore volume 'X' to snapshot 'S'; its contents are unchanged. It has been set back online.`** 後面接著儲存伺服器的碼。快照數到達上限時（`SM_limit_snap_vol`、`_pool`、`_group`）還原可能被拒絕：HPE 的文件暗示還原會先替目前內容拍一個快照（規格 13.5），這一點 NOT VERIFIED。線上的磁碟區會被拒絕，而 HPE 對這個碼有兩種拼法（`SM_err_vol_not_offline_on_restore` 與 `SM_vol_not_offline_on_restore`），較舊的 NimbleOS 則是 `SM_ebusy`；外掛會先讓磁碟區離線，所以看到其中一個，代表離線沒有維持住。

**`... It could NOT be set back online and is OFFLINE on the array: set it online there (...)`** 與 **`Volume 'X' was restored to snapshot 'S', but could not be set back online and is OFFLINE on the array: set it online there before starting the guest (...)`。** 後者代表還原**已經**完成。兩者都請見下一則。

### 離線遺留的磁碟區

被拒絕的刪除或還原，只有在「設回上線」也失敗時才會讓磁碟區留在離線狀態，而且訊息會以大寫說明。要查看，請用儲存伺服器的管理介面，或本節開頭的 REST 呼叫：`online` 是 `false`。要讓它上線，請在管理介面把它設為上線，或用有文件的 REST 呼叫（沒有在儲存伺服器上驗證過，NOT VERIFIED），帶上該清單裡磁碟區的 `id`：

```bash
curl -sk -X PUT -H "X-Auth-Token: $TOKEN" "$G/v1/volumes/<id>" \
    -d '{"data":{"online":true}}'
```

不論這裡或讓磁碟區離線時，都絕對不要加上 `force`：它會作用在有 initiator 連著的磁碟區上，而外掛的檢查正是為了這種情況而存在。用完後把工作階段歸還（`DELETE /v1/tokens/<id>`，如上）。然後啟動客體；它的磁碟會在啟動時重新對應。

### 快照與複製

**`Storage '<storeid>': the array refused 'expiry_after' when snapshot 'S' was created, so it was created without it.`** 每一個快照都以 `expiry_after` 0（永不過期）建立。開了 `autoclean_unmanaged_snapshots_enabled` 的群組，會在 `group_snapshot_ttl` 之後刪除未受管的快照，而 PVE 的快照全都是未受管的。這個 NimbleOS 不接受這個欄位（`SM_unexpected_arg`），所以快照是在沒有它的情況下建立的；訊息會說明這個群組的 autoclean 是否開著。群組回報 autoclean 關閉時不會記錄這則訊息。開著的話，儲存伺服器**會**在 PVE 仍列出快照時把它們刪掉：請在群組上關閉 autoclean，或不要依賴這個儲存區的快照。真的已經消失的快照無法救回；請用 `qm delsnapshot <vmid> <snap> --force` 把它從 VM 設定中移除。6.x 出廠時 autoclean 是否開著，是規格 13.9 第 7 題。

**`Clone 'T' was created with its parent's mappings, and the array still lists N of them.`**（或 `removing them failed (...)`）。NimbleOS 的複製會繼承來源的存取控制紀錄，除非建立時帶 `inherit_acl` false；外掛無論如何都會在交出之前移除它擁有的紀錄。這些紀錄移不掉，所以這個複製沒有交出去：一個對應到範本所有主機的連結複製，不是可以用的東西。`The clone was deleted again.` 表示事情到此結束。`It could NOT be deleted again: delete 'T' on the array.` 代表複製仍在儲存伺服器上，可能還帶著範本的對應：請到那裡刪除它。

**`Storage '<storeid>': the array refused 'inherit_acl' on a clone, so each new clone briefly carries its parent's mappings until this plugin removes them.`** 警告，每小時一次。較舊的 NimbleOS 不認得這個欄位（`SM_unexpected_arg`）。複製仍然可用；從建立到紀錄被移除之間的那一段時間，新的複製對範本的主機是可見的。哪些版本接受這個欄位，是規格 13.9 第 6 題。

**`Cannot rename volume 'X': it has N snapshot(s), and on this array a snapshot's name is built from its volume's. Delete the snapshots first.`** 磁碟重新指派給另一台 VM 時，PVE 會為磁碟區改名。改名之後，它的快照會被解碼成一個已經不存在的磁碟區：PVE 就再也看不到它們，也沒有任何東西會刪除它們。

**`The snapshot name '...' cannot be stored on this array`。** 只接受 PVE 自己的快照名稱字母表（英文字母開頭，之後是英文字母、數字、`-`、`_`）。見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

**`the array reports N snapshot(s) of volume 'X' but lists none; the snapshot listing is not trusted`。** 磁碟區的 `num_snaps` 與快照清單不一致，連第二種有文件的篩選都試過了。這會被拒絕，因為刪除之前的「沒有快照」，正是讓磁碟區帶著快照被刪掉的那個答案。請提供兩者的 JSON。

### Job、工作階段與權限

**`array job <id> did not finish within 300s (last state: ...); whether the operation took effect is not known. Check on the array before retrying.`** NimbleOS 對某些請求以 202 加一個 job 回答。外掛最多等這個 job 300 秒，而且只接受 `succeeded` 這個結果。這則訊息，以及 `could not read the state of array job ...`、`array job <id> is no longer listed`、`... accepted for asynchronous processing (202) without a job id`，意思就是字面上的：結果**不知道**。重試之前，請先到儲存伺服器上看（作業紀錄裡提到的磁碟區、快照或對應）；每一次建立、刪除與變更都只送一次，假設失敗而重試，可能做出第二個磁碟區。哪些請求會回 202，是規格 13.9 第 13 題。

**`array job <id> finished with result '<result>' (<codes>); the operation is not treated as done`**／**`array job <id> was canceled`。** 儲存伺服器說這個 job 沒有成功。後面接著它的碼與提示。

**`The array refused the request with 401 after a fresh login: the account's role does not allow this operation, or the array would not issue a usable token.`** 在 NimbleOS 上，401 代表 token 無效，**或**帳號的角色不允許這個動作。外掛遇到 401 會重新登入一次、重送一次；第二次 401 就不是工作階段過期。請檢查帳號的角色。外掛至少需要哪個角色還沒有確定（規格 13.9 第 8 題）；建議使用專用帳號（[CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md)）。

**`The array's limit on management sessions is reached.`**（`SM_err_max_sessions_reached`）。上限沒有文件。外掛會以 `DELETE /v1/tokens/<id>` 並帶著它的 token，歸還每一個工作階段。其他工具佔用或遺留的工作階段會佔住名額；請在儲存伺服器上結束它們。`the login answered without a token id; this session cannot be ended from here` 代表外掛無法歸還某個工作階段：請回報。

**`The group enforces encryption, which this plugin does not configure.`**（`SM_encryption_group_cipher_override`）。這一版不支援。

### 請求回報的訊息

這些是警告，每個 API 用戶端記錄一次，不會每次呼叫都記錄；它們來自防範「儲存伺服器對篩選條件的解讀和文件不同」的檢查。外掛對每一種都已經正確地繞過；警告存在的目的，是讓第一位測試者告訴我們實際是哪一種。請把那一行和套件版本寄回來。

| 警告 | 外掛的處理 |
|---|---|
| `the array's '?name=' filter on <collection> did not return '<name>', but the unfiltered listing does.` | 改為讀取整份清單查詢（正確，但較慢） |
| `the array's 'pool_id' filter on volumes returned nothing, but N volume(s) of that pool are listed without it` | 在本地篩選 |
| `the array's 'vol_id' filter on snapshots returned nothing for a volume with snapshots; 'vol_name' found them.` | 改用 `vol_name` |
| `the array's access control record listing returned nothing for a volume whose own row lists N` | 改用磁碟區自己的紀錄 |

**`not using N data address(es) whose subnet the array does not report as carrying iSCSI: ...`。** 只有位在 `type` 包含 `data`、或 `allow_iscsi` 為 true 的子網路上的資料位址，才會被當成 iSCSI portal。子網路只供管理用時，這是正常的；如果列出的位址應該承載 iSCSI，請提供 `network_configs` 的 JSON。

**`Storage '<storeid>': the array reports no iSCSI data address on a subnet labelled 'L' (nimble-subnet).`** `nimble-subnet` 指定的子網路標籤，在作用中的網路設定裡沒有任何資料位址帶著它。標籤是完全比對的。請檢查儲存伺服器網路設定裡的標籤。

**`The array accepted the request but 'X' was still not listed after 30s.`** 建立被接受了，磁碟區卻沒有出現。重試之前，請先到儲存伺服器上確認它是否存在。

### 容量

**`Pool 'X' (nimble-pool) does not exist on the array.`**／**`pool 'X' does not exist on this array`。** `nimble-pool` 要寫成儲存伺服器上 pool 的名稱。它不可變更；還沒有建立任何磁碟區的話，請移除儲存區再重新加入。**`Folder 'F' (nimble-folder) does not exist in pool 'X'`** 與 **`Performance policy 'P' (nimble-perfpolicy) does not exist`**：資料夾必須已經存在於那個 pool，效能原則也必須以那個名稱存在；兩者都從不會被建立。

**`could not read capacity figures for pool 'X' (capacity, usage)`。** 讀取的欄位是 `capacity`、`usage` 與 `free_space`（NOT VERIFIED）。請提供 `GET /v1/pools/detail` 的 JSON。**`the array reports the usage figures of pool 'X' as not valid right now`**：pool 的 `usage_valid` 是 false；儲存伺服器算完使用量之後就會恢復。

### 裝置始終沒有出現

請先讀上面關於 `The device for volume '...' (WWID ...) did not appear within 60s` 的段落；Nimble 有兩點不同：

- **廠商閘門**是 vendor `Nimble` **而且** product `Server`，這是 multipath-tools 的表格為 Nimble 與 Alletra 5000/6000 給的字串（NOT VERIFIED）。
- **WWID** 預期是 `2` 接上磁碟區小寫的 `serial_number`，共 33 個字元（來自 HPE 的主機端函式庫，不是文件；NOT VERIFIED）。若開頭是 `3`，代表儲存伺服器也回報了 NAA 識別碼，而 `scsi_id` 會優先選它。

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
sg_inq -p 0x83 /dev/sdX
cat /etc/multipath/conf.d/hpenimble.conf
```

只要有一項和上面不同，請連同該磁碟區的 `serial_number` 一起回報：在它們一致之前，什麼都不可能運作。倒回時出現 `the array reported no usable serial number for it` 警告，也是同樣的情況。

Nimble 的 WWID 沒有文件記載的固定開頭，所以上面 LVM `global_filter` 的建議，在這個系列沒有現成的樣式：請從自己節點上的 `multipath -ll` 推出一個窄的樣式，絕不要用單純的 `/dev/mapper/2.*`。

### Nimble 的 multipath

本外掛寫出的 drop-in `/etc/multipath/conf.d/hpenimble.conf` 是：

```
devices {
    device {
        vendor               "^Nimble"
        product              "^Server"
        path_grouping_policy group_by_prio
        prio                 alua
        failback             immediate
        path_selector        "service-time 0"
        path_checker         tur
        fast_io_fail_tmo     5
        no_path_retry        30
        dev_loss_tmo         180
    }
}
```

有兩個值刻意和您在別處會看到的不同：

- multipath-tools 對這些儲存伺服器的內建項目是 `no_path_retry queue`；
- HPE 自己建議的設定是 `dev_loss_tmo infinity`。

兩者都不採用。用 `queue` 的話，所有路徑都斷掉的裝置上的 I/O 會永遠等待，碰到它的每一個行程（QEMU、`vgs`、PVE 的服務）都會進入不可中斷睡眠；見上面 D state 的段落。`no_path_retry 30` 是 HPE 自己的數字（30 × 預設 5 秒的輪詢間隔，排隊 150 秒），`dev_loss_tmo 180` 比它大，讓路徑撐過重試期間。控制器容錯移轉實際會讓路徑中斷多久，並不知道（規格 13.9 第 17 題）：如果容錯移轉超過 150 秒，客體看到的會是 I/O 錯誤而不是暫停。請回報您量到的時間，而不是把值改成 `queue`。Nimble 的 iSCSI 連線重新平衡也可能讓路徑短暫中斷（規格 13.9 第 16 題）。

請不要修改這個檔案（外掛會重寫它），也不要為這些 LUN 新增單一 WWID 的 `multipaths` 項目或資料中心 → SAN 的設定（見下面 PVE 9.3 的段落）。

**不要在 PVE 節點上安裝 Nimble Linux Toolkit（NLT，包括它的連線管理員 NCM）。** 它會自己管理 iSCSI session 與 multipath 設定，而 HPE 自己的 CSI 驅動文件說它不相容、不可一起安裝。它會和本外掛搶同樣的 session 與同樣的設定。

---

## PVE 9.3：SAN 頁面把本外掛的磁碟區列為未使用

有兩種操作會毀掉 LUN，而 Proxmox VE 9.3 會把本外掛的 LUN 列為兩者的候選：

- **抹除**：節點 → 磁碟 → SAN 的**抹除**（Wipe）按鈕；
- **在上面建立 LVM volume group**，不論從哪裡：資料中心 → SAN → **新增共用 LVM**（引導式的 Shared LVM on iSCSI 設定）、在命令列執行 `pvesm add lvm --base <lun>`、節點 → 磁碟 → **LVM** 或 **LVM-Thin**，以及建立 **Ceph OSD**。檢查寫在 PVE 的 `lvm_create_volume_group` 本身裡，所以每一條路徑問的都是同一個問題、得到同一個錯誤的答案；這不是某一個精靈的問題。

不要對本外掛的磁碟區做其中任何一項；每一項都會毀掉儲存伺服器上的客體磁碟。PVE 依自己的儲存判斷「使用中」，無法詢問第三方外掛，所以本外掛的磁碟區只有在同一台節點上有行程以寫入模式開啟它時才算使用中。為了讓客體可以遷移，磁碟區會一直對應到每一台節點，所以除了客體正在執行的那台以外，其他節點連執行中客體的磁碟都會列為 `unused`；停機客體的磁碟、範本，以及備份時讀取用的複製，則在每一台節點上都是 `unused`。

**iSCSI 請設定 `target`**（0.9.1 起，等每台節點都升級之後）：PVE 就會對這台節點經由儲存伺服器 target 連到的每一顆 LUN，拒絕這兩種操作，SAN 頁面的「使用者」欄也會列出這個儲存區。見 [CONFIGURATION](CONFIGURATION_zh-TW.md) 的〈`target`〉一節。如果外掛記錄了 `'target' is not set` 或 `'target' is '...', but the array serves`，那一行就附有完整的 `pvesm set` 指令。FC 沒有對應的做法：本節其餘的內容就是唯一的保護。

在那裡動任何 LUN 之前，請先到儲存伺服器上查。本外掛的磁碟區名稱是 `pve-<storeid>-...`（或 `<hpe-name-prefix>-<storeid>-...`）。在有 `hpemsa` 儲存的節點上，vendor 是 HP 或 HPE、product 是 MSA 的 LUN，在儲存伺服器確認之前，都應該當作是本外掛的磁碟區；在有 `hpenimble` 儲存的節點上，vendor 是 Nimble、product 是 Server 的 LUN 也一樣。

資料中心 → SAN 也負責管理 PVE 自己 SAN 儲存的 multipath，而那裡有一項設定會蓋過本外掛：針對單一 WWID 的項目可以把 **No Path Retry** 設為 `queue`，而單一 WWID 的項目優先於本外掛的 `devices` 區段。那顆 LUN 在所有路徑都斷掉時就會無限期排隊 I/O，上面的客體會卡住，而不是收到錯誤。請不要為本外掛的 LUN 新增項目。本外掛自己的拆除流程不受影響：移除 map 之前，它會在執行期間對那個 map 關閉排隊。

---

## 回報問題時要收集的資訊

```bash
pveversion -v | head -5
dpkg -l jt-pve-storage-hpe jt-pve-storage-dellemc 2>/dev/null | grep ^ii
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -iE 'hpe|<storeid>'
multipath -ll
cat /etc/multipath/conf.d/hpemsa.conf     # 或 hpenimble.conf
iscsiadm -m session                       # 或上面的 FC 指令
sed 's/hpe-password.*/hpe-password ***/' /etc/pve/storage.cfg
```

再加上儲存伺服器同一時段的資料：MSA 是事件紀錄（`show events`），以及訊息所提到的那個 `show` 指令的 JSON；Nimble 是群組的事件紀錄，以及訊息所提到的物件的 JSON（`GET /v1/volumes/detail?name=...` 等）。外掛回報的是儲存伺服器告訴它的內容；儲存伺服器通常說得更多。
