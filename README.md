# Black Mango

A free, open-source IPTV player for Mac and Windows, built on Flutter and mpv.

Black Mango 2.0 is a ground-up rebuild of the original Electron app. mpv and FFmpeg handle playback, so formats like Dolby Digital, Dolby Digital Plus, HEVC, and raw MPEG-TS streams play natively.

It works with Xtream Codes, M3U and Stalker portal accounts from your own provider, and comes with a set of free channel lists you can add in one click. Black Mango doesn't sell or include any paid channels.

## Status

Public test builds (betas) for Mac and Windows are on the [Releases](https://github.com/Chadloz/Black-mango2.0/releases) page, with install steps. The app updates itself after that and always asks first. The 2.0 release is close.

The 1.x Electron app lives at github.com/Chadloz/darkflix. A Linux version isn't built yet.

## Safety

What the app connects to, what it keeps on your computer and how updates are protected: see [SECURITY.md](SECURITY.md). Report security problems privately through this repository's Security tab.

## Stack

- Flutter (Dart) for the UI and app logic
- media_kit (libmpv + FFmpeg) for playback
- Sparkle (Mac) and WinSparkle (Windows) for signed updates

## Credits

Stalker portal support is informed by, and partly adapted from, [stalkerhek](https://github.com/erkexzcx/stalkerhek) by erkexzcx and its fork by [kidpoleon](https://github.com/kidpoleon/stalkerhek). Both are GPL-3.0.

## License

GPL-3.0. See LICENSE.
