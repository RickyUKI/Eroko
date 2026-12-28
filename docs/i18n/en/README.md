[简体中文](../../../README.md) · [繁體中文](../zh-Hant/README.md) · [日本語](../ja/README.md) · [한국어](../ko/README.md) · [English](README.md) · [Español](../es/README.md) · [Русский](../ru/README.md) · [العربية](../ar/README.md)

<p align="center"><img src="../../images/eroko/cover.svg" alt="Eroko · iPhone · iPad · Mac" width="100%"></p>

<h1 align="center">Adult content aggregator · 18+</h1>

Eroko is an open-source app for discovering and organizing adult content on **iPhone, iPad and Mac**. Site plugins let you search across multiple sources for videos, comics, novels and audio, browse rankings, and keep favorites and subscriptions in one place. Privacy options include blurred covers and an app lock.

> **Adults only.** You must be at least 18 and of legal age in your jurisdiction. Third-party sites provide and host the content. Follow local laws and each site's terms of use.

[Download IPA](https://github.com/RickyUKI/Eroko/releases/latest) · [Platforms and installation](PLATFORMS.md) · [Site catalog](SITES.md) · [Report an issue](https://github.com/RickyUKI/Eroko/issues)

## Download and platforms

**iPhone / iPad** · iOS 17+ · iPadOS 17+

Sign the IPA before installing it. Back up your library before upgrading and keep the same signing identity and app identifier to retain access to your data.

**Mac** · macOS 14+ · [Xcode](../../BUILD_APPLE.md)

Build Eroko from source in Xcode using the Eroko scheme and a Mac destination.

When automatic checks are on, Eroko looks for plugin updates each time you open site management. Review the source and version, then confirm installation. Compatible plugins can update independently of the app.

## Get started

1. In Discover, choose a category and browse sites, or search by work, tag, link or video code.
2. Open a work to read or watch. Add it to Favorites, or download it for offline use.

## Video controls and iPhone Duo

- **Video gestures** · Double-tap the left or right side to skip back or ahead 10 seconds. Double-tap the center to pause or resume. Drag across the video to preview a time, then release to jump there. In posts with multiple attachments, swiping switches items. Use the timeline or enter full screen to seek.
- **Full screen** · On iPhone, including the outer display of iPhone Duo, tapping full screen in portrait requests landscape. The inner display follows the system orientation.
- **Partially folded** · With a horizontal fold and enough space, the video sits above the controls. With a vertical fold, the video fills the screen and the controls stay clear of the crease.
- **Comics** · In page mode, enable “Show two pages when unfolded” to see a spread when space allows. Switching between one and two pages keeps your place.

## Limitations and FAQ

Tavern sends messages, chat history, character definitions, your persona and matching lorebook entries to your chosen AI service. Charges may apply. Incognito chats are not saved automatically, but generating a reply still sends this context. See [Tavern and lorebooks](SITES.md).

Online suggestions are off by default. Enabling them may send text to sites before you submit a search. Incognito mode disables online suggestions and pauses automatic checks for subscriptions, library changes and updates.

Reading, playback, comments, subscriptions and downloads vary by site. Check what the app offers for each site. Site updates may require an app upgrade.

Image search sends images to the selected service. Local image search history is unencrypted. Passwords and cookies are visible during manual sign-in, so take care when sharing your screen.

**How do I keep favorites and progress?**

Export or restore .parkbak under More → App settings → Storage → Backup and restore. Restore merges data and excludes downloaded files. Site sign-in and confirmation state, including cookies, can be included optionally for use on another device. Expired or device-bound sessions may require verification again. Backups containing site accounts or cookies require encryption.

Manual backups use password encryption by default. You can choose an unencrypted file only if it excludes credentials. It may still contain characters and chats. Automatic backups use the local encryption key. Upgrading leaves older plaintext files unchanged, so keep them private.

Native library backups exclude model keys.

Online game saves are excluded from .parkbak. The separate in-game import/export covers only localStorage. It excludes IndexedDB and creates unencrypted files.

[Log guide](DIAGNOSTICS.md)

[Plugin API](SOURCE_API.md)

[Upstream project](../../../README.upstream.md) · [AGPL-3.0-only](../../../LICENSE) · [NOTICE](../../../NOTICE.md) · [Licenses](../../licenses/README.md)
