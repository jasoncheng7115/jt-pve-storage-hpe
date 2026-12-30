# 測試與實機驗證狀態

English：[TESTING.md](TESTING.md)

**這個外掛還沒有在任何 HPE MSA、HPE Nimble 或 Alletra 5000/6000 上建立過磁碟。**有一台 MSA 2070 FC 回答過它的登入，並拒絕了它的 `create host`（2026-12-30），下表寫明那次看到了什麼；Nimble 則還沒有任何一台回答過。MSA 沒有模擬器（HPE 社群的官方答覆，2021 年），也沒有本專案能用的 NimbleOS 模擬器，本專案也還沒有可用的這兩種儲存伺服器。外掛送給儲存伺服器的每個指令、從回應中讀取的每個欄位，都是依照 HPE 的文件寫的。MSA（`hpemsa`）：

- *HPE MSA 2070/2072 CLI Reference Guide*，ED4，2026 年 9 月。它的修訂紀錄寫的是「Updates for IN320R001」；IN300R004 對應的是 ED2（2025 年 7 月）。本專案沒有讀過 ED2 與 ED3，所以在還停留在 IN300 韌體系列（例如 IN300R007）的儲存伺服器上，為 IN320 新增的指令或欄位可能不存在。步驟 0 的擷取結果會說明是哪些。
- *HPE MSA 1060/2060/2062 CLI Reference Guide*，ED5，2023 年 9 月
- *HPE MSA 2070/2072 Storage Management Guide*，ED1

HPE Nimble Storage 與 HPE Alletra 5000/6000（`hpenimble`，0.8.0 起）：

- HPE 的 *NimbleOS REST API Reference*（3.1.0.0、4.4.0.0 與 5.2.1.0 版的線上頁面）
- HPE 自己的程式碼：Python 與 Go SDK（物件文件由 REST schema 產生，測試是對真正的儲存伺服器寫的）、Ansible 模組、`common-host-libs`
- OpenStack Cinder 的 Nimble 驅動，作者多半是 Nimble 自己的工程師
- multipath-tools 內建的裝置表

開發規格第 13 章列出程式用到的每一項 NimbleOS 事實的來源，13.9 則列出只有實機能回答的問題。

下面的每個指令與欄位名稱，在真正的儲存伺服器回應之前都是 **NOT VERIFIED**；要等到答案連同機型與韌體版本一起記錄在這份文件裡，才會從這裡移除。

這份文件就是「尚未驗證事項」的登記簿，每個系列一份。如果您手上有 MSA，即使只有唯讀帳號，照下面「第一位測試者可以怎麼幫忙」一節去做，就是對本專案最有幫助的事。如果是 Nimble 或 Alletra 5000/6000，那就是 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 中 Nimble 部分的步驟 N0。

不論哪一種，`pve-hpe-api-probe`（隨套件安裝，見 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 步驟 0）都能用一個指令做完這份擷取，而且不會改變儲存伺服器上的任何東西。它還會附上外掛自己的用戶端怎麼解讀這些回答，以及節點看到什麼：SCSI 廠商與型號字串、WWID，以及是否有 iSCSI 工作階段的名稱與儲存伺服器回報的 target 名稱一字不差。跑一次就能回答下面許多項。它目前只對模擬的儲存伺服器跑過，所以還沒有任何一項因它而改變。

---

## 這些預期從哪裡來

HPE MSA 與 Dell PowerVault ME4／ME5 使用同一系列的控制器韌體，以及同一套 CLI-over-HTTPS 管理 API。這個外掛是從 [jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) 的 PowerVault ME 系列移植過來的，而那段程式已經在一台 Dell **ME4024**（韌體 `GT280R011-01`，Fibre Channel）上完整跑過。開發規格第 3 章逐一比對了 MSA 2070 手冊與那段程式，指令、欄位與文法都相同。

所以本專案的證據分成三個等級，三者不是同一件事：

| 等級 | 意義 | 例子 |
|---|---|---|
| HPE 手冊上讀到 | MSA 2070 手冊有記載 | `create volume` 必須帶 `pool`；`expand volume size` 是增加量 |
| 在 Dell ME4024 上觀察到 | 相關專案在同一系列的實機上看過 | `show host-groups` 與 `show maps` 的回應是樹狀結構；`-10389` 代表「主機名稱已被使用」 |
| 在 MSA 上觀察到 | 一台 MSA 2070 FC，據報韌體套件為 IN300R007，2026-12-30，來自測試者傳來的錯誤訊息 | 登入；它看得懂帶不含分隔符號 WWPN 的 `create host initiators <wwpn>,<wwpn> <name>`；已屬於某個主機的 initiator 會以 `-10388` 拒絕；拒絕的文字是帳號設定的語言 |

程式依賴的 ME4024 觀察結果如下，每一項都是依預期沿用，在 MSA 上 NOT VERIFIED：

| 在 ME4024 上觀察到 | 本外掛在哪裡依賴它 |
|---|---|
| `show host-groups` 的最上層只有 `host-group`；主機巢狀在 `host` 底下，initiator 在 `initiator` 底下 | `MSA::API::_collect_hosts` |
| `show pools` 的可用空間是 `total-avail`／`total-avail-numeric`；沒有 `avail` | `get_managed_capacity` |
| `-10389` 是「The specified host name is already in use」 | `host_create_or_exists` |
| `map`／`unmap` 要用 `<name>.*` 指定主機；只寫名稱會被當成 initiator 查詢，並以 `-10386` 拒絕 | `_host_arg` |
| `show maps` 是巢狀的：最上層是 `volume-view`，資料列在 `volume-view-mappings` 底下，資料列自稱 `host-view` | `mapping_list` |
| 每個磁碟區都帶一列預設對應的佔位列，`access-numeric 0`，`identifier` 是 `all other initiators`（HPE 的 2070 手冊也有記載） | `_is_real_mapping` |
| URL 路徑中百分比編碼的 `*` 會在 CLI 看到之前被解碼 | `_escape_token` |
| 主機物件接受不帶分隔符號、以逗號分隔的 WWPN | `_initiator_ids`（FC） |
| 雜湊登入的回應 `return-code` 是 1 | `_status_ok` |

本專案中唯一的真實儲存伺服器回應，是 `t/fixtures/me4024/` 裡的三份 ME4024 回應。`t/fixtures/msa/` 還不存在：它在等第一份真正的 MSA 輸出。

**Nimble 系列沒有這樣的系譜可以依靠。**它的用戶端參考的是相關專案的 PowerStore 系列（JSON REST、以 ID 操作物件、非同步 job），但 NimbleOS 這條產品線的儲存伺服器，從來沒有執行過這兩個專案的任何程式。所以它的證據等級比較弱，它的登記簿會寫明每一項假設依據的是哪一種：

| 等級 | 意義 | 例子 |
|---|---|---|
| HPE 的 REST 參考文件上讀到 | HPE NimbleOS REST API Reference 的某個線上頁面有記載 | 磁碟區必須離線才能刪除；複製會繼承來源的存取控制紀錄 |
| HPE 的程式碼 | HPE 的 SDK、Ansible 模組或主機端函式庫這樣做，或 HPE 的 SDK 測試（對真正的儲存伺服器執行）這樣預期 | WWID 是 `2`＋序號；倒回線上的磁碟區會失敗 |
| Cinder | OpenStack 驅動這樣做 | 先建立 initiator group，再逐一加入 initiator |
| 在 NimbleOS 儲存伺服器上觀察到 | — | **目前沒有** |

---

## 不需要實機就能跑的部分

```bash
make test            # 語法檢查＋單元測試＋multipath flush 防護
make unit            # prove -Ilib t/*.t，狀態寫在 .test-state/
make unit-nopve      # 在沒有 Proxmox VE 的機器上，照 CI 的方式跑
make release-check   # 以上全部，再加上版本一致性檢查
```

在 Proxmox VE 節點上，`make unit` 大約執行 7,400 個測試（0.9.3 是 7,456 個；執行結果會印出確切數字，`make release-check` 會拿文件網站上的數字和它比對）。沒有一個需要儲存伺服器或裝置。會載入 `PVE::Storage::Plugin` 的測試，在沒有 Proxmox VE 的機器上會自行跳過；`make unit-nopve` 就是照這種方式跑，和 CI 相同。

