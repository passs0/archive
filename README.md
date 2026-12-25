<p align="center">
  <img src="assets/icon_mac.png" width="160" height="160" alt="Archive Icon" />
</p>

<h1 align="center">Archive</h1>

<p align="center">
  A tiny native Mac archiver: double-click any archive to extract it, or drop files to compress.
</p>

<p align="center">
  <a href="https://github.com/passs0/archive/releases/latest"><img src="https://img.shields.io/github/v/release/passs0/archive?label=Latest%20Release&color=007AFF" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 14.0+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="assets/preview.png" width="600" alt="Archive" />
</p>

---

## What it does

- **Double-click to extract:** Open a ZIP, 7Z, RAR, TAR, ISO, CAB and more in Finder and it unpacks next to itself, just like Archive Utility. One item extracts directly, several go into a folder named after the archive, and name clashes become `name 2`.
- **Quiet by design:** A small progress bar, a password prompt only when needed, and the app quits when it is done.
- **Compress with clean defaults:** ZIP, TAR, TAR.GZ, TAR.ZST, TAR.XZ, TAR.BZ2, 7Z, RAR, CPGZ, and DMG, with passwords, split volumes, RAR recovery records, and optional `.DS_Store` exclusion.
- **Inspect, verify, and repair:** Press Spacebar in Finder for a Quick Look preview of ZIP, 7Z, RAR, ZST, and TAR.ZST contents without extracting, verify archive integrity and split volumes, browse entries selectively, or salvage a damaged archive.
- **Keychain password memory:** Remember encrypted archive passwords in macOS Keychain for automatic unlock and verification.
- **Finder integration:** Right-click Services, Dock drop, and one button in Settings to make Archive the default app for archives.

## How it compares

| | Archive | Archive Utility | The Unarchiver | Keka |
| --- | --- | --- | --- | --- |
| **Double-click extraction** | Yes | Yes | Yes | Yes |
| **Extracts RAR / 7Z / ZST** | Yes | No | Yes | Yes |
| **Creates archives** | 10 formats | ZIP | No | Many |
| **Open source** | MIT | No | Yes | Yes |
| **App size** | ~2 MB | Built in | n/a | n/a |

**Where Archive falls short:**
- Encrypted RAR and split volumes need the optional `unar` (`brew install unar`, or **Download Engine** in the app).
- Creating 7Z, RAR, TAR.XZ, or TAR.ZST needs external tools (`sevenzip`, `rar`, `xz`, `zstd`); Keka bundles its own.
- Ad-hoc signed, not notarized with a Developer ID yet.

## Install

Download **`archive-v1.2.0.dmg`** from [Releases](https://github.com/passs0/archive/releases/latest) and drag `Archive.app` to `/Applications`.

Open **Settings** and choose **Make Archive the default app for archives** to have Finder use it.

Or build from source (macOS 14+, Swift 6+):

```zsh
git clone https://github.com/passs0/archive.git && cd archive
./scripts/build-app.sh
```

## Credits

Built on macOS `bsdtar` (libarchive), `ditto`, `hdiutil` and `pkgutil`, with optional [unar](https://theunarchiver.com/command-line) and [innoextract](https://constexpr.org/innoextract/) as fallbacks.

Built with [Google Antigravity](https://antigravity.google) — 100% AI-written code and UI, steered and tested by hand.

## License

[MIT](LICENSE)
