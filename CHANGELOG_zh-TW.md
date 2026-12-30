# 變更紀錄

本專案所有值得記錄的變更都寫在這裡。
English version: [CHANGELOG.md](CHANGELOG.md)

版本規則：小版號逐次遞增，到 .99 才進位到次版號：0.1.0、0.1.1、……、0.1.99，然後 0.2.0。所有 0.x 版本都屬於預先發行版；1.0.0 的門檻是實機測試通過。

## [0.9.3~beta1] - 2026-12-30

來自第一份 MSA 實機回報：一台 2070 FC，在使用這個外掛之前就已經有主機物件與一個磁碟區。它回答了登入，並拒絕了 `create host`。目前還沒有在 MSA 上建立過磁碟。

### 修正
- `hpemsa`：節點的 initiator 如果已經屬於儲存伺服器上的某個主機物件，就無法新增儲存區（`create host ... (return code -10388)`），而已經在使用中的儲存伺服器本來就是這種狀態。現在，在 `per-node` 模式下，只含這台節點 initiator 的主機會直接拿來使用：不改名、不加入或移除 initiator，也不動它既有的對應。這台節點目前斷線的 FC 連接埠也算是它自己的。每台節點都會公布自己是哪個主機，所以新磁碟仍然會對應到每一台節點。
- 主機同時含有別人的 initiator、initiator 分散在好幾個主機、成員無法完全讀出，以及 `shared` 模式，都會拒絕，並寫出主機名稱與處理方式。訊息原本建議移除那個主機物件，但這會讓使用它的伺服器立刻看不到磁碟區；現在改為提醒不要這麼做。
- 這種拒絕改以回傳碼辨識。原本是比對英文字樣，而那台儲存伺服器用帳號設定的語言（繁體中文）回答，所以說明從來沒有出現。
- 有磁碟區直接對應到這台節點的某個 initiator 時，它使用的 LUN 不會再配發給新磁碟。
- `msa-volume-group` 的說明寫著群組必須已經存在，但 HPE 的手冊寫明儲存伺服器會建立它。說明現在也寫明它不是磁碟群組（`dgA01`），第一位測試者填的就是磁碟群組。

### 文件
- CONFIGURATION 原本寫著磁碟區會透過既有的主機群組來對應，實際上是對應到主機。
- 外掛專用的儲存伺服器帳號請維持英文：逾時的 session 目前仍靠英文字樣辨識。

## [0.9.2~beta1] - 2026-12-10

### 新增
- `pve-hpe-api-probe`：給第一位測試者的唯讀擷取工具，兩個系列都適用：`pve-hpe-api-probe --family msa|nimble --portal ADDR --username USER`。一個指令就做完 FIRST_RUN 步驟 0／N0 的擷取，並多記錄 curl 做不到的兩樣：外掛自己的用戶端怎麼解讀這些回答（`plugin-view.json`），以及節點看到什麼（`host-view.json`）：HP、HPE 與 Nimble 裝置的 SCSI 廠商與型號字串、裝置閘門是否接受它們、它們的 WWID 對應到儲存伺服器上的哪個磁碟區，以及是否有 iSCSI 工作階段的名稱與儲存伺服器回報的 target 名稱一字不差。
  - 它無法改變儲存伺服器上的任何東西：它用的是外掛自己的用戶端，但改寫成讀取、登入與登出自己的工作階段以外，一律在送出前拒絕。`t/27-probe.t` 會呼叫它的每一個寫入方法來證明這點。
  - 密碼從終端機或 `--password-file` 讀取，絕不經由命令列。每個檔案裡的工作階段金鑰、token、密碼與 MSA 登入雜湊值都會被替換，最後再掃描一次，仍含有任何一項的檔案會被刪除。輸出寫到一個新目錄與一個 `.tar.gz`。
- `t/16` 檢查探測工具接受的每一個選項都寫在它的 `--help` 與兩種語言的 FIRST_RUN 裡；`t/17` 檢查 `bin/` 裡的每個指令都帶本專案的名稱，而且不是其他套件的檔案。