| 檔案 | 保護的是什麼 |
|---|---|
| `t/00-packaging.t` | `debian/postrm` 與 `make uninstall` 絕不會碰到 jt-pve-storage-dellemc 的檔案或狀態目錄 |
| `t/01-naming.t` | 名稱的往返轉換與擁有權閘門 |
| `t/02-rest.t` | 傳輸層的重試策略、session、嚴格的登出，以及會改變狀態的指令只送一次 |
| `t/03-multipath.t` | 不碰核心的 multipath 輔助函式；廠商閘門要求 vendor **與** product 都符合，而且來自同一個系列（MSA 的 vendor 配上 Nimble 的 product，不屬於任何一方） |
| `t/04-fc.t`、`t/05-state.t` | WWPN 處理；WWID 追蹤與健康狀態，寫在暫存目錄 |
| `t/06-blockbase.t` | 操作順序：先解除對應再刪除，以及對應失敗之後的清理（刪除前先清掉快照，由 `t/10` 與 `t/19` 測試） |
| `t/09-msa-api.t` | MSA 用戶端送出的每個請求的結構，對一個假的 user agent |
| `t/10-msa-plugin.t` | 外掛，一次一個方法 |
| `t/11-imports.t` | Perl 不會替您檢查的原始碼規則、中文文件的全形標點，以及沒有任何測試載入已安裝的 dellemc 模組 |
| `t/12-adverse.t` | 一個故意出錯的真實 HTTP 伺服器：接受連線卻不回應、回應到一半中斷、回應 200 卻是 HTML。每種情況都要快速失敗、指出是哪個儲存區、絕不卡住。兩個系列的用戶端各有一節 |
| `t/13-hostile.t` | 損壞的狀態檔、不屬於這個儲存區的物件、帶有路徑穿越或 shell 特殊字元的 storage id、十六路同時配置 |
| `t/14-parsing.t` | 每個剖析器遇到缺少、改名、型別錯誤的欄位。欄位名稱錯了必須安全地失敗，而不是照著做 |
| `t/15-pve-contract.t` | 讀取已安裝的 `PVE::Storage::Plugin`，而不是憑記憶；把兩個外掛和每個已安裝的第三方外掛一起註冊 |
| `t/16-docs.t` | 文件與程式的落差，包括下面兩張欄位表 |
| `t/17-coexistence.t` | 不得與 jt-pve-storage-dellemc 衝突的選項名稱、狀態目錄與節點路徑 |
| `t/18-fake-msa.t` | 真正的用戶端透過 HTTPS 對假 MSA 執行，並證明假 MSA **會拒絕**這個系列以前犯過的錯 |
| `t/19-msa-lifecycle.t` | 一台 VM 的完整生命週期：建立、對應、快照、倒回、範本、連結複製、擴充、刪除，對假 MSA 執行 |
| `t/20-msa-limits.t` | MSA 自己的限制：MSA-DP+ 最小容量、快照授權、1024 個磁碟區、快照保留、24 bytes 的名稱 |
| `t/21-nimble-naming.t` | Nimble 的名稱：每個產生的名稱都是儲存伺服器接受的、能解回產生它的輸入，而且恰好是磁碟區、快照、範本標記、暫時複製其中之一。約 35 個刻意構造來破壞它的名稱，加上 16,000 個隨機名稱 |
| `t/22-nimble-api.t` | Nimble 用戶端送出的每個請求的結構，對一個假的 user agent：寫入只送一次、401 時重新登入一次、用錯誤碼辨識拒絕、失敗的 job 絕不當成完成、清單的每一頁都讀到、名稱篩選會再確認、沒有不帶 initiator group 的存取控制紀錄、複製時送 `inherit_acl` false |
| `t/23-fake-nimble.t` | 真正的用戶端透過 HTTPS 對假 Nimble 執行；並證明假 Nimble **會拒絕**文件記載 NimbleOS 會拒絕的事，每一項拒絕都靠故意送出錯誤來證明 |
| `t/24-nimble-parsing.t` | 每一種 Nimble 資料列遇到缺少、改名、型別錯誤的欄位：不明的大小是 undef 而不是 0；讀不到的 `online` 是「不知道」；只從真正的序號產生 WWID；結果是亂碼的 job 不算成功 |
| `t/25-nimble-plugin.t` | 外掛對一個替身用戶端執行，檢查的是呼叫的**順序**：到處解除對應、連線數為 0、不帶 force 離線、執行、被拒絕時設回上線；複製的對應移除；沿用或拒絕 initiator group；啟用時的拒絕 |
| `t/26-nimble-lifecycle.t` | 一台 VM 的完整生命週期，透過 HTTPS 對假 Nimble 執行：建立、對應、快照、倒回、範本、連結複製、擴充、刪除。假 Nimble 記下絕不能發生的事（`force`、不帶 initiator group 的存取控制紀錄、留在複製上的繼承對應），測試確認一件都沒有發生 |
| `t/27-probe.t` | `pve-hpe-api-probe` 對兩個假儲存伺服器執行。對探測工具的用戶端呼叫兩個用戶端的每一個寫入方法（並且有真實的物件可以作用），全部在送出前失敗（假 Nimble 的請求紀錄與假 MSA 的磁碟區、主機、對應可以證明）；各項擷取；交還工作階段；任何檔案裡都沒有密碼、工作階段金鑰或登入雜湊值，連回答裡夾帶它們時也一樣；最後的洩漏掃描單獨生效；以假的 `/sys` 測試節點檢視；每一個命令列選項都實際傳入 |

這些測試無法告訴您的是：MSA 或 NimbleOS 群組是否接受照寫的請求、欄位名稱是不是它實際送出的那些、裝置是否真的會出現在節點上。只有儲存伺服器能回答，而目前還沒有任何一台回答過。

### 假 MSA

`t/fake/msa.py` 是一個跑在真實 HTTPS 上的假 MSA。它驅動真正的用戶端與傳輸層，而它的價值完全在於它拒絕什麼：一個什麼都接受的假儲存伺服器，只是在重述被測試的假設。相關專案就曾經連續五個版本確認了一個從未生效的登出，因為它的測試替身不看標頭，對每個登出都回應成功。

假 MSA 拒絕的事項，除非另外註明，都出自 HPE 的 2070 手冊：

| 拒絕 | 為什麼要有 |
|---|---|
| 沒有有效 `sessionKey` 的指令或登出（`/api/exit`）；session 會保留 | 不帶 key 的登出什麼都不會結束，而 session 是稀缺資源 |
| 存活的 session 超過 `--max-sessions` | 真正的控制器有 session 上限；數字沒有公布 |
| 超過 32 bytes 的磁碟區名稱、超過 24 bytes 的快照名稱、超過 32 bytes 的主機名稱，或含有禁用字元的名稱；已被任何磁碟區或快照使用的名稱 | 2070 的快照名稱上限是 24 bytes，而連結複製是以快照的形式建立的 |
| 沒有 `pool` 的 `create volume`；`show volumes type all` | MSA 上 `pool` 是必填；2070 手冊沒有 `type all` |
| MSA-DP+ pool（pool B）中小於 8 GiB 的磁碟區 | HPE 沒有說真機會拒絕還是拉高。拒絕是比較嚴格的解讀，所以用戶端必須自己先拉高 |
| 超過授權上限的 `create snapshots`（預設 64 個；連結複製也算） | 授權相關的訊息必須來自儲存伺服器自己的計數 |
| 刪除有子快照的磁碟區或快照，或仍在對應中的磁碟區 | 相關專案觀察到的 ME 規則 |
| 沒有 `prompt yes` 的 `rollback volume`，或用別的磁碟區的快照倒回 | 沒有 `prompt yes`，腳本會停在提示上 |
| `map`／`unmap` 指定主機時沒有 `.*`；該主機已經使用中的 LUN | 對 CLI 來說，只寫名稱指的是 initiator |

它也照 HPE 記載的方式回應，讓讀錯東西的用戶端會失敗：`show host-groups` 與 `show maps` 是樹狀結構，每個磁碟區都帶 `all other initiators` 佔位列，大小以 4 MiB **無條件捨去**，`expand` 是增加量，`volume-parent` 在 `show volumes` 的資料列裡是序號、在 `show snapshots` 的資料列裡是名稱。

假 MSA **不知道**、因此也測不到的事：

- **回傳碼。**除了來自 ME4024 的 `-10389`，其他都是假 MSA 自己定的。HPE 沒有公布清單。
- 不屬於任何主機群組的主機在 `show host-groups` 中如何呈現。假 MSA 把它放在一個佔位群組底下。
- 真實資料列帶的 `object-name`（見登記簿第 10 項）。
- `response` 文字的語言，它跟著帳號的語系設定。
- 管理介面以下的一切：LUN、路徑、裝置。

假 MSA 已經有一次錯在對用戶端有利的方向：第一版把 `pattern` 當成前綴比對，而 HPE 寫的是「包含」，用戶端能通過是因為假 MSA 和它想的一樣。假 MSA 與真正的 MSA 不一致時，以 MSA 為準，修正假 MSA。

### 假 Nimble

`t/fake/nimble.py` 是同樣的做法用在 NimbleOS 上：一個跑在真實 HTTPS 上的假群組，由真正的用戶端與傳輸層驅動（`t/23`、`t/26`，以及 `t/12` 的 Nimble 一節）。它不是 NimbleOS 的模型；它只認得本外掛送出的請求，它的價值在於它拒絕什麼、記錄什麼。

它拒絕的事項，每一項都出自規格第 13 章（也就是出自 HPE 的 REST 參考文件、HPE 的 SDK 或 Cinder）：

