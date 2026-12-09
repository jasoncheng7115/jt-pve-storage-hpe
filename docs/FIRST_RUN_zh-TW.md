# 第一次在真正的 MSA 上執行

English: [FIRST_RUN.md](FIRST_RUN.md)

本外掛的任何一部分都還沒有在 HPE MSA 上執行過。沒有模擬器可用：它依賴的每一個指令、欄位名稱與拒絕行為，都是從 HPE 的 MSA 2070/2072 CLI Reference Guide 讀來的，並且用依同一本手冊寫成的假 MSA 測試過。它所移植的 PowerVault ME 程式碼在 Dell ME4024 上執行過，兩者的控制器韌體出自同一條系譜；兩者之間的每一處判讀都是推論。**本頁的每一個步驟都是 NOT VERIFIED**，第一次上機的目的就是改變這件事。

因此第一次上機不是走個形式。本頁寫的是該用什麼順序做、每一步之後要看什麼，以及要回傳什麼。請在一台測試用的儲存伺服器上、從一台節點、用一台測試 VM，由上而下走完，然後才讓其他東西使用這個儲存。

資料路徑是 Fibre Channel 與 iSCSI。**SAS 沒有實作**：以 SAS 連接的 MSA 完全無法設定，因此沒有東西可以在上面試。

請先準備好：

- 一台測試用的 MSA 2070 或 2072（2060、2062 或 1060 也很有幫助，請註明型號），有一個虛擬 pool，上面沒有您需要的資料；
- 一台敢重新開機的節點；
- 兩個儲存伺服器帳號：一個 `monitor` 角色，供步驟 0 使用；一個 `standard` 或 `manage` 角色，給外掛使用；
- 兩個控制器的管理位址，以及開在旁邊的 SMU；
- 一個小時。

[TESTING_zh-TW.md](TESTING_zh-TW.md) 列出外掛讀取的每一個欄位與它假設的每一種行為。請把它開著：下面每一個答案，都會結清其中一行。

---

## 步驟 0：擷取儲存伺服器自己的回答（唯讀）

這一步不會改變儲存伺服器上的任何東西，也不需要安裝外掛。它是第一位測試者能提供的最有價值的資料，即使不再往下做也值得做：它回答的是欄位名稱的問題，而那些問題讀再多手冊也回答不了。

在任何一台連得到管理位址的 Linux 機器上（只需要 `curl` 與 `python3`）：

```bash
MSA=192.0.2.10                       # 其中一個控制器的管理位址
read -rp 'MSA user (monitor role is enough): ' U
read -rsp 'Password: ' P; echo
HASH=$(printf '%s_%s' "$U" "$P" | sha256sum | cut -d' ' -f1); unset P

KEY=$(curl -sk -H 'dataType: json' "https://$MSA/api/login/$HASH" |
      python3 -c 'import json,sys; print(json.load(sys.stdin)["status"][0]["response"])')
unset HASH

mkdir -p msa-capture && cd msa-capture
for cmd in "show system" "show versions" "show pools" "show disk-groups" \
           "show volumes details" "show snapshots" "show maps" "show host-groups" \
           "show initiators" "show ports detail" "show license" \
           "show snapshot-space" "show sessions" "show inquiry"; do
    curl -sk -H 'dataType: json' -H "sessionKey: $KEY" \
        "https://$MSA/api/${cmd// //}" > "${cmd// /_}.json"
done

# 歸還工作階段。沒有 sessionKey 標頭，儲存伺服器什麼都不會結束，
# 而那個工作階段會佔用有限名額中的一個長達 30 分鐘。
curl -sk -H 'dataType: json' -H "sessionKey: $KEY" "https://$MSA/api/exit" >/dev/null
unset KEY
ls -l
```

**預期**：每個檔案都是 JSON，帶著一個 `return-code` 為 `0` 的 `status` 物件。若某個檔案是 HTML 或錯誤訊息，它同樣說明了某件事，請保留。

如果登入沒有拿到 key，帳號可能是 LDAP 帳號（HPE：SHA-256 登入方式不支援 LDAP 帳號）；請改用本機帳號。

傳送之前，請移除機密：`show sessions` 的 `sessionKey` 與位址欄位，以及貴單位認為機密的任何內容。**請保留 WWN、序號、IQN 與 WWPN**：拿它們和主機看到的內容比對，正是這份擷取的用途。如果一定要隱藏某個值，請一致地替換，讓同一個值在各檔案之間仍然對得上。

如果已經有節點看得到 MSA 的 LUN，請在那台節點上再加上：

```bash
multipath -ll
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
```

這些輸出回答了只有實機能回答的四個問題（vendor 與 product 字串、WWID 的組成方式、工作階段上限、initiator 識別字格式），也決定了本頁其餘部分能不能運作。

