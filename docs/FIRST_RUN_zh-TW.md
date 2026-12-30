# 第一次在實機上執行

English: [FIRST_RUN.md](FIRST_RUN.md)

本頁分成兩部分，一種儲存區類型一部分：先是 HPE MSA（`hpemsa`），然後是 HPE Nimble／Alletra 5000/6000（`hpenimble`，見本頁後半）。兩者都還沒有在自己的儲存伺服器上執行過。兩部分共用安裝步驟（1 與 2），其餘各自獨立。

## HPE MSA

本外掛還沒有在任何 HPE MSA 上建立過磁碟。只有一台 MSA 2070 回答過它的登入與一個被拒絕的指令（2026-12-30），僅此而已。沒有模擬器可用：它依賴的每一個指令、欄位名稱與拒絕行為，都是從 HPE 的 MSA 2070/2072 CLI Reference Guide 讀來的，並且用依同一本手冊寫成的假 MSA 測試過。它所移植的 PowerVault ME 程式碼在 Dell ME4024 上執行過，兩者的控制器韌體出自同一條系譜；兩者之間的每一處判讀都是推論。**本頁的每一個步驟都是 NOT VERIFIED**，第一次上機的目的就是改變這件事。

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

### 使用探測工具

本套件會安裝 `pve-hpe-api-probe`，一個指令就能做完這一步的所有擷取。安裝套件不會新增任何儲存，在加入儲存之前什麼都不會改變（步驟 1 檢查的正是這一點）。如果暫時不想在節點上安裝，也可以在任何一台裝有 `libwww-perl`、`libjson-perl` 與 `liburi-perl` 的 Linux 機器上，從原始碼直接執行：`perl -Ilib bin/pve-hpe-api-probe ...`。

```bash
pve-hpe-api-probe --family msa --portal 192.0.2.10,192.0.2.11 --username monitor-user
```

它會詢問密碼，或讀取 `--password-file FILE` 的第一行；它絕不從命令列接受密碼，因為 `ps` 與 shell 歷史紀錄都會留下它。它會做完下面「手動擷取」列出的每一項，交還工作階段，再寫出 `hpe-msa-probe-<UTC 時間>/` 目錄與同內容的 `.tar.gz`。先看 `summary.txt`，再把壓縮檔傳回來。除了 curl 能擷取的之外，它還多記錄兩樣東西：

- `plugin-view.json`：外掛自己的用戶端怎麼解讀這些回答。它用和外掛相同的登入方式與相同的剖析程式，列出 pool、容量、pool 是否為 MSA-DP+、快照授權、每個磁碟區的 WWID、iSCSI 入口與 target 名稱、FC 連接埠，以及用戶端記錄下的每一則警告。欄位名稱寫錯的地方，會在這裡顯示為失敗的檢查或空的結果。
- `host-view.json`：這台節點看到什麼（節點已連上儲存伺服器時）。對每一個廠商字串為 HP、HPE 或 Nimble 的 SCSI 裝置，記錄廠商與型號字串、外掛的裝置閘門是否接受它、WWID、multipath 對應，以及這個 WWID 屬於儲存伺服器上的哪個磁碟區。對儲存伺服器回報的每一個 target 名稱，記錄這台節點上是否有 iSCSI 工作階段的名稱與它一字不差（[TESTING_zh-TW.md](TESTING_zh-TW.md) MSA 第 22 項）。加上 `--no-host` 就不寫這個檔案。

**它無法改變儲存伺服器上的任何東西。**它用的是外掛自己的用戶端，但改寫成在送出之前就拒絕一切請求，只放行 `show` 指令、登入，以及登出它自己的工作階段。`t/27-probe.t` 會對著模擬的儲存伺服器呼叫它的每一個寫入方法來證明這點。在節點上，它只寫入自己的輸出目錄；這個目錄由它建立，絕不重複使用。

每個檔案裡的工作階段金鑰、密碼與登入雜湊值都會換成 `REDACTED`，`show_sessions` 裡的用戶端位址換成 `REDACTED-ADDRESS`。WWN、序號、IQN 與 WWPN 刻意保留：拿它們和節點看到的東西比對，正是擷取的目的。

結束狀態：0 完成；3 無法開啟工作階段（檔案裡寫了原因，一樣值得傳回來）；2 用法錯誤；1 其他錯誤。

