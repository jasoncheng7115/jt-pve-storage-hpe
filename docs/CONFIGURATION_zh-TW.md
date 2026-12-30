# 設定參數說明

English: [CONFIGURATION.md](CONFIGURATION.md)

> **Beta 版，從未在 HPE MSA 或 Nimble／Alletra 5000/6000 上執行過。** 下列每個選項都確實存在，
> 也由測試套件檢查，但凡是與儲存伺服器溝通的部分，都是依據 HPE 的文件寫成（MSA 2070/2072
> CLI Reference Guide；NimbleOS REST API Reference、HPE 的 SDK 與 OpenStack Cinder 驅動），
> 在實機上跑過之前一律是 **NOT VERIFIED**。清單請見 [TESTING_zh-TW.md](TESTING_zh-TW.md)。

HPE MSA 的儲存區類型是 `hpemsa`；HPE Nimble／Alletra 5000/6000 是 `hpenimble`，
說明在下方獨立的章節。MSA 的選項有兩種前置字串：

- `hpe-`：本專案共用層的每個系列都會用到的選項（管理位址、帳號、資料路徑、host 物件、逾時）；
- `msa-`：只在 MSA 上才有意義的選項（pool、磁碟區群組、分層親和性、快照保留、LUN 編號）。

PVE 會把節點上每個外掛的選項登記在同一份 schema 裡，同一個名稱宣告兩次，會讓節點上
所有的儲存區一起停擺，不只是這一個。這就是名稱刻意與 jt-pve-storage-dellemc 的
`dell-`、`pvault-` 不同的原因：兩個套件可以裝在同一台節點上。

## 開始之前：儲存區 ID

本節講的是 `hpemsa`。在 `hpenimble` 上，儲存區 ID 不會被截短：NimbleOS 的名稱可以有
215 個字元，ID 最多有 64 個字元會進入儲存伺服器。其中的標點（`-`、`_`、`.`）在那裡會變成
`.`，所以對群組而言 `nim-a`、`nim_a` 與 `nim.a` 是同一個儲存區，第二個在新增時就會被拒絕。
見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

**在 MSA 上，儲存區 ID 請控制在 6 個字元以內。** 本外掛在儲存伺服器上建立的每一個名稱都在
24 bytes 以內，這是 MSA 2070 對快照名稱的上限，而連結複製是以快照的形式建立的。因此
儲存區 ID 只有前 6 個字元會進入磁碟區名稱：名為 `msa1234` 的儲存區會建立
`pve-msa123-100-d0`。較長的 ID 仍然可以用，但儲存伺服器上看到的是截短後的那一個。

如果第二個儲存區的 ID 截短後與既有的相同，新增時就會被拒絕，因為兩者會互相擁有對方的
磁碟區。比較時標點符號一律視為 `_`，所以對儲存伺服器而言，`msa-1`、`msa.1` 與 `msa_1`
是同一個儲存區。請讓各儲存區 ID 在前 6 個字元內就以字母或數字區分開來。

## 共用選項（`hpe-`）

