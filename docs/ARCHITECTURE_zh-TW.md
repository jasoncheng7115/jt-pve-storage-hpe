# 架構說明

English：[ARCHITECTURE.md](ARCHITECTURE.md)

## 這是移植，不是新設計

HPE MSA 與 Dell PowerVault ME4／ME5 使用同一系的控制器韌體（Seagate，前身為 Dot Hill），以及同一套 CLI-over-HTTPS 管理 API。[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) 的 PowerVault 系列已經在一台真正的 ME4024 上跑過，它在那裡學到的東西（session、CLI 的文法、以樹狀結構回應的列表、每個對應列表裡的佔位列）在 MSA 上預期都成立。所以本專案就是把那個系列與它共用的主機端底層移植過來，再處理 HPE 自己的 CLI Reference Guide 上看得到的差異。

本專案另開一個 repository，而不是在 dellemc 裡多加第四個系列，原因是：放在 Dell 名下套件裡的 HPE 產品沒有人找得到；而且兩者有各自的發佈節奏與各自的實機回報。

代價是共用層有兩份。dellemc 對共用層的每一個修正，本專案在發版前都會評估是否移植；本專案的每一個修正也會回報給 dellemc。為了讓這件事的成本維持低廉，`HPE::Common` 盡可能貼近 dellemc 的 `DellEMC::Common`：只拿掉其他系列才用得到的程式碼，沒有做任何重構。兩者之間的 diff 應該只看得到改名的命名空間、拿掉的系列以及 MSA 特有的修正，其他幾乎沒有。

第二個系列 HPE Nimble Storage 與 HPE Alletra 5000/6000 不是從任何東西移植來的：NimbleOS 有自己的 JSON REST API。它沿用同一套主機端底層，結構則取自 dellemc 的 PowerStore 系列，那也是 JSON REST、以 ID 操作物件、有非同步 job。詳見下方〈第二個系列〉一節。

## 兩個 storage type：`hpemsa` 與 `hpenimble`

`hpemsa` 涵蓋 MSA 2070／2072，以及預期可運作但未驗證的 2060／2062／1060。`hpenimble`（0.8.0 起）涵蓋執行 NimbleOS 的 HPE Nimble Storage 與 HPE Alletra 5000／6000。type 字串會寫進每一份用到它的 `storage.cfg`，之後不能再改，所以產品線放在名稱裡（是 `hpemsa`，不是 `hpe`）。正因如此，第二條產品線加入時，沒有動到任何一份既有的設定，也還留有加入第三條的空間。`hpenimble` 不叫 `hpealletra`：Alletra 9000 與 Alletra MP 跑的是另一套作業系統（3PAR／Primera 系），涵蓋它們的名稱會誤導。

兩個 type 都沒有在自己的儲存伺服器上跑過。所有面向儲存伺服器的部分都依 HPE 的文件撰寫，一律是 `NOT VERIFIED`（見 [TESTING_zh-TW.md](TESTING_zh-TW.md)）。

type 在 `pvesm add` 時決定，絕不向儲存伺服器探測。`storage.cfg` 會被 pvestatd、pvedaemon、pveproxy、`qm`、`pct` 反覆解析，其中也包含儲存伺服器連不上的時候；一旦解析取決於一次對儲存伺服器的呼叫，整台節點的儲存清單都會跟著失效。機型之間的差異在 `activate_storage` 之後才讀取，那裡的失敗可以降級處理。

## 分層

```
HPEMSAPlugin.pm                  type、選項，以及以 MSA CLI 指令
        |                        實作的 _array_* 方法
HPENimblePlugin.pm               同上，以 NimbleOS REST 請求實作
        |
        v
HPE::Common::BlockBase           所有與儲存伺服器無關的邏輯：啟用、配置、
        |                        裝置探索與拆除、快照、範本、複製、
        |                        multipath drop-in、orphan 回收
        |
        +-- HPE::MSA::API        MSA 用戶端：登入、登出、指令、
        |       |                回傳碼、JSON 列表
        |       v
        |   HPE::Common::REST    HTTP 傳輸層：portal、逾時、重試
        |
        +-- HPE::MSA::Naming     MSA 的名稱（24 bytes），建立在 Common::Naming 之上
        +-- HPE::Nimble::API     NimbleOS 用戶端：token、JSON 本體、
        |                        訊息碼、job、分頁清單（建立在 Common::REST 之上）
        +-- HPE::Nimble::Naming  NimbleOS 的名稱（215 個字元，沒有 '_'）
        +-- Common::ISCSI        initiator、portal 預檢、session rescan
        +-- Common::FC           HBA 探索、WWPN 正規化
        +-- Common::Multipath    SCSI 裝置生命週期、dm-multipath map、
        |                        裝置閘門，每個系列一組
        +-- Common::Schema       共用的 hpe-* 選項
        +-- Common::WwidState    WWID 追蹤、orphan 寬限期
        +-- Common::Health       斷線與容量訊息

bin/pve-hpe-api-probe            給第一位測試者的唯讀擷取工具
        |
        v
HPE::Probe                       擷取、外掛的檢視、節點的檢視、移除機密
        |
        +-- HPE::Probe::MSA      改寫過的 MSA 與 Nimble 用戶端：讀取、登入
        +-- HPE::Probe::Nimble   與登出自己的工作階段以外，一律不送出就拒絕
```