## [0.9.1~beta1] - 2026-12-10

### 新增
- 兩種 storage type 都接受 `target`，也就是 PVE 內建 iSCSI 儲存的屬性（列在選項中、絕不重複宣告：重複宣告會讓節點上所有儲存失效）。
  設為儲存伺服器的 iSCSI target 名稱後，PVE 9.3 不論從哪條路徑（SAN 頁面的抹除、新增共用 LVM、`pvesm add lvm --base`、
  磁碟 → LVM 與 LVM-Thin、Ceph OSD），都會拒絕抹除這個儲存區的 LUN，也拒絕在上面建立 volume group；SAN 頁面的「使用者」欄也會列出這個儲存區。
  `t/15` 直接執行 PVE 自己的檢查。
  - **等每台節點都升級到 0.9.1 以後再設定。** 舊版外掛會記錄 `unexpected property 'target'`，而且那台節點寫入 `storage.cfg` 時會把這個鍵丟掉。
  - 外掛在每台節點上每天比對一次這個值與儲存伺服器為 portal 回報的 target 名稱（不多發請求），缺少或錯誤時記錄完整的 `pvesm set` 指令。
    外掛絕不自己寫入設定。
  - FC 沒有 target 名稱，也沒有對應的做法；FC 儲存區設了 `target` 什麼也保護不了，外掛會提醒。

## [0.9.0~beta1] - 2026-12-09

### 新增
- 每一份文件（中英文）與網站都加入 `hpenimble` 的說明：FIRST_RUN 的 Nimble 唯讀擷取（步驟 N0）與步驟 N1–N16；
  TESTING 的 Nimble NOT VERIFIED 清單與 t/21–t/26 測試；TROUBLESHOOTING、NAMING_CONVENTIONS（範例由命名模組產生）、
  ARCHITECTURE、CONFIGURATION、QUICKSTART 與 RELEASE_TESTING。

### 變更
- Nimble 儲存區的 iSCSI 啟用只讀一次群組，不再讀兩次：查詢入口時沿用同一次啟用已經讀到的設定。
  `activate_storage` 在每台節點上大約每十秒執行一次。
- 兩個儲存區 ID 產生同一個磁碟區名稱前置字串時的拒絕訊息，會說明各系列怎麼處理標點符號（MSA 是 `_`，Nimble 是 `.`），
  不再只描述 MSA。

## [0.8.0~beta1] - 2026-12-09

### 新增
- **`hpenimble`：HPE Nimble Storage 與 HPE Alletra 5000／6000 的 storage type**（NimbleOS REST API），
  走 iSCSI 或 Fibre Channel。從未在 Nimble 上跑過。iSCSI 需要群組啟用 Group Scoped Target；沒有啟用時外掛拒絕啟用，
  也絕不修改群組設定。
  - 刪除與倒回：NimbleOS 只能對離線的磁碟區操作。外掛會移除所有對應、等儲存伺服器自己的連線數變成 0
    （讀不到就拒絕），再不帶 force 設為離線。刪除或還原被拒絕時，會設回上線並說明目前狀態。
  - 複製時不帶上來源的對應，建立後再檢查；仍有對應的複製會被刪掉，不會交出去。
  - 快照建立時設為永不過期，所以會自動刪除未受管快照的群組，不會刪掉 PVE 的快照。
  - 選項 `nimble-pool`、`nimble-folder`、`nimble-perfpolicy`、`nimble-subnet`；見 docs/CONFIGURATION_zh-TW.md。

### 變更
- 共用的 `hpe-*` 選項說明，對兩個系列都正確。
- postinst 的殘留裝置報告認得 Nimble 的 map，也不再把其他廠商故障的路徑算進上方的 HPE map。

### 修正
- 測試套件可能寫入叢集檔案系統 `/etc/pve/priv/storage`：路徑是寫死的，這一版的一個測試在被發現並移除之前，
  曾在那裡寫入一個主機檔。現在所有進入那個目錄的路徑都經過同一個函式，由測試套件重新導向；每個測試檔都設定這個導向，
  `t/11` 遇到寫死的路徑或沒有設定的測試就會失敗。