| 選項 | 意義 |
|---|---|
| `--family msa\|nimble` | 哪一種儲存伺服器：MSA 2060/2062/2070/2072 用 `msa`，Nimble 與 Alletra 5000/6000 用 `nimble` |
| `--portal ADDR[,ADDR]` | 管理位址；兩個 MSA 控制器都列出時，第一個沒有回應就改試第二個 |
| `--port PORT` | MSA 預設 443，Nimble 預設 5392 |
| `--username USER` | 唯讀角色的帳號就夠了 |
| `--password-file FILE` | 從檔案第一行讀取密碼，而不是詢問 |
| `--output DIR` | 要建立的目錄，預設 `./hpe-<family>-probe-<UTC 時間>`；已存在的目錄會被拒絕 |
| `--volume NAME` | 只用於 Nimble：一個有快照的磁碟區，供快照清單與名稱篩選的檢查使用（預設為清單中的第一個磁碟區） |
| `--no-host` | 不寫 `host-view.json` |
| `--verify-ssl` | 驗證儲存伺服器的 TLS 憑證；預設關閉，和 `hpe-ssl-verify` 相同 |
| `--timeout SECONDS` | 每個請求的逾時，1 到 300 秒，預設 15 |

### 手動擷取

完全無法安裝任何東西時，用下面的指令可以做完同樣擷取中屬於儲存伺服器的那一半。在任何一台連得到管理位址的 Linux 機器上（只需要 `curl` 與 `python3`）：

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
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/jt-pve-storage-hpe_all.deb
curl -fsSLO https://github.com/jasoncheng7115/jt-pve-storage-hpe/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
pvesm status > /tmp/before.txt
apt install ./jt-pve-storage-hpe_all.deb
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

**預期**：其中有 `hpemsa` 與 `hpenimble`，而且沒有 `implementing an older storage API` 警告。如果有，請回報這兩行的輸出。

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
| `This node's initiator(s) are already in host '...'` | 既有的主機物件同時含有這台節點與別人的 initiator；不要刪除它；見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md) |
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

- 探測工具產生的壓縮檔，或已移除機密的步驟 0 擷取結果；
- 上面每一個步驟是否符合**預期**，不符合時附上輸出；
- 韌體版本（`show versions`）與型號；
- `pveversion -v | head -5` 與 `dpkg -l jt-pve-storage-hpe`；
- `journalctl -t pvestatd -t pvedaemon --since <開始時間> | grep -i hpe`；
- 儲存伺服器同一時段的事件紀錄（`show events`）：外掛回報的是儲存伺服器告訴它的內容，而儲存伺服器通常說得更多。

失敗落在 [TESTING_zh-TW.md](TESTING_zh-TW.md) 的某一行上並不意外；那一行等的就是它。

---

## HPE Nimble／Alletra 5000/6000

`hpenimble` 儲存區類型，0.8.0 起。**它從未在任何 NimbleOS 群組上執行過**。所有和儲存伺服器溝通的部分，都是依據 HPE 的 NimbleOS REST API Reference、HPE 自己的 SDK 與 OpenStack Cinder 驅動撰寫，並用 `t/fake/nimble.py`（依同一批來源寫成的假群組）測試過。和 MSA 部分不同，這裡沒有任何相關專案的實機執行經驗可以依靠：它參考的 dellemc PowerStore 程式碼，面對的是另一種儲存伺服器。**以下每一個步驟都是 NOT VERIFIED。**

資料路徑是 iSCSI（只透過群組的 Group Scoped Target）與 Fibre Channel。**SAS 沒有實作。**

請先準備好：

- 一個測試用的群組（Nimble Storage，或 Alletra 5000、6000），有一個可以放測試磁碟區、上面沒有您需要的資料的 pool；請記下型號與 NimbleOS 版本；
- 群組的管理位址：一個浮動位址，REST 走 TCP 連接埠 5392；
- 兩個帳號：一個權限最小、但能讀取的帳號，供步驟 N0 使用；一個給外掛使用。一般認為 NimbleOS 有 administrator、poweruser、operator 與 guest 這幾種角色，但這些名稱沒有在 HPE 的文件中得到確認，外掛需要的最小角色也一樣。請註明您用的是哪些角色；
- iSCSI 的話，群組要啟用 Group Scoped Target（`group_target_enabled`）。外掛在 iSCSI 上不支援其他方式，也絕不會自己啟用它：這是群組層級的設定，也會改變其他每一台主機新磁碟區的匯出方式；
- 一台敢重新開機的節點，而且**沒有安裝 Nimble Linux Toolkit（NLT）**：HPE 的 CSI 驅動文件說 NLT 不相容，而且它會自己管理 iSCSI 工作階段與 multipath 設定，那在 PVE 節點上是本外掛的工作；
- 開在旁邊的 NimbleOS GUI，以及一個小時。

MSA 部分的步驟 1 與 2 照樣適用。以下步驟依開發規格（13.9）中尚未解答的問題，按風險高低排列：

