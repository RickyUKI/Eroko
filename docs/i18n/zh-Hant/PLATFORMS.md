# Eroko · 平台與安裝

[Eroko](README.md) · [下載 IPA](https://github.com/RickyUKI/Eroko/releases/latest)

## iPhone / iPad

iOS 17+ · iPadOS 17+

請自行簽署 IPA 後安裝。更新前先備份書庫，並沿用原本的簽署身分和應用程式識別碼，以保留資料存取權。

系統可能暫停背景下載和錄製。支援的媒體格式視系統和站點而定。HLS 離線儲存會在裝置上保留播放清單和分段。

## Mac

macOS 14+ · [Xcode](../../BUILD_APPLE.md)

請在 Xcode 選擇 Eroko 方案和 Mac 作為執行目標，從原始碼建置。

## 應用程式更新

前往「我的 → 應用程式設定 → 關於 → 檢查軟體更新」，查詢 Eroko 官方軟體來源的最新穩定版。有新版本時可查看更新說明，也可開啟官方發布頁。更新前請先備份書庫。

- 在 iPhone 或 iPad 上點選「下載 IPA」，即可在應用程式內下載。驗證通過後可儲存或分享檔案，安裝前請自行簽署。
- 只有在 Eroko 偵測到自己正在 LiveContainer 中執行時，才會顯示「透過 LiveContainer 更新」。確認後，Eroko 會複製官方 IPA 連結並嘗試開啟 LiveContainer。在 LiveContainer 中點選「+」，選擇從網址安裝，貼上連結並確認取代原本的 Eroko。

「啟動時檢查軟體更新」預設關閉。開啟後，應用程式在無痕模式下仍會略過自動檢查。

## 站點目錄

開啟自動檢查後，每次進入「站點管理」都會檢查更新。請核對來源和版本，再確認安裝。相容的外掛可以獨立更新。

[站點目錄](SITES.md) · [外掛 API](SOURCE_API.md)
