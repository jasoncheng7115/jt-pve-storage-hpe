# 快速上手

English：[QUICKSTART.md](QUICKSTART.md)

> **請先讀這段。** 這是測試版，其中沒有任何部分在 HPE MSA、Nimble Storage 或 Alletra 5000/6000 上跑過。沒有模擬器可用：所有面向儲存伺服器的部分都依照 HPE 的文件撰寫，並拿一個「文件說儲存伺服器會拒絕的，它就拒絕」的假儲存伺服器測試。請使用非正式環境的叢集與儲存伺服器，保留獨立備份，並在開始之前先看過 [TESTING_zh-TW.md](TESTING_zh-TW.md)，那裡列出所有 `NOT VERIFIED` 的項目。

第 1 到 8 節是給 HPE MSA（`hpemsa`）的。HPE Nimble Storage 或 Alletra 5000/6000（`hpenimble`）請照第 2 節安裝套件、照第 3 節檢查 multipath，然後照下方〈HPE Nimble／Alletra 5000/6000〉一節進行。

## 1. 前置需求

每一台 PVE 節點：

- Proxmox VE 9.1 以上
- 能以 HTTPS 連到**兩個**控制器的管理位址
- 使用 iSCSI 時，要能連到儲存伺服器的 iSCSI 主機連接埠；使用 Fibre Channel 時，HBA 要已分區到儲存伺服器的 FC 主機連接埠
- `open-iscsi`、`multipath-tools`、`sg3-utils` 與 `psmisc`。套件相依於它們，缺少的部分 `apt` 會自動安裝

儲存伺服器端：

- MSA 2070 或 2072。2060、2062 與 1060 應可運作，但未驗證；2050、1050 及更早的機型不支援
- 一個有可用空間的虛擬 pool（`A` 或 `B`）
- 一個具備 **standard** 以上角色的管理帳號（見下方）
- 使用 iSCSI 時，iSCSI 主機連接埠已設定 IP 位址。外掛會自己向儲存伺服器讀取這些位址並登入，節點上不需要先用 `iscsiadm` 設定任何東西
- 使用 Fibre Channel 時，已完成分區

SAS **沒有實作**。`hpe-protocol` 只接受 `iscsi` 與 `fc`，因此以 SAS 連接的 MSA 無法用本外掛設定。

### 給外掛專用的帳號

MSA 的管理 session 是稀少的名額，會一直存在到閒置逾時為止，預設 1800 秒。外掛用完會自己登出，但在登出之前就被終止的行程，會把 session 留到儲存伺服器逾時才釋放。逾時是依使用者設定的，所以請給外掛一個專用帳號，設成儲存伺服器接受的最短逾時，人用的帳號則維持預設：

```
create user roles standard interfaces wbi timeout 120 pveplugin
```

