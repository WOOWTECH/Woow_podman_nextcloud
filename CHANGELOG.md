# 變更紀錄

這個 repo 沒有自己的版本號：版本就是 `quadlet/nextcloud-app.container` 釘選的 Nextcloud 映像
（目前 35.0.3）。最新的變更在最上面。

## 未發布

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
- **預設電話地區**：新的環境變數 `WOOW_DEFAULT_PHONE_REGION`（新安裝預設 `TW`）。新的
  `config/woow-before-starting.sh` 掛進映像的 `before-starting` hook 資料夾，每次啟動 app 容器時以
  `occ` 把它寫進 `config.php` 的 `default_phone_region`；留空則不管理。hook 的任何錯誤都只記錄、
  不會讓容器啟動失敗。
- 更新後第一次執行 `scripts/install.sh` 會重新啟動 `nextcloud-app.service` 一次（unit 多了 hook 的掛載）。