### BlockBase 要求實作的方法

BlockBase 負責主機端的工作，凡是碰到儲存伺服器的事，都交給系列類別處理。兩個外掛都實作了：

```
_array_ping             健康路徑用的輕量連通性檢查
_array_get_capacity     pool 的 ($total, $used, $avail)，單位為位元組

_array_get_volume       _array_list_volumes    _array_create_volume
_array_delete_volume    _array_resize_volume   _array_rename_volume
_array_get_wwid

_array_snapshot_create  _array_snapshot_get    _array_snapshot_delete
_array_snapshot_list    _array_snapshot_rollback
_array_clone

_array_ensure_host      _array_list_hosts
_array_map_to_host      _array_unmap_from_host
_array_is_mapped        _array_mapped_hosts

_array_get_portals      iSCSI portal
```

`HPEMSAPlugin` 以 MSA CLI 指令實作它們（portal 讀自 `show ports`），並覆寫 `naming`、`multipath_vendor`、`multipath_product`、`multipath_defaults`、`capacity_scope`（一律是 pool，因為 `create volume` 必須指定 pool）、`supports_config_backup`（回傳 0，見下方）以及 `_decode_snapshot_row`。最後這個掛鉤是因為 MSA 才存在的：這裡的快照名稱不含磁碟區的名稱，所以 BlockBase 請系列類別把一筆快照列表資料轉成「哪個磁碟區的快照」，而 MSA 依據儲存伺服器的 `volume-parent` 欄位回答。詳見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。`HPENimblePlugin` 如何實作同一份介面，見〈第二個系列〉一節。

### 沒有移植的部分

- **VM 設定備份磁碟區**：dellemc 的 PowerStore 系列會在每個快照旁另外寫一個。沒有 HPE Advanced Data Services 授權時，一台 MSA 總共只能有 64 個快照，每個快照多一個物件等於把這個額度花兩次。程式碼仍留在 BlockBase 裡，讓檔案能和 dellemc 的版本比對，但它不會被執行，選項也沒有宣告：一個什麼都不做的選項，比沒有選項更糟。Nimble 外掛也不提供；那裡 MSA 的理由不適用，只是這個功能沒有移植。
- **SAS**：需要從 sysfs 讀取節點的 SAS 位址當作 initiator，而這段程式碼並不存在。`hpe-protocol` 只有 `iscsi` 或 `fc`；SAS 是沒有實作，不只是未驗證。
- **以主機群組為單位的 host mode**：`hpe-host-mode` 是 `per-node`（每台節點一個主機物件）或 `shared`（一個主機物件放所有節點的 initiator）。在 MSA 上，操作者已經建立的主機群組，外掛會透過它對應，但絕不建立或重新安排主機群組。在 Nimble 上，主機物件是 initiator group，不是本外掛建立的 initiator group 絕不修改。

## MSA 用戶端

每一個 MSA 指令，包括 `create`、`delete`、`expand` 與 `map`，都是 HTTPS 的 `GET`；而且不論指令成功與否，儲存伺服器都回應 HTTP 200，結果放在回應的 `status` 物件裡。這帶來三個影響，決定了 `HPE::MSA::API` 的寫法：

- **成功與否從 status 物件判斷**，絕不看 HTTP 狀態碼。HPE 的手冊在同一本書裡對回傳碼有三種說法，所以非零的回傳碼只有在 `response-type` 也同意時才算成功。
- **會改變任何東西的指令只送一次。** 傳輸層在逾時或 5xx 之後會重送 `GET`，這對 `show` 是對的，對 `expand volume size` 則是錯的：它的大小是**增加量**，重送一次就會擴充兩次。只有 `show` 指令會重試。
- **session 是稀少的名額。** 登出必須帶 `sessionKey` 標頭，沒帶的話什麼都不會結束，名額會被占用到閒置逾時為止。外掛會自己登出；在長時間執行的 daemon 中，同一個儲存與同一組帳密會重用同一個用戶端，而不是每次呼叫都重新登入；搭配逾時較短的專用帳號效果最好（見 [QUICKSTART_zh-TW.md](QUICKSTART_zh-TW.md)）。

