# 發布前測試計畫

English：[RELEASE_TESTING.md](RELEASE_TESTING.md)

每次發布之前，都要完整跑過這份計畫。第 1 到 4 階段不需要儲存伺服器，每次發布都必須全部通過，沒有例外。第 5 階段需要 HPE MSA；`hpenimble` 類型則需要 HPE Nimble 或 Alletra 5000/6000。在有儲存伺服器可用之前，它在發行說明中記錄為**未執行**，絕不默默跳過：測了什麼、沒測什麼，本身就是一次發布要交代的內容。

每一步都以**結束狀態（exit status）**判斷，而不是在輸出中搜尋一個看起來像成功的字。

---

## 第 1 階段：自動化檢查

```bash
make release-check
```

它最後會印出 `Stage 1 passed. The remaining stages are in docs/RELEASE_TESTING.md.`，執行的項目如下，全部都必須通過：

| 檢查 | 能抓到什麼 |
|---|---|
| `make check-multipath-flush` | 專案中任何地方出現影響整個節點的 multipath flush 或 map 移除。禁止它的說明文字必須明白寫出（never／不得／不要／不會／絕不／禁止） |
| `make syntax` | 無法編譯的模組 |
| `make unit` | 所有單元測試，狀態寫在 `.test-state/`，絕不寫到節點自己的 `/var/lib/pve-storage-hpe` |
| `make unit-nopve` | 在沒有 Proxmox VE 的環境下跑測試與語法檢查，也就是 CI 的環境 |
| 版本一致性 | `Makefile` 的 `VERSION`、`debian/changelog`，以及 `HPEMSAPlugin.pm` 與 `HPENimblePlugin.pm` 的 `our $VERSION` 不一致 |
| 變更紀錄 | `CHANGELOG.md` 或 `CHANGELOG_zh-TW.md` 沒有這個版本的條目 |
| README | 任一份 README 還寫著舊版本 |
| 文件網站 | `docs/index.html` 的版本徽章、變更紀錄條目與單元測試數量和這次發布不一致 |

`perl -c` 編譯呼叫未定義函式的程式時不會報錯，所以只靠 `make syntax` 不夠；它漏掉的部分由 `t/11-imports.t` 補上。

不在 `release-check` 之內，但發布前值得看一下：

```bash
make critic          # perlcritic，嚴重度 4
```

---

## 第 2 階段：套件

```bash
make deb
dpkg-deb -c ../jt-pve-storage-hpe_*_all.deb | grep perl5
```

預期：`PVE/Storage/Custom/HPEMSAPlugin.pm`、`PVE/Storage/Custom/HPENimblePlugin.pm` 與 `PVE/Storage/Custom/HPE/` 目錄樹（`Common/`、`MSA/` 與 `Nimble/`），而且 `Custom/DellEMC/` 底下或名為 `Dell*Plugin.pm` 的檔案**一個都沒有**。

```bash
dpkg-deb -I ../jt-pve-storage-hpe_*_all.deb | grep -E 'Version|Depends'
```

預期：版本與 `debian/changelog` 相符；Depends 列出 `proxmox-ve`（或 `pve-manager`）9.1 以上、`libwww-perl`、`liblwp-protocol-https-perl`、`libjson-perl`、`liburi-perl`、`open-iscsi`、`multipath-tools`、`sg3-utils` 與 `psmisc`。

把套件複製到 `releases/`。每個版本的 `.deb` 都留在那裡；新的只會新增，絕不取代舊的。

---

## 第 3 階段：安裝到 Proxmox VE 節點

請使用一台已經設定了其他儲存區的節點，最好包括 jt-pve-storage-dellemc 的儲存區。這個階段的重點是：安裝本套件不會對它們造成任何改變。

```bash
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_<version>_all.deb
pvesm status > /tmp/after.txt
diff /tmp/before.txt /tmp/after.txt
```

預期：postinst 印出 multipath 安全規則，並在沒有錯誤的情況下重新載入 PVE 服務，而且 **diff 顯示沒有任何儲存區改變狀態**。外掛之間只要有一個重複的屬性名稱，`PVE::SectionConfig::init` 就會 die，連帶讓節點上的每個儲存區都停擺，不只是這一個。這個 diff 是整份計畫中最重要的檢查。