| 拒絕 | 為什麼要有 |
|---|---|
| 任何沒有有效 `X-Auth-Token` 的請求（`401`，`SM_http_unauthorized`）；沒有帶 token 的登出（`DELETE /v1/tokens/<id>`），session 保留；存活的 session 超過 `--max-sessions`（`SM_err_max_sessions_reached`） | 不帶 token 的登出什麼都不會結束，而儲存伺服器的 session 上限是真的 |
| 它不認得的請求參數（`SM_unexpected_arg`）；`--old-inherit-acl` 時的 `inherit_acl`、`--old-expiry` 時的 `expiry_after` | 較舊的 NimbleOS 可能兩個都不認得；用戶端必須退回並說明 |
| 超過上限的 `pageSize`（`SM_too_large_page_size`）；而且它用很小的分頁回應清單 | 只讀一頁的用戶端看到的是不完整的清單，讀起來就是「不存在」 |
| 不符合文件規則的名稱（215 個字元、`[A-Za-z0-9:.-]`、不以 `-`、`:`、`.` 開頭；initiator group 64 個字元）；重複的名稱 | NimbleOS 上沒有底線 |
| 不是整數 MiB 的大小；不帶 `force` 的縮小（`SM_vol_size_decreased`） | 大小以 MiB 為單位，而且是絕對值 |
| 磁碟區有對應、又有模擬連線時把它設為離線（`SM_vol_has_connections`），除非帶 `force` | cinder 一律送 `force`；本外掛不可以，送了假 Nimble 會記錄下來 |
| 刪除線上的磁碟區、有線上快照的磁碟區（`SM_vol_has_online_snap`）、快照被複製過的磁碟區（`SM_vol_has_clone`）或屬於 volume collection 的磁碟區（`SM_vol_assoc_volcoll`）；刪除被複製過的快照（`SM_snap_has_clone`） | HPE 的 Delete 頁面：磁碟區與它所有的快照都必須離線 |
| 還原線上的磁碟區（`SM_err_vol_not_offline_on_restore`，或 `--restore-busy-code` 時的 `SM_ebusy`） | HPE 自己的測試顯示倒回線上的磁碟區會失敗 |
| 不帶磁碟區篩選的快照清單 | HPE 的 SDK 測試一律帶一個 |
| 沒有 `initiator_group_id` 的 initiator；沒有 `label` 的 iSCSI initiator；不是冒號格式的 FC WWPN；已經在另一個群組裡的 initiator（`SM_duplicate_initiator`） | 文件記載的請求本體 |
| 不在磁碟區所屬 pool 裡的資料夾；不存在的效能原則 | 資料夾名稱只在同一個 pool 內唯一 |
| 控制介面中設為 `fail` 的操作，回 `202`，它的 job 以 `done`／`failed` 結束而沒有實際執行 | HPE 的 SDK 把失敗的 job 當成成功；這個用戶端不可以 |

它會做、而粗心的用戶端不會注意到、它也會記下來的事：複製除非 `inherit_acl` 為 false，否則**繼承**來源的存取控制紀錄；不帶 initiator group 的存取控制紀錄會被**接受**，並開放給每一個 initiator；`apply_to` 預設是 `both`。`t/23` 與 `t/26` 合起來確認這些都沒有被送出或留下，也沒有送出 `force`、`lun`、`agent_type`、`pageSize`，或 initiator 的 `ip_address`、別名。

假 Nimble **不知道**、因此也測不到的事：

- **HPE 沒有記載的拒絕所對應的錯誤碼。**名稱以 `FAKE_` 開頭的是假 Nimble 自己定的（刪除線上的磁碟區、不合法的名稱、不帶篩選的快照清單）。
- **什麼算一條連線。**假 Nimble 只在測試設定時才計算連線；GST 下的 session 在紀錄刪除之後還算不算，是登記簿第 N2 項。
- 儲存伺服器會挑哪個 LUN、真正的群組會把哪些請求變成 job、token 真正的存活時間、真正的錯誤本體中訊息的順序。
- 管理介面以下的一切：LUN、路徑、裝置。

假 Nimble 與真正的群組不一致時，以群組為準，修正假 Nimble。

---

## NOT VERIFIED 登記簿

每一項都寫明在 MSA 回答之前程式怎麼做，而那個做法一律選擇安全地失敗，而不是照猜測行動。

| # | 問題 | 為什麼重要 | 在那之前 | 怎麼回答 |
|---|---|---|---|---|
| 1 | MSA 2070／2072 送出的 SCSI vendor 與 product 字串 | 廠商閘門與 multipath drop-in 都依賴它。multipath-tools 0.11 內建的是 `product "MSA [12]0[4567]0 (SAN\|SAS\|FC\|iSCSI)"`，比對不到 2072 或 2062 | 閘門要求 vendor 是 `HP`／`HPE`，**而且** product 以 `MSA 1060/2060/2062/2070/2072` 開頭；drop-in `/etc/multipath/conf.d/hpemsa.conf` 列的是同樣的機型 | `sg_inq /dev/sdX`；`multipathd show config` |
| 2 | multipath 的 WWID 是 `3` 加上磁碟區的 `wwn` | 規則錯了，就會等一個永遠找不到的裝置 | 沿用相關專案 ME 用戶端的規則；在 ME4024 上，WWID 與 `multipath -ll` 相符 | 拿 `/lib/udev/scsi_id -g -u /dev/sdX` 和 `show volumes` 比對 |
| 3 | 回傳碼 | 預期中的拒絕是用回傳碼辨識，絕不讀文字 | `-10388`（initiator 已屬於某個主機）**已在 MSA 2070 上觀察到**，2026-12-30，文字是繁體中文。`-10389`（主機名稱已被使用）來自 ME4024。如果 MSA 的數字不同，建立已存在的主機會明確失敗；絕不會對應到錯誤的主機 | 任何一次拒絕的回傳碼；*Event Descriptions Reference Guide* |
| 3a | 警告範圍 `-1000` 到 `-1999` | HPE 手冊對 `return-code` 有三種說法 | 警告範圍的碼只有在 `response-type` 也是 Warning、Info 或 Success 時才算成功；Error 或沒有 `response-type` 一律算失敗 | 任何一個帶警告完成的指令 |
| 4 | 快照是否算在每台 1024 個磁碟區的上限裡 | 如果算，大型叢集會更早碰到上限 | 加總各 pool 的 `volumes` 欄位，到 90% 時寫一筆警告 | 比對 `show pools` 與 `show volumes`、`show snapshots` 的數量 |
| 5 | 在 MSA-DP+ pool 上，小於 8 GiB 的磁碟區會被拒絕還是拉高 | PVE 的 EFI 磁碟（540672 bytes）、TPM 狀態與 cloud-init 磁碟（4 MiB）都小於它 | 外掛自己先拉高到 8 GiB；無法判斷 pool 是不是 DP+ 時也套用 8 GiB | 手動在 DP+ pool 建立一個 4 MiB 的磁碟區 |
| 5a | `show disk-groups pool <pool>` 中的 `raidtype-numeric` 2／`raidtype` `MSA-DP+` | DP+ 的判斷 | 任一個值符合就算；指名其他 pool 的資料列會被丟掉 | `show disk-groups pool <pool>` |
| 6 | session 上限、達到上限時的回應，以及 `/api/exit` 是否真的結束 session | 相關專案的客戶在 ME4024 上約 190 個時碰到上限 | 用戶端登出時帶 `sessionKey`，並且最多每 15 分鐘重新登入一次 | 前後各執行一次 `show sessions`（需要 `standard` 角色） |
| 7 | `create host` 的 FC initiator 格式：不帶分隔符號的 WWPN | ME4024 接受這種格式；一台 MSA 2070 也認出其中兩個是已屬於某個主機的 initiator（2026-12-30） | 不帶分隔符號，以逗號分隔 | 在測試主機上執行 `create host` |
| 8 | iSCSI 位址在 `port-details`（內嵌的 `iscsi-port` basetype）裡，而不是在連接埠那一列 | 沒有它，就沒有 portal 可以登入 | 兩處都讀，先讀連接埠那一列；IPv6 位址加中括號 | 在 iSCSI 的 MSA 上執行 `show ports detail` |
| 9 | 授權欄位 `in-use-snapshots`、`max-snapshots`、`base-max-snapshots`，以及沒有授權時 `max-snapshots` 是否為 0 | 快照上限的訊息 | 只有儲存伺服器自己的數字顯示已達上限時，訊息才會提到授權；`max-snapshots` 為 0 時改用 `base-max-snapshots` | 有授權與沒有授權時各執行一次 `show license` |
| 10 | `show snapshots` 資料列的 `object-name` | `MSA::API::snapshot_parent` 遇到有 `object-name` 但值不是 `snapshots` 的資料列會忽略它，以免把 `show volumes` 的資料列（其 `volume-parent` 是序號）當成快照來讀。HPE 只用範例說明 `object-name`，而範例中它和 basetype 並不相同（basetype `port`，`object-name` `ports`）。如果 MSA 回答的是 `snapshot`，每個快照都會被忽略：快照列不出來，刪除快照會被拒絕。這是安全的失敗，但快照功能會無法使用 | `snapshots` | 在有一個快照時執行 `show snapshots` |
| 11 | `show volumes details <name>` 能用名稱找到快照 | 刪除快照之前的存在檢查，以及等待新的連結複製出現，都用到它 | 2070 手冊把 `snapshot` 列為磁碟區的一種類型 | `show volumes details <快照名稱>` |
| 12 | 不屬於任何主機群組的主機在 `show host-groups` 中如何呈現、它的 `initiator` 資料列是否在 `id` 帶著 WWPN，以及 `member-count` 是否等於資料列數 | 單節點安裝的主機不會在任何群組裡；從 0.9.3 起，只有在成員能完全讀出時才會使用既有的主機 | 在任何深度收集 `object-name` 為 `host` 的資料列；如果讀不回主機，就依名稱把 initiator 加進去，並在日誌中請使用者回報韌體版本 | 有一台未分組主機時執行 `show host-groups` |
| 13 | 沒有任何對應的磁碟區，`show maps <volume>` 回應什麼 | 解除對應的流程會問它。HPE：不帶參數時「沒有對應的磁碟區不會顯示」，而 `not-mapped` 的資料列只有加上 `all` 才會出現 | 空的回應，或只有佔位列，都視為「沒有對應」 | `show maps <未對應的磁碟區>` |
| 14 | 容量以 512-byte 區塊放在 `total-size-numeric`／`total-avail-numeric` | `pvesm status` | 先讀 `-numeric` 欄位；只有它不存在時才剖析格式化字串（`1996.7GB`，十進位單位） | `show pools`，和網頁介面比對 |
| 15 | `create volume ... snapshot-retention-priority never-delete ... usage-type virtualization` | 每個磁碟區建立時都帶這兩個參數 | 照手冊的參數順序 | 第一次 `pvesm alloc` |
| 16 | `rollback volume prompt yes snapshot <snap> <volume>`，以及作為連結複製的快照可寫入、可對應 | 倒回與連結複製 | 照手冊的記載 | `qm rollback`；從範本執行 `qm clone` |
| 17 | 名稱：2070 的快照 24 bytes（2060 是 32），磁碟區 32 bytes；磁碟區名稱能否含點號 | 外掛產生的每個名稱都在 24 bytes 以內，所以 storage id 會被截成 6 個字元 | 從不產生點號 | 第一次配置與快照 |
| 18 | `pattern` 比對的是「包含」該字串的名稱 | 列出的結果不能把別的儲存區的磁碟區當成自己的 | 每份清單都會在本地再核對一次 | `show volumes pattern <前置字串>*` |
| 19 | session 被拒絕或過期時的訊息文字，跟著帳號的語系 | 用戶端在 `response` 文字說 session 無效時會重新登入，而這個比對是英文 | 用戶端也會自行每 15 分鐘重新登入一次；在這一項有答案之前，外掛使用的帳號語系請維持英文 | 把帳號的逾時設短，讓 session 過期 |
| 20 | `show maps` 中的存取值 | 佔位列是用 `access-numeric 0` 辨識的 | HPE 記載 0 not-mapped、1 no-access、2 read-only、3 read-write。相關專案在 ME4024 上記錄的 `1` 是 read-only；操作人員手動建立的 `no-access` 對應會被當成對應 | 以 read-write 對應之後執行 `show maps` |
| 21 | MSA 2060、2062 與 1060 | 預期可以運作；它們的手冊（ED5）指令相同 | 沒有任何機型被另外處理 | 其中任何一台 |
| 22 | iSCSI 連接埠的 `target-id`，與核心 session 回報的 target 名稱完全相同 | 只有在兩者一字不差時，`target`（0.9.1）才能讓 PVE 9.3 的 SAN 程式保護 LUN | 外掛拿 `target` 與 `target-id` 比對並提醒；PVE 拿它與 session 比對。`t/15` 以假的 session 執行 PVE 自己的檢查 | 比對 `show ports` 與 `iscsiadm -m session`；再看 SAN 頁面的「使用者」欄 |

