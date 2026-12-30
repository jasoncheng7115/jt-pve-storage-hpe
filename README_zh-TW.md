# jt-pve-storage-hpe

HPE MSA 與 HPE Nimble Storage／Alletra 5000/6000 儲存伺服器的 Proxmox VE 儲存外掛。

**[English](README.md)**

> ## ⚠️ 測試版：還沒有在實機 MSA 或 Nimble 上建立過磁碟
>
> **這是 0.9.3~beta1。** 安裝後會在節點上註冊兩個 storage type：`hpemsa`（HPE MSA，0.4.0 起）
> 與 `hpenimble`（HPE Nimble Storage 與 HPE Alletra 5000／6000，0.8.0 起）。只有一台 MSA 2070 回答過
> 它的登入並拒絕了一個指令；它還沒有在這兩種儲存伺服器上建立過磁碟，也沒有模擬器可以跑：所有面向儲存伺服器的部分都依照 HPE 公開的文件（MSA 的
> CLI Reference Guide、NimbleOS 的 REST API Reference）撰寫，拿會拒絕文件上說儲存伺服器會拒絕之請求的
> 假儲存伺服器（`t/fake/msa.py`、`t/fake/nimble.py`）測試，在實機上跑過之前一律標為 `NOT VERIFIED`。
>
> 儲存外掛以 root 權限執行，會在儲存伺服器上建立與刪除磁碟區，並在每一台節點上操作區塊裝置。
> 請使用測試用叢集、測試用儲存伺服器，並保留獨立備份。

## 範圍

名稱寫的是 HPE，套件涵蓋**兩條 HPE 產品線**，各有自己的 storage type：MSA 用 `hpemsa`，
Nimble Storage 與 Alletra 5000／6000 用 `hpenimble`。產品線放在 type 名稱裡，日後再加入其他產品線時，
既有設定的寫法不需要改變。

| 機型 | 世代 | 本專案 |
|---|---|---|
| MSA 2070／2072 | Gen7 | **主要目標** |
| MSA 2060／2062／1060 | Gen6 | 應可運作，未驗證 |
| MSA 2050／1050 及更早 | Gen5 及更早 | 不支援 |
| Nimble Storage、Alletra 5000／6000（NimbleOS） | — | `hpenimble`，**0.8.0 起，從未在實機上跑過** |
| 3PAR、Primera、Alletra 9000、Alletra MP | — | 未排入（不同的 API） |

| 資料路徑 | 本專案 |
|---|---|
| Fibre Channel | 支援（主要） |
| iSCSI | 支援 |
| SAS | **不實作** |

在兩條產品線上，一顆 VM 磁碟都對應一個儲存伺服器上的磁碟區，儲存伺服器自己的快照、倒回與複製，都以操作者實際關心的單位運作。
兩種 type 共用同一個主機端底層（iSCSI 與 FC 登入、dm-multipath、裝置的探索與清除、各項安全規則），
不同的是和儲存伺服器溝通的方式：MSA 是透過 HTTPS 送 CLI 指令，Nimble 是連接埠 5392 上的 NimbleOS REST API。

## 與 jt-pve-storage-dellemc 共存

HPE MSA 和 Dell PowerVault ME4／ME5 使用同源的控制器平台，本外掛是從
[jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc)
的 PowerVault 系列移植而來。兩個套件設計成可以裝在同一個節點上：每一個選項名稱、Perl 模組、
狀態目錄和 multipath drop-in 都不同，移除其中一個套件也不會動到另一個套件的檔案。

## 專案狀態

| 階段 | 版本 | 內容 | 狀態 |
|---|---|---|---|
| 0 | 0.1.0 | 骨架：Makefile、`debian/`、CI、README | **已完成** |
| 1 | 0.2.0 | 共用的主機端底層，移植自 jt-pve-storage-dellemc | **已完成** |
| 2 | 0.3.0 | `HPE::MSA::API`：session、指令、JSON、回傳碼 | **已完成** |
| 3 | 0.4.0 | `hpemsa` 外掛：磁碟區、對應、快照、倒回、擴充、複製、匯出匯入 | **已完成**（對假 MSA） |
| 4 | 0.5.0 | MSA 特有的限制：MSA-DP+ 最小容量、快照保留、授權上限 | **已完成**（對假 MSA） |
| 5 | 0.6.0 | 文件與文件網站 | **已完成** |
| 6 | 0.x | 以真正的 MSA 輸出取代測試資料 | 需要一個 MSA 唯讀帳號 |
| 7 | 1.0.0 | 在真正的 MSA 上完整跑過 | 需要實機 |
| N1–N2 | 0.7.0 | Nimble 的基礎工作：每個系列各自的裝置閘門、`HPE::Nimble::API`、命名規則、假 Nimble | **已完成** |
| N3 | 0.8.0 | `hpenimble` 外掛：透過 Group Scoped Target 的 iSCSI，以及 FC | **已完成**（對假 Nimble） |
| N4 | 0.9.0 | Nimble 的文件與文件網站 | **已完成** |
| — | 0.x | 以真正的 NimbleOS 回答取代假 Nimble 的假設 | 需要一個 Nimble 唯讀帳號 |
| — | 1.0.0 | 在真正的 Nimble 或 Alletra 5000/6000 上完整跑過 | 需要實機 |