## [0.7.0~beta1] - 2026-12-09

第二個系列的基礎工作：HPE Nimble Storage 與 HPE Alletra 5000／6000（NimbleOS REST API）。
這一版沒有 Nimble 的 storage type；外掛能用之前，沒有任何東西會載入這些新模組。

### 新增
- `HPE::Nimble::API`：token 登入與登出；每個寫入請求只送一次（遇到 401 時重新登入、只重送一次）；
  依儲存伺服器自己的錯誤碼辨識拒絕；202 的 job 只有結果說成功才算成功；查詢會區分「不存在」與「問不到」。
- `HPE::Nimble::Naming`：Nimble 的名稱不能有底線，所以 `_` 寫成 `.`；編碼一對一，每個名稱只有一種解讀。
- `t/fake/nimble.py`：一個走 HTTPS 的假 Nimble，會拒絕 HPE REST API Reference 說儲存伺服器會拒絕的請求，以及用它驅動客戶端的測試。

### 變更
- 裝置閘門改為每個系列一組（vendor、product）配對。儲存區只認自己系列的配對；沒有指定系列的清理接受任一系列的完整配對，
  絕不接受一個系列的 vendor 配上另一個系列的 product。

### 修正
- 回應本體不是 JSON 時，訊息裡會出現 Perl 的檔名與行號。已回報 jt-pve-storage-dellemc（同一段程式）。

## [0.6.1~beta1] - 2026-12-09

### 修正
- 儲存伺服器只以數字回報為 Error（2）、Not Present（3）或 Disconnected（6），或 health 為
  Fault（2）的 iSCSI 連接埠，原本會被當成可用而交給登入流程：程式先讀文字欄位，再把數字當成文字比對。
  現在兩個欄位都會讀，任一個說不可用就算（HPE CLI Reference，port basetype）。

## [0.6.0~beta1] - 2026-12-09

### 修正
- **包含 RAM 的快照可能刪掉先前某個快照的 RAM 狀態。** 保存快照 RAM 狀態的磁碟區以快照名稱命名，
  而名稱會被截短以符合 24 bytes：storage id 為 6 個字元時，`before-upgrade` 與 `before-update`
  是同一個儲存伺服器磁碟區。配置時，外掛把已存在的磁碟區當成先前失敗留下的而刪除，倒回到第一個快照
  時，客體會從第二個快照的記憶體繼續執行。現在放不下的快照名稱會以剛好填滿空間的摘要取代，原樣的名稱
  不可能等於摘要；已存在的磁碟區只有在原樣名稱下才會回收，摘要名稱則會被拒絕，絕不刪除。這段程式來自
  jt-pve-storage-dellemc，已回報。
- `object-name` 是 `snapshot` 而不是 `snapshots` 的快照列，原本會被忽略。HPE 只用範例說明
  `object-name`，而它不一定等於 basetype；忽略這些列，PVE 就看不到任何快照。
- 快照被拒絕時，不再附上從儲存伺服器措辭推測的授權說明；以儲存伺服器自己的數字判斷的那一行（0.5.0）仍在。
- 「pool 沒有空間」的提示不再建議修改無法修改的 `msa-pool`；前置字串相撞的訊息除了標點，也會說明
  storage id 被縮短。

### 新增
- 文件：QUICKSTART、CONFIGURATION、TROUBLESHOOTING、FIRST_RUN、TESTING、RELEASE_TESTING、
  ARCHITECTURE 與 NAMING_CONVENTIONS，各有英文與繁體中文版。TESTING 列出程式從儲存伺服器讀取的每個欄位，
  以及哪些尚未驗證；FIRST_RUN 寫給第一位在真正 MSA 上執行的人。
- `t/16-docs.t`：每個選項兩種語言都有說明、沒有說明不存在的選項、兩種語言互相連結、欄位表兩種語言都完整、
  SAS 不會被說成只是尚未驗證、網站上每個連結都能解析。放回五個缺陷時，這個測試確實會失敗。