`hpe-portal` 要列出兩個控制器，因為 MSA 沒有浮動的管理位址；某個 portal 沒有回應時，用戶端會改用下一個。資料路徑不需要這些，控制器的切換由 dm-multipath 自己處理。

列表以 JSON 回傳，依 basetype 組織，關聯則以巢狀表示：`show maps` 把對應放在磁碟區底下，`show host-groups` 把主機放在群組底下、initiator 放在主機底下。每一份這樣的列表都會被完整走訪，而且只保留自己標明是所要物件種類的資料列。欄位名稱取自手冊的 basetype 頁面，而不是欄位標題；在真正的 MSA 回應之前，每一個欄位都是 `NOT VERIFIED`，清單在 [TESTING_zh-TW.md](TESTING_zh-TW.md)。

## 第二個系列：HPE Nimble／Alletra 5000/6000

> 依據 HPE 的 NimbleOS REST API Reference、HPE 的 SDK 與 OpenStack Cinder 驅動程式撰寫。沒有任何一台 Nimble 或 Alletra 5000／6000 跑過其中任何東西。只有實機才能回答的問題列在 [TESTING_zh-TW.md](TESTING_zh-TW.md)。

### 為什麼建立在同一個 BlockBase 上

換了儲存伺服器，主機端並沒有變：節點一樣要登入 iSCSI target 或看到 FC LUN，一樣要為每個磁碟區建立一個 dm-multipath map，一樣要在不卡死的前提下拆除裝置。這些全都是 BlockBase 的工作，也是相關專案在正式環境中付過代價的部分。所以 Nimble 外掛是同一份 `_array_*` 介面的第二個實作，而不是第二套主機端底層。

儲存伺服器這一端則和 MSA 完全不同。NimbleOS 在連接埠 5392 上提供 JSON REST，以 ID 操作物件，有些請求會以非同步 job 執行。這是 dellemc 的 PowerStore 系列的結構，本用戶端以它為參考，而不是以 MSA 的用戶端為參考。

### 介面如何對應到 NimbleOS

| BlockBase 掛鉤 | `HPENimblePlugin`／`HPE::Nimble::API` |
|---|---|
| `_array_ping` | 用短逾時的用戶端送一次 `GET /v1/groups/detail`。它回傳的群組設定會留給同一次輪詢中接下來的檢查使用，所以每次啟用只讀一次群組 |
| `_array_get_capacity` | 用健康路徑的用戶端讀設定之 pool 的那一筆資料（`capacity`、`usage`、`free_space`）。絕不逐一查詢磁碟區，也不用可能退回讀取全部磁碟區的名稱查詢（rule 18） |
| `_array_create_volume` | `POST /v1/volumes`，帶 pool ID、說明文字、iSCSI 時帶 `iscsi_target_scope: "group"`，設定了 `nimble-folder`／`nimble-perfpolicy` 時再帶資料夾與效能原則的 ID；之後等到磁碟區出現在清單上。名稱被群組改寫的磁碟區會被刪掉，建立失敗 |
| `_array_get_volume`、`_array_list_volumes` | 以名稱查詢；清單是整個群組、再依本儲存區的前置字串篩選，因為磁碟區名稱在群組內唯一，被操作者移到另一個 pool 的磁碟區仍然屬於本儲存區 |
| `_array_delete_volume` | 見下方的流程 |
| `_array_resize_volume` | 以 MiB 為單位，`PUT` 新的**總**大小。NimbleOS 收的是絕對值，不是增加量；絕不縮小，絕不送 `force` |
| `_array_rename_volume` | 磁碟區有快照時拒絕：快照名稱由磁碟區名稱組成，磁碟區改名後，那些快照會被解讀成一個已經不存在之磁碟區的快照 |
| `_array_get_wwid` | `'2' . lc(serial_number)`，只接受剛好 32 位十六進位的序號。`NOT VERIFIED` |
| `_array_snapshot_create` | `POST /v1/snapshots`，離線，`expiry_after: 0`（見下方） |
| `_array_snapshot_get`、`_array_snapshot_list`、`_array_snapshot_delete` | 一律透過磁碟區自己的快照清單，以它的 ID 篩選，並逐列核對，所以快照屬於哪個磁碟區由儲存伺服器的 `vol_id` 證明 |
| `_array_snapshot_rollback` | 見下方的流程 |
| `_array_rollback_precheck` | 在 PVE 還能輕鬆拒絕的時候，拒絕屬於 volume collection 的磁碟區（它的排程與複寫是操作者的），以及有上線快照的磁碟區 |
| `_array_clone` | 從本外掛的某個快照（連結複製用的是範本標記）建立 NimbleOS 複製，並拿掉繼承來的對應（見下方） |
| `_array_ensure_host`、`_array_list_hosts` | 與本儲存區通訊協定相同的 initiator group（igroup） |
| `_array_map_to_host`、`_array_unmap_from_host`、`_array_is_mapped`、`_array_mapped_hosts` | 存取控制紀錄（ACR）。沒有 initiator group 的紀錄會把磁碟區開放給所有 initiator；外掛從不建立這種紀錄，但手動建立的仍會以 `acr:<紀錄 ID>` 列出，讓刪除時能把它移除 |
| `_array_get_portals` | 使用中之網路設定的資料位址，只取承載 iSCSI 的子網路（或只取 `nimble-subnet` 指定的標籤），每個都是 `<ip>:3260` 搭配群組的 `group_target_name` |
| `_decode_snapshot_row` | 名稱能解讀成某個磁碟區，**而且**正是列出它的那個磁碟區，才算本外掛的快照 |
| `_name_taken_after_refusal` | 本外掛自己建立、沒能完成、也沒能刪掉的磁碟區，不算「被另一個 worker 拿走」；換下一個磁碟編號只會再建一個，關於第一個的訊息也會消失 |
| `multipath_family` | `nimble`：下方裝置閘門的那一組 |

