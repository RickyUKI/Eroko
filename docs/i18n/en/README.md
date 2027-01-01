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
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.ipa"><strong>Download&nbsp;IPA&nbsp;0.12.4</strong></a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.sha256">SHA-256</a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/tag/v0.12.4">Release&nbsp;notes</a><br>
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

In Eroko, open **More → App settings → About → Check app updates**. Tap **Download IPA** to save or share the file after verification.

To track and install updates, copy the [official Eroko source URL](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) into Polaris, AltStore Classic or SideStore.

> Back up your library before upgrading. Keep the same signing identity and app identifier when you install over an existing copy. Library backups exclude downloaded media.

<details>
<summary><strong>iOS 17 · iPadOS 17 · macOS 14+</strong></summary>

For iOS 17 or iPadOS 17, download the [0.12.3 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3). For Mac, check out [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) and follow its [build guide](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建) with Mac selected as the destination in Xcode.

</details>

## Using Eroko

- **Choose sites** · Go to More → Manage sites to enable and reorder sites. Select Check for updates to update compatible plugins independently of the app.
- **Search across sites** · Search by title, tag or code in Discover, or browse rankings for details and previews.
- **Follow updates** · Group favorites from different sites together and check Library updates for new chapters. Download works for offline use where supported.
- **Subscriptions** · Open Discover → Subscriptions to follow channels, creators or keywords where supported.
- **Appearance** · Open More → App settings → Appearance to switch between light and dark modes, preview accent colors or restore the system default.
- **Control your privacy** · Turn on Incognito mode in More. Under Privacy & security, you can blur covers and use Screen privacy to hide content with or without locking the app. You can still take screenshots.

## Frequently asked questions

<details>
<summary><strong>Do site updates require reinstalling Eroko?</strong></summary>

Compatible plugins update independently. Review the source and version before confirming. Site, image search and metadata plugins use [separate release branches](../../EROKO.md#独立站点更新). Manually added sites keep their original update URLs. If you use 0.10.6 or earlier, update the app first.

Version 0.12.4 includes 86 site plugins, 8 for reverse image search and 9 for metadata and rankings.

</details>

<details>
<summary><strong>What if a site asks me to verify access or sign in?</strong></summary>

**Site verification** · Tap **Confirm access** and follow the instructions. Eroko returns automatically after verification. If the page stalls, tap refresh at the top right. If the site has loaded and **Read original content again** appears, tap it to retry.

**Account sign-in** · Select a site in **More → Manage site accounts**. If it offers **Sign in on the web**, sign in and tap **Done**. Otherwise, follow the site's sign-in instructions.

</details>

<details>
<summary><strong>Why don't my Telegram channels appear after I sign in?</strong></summary>

Signing in doesn’t import channels. Go to **Discover → Subscriptions → Joined or followed → Telegram** and tap **Open Telegram**. Open a channel or group you belong to and tap **Add subscription**. With your confirmation, Eroko uses your Telegram session on this device to show recent messages from private channels and groups temporarily. Telegram may mark them as read.

</details>

<details>
<summary><strong>How do I back up and restore my library?</strong></summary>

Go to More → App settings → Storage → Backup and restore and tap **Create backup**. To move your library, tap **Share** under **Local backup**, transfer the `.parkbak` file and choose **Restore from file** on the new device.

Manual backups use password encryption by default. Encryption is required for site accounts or cookies. Automatic backups use a device key and can only be restored on the original device. Restoring merges favorites and progress. Any settings or site sessions in the backup replace their current counterparts. Expired or device-bound sessions may need verification again.

Backups exclude downloads, AI service API keys and online game saves. The separate, unencrypted in-game export includes `localStorage` but excludes `IndexedDB`. Keep unencrypted backups private. They can contain characters and chats. App updates leave older files unencrypted.

</details>

<details>
<summary><strong>What data goes to third parties?</strong></summary>

When you search across sites, sites that offer suggestions may receive what you type before you submit the search. Incognito mode pauses automatic checks for subscription, library and app updates. It still allows requests to sites.

Image search sends your image to the service you choose. Local image search history is unencrypted. Passwords and cookies may be visible during manual sign-in. Take care when sharing your screen.

To generate replies, Tavern sends your messages, chat history, character definitions, persona and matching lorebook entries to your chosen AI service. Charges may apply. Incognito mode prevents automatic chat saves but still sends this context.

</details>

## Documentation and source code

[Release history](https://github.com/RickyUKI/Eroko/releases) · [Build and test](../../BUILD_APPLE.md) · [Plugin API](SOURCE_API.md) · [Log guide](DIAGNOSTICS.md) · [Download source](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko is based on [the original project by twobirdsfly](../../../README.upstream.md) and independently maintained by [RickyUKI](https://github.com/RickyUKI). Thanks to the original author and all contributors.

[AGPL-3.0-only](../../../LICENSE) · [Notice of changes](../../../NOTICE.md) · [Third-party licenses](../../licenses/README.md) · [Media credits](../../media/CREDITS.md)