- 文件網站連結到每一份文件，並有 og:image（`docs/og-image.png`，由 `docs/scripts/gen_og_image.py` 產生）。

## [0.5.0~beta1] - 2026-12-09

### 新增
- **MSA-DP+ 的最小磁碟區。** HPE：「For an MSA-DP+ disk group, the minimum volume size is
  8GiB.」PVE 的 EFI 磁碟（540672 bytes）、TPM 狀態與 cloud-init 磁碟（4 MiB）都低於這個下限，
  而且都已經對齊 4 MiB 的單位，只檢查單位的話它們都會通過。外掛只在配置磁碟區時問
  `show disk-groups pool <pool>`，確認 pool 裡有沒有 MSA-DP+ disk group，結果記五分鐘；
  比下限小的磁碟區會拉高到 8 GiB，並在作業紀錄裡寫明。問不到儲存伺服器時照樣套用下限。
  HPE 沒有說太小的磁碟區是被拒絕還是被拉高；假 MSA 會拒絕。NOT VERIFIED。
- **快照授權。** 快照被拒絕時，外掛會問 `show license`，只有儲存伺服器自己統計的使用中快照數
  已經到達授權上限，訊息才會提到授權。絕不從拒絕訊息的文字推斷。NOT VERIFIED。
- **整台 1024 個磁碟區。** `status()` 把它原本就讀取的 `show pools` 中每個 pool 的 `volumes`
  加總，到 90% 時警告一次。輪詢不會多送任何指令。
- `create volume` 帶上 `usage-type virtualization`（資訊性質；2070 與 2060 手冊都有）。
- `t/20-msa-limits.t`：每一項限制都用真正的外掛、用戶端與 HTTPS 傳輸對假 MSA 測試。假 MSA 現在有
  RAID6 的 pool A 和 MSA-DP+ 的 pool B，會執行快照授權上限，也會回報各 pool 的磁碟區數量。
  放回五個缺陷時，這個測試確實會失敗。

### 修正
- 不經 `make unit`、直接用 `prove -Ilib t/` 執行測試時，會寫進節點自己的
  `/var/lib/pve-storage-hpe` 與 `/var/run/pve-storage-hpe`：`t/06-blockbase.t` 在那裡留下一筆
  已安裝的外掛會讀到的 WWID 紀錄。現在每個測試檔在載入任何東西之前，都會改用暫存目錄；
  沒有這麼做的測試檔會讓 `t/11-imports.t` 失敗。

## [0.4.0~beta1] - 2026-12-09

### 新增
- `hpemsa` 儲存外掛，移植自 jt-pve-storage-dellemc 的 PowerVault ME 外掛。**安裝這一版會註冊一個
  storage type。** 這些程式都還沒有在 HPE MSA 上跑過。
- 選項 `msa-pool`（必填，storage 建立後不能修改）、`msa-volume-group`、`msa-tier-affinity`、
  `msa-snapshot-retention`（預設 `never-delete`）與 `msa-lun-id-base`。
- `t/19-msa-lifecycle.t`：用真正的外掛、用戶端與 HTTPS 傳輸層，對假 MSA 跑完一台 VM 的一生
  （磁碟、快照、擴充、倒回、範本、連結複製、vzdump 讀取快照、對應、刪除）。把四個錯誤放回去時，
  測試確實失敗。
- `t/15-pve-contract.t` 把這個外掛和節點上安裝的所有第三方儲存外掛（包括 jt-pve-storage-dellemc
  的）註冊在一起，再建立 PVE 的 storage schema：選項名稱重複時，節點上所有的 storage 都會停擺。
- `t/10-msa-plugin.t`、`t/13-hostile.t`、`t/14-parsing.t`，從 dellemc 移植到這個系列。