- **`roles standard`** 可以建立磁碟區、快照、主機與對應，但不能管理使用者，而外掛也從不需要這麼做。
- **`timeout 120`** 是最小值，範圍是 120 到 43200 秒。
- **帳號的語言請維持預設的英文。** 儲存伺服器會用帳號設定的語言回答，而外掛目前仍靠英文字樣辨識逾時的 session。
- **`interfaces wbi`** 讓這個帳號無法使用 CLI 與 SFTP。本外掛移植自 PowerVault ME，ME 對同一套 HTTPS API 接受的就是這種寫法；在 MSA 上**尚未驗證**（`NOT VERIFIED`）。如果外掛用這個帳號登入被拒、用您自己的帳號卻可以，請先比對兩個帳號的 interfaces。
- **不要把密碼寫在指令列上**，CLI 會提示您輸入。MSA 的 CLI 不採用 shell 的引號規則：`password 'secret'` 會讓引號也成為密碼的一部分。密碼不可包含空白，也不可包含 `" ' , < > \` 中的任何字元。

之後 `show sessions` 就會以這個使用者名稱顯示外掛的 session，和人的 session 分得開。

## 2. 在每一台節點安裝

請從 [release 頁面](https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases) 取得 `.deb`（那一份就是該版本測試時所用的建置），並在安裝前先驗證。下載最新版：

```bash
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/jt-pve-storage-hpe_all.deb
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing      # 必須顯示 OK
apt install ./jt-pve-storage-hpe_all.deb
```

`latest` 永遠指向最新的 release。`jt-pve-storage-hpe_all.deb` 和檔名帶版本的那一份是同一個檔案，`SHA256SUMS` 兩個都有列。要安裝特定版本，把 `latest/download` 換成 `download/<tag>`，例如 `download/v0.9.3-beta1`。

帶版本的檔名以點分隔版本（`..._0.9.3.beta1-1_all.deb`），因為 GitHub 不會提供檔名含 `~` 的附件。套件內部的版本不變，而 `SHA256SUMS` 記錄的就是實際提供的檔名。

請使用 `apt install ./file.deb`，不要用 `dpkg -i`：`dpkg -i` 不會安裝相依套件，缺少的執行檔要等到很後面才會以外掛內部的錯誤形式浮現。

**每一台**節點都要安裝。沒有安裝套件的節點，操作此儲存時會回應 `Parameter verification failed (400)` 或 `No such storage`，也無法成為遷移的目的地。

本套件可以和 [jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc) 裝在同一台節點上：每一個選項名稱、Perl 模組、狀態目錄與 multipath drop-in 都不同，移除其中任一個套件都不會動到另一個的檔案。詳見 [ARCHITECTURE_zh-TW.md](ARCHITECTURE_zh-TW.md)。

## 3. 檢查 multipath 設定

安裝程式會印出安全規則，並對偵測到的危險設定提出警告。其中兩項請親自確認：

```bash
grep -rE 'no_path_retry|dev_loss_tmo|queue_if_no_path' \
    /etc/multipath.conf /etc/multipath/conf.d/ 2>/dev/null
```

`no_path_retry queue` 與 `dev_loss_tmo infinity` 不可套用到這些裝置。當所有路徑都失效時，永遠無法完成的排隊 I/O 會讓行程進入不可中斷睡眠，該節點只能斷電重開。

PVE 9.3 以後的版本，也請檢查叢集共用的 `/etc/pve/multipath.cfg`：那裡針對本外掛某個 WWID 的設定會蓋過外掛自己的設定，所以請不要在那裡新增本外掛 LUN 的項目。

外掛會在第一次啟用時寫入自己的 drop-in 檔 `/etc/multipath/conf.d/hpemsa.conf`（Nimble 儲存區是 `hpenimble.conf`）。該檔帶有版本標記；刪掉標記之後，外掛就會把它視為您的檔案，不再更動。

## 4. 新增儲存

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol iscsi \
    --msa-pool A \
    --content images,rootdir
```

在任一台節點執行一次即可：`/etc/pve/storage.cfg` 是整個叢集共用的，而每一台裝了套件的節點都共用這個儲存。

- **storage id 請控制在 6 個字元以內。** 外掛在儲存伺服器上建立的每個名稱都在 24 bytes 以內，這是 MSA 2070 快照名稱的上限，而連結複製是以快照的形式建立的。名稱中只會放入 storage id 的前 6 個字元，詳見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。
- **`--hpe-portal` 要列出兩個控制器的管理位址。** MSA 沒有浮動的管理位址，而 `hpe-portal` 在儲存建立後不能修改。
- **`--msa-pool` 是必填**，之後同樣不能修改。
- 使用 Fibre Channel 請改為 `--hpe-protocol fc`。若只有部分節點接上 fabric，請加上 `--nodes node1,node2`。
- 只寫 `--content images` 也可以；加上 `rootdir` 才能放容器的磁碟區。

完整參數說明：[CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md)。

## 5. 驗證

```bash
pvesm status
```

該儲存應顯示為 `active`，並帶有 pool 的容量。儲存伺服器上，`show host-groups` 此時應該為每一台已啟用此儲存的節點列出一個主機，名稱為 `pve-pve-<節點>`：先是 `pve-`，接著是 `hpe-cluster-name`（預設 `pve`），最後是節點名稱。

若顯示 `inactive`，原因會在 journal 中：

```bash
journalctl -t pvestatd -n 50 | grep hpe
```