**SAS 沒有實作**，這和「未驗證」不是同一件事：`hpe-protocol` 只接受 `iscsi` 與 `fc`，所以根本無法設定成 SAS。CLI 那一側不需要改，但主機那一側（initiator 識別碼、探索）必須另外寫，而在有儲存伺服器可以核對之前，不應該為它寫任何東西。

### 如果 `pvesm status` 說讀不到可用的容量數字

這個訊息來自 `get_managed_capacity`：沒有任何一列 pool 帶有它認得的容量欄位（第 14 項）。請在儲存伺服器上執行 `show pools`，拿欄位名稱和下表中 pools 的部分比對。請回報儲存伺服器送出的內容：那表示本專案有一個欄位名稱寫錯了。

---

## NOT VERIFIED 登記簿：HPE Nimble／Alletra 5000/6000

每一項都是 `hpenimble` 的程式對 NimbleOS 群組所做的一個假設。N1 到 N20 是開發規格 13.9 的問題，依它的風險順序排列；其餘是程式另外做的假設。每一項都寫明在儲存伺服器回答之前程式怎麼做，那個做法一律選擇安全地失敗。最後一欄提到的步驟在 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 的 Nimble 部分。

| # | 問題 | 為什麼重要 | 在那之前 | 怎麼回答 |
|---|---|---|---|---|
| N1 | Group Scoped Target 下一般磁碟區（`agent_type` 為 `none`）的 iSCSI LUN。HPE 的 ACR 頁面說 iSCSI 的 LUN「會是 0」，只對 OpenStackV2 磁碟區記載 0–2047 | 如果 GST 下每個磁碟區都是 LUN 0，iSCSI 根本無法運作（Cinder 為了 GST 改用 `openstackv2`，可能正是這個原因） | 不送 `lun`，由儲存伺服器挑選，外掛再讀回來。從不送 `agent_type`，所以維持 `none` | 既有紀錄的 `lun`（步驟 N0），然後步驟 N3 |
| N2 | GST 下，一條仍然登入在群組 target 上的 iSCSI session，在磁碟區最後一筆存取控制紀錄刪除之後，還算不算它的 `num_connections`，以及計數要多久才會降下來 | 刪除與倒回的流程要等到 0 才把磁碟區設為離線 | 移除每一筆紀錄之後，最多等 30 秒讓 `num_connections` 變成 0；沒有變成 0，或沒有回報，就拒絕。絕不帶 `force` | 步驟 N4 與 N9 |
| N3 | 主機的 WWID 是 `2` 加上小寫的 `serial_number`（33 個字元），來自 page 0x83 的 EUI-64 識別碼，沒有 NAA 識別碼；快照與複製也一樣 | 規則錯了，就會等一個永遠找不到的裝置 | 只從剛好 32 個十六進位數字產生 WWID。每一個裝置操作都以核心對裝置的辨識來確認，所以規則錯了只會找不到，絕不會找錯裝置 | `scsi_id -g -u`、`sg_inq -p 0x83`，和 `serial_number` 比對（步驟 N0、N3、N12） |
| N4 | 倒回對比還原點更新的快照有什麼影響，以及倒回是否會自己建一個快照（因此快照數到達上限時倒回會失敗） | PVE 可能繼續列出群組已經丟掉的快照 | `hpe-rollback-any-snapshot` 預設為 0：只能倒回到最近的快照 | 步驟 N9 |
| N5 | 刪除磁碟區時，它剩下的快照（包括群組自己建立的）與存取控制紀錄是否一起刪除 | 外掛不可以連同磁碟區刪掉操作人員的快照 | 磁碟區只要有任何一個不是本外掛建立的快照，就拒絕刪除；每一筆紀錄都由外掛先移除 | 步驟 N10 |
| N6 | 複製是否繼承來源的存取控制紀錄，以及哪些版本的 NimbleOS 接受 `inherit_acl` | 連結複製會被對應到範本所對應的每一台主機 | 送 `inherit_acl` false；遇到 `SM_unexpected_arg` 就不帶它建立複製，並記一次警告。不論哪一種，新複製上的每一筆紀錄都會被移除，再重新讀一次清單；仍有紀錄的複製會被刪掉，這次複製失敗 | 步驟 N12 |
| N7 | `autoclean_unmanaged_snapshots_enabled` 預設是否開啟，以及建立快照時是否接受 `expiry_after` 0（HPE 5.2.1.0 的 Create 頁面沒有列出它） | 每一個 PVE 快照都是未受管的，所以自動清除會在 `group_snapshot_ttl` 之後刪掉它們 | 一律送 `expiry_after` 0；遇到 `SM_unexpected_arg` 就不帶它建立快照，並記一次警告，寫出群組的自動清除設定與 TTL | `groups.json`（步驟 N0）、步驟 N8 |
| N8 | token 的閒置存活時間；session 上限與到達上限時的回應；角色權限不足時是 401 還是 403、錯誤碼是什麼；外掛需要的最小角色 | session 是稀缺資源；401 代表「token 無效」**或**「這個角色不能做這件事」（HPE 的 Errors 頁面） | 最多每 600 秒重新登入一次；401 時重新登入一次、重送一次，第二次 401 會被說明為角色或 token 的問題，絕不說成 session 過期；每個 session 都用帶著 token 的 `DELETE /v1/tokens/<id>` 歸還；`SM_err_max_sessions_reached` 有說明 | 每隔一小時計算 session 數（「執行期間」）；用一個角色較小的測試帳號 |
| N9 | 同一個 IQN 或 WWPN 能否在兩個 initiator group 裡；什麼情況會回 `SM_acl_scope_overlap` | 決定操作人員已經替節點建了 initiator group 時該怎麼辦 | 絕不修改不是本外掛建立的 initiator group。只有在 `per-node` 模式、它恰好只包含這台節點的 initiator、協定也和這個儲存區相同時才沿用；其他情況一律拒絕並寫出它的名稱。可能代表「已經在裡面」的拒絕，會讀回群組來確認 | 步驟 N1，在操作人員已經註冊過的節點上 |
| N10 | iSCSI initiator `label` 的長度、字元與唯一範圍 | 它是必填 | 用 IQN 本身，和 Cinder 一樣 | 步驟 N1 之後的 `initiators.json` |
| N11 | Nimble Storage 與 Alletra 5000/6000 在 FC 與 iSCSI 上的 SCSI vendor 與 product 字串 `Nimble`、`Server`；邏輯與實體區塊大小 | 裝置閘門與 multipath drop-in 兩個字串都需要；4Kn 裝置會讓 PVE 的 EFI 磁碟出問題 | 閘門要求 vendor 是 `Nimble`，**而且** product 是 `Server`（multipath-tools 的裝置表與 HPE 的主機端函式庫）；除了 `nimble-perfpolicy` 之外，不設定任何與區塊大小有關的東西 | `/sys/block/sdX/device/{vendor,model}`、`/sys/block/sdX/queue/*`（步驟 N0、N3） |
| N12 | `size` 的單位是 MiB（HPE 的 SDK 寫 mebibytes，REST 參考文件寫 megabytes）；最小的磁碟區；PVE 的 EFI 磁碟（540672 bytes，進位到 1 MiB）能否建立 | 每一個大小 | 整數 MiB，無條件進位；這個系列不套用任何下限 | 步驟 N6 |
| N13 | 哪些操作會回 `202`（建立、複製、快照、擴充、對應、刪除） | 快照是在 PVE 的客體檔案系統凍結期間執行的，所以那裡的 job 就是客體被凍結的時間 | 每一個 `202` 都追到它的 job；只有 `state` 為 `done` **而且** `result` 為 `succeeded` 才算完成；300 秒後還沒結束，或讀不到的 job，是「不知道結果」，絕不算成功 | 步驟 N8 與 N14 |
| N14 | 真正的錯誤本體：`messages` 的順序、`code` 與 `severity`、通訊層碼與細節碼各在哪裡 | 預期中的拒絕是用錯誤碼辨識的 | **每一則**訊息的錯誤碼都收集成一個集合再比對，絕不比對文字；404 只有帶著儲存伺服器自己的 `messages` 本體時才代表「不存在」；帶著 `messages` 的 GET 回應被視為不完整而拒絕 | `not-found.json`（步驟 N0）；每一則拒絕訊息 |
| N15 | `unique_name_enabled` 會在什麼時候、把名稱改成什麼 | 外掛是用自己取的名稱找每一個磁碟區 | 它為 true 時拒絕啟用；以不同於要求的名稱建立出來的磁碟區會被刪掉，這次建立失敗 | `groups.json` |
| N16 | `iscsi_automatic_connection_method` 與 `iscsi_connection_rebalancing` 開著時，直接登入各資料位址的 session 會不會被重新導向或切斷 | 被切斷的 session 就是路徑失效 | 外掛登入作用中網路設定的每一個資料位址，只限承載 iSCSI 的子網路（`type` 含 `data`，或 `allow_iscsi`），從不登入探索位址；`no_path_retry` 是數字 | 「執行期間」 |
| N17 | 控制器切換時，iSCSI 與 FC 的所有路徑會中斷多久 | 決定 `no_path_retry` | drop-in `hpenimble.conf` 寫的是 `no_path_retry 30` 與 `dev_loss_tmo 180`。不使用 multipath-tools 內建的 `no_path_retry queue`，也不使用 HPE 建議的 `dev_loss_tmo infinity`（規則 4：所有路徑都斷時，排隊的 I/O 會讓行程卡住） | 步驟 N16 |
| N18 | `?name=` 是否完全相等、是否忽略大小寫；名稱本身是否分大小寫 | 依名稱查詢 | 每一列都完全比對；找不到時，再用不帶篩選的清單確認，在那裡找到就記一次（「Please report it」） | `name-filter*.json`（步驟 N0） |
| N19 | 快照名稱在每個磁碟區內唯一，還是在整個群組內唯一 | 重複名稱的拒絕 | 本外掛的快照名稱帶著所屬磁碟區的名稱，所以不論哪一種範圍，都不會有兩個相同 | — |
| N20 | 強制加密的群組，對不帶加密參數的建立會回應什麼 | 建立會失敗 | 不送任何與加密有關的東西；`SM_encryption_group_cipher_override` 會在訊息中說明 | 在這樣的群組上建立一次 |
| N21 | 還原線上磁碟區時的拒絕碼：`SM_err_vol_not_offline_on_restore`（HPE 的 Go SDK）、`SM_vol_not_offline_on_restore`（HPE 自己的 SDK 測試），或舊版 NimbleOS 的 `SM_ebusy` | 說明還原為何被拒絕 | 磁碟區一律先離線，所以三者都不應該出現；兩種拼法帶的是同一段說明，沒有任何判斷依賴它們 | 真正的群組第一次拒絕還原時 |
| N22 | 名稱規則：磁碟區與快照最多 215 個字元，`[A-Za-z0-9:.-]`，不以 `-`、`:`、`.` 開頭；initiator group 最多 64 個字元；沒有底線 | 外掛產生的每一個名稱 | `_` 換成 `.`，從不產生 `:`，什麼都不截短；PVE 自己的字母表以外的快照名稱會被拒絕，而不是替換。見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md) | 第一次配置與快照 |
| N23 | `pool_id`、`vol_id`（磁碟區、快照、存取控制紀錄）與 `role` 篩選照文件運作；快照清單需要指定磁碟區 | 什麼都沒回的篩選，讀起來就是「不存在」 | 每一份篩選後的回應都逐列核對；空的回應會不帶篩選再讀一次（磁碟區）、和 `num_snaps` 比對並改用 `vol_name`（快照），或和磁碟區資料列自己的 `access_control_records` 比對，有差異就記一次（「Please report it」） | 執行期間的 journal |
| N24 | 登入回應：`201`、31–32 個英數字的 `data.session_token`、`data.id`；以 id 登出 | session | 接受 8–256 個英數字的 token；沒有 id 就無法歸還 session，這會記一次 | 步驟 N0 |
| N25 | 磁碟區的 `online`、`num_connections`、`online_snaps`、`volcoll_id` 就是 HPE 記載的那樣 | 刪除與倒回的流程 | 讀不到的 `online` 視為線上（照樣設為離線）；沒有 `num_connections` 就拒絕；屬於 volume collection 或有線上快照的磁碟區不倒回 | 步驟 N3、N9 |
| N26 | FC：initiator 以冒號格式 `aa:bb:...` 的 WWPN 加入；群組的 FC target 匯出每一個磁碟區 | FC 資料路徑 | 送冒號格式，兩邊比對時都去掉分隔符號、不分大小寫 | 一個 FC 群組 |
| N27 | 哪些 NimbleOS 版本與機型具備本外掛用到的 GST、`inherit_acl`、`expiry_after`；HPE 的 SDK 涵蓋 NimbleOS 5.0 以上；Alletra 5000/6000 執行 NimbleOS 6.x | 較舊的 CS 系列可能沒有 | 不依版本號分支：程式讀的是欄位與錯誤碼。每個儲存區記一次 `version_current` | 盡可能多個版本的 `groups.json` |
| N28 | 下表的欄位名稱 | 外掛讀取的每一列 | 讀不到的值是「不知道」，破壞性的路徑遇到它就拒絕（`t/24`） | 步驟 N0 |
| N29 | 在 GST 下，`group_target_name` 與核心 session 回報的 target 名稱完全相同 | 同 MSA 清單第 22 項：兩者不同時，`target` 什麼也保護不了 | 同第 22 項 | 比對 `groups.json` 與 `iscsiadm -m session`；再看 SAN 頁面的「使用者」欄 |

