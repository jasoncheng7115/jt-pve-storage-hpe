# 命名慣例

English：[NAMING_CONVENTIONS.md](NAMING_CONVENTIONS.md)

從開頭到「外掛絕不碰的東西」為止的各節，說明的是 MSA（`hpemsa`），實作於 `HPE::MSA::Naming`，它繼承 `HPE::Common::Naming`。`t/01-naming.t` 涵蓋雙向轉換，`t/13-hostile.t` 則專門攻擊擁有權閘門。這些段落的每一個範例都是由這段程式碼產生的；除非另外註明，儲存的名稱都是 `msa1`。

HPE Nimble／Alletra 5000/6000（`hpenimble`）有自己的理由，命名方式不同：見最後一節「HPE Nimble／Alletra 5000/6000」。

## 為什麼每個名稱都在 24 bytes 以內

HPE 的 MSA 2070/2072 CLI Reference Guide 允許磁碟區名稱 32 bytes，快照名稱則是 **24** bytes。2060 的手冊兩者都寫 32；一個 storage type 涵蓋兩代機型，所以採用較嚴格的規則。

24 bytes 在兩個地方改變了設計：

1. **外掛產生的每一個名稱都在 24 以內，磁碟區也一樣。** MSA 上的連結複製，是一個被賦予磁碟區形式名稱的快照（MSA 的快照可寫入、可對應，所以不需要複製任何資料），而且是用 `create snapshots` 建立的，因此受快照名稱的上限約束。一顆可以作為磁碟區存在、卻無法作為複製存在的磁碟，會讓「複製這台 VM」只在某些 VM 上失敗。
2. **快照的名稱無法包含它所屬磁碟區的名稱。** 本外掛移植來源 PowerVault 的命名方式 `{volume}-s-{snapname}`，光是磁碟區就可能用掉 24 bytes。所以快照改以磁碟區的一個短鍵值命名（見下方）。

名稱只使用 `A-Z a-z 0-9 _ -`。MSA 對磁碟區、快照與主機各自排除不同的字元；只用這組字元，三者的規則都能滿足。任何名稱中都**沒有點號**：MSA 的 `map` 與 `unmap` 會把 `<name>.*` 讀成主機、把 `<name>.*.*` 讀成主機群組，所以名稱中的點號，對正要處理它的指令來說是有歧義的。

## 儲存的前置字串

外掛建立的每一個磁碟區都命名為 `pve-{storage}-…`：

- **`pve`** 是名稱前置字串。除非該儲存設定了 `hpe-name-prefix`，否則就是 `pve`。這個選項只為一種情況而存在：兩個 Proxmox 叢集接上同一台儲存伺服器，而且都把某個儲存命名為 `msa1`。否則命名空間就是 storage id，兩邊會共用每一個磁碟區名稱。它只能在建立儲存時決定；之後再改，外掛就再也找不到已經建立的任何磁碟區，所以 `pvesm set` 會拒絕。設定 `hpe-name-prefix lab` 時，VM 100 的第一顆磁碟是 `lab-msa1-100-d0`。
- **`{storage}`** 是 storage id **的前 6 個字元**，`A-Z a-z 0-9 _` 以外的每一個字元都會變成 `_`，連字號也是。

6 個字元是為了替最壞的情況留下空間：PVE 允許的最大 VMID（九位數）加上兩位數的磁碟編號，`pve-abcdef-999999999-d99` 剛好 24 bytes。比 `pve` 長的名稱前置字串會讓空間更少；前置字串與 storage id 的組合若會讓名稱放不下，`pvesm add` 會拒絕。

| Storage id | 名稱中的前置字串 |
|---|---|
| `msa1` | `pve-msa1-` |
| `msa1234` | `pve-msa123-` |
| `msa-1` | `pve-msa_1-` |
| `msa.1` | `pve-msa_1-` |

連字號變成 `_`，是為了讓一個儲存的前置字串永遠不會是另一個儲存前置字串的開頭：否則 `ms` 與 `ms-a` 會得到 `pve-ms-` 與 `pve-ms-a-`，儲存 `ms` 就會把另一個儲存的磁碟區當成自己的。