| 問題（13.9） | 步驟 |
|---|---|
| 1. GST 下一般磁碟區的 iSCSI LUN 編號 | N3 |
| 2. 解除對應後，連線數何時變成 0 | N4、N9 |
| 3. 主機的 WWID 是否為 `2`＋`serial_number` | N0、N3、N12 |
| 4. 倒回對較新快照的影響，以及倒回是否自己建快照 | N9 |
| 5. 刪除磁碟區時，剩下的快照是否一起刪除 | N10 |
| 6. 複製是否繼承存取控制紀錄，以及 `inherit_acl` | N11、N12 |
| 7. 快照的自動清除，以及 `expiry_after` | N0、N8 |
| 8. token 的存活時間、工作階段上限、最小角色 | N0、N1、「執行期間」 |
| 9. 同一個 initiator 能否在兩個 initiator group 裡 | N1 |
| 11. SCSI vendor 與 product 字串、區塊大小 | N0、N3 |
| 12. `size` 是 MiB 還是 MB、最小的磁碟區 | N6 |
| 13. 哪些操作會回 202（job） | N8、N14 |
| 14. 錯誤本體 | N0、N12、N14 |
| 15. `unique_name_enabled` | N0、N1 |
| 16. iSCSI 的重新導向與重新平衡 | N0、「執行期間」 |
| 17. 控制器切換所需的時間 | N16 |
| 18. `?name=` 是否完全相等、是否分大小寫 | N0 |

第 10、19、20 題（initiator `label` 的規則、快照名稱的唯一範圍、強制加密的群組）這裡沒有涵蓋；您能提供的任何資訊都歡迎。

### N0. 擷取群組自己的回答（唯讀）

這一步不會改變群組上的任何東西。和 MSA 一樣，這是第一位測試者能提供的最有價值的資料。

**使用探測工具**（步驟 0 有說明，那裡說的全部適用）：

```bash
pve-hpe-api-probe --family nimble --portal 192.0.2.20 --username <user> \
    --volume <一個有快照的磁碟區>
```

它會做完下面的每一項擷取（包括 `versions`）；在已連上群組的節點上，`host-view.json` 會在同一次執行中回答第 3、11 題與 target 名稱的問題（[TESTING_zh-TW.md](TESTING_zh-TW.md) N29）。

**手動擷取**：在任何一台連得到管理位址的 Linux 機器上（需要 `curl` 與 `python3`）：

```bash
NIM=192.0.2.20                      # 群組的管理位址

# 登入：POST /v1/tokens。python3 從環境變數組出本體，curl 從 stdin 讀取，
# 所以密碼永遠不會出現在命令列上。
nimlogin() {
    read -rp 'NimbleOS user: ' U; read -rsp 'Password: ' P; echo
    LOGIN=$(U=$U P=$P python3 -c '
import json, os
print(json.dumps({"data": {"username": os.environ["U"],
                           "password": os.environ["P"],
                           "app_name": "first-run-capture"}}))' |
        curl -sk -X POST -H 'Content-Type: application/json' --data-binary @- \
             "https://$NIM:5392/v1/tokens")
    unset P
    TOKEN=$(printf '%s' "$LOGIN" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["session_token"])')
    TID=$(printf '%s' "$LOGIN" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["id"])')
    unset LOGIN
}

# 歸還工作階段：DELETE /v1/tokens/<id>。<id> 是登入回應的 data.id，不是 token，
# 而且請求本身要帶著它要結束的那個 token。
nimlogout() {
    curl -sk -X DELETE -H "X-Auth-Token: $TOKEN" -o /dev/null \
         -w 'logout: HTTP %{http_code}\n' "https://$NIM:5392/v1/tokens/$TID"
    unset TOKEN TID
}

# 一個 GET，排版後輸出。後面的步驟還會用到。
nimget() {
    curl -sk -H "X-Auth-Token: $TOKEN" "https://$NIM:5392$1" | python3 -m json.tool
}

# 一個 GET 存進檔案，並記下 HTTP 狀態碼。
capture() {
    curl -sk -H "X-Auth-Token: $TOKEN" -o "$1.json" \
         -w "%{http_code} $2\n" "https://$NIM:5392$2" >> http-status.txt
}

mkdir -p nimble-capture && cd nimble-capture
nimlogin

SNAPVOL=<一個有快照的磁碟區>               # 任何一個現有的都可以
capture versions                 /versions
capture groups                   /v1/groups/detail
capture arrays                   /v1/arrays/detail
capture pools                    /v1/pools/detail
capture folders                  /v1/folders/detail
capture volumes                  '/v1/volumes/detail?pageSize=20'
capture snapshots                "/v1/snapshots/detail?vol_name=$SNAPVOL"
capture access_control_records   /v1/access_control_records/detail
capture initiator_groups         /v1/initiator_groups/detail
capture initiators               /v1/initiators/detail
capture network_configs          '/v1/network_configs/detail?role=active'
capture subnets                  /v1/subnets/detail
capture fibre_channel_interfaces /v1/fibre_channel_interfaces/detail
capture performance_policies     /v1/performance_policies/detail
capture jobs                     '/v1/jobs/detail?pageSize=20'
capture tokens                   /v1/tokens
capture name-filter              "/v1/volumes/detail?name=$SNAPVOL"
capture name-filter-case         "/v1/volumes/detail?name=$(printf %s "$SNAPVOL" | tr a-z A-Z)"
capture not-found                "/v1/volumes/$(printf '%042d' 0)"   # 42 位數，不存在的磁碟區

nimlogout
cat http-status.txt; ls -l
```

