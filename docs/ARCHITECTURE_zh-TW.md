# 架構說明

English：[ARCHITECTURE.md](ARCHITECTURE.md)

## 這是移植，不是新設計

HPE MSA 與 Dell PowerVault ME4／ME5 使用同一系的控制器韌體（Seagate，前身為 Dot Hill），以及同一套 CLI-over-HTTPS 管理 API。[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) 的 PowerVault 系列已經在一台真正的 ME4024 上跑過，它在那裡學到的東西（session、CLI 的文法、以樹狀結構回應的列表、每個對應列表裡的佔位列）在 MSA 上預期都成立。所以本專案就是把那個系列與它共用的主機端底層移植過來，再處理 HPE 自己的 CLI Reference Guide 上看得到的差異。

本專案另開一個 repository，而不是在 dellemc 裡多加第四個系列，原因是：放在 Dell 名下套件裡的 HPE 產品沒有人找得到；而且兩者有各自的發佈節奏與各自的實機回報。

代價是共用層有兩份。dellemc 對共用層的每一個修正，本專案在發版前都會評估是否移植；本專案的每一個修正也會回報給 dellemc。為了讓這件事的成本維持低廉，`HPE::Common` 盡可能貼近 dellemc 的 `DellEMC::Common`：只拿掉其他系列才用得到的程式碼，沒有做任何重構。兩者之間的 diff 應該只看得到改名的命名空間、拿掉的系列以及 MSA 特有的修正，其他幾乎沒有。

## 只有一個 storage type：`hpemsa`

一個 type 涵蓋 MSA 2070／2072，以及預期可運作但未驗證的 2060／2062／1060。type 字串會寫進每一份用到它的 `storage.cfg`，之後不能再改，所以產品線放在名稱裡（是 `hpemsa`，不是 `hpe`），日後加入其他 HPE 產品線時，既有的設定不會失效。

type 在 `pvesm add` 時決定，絕不向儲存伺服器探測。`storage.cfg` 會被 pvestatd、pvedaemon、pveproxy、`qm`、`pct` 反覆解析，其中也包含儲存伺服器連不上的時候；一旦解析取決於一次對儲存伺服器的呼叫，整台節點的儲存清單都會跟著失效。機型之間的差異在 `activate_storage` 之後才讀取，那裡的失敗可以降級處理。

## 分層

```
HPEMSAPlugin.pm                  type、選項，以及以 MSA CLI 指令
        |                        實作的 _array_* 方法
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
        +-- Common::ISCSI        initiator、portal 預檢、session rescan
        +-- Common::FC           HBA 探索、WWPN 正規化
        +-- Common::Multipath    SCSI 裝置生命週期、dm-multipath map、
        |                        廠商閘門
        +-- Common::Schema       共用的 hpe-* 選項
        +-- Common::WwidState    WWID 追蹤、orphan 寬限期
        +-- Common::Health       斷線與容量訊息
```

### BlockBase 要求實作的方法

BlockBase 負責主機端的工作，凡是碰到儲存伺服器的事，都交給系列類別處理。`HPEMSAPlugin` 實作了：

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

