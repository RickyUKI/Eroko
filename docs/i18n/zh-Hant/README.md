<p align="center">
  <img src="../../images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <a href="../../../README.md">简体中文</a>&nbsp;·&nbsp;<strong>繁體中文</strong>&nbsp;·&nbsp;<a href="../ja/README.md">日本語</a>&nbsp;·&nbsp;<a href="../ko/README.md">한국어</a> &emsp;
  <a href="../en/README.md">English</a>&nbsp;·&nbsp;<a href="../es/README.md">Español</a>&nbsp;·&nbsp;<a href="../ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="../ar/README.md">العربية</a>
</p>

<h1 align="center">成人內容整合 · 18+</h1>

Eroko 是一款適用於 iPhone 和 iPad 的開源應用程式。你可以跨站搜尋成人影片、圖集、漫畫、小說和音聲，在同一個書庫管理收藏、訂閱與閱讀進度。

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>下載&nbsp;IPA</strong></a> ·
  <a href="PLATFORMS.md">安裝指南</a> ·
  <a href="SITES.md">站點目錄</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">回報</a>
</p>

> 僅限年滿 18 歲且達到所在地法定成年年齡的使用者。內容由第三方網站提供與託管，請遵守當地法律與各網站的使用規則。

<p align="center" dir="ltr">
  <a href="../../images/eroko/library.png"><img src="../../images/eroko/library.png" width="30%" alt="收藏書庫"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/player.png"><img src="../../images/eroko/player.png" width="30%" alt="音訊播放"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/downloads.png"><img src="../../images/eroko/downloads.png" width="30%" alt="離線下載"></a>
</p>
<p align="center"><sub>收藏書庫　·　音訊播放　·　離線下載<br>模擬器截圖，使用本機範例內容</sub></p>

## 快速上手

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
從[最新發行版](https://github.com/RickyUKI/Eroko/releases/latest)的 **Assets** 下載尚未簽署的 IPA，自行簽署後安裝。

也可以複製 [Eroko 官方軟體源](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) 的連結，加入 Polaris、AltStore Classic 或 SideStore，查看並安裝更新。

**iOS 17 · iPadOS 17 · macOS 14+**<br>
iOS 17 和 iPadOS 17 請下載 [0.12.3 的 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3)。Mac 使用者請先切換至 [v0.12.3 原始碼](https://github.com/RickyUKI/Eroko/tree/v0.12.3)，再依照[該版建置指南](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)，在 Xcode 中選擇 Mac 為目標進行建置。

> 更新前請先備份書庫。覆蓋安裝時請沿用原本的簽署身分和應用程式識別碼。書庫備份不含已下載的媒體檔案。

## 主要功能

- **選擇站點**　在「站點管理」啟用常用站點並調整順序。相容的外掛可透過「檢查更新」單獨更新。
- **跨站搜尋**　在「發現」輸入作品名稱、標籤或編號，也可以從排行榜查看作品詳情和預覽。
- **收藏與追蹤**　將不同站點的作品加入同一個收藏群組，在「書庫更新」查看新章節。下載後的作品也可以離線開啟。
- **隱私設定**　在「我的」切換無痕模式。在「隱私與安全」中可開啟模糊封面，並透過「螢幕隱私保護」選擇只隱藏內容或同時鎖定應用程式。

## 常見問題

<details>
<summary><strong>更新站點需要重新安裝應用程式嗎？</strong></summary>

相容的外掛可以單獨更新。請先核對來源與版本，再確認安裝。站點、反搜與資料外掛各有[獨立的發佈分支](../../EROKO.md#独立站点更新)，手動新增的站點仍沿用原本的更新網址。使用 0.10.6 或更早版本時，請先更新應用程式。

</details>

<details>
<summary><strong>站點要求驗證或登入時該怎麼辦？</strong></summary>

點選提示旁的「前往確認」，依照原站網頁的指示完成驗證。如果網頁已正常顯示卻沒有自動返回，請點選「重新讀取原內容」。需要登入時，可在支援的站點選擇「網頁登入」。各站點支援的播放、訂閱與下載功能有所不同。

</details>

<details>
<summary><strong>如何備份與還原書庫？</strong></summary>

在「我的 → 應用程式設定 → 儲存空間 → 備份與恢復」匯出或還原 `.parkbak` 檔案。還原時會合併現有資料。包含站點帳號或 Cookie 的備份必須加密。手動備份預設以密碼加密，自動備份則使用本機金鑰。

書庫備份不含下載檔案、AI 模型的 API 金鑰或線上遊戲存檔。遊戲內可單獨匯入與匯出 `localStorage` 資料，範圍不含 `IndexedDB`，匯出檔案未加密。

移轉後，已過期或綁定原裝置的登入狀態可能需要重新驗證。未加密的備份可能包含角色與對話紀錄，請妥善保管。升級不會加密舊檔。

</details>

<details>
<summary><strong>哪些資料會傳送給第三方？</strong></summary>

圖片反搜會將圖片傳送至所選服務。本機的反搜紀錄未加密。手動登入時，畫面會顯示密碼和 Cookie，請留意螢幕分享。

「線上搜尋聯想」預設關閉。開啟後，站點可能在你送出搜尋前收到輸入內容。無痕模式會關閉線上搜尋聯想，並暫停自動檢查訂閱、書庫與版本更新。

酒館產生回覆時，會將訊息、對話紀錄、角色設定、使用者人格和符合條件的世界書內容傳送至所選的 AI 服務，可能產生費用。無痕模式下仍會傳送這些資料，但不會自動儲存對話。

</details>

## 文件與開源資訊

[版本紀錄](https://github.com/RickyUKI/Eroko/releases) · [建置指南](../../BUILD_APPLE.md) · [外掛介面](SOURCE_API.md) · [日誌](DIAGNOSTICS.md) · [原始碼](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko 由 [RickyUKI](https://github.com/RickyUKI) 獨立維護，根據 [twobirdsfly 的原始專案](../../../README.upstream.md) 重構。感謝原作者與所有貢獻者。

[AGPL-3.0-only](../../../LICENSE) · [修改聲明](../../../NOTICE.md) · [第三方授權條款](../../licenses/README.md) · [素材署名](../../media/CREDITS.md)