**預期**：`http-status.txt` 每一行都是 `200`，只有 `not-found` 應該是 `404`；登出印出 `HTTP 200`。每個 `200` 的檔案內容是 `{"data": ...}`；清單另外帶有 `startRow`、`endRow` 與 `totalRows`。`not-found.json` 是儲存伺服器的錯誤本體 `{"messages": [{"code", "severity", "text", "arguments"}, ...]}`：它的結構就是第 14 題，而外掛只有在 404 帶著這樣的本體時，才把它當成「不存在」。

這些檔案立刻能回答的：

- `groups.json`：`group_target_enabled` 與 `group_target_name`（iSCSI 兩者都需要）、`unique_name_enabled`（為 true 時外掛拒絕使用這個群組）、`autoclean_unmanaged_snapshots_enabled` 與 `group_snapshot_ttl`、`iscsi_enabled`、`fc_enabled`、`version_current`；
- `access_control_records.json`：既有紀錄的 `lun`。GST 下有好幾筆 iSCSI 紀錄、`lun` 全都是 0，就是第 1 題往壞的方向得到答案，而且在安裝任何東西之前就知道了；
- `name-filter*.json`：`?name=` 是否完全相等、是否忽略大小寫（第 18 題）；
- `tokens.json`：一個工作階段長什麼樣子，以及目前有幾個。

如果登入印出 Python 的 traceback，代表回來的不是 token。請手動執行那一行 `curl`，並保留它回來的內容：錯誤本體同樣有用。登入成功後某個 GET 回 `401`，代表帳號的角色不能讀那個集合；請註明是哪一個。

**傳送之前**，請移除工作階段 token：`tokens.json` 可能列出每一個存活工作階段的 `session_token`，在它存活期間，每一個都是一份憑證。下面這段會把每個檔案裡的每一個都替換掉：

```bash
python3 - *.json <<'PY'
import json, sys
def scrub(o):
    if isinstance(o, dict):
        return {k: ('REDACTED' if k == 'session_token' else scrub(v)) for k, v in o.items()}
    if isinstance(o, list):
        return [scrub(v) for v in o]
    return o
for f in sys.argv[1:]:
    try:
        d = json.load(open(f))
    except ValueError:
        continue                   # 不是 JSON：原樣保留
    json.dump(scrub(d), open(f, 'w'), indent=1)
PY
```

貴單位認為機密的其他內容也請移除，並一致地替換，讓同一個值在各檔案之間仍然對得上。**請保留序號、`vpd_ieee0`／`vpd_ieee1`、WWPN、IQN、`target_name` 與 `group_target_name`**：拿它們和主機看到的內容比對，正是這份擷取的用途。

如果已經有 Linux 主機看得到這個群組的磁碟區，請在那台主機上再加上：

```bash
multipath -ll
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model
/lib/udev/scsi_id -g -u /dev/sdX
sg_inq -p 0x83 /dev/sdX                       # sg3-utils 套件
cat /sys/block/sdX/queue/logical_block_size /sys/block/sdX/queue/physical_block_size
iscsiadm -m session -P 1                      # iSCSI 的話
```

這些輸出回答了每一個裝置操作都以它為閘門的字串（第 11 題）、WWID 的組成方式（第 3 題：和磁碟區的 `serial_number` 比對）、區塊大小，以及工作階段使用哪些 portal 與 target（第 16 題的一部分）。

### N1. 加入儲存區，並盯著群組

```bash
pvesm add hpenimble nim1 \
    --hpe-portal 192.0.2.20 \
    --hpe-username pveplugin --hpe-password '<password>' \
    --hpe-protocol iscsi \
    --nimble-pool default \
    --content images
```

`hpe-portal` 填群組唯一的浮動管理位址。即使群組只有一個叫 `default` 的 pool，`nimble-pool` 仍然必填，而且事後不能修改；`nimble-folder` 也一樣。這裡的 storage id 沒有 6 個字元的限制：這種儲存伺服器上的名稱可以有 215 個字元。

**預期**：指令正常返回，而且：

