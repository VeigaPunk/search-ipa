# search-ipa

Prototype iOS port of [search-apk](https://github.com/VeigaPunk/search-apk) 0.7.0 (launcher
label **Search**): ask Exa, Parallel and Brave Search questions and get cited answers
from live web results, with your own account or API key. Native SwiftUI, iOS 16.0 or
newer, shipped as an ad-hoc-signed `search.ipa` for sideloading (AltStore, SideStore,
Sideloadly).

What is carried over from the Android release, what is adapted and what is deferred is
in [docs/PARITY.md](docs/PARITY.md). What was and was not verified is in
[docs/VERIFICATION.md](docs/VERIFICATION.md).

## Get the app: [download search.ipa](https://github.com/VeigaPunk/search-ipa/releases/latest/download/search.ipa)

> [!IMPORTANT]
> **[Download search.ipa](https://github.com/VeigaPunk/search-ipa/releases/latest/download/search.ipa)**.
> Always the latest release; iOS 16.0 or newer.
> [Release notes and checksums](https://github.com/VeigaPunk/search-ipa/releases).

Then load the file with any sideloading tool that takes an `.ipa` (IPA Pal, AltStore
Classic, SideStore, Sideloadly):

1. Download `search.ipa` on the phone (Safari saves it to Files › Downloads) or on the
   computer that runs the tool.
2. In the tool, add the IPA and let it sign and install. AltStore Classic / SideStore:
   My Apps → **+** → pick the file. Sideloadly: connect the phone, drag the file in,
   enter your Apple ID, Start.
3. If iOS will not open the app: Settings → General → VPN & Device Management → trust
   the developer profile, and turn on Settings → Privacy & Security → Developer Mode if
   asked. Then open **Search**.

AltStore Classic and SideStore can also install it from a source, without handling the
file: Sources → **+** → paste
`https://raw.githubusercontent.com/VeigaPunk/search-ipa/main/altstore-source.json`.

To send text from another app, make a shortcut in Apple's Shortcuts app with the action
**Ask Search** and turn on **Show in Share Sheet**. The text lands in the ask field and
nothing is sent until you tap Send.

The IPA is ad-hoc signed and carries no entitlements, no extensions and no provisioning
profile, so the tool can sign it with any account; the tool may change the bundle
identifier, which the app does not depend on. A free Apple ID signature lasts seven
days: refresh it in the tool or install again.

## Layout

```
SearchCore/            Swift package, no Apple-only frameworks: models, provider clients
                       (Exa API, Exa MCP, Parallel, Brave), auth, thread store, engine,
                       export, Markdown. Unit-tested on Linux and macOS.
App/                   SwiftUI app: screens, theme, Keychain store, URLSession transport,
                       ASWebAuthenticationSession sign-in.
UITests/               XCUITest run against the fixture server; saves the screenshots.
tools/fixture-server/  Bun server with spec-shaped provider responses (from search-apk).
tools/swift-linux.sh   SearchCore build + tests in the official Swift container.
project.yml            XcodeGen spec; the Xcode project is generated, not committed.
.github/workflows/     macOS build: core tests, device IPA, simulator UI run.
```

## Build

There is no Xcode on the development host, so CI builds the app:
`.github/workflows/ios.yml` runs on `macos-15` (Xcode 16.4), generates the project with
XcodeGen, runs the SearchCore tests, builds the arm64 device app with
`CODE_SIGNING_ALLOWED=NO`, ad-hoc signs and zips it as `search.ipa`, then builds for
the simulator and drives the app against the fixture server while taking screenshots.

On a Mac:

```sh
brew install xcodegen
xcodegen generate
open Search.xcodeproj
```

On Linux (core only):

```sh
bash tools/swift-linux.sh test               # whole package
ONLY=Brave bash tools/swift-linux.sh test    # shared files + one area
bash tools/swift-parse.sh                    # syntax check of App/ and UITests/
```

Debug builds accept two launch arguments used by the UI tests: `-resetState` wipes the
stored sign-ins and files, and `-fixtureBase http://127.0.0.1:8787` sends every provider
host to the fixture server. Release builds ignore both.

## Licence and independence

MIT, as the Android app. JetBrains Mono is bundled under the SIL Open Font License 1.1
(`App/Licenses/`). This independent project is not affiliated with, endorsed by or
sponsored by Exa, Parallel or Brave.
