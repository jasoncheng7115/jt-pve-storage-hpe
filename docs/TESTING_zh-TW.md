# 測試與實機驗證狀態

English：[TESTING.md](TESTING.md)

**這個外掛沒有在任何一台 HPE MSA 上執行過。**MSA 沒有模擬器（HPE 社群的官方答覆，2021 年），本專案也還沒有可用的 MSA。外掛送給儲存伺服器的每個指令、從回應中讀取的每個欄位，都是依照 HPE 的文件寫的：

- *HPE MSA 2070/2072 CLI Reference Guide*，ED4，2026 年 9 月
- *HPE MSA 1060/2060/2062 CLI Reference Guide*，ED5，2023 年 9 月
- *HPE MSA 2070/2072 Storage Management Guide*，ED1

下面的每個指令與欄位名稱，在真正的 MSA 回應之前都是 **NOT VERIFIED**；要等到答案連同機型與韌體版本一起記錄在這份文件裡，才會從這裡移除。

這份文件就是「尚未驗證事項」的登記簿。如果您手上有 MSA，即使只有唯讀帳號，照下面「第一位測試者可以怎麼幫忙」一節去做，就是對本專案最有幫助的事。

---

## 這些預期從哪裡來

HPE MSA 與 Dell PowerVault ME4／ME5 使用同一系列的控制器韌體，以及同一套 CLI-over-HTTPS 管理 API。這個外掛是從 [jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) 的 PowerVault ME 系列移植過來的，而那段程式已經在一台 Dell **ME4024**（韌體 `GT280R011-01`，Fibre Channel）上完整跑過。開發規格第 3 章逐一比對了 MSA 2070 手冊與那段程式，指令、欄位與文法都相同。

所以本專案的證據分成三個等級，三者不是同一件事：

| 等級 | 意義 | 例子 |
|---|---|---|
| HPE 手冊上讀到 | MSA 2070 手冊有記載 | `create volume` 必須帶 `pool`；`expand volume size` 是增加量 |
| 在 Dell ME4024 上觀察到 | 相關專案在同一系列的實機上看過 | `show host-groups` 與 `show maps` 的回應是樹狀結構；`-10389` 代表「主機名稱已被使用」 |
| 在 MSA 上觀察到 | — | **目前沒有** |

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

---

## 不需要實機就能跑的部分

```bash
make test            # 語法檢查＋單元測試＋multipath flush 防護
make unit            # prove -Ilib t/*.t，狀態寫在 .test-state/
make unit-nopve      # 在沒有 Proxmox VE 的機器上，照 CI 的方式跑
make release-check   # 以上全部，再加上版本一致性檢查
```

在 Proxmox VE 節點上，`make unit` 大約執行 7,200 個測試（0.8.0 是 7,208 個；執行結果會印出確切數字，`make release-check` 會拿文件網站上的數字和它比對）。沒有一個需要儲存伺服器或裝置。會載入 `PVE::Storage::Plugin` 的測試，在沒有 Proxmox VE 的機器上會自行跳過；`make unit-nopve` 就是照這種方式跑，和 CI 相同。

