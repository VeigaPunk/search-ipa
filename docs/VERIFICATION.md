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

`SearchCore` has 413 XCTest cases, run on Linux in the `swift:6.2-noble` container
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

## 0.7.0

The language rules, the provider pick on retry, the search inside answers and the code-in-lists
fix are covered by unit tests ported from Android, with a scripted language detector. On macOS one
test also runs Apple's recognizer on four plain questions. The UI run opens **Rewrite with**.
Not exercised: the **Ask Search** shortcut from the Shortcuts app or Siri, and an answer in the
wrong language from a real provider.

## Released IPA in the Simulator (`ipa-smoke`)

Workflow **ipa-smoke** (`.github/workflows/ipa-smoke.yml`) runs on every published release and
on demand (`gh workflow run ipa-smoke.yml -f tag=<tag>`; empty tag = the latest release). Its
artifact `ipa-smoke-<tag>` holds the screenshots, notes, a video of the run, the app's console log
and `summary.json`.

What it does to the published file:

- Downloads the release's `search.ipa` over its public URL and fails unless its size and sha256
  match the release's asset digest.
- `tools/ipa-to-simulator.sh` retargets it on the `macos-15` (Apple Silicon) runner: the
  executable's `LC_BUILD_VERSION` platform goes from iOS to iOS Simulator (`vtool`, same minimum
  OS and SDK), `Info.plist` gets the bundle id `com.searchapk.app.releasesmoke` and the simulator
  platform keys, the executable gets the `__TEXT,__entitlements` / `__ents_der` sections the
  Simulator reads entitlements from (only `application-identifier`, as Xcode gives a team-less
  simulator build; `tools/macho-sim-entitlements.py`), and the app is ad-hoc re-signed. No code
  changes; `retarget.json` lists the hashes before and after.
- `simctl install`, then `simctl launch` (fails if the process is gone after 8 s), then
  `UITests/ReleaseSmokeTests.swift`, which drives that installed app by bundle id with no test
  hooks and no fixture server:
  1. cold launch to the sign-in screen (wordmark, the three provider tiles, account buttons, key
     route);
  2. the tiles switch the routes (Parallel: one account button; Brave Search: key route only);
  3. the Brave key sheet takes typed text, and the fake key `not-a-real-key` goes to
     `api.search.brave.com`, whose `SUBSCRIPTION_TOKEN_INVALID` answer shows under the field;
  4. "Continue with Google" opens Exa's real sign-in page (`auth.exa.ai`) in the system web
     sign-in sheet after the consent alert; Cancel returns to an idle sign-in screen without a
     message (nobody signs in);
  5. terminate and relaunch back to the sign-in screen, then landscape and back.
- If the published binary cannot be retargeted, installed or launched, the job builds the
  release tag's commit in Release for the Simulator and runs the same test; the log, a warning
  and `summary.json` (`binary_ran: fallback`) then say "same source, not the published binary".

What it does not prove:

- Anything on a device: a sideloader's signature and provisioning, the Keychain under that
  signature, device-only behaviour. The Simulator proves that the published code launches, draws
  its sign-in screens and reaches the providers over the network on iOS.
- Without the added entitlement sections the published executable cannot use the Keychain in the
  Simulator (-34018, and the Exa button stops at "Couldn't save your sign-in on this device.");
  the IPA ships without entitlements and relies on the sideloader to sign them in.
- Home, threads, Discover, Library and Settings: they need a real key or account, and none is
  used. Account sign-in stops at the provider's page; the Parallel device flow is not opened.
- iPhone only (`UISupportedInterfaceOrientations` is portrait on iPhone, so the landscape step
  checks that the app survives the rotation, not a landscape layout).

Result for `v0.1.1-proto` (run 47588782716, iPhone 16, iOS 18.6 runtime, Xcode 16.4): the
published `search.ipa` (sha256 `53b0d70d…1c456`, equal to the release digest) was retargeted,
installed, launched (still running after 8 s) and passed all five steps. Brave answered the fake
key with "Brave Search didn't accept that API key. Check it at api-dashboard.search.brave.com.";
after the consent alert "“Search” Wants to Use “exa.ai” to Sign In" the sheet showed `auth.exa.ai`
("Start building with Exa"); after Cancel the sign-in screen was idle with no message. The
landscape screenshot shows the same portrait layout (the app is portrait-only on iPhone). An
earlier run without the entitlement sections stopped at step 4 with the Keychain message above.