不支援，而不是未驗證：Volume Scoped Target（透過每個磁碟區各自的 target 走 iSCSI）、走連接埠 443 的多租戶存取、Peer Persistence（同步複寫），以及 volume collection：外掛從不建立它，拒絕倒回它的成員，而儲存伺服器會拒絕刪除它的成員（`SM_vol_assoc_volcoll`）。

這個系列同樣**沒有實作 SAS**。

---

## 程式讀取的欄位名稱

外掛從 MSA 回應中讀取的每個欄位、出自哪裡、用途是什麼。**每一列在 MSA 上都是 NOT VERIFIED。**「已記載」表示欄位出現在 HPE 的 2070 手冊（第 4 章的 basetype 表格，列的是 JSON 實際帶的屬性名稱；指令印出的欄位標題是另一份清單）。「備援」表示手冊中沒有，只有在已記載的欄位不存在時才會讀。

除非另外註明，`-numeric` 欄位的單位是 512-byte 區塊；不帶後綴的欄位是格式化字串，只有 `-numeric` 欄位不存在時才會剖析。程式讀了這張表沒有列出的欄位時，`t/16-docs.t` 會失敗。

**陷阱：**`volume-parent` 有兩種不同的意思。在 `volumes` basetype（Table 151）裡它是父磁碟區的**序號**；在 `snapshots` basetype（Table 121）裡它是父磁碟區的**名稱**。外掛只從 `show snapshots` 的資料列讀它。如果從 `show volumes` 的資料列讀，就會拿序號和名稱比對，於是拒絕每一次刪除快照。教訓：一個欄位名稱要在每個 basetype 中都搜尋一遍，而不是只看找到的第一個。