| 檔案 | 保護的是什麼 |
|---|---|
| `t/00-packaging.t` | `debian/postrm` 與 `make uninstall` 絕不會碰到 jt-pve-storage-dellemc 的檔案或狀態目錄 |
| `t/01-naming.t` | 名稱的往返轉換與擁有權閘門 |
| `t/02-rest.t` | 傳輸層的重試策略、session、嚴格的登出，以及會改變狀態的指令只送一次 |
| `t/03-multipath.t` | 不碰核心的 multipath 輔助函式；廠商閘門要求 vendor **與** product 都符合 |
| `t/04-fc.t`、`t/05-state.t` | WWPN 處理；WWID 追蹤與健康狀態，寫在暫存目錄 |
| `t/06-blockbase.t` | 操作順序：先解除對應再刪除，以及對應失敗之後的清理（刪除前先清掉快照，由 `t/10` 與 `t/19` 測試） |
| `t/09-msa-api.t` | MSA 用戶端送出的每個請求的結構，對一個假的 user agent |
| `t/10-msa-plugin.t` | 外掛，一次一個方法 |
| `t/11-imports.t` | Perl 不會替您檢查的原始碼規則、中文文件的全形標點，以及沒有任何測試載入已安裝的 dellemc 模組 |
| `t/12-adverse.t` | 一個故意出錯的真實 HTTP 伺服器：接受連線卻不回應、回應到一半中斷、回應 200 卻是 HTML。每種情況都要快速失敗、指出是哪個儲存區、絕不卡住 |
| `t/13-hostile.t` | 損壞的狀態檔、不屬於這個儲存區的物件、帶有路徑穿越或 shell 特殊字元的 storage id、十六路同時配置 |
| `t/14-parsing.t` | 每個剖析器遇到缺少、改名、型別錯誤的欄位。欄位名稱錯了必須安全地失敗，而不是照著做 |
| `t/15-pve-contract.t` | 讀取已安裝的 `PVE::Storage::Plugin`，而不是憑記憶；把本外掛和每個已安裝的第三方外掛一起註冊 |
| `t/16-docs.t` | 文件與程式的落差，包括下面的欄位表 |
| `t/17-coexistence.t` | 不得與 jt-pve-storage-dellemc 衝突的選項名稱、狀態目錄與節點路徑 |
| `t/18-fake-msa.t` | 真正的用戶端透過 HTTPS 對假 MSA 執行，並證明假 MSA **會拒絕**這個系列以前犯過的錯 |
| `t/19-msa-lifecycle.t` | 一台 VM 的完整生命週期：建立、對應、快照、倒回、範本、連結複製、擴充、刪除，對假 MSA 執行 |
| `t/20-msa-limits.t` | MSA 自己的限制：MSA-DP+ 最小容量、快照授權、1024 個磁碟區、快照保留、24 bytes 的名稱 |

這些測試無法告訴您的是：MSA 是否接受照寫的指令、欄位名稱是不是它實際送出的那些、裝置是否真的會出現在節點上。只有 MSA 能回答，而目前還沒有任何一台回答過。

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

---

## NOT VERIFIED 登記簿

每一項都寫明在 MSA 回答之前程式怎麼做，而那個做法一律選擇安全地失敗，而不是照猜測行動。