### 裝置閘門依系列區分

外掛要認領、flush 或移除的每一個裝置，都必須回報 SCSI vendor **與** product，而且兩者必須來自**同一個**系列（`Common::Multipath` 的 `%FAMILY`）：MSA 是 `HP`／`HPE` 搭配 `MSA <型號>`，NimbleOS 是 `Nimble` 搭配 `Server`。每個儲存區使用自己類別的那一組。沒有指定系列的呼叫，接受任一系列的完整一組，絕不接受一個系列的 vendor 搭配另一個系列的 product。Nimble 的字串取自 multipath-tools 的硬體表與 HPE 的主機端函式庫，是 `NOT VERIFIED`。

drop-in 是 `/etc/multipath/conf.d/hpenimble.conf`。它寫的是 `no_path_retry 30` 與 `dev_loss_tmo 180`，而不是 multipath-tools 對這些儲存伺服器內建的 `no_path_retry queue`，也不是 HPE 建議的 `dev_loss_tmo infinity`：這兩個值本專案都不寫，因為所有路徑都斷掉時，它們會讓 I/O 永遠留在佇列裡。

### 傳輸層

- **每個 POST、PUT、DELETE 都只送一次**（本專案的 lesson 1）。逾時或 5xx 不能證明請求沒有執行，建立送兩次就是兩個磁碟區。`GET` 保留傳輸層一般的重試。
- **401 以一次重新登入、一次重送回應**（`reauth_401`）。NimbleOS 的文件說 401 是在任何動作執行之前就被拒絕，所以連建立都可以重送一次。第二次 401 就是最終結果，訊息說的是帳號角色不允許這個操作，而不是 session 過期：在 NimbleOS 上，401 也代表 token 仍然有效、但角色權限不足。
- **拒絕以錯誤碼辨識。** 錯誤本體中每一個 `messages[].code` 都收集成一個集合再比對；做判斷時絕不讀文字。
- **202 會追到它的 job。** 反覆 `GET /v1/jobs/<id>`，直到 job 為 `done`，而且只有 `result` 是 `succeeded` 才算成功；其他任何情況，包括 300 秒內沒有結果，都回報為「不知道是否生效」。HPE 自己的 SDK 會把失敗的 job 當成完成，這一點沒有照抄。
- **「不存在」要由儲存伺服器自己說。** 404 只有帶著儲存伺服器的 JSON 錯誤本體時才代表不存在；其他來源的 404 什麼都不代表。`?name=` 篩選回傳空結果時，會再拿未篩選的清單確認，因為篩選如何比對沒有文件。成功的 `GET` 若同時帶有 messages，就是不完整的回應，不會使用。
- **session 會歸還。** 登入是 `POST /v1/tokens`；登出是 `DELETE /v1/tokens/<id>`，並帶著那個 session 的 `X-Auth-Token`。儲存伺服器的 session 上限是真的，而 HPE 的 Cinder 驅動程式從不登出。

### 刪除與倒回：離線，以及連線數