**這個轉換是有損的，而外掛選擇拒絕它的後果。** `msa-1` 與 `msa.1` 都會變成 `msa_1`；`msa1234` 與 `msa1235` 都會變成 `msa123`。兩個這樣的儲存放在同一台儲存伺服器上，會共用每一個磁碟區名稱：彼此都會列出對方的磁碟，從其中一個刪除磁碟就等於從另一個刪除，而擁有權閘門對兩者都會通過。24 bytes 裡沒有空間在名稱中解決這件事，所以前置字串與既有 `hpemsa` 儲存相同的儲存，`pvesm add` 會拒絕，並指出是和哪一個儲存相撞。在那個當下 storage id 還能自由更改；一個已經存放了磁碟區的儲存則不然。

## 磁碟區

| PVE 磁碟區 | 儲存伺服器上的磁碟區 | 範例（VM 100） |
|---|---|---|
| `vm-{vmid}-disk-{n}` | `pve-{storage}-{vmid}-d{n}` | `pve-msa1-100-d0` |
| `base-{vmid}-disk-{n}`（範本） | `pve-{storage}-{vmid}-d{n}` | `pve-msa1-100-d0` |
| `vm-{vmid}-cloudinit` | `pve-{storage}-{vmid}-ci` | `pve-msa1-100-ci` |
| `vm-{vmid}-efidisk{n}` | `pve-{storage}-{vmid}-e{n}` | `pve-msa1-100-e0` |
| `vm-{vmid}-tpmstate{n}` | `pve-{storage}-{vmid}-t{n}` | `pve-msa1-100-t0` |
| `vm-{vmid}-efi-enroll` | `pve-{storage}-{vmid}-ee` | `pve-msa1-100-ee` |
| `vm-{vmid}-fleece-{n}` | `pve-{storage}-{vmid}-f{n}` | `pve-msa1-100-f0` |
| `vm-{vmid}-state-{snap}`（RAM 狀態） | `pve-{storage}-{vmid}-st-{snap 或摘要}` | `pve-msa1-100-st-before` |

容器的根磁碟和其他磁碟一樣是 `vm-{vmid}-disk-{n}`。`cloudinit`、`efi-enroll`、`fleece` 與 `state` 是 PVE 自己組出來再交給外掛的名稱；因為 PVE 的寫法放不下，這裡各有一個簡短形式。除了必須以摘要取代的 RAM 狀態名稱（見下方）之外，每一個都能解碼回 PVE 給的名稱。

數字只接受標準寫法。`pve-msa1-0100-d0` 與 `pve-msa1-100-d00` 不是本外掛會寫出的名稱，也不會被當成 VM 100 的磁碟 0：一個手動建立、卻被解碼成某顆真實磁碟第二份副本的磁碟區，會通過擁有權閘門，而釋放它就會釋放那顆真實的磁碟。

**範本沿用它原本磁碟區的名稱。** `base-100-disk-0` 與 `vm-100-disk-0` 是儲存伺服器上的同一個磁碟區；讓它成為範本的是下方的標記快照，絕不是名稱。沒有任何地方會靠讀名稱來判斷「是不是範本」。

**RAM 狀態的名稱，不是原樣放得下，就是以摘要取代。** 留給快照名稱的空間是 15 −（名稱中 storage id 的字元數）−（VMID 的位數）；儲存 `msa1`、VM 100 時是 8 個字元。快照名稱若**短於**這個空間、而且不需要改動任何字元，就原樣使用：`vm-100-state-before` 是 `pve-msa1-100-st-before`。其他名稱一律以該名稱的十六進位摘要取代，而且剛好填滿空間：`before-upgrade` 得到 `pve-msa1-100-st-5b6aec9e`，`before-update` 得到 `pve-msa1-100-st-16a5095e`。

這取代的是把長名稱截短的做法，而那種做法並不安全：RAM 狀態磁碟區的名稱是 PVE 指定的，外掛在儲存伺服器上發現同名磁碟區時，會把它當成先前失敗嘗試的殘留而回收。兩個名稱被截成同一段文字的快照會共用一個磁碟區，建立第二個時就會刪掉第一個的 RAM 狀態。兩種形式以長度區隔：原樣使用的名稱一定短於空間，摘要一定填滿空間，所以摘要永遠不會等於某個名稱。storage id 與 VMID 越長，摘要的位數越少；storage id 用滿 6 個字元、VMID 又是九位數時，完全沒有空間，包含 RAM 的快照會被拒絕。