---

## 在儲存建立之前

### 1. 安裝，並確認其他東西沒有跟著動

```bash
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_<version>_all.deb
systemctl restart pvestatd pvedaemon pveproxy     # 每一台節點都要
pvesm status > /tmp/after.txt
diff /tmp/before.txt /tmp/after.txt
```

**預期**：沒有任何儲存改變狀態。如果節點上每一個儲存都變成 `inactive` 或消失，代表這個套件破壞了整個節點的儲存 schema：請移除它、重啟 `pvestatd` 並回報。如果節點上裝了 jt-pve-storage-dellemc，它的儲存也在這份 diff 裡；本套件就是設計成和它並存的，它的儲存有任何變化都是缺陷。

`restart` 不是可有可無的；reload 可能讓舊的 Perl 程式碼留在記憶體裡。請確認 PID 真的變了：

```bash
systemctl show -p MainPID pvestatd
```

### 2. 確認 type 已註冊

```bash
perl -e 'use PVE::Storage;
  my $p = PVE::Storage::Plugin->private()->{plugins};
  print join(", ", grep { /hpe|dell/ } sort keys %$p), "\n";'
perl -MPVE::Storage -e 'print PVE::Storage::APIVER, " ", PVE::Storage::APIAGE, "\n"'
```

**預期**：其中有 `hpemsa`，而且沒有 `implementing an older storage API` 警告。如果有，請回報這兩行的輸出。

---

## 加入儲存

### 3. 加入，並盯著儲存伺服器

請把 SMU 開在主機頁面。storage id **最多 6 個字元**：本外掛建立的每個名稱都在 24 bytes 以內，所以只有 id 的前 6 個字元會出現在儲存伺服器上。

```bash
pvesm add hpemsa msa1 \
    --hpe-portal 192.0.2.10,192.0.2.11 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol fc \
    --msa-pool A \
    --content images
```

`hpe-portal` 請列出兩個控制器：MSA 沒有浮動的管理位址。`msa-pool` 事後不能修改。

**預期**：指令正常返回，儲存伺服器上出現一台名為 `pve-<cluster>-<node>` 的主機（沒有設定 `hpe-cluster-name` 時是 `pve-pve-<node>`），帶著這台節點的 WWPN 或 IQN。

| 您看到的 | 代表什麼 |
|---|---|
| `Cannot reach the array at ...` | 位址、帳密或 TLS；訊息後段是儲存伺服器自己的說法 |
| `pool 'A' does not exist on this array. Available pools: ...` | 訊息裡有儲存伺服器上實際的 pool 名稱 |
| `Failed to create host ... already attached to a different host object` | 先前的註冊佔用了這台節點的 initiator；見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md) |
| 主機出現了，但沒有這台節點的 initiator | 儲存伺服器接受的 initiator 識別字格式和手冊不同；請提供 `show initiators` 與 `show host-groups` |

### 4. `pvesm status`，以及其他一切所依賴的事

```bash
time pvesm status
```

**預期**：`active`，容量與 SMU 顯示的 pool 容量相差約 1% 以內，整個指令只花幾秒。要花上數十秒的話，請當成問題回報：慢的儲存會拖住其他每一個儲存的輪詢。

容量錯誤，或出現 `could not read usable capacity figures`，代表 `pools` 的欄位名稱（`total-size`、`total-avail`，以及以 512-byte 區塊為單位的 `-numeric` 形式）不是真正的 MSA 送出的樣子。

---

## 第一顆磁碟

### 5. 一顆磁碟

```bash
pvesm alloc msa1 999 '' 8G
pvesm list msa1
```

**預期**：pool A 裡出現名為 `pve-msa1-999-d0` 的磁碟區，以 1 起算的 LUN ID 對應到這台節點的主機，`/dev/mapper` 底下也出現裝置。

接著確認主機端所依賴的四件未驗證事項：

```bash
# 1. 每一個裝置操作都以它為閘門的 vendor 與 product 字串
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model   # 預期 HP 或 HPE／MSA 2070 ...

# 2. 主機看到的 WWID，對照 3＋show volumes 中該磁碟區的 wwn
/lib/udev/scsi_id -g -u /dev/sdX

# 3. 路徑，以及本外掛的設定是否套用到 map 上
multipath -ll
cat /etc/multipath/conf.d/hpemsa.conf

# 4. iSCSI：儲存伺服器公布的 portal，以及這台節點實際連上的
iscsiadm -m session
```

第 1 項若不是 `HP`／`HPE`，或 product 不是以 `MSA 1060`、`2060`、`2062`、`2070` 或 `2072` 開頭，**任何裝置都不會被辨識**：這是第一次上機最可能發生的失敗。第 2 項若不是 `3` 接上 `wwn`，外掛會一直等待一個永遠不會出現的裝置。