NimbleOS 只有在磁碟區離線時才能刪除或還原它，而有 initiator 連著時，除非要求 `force`，否則拒絕讓它離線。外掛絕不送 `force`：那會在主機使用中的情況下讓磁碟區離線。所以這兩個操作都變成一連串步驟，而儲存伺服器自己的連線數 `num_connections`，是節點 in-use 檢查之外的另一個安全訊號。它計算每一台主機，不論是不是 PVE。

**刪除**，在 BlockBase 的 `free_image` 步驟（in-use 檢查、從每一個主機解除對應、本地裝置清理、清除本外掛自己的快照）之後：

1. 不能還有任何存取控制紀錄。仍在對應中就被刪掉的磁碟區，會在每一台曾對應到它的主機上留下一個失效的裝置。
2. 不能還有任何不是本外掛建立的快照。NimbleOS 的文件只說刪除時快照必須離線，讀起來就是「會一起刪掉」；操作者的快照不是本外掛可以刪的。
3. `num_connections` 必須在 30 秒內變成 0。儲存伺服器沒有回報連線數時就拒絕：「無法判斷」不等於「沒有」。
4. 離線，不帶 `force`。
5. 刪除。儲存伺服器拒絕時，把磁碟區設回上線，訊息說明這一點；或說明沒能設回上線、它目前是離線的。

**倒回：**

1. 磁碟區與快照都存在；預先檢查通過。
2. 本節點上沒有任何東西在使用該裝置，無法判斷時也拒絕。在儲存伺服器還原之前，先把主機快取寫回。
3. 移除本節點的裝置；移除不了的話，儲存伺服器上什麼都不改。
4. 從每一個主機解除對應，讓連線數能降到 0。
5. `num_connections` 在 30 秒內變成 0，不帶 `force` 離線，還原，上線。不論還原是否成功都會把磁碟區設回上線，訊息會寫出它目前的狀態。
6. 不重新對應。下一次 `activate_volume` 會把它對應給啟動客體的節點，並找到一個在還原之後才建立的裝置。

在 Group Scoped Target 下，磁碟區最後一筆 ACR 刪掉之後，一條還在的 iSCSI session 是否仍算一條連線、連線數要多久才會降到 0，是只有實機才能回答的問題之一。30 秒是背後有拒絕機制的推測，不是量測結果。

### 不帶來源對應的複製

NimbleOS 的複製是從快照建立的新磁碟區，而且會**繼承來源的存取控制紀錄**。連結複製一建立，就會對應給範本所對應的每一台主機。外掛會送 `inherit_acl: false`，接著不論如何都移除複製身上的紀錄，再讀回確認。還有剩下的、或移除失敗時，就把複製刪掉，操作失敗。不認得 `inherit_acl` 的儲存伺服器（以 `SM_unexpected_arg` 拒絕）會在不帶這個欄位的情況下建立複製，日誌中會出現一次說明：複製會短暫帶著來源的對應。

複製只從快照建立。對執行中的磁碟區做完整複製，需要為它建立一個快照，複製終其一生都依賴那個快照，而且沒有任何東西會去刪它；所以不提供。

### 儲存伺服器會自己刪掉的快照

群組可以在 TTL 到期後刪除未受管的快照（`autoclean_unmanaged_snapshots_enabled`），而 PVE 的快照全部是未受管的。所以每個快照建立時都帶 `expiry_after: 0`，永不過期。拒絕這個欄位的儲存伺服器會在不帶它的情況下建立快照，日誌中會出現一次說明：這個群組可能會刪掉 PVE 的快照。快照路徑上不讀取群組：它在 PVE 凍結客體檔案系統的期間執行，所以警告使用的是上一次輪詢讀到的設定。

### iSCSI 只透過 Group Scoped Target

NimbleOS 匯出磁碟區有兩種方式：每個磁碟區有自己的 target（Volume Scoped Target，LUN 0，每個磁碟區登入一次），或整個群組共用一個 target（Group Scoped Target，GST）。BlockBase 的模型是「在 `activate_storage` 中對每個（portal, target）登入一次，之後 rescan」，這正是 GST。Volume Scoped Target 需要每個磁碟區各自登入與登出，等於另一套資料路徑。所以：

- 群組沒有 `group_target_enabled`、或沒有 `group_target_name` 時，`activate_storage` 拒絕；
- 每個磁碟區建立時都帶 `iscsi_target_scope: "group"`，只影響那個磁碟區；
- 範圍不是 `group` 的磁碟區絕不對應。

### 外掛絕不修改群組的設定

