# Eroko · Platforms and installation

[Eroko](README.md) · [Download IPA](https://github.com/RickyUKI/Eroko/releases/latest)

## iPhone / iPad

Eroko 0.12.4 · iOS 18+ · iPadOS 18+

For iOS 17 or iPadOS 17, download the [0.12.3 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3).

Sign the IPA before installing it. Back up your library before upgrading and keep the same signing identity and app identifier to retain access to your data.

The system may pause background downloads and recording. Apps and sites may support different media formats. Offline HLS keeps the playlist and segments on device.

## Mac

Eroko 0.12.3 · macOS 14+

Eroko 0.12.4 removed the standalone Mac target. For Mac, check out [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) and follow its [build guide](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建) with Mac selected as the destination in Xcode.

## App updates

Go to **More → App settings → About → Check app updates** to check the official Eroko source for the latest stable release. If an update is available, you can read the release notes or open the official release page. Back up your library before updating.

- On iPhone or iPad, tap **Download IPA** to download the file in Eroko. Once Eroko verifies the file, you can save or share it. Sign the IPA before installing it.
- **Update via LiveContainer** appears only when Eroko detects that it’s running inside LiveContainer. Once you confirm, Eroko copies the official IPA link and tries to open LiveContainer. In LiveContainer, tap **+**, choose **Install from URL**, paste the link, and confirm that you want to replace the existing copy of Eroko.

**Check app updates at startup** is off by default. Even when enabled, Eroko skips automatic checks in Incognito mode.

## Site catalog

When automatic checks are on, Eroko looks for plugin updates each time you open site management. Review the source and version, then confirm installation. Compatible plugins can update independently of the app.

[Site catalog](SITES.md) · [Plugin API](SOURCE_API.md)