- journal 出現一次 `Storage 'nim1': NimbleOS <version> on group '<name>'. This plugin has not been verified against any NimbleOS release.`（`journalctl -t pvedaemon -t pvestatd | grep NimbleOS`）；
- 出現一個 initiator group `pve-<cluster>-<node>`（沒有設定 `hpe-cluster-name` 時是 `pve-pve-<node>`），存取協定是 `iscsi`，帶著這台節點的 IQN，label 就是 IQN 本身（第 10 題）；
- iSCSI 的話，`iscsiadm -m session` 顯示連到群組 `group_target_name` 的工作階段，作用中網路設定的每一個資料位址各一條；
- `/etc/multipath/conf.d/hpenimble.conf` 已經存在。

| 您看到的 | 代表什麼 |
|---|---|
| `the group does not have the group-scoped iSCSI target enabled (group_target_enabled is false)` | GST 沒有開。要不要啟用是儲存伺服器管理者的決定；測試群組上可以啟用後重試，或改用 `hpe-protocol fc` |
| 同一句，但結尾是 `is not reported)` | 群組資料列裡沒有這個欄位：請和 `groups.json` 比對並提供它 |
| `the group has unique_name_enabled set` | 第 15 題。請回報它的值，群組維持原狀 |
| `could not read the group's settings` | 儲存伺服器的回答在訊息裡 |
| `authentication failed: the array refused the login` | 帳密錯誤，或帳號被鎖定 |
| `The array refused the request with 401 after a fresh login` | 外掛帳號的角色不能執行被要求的操作：請註明它的角色（第 8 題） |
| `This node's initiator(s) are in initiator group '...'` | 有一個手動建立的 initiator group 已經包含這台節點的 IQN 或 WWPN（第 9 題）；見 [TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md) |
| `not using N data address(es) whose subnet the array does not report as carrying iSCSI` | 請和 `subnets.json`、`network_configs.json` 比對 |

### N2. `pvesm status`

```bash
time pvesm status
```

**預期**：`active`，`nimble-pool` 的容量與 GUI 顯示的相差約 1% 以內，整個指令只花幾秒。出現 `could not read capacity figures for pool ... (capacity, usage)`，代表 `pools` 的欄位名稱不是真正的群組送出的樣子；`the array reports the usage figures of pool ... as not valid right now` 代表 `usage_valid` 是 false。

### N3. 兩顆磁碟：LUN 編號、WWID、裝置字串（第 1、3、11 題）

```bash
pvesm alloc nim1 999 '' 8G
pvesm alloc nim1 999 '' 8G
pvesm list nim1
```

**預期**：pool 裡出現 `pve-nim1-999-disk0` 與 `pve-nim1-999-disk1` 兩個磁碟區，說明都是 `Proxmox VE storage nim1`，各有一筆指向 `pve-<cluster>-<node>`、`apply_to` 為 `volume` 的存取控制紀錄，而且**兩個 LUN 編號不同**。`/dev/mapper` 底下出現兩個裝置。

在群組上，用步驟 N0 的函式（先 `nimlogin`，結束後 `nimlogout`）：

```bash
nimget '/v1/volumes/detail?name=pve-nim1-999-disk0'
# serial_number、online、num_connections、iscsi_target_scope（iSCSI 上應為 'group'）、
# access_control_records，以及下一行要用的 id
nimget '/v1/access_control_records/detail?vol_id=<id>'      # lun、apply_to
```

在節點上：

```bash
cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model   # 預期 Nimble／Server
/lib/udev/scsi_id -g -u /dev/sdX            # 預期 2 接上小寫的 serial_number
sg_inq -p 0x83 /dev/sdX                     # 預期有 EUI-64 識別碼，沒有 NAA
cat /sys/block/sdX/queue/logical_block_size /sys/block/sdX/queue/physical_block_size
multipath -ll
```

| 您看到的 | 代表什麼 |
|---|---|
| iSCSI 上兩筆紀錄的 `lun` 都是 0 | 第 1 題往壞的方向得到答案：GST 下一般磁碟區永遠是 LUN 0，外掛在這個群組上無法以 iSCSI 運作。請立刻回報，附上兩筆紀錄 |
| vendor 或 model 不完全是 `Nimble`／`Server` | **任何裝置都不會被辨識**：裝置閘門兩者都要比對。這是第一次上機最可能發生的失敗 |
| WWID 以 `3` 開頭，或不是 `2`＋序號 | page 0x83 帶有 NAA 識別碼，或規則不同；外掛會一直等待一個永遠不會出現的裝置（`The device for volume ... did not appear within 60s`） |
| 邏輯區塊大小是 4096 | 主機看到的是 4Kn，PVE 的 EFI 磁碟與部分客體處理不了；請回報 |
| `volume '...' is exported under a volume-scoped iSCSI target` | 新磁碟區的 `iscsi_target_scope` 不是 `group`，雖然外掛要求的就是它 |
| 裝置出現了，但 `multipath -ll` 只有一條路徑 | drop-in 沒有比對到；請檢查字串與 `multipathd show config` |