在啟用流程改動節點上的任何東西（iSCSI 登入、drop-in、initiator group）之前，先讀取群組，遇到下列情況就拒絕這個儲存區：`unique_name_enabled` 開著（它會把新磁碟區的名稱改寫成文件沒有說明的樣子，而本外掛是以自己選的名稱找每一個磁碟區）；`hpe-protocol` 指定的通訊協定在群組上是停用的；iSCSI 時，Group Scoped Target 沒有啟用。這些都是群組層級的設定，也會影響群組的其他每一台主機。拒絕訊息會指出是哪個設定，交給儲存伺服器的操作者決定；外掛絕不自己打開。HPE 的 Cinder 驅動程式會自己啟用 GST，這正是本外掛不跟從的例子。

initiator group 也是同樣的規則。外掛建立自己的群組（`pve-<cluster>-<node>` 或 `pve-<cluster>-shared`），而且只會往裡面加 initiator。操作者的群組只有在 `per-node` 模式下、它是唯一含有本節點 initiator 的群組、剛好只含本節點的 initiator、而且通訊協定與本儲存區相同時才會使用；這時對應到它，只會到達本節點，不會到達其他主機。其他情況一律拒絕，並指出是哪個群組，因為對應到一個群組，就是對應給裡面的每一個 initiator。

### 一份 schema，兩個系列

PVE 會把每個外掛的選項合併成同一份 schema，一個 property 只能宣告一次。共用的 `hpe-*` 選項由 PVE 先問到的那一個外掛宣告，所以不論由誰宣告，兩種 type 看到的都是同一份說明文字，每一條都必須對兩個系列都成立：MSA 要在 `hpe-portal` 列出兩個控制器，Nimble 群組則填它唯一的浮動管理位址。各系列自己的選項帶著自己的前置字串：`msa-` 或 `nimble-`。

## 與 jt-pve-storage-dellemc 共存

同一台節點很可能同時裝兩個套件，例如機房裡同時有 Dell ME 與 HPE MSA 或 Nimble。這是本專案每一個名稱的第一個限制，因為出錯的影響不只限於本外掛：PVE 會把所有已安裝外掛的選項合併成同一份 schema，而 `PVE::SectionConfig::init` 遇到重複的 property 名稱就會**中止**，連帶讓節點上的每一個儲存都停止運作。

| | jt-pve-storage-dellemc | jt-pve-storage-hpe |
|---|---|---|
| Perl 命名空間 | `PVE::Storage::Custom::DellEMC::*` | `PVE::Storage::Custom::HPE::*` |
| Plugin class | `DellPowerVaultPlugin` | `HPEMSAPlugin`、`HPENimblePlugin` |
| 共用選項前置字串 | `dell-` | `hpe-` |
| 系列選項前置字串 | `pvault-` | `msa-`、`nimble-` |
| 狀態目錄 | `/var/lib/pve-storage-dellemc`、`/var/run/pve-storage-dellemc` | `/var/lib/pve-storage-hpe`、`/var/run/pve-storage-hpe` |
| multipath drop-in | dellemc 自己的檔名 | `/etc/multipath/conf.d/hpemsa.conf`、`/etc/multipath/conf.d/hpenimble.conf` |
| 廠商閘門 | `DellEMC`、`DELL`、`EMC`、`DGC` | vendor 為 `HP` 或 `HPE`，**而且** product 為 `MSA <型號>`；vendor 為 `Nimble`，**而且** product 為 `Server` |

- **drop-in 的檔名**絕不使用 `pve-*.conf`，那是 PVE 9.3 自己在同一個目錄中使用的名稱。
- **廠商閘門除了 vendor 也檢查 product。** HP 與 HPE 賣的 SCSI 裝置很多都不是 MSA；只看 vendor 的閘門，會讓 orphan 回收把它們也納入考慮。外掛會去碰的每一個裝置（認領、flush、移除），都必須回報 `HP` 或 `HPE` 的 vendor，以及指名本外掛涵蓋的某個 MSA 型號的 product；`hpenimble` 儲存區則是 vendor `Nimble` 與 product `Server`。Nimble 的產品沒有一個是 Dell 的，但那裡同樣兩者都檢查。真正的 2070 或 Nimble 送出的字串是 `NOT VERIFIED`。
- **移除任一個套件都不會動到另一個。** `apt purge` 只刪除本套件的狀態目錄，`make uninstall` 也只移除本套件的模組。只要任一邊開始碰到 dellemc 的路徑，測試（`t/00-packaging.t`）就會讓建置失敗；`t/15-pve-contract.t` 則會把本套件的兩個外掛和本機上安裝的每一個第三方外掛一起註冊，再執行 PVE 自己的 schema 初始化。`t/17-coexistence.t` 檢查兩個外掛宣告的每一個選項都是 `hpe-*`、`msa-*` 或 `nimble-*`。

## 操作順序

