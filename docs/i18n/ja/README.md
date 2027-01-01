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
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>IPA&nbsp;をダウンロード</strong></a> ·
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

[Eroko 公式ソース](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) のリンクをコピーして Polaris、AltStore Classic、SideStore のいずれかに追加すると、アップデートの確認とインストールができます。

**iOS 17 · iPadOS 17 · macOS 14+**<br>
iOS 17 または iPadOS 17 では [0.12.3 の IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3) をダウンロードしてください。Mac ではソースを [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) に切り替え、[同バージョンのビルドガイド](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)に沿って Xcode で実行先に Mac を選び、ビルドしてください。

> 更新前にライブラリをバックアップしてください。上書きインストールには、前回と同じ署名 ID とアプリ識別子を使用します。ダウンロード済みのメディアはバックアップに含まれません。

## Eroko の使い方

- **サイトを選ぶ**　「サイト管理」で使いたいサイトを有効にし、表示順を変更できます。互換性のあるプラグインは「更新を確認」から個別に更新できます。
- **複数のサイトを検索する**　「見つける」で作品名・タグ・番号を入力して検索します。ランキングからも作品の詳細やプレビューを確認できます。
- **作品の更新を追う**　サイトをまたいで作品を同じお気に入りグループにまとめ、「ライブラリの更新」で新着の章を確認できます。ダウンロードした作品はオフラインでも開けます。
- **プライバシーを設定する**　「その他」でシークレットモードを切り替えます。「プライバシーとセキュリティ」では表紙をぼかしたり、「画面のプライバシー保護」で内容を隠す際にアプリもロックするかどうかを選んだりできます。

## よくある質問

<details>
<summary><strong>サイトの更新にはアプリの再インストールが必要ですか？</strong></summary>

互換性のあるプラグインは個別に更新できます。配布元とバージョンを確認してからインストールしてください。サイト、画像検索、作品情報の各プラグインは[別々のブランチ](../../EROKO.md#独立站点更新)から配布されます。手動で追加したサイトでは元の更新先を使います。0.10.6 以前の場合は、先にアプリを更新してください。

</details>

<details>
<summary><strong>サイトで認証やログインを求められたら？</strong></summary>

案内の横にある「確認する」をタップし、サイトの指示に従って認証してください。ページが表示されてもアプリに戻らない場合は「元の内容を再読み込み」をタップします。ログインが必要な場合は、対応サイトで「ウェブでログイン」を選びます。再生・購読・ダウンロードなどの対応状況はサイトによって異なります。

</details>

<details>
<summary><strong>ライブラリをバックアップ・復元するには？</strong></summary>

「その他 → アプリの設定 → ストレージ → バックアップと復元」で `.parkbak` ファイルを保存・復元できます。復元時は既存のデータと統合されます。サイトのアカウントや Cookie を含める場合は暗号化が必須です。手動バックアップは標準でパスワードを使い、自動バックアップは端末の鍵で暗号化します。

ダウンロード済みのファイル、AI モデルの API キー、オンラインゲームのセーブデータは含まれません。ゲーム内で個別に移行できるのは `localStorage` のみで、`IndexedDB` は対象外です。書き出したゲームのデータは暗号化されません。

移行後、期限切れのセッションや端末に紐づくセッションは再認証が必要な場合があります。暗号化されていないバックアップにもキャラクターや会話が含まれることがあります。アプリを更新しても古いファイルは暗号化されないため、安全に保管してください。

</details>

<details>
<summary><strong>どのデータが外部に送信されますか？</strong></summary>

画像逆検索では選択したサービスに画像を送信します。端末内の画像検索履歴は暗号化されません。手動ログイン時はパスワードや Cookie が表示されるため、画面共有にご注意ください。

「オンライン検索候補」は初期設定でオフです。有効にすると、検索を確定する前に入力内容がサイトに送信される場合があります。シークレットモードではオンライン検索候補を無効にし、購読、書庫、バージョン更新の自動チェックを一時停止します。

「酒場」は返信を生成する際に、メッセージ、会話履歴、キャラクター設定、ペルソナ、条件に一致した世界設定集の項目を指定の AI サービスに送信します。料金が発生する場合があります。シークレットモードでもこれらの情報は送信されますが、会話は自動保存されません。

</details>

## ドキュメントとソースコード

[更新履歴](https://github.com/RickyUKI/Eroko/releases) · [ビルドとテスト](../../BUILD_APPLE.md) · [プラグイン API](SOURCE_API.md) · [ログガイド](DIAGNOSTICS.md) · [ソースをダウンロード](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko は [twobirdsfly 氏のプロジェクト](../../../README.upstream.md) をもとに再構築し、現在は [RickyUKI](https://github.com/RickyUKI) が単独でメンテナンスしています。原作者と貢献者の皆さまに感謝します。

[AGPL-3.0-only](../../../LICENSE) · [変更に関する声明](../../../NOTICE.md) · [サードパーティのライセンス](../../licenses/README.md) · [素材のクレジット](../../media/CREDITS.md)