### 3.1 類型有註冊

```bash
perl -e 'use PVE::Storage;
  my $p = PVE::Storage::Plugin->private()->{plugins};
  print join(", ", grep { /hpe|dell/ } sort keys %$p), "\n";'
```

預期：`hpemsa` 與 `hpenimble`；如果有安裝 jt-pve-storage-dellemc，旁邊還有 `dell*` 的類型。

### 3.2 參數驗證

```bash
pvesm add hpemsa t1 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p
# 預期：被拒絕，缺少必填選項 'msa-pool'

pvesm add hpemsa t2 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p \
    --msa-pool A --msa-tier-affinity bogus
# 預期：被拒絕，'bogus' 不在列舉值中

pvesm add hpemsa t3 --hpe-portal 192.0.2.1 --hpe-username u --hpe-password p \
    --msa-pool A --hpe-protocol sas
# 預期：被拒絕；通訊協定的列舉值只有 iscsi 與 fc

pvesm add hpenimble t4 --hpe-portal 192.0.2.2 --hpe-username u --hpe-password p
# 預期：被拒絕，缺少必填選項 'nimble-pool'

pvesm add hpenimble t5 --hpe-portal 192.0.2.2 --hpe-username u --hpe-password p \
    --nimble-pool default --msa-pool A
# 預期：被拒絕；msa-pool 不是 hpenimble 類型的選項
```

這些都不能在 `/etc/pve/storage.cfg` 留下任何條目。

### 3.3 連不到儲存伺服器時乾淨地失敗

```bash
pvesm add hpemsa blackhole --hpe-portal 192.0.2.1 --msa-pool A \
    --hpe-username u --hpe-password p --hpe-status-timeout 2 \
    --content images --disable 1
pvesm set blackhole --disable 0
time pvesm status
journalctl -u pvestatd --since -3min | grep hpe
pvesm remove blackhole
```

預期：其他每個儲存區都維持 `active`；`pvesm status` 增加的時間約等於逾時，不會更多；日誌中有一行指出該儲存區斷線，並記錄實際經過的時間。一個慢的儲存區不能拖累旁邊的儲存區；`hpe-status-timeout` 就是為此而設。（在相關專案的節點上，量到的是之前 1.22 秒、之後 3.12 秒。）

`hpenimble` 類型也做同樣的測試，它的用戶端在連接埠 5392（外掛的預設值）上使用 NimbleOS REST。文件用位址 192.0.2.2 上沒有任何東西在聽，所以量到的是逾時，而不是被拒絕：

```bash
pvesm add hpenimble blackhole2 --hpe-portal 192.0.2.2 --nimble-pool default \
    --hpe-username u --hpe-password p --hpe-status-timeout 2 \
    --content images --disable 1
pvesm set blackhole2 --disable 0
time pvesm status
journalctl -u pvestatd --since -3min | grep hpe
pvesm remove blackhole2
```

預期：與 MSA 相同。其他儲存區維持 `active`，`pvesm status` 增加的時間約等於逾時，不會更多，日誌中有一行指出 `blackhole2` 斷線。請求到不了群組，所以群組的各項檢查（Group Scoped Target、`unique_name_enabled`）也都不會執行到；啟用流程停在第一個請求。

---

## 第 4 階段：與 jt-pve-storage-dellemc 共存

同一個節點很可能同時安裝兩個套件。兩者來自同一份程式碼，所以漏改一個名稱，受害的是另一個套件，而不是這一個。