儲存伺服器上如果已經有一個主機物件，裡面恰好只含某台節點的 initiator，外掛會直接使用它（0.9.3 起），日誌裡會寫出名稱。無法使用時，錯誤訊息會說明原因；見 [CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md) 的「儲存伺服器上原本就有的 host 物件」。不要刪除使用中的主機物件。

## 6. 建立磁碟並確認路徑

```bash
qm create 999 --name msa-test --memory 1024
qm set 999 --scsi0 msa1:8            # 8 GiB
```

接著檢查兩端：

```bash
# 節點端：應出現一個具有多條路徑的 multipath map
multipath -ll | grep -A6 MSA

# 儲存伺服器端
show volumes pve-msa1-999-d0
show maps pve-msa1-999-d0
```

`pvesm list msa1` 應會列出 `msa1:vm-999-disk-0`。

在由 MSA-DP+ 磁碟群組組成的 pool 上，每個磁碟區至少 8 GiB，這是 HPE 在 DP+ 上的下限。較小的磁碟（EFI 磁碟、TPM 狀態、cloud-init）會以 8 GiB 建立，作業紀錄裡會寫明；pool 是虛擬的，多出來的空間在寫入之前不佔任何實體容量。

## 7. 試做一次快照

```bash
qm snapshot 999 before-change
qm listsnapshot 999
qm delsnapshot 999 before-change
```

這個快照在儲存伺服器上的名稱是 `7uf5qosn-before-change`，而不是 `pve-msa1-999-d0-…`：MSA 的快照名稱最多 24 bytes，放不下磁碟區的名稱。`show snapshots` 會回報快照是從哪個磁碟區建立的（`volume-parent`），外掛在對快照採取任何動作之前，檢查的就是這個欄位。命名方式詳見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

沒有 HPE Advanced Data Services 授權時，一台 MSA 總共只能有 64 個快照，連結複製也算一個。快照被拒絕、而儲存伺服器自己的數字顯示已達上限時，錯誤訊息會直接說明。

## 8. 清掉測試用的資源

```bash
qm destroy 999
```

確認儲存伺服器上的磁碟區已經消失（`show volumes pve-msa1-999-d0` 找不到任何東西），且節點端沒有殘留裝置：

```bash
multipath -ll | grep -c MSA
```

**絕不要為了清理而執行 `multipath -F`**（大寫 F）：它會清掉節點上所有未使用的 map，包括其他廠商的儲存。請一次只清一個 map，做法見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)。

## HPE Nimble／Alletra 5000/6000

> **從未在 NimbleOS 群組上執行過。** 儲存區類型 `hpenimble`（0.8.0）是依照 HPE 的 NimbleOS REST API Reference、HPE 的 SDK 與 OpenStack Cinder 驅動撰寫，並拿一個假群組（`t/fake/nimble.py`）測試。所有面向儲存伺服器的部分都是 NOT VERIFIED。如果您有群組可以測試，程序在 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 的 Nimble 部分，其中的步驟 N0 只需要唯讀帳號。

### N1. 前置需求

每一台 PVE 節點，除了第 1 節列的之外：

- 能以 HTTPS 連到群組**管理位址**的連接埠 5392（NimbleOS REST API）。一個群組只有一個浮動管理位址，控制器切換時它會跟著群組走。
- 使用 iSCSI 時，要能連到群組的 iSCSI 資料位址；使用 Fibre Channel 時，HBA 要已分區到群組的 FC target 連接埠。
- **不要安裝 Nimble Linux Toolkit（NLT）。** 它會自己管理 iSCSI session 與 multipath 設定，HPE 的 CSI 驅動文件說它不相容。這些工作改由本外掛來做。

群組端：

- 一個有可用空間的 pool。每個群組都有一個叫 `default` 的 pool；外掛仍然要求您指名。
- 使用 iSCSI 時：**Group Scoped Target**（`group_target_enabled`）。外掛在每一個資料位址上登入群組的 target 一次，並確認群組有這個 target；它從不替您開啟。只用 volume scoped target 匯出磁碟區的群組會被拒絕。
- **`unique_name_enabled` 必須關閉**：開啟時群組會改寫新磁碟區的名稱。
- 一個只給外掛用的帳號，以便和人的 session 分開。外掛至少需要哪一個 NimbleOS 角色是 NOT VERIFIED；它會建立與刪除磁碟區、快照、複製、initiator group 與存取控制紀錄。