### 每個指令：status 物件

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `status` | `exit` 以外的每個指令 | status 物件組成的清單；以**最後一個**為準。HTTP 200 不代表成功 | 已記載（Table 126）；「可能回傳不只一個 status 物件」 |
| `response-type`、`response-type-numeric` | `status` | `Error`／`1` 不論回傳碼都是失敗；`Warning`、`Info` 或 `Success` 讓警告範圍的碼算成功 | 已記載 |
| `return-code` | `status` | `0` 是成功；`-1000`..`-1999` 見登記簿 3a；預期中的拒絕（`-10389`）用這個碼辨識 | 已記載；數值沒有公布 |
| `response` | `status` | 登入時是 session key（十六進位）；失敗時是給操作人員看的訊息，以及判斷 session 過期的比對（登記簿第 19 項） | 已記載 |

### `show system`、`show pools`、`show disk-groups`、`show license`

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `system` | `show system`／`system` | 啟用檢查：必須有一列 system | 已記載 |
| `pools` | `show pools`／`pools` | pool 的資料列 | 已記載 |
| `name` | `pools` | pool 的名稱，與 `msa-pool` 比對，不分大小寫 | 已記載 |
| `name-numeric` | `pools` | `name` 不存在時的名稱 | 備援 |
| `total-size`、`total-size-numeric` | `pools` | pool 容量 | 已記載 |
| `total`、`total-numeric` | `pools` | `total-size` 不存在時的容量 | 備援 |
| `total-avail`、`total-avail-numeric` | `pools` | 可用空間。`Avail` 是印出來的標題，不是屬性；在 ME4024 上讀它，讓每個 pool 都看起來是滿的 | 已記載 |
| `avail`、`avail-numeric`、`avail-size`、`avail-size-numeric`、`available-size`、`available-size-numeric`、`available`、`available-numeric` | `pools` | `total-avail` 不存在時的可用空間 | 備援 |
| `volumes` | `pools` | 「pool 中的磁碟區數量」，加總所有 pool，用於 1024 個磁碟區的警告（登記簿第 4 項） | 已記載 |
| `disk-groups` | `show disk-groups pool <pool>`／`disk-groups` | disk group 的資料列 | 已記載 |
| `pool` | `disk-groups` | 該列所屬的 pool，用來檢查過濾條件真的有過濾 | 已記載 |
| `raidtype-numeric` | `disk-groups` | `2` 是 MSA-DP+（磁碟區最小 8 GiB） | 已記載 |
| `raidtype` | `disk-groups` | `MSA-DP+`；這個或 `raidtype-numeric` 任一個符合就算 | 已記載 |
| `license` | `show license`／`license` | 授權資料列 | 已記載 |
| `in-use-snapshots` | `license` | 使用中的快照數 | 已記載 |
| `max-snapshots` | `license` | 已安裝的授權允許的快照數 | 已記載 |
| `base-max-snapshots` | `license` | 沒有授權時的上限，在 `max-snapshots` 為 0 或不存在時使用 | 已記載 |

### `show volumes`、`show snapshots`

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `volumes` | `show volumes details`／`volumes` | 磁碟區的資料列。回應中沒有這份清單，不能當成「不存在」的證據：存在檢查會直接失敗，而不是回報已刪除 | 已記載 |
| `volume-name` | `volumes` | 磁碟區名稱 | 已記載 |
| `name` | `volumes`、`snapshots` | `show snapshots` 資料列上的名稱，以及沒有 `volume-name` 的磁碟區資料列的名稱。兩種拼法都比對，而不是只看第一個存在的 | 在 `snapshots` 中已記載 |
| `size`、`size-numeric` | `volumes` | 磁碟區容量，也就是 PVE 所說的大小 | 已記載 |
| `total-size`、`total-size-numeric` | `volumes`、`snapshots` | `size` 不存在時的大小；在 `show snapshots` 的資料列上是唯一的大小欄位 | 已記載 |
| `allocated-size`、`allocated-size-numeric` | `volumes` | 已使用的空間 | 已記載 |
| `alloc-size`、`alloc-size-numeric`、`storage-size`、`storage-size-numeric` | `volumes` | `allocated-size` 不存在時的已用空間（`Alloc Size` 是印出來的標題） | 備援 |
| `wwn` | `volumes` | multipath WWID：`3` 加上 `wwn`（登記簿第 2 項） | 已記載 |
| `volume-wwn` | `volumes` | `wwn` 不存在時的 WWN | 備援 |
| `serial-number` | `volumes`、主機資料列 | **絕不**用來組 WWID；在主機資料列上用來區分兩列 | 已記載 |
| `volume-type` | `volumes` | 清單中磁碟區的類型（`base`、`snapshot`） | 已記載 |
| `type` | `volumes` | `volume-type` 不存在時的類型 | 備援 |
| `creation-date-time-numeric` | `volumes`、`snapshots` | 建立時間，自 1970 年起的秒數 | 已記載 |
| `snapshots` | `show snapshots`／`snapshots` | 快照的資料列 | 已記載 |
| `volume-parent` | **只限** `snapshots` | 快照所屬磁碟區的名稱；刪除快照前證明擁有權的依據。在 `volumes` 中它是序號，從不讀取 | 兩處都有記載，意思不同 |
| `object-name` | 每一列 | 快照資料列只有在這個欄位不存在或為 `snapshots` 時才會讀父磁碟區（登記簿第 10 項）；主機資料列的這個欄位是 `host`、`hosts` 或 `host-view` 時才算主機 | 手冊只以範例說明 |

### `show maps`

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `volume-view`、`volume-group-view` | `show maps [<volume>]` | 回應的最上層，每個磁碟區一筆 | `volume-view` 已記載（Table 149） |
| `volume-view-mappings`、`host-view-mappings` | 巢狀在上面兩者之中 | 對應的資料列；如果韌體把它們放在最上層，也會讀 | `volume-view-mappings` 已記載（Table 150） |
| `volume-name`、`volume-serial` | `volume-view` | 巢狀資料列屬於哪個磁碟區，帶到每一列上，並用來檢查 `show maps <volume>` 真的有過濾 | 已記載 |
| `nickname` | `volume-view-mappings` | 主機是 `<host>.*`，群組是 `<group>.*.*`，initiator 是它的暱稱，或空白。比對前先去掉後綴 | 已記載 |
| `identifier` | `volume-view-mappings` | initiator 的 WWPN 或 IQN，或佔位列上的 `all other initiators` | 已記載 |
| `access-numeric` | `volume-view-mappings` | `0`（not-mapped）代表預設對應的佔位列，它不是對應，不能解除對應 | 已記載：0 not-mapped、1 no-access、2 read-only、3 read-write |
| `access` | `volume-view-mappings` | `not-mapped`，在 `access-numeric` 不存在時做同樣的判斷 | 已記載 |
| `lun` | `volume-view-mappings` | 主機已使用的 LUN，讓新的對應取一個空的。主機群組層級的資料列也算已使用 | 已記載 |
| `host-id`、`host` | `volume-view-mappings` | 資料列可能用來表示「屬於誰」的其他名稱。不在 basetype 中。在 `initiator` basetype 裡 `host-id` 是主機的序號，所以它不會和名稱相符 | 備援 |

