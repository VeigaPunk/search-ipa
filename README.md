# search-ipa

Prototype iOS port of [search-apk](https://github.com/VeigaPunk/search-apk) 0.5.0 (launcher
label **Search**): ask Exa, Parallel and Brave Search questions and get cited answers
from live web results, with your own account or API key. Native SwiftUI, iOS 16.0 or
newer, shipped as an ad-hoc-signed `search.ipa` for sideloading (AltStore, SideStore,
Sideloadly).

What is carried over from the Android release, what is adapted and what is deferred is
in [docs/PARITY.md](docs/PARITY.md). What was and was not verified is in
[docs/VERIFICATION.md](docs/VERIFICATION.md).

## Install (sideload)

1. Download `search.ipa` from the `v0.1.0-proto` prerelease of this repository.
2. Open it with AltStore / SideStore (My Apps → **+**) or drag it onto Sideloadly, and
   sign in with your Apple ID when the tool asks. The tool re-signs the app; a free
   Apple ID signature lasts seven days.
3. On the phone: Settings → General → VPN & Device Management → trust your Apple ID,
   then open **Search**.

The IPA carries no entitlements beyond what any Apple ID can sign, no extensions and no
provisioning profile.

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
