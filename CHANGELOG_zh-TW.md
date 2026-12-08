# 變更紀錄

本專案所有值得記錄的變更都寫在這裡。
English version: [CHANGELOG.md](CHANGELOG.md)

版本規則：小版號逐次遞增，到 .99 才進位到次版號：0.1.0、0.1.1、……、0.1.99，然後 0.2.0。所有 0.x 版本都屬於預先發行版；1.0.0 的門檻是實機測試通過。

## [0.1.0~beta1] - 2026-12-08

### 新增
- 專案骨架：Makefile、Debian 打包、CI workflow、README。
- 還沒有安裝任何儲存外掛。套件不會註冊任何 storage type，安裝腳本也不會改變節點上的任何東西。
- `t/00-packaging.t`：`make uninstall` 和套件的維護腳本只能動到本套件自己的檔案與狀態目錄。
  本專案移植自 jt-pve-storage-dellemc，而它很可能裝在同一個節點上，照抄一行就會把它移除。
