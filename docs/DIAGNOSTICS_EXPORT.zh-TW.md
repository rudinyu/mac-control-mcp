# 離線匯出 mac_diagnostics

`scripts/export-diagnostics.py` 可將既有 `mac_diagnostics` 的 `structuredContent` 匯出成隱私過濾後的 JSON。它只讀取你提供的 JSON 或標準輸入，不會啟動 MCP server、瀏覽器或 GUI，也不會要求 TCC 權限。

```sh
python3 -B scripts/export-diagnostics.py --input diagnostics.json --output diagnostics-safe.json
```

也可以把 `structuredContent` JSON 直接送入標準輸入：

```sh
cat diagnostics.json | python3 -B scripts/export-diagnostics.py --output diagnostics-safe.json
```

輸入可為 `structuredContent` 本身，或含有 `structuredContent` 欄位的 MCP 結果物件。匯出器只重建目前支援的 `schema_version: 1` 欄位與列舉值；非白名單欄位會被丟棄。未知 schema、未知列舉值、重複 JSON 欄位或不完整報告會拒絕匯出。版本字串只接受短版號格式；匯出時移除 prerelease 與 build suffix，只保留數字核心（例如 `1.2.3-beta` 會成為 `1.2.3`），`unknown` 則保留。

輸入上限為 256 KiB，輸出上限為 16 KiB。使用 `--input` 時，輸入必須是一般檔案；檔案路徑中的 symlink 與 `..` 會被拒絕。輸出目錄必須已存在且路徑中不能有 symlink，輸出檔必須是新檔；既有檔案不會被覆寫。成功匯出的新檔權限固定為 `0600`。若權限設定、寫入或同步失敗，已建立的檔案會保留且內容可能不完整；重試時請指定新的檔名。錯誤訊息不會回報使用者提供的路徑或輸入內容。

匯出會保留 Safari `extension_connection_status: "unknown"`，並原樣保留匿名 `in_memory_registration_evidence` 三態：`unknown`、`no_peer_registered` 或 `peer_registered_unverified`。Safari poller 證據只是瞬時程序內計數狀態，不代表 extension 可達或在線；匯出器不會補入計數、連線狀態或推定結果。Helper 安裝版本和 App 驗證結果也維持未知，不能由離線匯出器補出或推定。