| 選項 | 型別 | 必填 | 預設 | 說明 |
|---|---|---|---|---|
| `hpe-portal` | string | **是，且不可變更** | — | 管理位址，可用逗號分隔多個：`192.0.2.10,192.0.2.11`。位址可以帶連接埠（`192.0.2.10:8443`）。MSA 沒有浮動的管理位址，所以請**兩個控制器都列入**，詳見下方〈管理位址〉。Nimble／Alletra 5000/6000 群組只有一個浮動的群組管理位址：填那一個；它的 REST 連接埠 5392 是 `hpenimble` 的預設值。儲存區建立後不能修改 |
| `hpe-username` | string | **是** | — | 儲存伺服器管理 API 的帳號。在 MSA 上需要 `standard` 或更高的角色，詳見下方〈專用帳號〉。在 Nimble 上，外掛需要的最小角色 NOT VERIFIED |
| `hpe-password` | string | **是** | — | 該帳號的密碼。不會寫進 `storage.cfg`，詳見下方〈密碼〉 |
| `hpe-ssl-verify` | boolean | 否 | `0` | 是否驗證儲存伺服器的 TLS 憑證。設為 `0` 時連線仍然加密，只是不檢查憑證。等儲存伺服器裝上本節點信任的憑證後，再設為 `1` |
| `hpe-protocol` | `iscsi` \| `fc` | 否 | `iscsi` | 資料路徑：Fibre Channel 或 iSCSI。**SAS 沒有實作**：以 SAS 連接的 MSA 無法用本外掛設定。在 Nimble 上，iSCSI 需要群組的 Group Scoped Target |
| `hpe-host-mode` | `per-node` \| `shared` | 否 | `per-node` | 每個 PVE 節點一個 host 物件（在 Nimble 上是一個 initiator group），或整個叢集共用一個。詳見下方〈Host 模式〉 |
| `hpe-cluster-name` | string | 否 | 叢集名稱 | host 物件或 initiator group 名稱 `pve-<叢集>-<節點>` 的中間部分。未設定時，`pvesm add` 會從 `/etc/pve/corosync.conf` 讀出 Proxmox 叢集的名稱，寫進儲存區設定；不在叢集中的節點則用 `pve`。請在建立儲存區時就決定 |
| `hpe-name-prefix` | string | 否 | `pve` | 這個儲存區建立的每一個磁碟區名稱的開頭。只有在兩個 Proxmox **叢集**共用同一台儲存伺服器時才需要。2 到 16 個小寫字母與數字，以字母開頭。只能在 `pvesm add` 時設定，詳見下方〈兩個叢集共用一台儲存伺服器〉 |
| `hpe-device-timeout` | 10–300 | 否 | `60` | 磁碟區完成對應之後，等待它的區塊裝置在節點上出現的秒數 |
| `hpe-portal-probe-timeout` | 0–30 | 否 | `2` | 僅限 iSCSI。在探索與登入之前，對每個 iSCSI portal 做 TCP 預檢的秒數。儲存伺服器會公布每一個資料連接埠，而一台節點常常只接了其中幾個；每個連不到的 portal 原本要花 30 秒探索加 60 秒登入。`0` 表示停用預檢 |
| `hpe-status-timeout` | 2–60 | 否 | `5` | pvestatd 健康路徑上的 API 逾時秒數。詳見〈高負載時真正會影響結果的選項〉 |
| `hpe-activate-deadline` | 0–300 | 否 | `30` | 僅限 iSCSI。portal 探索與登入迴圈的總時間預算（秒）。`0` 表示停用。詳見〈高負載時真正會影響結果的選項〉 |
| `hpe-rescan-interval` | 0–3600 | 否 | `300` | 週期性 SAN 重新掃描的最小間隔秒數。`0` 表示每次啟用都掃描。詳見〈高負載時真正會影響結果的選項〉 |
| `hpe-rollback-any-snapshot` | boolean | 否 | `0` | 允許倒回到「不是最新」的快照。預設關閉，因為 HPE 沒有說明倒回之後，那些在目標快照之後才建立的快照會怎麼樣；若儲存伺服器把它們丟棄了，PVE 仍會繼續列出已經不存在的還原點。請先在自己的儲存伺服器上確認行為，再開啟 |

## MSA 選項（`msa-`）

| 選項 | 型別 | 必填 | 預設 | 說明 |
|---|---|---|---|---|
| `msa-pool` | string | **是，且不可變更** | — | 新磁碟區建立在哪個 pool：虛擬儲存的 MSA 上是 `A` 或 `B`。HPE 的 `create volume` 規定必須指定 pool。儲存區建立後不能修改：這個儲存區建立過的每一個磁碟區都在這個 pool 裡。`pvesm status` 回報的是這個 pool 的容量 |
| `msa-volume-group` | string | 否 | — | 通常留空。把這個儲存區新建立的每一個磁碟區放進這個磁碟區群組：它是 MSA 上一組磁碟區的標籤，**不是磁碟群組**。`dgA01` 是磁碟群組，不該填在這裡；選擇磁碟的是 `msa-pool`。HPE 的手冊寫明，群組不存在時儲存伺服器會建立它。只影響設定之後建立的磁碟區 |
| `msa-tier-affinity` | `no-affinity` \| `archive` \| `performance` | 否 | `no-affinity` | 新磁碟區的分層親和性，用於有分層儲存的儲存伺服器。沒有分層的儲存伺服器收到 `archive` 或 `performance` 會怎麼處理，NOT VERIFIED |
| `msa-snapshot-retention` | `never-delete` \| `high` \| `medium` \| `low` | 否 | `never-delete` | 每個新磁碟區的快照所帶的保留優先權。預設為 `never-delete` 的原因，請見下方〈快照〉 |
| `msa-lun-id-base` | 1–200 | 否 | `1` | 外掛對應磁碟區時配發的最小 LUN ID。只要指定了主機，儲存伺服器就要求一個 LUN，所以外掛會從這個數字往上到 255，取最小的空號。如果同一批主機上低於它的 LUN ID 另有用途，就把它調高 |

## HPE Nimble／Alletra 5000/6000（`hpenimble`、`nimble-`）

> **從未在 NimbleOS 儲存伺服器上執行過。** 依據 HPE 的 NimbleOS REST API
> Reference、HPE 的 SDK 與 OpenStack Cinder 驅動程式寫成（開發規格第 13 章）。
> 凡是與儲存伺服器溝通的部分一律是 **NOT VERIFIED**。

第二種儲存區類型 `hpenimble` 用於 HPE Nimble Storage 與 HPE Alletra 5000/6000 群組。
它使用上面的共用 `hpe-` 選項，其中 `hpe-portal` 填群組**唯一的浮動管理位址**
（REST 走連接埠 5392，這是預設值），另外有下列自己的選項：