儲存區啟用時，外掛會逐項檢查，指出缺的是哪一項，而且從不修改群組設定：這些都是群組層級的設定，該由儲存伺服器的管理者決定。

### N2. 新增儲存

iSCSI：

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images,rootdir
```

Fibre Channel，放在 pool 中一個已經存在的資料夾：

```bash
pvesm add hpenimble nimfc \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin \
    --hpe-password 'SecurePassword' \
    --hpe-protocol fc \
    --nimble-pool default \
    --nimble-folder pve \
    --content images
```

- **`--hpe-portal` 是群組的管理位址**，不必加連接埠：5392 是這個類型的預設值。之後不能修改。
- **`--nimble-pool` 必填**，它和 `--nimble-folder` 之後都不能修改：那是這個儲存區的磁碟區所在的地方。
- 在 Nimble 上儲存區 ID 不會被截短，所以不必很短；其中的 `-`、`_` 與 `.` 在群組上都會變成 `.`，所以 `nim-a` 與 `nim_a` 不能同時存在。
- `--nimble-perfpolicy`（以名稱指定效能原則；它決定區塊大小，之後無法變更）與 `--nimble-subnet`（iSCSI：只用這個子網路的資料位址）是選填。

所有選項：[CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md)。

### N3. 驗證

```bash
pvesm status
journalctl -t pvestatd -n 50 | grep hpe
```

儲存區應該顯示為 `active`，並帶有 pool 的容量。群組上，每一台啟用過這個儲存區的節點都有一個名為 `pve-<叢集>-<節點>` 的 initiator group，裡面是它的 IQN 或 WWPN；使用 iSCSI 時，`iscsiadm -m session` 會顯示每個資料位址各有一個連到群組 target 的 session。

如果本節點的 initiator 已經在別人建立的 initiator group 裡，只有在 `per-node` 模式、該 group 恰好只含本節點的 initiator、通訊協定也相同時，外掛才會使用它；否則拒絕，並指出是哪個 group。外掛從不修改不是它建立的 initiator group。

### N4. 建立磁碟、做快照、再移除

```bash
qm create 999 --name nimble-test --memory 1024
qm set 999 --scsi0 nimble1:8                 # 8 GiB
multipath -ll | grep -A6 Nimble
qm snapshot 999 before_change
qm listsnapshot 999
qm delsnapshot 999 before_change
qm destroy 999
```

在群組上，這顆磁碟是磁碟區 `pve-nimble1-999-disk0`，快照是 `pve-nimble1-999-disk0.pve-snap-before.change`（NimbleOS 的名稱不能有 `_`，所以換成 `.`）；其餘的名稱見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。快照以離線狀態建立，而且永不過期。

`qm destroy` 會比在 MSA 上久：NimbleOS 只刪除離線的磁碟區，而有 initiator 連線時它拒絕讓磁碟區離線。外掛先移除每一個對應，最多等 30 秒讓群組算出沒有任何連線，再不帶 `force` 讓磁碟區離線並刪除。磁碟區上有不是外掛建立的快照時不刪除，因為 NimbleOS 會把那些快照一起刪掉。被拒絕時，請從訊息內容查 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md) 的 Nimble 部分。

結束之後節點上不應該留下任何 map（`multipath -ll | grep -c Nimble`）。這裡同樣**絕不要執行 `multipath -F`**。

## 後續閱讀

- [CONFIGURATION_zh-TW.md](CONFIGURATION_zh-TW.md)：所有選項
- [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)：症狀與處理方式
- [TESTING_zh-TW.md](TESTING_zh-TW.md)：哪些已驗證、哪些還沒
- [ARCHITECTURE_zh-TW.md](ARCHITECTURE_zh-TW.md)：外掛的組成方式與理由
- [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)：外掛為儲存伺服器物件取的名稱