而且只有原樣形式的名稱會被回收。較短的摘要仍可能相撞，已經存在、名稱是摘要形式的磁碟區無法證明是這個快照的殘留，所以在它上面配置會被拒絕，而不是刪掉它（訊息見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)）。

## 快照與範本標記

| PVE 物件 | 儲存伺服器上的物件 | 範例 |
|---|---|---|
| 磁碟區的快照 `{snap}` | 快照 `{tag}{key}-{snap}` | `7up7fdo6-before` |
| 範本標記 | 快照 `{tag}{key}_b` | `7up7fdo6_b` |

範例是針對 `pve-msa1-100-d0`。

- **`{tag}`** 是由儲存的前置字串推導出的 2 個 base32 字元（`pve-msa1-` 得到 `7u`），同一個儲存的每一個快照都相同。
- **`{key}`** 是由磁碟區完整名稱推導出的 6 個 base32 字元（`pve-msa1-100-d0` 得到 `p7fdo6`；`pve-msa1-100-d1` 得到 `y4am4l`）。
- **`{snap}`** 是 PVE 的快照名稱，最多 15 個字元。較長的名稱會截成 15 個：`a-very-long-snapshot-name-2026` 會變成 `a-very-long-sna`。截短的方式是固定的，所以之後的每一次查詢、刪除與倒回都還找得到它。同一顆磁碟上前 15 個字元相同的兩個快照無法同時存在：第二個會因為名稱已被使用而被拒絕，絕不會蓋過第一個。
- 儲存伺服器會**改寫**而不只是截短的名稱，則直接拒絕，並告訴您會變成什麼名稱：`trailing-` 會被存成 `trailing`，之後就會以一個 VM 設定裡沒有的名稱被列出。

鍵值是單向的：快照的名稱不再說明它屬於哪個磁碟區。**儲存伺服器會說。** `show snapshots` 會回報 `volume-parent`，也就是「建立快照所依據的磁碟區名稱」（snapshots basetype），外掛再從它重新計算名稱，以證明兩者是一對（`snapshot_belongs_to`）。只有重新計算後完全相符的名稱才會被接受：鍵值剛好相同的另一個磁碟區不行，有人手動輸入、形式正確的名稱也不行。

`volume-parent` 只從 `show snapshots` 讀取。同一個欄位名稱在 `show volumes` 的資料列中是母磁碟區的**序號**，不是名稱；從那裡讀，每一次刪除快照都會被拒絕。

tag 讓只看名稱的擁有權閘門，不必詢問儲存伺服器就能拒絕別的儲存的快照。它只有 10 bits，足以做到這件事，但不足以單獨授權刪除，所以每一條會刪除快照的路徑，都還會向儲存伺服器詢問它的母磁碟區並加以證明。同一個儲存中兩個磁碟區的鍵值相撞（30 bits）時，結果是第二個快照建立時被拒絕，絕不會建立成錯誤磁碟區的快照。

## 連結複製

連結複製是範本標記的一個快照，並被賦予磁碟區形式的名稱：

| PVE 磁碟區 | 儲存伺服器上的物件 |
|---|---|
| `base-100-disk-0/vm-101-disk-0` | `pve-msa1-101-d0`，是 `7up7fdo6_b` 的快照 |

`parse_volname` 回傳的磁碟區名稱是末端的 `vm-101-disk-0`，和 PVE 的 RBD 外掛相同：磁碟搬到其他類型的儲存時，PVE 會用它組出目的地的名稱。連結複製和其他磁碟區一樣可以有自己的快照（`pve-msa1-101-d0` 的是 `7ughe477-before`）。

連結複製也會占用 MSA 的快照授權額度：沒有 HPE Advanced Data Services 授權時，總共 64 個。

## 暫時複製

要透過區塊裝置讀取某個快照時（例如匯出快照），外掛會為它建立一個短暫存在的複製：