| # | 問題 | 為什麼重要 | 在那之前 | 怎麼回答 |
|---|---|---|---|---|
| 1 | MSA 2070／2072 送出的 SCSI vendor 與 product 字串 | 廠商閘門與 multipath drop-in 都依賴它。multipath-tools 0.11 內建的是 `product "MSA [12]0[4567]0 (SAN\|SAS\|FC\|iSCSI)"`，比對不到 2072 或 2062 | 閘門要求 vendor 是 `HP`／`HPE`，**而且** product 以 `MSA 1060/2060/2062/2070/2072` 開頭；drop-in `/etc/multipath/conf.d/hpemsa.conf` 列的是同樣的機型 | `sg_inq /dev/sdX`；`multipathd show config` |
| 2 | multipath 的 WWID 是 `3` 加上磁碟區的 `wwn` | 規則錯了，就會等一個永遠找不到的裝置 | 沿用相關專案 ME 用戶端的規則；在 ME4024 上，WWID 與 `multipath -ll` 相符 | 拿 `/lib/udev/scsi_id -g -u /dev/sdX` 和 `show volumes` 比對 |
| 3 | 回傳碼 | 預期中的拒絕是用回傳碼辨識，絕不讀文字 | 只用到 `-10389`（主機名稱已被使用），來自 ME4024。如果 MSA 的數字不同，建立已存在的主機會明確失敗；絕不會對應到錯誤的主機 | 任何一次拒絕的回傳碼；*Event Descriptions Reference Guide* |
| 3a | 警告範圍 `-1000` 到 `-1999` | HPE 手冊對 `return-code` 有三種說法 | 警告範圍的碼只有在 `response-type` 也是 Warning、Info 或 Success 時才算成功；Error 或沒有 `response-type` 一律算失敗 | 任何一個帶警告完成的指令 |
| 4 | 快照是否算在每台 1024 個磁碟區的上限裡 | 如果算，大型叢集會更早碰到上限 | 加總各 pool 的 `volumes` 欄位，到 90% 時寫一筆警告 | 比對 `show pools` 與 `show volumes`、`show snapshots` 的數量 |
| 5 | 在 MSA-DP+ pool 上，小於 8 GiB 的磁碟區會被拒絕還是拉高 | PVE 的 EFI 磁碟（540672 bytes）、TPM 狀態與 cloud-init 磁碟（4 MiB）都小於它 | 外掛自己先拉高到 8 GiB；無法判斷 pool 是不是 DP+ 時也套用 8 GiB | 手動在 DP+ pool 建立一個 4 MiB 的磁碟區 |
| 5a | `show disk-groups pool <pool>` 中的 `raidtype-numeric` 2／`raidtype` `MSA-DP+` | DP+ 的判斷 | 任一個值符合就算；指名其他 pool 的資料列會被丟掉 | `show disk-groups pool <pool>` |
| 6 | session 上限、達到上限時的回應，以及 `/api/exit` 是否真的結束 session | 相關專案的客戶在 ME4024 上約 190 個時碰到上限 | 用戶端登出時帶 `sessionKey`，並且最多每 15 分鐘重新登入一次 | 前後各執行一次 `show sessions`（需要 `standard` 角色） |
| 7 | `create host` 的 FC initiator 格式：不帶分隔符號的 WWPN | ME4024 接受這種格式 | 不帶分隔符號，以逗號分隔 | 在測試主機上執行 `create host` |
| 8 | iSCSI 位址在 `port-details`（內嵌的 `iscsi-port` basetype）裡，而不是在連接埠那一列 | 沒有它，就沒有 portal 可以登入 | 兩處都讀，先讀連接埠那一列；IPv6 位址加中括號 | 在 iSCSI 的 MSA 上執行 `show ports detail` |
| 9 | 授權欄位 `in-use-snapshots`、`max-snapshots`、`base-max-snapshots`，以及沒有授權時 `max-snapshots` 是否為 0 | 快照上限的訊息 | 只有儲存伺服器自己的數字顯示已達上限時，訊息才會提到授權；`max-snapshots` 為 0 時改用 `base-max-snapshots` | 有授權與沒有授權時各執行一次 `show license` |
| 10 | `show snapshots` 資料列的 `object-name` | `MSA::API::snapshot_parent` 遇到有 `object-name` 但值不是 `snapshots` 的資料列會忽略它，以免把 `show volumes` 的資料列（其 `volume-parent` 是序號）當成快照來讀。HPE 只用範例說明 `object-name`，而範例中它和 basetype 並不相同（basetype `port`，`object-name` `ports`）。如果 MSA 回答的是 `snapshot`，每個快照都會被忽略：快照列不出來，刪除快照會被拒絕。這是安全的失敗，但快照功能會無法使用 | `snapshots` | 在有一個快照時執行 `show snapshots` |
| 11 | `show volumes details <name>` 能用名稱找到快照 | 刪除快照之前的存在檢查，以及等待新的連結複製出現，都用到它 | 2070 手冊把 `snapshot` 列為磁碟區的一種類型 | `show volumes details <快照名稱>` |
| 12 | 不屬於任何主機群組的主機在 `show host-groups` 中如何呈現 | 單節點安裝的主機不會在任何群組裡 | 在任何深度收集 `object-name` 為 `host` 的資料列；如果讀不回主機，就依名稱把 initiator 加進去，並在日誌中請使用者回報韌體版本 | 有一台未分組主機時執行 `show host-groups` |
| 13 | 沒有任何對應的磁碟區，`show maps <volume>` 回應什麼 | 解除對應的流程會問它。HPE：不帶參數時「沒有對應的磁碟區不會顯示」，而 `not-mapped` 的資料列只有加上 `all` 才會出現 | 空的回應，或只有佔位列，都視為「沒有對應」 | `show maps <未對應的磁碟區>` |
| 14 | 容量以 512-byte 區塊放在 `total-size-numeric`／`total-avail-numeric` | `pvesm status` | 先讀 `-numeric` 欄位；只有它不存在時才剖析格式化字串（`1996.7GB`，十進位單位） | `show pools`，和網頁介面比對 |
| 15 | `create volume ... snapshot-retention-priority never-delete ... usage-type virtualization` | 每個磁碟區建立時都帶這兩個參數 | 照手冊的參數順序 | 第一次 `pvesm alloc` |
| 16 | `rollback volume prompt yes snapshot <snap> <volume>`，以及作為連結複製的快照可寫入、可對應 | 倒回與連結複製 | 照手冊的記載 | `qm rollback`；從範本執行 `qm clone` |
| 17 | 名稱：2070 的快照 24 bytes（2060 是 32），磁碟區 32 bytes；磁碟區名稱能否含點號 | 外掛產生的每個名稱都在 24 bytes 以內，所以 storage id 會被截成 6 個字元 | 從不產生點號 | 第一次配置與快照 |
| 18 | `pattern` 比對的是「包含」該字串的名稱 | 列出的結果不能把別的儲存區的磁碟區當成自己的 | 每份清單都會在本地再核對一次 | `show volumes pattern <前置字串>*` |
| 19 | session 被拒絕或過期時的訊息文字，跟著帳號的語系 | 用戶端在 `response` 文字說 session 無效時會重新登入，而這個比對是英文 | 用戶端也會自行每 15 分鐘重新登入一次；在這一項有答案之前，外掛使用的帳號語系請維持英文 | 把帳號的逾時設短，讓 session 過期 |
| 20 | `show maps` 中的存取值 | 佔位列是用 `access-numeric 0` 辨識的 | HPE 記載 0 not-mapped、1 no-access、2 read-only、3 read-write。相關專案在 ME4024 上記錄的 `1` 是 read-only；操作人員手動建立的 `no-access` 對應會被當成對應 | 以 read-write 對應之後執行 `show maps` |
| 21 | MSA 2060、2062 與 1060 | 預期可以運作；它們的手冊（ED5）指令相同 | 沒有任何機型被另外處理 | 其中任何一台 |

**SAS 沒有實作**，這和「未驗證」不是同一件事：`hpe-protocol` 只接受 `iscsi` 與 `fc`，所以根本無法設定成 SAS。CLI 那一側不需要改，但主機那一側（initiator 識別碼、探索）必須另外寫，而在有儲存伺服器可以核對之前，不應該為它寫任何東西。

### 如果 `pvesm status` 說讀不到可用的容量數字

這個訊息來自 `get_managed_capacity`：沒有任何一列 pool 帶有它認得的容量欄位（第 14 項）。請在儲存伺服器上執行 `show pools`，拿欄位名稱和下表中 pools 的部分比對。請回報儲存伺服器送出的內容：那表示本專案有一個欄位名稱寫錯了。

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

## 1.0.0 之前

1.0.0 是實機驗證的版本。它需要：在 MSA 2070（或 2060）上以 FC 與 iSCSI 各跑完上面的完整矩陣；登記簿中的每一項都有答案；在同一個節點上驗證過與 jt-pve-storage-dellemc 共存；以及這些文件中的每個 NOT VERIFIED 都仍然屬實，或已經移除。