**本專案最需要的是儲存伺服器的回答**，而且唯讀帳號就夠了。隨套件安裝的 `pve-hpe-api-probe` 會擷取 MSA 或 Nimble 的回答、外掛怎麼解讀這些回答，以及節點看到什麼，過程中不會改變儲存伺服器上的任何東西；說明見 [FIRST_RUN_zh-TW.md](docs/FIRST_RUN_zh-TW.md) 步驟 0。它產生的壓縮檔，是測試者能提供的最有用的資料。

## 試用

只在測試用叢集與測試用儲存伺服器上試用。**每一台**節點都要安裝套件，然後依您的儲存伺服器新增儲存區。

### HPE MSA（`hpemsa`）

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username manage --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --msa-pool A \
    --content images
```

- **storage id 請控制在 6 個字元以內。** 外掛在儲存伺服器上建立的每個名稱都在 24 bytes 以內，
  這是 MSA 2070 快照名稱的上限（連結複製是以快照的形式建立的），所以磁碟區名稱只放得進 storage id
  的前 6 個字元：`msa1234` 會產生 `pve-msa123-100-d0`。另一個 storage 的 id 縮短後若是同樣的
  6 個字元，新增時會被拒絕，否則兩者會把對方的磁碟區當成自己的。
- `hpe-portal` 要列出兩個控制器的管理位址：MSA 沒有浮動的管理位址。
- `msa-pool` 是必填，之後不能修改：它是這個 storage 身分的一部分。
- `hpe-protocol` 是 `iscsi` 或 `fc`。SAS 沒有實作。
- `msa-snapshot-retention`（預設 `never-delete`）會套用到每個新磁碟區，pool 的快照空間用完時，
  儲存伺服器就不會刪掉 PVE 還列著的快照。
- **MSA-DP+ pool 上的每個磁碟區至少 8 GiB**，這是 HPE 在 DP+ 上的下限。PVE 的 EFI 磁碟
  （528 KiB）、TPM 狀態與 cloud-init 磁碟（4 MiB）會以 8 GiB 建立，作業紀錄裡會寫明。
  pool 是虛擬的，多出來的部分在寫入之前不佔實體空間。
- 快照被拒絕、而儲存伺服器自己的數字顯示快照授權已滿時（沒有 HPE MSA Advanced Data Services
  時是 64 個，連結複製也算一個），錯誤訊息會直接說明。儲存伺服器的磁碟區達到上限 1024 個的
  90% 時，`pvestatd` 的紀錄會發出警告。
- `msa-volume-group`、`msa-tier-affinity`、`msa-lun-id-base` 是選填。和相關專案共用的選項
  （`hpe-host-mode`、`hpe-cluster-name`、各項逾時）行為與 jt-pve-storage-dellemc 相同。
  所有選項請見 [docs/CONFIGURATION_zh-TW.md](docs/CONFIGURATION_zh-TW.md)。

### HPE Nimble／Alletra 5000/6000（`hpenimble`）

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images
```

- `hpe-portal` 填群組唯一的浮動管理位址；REST 連接埠 5392 是預設值。
- `nimble-pool` 是必填，即使每個群組都有一個 `default` pool 也一樣，這樣才不會有 storage 去填滿
  一個沒有人選過的 pool。它和 `nimble-folder`（該 pool 中已經存在的資料夾）之後都不能修改。
- `nimble-perfpolicy`（以名稱指定效能原則）與 `nimble-subnet`（iSCSI：只用該子網路的資料位址）是選填。
- **iSCSI 需要群組的 Group Scoped Target**，而且 `unique_name_enabled` 必須關閉。儲存區啟用時外掛
  兩者都會檢查，指出缺的是哪一個，而且從不修改群組設定。Fibre Channel 沒有這個條件。節點上不要安裝
  Nimble Linux Toolkit。