_array_get_portals      iSCSI portal，讀自 show ports
```

並覆寫 `naming`、`multipath_vendor`、`multipath_product`、`multipath_defaults`、`capacity_scope`（一律是 pool，因為 `create volume` 必須指定 pool）、`supports_config_backup`（回傳 0，見下方）以及 `_decode_snapshot_row`。最後這個掛鉤是因為 MSA 才存在的：這裡的快照名稱不含磁碟區的名稱，所以 BlockBase 請系列類別把一筆快照列表資料轉成「哪個磁碟區的快照」，而 MSA 依據儲存伺服器的 `volume-parent` 欄位回答。詳見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

### 沒有移植的部分

- **VM 設定備份磁碟區**：dellemc 的 PowerStore 系列會在每個快照旁另外寫一個。沒有 HPE Advanced Data Services 授權時，一台 MSA 總共只能有 64 個快照，每個快照多一個物件等於把這個額度花兩次。程式碼仍留在 BlockBase 裡，讓檔案能和 dellemc 的版本比對，但它不會被執行，選項也沒有宣告：一個什麼都不做的選項，比沒有選項更糟。
- **SAS**：需要從 sysfs 讀取節點的 SAS 位址當作 initiator，而這段程式碼並不存在。`hpe-protocol` 只有 `iscsi` 或 `fc`；SAS 是沒有實作，不只是未驗證。
- **以主機群組為單位的 host mode**：`hpe-host-mode` 是 `per-node`（每台節點一個主機物件）或 `shared`（一個主機物件放所有節點的 initiator）。操作者已經建立的主機群組，外掛會透過它對應，但絕不建立或重新安排主機群組。

## MSA 用戶端

每一個 MSA 指令，包括 `create`、`delete`、`expand` 與 `map`，都是 HTTPS 的 `GET`；而且不論指令成功與否，儲存伺服器都回應 HTTP 200，結果放在回應的 `status` 物件裡。這帶來三個影響，決定了 `HPE::MSA::API` 的寫法：

- **成功與否從 status 物件判斷**，絕不看 HTTP 狀態碼。HPE 的手冊在同一本書裡對回傳碼有三種說法，所以非零的回傳碼只有在 `response-type` 也同意時才算成功。
- **會改變任何東西的指令只送一次。** 傳輸層在逾時或 5xx 之後會重送 `GET`，這對 `show` 是對的，對 `expand volume size` 則是錯的：它的大小是**增加量**，重送一次就會擴充兩次。只有 `show` 指令會重試。
- **session 是稀少的名額。** 登出必須帶 `sessionKey` 標頭，沒帶的話什麼都不會結束，名額會被占用到閒置逾時為止。外掛會自己登出；在長時間執行的 daemon 中，同一個儲存與同一組帳密會重用同一個用戶端，而不是每次呼叫都重新登入；搭配逾時較短的專用帳號效果最好（見 [QUICKSTART_zh-TW.md](QUICKSTART_zh-TW.md)）。

`hpe-portal` 要列出兩個控制器，因為 MSA 沒有浮動的管理位址；某個 portal 沒有回應時，用戶端會改用下一個。資料路徑不需要這些，控制器的切換由 dm-multipath 自己處理。

列表以 JSON 回傳，依 basetype 組織，關聯則以巢狀表示：`show maps` 把對應放在磁碟區底下，`show host-groups` 把主機放在群組底下、initiator 放在主機底下。每一份這樣的列表都會被完整走訪，而且只保留自己標明是所要物件種類的資料列。欄位名稱取自手冊的 basetype 頁面，而不是欄位標題；在真正的 MSA 回應之前，每一個欄位都是 `NOT VERIFIED`，清單在 [TESTING_zh-TW.md](TESTING_zh-TW.md)。

## 與 jt-pve-storage-dellemc 共存

同一台節點很可能同時裝兩個套件，例如機房裡同時有 Dell ME 與 HPE MSA。這是本專案每一個名稱的第一個限制，因為出錯的影響不只限於本外掛：PVE 會把所有已安裝外掛的選項合併成同一份 schema，而 `PVE::SectionConfig::init` 遇到重複的 property 名稱就會**中止**，連帶讓節點上的每一個儲存都停止運作。

| | jt-pve-storage-dellemc | jt-pve-storage-hpe |
|---|---|---|
| Perl 命名空間 | `PVE::Storage::Custom::DellEMC::*` | `PVE::Storage::Custom::HPE::*` |
| Plugin class | `DellPowerVaultPlugin` | `HPEMSAPlugin` |
| 共用選項前置字串 | `dell-` | `hpe-` |
| 系列選項前置字串 | `pvault-` | `msa-` |
| 狀態目錄 | `/var/lib/pve-storage-dellemc`、`/var/run/pve-storage-dellemc` | `/var/lib/pve-storage-hpe`、`/var/run/pve-storage-hpe` |
| multipath drop-in | dellemc 自己的檔名 | `/etc/multipath/conf.d/hpemsa.conf` |
| 廠商閘門 | `DellEMC`、`DELL`、`EMC`、`DGC` | vendor 為 `HP` 或 `HPE`，**而且** product 為 `MSA <型號>` |

- **drop-in 的檔名**絕不使用 `pve-*.conf`，那是 PVE 9.3 自己在同一個目錄中使用的名稱。
- **廠商閘門除了 vendor 也檢查 product。** HP 與 HPE 賣的 SCSI 裝置很多都不是 MSA；只看 vendor 的閘門，會讓 orphan 回收把它們也納入考慮。外掛會去碰的每一個裝置（認領、flush、移除），都必須回報 `HP` 或 `HPE` 的 vendor，以及指名本外掛涵蓋的某個 MSA 型號的 product。真正的 2070 送出的字串是 `NOT VERIFIED`。
- **移除任一個套件都不會動到另一個。** `apt purge` 只刪除本套件的狀態目錄，`make uninstall` 也只移除本套件的模組。只要任一邊開始碰到 dellemc 的路徑，測試（`t/00-packaging.t`）就會讓建置失敗；`t/15-pve-contract.t` 則會把本外掛和本機上安裝的每一個第三方外掛一起註冊，再執行 PVE 自己的 schema 初始化。

## 操作順序

具破壞性的路徑中，步驟的順序本身就是設計；下面每一條規則，都是因為反過來的順序曾在某處造成資料遺失或讓節點卡死。

**刪除磁碟**（`free_image`）：

1. 取得 WWID，接著檢查裝置是否正在使用；**無法確定時就拒絕**：一個無法回答的檢查，不會被當成「沒有在使用」。
2. 趁 multipath map 的路徑還能列舉時先記下來。
3. 從每一個主機解除對應。查詢對應失敗時就中止刪除：還在對應中就被刪掉的磁碟區，會讓每一台曾對應到它的節點留下一個什麼都不回應的裝置，碰到它的任何東西都會卡住。
4. 移除本機裝置，再移除殘留的 SCSI 路徑。
5. 刪除該磁碟區自己的快照。PVE 不會先做這件事（`qm destroy` 直接釋放磁碟），而 MSA 會拒絕刪除還有子快照的磁碟區。
6. 刪除磁碟區。「儲存伺服器說它不在」算是刪除完成；「儲存伺服器沒有回應」則是失敗。PVE 在這一步回傳成功時就會把磁碟從 VM 設定中拿掉，把兩者混為一談，就會遺失唯一指向一個仍在儲存伺服器上之磁碟區的參照。
7. 範本標記最後處理，而且只在儲存伺服器允許時才刪除。
8. 只有在裝置確實消失之後，才停止追蹤該 WWID。

**建立或複製失敗後的清理**，同樣先解除對應、再刪除，理由和第 3 步相同。

**讓主機端快取與儲存伺服器保持一致：**

- **快照**：先把節點的緩衝區寫回。PVE 也會在呼叫前後凍結客體的檔案系統，所以這裡不能放任何慢的東西：在這裡多花的每一秒，都是客體完全無法做 I/O 的一秒。
- **倒回**：裝置正在使用、或無法確定是否在使用時一律拒絕。之前寫回，之後使快取失效。之前的寫回最容易被遺漏：儲存伺服器還原快照之後才寫回的髒頁，會把倒回前的內容蓋在快照上，看起來就像倒回只成功了一半。除非設定了 `hpe-rollback-any-snapshot`，否則只能倒回最近的一個快照，因為 HPE 沒有說明倒回會對之後建立的快照造成什麼影響。
- **擴充**：增加量只送一次，等儲存伺服器回報新的大小，再對該裝置的每一條路徑個別 rescan，然後對它執行 `multipathd resize map`。整台主機的 scan 只會發現新裝置，不會更新既有裝置的大小。

## 為什麼外掛在主機端如此謹慎

節點是共用的。PVE 在本外掛旁邊還跑著其他廠商的儲存，旁邊還有操作者自己建立的 multipath map。主機端的設計大多是由三種故障模式決定的，三者都是相關專案在正式環境中學到的教訓。

1. **不可中斷睡眠。** 讀取沒有回應之裝置的行程會進入 D state，任何訊號都無法清除，而且會一直持有它取得的核心鎖。因此每一次 sysfs 的讀寫都在有逾時限制的子行程中執行，每一個指令都有 alarm 保護，連對 `/dev` 路徑做檔案測試也有時間上限，因為對失效的 multipath 裝置做 `-b`，就是同樣的睡眠。逾時保護的是呼叫端，不是核心：可能在核心裡耗上好幾分鐘的操作，根本不會發出。iSCSI 主機從 `/sys/class/iscsi_host` 列舉，FC 主機從 `/sys/class/fc_host` 列舉，絕不從 `scsi_host` 列舉，因為對 RAID 控制器的主機寫入 scan，可能卡上十分鐘。
2. **影響範圍。** 每一個 multipath 操作都指名它要處理的那一個 map 或那一條路徑。絕不執行 `multipath -F`，它會清掉節點上所有未使用的 map，包括其他廠商的；也絕不執行 `multipathd remove maps`，只要任一個出現，建置就會失敗。清除某個 map 之前，一定先執行 `multipathd disablequeueing map` 與 `dmsetup message <map> 0 fail_if_no_path`，因為在佇列開啟且所有路徑都失效的情況下，清除動作會永遠等下去。`no_path_retry` 是數字，絕不是 `queue`。唯一會影響整台節點的指令 `multipathd reconfigure`，只在一個地方執行：外掛自己的 drop-in 變動之後。
3. **依序輪詢。** PVE 是一個接一個輪詢儲存的，而且在每一台節點上，大約每十秒就會對每一個儲存呼叫一次 `activate_storage`。因此一台慢的儲存伺服器會拖累它旁邊的儲存。健康路徑採用短逾時（`hpe-status-timeout`）且只嘗試一次，下一次輪詢就是重試。`activate_storage` 在沒有變化時什麼都不改；rescan 只在確實有變化、並且超過 `hpe-rescan-interval` 時才執行。狀態輪詢會走到的任何地方，都不會針對個別物件呼叫儲存伺服器：那等於每十秒發出「物件數 × 節點數」個請求，正是儲存伺服器的管理控制器被壓垮的方式。orphan 回收這類昂貴的週期性工作，則在獨立的背景流程中執行。

## 外掛擁有哪些東西

外掛只處理「自己為目前這個儲存產生名稱」的儲存伺服器物件。擁有權閘門是 `is_pve_managed_volume($name, $storeid)`，而且一律帶上 storage id；快照另外還要以儲存伺服器所說的來源磁碟區加以證明。操作者自己建立的主機、主機群組、pool 與磁碟區，絕不會被改名、移動或刪除。兩者的細節都在 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

## 沒有儲存伺服器時的測試方式

HPE 沒有公開的 MSA 模擬器。`t/fake/msa.py` 是一個跑在真正 HTTPS 上的假 MSA，驅動的是真正的用戶端、真正的傳輸層，以 `pvesm add` 加入後，連 `pvestatd` 也是真的。它的價值完全在於它會**拒絕**手冊說儲存伺服器會拒絕的東西：沒有帶 session key 的登出、沒有加上 `.*` 後綴的主機名稱、刪除還有快照或仍在對應中的磁碟區、超過長度上限的名稱、超過授權上限的快照、MSA-DP+ pool 上小於 8 GiB 的磁碟區。它會照手冊所說的儲存伺服器行為，把大小無條件捨去到 4 MiB，所以沒有先無條件進位的用戶端就會少掉空間。什麼都接受的假儲存伺服器，驗證的只是測試所依據的假設，而不是程式碼。它無法告訴我們的，是手冊本身對不對；那是 [TESTING_zh-TW.md](TESTING_zh-TW.md) 的清單。