### N4. 刪除一顆磁碟：解除對應後的連線數（第 2 題）

```bash
time pvesm free nim1:vm-999-disk-1
```

外掛會移除這台節點的裝置、移除該磁碟區的每一筆存取控制紀錄、最多等 **30 秒**讓群組自己的 `num_connections` 變成 0、把磁碟區設為離線（絕不帶 `force`），再刪除它。

**預期**：磁碟區在幾秒內消失。請回報花了多久。在 Group Scoped Target 下，紀錄刪掉之後，這台節點的 iSCSI 工作階段仍然登入在群組的 target 上；NimbleOS 是否仍把它們算成這個磁碟區的連線，文件沒有寫：

| 您看到的 | 代表什麼 |
|---|---|
| `the array still counts N connection(s) to volume '...' 30s after every mapping this plugin knows of was removed` | 即使沒有紀錄，連到群組 target 的工作階段也算成連線。刪除與倒回的設計取決於這個答案：請回報，附上等待期間取得的 `nimget '/v1/volumes/detail?name=...'` 與 `iscsiadm -m session -P 3` |
| `the array does not report how many initiators are connected` | 磁碟區資料列裡沒有 `num_connections`；在弄清楚之前什麼都刪不掉 |
| `The array refused to delete volume '...'. It has been set back online` | 刪除本身被拒絕；儲存伺服器的錯誤碼在訊息裡 |

### N5. 寫入，再讀回來

同 MSA 部分的步驟 6，對 `pve-nim1-999-disk0` 的裝置操作。兩個雜湊值必須相同。

### N6. 大小單位與最小的磁碟區（第 12 題）

```bash
pvesm alloc nim1 999 '' 4M
blockdev --getsize64 /dev/mapper/<新磁碟區的 wwid>
qm create 999 --name firstrun --scsi0 nim1:vm-999-disk-0 --scsihw virtio-scsi-single
qm set 999 --bios ovmf --efidisk0 nim1:1,efitype=4m
```

**預期**：4M 的磁碟區在群組上的 `size` 是 4，在節點上是 4194304 bytes。外掛以整數 MiB 送出大小，無條件進位；HPE 的 SDK 文件說 `size` 的單位是 mebibytes，REST 參考文件則說 megabytes。如果節點顯示 4000000 bytes，外掛要求的每一個大小都是錯的；請立刻回報。

EFI 磁碟在 PVE 中是 540672 bytes，外掛會進位到 1 MiB：**預期**出現一個 1 MiB 的磁碟區 `pve-nim1-999-efidisk0`。NimbleOS 沒有記載最小大小，外掛在這個系列上也不套用任何下限；這裡若被拒絕（例如 `SM_too_small`），就是一個要回報的下限，請附上訊息。

### N7. 調整大小

```bash
qm resize 999 scsi0 +1G
```

**預期**：群組回報 `size` 為 9216（9 GiB），這台節點上 `blockdev --getsize64 /dev/mapper/<wwid>` 顯示新的大小。在 NimbleOS 上，請求帶的是新的總大小，不是要增加的量，所以就算送了兩次也不會擴充兩次；外掛仍然只送一次。

### N8. 快照，以及群組的自動清除（第 7、13 題）

```bash
time qm snapshot 999 before_up
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

**預期**：出現一個快照 `pve-nim1-999-disk0.pve-snap-before.up`（PVE 的 `_` 變成 `.`；見 [NAMING_CONVENTIONS_zh-TW.md](NAMING_CONVENTIONS_zh-TW.md)），處於離線狀態，`expiry_after` 為 0，journal 裡沒有 `the array refused 'expiry_after'` 這一行。指令花的時間和在其他儲存上差不多；在執行中的客體上，它是在 PVE 的檔案系統凍結期間執行的，所以如果快照變成非同步 job，這裡就會顯示為客體被凍結的好幾秒。

如果 journal 真的出現 `the array refused 'expiry_after'`，代表這個版本的 NimbleOS 在建立時不接受這個欄位。在 `autoclean_unmanaged_snapshots_enabled` 為 true 的群組上，群組之後會在 `group_snapshot_ttl` 到期時刪掉 PVE 的快照，而 PVE 仍然列著它們：請回報，並在繼續之前於測試群組上關閉自動清除。

### N9. 倒回：離線、還原、較新的快照（第 2、4 題）

```bash
qm snapshot 999 second
qm rollback 999 before_up      # 預期會被拒絕
time qm rollback 999 second
```

**預期**：第一次倒回會被拒絕，訊息是 `it is not the most recent snapshot, and these would be at risk: ...`，這是刻意的。第二次會完成。在群組上，磁碟區先離線再回到上線（GUI 的事件或稽核紀錄看得到），之後它沒有任何存取控制紀錄，直到 VM 再次啟動：外掛移除了每一個對應，好讓連線數能變成 0，並把重新對應留給下一次啟動。

接著：

```bash
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

