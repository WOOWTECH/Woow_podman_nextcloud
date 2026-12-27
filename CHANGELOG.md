# 變更紀錄

這個 repo 沒有自己的版本號：版本就是 `quadlet/nextcloud-app.container` 釘選的 Nextcloud 映像
（目前 35.0.3）。最新的變更在最上面。

## 未發布

- 設定引擎 2.0.8（與 Woow_cockpit `app-settings/` 逐位元組相同，測試釘選 SHA-256）：設定變更的 `try-restart` 回報成功後，再觀察服務 15 秒；服務在這段時間停止、失敗，或被 systemd 反覆重新啟動（例如新設定讓應用一啟動就結束），也算套用失敗並自動回退（2.0.7 看不到這種情況）。有服務重新啟動的套用因此多花約 15 秒。設定頁「等待重新啟動」的提示不再列出主機上沒有的服務，也不列計時器執行的一次性工作。從 2.0.4 升上來，一併帶入 2.0.5–2.0.7：自訂環境變數名稱也以正規形式比對（受保護的名稱換成不同大小寫或 `__` 數量仍會拒絕，2.0.5）、首次安裝欄位的保護（2.0.6）、secret 還不存在時 `podman secret create` 不加 `--replace`（podman 4.9.3 會拒絕），以及背景套用失敗時把這次改過的 env 鍵改回原值並重新套用、頁面顯示「已回退」（2.0.7）。需要認得引擎 2.0.8 的 Cockpit（`BOUND_REPLAY_ENGINES` 含 2.0.8），請先更新 Cockpit 再更新這個套件。

- `tests/smoke.sh`：Redis 主機檢查也接受 `tcp://nextcloud-redis`。35.0.3 映像的 `config/redis.config.php`（nextcloud/docker 580999b9）會在 `REDIS_HOST` 前加上 `tcp://`，舊的檢查因此判定失敗，讓全新安裝、設定頁套用「線上文件」兩欄（重跑安裝程式）回報結束碼 1，`scripts/upgrade.sh` 也會在煙霧測試失敗後自動回退。其他主機或協定（`tls://`、`unix://`、別的容器）仍判定失敗。新增 `tests/redis-host.sh`（scripts-ci）。

- Settings engine 2.0.4 candidate: refuse settings, actions and retries when systemd state cannot be confirmed, before writing settings or starting a job; pinned by SHA-256.

- Settings engine 2.0.3 candidate (Woow_cockpit commit `07c1731e0087e78274d846d540e377fc8159e379`): bound replay checks the observed run ID under the settings lock; new run IDs include random entropy. Legacy unbound replay remains available to old clients.

- **Cockpit 設定頁**：「工具 → 應用軟體 → Nextcloud → 設定」可以直接修改這個套件的設定，項目與說明
  和 Home Assistant 外掛、PaaS 對齊（三平台設定對齊）：
  - PHP 記憶體上限、上傳大小上限、預設電話地區：存好後重新啟動 Nextcloud。
  - 線上文件（Collabora）與進階的「線上文件網址」：重新執行 `scripts/install.sh`。線上文件開啟後不能
    在設定頁關閉：安裝程式會拒絕，並把設定改回開啟。
  - 進階：強制使用的通訊協定（`OVERWRITEPROTOCOL`）、背景工作使用的網址（`OVERWRITECLIURL`）、信任的
    反向代理（`TRUSTED_PROXIES`）。
  - 維護動作「設定線上文件」：執行 `scripts/configure-office.sh`（線上文件開啟後才能用）。
  - 時區與寄信不做成設定，請在 Nextcloud 的「管理設定」裡設定。
- 新增 `scripts/settings.py`、`scripts/lib/woow_app_settings.py`（WOOWTECH 應用設定引擎 2.0.1，原樣
  複製自 Woow_cockpit，不在這裡修改）與 `config/settings.json`（欄位清單）。`scripts/install.sh` 每次
  執行都會寫入 `~/.config/nextcloud/package-dir`，設定頁靠它找到這份 checkout。
- 設定引擎更新為 2.0.2（與 Woow_cockpit `app-settings/` 逐位元相同，測試釘住新的 SHA-256）：超過 2^53 的數字直接拒絕，不會再讓設定頁讀取失敗；podman 出錯時密碼欄顯示「無法確認」（`secret-unknown`），不再當成未設定，清除時也會拒絕；套用前先檢查整個請求與每個要改寫的 env 檔，之後的步驟失敗時逐項說明哪些已保存（`partial`），已保存的部分按「重新套用」即可生效；「重新套用」會再問一次原本要確認的事（`{"confirm": true}`）。測試用的假 podman 對不存在的 secret 改用 podman 自己的「no such secret」訊息回答。
- **預設電話地區**：新的環境變數 `WOOW_DEFAULT_PHONE_REGION`（新安裝預設 `TW`）。新的
  `config/woow-before-starting.sh` 掛進映像的 `before-starting` hook 資料夾，每次啟動 app 容器時以
  `occ` 把它寫進 `config.php` 的 `default_phone_region`；留空則不管理。hook 的任何錯誤都只記錄、
  不會讓容器啟動失敗。
- 更新後第一次執行 `scripts/install.sh` 會重新啟動 `nextcloud-app.service` 一次（unit 多了 hook 的掛載）。