| 您看到的 | 代表什麼 |
|---|---|
| `The device for volume ... did not appear within 60s` | 已對應，但沒有裝置出現；訊息帶著主機端的狀態 |
| 磁碟區建立之後又被刪掉 | 對應失敗，外掛把它退回；儲存伺服器的拒絕理由在訊息裡 |
| 裝置出現了，但 `multipath -ll` 只有一條路徑 | drop-in 沒有比對到；請檢查第 1 項與 `multipathd show config` |

在儲存伺服器上，確認外掛要求的設定：

```
show volumes details pve-msa1-999-d0     # snapshot-retention-priority never-delete，wwn
show maps pve-msa1-999-d0                # 一個對應，指向 pve-<cluster>-<node>.*，LUN >= 1
```

### 6. 寫入，再讀回來

```bash
dd if=/dev/urandom of=/tmp/fr.bin bs=1M count=100
dd if=/tmp/fr.bin of=/dev/mapper/<wwid> bs=1M oflag=direct
dd if=/dev/mapper/<wwid> bs=1M count=100 iflag=direct | md5sum; md5sum /tmp/fr.bin
```

兩個雜湊值必須相同。這是「找到的裝置就是建立的磁碟區」的第一個證明；若不是，外掛就會寫到其他碰巧回應的東西上。

### 7. MSA-DP+ 的下限（只在 pool 是 MSA-DP+ 時）

```bash
pvesm alloc msa1 999 '' 4M
```

**預期**：在 MSA-DP+ pool 上，作業紀錄寫著 `raising 4 MiB to 8 GiB, the smallest volume an MSA-DP+ pool allows`，儲存伺服器上是一個 8 GiB 的磁碟區。在其他 pool 上：一個 4 MiB 的磁碟區，沒有這一行。若在不是 MSA-DP+ 的 pool 上被放大，或出現 `cannot tell whether pool ... is MSA-DP+` 警告，代表 `show disk-groups` 中的 `raidtype` 和手冊說的不同；請提供它的輸出。

HPE 沒有說明儲存伺服器本身在 MSA-DP+ 上遇到較小的磁碟區時，是拒絕還是放大。可以的話，請只在測試用的儲存伺服器上，直接用 CLI 問它：`create volume pool <dp-pool> size 4MB fr-small`，然後 `show volumes fr-small`，再 `delete volumes fr-small`。請回報它怎麼做。

### 8. 調整大小

```bash
pvesm free msa1:vm-999-disk-1     # 步驟 7 建立的 4M 磁碟區（如果有做）
qm create 999 --name firstrun --scsi0 msa1:vm-999-disk-0 --scsihw virtio-scsi-single
qm resize 999 scsi0 +1G
```

**預期**：儲存伺服器回報 **9 GiB**，不是 10。`expand volume size` 帶的是要增加的量，所以送兩次就會擴充兩次；外掛只送一次。之後在這台節點上，`blockdev --getsize64 /dev/mapper/<wwid>` 會顯示新的大小。

---

## 快照與複製

### 9. 快照與倒回

先記下 `show license` 中的 `in-use-snapshots`，然後：

```bash
qm snapshot 999 before
qm listsnapshot 999
qm rollback 999 before
```

**預期**：`show snapshots` 中出現一個以 8 個字元開頭、接著 `-before` 的快照（例如 `7up7fdo6-before`）；PVE 快照在儲存伺服器上的名稱不帶它所屬磁碟區的名稱，因為 MSA 2070 只允許 24 bytes。該資料列的 **`volume-parent` 必須是磁碟區的名稱** `pve-msa1-999-d0`。外掛刪除快照之前，就是靠它證明快照是自己的；而 HPE 把 `show volumes` 中的同名欄位記載為序號。如果這裡也是序號，每一次刪除快照都會被拒絕（安全，但無法使用）；請立刻回報。

之後 `show license` 的 `in-use-snapshots` 應該多 1；如果沒有變化，或沒有這個欄位，授權相關的訊息就無法運作。

倒回到「最近的快照」以外的任何快照，都會被刻意拒絕：HPE 沒有記載倒回會對還原點之後拍的快照做什麼。如果您確認了，可以用 `hpe-rollback-any-snapshot 1` 解除限制；也請回報您的發現。

接著在執行中的 VM 上拍兩個名稱開頭相同、包含 RAM 的快照：`qm snapshot <vmid> before-upgrade --vmstate 1` 與 `qm snapshot <vmid> before-update --vmstate 1`。**預期**：儲存伺服器上有兩個不同的 `-st-` 磁碟區，倒回到 `before-upgrade` 時，客體從那個快照停下的地方繼續。0.6.0 之前，第二個快照會刪掉第一個的 RAM 狀態；見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)。