| 物件 | 名稱 | 範例 |
|---|---|---|
| 暫時複製 | `{volume}-t{token}` | `pve-msa1-100-d0-t2345123` |

token 是一個由行程與時間組成的值，在名稱截成 24 bytes 之後剩下的部分；它只需要區分同時進行的嘗試。storage id 用滿 6 個字元、VMID 又有 7 位數以上時，沒有空間放它，透過裝置讀取該 VM 的快照會被拒絕。

TPM 狀態磁碟的名稱也是以 `-t` 結尾（`pve-msa1-100-t0`），所以兩種形式要小心區分：名稱先整個解碼，只有解碼失敗時，才從**最後一個** `-t` 切開，而且切開後前面的部分必須能解碼成本儲存的磁碟區。`pve-msa1-100-t0` 是 TPM 磁碟；`pve-msa1-100-t0-t2345123` 則是它的暫時複製。暫時複製的回收程序只處理記錄在外掛自己狀態檔中的複製，而且只處理具有暫時複製形式的已記錄名稱。

## 主機

| PVE 物件 | 儲存伺服器上的物件 | 範例 |
|---|---|---|
| 節點（`hpe-host-mode per-node`） | 主機 `pve-{cluster}-{node}` | `pve-pve-node1` |
| 叢集（`hpe-host-mode shared`） | 單一主機 `pve-{cluster}-shared` | `pve-pve-shared` |

`{cluster}` 是 `hpe-cluster-name`，預設為 `pve`。主機名稱最多 32 bytes，所以叢集與節點兩部分各自截成 13 個字元，點號則變成 `_`。shared 模式建立的是一個放了所有節點 initiator 的主機物件，不是主機群組。

一個 initiator 只能屬於一個主機物件。如果某台節點的 initiator 已經屬於操作者建立的某個主機，建立 `pve-pve-node1` 就會失敗，錯誤訊息會直接說明；外掛不會搬移該 initiator，也不會更動那個主機。已經在某個主機群組裡的主機會留在原處，外掛透過該群組對應，因為群組裡的主機無法以其他方式對應。

## 外掛絕不碰的東西

每一條列舉、刪除與清理路徑的擁有權閘門，都是 `is_pve_managed_volume($name, $storeid)`，而且一律帶上 storage id。沒有 storage id 的話，這個檢查只能證明名稱看起來像某個 PVE 儲存的，不足以授權刪除。

| 名稱 | 對儲存 `msa1` 而言 |
|---|---|
| `pve-msa1-100-d0` | 自己的 |
| `pve-msa1-100-t0` | 自己的（TPM 磁碟） |
| `pve-msa1-100-d0-t2345123` | 自己的（暫時複製） |
| `7up7fdo6-before` | 依 tag 是自己的；要等 `volume-parent` 證明之後才會刪除 |
| `pve-msa2-100-d0` | 別的儲存的 |
| `pve-msa1-0100-d0` | 不是本外掛會寫出的名稱 |
| `pve-msa1-100-disk0` | 不是本系列的形式 |
| `production-lun-7` | 不是自己的 |

不是自己的東西，絕不會被讀進 PVE、改名、解除對應或刪除。操作者建立的 pool、主機群組與主機，都維持原狀。

## HPE Nimble／Alletra 5000/6000

實作於 `HPE::Nimble::Naming`，它繼承 `HPE::Common::Naming`。`t/21-nimble-naming.t` 涵蓋它，用了約 35 個刻意構造來破壞它的名稱與 16,000 個隨機名稱。下面每一個範例都是由這段程式碼產生的；除非另外註明，儲存的名稱都是 `nimble1`。名稱規則來自 HPE 的 NimbleOS REST API Reference，沒有在儲存伺服器上驗證過（NOT VERIFIED）。

### NimbleOS 允許什麼，以及這改變了什麼

| 物件 | NimbleOS 的規則 |
|---|---|
| 磁碟區、快照 | 最多 **215** 個字元：英文字母、數字、`-`、`:` 與 `.`；不能以 `-`、`:` 或 `.` 開頭 |
| Initiator group | 最多 **64** 個字元，同一組字元，第一個必須是英數字 |