| 選項 | 型別 | 必填 | 預設 | 說明 |
|---|---|---|---|---|
| `nimble-pool` | string | **是，且不可變更** | — | 新磁碟區建立在哪個 pool。雖然每個群組都有一個叫 `default` 的 pool，仍然必填：默默使用 `default` 的儲存區，會回報並填滿一個沒有人選過的 pool。`pvesm status` 回報的是這個 pool 的容量 |
| `nimble-folder` | string | 否，不可變更 | — | 每個磁碟區都建立在這個資料夾中。資料夾必須已經存在於 **`nimble-pool` 之中**（資料夾名稱只在同一個 pool 內唯一）；本外掛從不建立或修改它 |
| `nimble-perfpolicy` | string | 否 | 儲存伺服器的預設值 | 新磁碟區的效能原則，以名稱指定。它決定區塊大小，之後無法變更。只影響設定之後建立的磁碟區 |
| `nimble-subnet` | string | 否 | 所有 iSCSI 資料子網路 | 僅限 iSCSI：只登入標籤為此值之子網路的資料位址。`hpe-protocol fc` 時忽略 |

**建立時就固定的：**`hpe-portal`、`nimble-pool` 與 `nimble-folder` 不能用 `pvesm set`
修改，`hpe-name-prefix` 只能在 `pvesm add` 時設定。pool 與資料夾就是這個儲存區的磁碟區
所在的地方：搬動任何一個，都會讓既有的每一個磁碟區屬於一個儲存區設定不再描述的地方。
`hpe-protocol`、`hpe-host-mode` 與 `hpe-cluster-name` 也請在建立時就決定：它們決定
initiator group 的名稱與通訊協定，而一個 initiator group 只屬於一種通訊協定。

iSCSI，透過 Group Scoped Target：

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images,rootdir
```

在名為 `mycluster` 的叢集上，這會在 `/etc/pve/storage.cfg` 留下：

```
hpenimble: nimble1
    hpe-portal 192.0.2.50
    hpe-username pveplugin
    hpe-protocol iscsi
    hpe-cluster-name mycluster
    nimble-pool default
    content images,rootdir
```

Fibre Channel，放在名為 `pool2` 之 pool 的一個資料夾中，指定效能原則，並限定三台節點：

```
hpenimble: nimfc
    hpe-portal 192.0.2.50
    hpe-username pveplugin
    hpe-protocol fc
    hpe-cluster-name mycluster
    nimble-pool pool2
    nimble-folder pve
    nimble-perfpolicy pve-vms
    nodes node1,node2,node3
    content images