### 10. 以快照模式備份容器（需要 `rootdir`）

容器的快照模式備份，是經由暫時複製讀取儲存快照的那條路徑。請先允許這個儲存存放容器，然後：

```bash
pvesm set msa1 --content images,rootdir
pct create 998 local:vztmpl/<template> --rootfs msa1:8 --hostname firstrun-ct
vzdump 998 --mode snapshot --storage local
pct destroy 998
```

**預期**：備份完成。執行期間，儲存伺服器上有容器磁碟區的一個快照，以及一個名為 `pve-msa1-998-d0-t<token>`、對應到這台節點的磁碟區；結束後兩者都消失。如果複製留了下來，journal 會說明原因，而外掛會在建立它的行程結束後，於之後的某一輪把它移除。

### 11. 範本與連結複製

```bash
qm template 999
qm clone 999 1000 --name clone-of-firstrun
qm start 1000
```

**預期**：複製只花幾秒。在儲存伺服器上，它是一個名稱像磁碟區的快照 `pve-msa1-1000-d0`，和一般磁碟區一樣被對應。如果花了好幾分鐘，那是一次完整複製。

接著是刪除順序：

```bash
qm stop 1000
qm destroy 999      # 複製還存在時，預期會失敗
qm destroy 1000     # 先刪複製
qm destroy 999      # 再刪範本
```

第一個指令必須失敗，訊息中點出相依的複製。如果成功了，代表儲存伺服器允許刪除有相依物件的磁碟區；請回報。

### 12. 計算磁碟區數量

把 `show pools` 中的 `volumes`（所有 pool 加總）和 SMU 列出的磁碟區**加上**快照的數量比較。這回答了一個尚未解答的問題：快照是否也算進 MSA 每台 1024 個磁碟區的上限。外掛依這個加總，在達到 1024 的 90% 時發出警告。

### 13. 刪掉一切，找出留下的東西

```bash
qm destroy 1000; qm destroy 999
pvesm list msa1
multipath -ll
ls -l /dev/disk/by-id/ | grep -i <wwid>
```

**預期**：儲存伺服器上沒有這個儲存留下的任何東西（`show volumes pattern pve-msa1-` 與 `show snapshots`），沒有 multipath map，也沒有殘留的 `sd` 路徑。殘留的 `sd` 裝置平時是安靜的，直到 multipathd 重新讀取設定；見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)。

### 14. 第二台節點（有的話）

在第二台節點安裝套件，在那裡用 `qm create` 建立一台使用 `msa1` 的 VM，然後 `qm migrate <vmid> <node> --online`。**預期**：遷移完成，`show maps` 列出該磁碟區對應到兩台節點的主機。在預設的 `per-node` 主機模式下，外掛會把每個磁碟區對應到儲存伺服器上已註冊的每一台節點，所以客體遷移時不必等待對應。

---

## 執行期間

讓儲存保持設定狀態一天，並觀察：

```bash
journalctl -t pvestatd -f | grep -i hpe
```

**預期**：安靜無聲。值得認識的幾行：

- `hpe: [ERROR] storage 'msa1' OUTAGE - the array API has been unreachable for Ns`，以及對應的 `RECOVERED`。拔掉其中一個控制器的管理網路線，可以觀察兩個 `hpe-portal` 位址之間的切換；儲存應該維持 `active`。
- `orphan cleanup: ... is not tracked by any HPE MSA storage on this node`——本外掛不認得的裝置。它只會被回報，從不會被移除。

另外在儲存伺服器上，每隔一小時看一次 `show sessions`：外掛帳號的工作階段數量必須持平。外掛會歸還它開出的每一個工作階段；數量持續增加就是要回報的缺陷，請附上增加期間 `ps -eo pid,ppid,etimes,cmd | grep [p]vestatd` 的輸出。

---

## 要回傳什麼

- 步驟 0 的擷取結果，已移除機密；
- 上面每一個步驟是否符合**預期**，不符合時附上輸出；
- 韌體版本（`show versions`）與型號；
- `pveversion -v | head -5` 與 `dpkg -l jt-pve-storage-hpe`；
- `journalctl -t pvestatd -t pvedaemon --since <開始時間> | grep -i hpe`；
- 儲存伺服器同一時段的事件紀錄（`show events`）：外掛回報的是儲存伺服器告訴它的內容，而儲存伺服器通常說得更多。

失敗落在 [TESTING_zh-TW.md](TESTING_zh-TW.md) 的某一行上並不意外；那一行等的就是它。