具破壞性的路徑中，步驟的順序本身就是設計；下面每一條規則，都是因為反過來的順序曾在某處造成資料遺失或讓節點卡死。

**刪除磁碟**（`free_image`）：

1. 取得 WWID，接著檢查裝置是否正在使用；**無法確定時就拒絕**：一個無法回答的檢查，不會被當成「沒有在使用」。
2. 趁 multipath map 的路徑還能列舉時先記下來。
3. 從每一個主機解除對應。查詢對應失敗時就中止刪除：還在對應中就被刪掉的磁碟區，會讓每一台曾對應到它的節點留下一個什麼都不回應的裝置，碰到它的任何東西都會卡住。
4. 移除本機裝置，再移除殘留的 SCSI 路徑。
5. 刪除該磁碟區自己的快照。PVE 不會先做這件事（`qm destroy` 直接釋放磁碟），而 MSA 會拒絕刪除還有子快照的磁碟區。在 Nimble 上，刪除接著走〈刪除與倒回：離線，以及連線數〉一節所述的離線流程。
6. 刪除磁碟區。「儲存伺服器說它不在」算是刪除完成；「儲存伺服器沒有回應」則是失敗。PVE 在這一步回傳成功時就會把磁碟從 VM 設定中拿掉，把兩者混為一談，就會遺失唯一指向一個仍在儲存伺服器上之磁碟區的參照。
7. 範本標記最後處理，而且只在儲存伺服器允許時才刪除。
8. 只有在裝置確實消失之後，才停止追蹤該 WWID。

**建立或複製失敗後的清理**，同樣先解除對應、再刪除，理由和第 3 步相同。

**讓主機端快取與儲存伺服器保持一致：**

- **快照**：先把節點的緩衝區寫回。PVE 也會在呼叫前後凍結客體的檔案系統，所以這裡不能放任何慢的東西：在這裡多花的每一秒，都是客體完全無法做 I/O 的一秒。
- **倒回**：裝置正在使用、或無法確定是否在使用時一律拒絕。之前寫回，之後使快取失效。之前的寫回最容易被遺漏：儲存伺服器還原快照之後才寫回的髒頁，會把倒回前的內容蓋在快照上，看起來就像倒回只成功了一半。除非設定了 `hpe-rollback-any-snapshot`，否則只能倒回最近的一個快照，因為 HPE 沒有說明倒回會對之後建立的快照造成什麼影響。
- **擴充**：大小只送一次（MSA 是增加量，Nimble 是新的總大小），等儲存伺服器回報新的大小，再對該裝置的每一條路徑個別 rescan，然後對它執行 `multipathd resize map`。整台主機的 scan 只會發現新裝置，不會更新既有裝置的大小。

## 為什麼外掛在主機端如此謹慎

節點是共用的。PVE 在本外掛旁邊還跑著其他廠商的儲存，旁邊還有操作者自己建立的 multipath map。主機端的設計大多是由三種故障模式決定的，三者都是相關專案在正式環境中學到的教訓。

1. **不可中斷睡眠。** 讀取沒有回應之裝置的行程會進入 D state，任何訊號都無法清除，而且會一直持有它取得的核心鎖。因此每一次 sysfs 的讀寫都在有逾時限制的子行程中執行，每一個指令都有 alarm 保護，連對 `/dev` 路徑做檔案測試也有時間上限，因為對失效的 multipath 裝置做 `-b`，就是同樣的睡眠。逾時保護的是呼叫端，不是核心：可能在核心裡耗上好幾分鐘的操作，根本不會發出。iSCSI 主機從 `/sys/class/iscsi_host` 列舉，FC 主機從 `/sys/class/fc_host` 列舉，絕不從 `scsi_host` 列舉，因為對 RAID 控制器的主機寫入 scan，可能卡上十分鐘。
2. **影響範圍。** 每一個 multipath 操作都指名它要處理的那一個 map 或那一條路徑。絕不執行 `multipath -F`，它會清掉節點上所有未使用的 map，包括其他廠商的；也絕不執行 `multipathd remove maps`，只要任一個出現，建置就會失敗。清除某個 map 之前，一定先執行 `multipathd disablequeueing map` 與 `dmsetup message <map> 0 fail_if_no_path`，因為在佇列開啟且所有路徑都失效的情況下，清除動作會永遠等下去。`no_path_retry` 是數字，絕不是 `queue`。唯一會影響整台節點的指令 `multipathd reconfigure`，只在一個地方執行：外掛自己的 drop-in 變動之後。
3. **依序輪詢。** PVE 是一個接一個輪詢儲存的，而且在每一台節點上，大約每十秒就會對每一個儲存呼叫一次 `activate_storage`。因此一台慢的儲存伺服器會拖累它旁邊的儲存。健康路徑採用短逾時（`hpe-status-timeout`）且只嘗試一次，下一次輪詢就是重試。`activate_storage` 在沒有變化時什麼都不改；rescan 只在確實有變化、並且超過 `hpe-rescan-interval` 時才執行。狀態輪詢會走到的任何地方，都不會針對個別物件呼叫儲存伺服器：那等於每十秒發出「物件數 × 節點數」個請求，正是儲存伺服器的管理控制器被壓垮的方式。orphan 回收這類昂貴的週期性工作，則在獨立的背景流程中執行。

