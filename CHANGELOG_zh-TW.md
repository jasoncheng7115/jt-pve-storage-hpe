# 變更紀錄

本專案所有值得記錄的變更都寫在這裡。
English version: [CHANGELOG.md](CHANGELOG.md)

版本規則：小版號逐次遞增，到 .99 才進位到次版號：0.1.0、0.1.1、……、0.1.99，然後 0.2.0。所有 0.x 版本都屬於預先發行版；1.0.0 的門檻是實機測試通過。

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
