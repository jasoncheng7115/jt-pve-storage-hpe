# jt-pve-storage-hpe

HPE MSA 儲存伺服器的 Proxmox VE 儲存外掛。

**[English](README.md)**

> ## ⚠️ 開發中，目前還不能使用
>
> **這是 0.3.0~beta1。** 主機端底層與 MSA 用戶端已經完成，但還沒有儲存外掛，所以套件不會註冊任何 storage type。
> 這裡沒有任何東西在 HPE MSA 上跑過，也沒有模擬器可以跑：所有面向儲存伺服器的部分都會依照
> HPE 公開的 CLI Reference Guide 撰寫，在實機上跑過之前一律標為 `NOT VERIFIED`。
>
> 正式釋出後，儲存外掛以 root 權限執行，會在儲存伺服器上建立與刪除磁碟區，並在每一台節點上
> 操作區塊裝置。請使用測試用叢集、測試用儲存伺服器，並保留獨立備份。

## 範圍

名稱寫的是 HPE，外掛涵蓋的**只有 HPE MSA**。產品線放在 storage type 名稱 `hpemsa` 裡，
日後若加入其他 HPE 產品線，既有設定的寫法不需要改變。

| 機型 | 世代 | 本專案 |
|---|---|---|
| MSA 2070／2072 | Gen7 | **主要目標** |
| MSA 2060／2062／1060 | Gen6 | 應可運作，未驗證 |
| MSA 2050／1050 及更早 | Gen5 及更早 | 不支援 |
| HPE Alletra、Nimble、3PAR、Primera | — | 不在範圍內（完全不同的 API） |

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
| 3 | 0.4.0 | `hpemsa` 外掛：磁碟區、對應、快照、倒回、擴充、複製、匯出匯入 | 尚未開始 |
| 4 | 0.5.0 | MSA 特有的限制：MSA-DP+ 最小容量、快照保留、授權上限 | 尚未開始 |
| 5 | 0.6.0 | 文件與文件網站 | 尚未開始 |
| 6 | 0.x | 以真正的 MSA 輸出取代測試資料 | 需要一個 MSA 唯讀帳號 |
| 7 | 1.0.0 | 在真正的 MSA 上完整跑過 | 需要實機 |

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
