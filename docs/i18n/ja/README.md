<p align="center">
  <img src="../../images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <a href="../../../README.md">简体中文</a>&nbsp;·&nbsp;<a href="../zh-Hant/README.md">繁體中文</a>&nbsp;·&nbsp;<strong>日本語</strong>&nbsp;·&nbsp;<a href="../ko/README.md">한국어</a> &emsp;
  <a href="../en/README.md">English</a>&nbsp;·&nbsp;<a href="../es/README.md">Español</a>&nbsp;·&nbsp;<a href="../ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="../ar/README.md">العربية</a>
</p>

<h1 align="center">成人向けコンテンツをまとめて検索・管理 · 18+</h1>

Eroko は iPhone・iPad 向けのオープンソースアプリです。複数のサイトから成人向けの動画・画像集・漫画・小説・音声作品を一括検索し、お気に入りや購読中の作品、読書の進み具合をひとつのライブラリで管理できます。

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.ipa"><strong>IPA&nbsp;をダウンロード&nbsp;0.12.4</strong></a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.sha256">SHA-256</a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/tag/v0.12.4">更新内容</a><br>
  <a href="PLATFORMS.md">インストールガイド</a> ·
  <a href="SITES.md">サイト一覧</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">問題を報告</a>
</p>

> 18 歳以上で、お住まいの地域の成人年齢に達した方のみご利用いただけます。コンテンツは外部サイトが保管・配信しています。現地の法令と各サイトの利用規約を守ってください。

<p align="center" dir="ltr">
  <a href="../../images/eroko/library.png"><img src="../../images/eroko/library.png" width="30%" alt="お気に入り"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/player.png"><img src="../../images/eroko/player.png" width="30%" alt="音声再生"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/downloads.png"><img src="../../images/eroko/downloads.png" width="30%" alt="オフライン用のダウンロード"></a>
</p>
<p align="center"><sub>お気に入り　·　音声再生　·　オフライン用のダウンロード<br>端末内のサンプルを使ってシミュレータで撮影した画面です。</sub></p>