```

`pve-vms` 代表群組上已經存在的一個效能原則；外掛從不建立效能原則，並以名稱完全比對。

### 本外掛對群組的要求

不符合時拒絕使用，而且本外掛從不修改群組設定：每一項都是群組層級的設定，也會影響群組的
其他每一台主機，所以那是儲存伺服器管理者的決定。

- **iSCSI 只支援 Group Scoped Target。** `group_target_enabled` 必須開啟，
  而且群組必須回報 `group_target_name`。外掛在作用中網路設定的每一個資料位址上
  （承載 iSCSI 的子網路，或只限 `nimble-subnet` 指定的那一個）登入這個 target 一次，
  本專案的主機端層對每個系列都是這樣運作的。Volume Scoped Target 每個磁碟區都要登入一次，
  不支援。新磁碟區以 `iscsi_target_scope group` 建立，以 volume scoped target 匯出的
  磁碟區一律不對應。Fibre Channel 沒有這個條件。
- **`unique_name_enabled` 必須關閉。** 開啟時群組會改寫新磁碟區的名稱，
  而本外掛是以自己取的名稱找到每一個磁碟區。
- **通訊協定必須啟用。** 群組對這個儲存區的 `hpe-protocol` 回報 `iscsi_enabled` 或
  `fc_enabled` 為 false 時拒絕。
- **節點上不要安裝 Nimble Linux Toolkit。** 它會自己管理 iSCSI session 與 multipath 設定；
  HPE 的 CSI 驅動文件說它不相容。

### 與 MSA 不同的地方

因為 NimbleOS 的要求：

- **Initiator group。** 每個節點是一個名為 `pve-<叢集>-<節點>` 的 initiator
  group（`hpe-host-mode shared` 時則是一個 `pve-<叢集>-shared`），通訊協定依
  `hpe-protocol`。不是本外掛建立的 initiator group 一律不修改。如果本節點的
  initiator 已經在某個 group 裡，只有在 `per-node` 模式、該 group 恰好只含本節點
  的 initiator、而且通訊協定相同時才會使用它；其他情況一律拒絕，並指出是哪個 group。
- **對應**就是存取控制紀錄，一律指向 initiator group，一律 `apply_to volume`；
  LUN 由群組挑選。不帶 initiator group 的紀錄會把磁碟區開放給每一個 initiator，
  所以請求的組法讓它不可能在沒有 initiator group 的情況下送出。
- **刪除與倒回** 都要先讓磁碟區離線，這是 NimbleOS 的要求，而有 initiator
  連線時它會拒絕離線。本外掛先移除每一個對應，最多等 30 秒讓儲存伺服器的
  `num_connections` 變成 0，再**不帶 `force`** 將它離線。儲存伺服器沒有回報
  連線數時，該作業一律拒絕。刪除或還原被拒絕時，磁碟區會重新上線，
  訊息中會說明它目前的狀態。倒回之後，磁碟區在客體下次啟動時重新對應。
- **有非本外掛建立之快照的磁碟區不刪除。** NimbleOS 會把那些快照一起刪掉。
- **複製**只從快照建立（連結複製用的是範本標記）。NimbleOS 的複製會繼承來源的
  對應；本外掛要求不繼承、移除它身上所有的對應，再重新讀一次清單。仍然帶有對應的
  複製會被刪掉，而不是拿來使用。
- **快照**以離線狀態、`expiry_after 0`（永不過期）建立，因此開啟
  `autoclean_unmanaged_snapshots_enabled` 的群組不會刪除 PVE 的快照。
  拒絕此欄位的韌體會記錄一次警告，並寫出群組的自動清除設定。
- **大小**以整數 MiB 送出、無條件進位，而且送的是新的總大小。NimbleOS 沒有記載
  最小的磁碟區，外掛也不套用任何下限。
- **有快照的磁碟區不能改名**：快照的名稱帶著所屬磁碟區的名稱。
- **沒有磁碟區總數的警告。** NimbleOS 沒有公布磁碟區或快照的上限；因為上限而被拒絕時
  （`SM_too_many`、`SM_limit_snap_*`），會依錯誤碼說明。

## PVE 標準選項

`nodes`、`disable`、`content`、`shared`，全部為選填。

- `content` 接受 `images`（VM 磁碟，預設值）與 `rootdir`（容器的根檔案系統）。兩者都要的話，
  請設 `content images,rootdir`。
- 這個類型的 `shared` 永遠是 `1`：不論設定中有沒有這一行，PVE 都把它當成共享儲存。
- `nodes` 用來把儲存區限定在接上 fabric、或連得到 iSCSI 連接埠的節點。

### `target`（iSCSI，PVE 9.3）

`target` 是 PVE 內建 iSCSI 儲存的屬性；從 0.9.1 起，本外掛也接受它，但絕不重複宣告（重複宣告會讓節點上所有儲存都失效）。
請把它設為儲存伺服器的 iSCSI target 名稱。

PVE 9.3 的 SAN 程式無法詢問第三方外掛哪些 LUN 是它的。它只認得幾種擁有者：volume group、LVM base 磁碟區、
NVMe-oF 子系統，以及某個儲存區的 `target` 所指名的 iSCSI target。設了 `target` 之後，對於這台節點經由那個 target 連到的 LUN，
PVE 會拒絕抹除，也會拒絕在上面建立 volume group，不論從哪條路徑（SAN 頁面的抹除、新增共用 LVM、`pvesm add lvm --base`、
磁碟 → LVM 或 LVM-Thin、Ceph OSD）；SAN 頁面的「使用者」（Used By）欄也會列出這個儲存區。

```bash
pvesm set msa1 --target <儲存伺服器的 iSCSI target 名稱>
```

- **等每一台節點都升級到 0.9.1 以後再設定。** `storage.cfg` 是整個叢集共用的。裝著舊版外掛的節點每次讀這個檔案都會記錄
  `unexpected property 'target'`，而且每次寫入這個檔案時都會把這個鍵丟掉。
- **名稱：** MSA 是 iSCSI 連接埠的 `target-id`；Nimble 是群組的 `group_target_name`。`iscsiadm -m session`
  會在這個儲存區每個 session 的最後一欄顯示它。外掛也會在每台節點上每天比對一次這個值與儲存伺服器為 portal 回報的名稱
  （不多發任何請求），缺少或錯誤時記錄下來，並附上完整的 `pvesm set` 指令。外掛絕不自己寫入 `storage.cfg`。
- **FC 沒有對應的做法。** FC 沒有 target 名稱，所以無法讓 PVE 認得 FC 的 LUN；FC 儲存區設了 `target` 什麼也保護不了，
  外掛每天會提醒一次。FC 上唯一的保護，就是 [TROUBLESHOOTING](TROUBLESHOOTING_zh-TW.md) 的「PVE 9.3」一節所說的規則。
- 這是第二道防線，不是許可：規則仍然是「絕不要抹除這些 LUN」。

## 範例

新增儲存區。密碼在這裡提供，並與 `storage.cfg` 分開存放：

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin --hpe-password '<密碼>' \
    --hpe-protocol fc \
    --msa-pool A \
    --content images,rootdir
```

