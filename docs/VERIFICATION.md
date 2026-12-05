# Verification record

What was run for the `v0.1.0-proto` prototype, and what was not. The CI run for a given
commit is under the repository's Actions tab (workflow **iOS**); its artifacts are
`search-ipa` (the IPA) and `simulator-evidence` (screenshots, logs, fixture-server log).

## Not verified

- **No install on a physical iPhone or iPad.** The development host is Linux; the IPA
  was never sideloaded, re-signed with an Apple ID, or launched on a device. Everything
  below ran in the iOS Simulator or as unit tests.
- **No real provider account or API key.** Every authenticated request went to the
  fixture server (`tools/fixture-server`, the same one the Android app is tested with)
  or to an in-process fake transport. Real Exa, Parallel and Brave endpoints were not
  called.
- **Keychain under a sideloader's signature** is untested (it worked in the Simulator
  with an ad-hoc signature).
- VoiceOver, iPad layouts and landscape were not checked. Dynamic Type was checked at one
  size only (Accessibility L, screenshots `35-thread-large-text` and `36-settings-large-text`).
- Background behaviour (a stream while the app is suspended) was not exercised.

## Unit tests (Linux and macOS)

`SearchCore` has 385 XCTest cases, run on Linux in the `swift:6.2-noble` container
(`bash tools/swift-linux.sh test`) and again on the macOS runner (`swift test`). They
prove, against handwritten and fixture-server-shaped fixtures:

- **Request shapes** (URL, method, headers, JSON body) for every provider route the
  Android app uses: Exa `/answer` and `/search`; Exa MCP `initialize`, `tools/list`,
  `web_search_exa`, `agent_run`, `web_search_advanced_exa`, `notifications/cancelled`;
  Parallel `/v1/responses` and `/v1/search`; Brave `/res/v1/chat/completions`,
  `/res/v1/web/search`, `/res/v1/news/search`; the three key checks; Exa OAuth
  discovery, registration, authorize URL, token, refresh, revoke; Parallel device
  registration, device code and polling.
- **Parsing**: SSE streams, citation numbering, Brave tags and Knowledge gaps, MCP
  replies, Agent-run polling, Discover mapping and ordering.
- **Error mapping** to the same categories and messages as Android, and the "retry a
  401 once, only with a different credential" rule.
- **Auth state**: one session per provider, replace on re-sign-in, next active on
  sign-out, refresh serialised per provider, record format compatible with Android's.
- **Threads**: retention by provider, salvage of a damaged file, streaming turns
  reloaded as stopped, engine event application, Stop and Retry, export text and the
  credit line, Markdown and citation parsing.

## Build (GitHub Actions, `macos-15`, Xcode 16.4)

- Simulator Debug build of the app and UI tests.
- Device Release build: `xcodebuild -sdk iphoneos -destination generic/platform=iOS
  CODE_SIGNING_ALLOWED=NO`, then an ad-hoc `codesign` without entitlements, zipped as
  `Payload/Search.app` → `search.ipa`. The step prints the plist keys, `lipo -info`,
  the signature and the (empty) entitlements, and fails if a provisioning profile or
  `PlugIns/` is present, or if the IPA's `Info.plist` has `NSAppTransportSecurity`
  (the plain-HTTP loopback exception is in the Debug simulator build only, for the
  fixture server; it prints that build's value).

The downloaded IPA was also inspected on Linux: `Payload/Search.app/` layout,
`Info.plist` (`CFBundleIdentifier` `com.searchapk.app`, `CFBundleExecutable` `Search`,
`CFBundleShortVersionString` `0.1.0`, `MinimumOSVersion` `16.0`, `UIDeviceFamily`
`[1, 2]`, `UILaunchScreen`, `CFBundleIcons`), an arm64 Mach-O executable, an ad-hoc
code directory, and no entitlements blob (no push, iCloud, associated domains, app
groups, NFC or keychain groups).

## Simulator UI run against the fixture server

The workflow starts the fixture server on the runner, boots an iPhone simulator of the
SDK's iOS version, and runs `UITests/ScreenshotTests.swift` with the Debug launch
arguments `-resetState -fixtureBase http://127.0.0.1:8787`. The fixture server's
request log is uploaded with the screenshots, so each screen can be matched to the
provider paths it called.

Gating (`ScreenshotTests`):

- Sign-in screen and provider tiles; key entry; a Brave key accepted by
  `GET /brave-api/res/v1/web/search`; Home.
- "Search with" sheet; adding Parallel by key; switching provider.
- A Parallel answer streamed from `/v1/responses`: sources, numbered citations,
  related questions, Sources sheet, overflow menu, Export sheet.
- A Brave answer marked as session-only (Save history off).
- Discover from the active provider, Library, Settings in light and dark.
- An Exa key sign-in and answer from `/api/answer`; a slow follow-up captured
  mid-stream, then stopped; relaunch keeps the sign-in (Keychain) and the thread.
- A Brave answer and Settings at the Accessibility L text size (citation pills in the
  answer text; the theme picker without its icons).
- A wrong Parallel key refused with the provider message.

Non-gating (`AccountSignInTests`; they drive the system sign-in sheet and Safari, which
a CI simulator can make flaky, so the step may fail without failing the run; the
result of each run is in its log):

- Exa account: `ASWebAuthenticationSession` opens the fixture's login page, the
  `com.searchapk.app:/oauth2redirect` callback returns, the token is exchanged, and an
  answer runs over MCP (`/mcp-host/mcp`).
- Parallel account: device code requested, the approval page opened in Safari,
  approved there, the app collects the key by polling.

Finally the workflow installs the same simulator build with `simctl install`, launches
it with `simctl launch` and takes a plain `simctl io screenshot`.

## 0.1.1 (backend wiring)

Run on Linux for this version, besides the unit tests above:

- The app's `URLSessionTransport` compiled against the Linux Foundation and pointed at a
  local server streaming 2 MB of server-sent events in 16 KB writes: all 21,962 events
  arrived, the last one intact; a refused `GET` was tried three times (1.5 s of waits)
  and a refused `POST` once, both ending in the "Couldn't reach" error; a refused
  stream ended in the same error. Line splitting across arbitrary chunk ends (CRLF,
  split UTF-8 characters) is covered by the unit tests.
- Release-build micro-benchmarks (medians, same machine): parsing a 20,000-character
  answer delivered in 400 deltas took 908 ms re-parsing the whole answer each time and
  34 ms with the incremental parser; splitting a 2 MB event stream into lines took 65 ms
  byte by byte and 10 ms chunk by chunk.

Not run on Linux: everything in `App/` other than the transport (SwiftUI, Keychain,
the release Info.plist step); the CI run of the version's commit covers those.