| 檢查 | 預期 |
|---|---|
| 在兩者都安裝的節點上執行 `prove -Ilib t/15-pve-contract.t t/17-coexistence.t` | 兩個外掛在同一個行程中註冊，schema 建立成功；沒有共用的選項名稱 |
| 在這個目錄執行 `make uninstall` | `/usr/share/perl5/PVE/Storage/Custom/DellEMC/` 與 `DellPowerVaultPlugin.pm` 仍然存在 |
| `apt purge jt-pve-storage-hpe` | `/var/lib/pve-storage-dellemc`、`/var/run/pve-storage-dellemc` 與 dellemc 的模組仍然存在；dellemc 儲存區的 `pvesm status` 不變 |
| 重新安裝本套件，再執行 `apt purge jt-pve-storage-dellemc` | `/var/lib/pve-storage-hpe`、`/var/run/pve-storage-hpe` 與本套件的模組仍然存在 |
| 之後重新安裝 dellemc | 兩個套件都已安裝，`pvesm status` 和第 3 階段開始時相同 |
| `/etc/multipath/conf.d/` | 本套件只寫 `hpemsa.conf` 與 `hpenimble.conf`（各在該類型的儲存區啟用時寫入），絕不寫 `pve-*.conf`（Proxmox VE 9.3 的檔案）或 dellemc 的檔案 |

`t/00-packaging.t` 每次執行都會以靜態方式檢查解除安裝與 purge 的路徑。這個階段則是在節點上實際檢查，因為靜態測試看不到 `dpkg` 實際做了什麼。

### 發布前的審查

在第 5 階段與發布之前，要拿專案的審查清單與資料安全問題，逐一檢視自上一版以來的變更：「無法判斷」是否會以「安全」的身分進入破壞性動作；「儲存伺服器沒有回應」與「儲存伺服器說不」是否被分開處理；每個 multipath 操作是否都只作用於一個指名的 map 或路徑；`status()` 或 `activate_storage` 的路徑上，是否有逐一物件呼叫儲存伺服器、或改變節點狀態的動作；預期中的拒絕是否以回傳碼辨識，而不是讀訊息文字。變更碰到破壞性路徑、卻沒有經過這次檢視的版本，還不能發布。

---

## 第 5 階段：實機

只有在真正的儲存伺服器上才有意義。**本專案還沒有任何一台 MSA，也沒有任何一台 Nimble 或 Alletra 5000/6000 可用；這個階段對兩種類型都從未執行過。**在執行之前，發行說明中都要依類型記錄為「未執行」。

完整的矩陣在 [TESTING_zh-TW.md](TESTING_zh-TW.md)；第一次有 MSA 可用時，請完整跑一次，再照 [FIRST_RUN_zh-TW.md](FIRST_RUN_zh-TW.md) 進行。之後只改動共用程式碼的版本，跑下面的子集即可。

### 5.1 共用程式碼變更的子集

| # | 測試 | 通過條件 |
|---|---|---|
| 1 | `pvesm status` | 容量與 MSA 網頁介面相差 1% 以內 |
| 2 | 建立磁碟 | 儲存伺服器上有磁碟區；節點上有裝置，每條路徑都在 |
| 3 | 寫入再讀回 | 透過 `/dev/mapper` 用 `dd` 寫入與讀出，雜湊相符 |
| 4 | 快照，再倒回 | 資料回到快照時的狀態 |
| 5 | 從範本建立連結複製 | 幾秒內完成 |
| 6 | 刪除磁碟 | 磁碟區已刪除；沒有殘留裝置、map 或 sd 路徑 |
| 7 | 即時遷移 | 完成，I/O 沒有中斷 |
| 8 | 拔掉一條路徑 | I/O 持續；該路徑顯示失敗 |
| 9 | 節點重新開機 | 裝置不需介入就會重新出現 |

### 5.2 MSA 特有的項目

| # | 測試 | 通過條件 |
|---|---|---|
| 10 | 在 MSA-DP+ pool 上建立一台帶 TPM 的 UEFI VM | EFI 磁碟（540672 bytes）與 TPM 狀態以 8 GiB 建立，作業紀錄中有寫明。接著手動測試：在那個 pool 執行 4 MiB 的 `create volume`，儲存伺服器是拒絕還是拉高。請記錄是哪一種 |
| 11 | 沒有 Advanced Data Services 授權時，建立超過 64 個快照 | 被拒絕，訊息提到授權；`show license` 的數字相符 |
| 12 | 計算磁碟區與快照的數量，和 `show pools` 的 `volumes` 比對 | 回答快照是否算在每台 1024 個的上限裡 |
| 13 | 對新磁碟執行 `show volumes details <volume>` | `snapshot-retention-priority` 是 `never-delete`（或設定的 `msa-snapshot-retention`） |
| 14 | 新增第二個儲存區，其 id 的前 6 個字元與第一個相同 | 在 `pvesm add` 時被拒絕，並指出衝突 |
| 15 | 對 MSA 裝置執行 `sg_inq`；拿 `/lib/udev/scsi_id -g -u` 與磁碟區的 `wwn` 比對 | vendor／product 字串與 WWID 規則記錄到 TESTING_zh-TW.md |
| 16 | 輪詢一整天前後各執行一次 `show sessions`（standard 角色） | session 數量沒有增加 |