## 外掛擁有哪些東西

外掛只處理「自己為目前這個儲存產生名稱」的儲存伺服器物件。擁有權閘門是 `is_pve_managed_volume($name, $storeid)`，而且一律帶上 storage id；快照另外還要以儲存伺服器所說的來源磁碟區加以證明（MSA 是 `volume-parent`，Nimble 是磁碟區自己的篩選清單與 `vol_id`）。操作者自己建立的主機、主機群組、initiator group、pool、資料夾與磁碟區，絕不會被改名、移動或刪除，Nimble 群組的設定也絕不修改。有一個例外是刻意的，而且兩個系列相同：刪除之前，本外掛自己之磁碟區上的每一筆對應都會被移除，包括操作者手動加上的。兩者的細節都在 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

## 沒有儲存伺服器時的測試方式

HPE 沒有公開的 MSA 模擬器。`t/fake/msa.py` 是一個跑在真正 HTTPS 上的假 MSA，驅動的是真正的用戶端、真正的傳輸層，以 `pvesm add` 加入後，連 `pvestatd` 也是真的。它的價值完全在於它會**拒絕**手冊說儲存伺服器會拒絕的東西：沒有帶 session key 的登出、沒有加上 `.*` 後綴的主機名稱、刪除還有快照或仍在對應中的磁碟區、超過長度上限的名稱、超過授權上限的快照、MSA-DP+ pool 上小於 8 GiB 的磁碟區。它會照手冊所說的儲存伺服器行為，把大小無條件捨去到 4 MiB，所以沒有先無條件進位的用戶端就會少掉空間。什麼都接受的假儲存伺服器，驗證的只是測試所依據的假設，而不是程式碼。它無法告訴我們的，是手冊本身對不對；那是 [TESTING_zh-TW.md](TESTING_zh-TW.md) 的清單。

NimbleOS 也沒有模擬器。`t/fake/nimble.py` 是用同樣方式做的假群組，依據的是規格第 13 章對 HPE 的 REST 參考文件、SDK 與 Cinder 驅動程式的解讀。它追蹤活著的 token，沒有帶 token 的登出一律拒絕；有 initiator 連著時，除非帶 `force`，否則拒絕離線（並把 `force` 記為違規）；拒絕刪除或還原上線的磁碟區、刪除快照被複製過的磁碟區或被拿來複製的快照，也拒絕不指定磁碟區的快照清單；除非明確要求，否則複製會繼承來源的對應；和儲存伺服器一樣接受沒有 initiator group 的 ACR，並記錄下來；清單的每頁很小，只讀一頁的用戶端會看到不完整的清單；而且可以把任何請求回成 202 job，讓它成功、失敗且沒有生效，或永遠不結束。另有開關讓它表現得像拒絕 `inherit_acl` 或 `expiry_after` 的舊版 NimbleOS。

| 測試 | 證明什麼 |
|---|---|
| `t/21-nimble-naming.t` | 每一個產生的名稱都能解讀回產生它的那個輸入，以刻意構造與隨機的名稱驗證 |
| `t/22-nimble-api.t` | 用戶端對 stub 送出的請求結構：寫入只送一次、401、錯誤碼而非文字、job、分頁、名稱篩選、ACR 本體、複製本體 |
| `t/23-fake-nimble.t` | 用戶端透過 HTTPS 對假群組運作，並刻意送出錯誤的請求，逐一證明假群組的每一種拒絕 |
| `t/24-nimble-parsing.t` | 缺少、改名或型別錯誤的欄位都以安全的方式失敗 |
| `t/25-nimble-plugin.t` | 外掛在刪除、倒回、複製與主機處理時的呼叫**順序**，對象是 stub 的用戶端 |
| `t/26-nimble-lifecycle.t` | 以真正的外掛、用戶端與傳輸層，對假群組走完一台 VM 的完整生命週期 |
| `t/27-probe.t` | `pve-hpe-api-probe`：兩個系列的每一個寫入方法都在送出前被拒絕、移除機密、以假的 `/sys` 測試節點檢視 |