- 每一台節點會成為一個 initiator group `pve-<叢集>-<節點>`。別人建立的 initiator group 一律不修改；
  只有在它恰好只含本節點的 initiator 時才會使用。
- **刪除與倒回都會讓磁碟區離線**，這是 NimbleOS 的要求。外掛先移除每一個對應，最多等 30 秒讓群組
  算出沒有任何連線，再不帶 `force` 離線；帶有非外掛建立之快照的磁碟區不刪除。快照以永不過期的方式
  建立，所以群組的自動清除不會刪掉它們。NimbleOS 從來源複製過來的對應，會從複製上移除。
- storage id 不會被截短：NimbleOS 的名稱可以有 215 個字元。

### 不論哪一種儲存伺服器，每一台節點都要注意

**絕不要在節點上執行 `multipath -F`**（大寫 F）：它會清掉所有未使用的 multipath map，
包括其他廠商的儲存。一次只清一個 map：`multipath -f /dev/mapper/<wwid>`。

> **PVE 9.3：絕不要抹除這些 LUN，或在上面建立 LVM volume group**，不論從哪裡：SAN 頁面、新增共用 LVM、
> `pvesm add lvm --base`、磁碟 → LVM 或 LVM-Thin，或是 Ceph OSD。PVE 認不出 LUN 屬於本外掛，
> 會把停機中客體的磁碟，以及執行中客體在其他每個節點上的磁碟，都列為未使用。
> 抹除就會毀掉儲存伺服器上的磁碟。iSCSI 儲存區在每台節點都升級到 0.9.1 以後，請把 `target` 設為儲存伺服器的
> iSCSI target 名稱，PVE 就會對這些 LUN 拒絕這兩種操作（[CONFIGURATION](docs/CONFIGURATION_zh-TW.md)）；FC 沒有對應的做法。
> 詳見 [TROUBLESHOOTING](docs/TROUBLESHOOTING_zh-TW.md) 的「PVE 9.3」一節。

## 文件

| 文件 | 用途 |
|---|---|
| [QUICKSTART](docs/QUICKSTART_zh-TW.md) | 安裝並新增第一個儲存區 |
| [CONFIGURATION](docs/CONFIGURATION_zh-TW.md) | 每個選項、預設值與存在的理由 |
| [TROUBLESHOOTING](docs/TROUBLESHOOTING_zh-TW.md) | 依看到的訊息查詢 |
| [FIRST_RUN](docs/FIRST_RUN_zh-TW.md) | 給第一位在真正 MSA 或 Nimble 上執行的人 |
| [TESTING](docs/TESTING_zh-TW.md) | 測過什麼，以及什麼尚未驗證 |
| [RELEASE_TESTING](docs/RELEASE_TESTING_zh-TW.md) | 每次發版都要經過的階段 |
| [ARCHITECTURE](docs/ARCHITECTURE_zh-TW.md) | 各層如何組成，以及遵守的規則 |
| [NAMING_CONVENTIONS](docs/NAMING_CONVENTIONS_zh-TW.md) | 儲存伺服器上每個名稱的意義 |

同一套文件也在[文件網站](https://jasoncheng7115.github.io/jt-pve-storage-hpe/?lang=zh)上。

## 建置

```bash
make test     # 語法檢查＋單元測試＋multipath flush 防護
make deb      # 產生 ../jt-pve-storage-hpe_<版本>_all.deb
```

## 相關專案

- [jt-pve-storage-dellemc](https://github.com/jasoncheng7115/jt-pve-storage-dellemc)：Dell EMC PowerStore、PowerVault ME、PowerFlex、Unity XT
- [jt-pve-storage-netapp](https://github.com/jasoncheng7115/jt-pve-storage-netapp)：NetApp ONTAP
- [jt-pve-storage-purestorage](https://github.com/jasoncheng7115/jt-pve-storage-purestorage)：Pure Storage FlashArray
- [jt-pve-storage-synology](https://github.com/jasoncheng7115/jt-pve-storage-synology)：Synology
- [jt-pve-storage-qnap](https://github.com/jasoncheng7115/jt-pve-storage-qnap)：QNAP

## 免責聲明

HPE、MSA、Nimble Storage 與 Alletra 是 Hewlett Packard Enterprise 的商標。本專案與 Hewlett Packard Enterprise
沒有任何隸屬或背書關係。

本軟體依「現狀」提供，不附任何保證。詳見 [LICENSE](LICENSE)（MIT）。