## はじめに

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
[最新リリース](https://github.com/RickyUKI/Eroko/releases/latest) の「**Assets**」から未署名の IPA をダウンロードし、ご自身で署名してからインストールしてください。

アプリ内では「その他 → アプリの設定 → このアプリについて → アプリの更新を確認」を開きます。「IPAをダウンロード」をタップすると、検証後にファイルを保存または共有できます。

[Eroko 公式ソース](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) のリンクをコピーして Polaris、AltStore Classic、SideStore のいずれかに追加すると、アップデートの確認とインストールができます。

> 更新前にライブラリをバックアップしてください。上書きインストールには、前回と同じ署名 ID とアプリ識別子を使用します。ダウンロード済みのメディアはバックアップに含まれません。

<details>
<summary><strong>iOS 17 · iPadOS 17 · macOS 14+</strong></summary>

iOS 17 または iPadOS 17 では [0.12.3 の IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3) をダウンロードしてください。Mac ではソースを [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) に切り替え、[同バージョンのビルドガイド](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)に沿って Xcode で実行先に Mac を選び、ビルドしてください。

</details>

## Eroko の使い方

- **サイトを選ぶ**　「サイト管理」で使いたいサイトを有効にし、表示順を変更できます。互換性のあるプラグインは「更新を確認」から個別に更新できます。
- **複数のサイトを検索する**　「見つける」で作品名・タグ・番号を入力して検索します。ランキングからも作品の詳細やプレビューを確認できます。
- **作品の更新を追う**　サイトをまたいで作品を同じお気に入りグループにまとめ、「ライブラリの更新」で新着の章を確認できます。ダウンロードした作品はオフラインでも開けます。
- **購読**　「見つける → 購読」でチャンネル、クリエイター、キーワードを登録できます。対象はサイトによって異なります。
- **外観**　「その他 → アプリの設定 → 外観」でライトモードとダークモードを切り替えたり、アクセントカラーをプレビューしたりできます。「システムに合わせる」にも戻せます。
- **プライバシーを設定する**　「その他」でシークレットモードを切り替えます。「プライバシーとセキュリティ」では表紙をぼかしたり、「画面のプライバシー保護」で内容を隠す際にアプリもロックするかどうかを選んだりできます。通常のスクリーンショットは撮影できます。

## よくある質問

<details>
<summary><strong>サイトの更新にはアプリの再インストールが必要ですか？</strong></summary>

互換性のあるプラグインは個別に更新できます。配布元とバージョンを確認してからインストールしてください。サイト、画像検索、作品情報の各プラグインは[別々のブランチ](../../EROKO.md#独立站点更新)から配布されます。手動で追加したサイトでは元の更新先を使います。0.10.6 以前の場合は、先にアプリを更新してください。

0.12.4 には、通常のサイト用に 86 個、画像検索用に 8 個、作品情報とランキング用に 9 個のプラグインが含まれます。

</details>

<details>
<summary><strong>サイトで認証やログインを求められたら？</strong></summary>

**サイトの確認**　「確認する」をタップし、画面の案内に従います。確認が済むと自動で元の画面に戻ります。画面が変わらない場合は右上の更新ボタンをタップしてください。サイトが表示されて「元の内容を再読み込み」が出たら、タップして再試行できます。

**ログイン**　「その他 → サイトアカウントの管理」でサイトを選びます。「ウェブでログイン」がある場合は、ログイン後に「完了」をタップしてください。それ以外はサイトごとの案内に従います。

</details>

<details>
<summary><strong>Telegram にログインしても参加中のチャンネルが表示されないのはなぜですか？</strong></summary>

ログインだけでは購読に追加されません。「見つける → 購読 → 参加済みまたはフォロー中 → Telegram」で「Telegramを開く」をタップし、参加中のチャンネルやグループを開いて「購読を追加」を選びます。非公開チャンネルやグループでは、確認後にこの端末の Telegram セッションを使い、最近のメッセージを購読画面に一時表示します。メッセージが既読になる場合があります。

</details>

<details>
<summary><strong>ライブラリをバックアップ・復元するには？</strong></summary>

「その他 → アプリの設定 → ストレージ → バックアップと復元」で「バックアップを作成」をタップします。機種変更時は「ローカルバックアップ」の「共有」で `.parkbak` ファイルを新しい端末に送り、「ファイルから復元」を選びます。

手動バックアップは標準でパスワードを使って暗号化します。サイトのアカウントや Cookie を含む場合は暗号化が必須です。自動バックアップは端末の鍵で暗号化され、元の端末でのみ復元できます。復元時にはお気に入りと進捗を統合し、バックアップに含まれる設定やサイトのログイン・確認状態を上書きします。期限切れや端末に紐づくセッションは再認証が必要な場合があります。

ダウンロード済みのファイル、AI サービスの API キー、オンラインゲームのセーブデータは対象外です。ゲーム内の個別エクスポートは `localStorage` のみで、`IndexedDB` は含まず、暗号化されません。暗号化していないバックアップにはキャラクターや会話が含まれることがあります。アプリを更新しても古いファイルは暗号化されないため、大切に保管してください。

</details>

<details>
<summary><strong>どのデータが外部に送信されますか？</strong></summary>

横断検索では、検索候補を提供するサイトに、検索を確定する前に入力内容が送信される場合があります。シークレットモードでは購読、書庫、アプリの更新の自動チェックを一時停止しますが、サイトへの通信は行われます。

画像逆検索では選択したサービスに画像を送信します。端末内の画像検索履歴は暗号化されません。手動ログイン時はパスワードや Cookie が表示される場合があるため、画面共有にご注意ください。

「酒場」は返信を生成する際に、メッセージ、会話履歴、キャラクター設定、ペルソナ、条件に一致した世界設定集の項目を指定の AI サービスに送信します。料金が発生する場合があります。シークレットモードでもこれらの情報は送信されますが、会話は自動保存されません。

</details>

## ドキュメントとソースコード

[更新履歴](https://github.com/RickyUKI/Eroko/releases) · [ビルドとテスト](../../BUILD_APPLE.md) · [プラグイン API](SOURCE_API.md) · [ログガイド](DIAGNOSTICS.md) · [ソースをダウンロード](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko は [twobirdsfly 氏のプロジェクト](../../../README.upstream.md) をもとに再構築し、現在は [RickyUKI](https://github.com/RickyUKI) が単独でメンテナンスしています。原作者と貢献者の皆さまに感謝します。

[AGPL-3.0-only](../../../LICENSE) · [変更に関する声明](../../../NOTICE.md) · [サードパーティのライセンス](../../licenses/README.md) · [素材のクレジット](../../media/CREDITS.md)
