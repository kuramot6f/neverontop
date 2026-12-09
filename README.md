# NeverOnTop

A tiny macOS menu bar app that stops other apps' windows from staying "always on top".

Some apps pin windows above everything else: meeting indicators, floating players, sticky panels. macOS doesn't let one app change another app's window level, so NeverOnTop watches for floating windows and:

1. hides the app that owns them, or
2. if the app can't be hidden, moves the window off-screen, or
3. if the app keeps putting the window back, covers it with a plain box.

The app you're currently using is never touched, so a floating window stays usable while that app is in front.

## Menu

- **Enabled**: turn suppression on or off.
- **Allow to float**: a checklist of floating apps. Tick an app to let its windows float. Siri is ticked by default.
- **Launch at Login**: start NeverOnTop automatically when you log in (macOS 13+).
- **Grant Accessibility…**: shown only if the permission is missing. Accessibility is needed to move windows of apps that refuse to hide.

## Install

Download `NeverOnTop.dmg` from [Releases](https://github.com/kuramot6f/neverontop/releases) and drag the app to Applications. The app is signed and notarized by Apple, so it opens without warnings. Requires an Apple Silicon Mac with macOS 12+.

## Build

Requires macOS 12+ and the Xcode command line tools.

```bash
./build.sh
open build/NeverOnTop.app
```

`build.sh` compiles `Sources/main.swift`, wraps it in an `.app` bundle, and code-signs it. If you have an Apple Development or Developer ID certificate it uses that, so the Accessibility permission survives rebuilds. Otherwise it signs ad hoc, and you'll need to grant Accessibility again after each rebuild.

To make a notarized `build/NeverOnTop.dmg` for a release, run `./release.sh`. It needs a Developer ID Application certificate and saved `notarytool` credentials; the top of the script explains the one-time setup.

## License

[MIT](LICENSE)
