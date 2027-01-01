<p align="center">
  <img src="../../images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <a href="../../../README.md">简体中文</a>&nbsp;·&nbsp;<a href="../zh-Hant/README.md">繁體中文</a>&nbsp;·&nbsp;<a href="../ja/README.md">日本語</a>&nbsp;·&nbsp;<a href="../ko/README.md">한국어</a> &emsp;
  <strong>English</strong>&nbsp;·&nbsp;<a href="../es/README.md">Español</a>&nbsp;·&nbsp;<a href="../ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="../ar/README.md">العربية</a>
</p>

<h1 align="center">Adult content aggregator · 18+</h1>

Eroko is an open-source app for iPhone and iPad. Search multiple sites for adult videos, galleries, comics, novels and audio, then manage favorites, subscriptions and reading progress in one library.

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>Download&nbsp;IPA</strong></a> ·
  <a href="PLATFORMS.md">Install</a> ·
  <a href="SITES.md">Sites</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">Feedback</a>
</p>

> You must be at least 18 and of legal age where you live. Third-party sites provide and host the content. Follow local laws and each site's terms of use.

<p align="center" dir="ltr">
  <a href="../../images/eroko/library.png"><img src="../../images/eroko/library.png" width="30%" alt="Library"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/player.png"><img src="../../images/eroko/player.png" width="30%" alt="Audio player"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/downloads.png"><img src="../../images/eroko/downloads.png" width="30%" alt="Offline downloads"></a>
</p>
<p align="center"><sub>Library　·　Audio player　·　Offline downloads<br>Simulator screenshots with local sample content</sub></p>

## Get started

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
Download the unsigned IPA from **Assets** in the [latest release](https://github.com/RickyUKI/Eroko/releases/latest). Sign it before installing it on your device.

To track and install updates, copy the [official Eroko source URL](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) into Polaris, AltStore Classic or SideStore.

**iOS 17 · iPadOS 17 · macOS 14+**<br>
For iOS 17 or iPadOS 17, download the [0.12.3 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3). For Mac, check out [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) and follow its [build guide](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建) with Mac selected as the destination in Xcode.

> Back up your library before upgrading. Keep the same signing identity and app identifier when you install over an existing copy. Library backups exclude downloaded media.

## Using Eroko

- **Choose sites** · Go to More → Manage sites to enable and reorder sites. Select Check for updates to update compatible plugins independently of the app.
- **Search across sites** · Search by title, tag or code in Discover, or browse rankings for details and previews.
- **Follow updates** · Group favorites from different sites together and check Library updates for new chapters. Download works for offline use where supported.
- **Control your privacy** · Turn on Incognito mode in More. Under Privacy & security, you can blur covers and use Screen privacy to hide content with or without locking the app.

## Frequently asked questions

<details>
<summary><strong>Do site updates require reinstalling Eroko?</strong></summary>

Compatible plugins update independently. Review the source and version before confirming. Site, image search and metadata plugins use [separate release branches](../../EROKO.md#独立站点更新). Manually added sites keep their original update URLs. If you use 0.10.6 or earlier, update the app first.

</details>

<details>
<summary><strong>What if a site asks me to verify access or sign in?</strong></summary>

Select **Confirm access** and follow the instructions on the site. If the page loads but you are still in the browser, select **Read original content again**. For sites that support it, use **Sign in on the web** to log in. Playback, subscriptions and downloads vary by site.

</details>

<details>
<summary><strong>How do I back up and restore my library?</strong></summary>

Go to More → App settings → Storage → Backup and restore to export or restore a `.parkbak` file. Restoring merges favorites and progress and replaces the settings you select. Backups with site accounts or cookies require encryption. Manual backups use password encryption by default. Automatic backups use a local key.

Library backups exclude downloaded files, AI service API keys and online game saves. The separate in-game export includes only `localStorage`, excludes `IndexedDB` and is unencrypted.

Expired or device-bound sessions may require verification again after a transfer. Keep unencrypted backups private. They may include characters and chats, and upgrading the app leaves older files unencrypted.

</details>

<details>
<summary><strong>What data goes to third parties?</strong></summary>

Image search sends your image to the service you choose. Local image search history is unencrypted. Passwords and cookies can be visible during manual sign-in. Be careful when sharing your screen.

Online suggestions are off by default. When enabled, sites may receive text before you submit a search. Incognito mode turns off online suggestions and pauses automatic checks for subscriptions, library changes and updates.

To generate replies, Tavern sends your messages, chat history, character definitions, persona and matching lorebook entries to your chosen AI service. Charges may apply. Incognito mode prevents automatic chat saves but still sends this context.

</details>

## Documentation and source code

[Release history](https://github.com/RickyUKI/Eroko/releases) · [Build and test](../../BUILD_APPLE.md) · [Plugin API](SOURCE_API.md) · [Log guide](DIAGNOSTICS.md) · [Download source](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko is based on [the original project by twobirdsfly](../../../README.upstream.md) and independently maintained by [RickyUKI](https://github.com/RickyUKI). Thanks to the original author and all contributors.

[AGPL-3.0-only](../../../LICENSE) · [Notice of changes](../../../NOTICE.md) · [Third-party licenses](../../licenses/README.md) · [Media credits](../../media/CREDITS.md)