### `show host-groups`

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `host`、`hosts`、`host-view` | `show host-groups` | 主機資料列出現在哪些鍵底下，任何深度都找（回應是樹：`host-group` → `host` → `initiator`） | `host` 記載為內嵌在 `host-group` 中 |
| `initiator`、`initiators`／`id`、`member-count` | `show host-groups` 的主機資料列裡 | 既有主機裡有誰：每個成員都屬於這台節點時才會使用它。有成員缺少 `id`，或成員數與 `member-count` 不同，就不使用這個主機 | `initiator`、`id` 與 `member-count` 有記載（Table 61 與 66）；`initiators` 沒有 |
| `object-name` | `host`、`host-group` | 由資料列自己的類型決定：群組絕不會被當成主機傳回 | 見上方 |
| `name` | `host` | 主機名稱，先完全比對，再不分大小寫比對（儲存伺服器的唯一性檢查不分大小寫） | 已記載（Table 61） |
| `host-name` | `host-view` | 該 basetype 中的主機名稱 | 備援 |
| `durable-id` | `host` | 從樹的兩個分支走到同一台主機時，算作一台 | 已記載 |
| `serial-number` | `host` | 同上，在 `durable-id` 不存在時使用 | 已記載 |
| （任何值） | `host` 以及其下的一切 | 這個節點的 IQN 或 WWPN 是否已經是成員：主機底下的每個值都會比對，因為 initiator 資料列的結構還不確定 | — |

### `show ports`

| 欄位 | 指令／basetype | 用途 | 狀態 |
|---|---|---|---|
| `port` | `show ports`／`port` | 連接埠的資料列 | 已記載 |
| `media` | `port` | `iSCSI` 或 `FC(P)`／`FC(L)`／`FC(-)` | 已記載 |
| `port-type` | `port` | `iSCSI` 或 `FC`；與 `media` 一起讀 | 已記載 |
| `target-id` | `port` | iSCSI target 的 IQN | 已記載 |
| `iqn` | `port` | `target-id` 不存在或為空時的 IQN | 備援 |
| `port-details` | `port` | 內嵌的 `iscsi-port` 物件，位址就在這裡（登記簿第 8 項） | 已記載 |
| `ip-address` | `port`、`iscsi-port` | iSCSI portal 位址；`0.0.0.0`、`::` 以及任何不是位址的值都會跳過 | 在 `iscsi-port` 中已記載 |
| `primary-ip-address` | `port`、`iscsi-port` | `ip-address` 不存在時的位址 | 備援 |
| `status` | `port` | `Not Present`、`Disconnected` 或 `Error` 時不使用該連接埠 | 已記載 |
| `status-numeric` | `port` | 與 `status` 一起讀：2 Error、3 Not Present、6 Disconnected 代表不可用，任一個欄位這麼說就算 | 已記載 |
| `health-numeric` | `port` | 與 `health` 一起讀：2 Fault 代表不可用 | 已記載 |
| `health` | `port` | `Fault` 時不使用該連接埠 | 已記載 |

`show initiators`（`initiator` 底下的資料列）在用戶端中有實作，但外掛沒有呼叫它。

---

## 程式讀取的欄位名稱：HPE Nimble／Alletra 5000/6000

`hpenimble` 外掛（`HPE/Nimble/API.pm`、`HPENimblePlugin.pm`）讀取的是 NimbleOS REST v1 物件。**每一列都沒有在儲存伺服器上驗證過（NOT VERIFIED）。**「有文件」指這個欄位出現在 HPE 的 NimbleOS REST API Reference 中，也就是 Python SDK 物件文件所轉載的內容（規格第 13 章）；「SDK 測試」指 HPE 自己的 SDK 測試有用到它。這裡沒有任何一個欄位是從儲存伺服器讀出來的。程式讀了某個欄位而這張表沒有列出時，`t/16-docs.t` 會失敗。

### 每個請求：外層結構

| 欄位 | 物件 | 用途 | 狀態 |
|---|---|---|---|
| `data` | 每個回應 | 物件本身，或 `/detail` 清單的各列 | 有文件 |
| `totalRows` | 清單 | 分頁：讀到這麼多列為止；中途停止、或讀取期間總數改變的清單一律拒絕使用 | 有文件 |
| `startRow` | （送出） | 下一頁的第一列 | 有文件 |
| `messages` | 錯誤回應 | `{code, text, arguments}` 的清單；判斷依據是 **code**，絕不看文字（規則 30） | 有文件 |
| `code` | `messages[]` | `SM_eexist`、`SM_enoent`、`SM_ealready`、`SM_vol_has_connections` 等，以代碼比對 | 有文件；完整清單沒有 |
| `text`、`arguments` | `messages[]` | 只顯示給管理者看 | 有文件 |
| `session_token` | `tokens`（登入） | 之後每個請求的 `X-Auth-Token` | 有文件 |
| `job`（202 回應）、`object_id`、`state`、`result`、`response` | `jobs` | 非同步請求：輪詢到 `state` 為 `done`，只有 `result` 為 `succeeded` 才算成功；`object_id` 指出建立的物件 | 有文件 |

### 群組、pool、資料夾、效能原則

| 欄位 | 物件 | 用途 | 狀態 |
|---|---|---|---|
| `group_target_enabled`、`group_target_name` | `groups` | iSCSI 需要 Group Scoped Target；沒有時 `activate_storage` 拒絕，而且絕不修改這個設定 | 有文件 |
| `default_iscsi_target_scope` | `groups` | 與群組設定一起記錄 | 有文件 |
| `iscsi_enabled`、`fc_enabled` | `groups` | 群組回報為停用的通訊協定會被拒絕 | 有文件 |
| `unique_name_enabled` | `groups` | 為 true 時拒絕：群組會改寫新磁碟區的名稱 | 有文件 |
| `autoclean_unmanaged_snapshots_enabled`、`group_snapshot_ttl` | `groups` | `expiry_after` 被拒絕時，寫在警告中 | 有文件 |
| `version_current` | `groups` | 每個儲存區記錄一次，從不依此分支 | 有文件 |
| `name` | 每個物件 | 依名稱查詢，每一列都精確比對（不單獨信任 `?name=` 篩選） | 有文件 |
| `capacity`、`usage`、`free_space` | `pools` | `pvesm status` 的總量、已用、可用，取自同一列 pool | 有文件 |
| `usage_valid` | `pools` | 為 false 時不回報容量數字，該次輪詢失敗，而不是顯示錯的數字 | 有文件 |
| `pool_id` | `folders` | `nimble-folder` 必須是 `nimble-pool` 裡的資料夾；資料夾名稱只在同一個 pool 內唯一 | 有文件 |

### 磁碟區、快照、複製

| 欄位 | 物件 | 用途 | 狀態 |
|---|---|---|---|
| `size` | `volumes` | 磁碟區大小，單位 MiB | 有文件 |
| `vol_usage_mapped_bytes`、`total_usage_bytes` | `volumes` | 已用空間，取第一個存在的 | 有文件 |
| `serial_number` | `volumes` | multipath 的 WWID：`2` 加序號（13.6.1） | 有文件；`2` 開頭未驗證 |
| `online` | `volumes` | 刪除或還原前是否要先離線 | 有文件 |
| `num_connections` | `volumes` | 離線前必須為 0；沒有這個欄位代表「無法判斷」，一律拒絕 | 有文件 |
| `num_snaps` | `volumes` | 快照清單為空時拿來核對；列出範本標記時，為 0 的磁碟區略過 | 有文件 |
| `iscsi_target_scope` | `volumes` | iSCSI 對應前必須是 `group`；建立時送出 `group` | 有文件 |
| `access_control_records` | `volumes` | ACR 清單為空時拿來核對 | 有文件 |
| `creation_time` | `volumes`、`snapshots` | 「只能倒回最新快照」規則的先後順序 | 有文件 |
| `volcoll_id`、`volcoll_name` | `volumes` | 屬於 volume collection 的磁碟區不倒回 | 有文件 |
| `online_snaps` | `volumes` | 有線上快照的磁碟區不倒回 | 有文件 |
| `base_snap_name`、`parent_vol_name` | `volumes` | 由本儲存區範本標記建立的複製，列為連結複製 | 有文件 |
| `perfpolicy_id`、`folder_id` | （送出） | 建立時依 `nimble-perfpolicy`、`nimble-folder` 送出 | 有文件 |
| `vol_id`、`vol_name` | `snapshots` | 快照清單依磁碟區篩選，並逐列確認屬於該磁碟區 | 有文件；清單必須指定磁碟區出自 SDK 測試 |

### Initiator group、存取控制紀錄、資料路徑

| 欄位 | 物件 | 用途 | 狀態 |
|---|---|---|---|
| `access_protocol` | `initiator_groups` | 必須與 `hpe-protocol` 相符 | 有文件 |
| `iscsi_initiators`、`fc_initiators` | `initiator_groups` | 成員，與本節點的比對 | 有文件 |
| `iqn` | `iscsi_initiators[]` | iSCSI 成員，不分大小寫比對 | 有文件 |
| `wwpn` | `fc_initiators[]` | FC 成員，忽略分隔符號與大小寫比對 | 有文件 |
| `initiator_group_id`、`initiator_group_name` | `access_control_records` | 這筆紀錄授權給哪個 igroup；兩者皆無的紀錄授權給所有 initiator | 有文件 |
| `lun` | `access_control_records` | 讀取回報，從不送出 | 有文件 |
| `apply_to` | `access_control_records` | 送出 `volume`；讀回用於回報 | 有文件 |
| `snap_id` | `access_control_records` | 快照的紀錄不算磁碟區對應 | 有文件 |
| `role` | `network_configs` | 只讀 `active` 的設定 | 有文件 |
| `subnet_list`、`label`、`type`、`allow_iscsi` | `network_configs` | 哪些子網路承載 iSCSI；`nimble-subnet` 指定的是 `label` | 有文件 |
| `array_list`、`nic_list`、`data_ip`、`subnet_label` | `network_configs` | iSCSI portal | 有文件 |