在名為 `mycluster` 的叢集上，上面的指令在 `/etc/pve/storage.cfg` 留下的內容。
`hpe-cluster-name` 是 `pvesm add` 自動填入的；檔案裡沒有密碼：

```
hpemsa: msa1
    hpe-portal 192.0.2.10,192.0.2.11
    hpe-username pveplugin
    hpe-protocol fc
    hpe-cluster-name mycluster
    msa-pool A
    content images,rootdir
```

iSCSI，使用 pool B，放進儲存伺服器上既有的磁碟區群組，並限定在三台節點：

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

iSCSI 的資料位址沒有對應的選項。外掛會從儲存伺服器的連接埠清單讀出它們，並登入本節點
連得到的每一個。在 Nimble 上，外掛從群組的網路設定讀出它們，`nimble-subnet` 可以把範圍
縮小到一個子網路；`hpenimble` 的範例在上面那一節。

## 密碼

`hpe-password` 是敏感屬性。PVE 在寫入設定之前就把它從參數中取出，外掛再把它存到
`/etc/pve/priv/storage/<storeid>.pw`，權限 0600，也就是 PVE 自己的儲存類型存放機密的地方。
它不會出現在 `storage.cfg` 裡；那個檔案會複寫到每一台節點，網頁介面的 API 也會原樣傳回它。

要變更密碼：

```bash
pvesm set msa1 --hpe-password '<新密碼>'
```

沒有提到密碼的更新不會動到那個檔案。若有人手動把密碼寫進 `storage.cfg`，下一次執行
`pvesm set --hpe-password` 時密碼就會搬過去，`storage.cfg` 裡的明文也會在那時移除。

在 MSA 上，外掛先用 HPE 文件記載的 SHA-256 方式登入；儲存伺服器拒絕時，再改用 HTTP Basic
認證，這是 HPE 為 LDAP 帳號指定的方式。在 Nimble 上，外掛透過 HTTPS 把帳號與密碼放在
`POST /v1/tokens` 的本體中送出，並用 `DELETE /v1/tokens/<id>` 歸還每一個 session。

## 管理位址：兩個控制器都要列

本節講的是 MSA。Nimble／Alletra 5000/6000 群組只有一個浮動管理位址，控制器切換時它會
跟著群組走；填那一個就好。

MSA 的**每個控制器**（A 與 B）各有一個管理位址，沒有任何位址會在控制器故障時移到存活的
那一邊。因此 `hpe-portal` 要把兩個都填上，以逗號分隔。正在使用的位址不再回應時，外掛會換到
下一個位址、重新登入（session 屬於簽發它的那個控制器），並停留在有回應的位址上。

- **`hpe-portal` 在儲存區建立之後不能修改。** 請在 `pvesm add` 時就把兩個控制器都列入；
  事故當下才想改就來不及了。
- **資料路徑完全不需要這些。** FC 與 iSCSI 都同時通到兩個控制器，dm-multipath 與 ALUA
  會自己處理控制器容錯。本節只關於管理：狀態、配置、快照、刪除。
- 所有位址都失效時，一次狀態輪詢對每個位址各付出一次短逾時，節點上的其他儲存區不會被
  它拖住。

在儲存伺服器上執行 `show network-parameters`，可以看到兩個控制器的位址。

## 儲存伺服器上的名稱

MSA 上的名稱如下（`hpenimble` 的名稱帶著完整的儲存區 ID 與完整的快照名稱，見
[NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)）：

| 物件 | 名稱 | 範例 |
|---|---|---|
| VM 磁碟 | `<前置字串>-<storeid>-<vmid>-d<n>` | `pve-msa1-100-d0` |
| EFI 磁碟 | `<前置字串>-<storeid>-<vmid>-e<n>` | `pve-msa1-100-e0` |
| TPM 狀態 | `<前置字串>-<storeid>-<vmid>-t<n>` | `pve-msa1-100-t0` |
| cloud-init | `<前置字串>-<storeid>-<vmid>-ci` | `pve-msa1-100-ci` |
| 快照的記憶體狀態 | `<前置字串>-<storeid>-<vmid>-st-<快照>` | `pve-msa1-100-st-before` |
| 快照 | 由磁碟區算出的 8 個字元，接著 `-<快照>` | `7up7fdo6-before-upgrade` |
| host 物件 | `pve-<叢集>-<節點>`，或 `pve-<叢集>-shared` | `pve-mycluster-node1` |

這帶來四個結果：

- **儲存區 ID 會被截成 6 個字元**（見本頁開頭），其中的標點符號會變成 `_`。
- **快照名稱只保留前 15 個字元。** 快照在儲存伺服器上的名稱放不下所屬磁碟區的名稱，
  所以並不包含它；外掛改向儲存伺服器詢問快照屬於哪個磁碟區。留給 PVE 快照名稱的空間是
  15 個字元，因此 `before-upgrade-2026` 會存成 `before-upgrade`。同一顆磁碟的兩個快照，
  若名稱的前 15 個字元相同就會撞名，儲存伺服器會拒絕第二個。快照名稱請取短一點，
  並讓差異出現在前面。