有沒有一個名稱不是本外掛取的快照（結尾不是 `.pve-snap-...` 或 `.pve-base`）？NimbleOS 記載了「在磁碟區還原或調整大小時由系統建立」的快照；請回報這次還原有沒有建立一個。

要回答第 4 題，只在測試用的儲存區上：

```bash
pvesm set nim1 --hpe-rollback-any-snapshot 1
qm rollback 999 before_up
pvesm set nim1 --hpe-rollback-any-snapshot 0
qm listsnapshot 999
nimget '/v1/snapshots/detail?vol_name=pve-nim1-999-disk0'
```

倒回到較舊的快照之後，`second` 還在群組上嗎？兩種結果都請回報：如果群組把它丟掉了，在那個版本的 NimbleOS 上 `hpe-rollback-any-snapshot` 必須一直維持 0。

| 您看到的 | 代表什麼 |
|---|---|
| `the array still counts N connection(s)` | 同步驟 N4 |
| `The array refused to restore volume '...' to snapshot '...'; its contents are unchanged. It has been set back online.` | 還原本身被拒絕；錯誤碼在訊息裡。請提供它：HPE 自己的來源對「磁碟區仍在線上」的錯誤碼有兩種拼法 |
| `... is OFFLINE on the array: set it online there` | 外掛沒辦法讓它回到上線；請在啟動 VM 之前於 GUI 中把它設為上線，並回報訊息 |

### N10. 刪除帶有非本外掛建立之快照的磁碟區（第 5 題）

```bash
qm delsnapshot 999 second; qm delsnapshot 999 before_up
pvesm free nim1:<步驟 N6 的 4M 磁碟區>     # pvesm list nim1 會列出它的名稱
```

**預期**：兩個快照都從群組上消失。如果步驟 N9 在 `pve-nim1-999-disk0` 上留下了群組自己建立的快照，刪除該磁碟區（步驟 N12 最後一個 `qm destroy 999`）**預期會被拒絕**，訊息是 `it has snapshot(s) this plugin did not make: <name>`：NimbleOS 只記載刪除磁碟區時它的快照必須離線，讀起來像是「會一起刪除」，而不是本外掛建立的快照，就不是本外掛可以刪的。請在 GUI 中刪除那個快照（它是群組自己建的），然後重試。

要直接回答第 5 題，請只在測試群組上手動操作：在 GUI 中建立磁碟區 `fr-q5`，替它拍一個快照，把磁碟區與快照都設為離線，然後刪除磁碟區。是被拒絕了，還是快照跟著一起消失？請回報是哪一種。

### N11. 以快照模式備份容器（需要 `rootdir`）

同 MSA 部分的步驟 10，改用 `nim1`。**預期**：執行期間，群組上有容器磁碟區的一個快照，以及從它建立的複製 `pve-nim1-998-disk0-tmpsnap-<token>`，複製對應到這台節點。結束後兩者都消失。

### N12. 範本與連結複製（第 3、6、14 題）

NimbleOS 的複製除非特別指定，否則會繼承來源的存取控制紀錄；而外掛本身也會把每一個新的複製對應到這個叢集的 initiator group，所以一筆繼承來、指向同樣群組的紀錄，看起來會和外掛自己建的一樣。要分辨兩者，請替範本的磁碟區加上一筆外掛絕不會建立的紀錄：`qm template 999` 之後，在 GUI 中建立一個空的 initiator group `fr-q6`，並替 `pve-nim1-999-disk0` 加上一筆指向它的存取控制紀錄。然後：

```bash
qm clone 999 1000 --name clone-of-firstrun
qm start 1000
nimget '/v1/volumes/detail?name=pve-nim1-1000-disk0'
```

**預期**：複製只花幾秒。在群組上它是一個磁碟區 `pve-nim1-1000-disk0`，`clone` 為 true，`base_snap_name` 是 `pve-nim1-999-disk0.pve-base`，有指向這個叢集 initiator group 的存取控制紀錄，**沒有任何一筆指向 `fr-q6`**。journal 裡沒有 `the array refused 'inherit_acl'` 這一行。在節點上，複製的 WWID 是 `2`＋它自己的 `serial_number`。之後請先移除 `pve-nim1-999-disk0` 上的那筆紀錄，再刪除 `fr-q6`。