### 與 PowerVault ME 外掛的差異
- PVE 快照在儲存伺服器上的名稱不含磁碟區名稱：MSA 2070 的快照名稱上限是 24 bytes。快照屬於哪個
  磁碟區，從儲存伺服器 `show snapshots` 的結果讀取，並用這個答案重新計算名稱核對之後，才會列出、
  隨磁碟區一起清除或刪除。管理者手動在 PVE 磁碟上建立的快照，不會列給 PVE，本外掛也不會刪除它。
- `volume-parent` 在 `show snapshots` 的資料列裡是父磁碟區的名稱，在 `show volumes` 的資料列裡
  卻是序號（HPE CLI Reference，兩個 basetype，同一個欄位名稱）。只會讀取前者；假 MSA 照 HPE
  文件的寫法回報兩者，讀錯一個測試就會失敗。
- multipath drop-in 只比對廠商 `HP`／`HPE` 與 MSA 1060、2060、2062、2070、2072 這幾個型號；
  multipath-tools 內建的規則比對不到 2062 與 2072。NOT VERIFIED：真正的 MSA 送出的字串。

### 修正（本版移植的測試找到的；jt-pve-storage-dellemc 有同樣的程式，已告知）
- **損毀的暫時複製紀錄可能在無人看管時釋放真正的磁碟。** 背景清理程式只要名稱以本 storage 的前置
  字串開頭、又含有複製中綴（這個系列是 `-t`）就接受，而每個 TPM 磁碟都符合，id 以 `t` 開頭的
  storage 上的每個磁碟也都符合。現在只依完整的結構認定暫時複製：磁碟區名稱、中綴、token。
- 同一台儲存伺服器上、使用同一個帳號的兩個 storage，在每個資料路徑呼叫上共用同一個 API 用戶端，
  也就共用了其中一個 storage 的密碼。
- 已對應到本節點的磁碟區，會被當成也已對應到其他每一個節點，其他節點因此一直拿不到對應，即時遷移
  就會抵達一個看不到磁碟的節點。
- 精確查詢被拒絕後，若備援列表回傳的不是磁碟區列表，就會被當成「磁碟區已不存在」，對一個還在
  儲存伺服器上的磁碟區回報刪除成功。
- 把本節點的 initiator 加入主機時，只要儲存伺服器的拒絕訊息含有「already」就當成完成；而
  initiator 屬於「另一台」主機時，拒絕訊息也可能這樣寫。現在會把主機讀回來確認。
- 直接對應到 initiator 的對應，解除時被送成 `<initiator>.*`，那是一台不存在的主機，因而被拒絕。
- 兩個配置作業競爭同一個名稱時，輸的一方會直接失敗，而不是改用下一個磁碟編號：MSA 的訊息是
  「already in use」。現在建立被拒絕後，會向儲存伺服器確認這個名稱是否已存在。
- `pve-msa1-0100-d0` 與 `pve-msa1-100-d00` 會被擁有權閘門當成 `vm-100-disk-0` 放行。
- IPv6 的 iSCSI 位址在第一個冒號處被切斷；`N/A` 之類的文字被當成位址；空的 `target-id` 會蓋掉
  旁邊有效的 `iqn`；含有十六進位字母的文字可能被組成 WWID；`1.2.3GB` 被當成容量解析。

### 變更
- Common：BlockBase 原本有三個地方直接解碼快照名稱，現在都改為透過一個可覆寫的方法
  `_decode_snapshot_row` 讀取快照資料列。預設行為不變。

## [0.3.0~beta1] - 2026-12-09

### 新增
- `HPE::MSA::API`：MSA 用戶端，移植自 jt-pve-storage-dellemc 的 PowerVault ME 用戶端，
  並逐一對照 HPE MSA 2070/2072 CLI Reference Guide 的指令。仍然沒有安裝儲存外掛，所以套件不會註冊
  任何 storage type。這些程式都還沒有在 MSA 上跑過。