- **快照的記憶體狀態能用的空間更少。** 它的磁碟區名稱帶有 VM ID，所以在 6 個字元的儲存區
  ID 與三位數的 VM ID 下，快照名稱只剩前 6 個字元。
- **host 名稱會截短以符合 32 bytes**：叢集名稱與節點名稱各 13 個字元。

若某個快照名稱只能以「被改動過」的形式存放，例如結尾是 `-` 的名稱，外掛會拒絕並說明它
會變成什麼名稱，而不是以一個與 VM 設定對不上的名稱存起來。

## 兩個叢集共用一台儲存伺服器

磁碟區名稱是由儲存區 ID 組成的，所以儲存區 ID 就是命名空間。**兩個 Proxmox 叢集若都把
儲存區取名為 `msa1`，就會共用每一個磁碟區名稱**：兩邊會互相列出對方的磁碟，在其中一邊
刪除也可能刪到另一邊。在同一個叢集內，外掛會拒絕兩個會撞名的儲存區，但它讀的是本機的
`storage.cfg`，看不到另一個叢集。新增儲存區時，外掛也會詢問儲存伺服器在它的前置字串下
是否已有磁碟區，有的話就發出警告。

有兩種分開的方式，第一種完全不花成本：

```bash
# 讓每個叢集用自己的儲存區 ID
pvesm add hpemsa msae ...
pvesm add hpemsa msaw ...

# 或保留 ID，讓每個叢集用自己的前置字串
pvesm add hpemsa msa1 --hpe-name-prefix east ...   # east-msa1-100-d0
pvesm add hpemsa msa1 --hpe-name-prefix west ...   # west-msa1-100-d0
```

**前置字串必須放得進 24 bytes 的預算。** 設定了 `hpe-name-prefix` 時，`pvesm add` 會檢查
這個儲存區可能需要的最長名稱，放不下就拒絕，並附上數字。實際上，前置字串加上（截短後的）
儲存區 ID **合計最多 8 個字元**：`east` 搭配 `msa1` 可以，搭配 `msa12` 就不行。明確設定
`hpe-name-prefix pve` 也受同樣的限制，所以想用 `pve` 的話，請不要設定這個選項。

**它不能事後修改。** 前置字串是這個儲存區已建立的每一個磁碟區名稱的一部分；改掉它並不會
替它們改名，而是會讓外掛再也找不到它們。因此變更它的更新會被拒絕。請建立一個使用你想要的
前置字串的新儲存區，再把磁碟搬過去。

## Pool 與 MSA-DP+ 的最小磁碟區

HPE：*"For an MSA-DP+ disk group, the minimum volume size is 8GiB."* PVE 會建立好幾種
遠小於此的磁碟：EFI 磁碟（528 KiB）、TPM 狀態與 cloud-init 磁碟（各 4 MiB）。它們本來就
對齊 MSA 的 4 MiB 粒度，所以只檢查粒度會讓它們通過。

外掛只在配置磁碟區時向儲存伺服器詢問（`show disk-groups pool <pool>`）這個 pool 是否含有
MSA-DP+ 磁碟群組，並把答案記住五分鐘。在 MSA-DP+ 的 pool 上，較小的磁碟區會以 8 GiB
建立，作業記錄中會說明。問不到儲存伺服器時，照樣套用這個最小值。MSA 的 pool 是虛擬的，
多出來的空間在寫入之前不佔實體容量。

HPE 沒有說明儲存伺服器對太小的磁碟區是拒絕，還是自行拉高。NOT VERIFIED。

每個大小在送出前都會**無條件進位**到 4 MiB 粒度：儲存伺服器是無條件捨去的，那會讓磁碟
比 PVE 要求的還小。

這些都不適用於 `hpenimble`：NimbleOS 的大小是整數 MiB（無條件進位），沒有記載任何下限，
外掛也不套用。單位到底是 MiB 還是 MB、群組是否其實有下限，都是 NOT VERIFIED。

## 快照

**保留優先權。** 當 pool 的快照空間用完、而它的限制原則是 `delete` 時，儲存伺服器會依保留
優先權刪除快照。PVE 不會得到通知，於是繼續列出已經不存在的快照。預設的
`msa-snapshot-retention never-delete` 會套用到每一個新磁碟區，讓它的快照永遠不會被選中。
儲存伺服器本身的預設限制原則是 `notify-only`。這個選項只影響設定之後建立的磁碟區。

**授權。** 沒有 HPE MSA Advanced Data Services 授權時，一台 MSA 總共只能有 64 個快照。
一個連結複製算一個，容器以 snapshot 模式備份時建立的暫時快照也算一個。快照被拒絕時，外掛
會詢問儲存伺服器（`show license`），只有儲存伺服器自己的數字顯示已達上限，錯誤訊息才會
提到授權。NOT VERIFIED。