| 您看到的 | 代表什麼 |
|---|---|
| `the array refused 'inherit_acl' on a clone` | 這個版本的 NimbleOS 不認得這個參數；每一個新的複製在外掛移除之前，都帶著範本的對應。請回報版本 |
| `Clone '...' was created with its parent's mappings, and ...` | 外掛沒辦法移除那些對應，已經把複製刪掉；請提供完整訊息 |

接著是刪除順序：

```bash
qm stop 1000
qm destroy 999      # 複製還存在時，預期會失敗
qm destroy 1000     # 先刪複製
qm destroy 999      # 再刪範本
```

第一個指令必須失敗，而且訊息帶著儲存伺服器的錯誤碼（`SM_snap_has_clone` 或 `SM_vol_has_clone`）與它送來的文字：請原封不動地提供，那就是外掛看到的錯誤本體（第 14 題）。如果成功了，代表群組刪掉了一個有複製依賴的磁碟區；請回報。

### N13. 刪掉一切，找出留下的東西

```bash
pvesm list nim1
multipath -ll
ls -l /dev/disk/by-id/ | grep -i <wwid>
nimget '/v1/volumes/detail'  | grep '"name": "pve-nim1-'
```

**預期**：群組上沒有這個儲存區留下的任何東西，沒有 multipath map，也沒有殘留的 `sd` 路徑。initiator group `pve-<cluster>-<node>` 會留著：外掛從不刪除 initiator group。

### N14. job 與錯誤本體（第 13、14 題）

```bash
journalctl -t pvedaemon -t pvestatd --since <開始時間> | grep -i 'array job'
nimget '/v1/jobs/detail?pageSize=50'
```

**預期**：沒有 `array job` 這一行。外掛會追蹤回 `202` 的請求所對應的 job，只有在 job 的結果是 `succeeded` 時才算完成；這裡出現的任何一行，都點出了哪個操作變成了 job。`jobs/detail` 是群組自己記下的內容；請提供。

### N15. 第二台節點（有的話）

同 MSA 部分的步驟 14。**預期**：遷移完成，磁碟區有指向兩台節點 initiator group 的存取控制紀錄。

### N16. 控制器切換（第 17 題），只在測試群組上

對一個測試磁碟區寫入（在一顆沒有資料的磁碟上執行 `dd if=/dev/zero of=/dev/mapper/<wwid> bs=1M oflag=direct`），並從 GUI 把群組切換到待命控制器。觀察 `journalctl -u multipathd -f`，計算所有路徑同時中斷的時間。

**預期**：I/O 暫停後恢復。drop-in 讓 I/O 排隊 `no_path_retry 30` 次檢查，以 multipath-tools 預設 5 秒的輪詢間隔計算約 150 秒，之後讓 I/O 失敗；絕不會無限期排隊。請回報所有路徑中斷的時間：那個數字由它決定。iSCSI 的話，也請比對切換前後的 `iscsiadm -m session -P 1`。

### 執行期間

讓儲存區保持設定狀態一天，觀察 `journalctl -t pvestatd -f | grep -i hpe`。**預期**：安靜無聲。值得回報的：

- `OUTAGE` 與 `RECOVERED`，和 MSA 一樣。群組只有一個浮動管理位址，所以控制器切換應該不會造成這兩者；
- 任何以 `Please report it.` 結尾的行：群組對某個有文件記載的篩選（`?name=`、`pool_id`、`vol_id`、存取控制紀錄清單）的解讀和文件不同，外掛改為讀取整份清單。功能正常，只是比較慢；這一行就是某個問題的答案；
- `SM_err_max_sessions_reached`，或原本正常的儲存區出現 401。

另外是工作階段：用步驟 N0 的函式，每隔一小時計算一次外掛的工作階段數（第 8 題）：

```bash
nimget /v1/tokens | grep -c '"app_name": "jt-pve-storage-hpe"'
```

數量必須持平；外掛會歸還它開出的每一個工作階段。數量持續增加就是要回報的缺陷，請附上增加期間 `ps -eo pid,ppid,etimes,cmd | grep [p]vestatd` 的輸出。

iSCSI 的話，每隔一小時看一次 `iscsiadm -m session -P 1` 與 `journalctl -k | grep -i iscsi`：群組的連線重新平衡開著時，它會不會切斷本外掛連到各資料位址的工作階段，就是第 16 題。

### 要回傳什麼

- 探測工具產生的壓縮檔，或已移除工作階段 token 的步驟 N0 擷取結果；
- 上面每一個步驟是否符合**預期**，不符合時附上輸出；
- 型號，以及 `groups.json` 中的 `version_current`；
- `pveversion -v | head -5` 與 `dpkg -l jt-pve-storage-hpe`；
- `journalctl -t pvestatd -t pvedaemon --since <開始時間> | grep -i hpe`；
- 群組同一時段的稽核與事件紀錄。