- `HPE::MSA::Naming`。外掛產生的每一個名稱都在 24 bytes 以內，這是 MSA 2070 快照名稱的上限；
  連結複製是以快照的形式建立的，所以磁碟區名稱也受同樣的限制。快照名稱用磁碟區的一段雜湊鍵值，
  而不是整個磁碟區名稱；快照屬於哪個磁碟區，由儲存伺服器回報的 `volume-parent` 來證明。
- `t/fake/msa.py`：一個走 HTTPS 的假 MSA，會拒絕 HPE 手冊說儲存伺服器會拒絕的請求：沒帶 session key
  的登出、該寫 `<host>.*` 卻只寫主機名稱、手冊沒列出的 `type all`、超長的名稱、有子快照的刪除、
  沒有 `prompt yes` 的倒回。`t/18-fake-msa.t` 用真正的用戶端去跑它；把其中三個錯誤放回去時，
  測試確實失敗。

### 與 PowerVault ME 用戶端的差異
- 會改變儲存伺服器狀態的指令只送一次。MSA 的每個指令都是 HTTP GET，`create`、`delete`、`expand`
  也一樣，而傳輸層遇到 5xx 或逾時會重送 GET。`expand volume size` 帶的是要增加的量，回應遺失後
  重送，磁碟區就會被擴充兩次。
- HPE 手冊說回傳碼 -1000 到 -1999 代表「完成但有警告」。只有 `response-type` 也寫 Warning、Info
  或 Success 時才算成功；寫 Error 或沒有 `response-type` 都算失敗。
- `create volume` 一律帶 pool，這是 HPE 手冊規定的必填參數。
- `show volumes` 不送 `type all`，HPE 手冊沒有列出這個值。
- iSCSI 位址從連接埠內嵌的 `port-details` 讀取，`iscsi-port` basetype 把它放在那裡。
- `map volume` 只用手冊記載的那一種參數順序，磁碟區放最後。
- PVE 為 EFI 金鑰註冊和備份 fleecing 組出來的磁碟區名稱，各有自己的短格式（`-ee`、`-f<n>`），
  列出時也認得回來。

## [0.2.0~beta1] - 2026-12-08

### 新增
- 主機端底層，移植自 jt-pve-storage-dellemc（commit `c39f785`）：iSCSI 與 Fibre Channel 登入、
  SCSI 裝置處理、dm-multipath、各節點的 WWID 追蹤、中斷與容量回報，以及抽象的區塊儲存外掛基底。
  仍然沒有安裝儲存外掛，所以套件不會註冊任何 storage type。
- 選項名稱是 `hpe-*`，狀態放在 `/var/lib/pve-storage-hpe` 和 `/var/run/pve-storage-hpe`，
  日誌訊息以 `hpe:` 開頭。在同一個節點上不會和 jt-pve-storage-dellemc 衝突；
  `t/17-coexistence.t` 會拿已安裝的套件來核對。
- 裝置閘門只有在 vendor 是 HP 或 HPE，**而且** product 是 MSA 1060、2060、2062、2070 或 2072
  時，才認定是 MSA 的磁碟。只看 vendor 會連其他 HP 儲存設備一起比對到。這兩個字串尚未在 MSA 上
  驗證：如果實際字串不同，閘門什麼都比對不到，結果是本外掛自己的裝置不會被清理，其他儲存的裝置
  也不會被動到。

### 不提供
- `hpe-protocol` 只接受 `iscsi` 和 `fc`。SAS 不實作。
- dellemc 的 PowerStore 系列在每個快照旁另存 VM 設定的功能。沒有額外授權的 MSA 只能有 64 個快照，
  而這個功能每個快照要多用一個磁碟區。

## [0.1.0~beta1] - 2026-12-08

### 新增
- 專案骨架：Makefile、Debian 打包、CI workflow、README。
- 還沒有安裝任何儲存外掛。套件不會註冊任何 storage type，安裝腳本也不會改變節點上的任何東西。
- `t/00-packaging.t`：`make uninstall` 和套件的維護腳本只能動到本套件自己的檔案與狀態目錄。
  本專案移植自 jt-pve-storage-dellemc，而它很可能裝在同一個節點上，照抄一行就會把它移除。