**倒回**只能回到最新的快照，除非開啟 `hpe-rollback-any-snapshot`；請見選項表。Nimble
也一樣：HPE 同樣沒有記載還原會對較新的快照做什麼。

**在 Nimble 上**，保留優先權與授權都不適用。適用的是群組的
`autoclean_unmanaged_snapshots_enabled`：開啟時，群組會在 `group_snapshot_ttl` 之後
刪除未受管的快照，而每一個 PVE 快照都是未受管的。外掛建立每一個快照時都帶
`expiry_after 0`，永不過期。如果群組拒絕這個欄位，快照會在不帶它的情況下建立，並有一則
警告說明；那時請在群組上關閉自動清除。NOT VERIFIED。

## 磁碟區總數上限

這是 MSA 的限制。NimbleOS 沒有公布這樣的數字，所以 `hpenimble` 不會事先警告，只在被拒絕時
依錯誤碼說明。

一台 MSA 最多只能有 1024 個磁碟區。每顆 VM 磁碟、範本標記、連結複製都算一個，快照是否
也算在內則 NOT VERIFIED。外掛把 `pvesm status` 原本就會讀取的各 pool 磁碟區數量加總，
當儲存伺服器的數量達到上限的 90% 時，在 pvestatd 的記錄中寫入一次警告。狀態輪詢並沒有
因此多送任何指令。

## Host 模式

`per-node`（預設）為每個 PVE 節點註冊一個 host 物件，名稱為 `pve-<叢集>-<節點>`，裡面
放該節點的 FC WWPN 或 iSCSI IQN。每個磁碟區都會對應到每一台節點，所以線上遷移不必等待
對應，儲存伺服器也能顯示每條路徑屬於哪一台節點。

`shared` 為整個叢集註冊**一個 host 物件** `pve-<叢集>-shared`，把每一台節點的 initiator
都放進去。儲存伺服器上的物件較少，但儲存伺服器就無法區分各節點。它不是儲存伺服器上的
主機群組。

**已經在主機群組裡的 host，會被留在原處。** 一個 host 最多只能屬於一個主機群組，並透過
該群組被對應，所以搬動它會拿走那個群組對應的每一個磁碟區。外掛把每個磁碟區對應到 host，
絕不對應到群組。

請在建立儲存區時就決定模式與 `hpe-cluster-name`。兩者都是 host 物件名稱的一部分，而一個
initiator 只能屬於一個 host 物件：變更之後，外掛會用新的名稱尋找 host 物件，而只要
initiator 還在舊的物件裡，儲存伺服器就會拒絕建立新的。

在 Nimble 上，同樣的兩種模式建立的是 initiator group：每台節點一個
`pve-<叢集>-<節點>`，或一個 `pve-<叢集>-shared`，各自只放一種通訊協定的 initiator。
外掛建立自己的 initiator group，並把本節點的 initiator 加進去；它從不移除成員。不是它建立的
initiator group 一律不修改，只有在 `per-node` 模式、該 group 恰好只含本節點的 initiator、
通訊協定也和這個儲存區相同時才會使用。在 `shared` 模式下，已經在另一個 group 裡的 initiator
會被拒絕，因為它無法再加進叢集的 group。

### 儲存伺服器上原本就有的 host 物件

在這個外掛執行之前，儲存伺服器上常常已經為每台節點建好 host 物件——由當初設定 fabric
的人建立——以它自己的命名持有該節點的 initiator，而且已經有磁碟區對應在上面。一個 initiator
只能屬於一個 host，所以無法再建立第二個。從 0.9.3 起，在 `per-node` 模式下，如果既有的 host
物件只含這台節點的 initiator、沒有別的，外掛就直接使用它；這台節點目前斷線的 FC 連接埠也算是
它自己的。外掛不會改它的名稱，不會加入或移除任何 initiator，也不會動到它既有的對應。日誌會說明
一次；每台節點也會告訴其他節點自己是哪個 host，所以新磁碟仍然會對應到每一台。

其他情況一律拒絕，訊息裡會寫出名稱：

| 儲存伺服器上的狀況 | 處理方式 |
|---|---|
| 該 host 還含有不屬於這台節點的 initiator | 讓每台節點各有自己的 host 物件；對應到那個 host 的磁碟，另一台機器也看得到 |
| 一個 host 含有叢集的每一台節點，而且沒有別的 | 把它改名為 `pve-<叢集>-shared`，並設定 `hpe-host-mode shared` |
| 這台節點的 initiator 分散在好幾個 host | 把它們集中到同一個 |
| host 名稱含有空白，或英文字母、數字、`.`、`_`、`-` 以外的字元 | 改名 |

**不要為了排除這種訊息而刪除使用中的 host 物件**：使用它的伺服器會立刻看不到那些磁碟區。依 HPE 的
文件，改名（在 SMU 的「佈建 > 主機」，或 CLI 的 `set host name <新名稱> <舊名稱>`）只會改變名稱。

