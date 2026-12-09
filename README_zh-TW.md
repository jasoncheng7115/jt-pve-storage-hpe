# jt-pve-storage-hpe

HPE MSA 儲存伺服器的 Proxmox VE 儲存外掛。

**[English](README.md)**

> ## ⚠️ 測試版：從未在 HPE MSA 或 Nimble 上跑過
>
> **這是 0.8.0~beta1。** 安裝後會在節點上註冊兩個 storage type：`hpemsa`（HPE MSA，0.4.0 起）
> 與 `hpenimble`（HPE Nimble Storage 與 HPE Alletra 5000／6000，0.8.0 起）。這裡沒有任何東西在這兩種
> 儲存伺服器上跑過，也沒有模擬器可以跑：所有面向儲存伺服器的部分都依照 HPE 公開的文件（MSA 的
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

一顆 VM 磁碟對應一個 MSA 磁碟區，儲存伺服器自己的快照、倒回與複製，都以操作者實際關心的單位運作。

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

## 試用

只在測試用叢集與測試用儲存伺服器上試用。**每一台**節點都要安裝套件，然後：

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

**絕不要在節點上執行 `multipath -F`**（大寫 F）：它會清掉所有未使用的 multipath map，
包括其他廠商的儲存。一次只清一個 map：`multipath -f /dev/mapper/<wwid>`。

> **PVE 9.3：絕不要抹除這些 LUN，或在上面建立 LVM volume group**，不論從哪裡：SAN 頁面、新增共用 LVM、
> `pvesm add lvm --base`、磁碟 → LVM 或 LVM-Thin，或是 Ceph OSD。PVE 認不出 LUN 屬於本外掛，
> 會把停機中客體的磁碟，以及執行中客體在其他每個節點上的磁碟，都列為未使用。
> 抹除就會毀掉儲存伺服器上的磁碟。詳見 [TROUBLESHOOTING](docs/TROUBLESHOOTING_zh-TW.md) 的「PVE 9.3」一節。

**HPE Nimble／Alletra 5000/6000** 的儲存區類型是 `hpenimble`，尚未在任何儲存伺服器上驗證（NOT VERIFIED）。
`hpe-portal` 填群組唯一的管理位址；`nimble-pool` 必填；iSCSI 需要群組啟用 Group Scoped Target，
本外掛會檢查，但絕不修改。它要求什麼、拒絕什麼，請見 [CONFIGURATION_zh-TW.md](docs/CONFIGURATION_zh-TW.md)。

```bash
pvesm add hpenimble nimble1 \
    --hpe-portal 192.0.2.50 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images
```

## 文件

| 文件 | 用途 |
|---|---|
| [QUICKSTART](docs/QUICKSTART_zh-TW.md) | 安裝並新增第一個儲存區 |
| [CONFIGURATION](docs/CONFIGURATION_zh-TW.md) | 每個選項、預設值與存在的理由 |
| [TROUBLESHOOTING](docs/TROUBLESHOOTING_zh-TW.md) | 依看到的訊息查詢 |
| [FIRST_RUN](docs/FIRST_RUN_zh-TW.md) | 給第一位在真正 MSA 上執行的人 |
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

HPE 與 MSA 是 Hewlett Packard Enterprise 的商標。本專案與 Hewlett Packard Enterprise
沒有任何隸屬或背書關係。

本軟體依「現狀」提供，不附任何保證。詳見 [LICENSE](LICENSE)（MIT）。