和 MSA 的兩個差異決定了其他一切：

1. **空間足夠。** 215 個字元放得下 PVE 可能產生的任何名稱，所以沒有任何名稱會被截短或以摘要取代。MSA 的 RAM 狀態摘要、15 個字元的快照名稱、6 個字元的 storage id，在這裡都不存在。截短正是在 MSA 上弄丟快照 RAM 狀態的原因（兩個名稱被截成同一段文字，第二個回收了第一個的磁碟區）；名稱保持完整，這個前提就不會成立。放不下的名稱會被拒絕，絕不截短。
2. **沒有底線。** Common 的命名把儲存伺服器拒絕的每個字元換成 `_`，並把連續的 `_` 合併。這兩件事在這裡都不對：`_` 本身就會被拒絕，而合併不是一對一的（`a__b` 與 `a_b` 會變成同一個名稱，兩個 PVE 快照就會共用一個儲存伺服器上的快照）。這個系列改用 `.`，而且從不合併。

從不產生 `:`。多租戶的群組可能用它分隔資料夾與名稱；這只是推測，所以乾脆避開這個字元。

### 儲存的前置字串

每一個磁碟區都命名為 `pve-{storage}-…`，其中 `pve` 是 `hpe-name-prefix`（與 MSA 相同），`{storage}` 是 storage id，`-`、`_` 與 `.` 一律換成 `.`，最多 64 個字元：

| Storage id | 名稱中的前置字串 |
|---|---|
| `nimble1` | `pve-nimble1-` |
| `nim_a` | `pve-nim.a-` |
| `ms` | `pve-ms-` |
| `ms-a`、`ms_a`、`ms.a` | `pve-ms.a-`（相同） |

`-` 是欄位分隔字元，所以不能出現在 storage 欄位裡面；把它換成 `.`，`ms` 與 `ms-a` 就能分開（`pve-ms-` 不是 `pve-ms.a-` 的開頭）。這個轉換仍會把 `ms-a`、`ms_a` 與 `ms.a` 對到同一個前置字串，`pvesm add` 會拒絕第二個這樣的儲存，並指出第一個是誰，與 MSA 相同。這項檢查會和兩種類型的所有儲存比較，所以 `hpemsa` 儲存 `msa1234`（前置字串 `pve-msa123-`）與 `hpenimble` 儲存 `msa123`（也是 `pve-msa123-`）即使在不同的儲存伺服器上，也會被當成一對而拒絕。

設定 `hpe-name-prefix lab` 時，VM 100 的第一顆磁碟是 `lab-nimble1-100-disk0`。

### 磁碟區

| PVE 磁碟區 | 儲存伺服器上的磁碟區 | 範例（VM 100） |
|---|---|---|
| `vm-{vmid}-disk-{n}` | `pve-{storage}-{vmid}-disk{n}` | `pve-nimble1-100-disk0` |
| `base-{vmid}-disk-{n}`（範本） | `pve-{storage}-{vmid}-disk{n}` | `pve-nimble1-100-disk0` |
| `vm-{vmid}-cloudinit` | `pve-{storage}-{vmid}-cloudinit` | `pve-nimble1-100-cloudinit` |
| `vm-{vmid}-efidisk{n}` | `pve-{storage}-{vmid}-efidisk{n}` | `pve-nimble1-100-efidisk0` |
| `vm-{vmid}-tpmstate{n}` | `pve-{storage}-{vmid}-tpmstate{n}` | `pve-nimble1-100-tpmstate0` |
| `vm-{vmid}-efi-enroll` | `pve-{storage}-{vmid}-efienroll` | `pve-nimble1-100-efienroll` |
| `vm-{vmid}-fleece-{n}` | `pve-{storage}-{vmid}-fleece{n}` | `pve-nimble1-100-fleece0` |
| `vm-{vmid}-state-{snap}`（RAM 狀態） | `pve-{storage}-{vmid}-state-{E(snap)}` | `pve-nimble1-100-state-before.up`（快照 `before_up`） |

與 MSA 相同：範本沿用它磁碟區的名稱；數字只接受標準寫法（`pve-nimble1-0100-disk0` 不是 VM 100 的磁碟）；沒有任何地方靠讀名稱來判斷「是不是範本」。