## 高負載時真正會影響結果的選項

多數預設值不需要動。以下三個值得在儲存區出狀況之前先理解。

### `hpe-status-timeout`

PVE 大約每十秒輪詢一次所有儲存區，而且是**一個接一個**進行。一個要三十秒才回應的儲存區，
會拖慢排在它後面的每一個儲存區，那些儲存區會在網頁介面上顯示為 `inactive`，即使它們
本身完全正常。

因此健康路徑使用較短的逾時，而且**只嘗試一次**。少了重試沒有任何損失：下一次輪詢本身
就是重試。只有在儲存伺服器的管理網路確實很慢時才調高它，並且要預期整個輪詢週期會跟著
變慢。

### `hpe-activate-deadline`

每個 iSCSI portal 各自有逾時限制，但整個迴圈沒有。一台公布八個 portal、其中三個接受 TCP
連線之後就不再回應的儲存伺服器，可以讓 `activate_storage` 卡上好幾分鐘。

當預算用盡**而且至少已有一條路徑可用**時，剩下的 portal 會留到之後的啟用，並以警告列出
是哪幾個。沒有任何路徑時絕不套用這個預算：一條路徑都沒有的時候，儲存區應該失敗，而不是
回報成功。

### `hpe-rescan-interval`

`activate_storage` 每次輪詢都會執行。若每次都重新掃描 SAN，等於每台節點每分鐘要做六次
全節點的 multipath 重新設定與 udev trigger，而 device-mapper 會一直處於變動中，偏偏那時
往往正有 VM 啟動或備份在尋找裝置。

只要本節點登入了新的 portal，仍然會**立即**重新掃描，所以新對應的磁碟區不會被延遲。這個
間隔只限制「找出經由其他途徑對應進來的磁碟區」的那一輪週期性掃描。

## 專用帳號

在 Nimble 上，也請替外掛準備一個專用帳號，以便分辨它的 session：每一個都帶著應用程式名稱
`jt-pve-storage-hpe`（`GET /v1/tokens`）。NimbleOS 的角色，以及外掛需要的最小角色，都是
NOT VERIFIED；角色不允許的請求會得到 401，外掛在重新登入一次之後，會把它回報為角色的問題，
而不是 session 過期。本節其餘內容是關於 MSA 的。

`hpe-username` 需要 `standard` 或更高的角色。HPE 的手冊把 `standard` 列為 `create volume`、
`create host` 與 `map volume` 的最低角色；`monitor` 只能讀取。用 `monitor` 帳號，儲存區
會顯示為 active，然後在建立第一顆磁碟時失敗。

一個管理 session 會佔用儲存伺服器上數量有限的名額之一，並一直存在到閒置逾時為止，預設是
1800 秒。外掛會結束自己的 session，但在清理之前就被終止的行程，會留下一個 session，
直到儲存伺服器讓它逾時。這個逾時可以逐一使用者設定，所以可以給外掛一個 session 很快就
過期的帳號，管理者的帳號則維持預設值：

```
create user roles standard interfaces wbi timeout 120 pveplugin
```

- **120 秒是 MSA 接受的最小值**，範圍是 120–43200。
- **`interfaces wbi`** 的用意是不讓這個帳號使用 CLI 與 SFTP／FTP。HPE 說 `wbi` 是網頁
  介面，但沒有說它的 HTTPS API 算哪一個介面值；在同一個控制器平台的 PowerVault ME 上，
  API 走的是 `wbi`。在 MSA 上 NOT VERIFIED：如果外掛用這個設定登入不了，請加上 `cli`。
- **不要在指令列上寫密碼**，讓 CLI 互動式提示輸入。儲存伺服器的 CLI 不使用 shell 的引號
  規則：`password 'secret'` 會把引號算進密碼。HPE 對密碼的規定是 8 到 64 個字元，不能有
  空白，也不能有 `" ' , < > \` 中的任何一個；全為 ASCII 的密碼必須包含大寫字母、小寫字母、
  數字，以及一個其他字元。

接著把儲存區指向這個帳號。這一側**是** shell，所以照常加引號：

```bash
pvesm set msa1 --hpe-username pveplugin --hpe-password '<密碼>'
systemctl restart pvestatd
```

之後儲存伺服器上的 `show sessions` 就能以使用者名稱區分外掛的 session 與人的 session。
在 MSA 2070 上，`clear sessions user pveplugin` 可以結束外掛的 session，而不影響其他人的
（MSA 2060 的手冊沒有列出 `clear sessions`）。

## 驗證設定

```bash
pvesm status                        # pool 的容量，以及儲存區是否為 active
pvesm list msa1                     # PVE 認得的磁碟區
journalctl -t pvestatd | grep hpe:  # 外掛輸出的訊息
```

遇到問題時，[TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md) 從你看到的訊息開始說明。