## 第一位測試者可以怎麼幫忙

**兩個系列都適用的最短路徑：**`pve-hpe-api-probe`，說明在 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 的步驟 0。一個指令、唯讀、機密也替您移除了；把它寫出的壓縮檔傳回來即可。下面的指令是同一份擷取的手動做法，供無法安裝任何東西時使用。

**在 Nimble Storage 或 Alletra 5000/6000 群組上：**[FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) Nimble 部分的步驟 N0 就是唯讀擷取，走的是外掛使用的同一個 REST 介面。不必安裝任何東西，它就能回答登記簿第 N1（從既有紀錄）、N3、N11、N14、N15、N18、N24、N28 項，以及 N7、N16 的一部分。本節其餘內容是關於 MSA 的。

本專案的 Phase 6 是用真正的 MSA 輸出取代測試用的 fixture。這需要**任何一台 MSA 2060、2062 或 2070 上一個 `monitor` 角色的帳號**：經銷商的展示機、客戶的儲存伺服器、HPE 售前的實驗室都可以。下面沒有任何一步會改變儲存伺服器上的東西。

擷取走的是外掛使用的同一個 HTTPS 介面，所以得到的回應就是外掛會讀到的內容。在任何一台連得到管理連接埠的 Linux 機器上：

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

curl -sk -H "sessionKey: $KEY" "$MSA/api/exit"     # 結束 session
```

最後一行很重要：儲存伺服器的 session 數量有限，沒有結束的 session 會一直留到逾時。`show sessions` 需要 `standard` 角色；用 `monitor` 帳號時，那個檔案裡會是一次拒絕，這也有用（可以看到拒絕時的 `return-code`）。

如果可以，也請在一台看得到該儲存伺服器 LUN 的 Linux 主機上執行：

```bash
multipath -ll
/lib/udev/scsi_id -g -u /dev/sdX          # MSA 的其中一個 sd 裝置
sg_inq /dev/sdX | head -8
```

這些直接回答登記簿第 1、2 項，而 JSON 可以回答第 4、6、8、9、10、12、13、14 項。

分享之前，請把您認為不宜公開的內容（系統名稱、聯絡人、位置、IP 位址、序號）**換成一致的替代字串，而不是刪掉欄位**：本專案需要的是欄位名稱和回應的結構，不是值。請保留一個磁碟區的 `wwn` 與對應的 `scsi_id` 那一行不變（或以相同方式替換），這樣才能核對 WWID 的規則。請透過 [GitHub](https://github.com/jasoncheng7115/jt-pve-storage-hpe/issues) 的 issue 傳送這些檔案，並附上 `show versions` 中的機型與韌體版本。

這些回應會放進 `t/fixtures/msa/`，每個剖析器都會對它們測試，上面的每一項會連同觀察到的韌體版本一起移出這份登記簿。

---

## 人工測試矩陣

給第一次在 MSA 上執行時使用。[FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 是逐步的版本。每個結果都請記錄機型、韌體、通訊協定與外掛版本。**下面沒有任何一項執行過。**

| # | 測試 | 通過條件 | 結果 |
|---|---|---|---|
| 1 | 在每個節點上安裝 | 其他儲存區的 `pvesm status` 不變 | 未執行 |
| 2 | `pvesm add hpemsa` | 儲存區為 active；主機物件以 `pve-<cluster>-<node>` 建立 | 未執行 |
| 3 | 容量 | 與 MSA 網頁介面相差 1% 以內 | 未執行 |
| 4 | 連不到儲存伺服器 | 儲存區在 `hpe-status-timeout` 內變成 inactive；其他儲存區不受影響 | 未執行 |
| 5 | 建立磁碟 | 儲存伺服器上有磁碟區；節點上有 multipath 裝置，每條路徑都在 | 未執行 |
| 6 | 寫入再讀回 | 透過 `/dev/mapper` 用 `dd` 寫入與讀出，雜湊相符 | 未執行 |
| 7 | 擴充磁碟 | 客體看到新的大小；磁碟區只增加差額，沒有增加兩次 | 未執行 |
| 8 | 快照、倒回、刪除快照 | 資料回到快照時的狀態；儲存伺服器上的快照已刪除 | 未執行 |
| 9 | 範本與連結複製 | 複製在幾秒內完成；連結複製存在時範本無法刪除 | 未執行 |
| 10 | 在 MSA-DP+ pool 上建立 EFI 磁碟、TPM 狀態、cloud-init | 每個都以 8 GiB 建立，作業紀錄中有寫明 | 未執行 |
| 11 | 刪除磁碟 | 磁碟區已刪除；任何節點上都沒有殘留裝置、map 或 sd 路徑 | 未執行 |
| 12 | 即時遷移 | I/O 沒有中斷；磁碟區已對應到目標節點 | 未執行 |
| 13 | 拔掉一條路徑 | I/O 持續；該路徑顯示失敗，之後恢復 | 未執行 |
| 14 | 節點重新開機 | 裝置不需介入就會重新出現 | 未執行 |
| 15 | `vzdump --mode snapshot` 與還原 | 兩者都成功；儲存伺服器上沒有殘留暫時物件 | 未執行 |
| 16 | 沒有授權時建立第 65 個快照 | 第 65 個被拒絕，訊息提到授權 | 未執行 |
| 17 | iSCSI 與 Fibre Channel 都測 | 兩者各跑一次第 2 到 15 項 | 未執行 |

給第一次在 Nimble Storage 或 Alletra 5000/6000 群組上執行時使用（步驟在 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md)）。**下面沒有任何一項執行過。**

| # | 測試 | 通過條件 | 結果 |
|---|---|---|---|
| N1 | `pvesm add hpenimble` | 儲存區為 active；initiator group `pve-<cluster>-<node>` 帶著這台節點的 initiator；iSCSI 的話，有連到 `group_target_name` 的 session | 未執行 |
| N2 | 容量 | 與 GUI 中的 pool 相差 1% 以內 | 未執行 |
| N3 | 連不到群組 | 儲存區在 `hpe-status-timeout` 內變成 inactive；其他儲存區不受影響 | 未執行 |
| N4 | 建立兩顆磁碟 | 兩個磁碟區的 LUN 不同；各有一個 multipath 裝置，每條路徑都在 | 未執行 |
| N5 | 寫入再讀回 | 透過 `/dev/mapper` 用 `dd` 寫入與讀出，雜湊相符 | 未執行 |
| N6 | 刪除磁碟 | 解除對應後 30 秒內磁碟區已刪除；沒有殘留裝置、map 或 sd 路徑 | 未執行 |
| N7 | 大小單位、EFI 磁碟 | 4 MiB 的磁碟區在節點上是 4194304 bytes；EFI 磁碟建立成功 | 未執行 |
| N8 | 擴充磁碟 | 客體看到新的大小 | 未執行 |
| N9 | 快照 | 快照離線、`expiry_after` 為 0、沒有警告 | 未執行 |
| N10 | 倒回 | 資料回到快照時的狀態；之後磁碟區在線上；記錄較新快照的下落 | 未執行 |
| N11 | 範本與連結複製 | 複製在幾秒內完成；沒有繼承來的存取控制紀錄；連結複製存在時範本無法刪除 | 未執行 |
| N12 | `vzdump --mode snapshot` 與還原 | 兩者都成功；沒有殘留暫時複製 | 未執行 |
| N13 | 即時遷移 | I/O 沒有中斷；有指向兩台節點 initiator group 的紀錄 | 未執行 |
| N14 | 控制器切換 | I/O 恢復；記錄所有路徑中斷的時間 | 未執行 |
| N15 | 一整天的 session | 外掛的 session 數持平 | 未執行 |
| N16 | iSCSI 與 Fibre Channel 都測 | 兩者各跑一次 N1 到 N14 | 未執行 |

## 1.0.0 之前

1.0.0 是實機驗證的版本。它需要：在 MSA 2070（或 2060）上以 FC 與 iSCSI 各跑完上面的完整矩陣；登記簿中的每一項都有答案；在同一個節點上驗證過與 jt-pve-storage-dellemc 共存；以及這些文件中的每個 NOT VERIFIED 都仍然屬實，或已經移除。

對 `hpenimble` 來說，實機驗證的意思相同：在 Nimble Storage 或 Alletra 5000/6000 群組上以 FC 與 iSCSI 各跑完它的矩陣，而它的登記簿中每一項都有答案。