### 5.3 Nimble 特有的項目

**未執行：還沒有任何一台 Nimble 或 Alletra 5000/6000 可用。**`hpenimble` 類型從未接觸過儲存伺服器，所以它的第一次執行是完整的 [FIRST_RUN_zh-TW.md 的 Nimble 部分](FIRST_RUN_zh-TW.md)，從唯讀擷取開始，而不是一個子集。各階段依規格第 13.9 節的問題、按風險順序排列：群組範圍 iSCSI 對應拿到的 LUN、解除對應後連線數是否降到 0、WWID 規則、還原對較新快照的影響，以及其他問題。在那之前，上面第 1 到 9 列對 `hpenimble` 什麼都沒有說明。

第一次執行之後，改動 `HPENimblePlugin.pm` 或 `HPE/Nimble/` 的版本，要在 Nimble 上重跑第 1 到 9 列，再加上：

| # | 測試 | 通過條件 |
|---|---|---|
| N1 | 刪除一台已停止之 VM 的磁碟 | 不帶 `force` 就刪除成功；作業紀錄中沒有因連線而被拒絕 |
| N2 | 倒回一個磁碟 | 已還原，磁碟區重新上線，客體能在它的裝置上啟動 |
| N3 | 從範本建立連結複製 | 複製身上沒有任何範本的存取控制紀錄；日誌中沒有 `inherit_acl` 的警告 |
| N4 | 在開啟 `autoclean_unmanaged_snapshots_enabled` 的群組上建立快照 | 快照的 `expiry_after` 是 0，或日誌中有警告 |
| N5 | 輪詢一整天前後各查一次管理 session（`GET /v1/tokens`） | 數量沒有增加 |

### 5.4 長時間測試，只在 1.0.0 之前

- `pvestatd` 連續輪詢 72 小時，沒有誤判為 `inactive`，日誌中也沒有錯誤持續累積
- 切斷管理網路 10 分鐘再恢復：儲存區自行回到 `active`，執行中的 VM 沒有 I/O 中斷

---

## 第 6 階段：發布

只有在第 1 到 4 階段都通過，且第 5 階段已執行或已記錄為未執行之後。

```bash
# 1. 版本。每次發布遞增小版號，到 .99 才進位。所有 0.x 都是預先發行版。
#    Debian 版本 0.5.1~beta1；git tag 為 v0.5.1-beta1（tag 中不能使用 '~'）。
#    同步修改：
#      Makefile                                   VERSION
#      debian/changelog                           在最上面新增一筆
#      lib/PVE/Storage/Custom/HPEMSAPlugin.pm     our $VERSION
#      lib/PVE/Storage/Custom/HPENimblePlugin.pm  our $VERSION
#    以及手動修改：
#      README.md、README_zh-TW.md
#      CHANGELOG.md、CHANGELOG_zh-TW.md
#      docs/index.html   版本徽章、變更紀錄條目、單元測試數量
#
# 2. 換上新版本後重跑檢查
make release-check

# 3. 建置，並保留套件
make deb
cp ../jt-pve-storage-hpe_<version>-1_all.deb releases/

# 4. commit、打 tag、推送
git add -A && git commit
git tag -a v<version> -m 'Release <version>'
git push origin main --tags
```

tag 會觸發一個附上同一個 `.deb` 的 GitHub release。tag 與 `debian/changelog` 不一致時，工作流程會拒絕發布。

### 發布之後

```bash
apt install ./jt-pve-storage-hpe_<version>-1_all.deb   # 已發布的檔案
pvesm status                                           # 每個儲存區仍然是 active
```