### 快照名稱：`E`，以及為什麼只接受 PVE 的字母表

PVE 的快照名稱經由一種編碼 `E` 放進儲存伺服器上的名稱：`_` 變成 `.`，其他字元不變。`before_up` 是 `before.up`。

`E` 只接受 PVE 自己允許的快照名稱：一個英文字母開頭，之後是英文字母、數字、`-` 與 `_`。PVE 的名稱裡從不會有 `.`，所以 `E` 是一對一的：`before.up` 只可能來自 `before_up`，也會解碼回它。這個字母表以外的名稱一律**拒絕，不替換**：`before.up`、`_x`、`1abc` 與 `a b` 都會以 `The snapshot name '...' cannot be stored on this array` 被拒絕。替換正是兩個名稱撞在一起的方式；拒絕才能讓編碼保持精確，而這些名稱也都不可能來自 PVE。

第一個字元必須是英文字母還有另一個理由：不這樣的話，`{volume}.pve-snap-.` 會被解碼成名為 `_` 的快照，這是任何 PVE 都不可能建立的，卻會通過擁有權閘門。它不是本外掛的名稱。

這裡的名稱區分大小寫（`Before_Up` 與 `before_up` 是兩個快照）。儲存伺服器是否把它們當成同一個，沒有文件（規格 13.9 第 18 題）；如果是，第二次建立會以重複為由被拒絕，絕不會套用到第一個上。

### 快照與範本標記

| PVE 物件 | 儲存伺服器上的物件 | 範例 |
|---|---|---|
| 磁碟區的快照 `{snap}` | 快照 `{volume}.pve-snap-{E(snap)}` | `pve-nimble1-100-disk0.pve-snap-before.up` |
| 範本標記 | 快照 `{volume}.pve-base` | `pve-nimble1-100-disk0.pve-base` |

和 MSA 不同，快照的名稱帶著它所屬磁碟區的完整名稱。

**為什麼只有固定種類的磁碟區才有快照。** `E` 會把名為 `x_pve-snap-y` 的 PVE 快照變成 `x.pve-snap-y`，其中就含有快照中綴 `.pve-snap-` 本身，而這個快照的 RAM 狀態磁碟區也含有它。Common 的解碼取最後一個中綴，會在錯誤的位置切開這種名稱。這個系列用結構解決，而不是換一個比較少見的中綴：

- 只有**固定種類**的磁碟區（`disk`、`cloudinit`、`efidisk`、`tpmstate`、`efienroll`、`fleece`）才能有快照、範本標記或暫時複製。這些正是 PVE 會拍快照的種類；RAM 狀態磁碟區從不會被拍快照，編碼器也會拒絕（`'pve-nimble1-100-state-before.up' is not a disk volume this plugin names, so it cannot have a snapshot on this family`）。
- 固定種類的名稱裡沒有 `.pve-snap-`（它唯一的點號在 storage 欄位裡，而那裡沒有 `-`），所以在 `{volume}.pve-snap-{E(s)}` 裡，中綴一定是第一個。解碼器先比對磁碟區的文法，再預期中綴緊接在後；它從不搜尋。
- 狀態磁碟區的自由文字緊接在 VMID 之後的 `-state-` 後面，而快照在那個位置是固定的種類字。

所以下面每一個都只有一種解碼結果：

| 儲存伺服器上的名稱 | 解碼為 |
|---|---|
| `pve-nimble1-100-disk0.pve-snap-x.pve-snap-y` | `pve-nimble1-100-disk0` 的快照 `x_pve-snap-y` |
| `pve-nimble1-100-state-x.pve-snap-y` | 快照 `x_pve-snap-y` 的 RAM 狀態磁碟區 |
| `pve-nimble1-100-state-x.pve-snap-y.pve-snap-z` | 快照 `x_pve-snap-y_pve-snap-z` 的 RAM 狀態磁碟區 |

**名稱不是擁有權的唯一證明。** NimbleOS 依磁碟區的 id 逐一列出它的快照。外掛一律透過名稱所指的那個磁碟區查詢，而且只保留 `vol_id` 屬於該磁碟區的資料列；只有名稱與儲存伺服器的 `vol_id` 一致時，快照才會被刪除。

### 連結複製與暫時複製

| PVE 物件 | 儲存伺服器上的物件 | 範例 |
|---|---|---|
| `base-100-disk-0/vm-101-disk-0` | 範本標記的 NimbleOS 複製 | `pve-nimble1-101-disk0`，由 `pve-nimble1-100-disk0.pve-base` 複製而來 |
| 暫時複製（透過裝置讀取快照時） | `{volume}-tmpsnap-{token}` | `pve-nimble1-100-disk0-tmpsnap-k3x9q2` |

NimbleOS 的複製是由快照建立的磁碟區，名稱就是一般的磁碟區名稱。一個磁碟區是不是連結複製，是從儲存伺服器上它的資料列讀出來的（`base_snap_name` 指向本儲存的範本標記，`parent_vol_name` 指向範本），從不靠名稱判斷。暫時複製的 token 是每次嘗試各自產生的英數字（上面的 `k3x9q2` 只是範例）；不論 VMID 多長都放得下。

### Initiator group

| PVE 物件 | 儲存伺服器上的物件 | 範例 |
|---|---|---|
| 節點（`hpe-host-mode per-node`） | initiator group `pve-{cluster}-{node}` | `pve-pve-node1` |
| 叢集（`hpe-host-mode shared`） | 單一 initiator group `pve-{cluster}-shared` | `pve-pve-shared` |

這裡開頭的 `pve` 是固定的，不受 `hpe-name-prefix` 影響。`{cluster}` 是 `hpe-cluster-name`（預設 `pve`），同樣轉換成 `.`，並截成 20 個字元：`production-cluster-east-2` 得到 `pve-production-cluster-e-node1`。外掛列出自己的 initiator group 時也用 20，兩者必須一致。

節點部分只要放得進 64 個字元就原樣使用（`node_1` 得到 `pve-pve-node.1`）。放不下的節點名稱，或名稱剛好就是 `shared`（否則會變成共用群組的名稱），會換成 `h` 加上一段剛好填滿 64 個字元的十六進位摘要：

| 節點名稱 | Initiator group |
|---|---|
| `node1` | `pve-pve-node1` |
| 55 個 `n` | `pve-pve-nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn` |
| 56 個 `n` | `pve-pve-h65ff2f08535b7194b4780661e10302d05df32f35801c6e93b2ca00b` |
| `shared` | `pve-pve-h244ea46996cbb9e9d9dd6aebccee881b68ebdd7295235f730c77bea` |

沒有任何原樣名稱會有那麼長，所以兩種形式不會相撞。

外掛沒有建立的 initiator group 從不被修改：只有在 per-node 模式下、它剛好只包含這台節點的 initiator、而且協定與本儲存相同時，才會被拿來使用（拒絕的訊息見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)）。

### 外掛絕不碰的東西

閘門相同：`is_pve_managed_volume($name, $storeid)`，帶上 storage id，每一種形式都整個比對。

| 名稱 | 對儲存 `nimble1` 而言 |
|---|---|
| `pve-nimble1-100-disk0` | 自己的 |
| `pve-nimble1-100-disk0.pve-snap-before.up` | 自己的；要等儲存伺服器的 `vol_id` 一致之後才會刪除 |
| `pve-nimble1-100-disk0.pve-base` | 自己的（範本標記） |
| `pve-nimble1-100-disk0-tmpsnap-k3x9q2` | 自己的（暫時複製） |
| `pve-nimble1-100-state-x.pve-snap-y` | 自己的（RAM 狀態） |
| `pve-nimble2-100-disk0` | 別的儲存的 |
| `pve-nimble1-0100-disk0` | 不是本外掛會寫出的名稱 |
| `pve-nimble1-100-d0` | 不是本系列的形式 |
| `pve-nimble1-100-disk0.pve-snap-.` | 不是本外掛會寫出的名稱 |
| `production-lun-7` | 不是自己的 |

操作者建立的 pool、資料夾、效能原則、volume collection 與 initiator group，都維持原狀。
