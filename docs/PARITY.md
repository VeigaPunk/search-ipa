# Parity with search-apk 0.7.0

Each user-visible feature of the released Android app (`com.searchapk.app` 0.7.0, as
described by its README, `docs/PROVIDERS.md` and `docs/ARCHITECTURE.md`) and what this
iOS prototype does with it.

- **Ported**: same behaviour and copy.
- **Adapted**: same outcome through an iOS mechanism; the difference is stated.
- **Deferred**: not in this prototype; the reason is stated. Nothing deferred is
  present as a control that pretends to work.

What was actually exercised, and how, is in [VERIFICATION.md](VERIFICATION.md).
"Ported" here means the code path exists and its request shapes and parsing are
unit-tested against fixtures; no real provider account or key has been used.

## Sign-in

| Feature | Status | Notes |
| --- | --- | --- |
| Sign-in screen: wordmark, tagline, three provider tiles, one provider's routes at a time | Ported | |
| API-key route for Exa, Parallel and Brave: paste, key check with the provider's low-cost read, link to the provider's key page, rejection message | Ported | Same endpoints and rejection rules (`GET /websets/v0/teams/me`, `GET /v1/monitors/stats`, `GET /res/v1/web/search?q=brave&count=1`); a redirect fails the check. |
| Keys and tokens stored encrypted on the device, never backed up or transferred | Adapted | One Keychain item, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (not in backups, not synced), instead of an AES-GCM file under an Android Keystore key. |
| Exa account: Continue with Google / Continue with email (OAuth authorization code + PKCE, dynamic client registration, scope `mcp:tools`, refresh, best-effort revoke) | Adapted | The page opens in `ASWebAuthenticationSession` instead of a Chrome Custom Tab; the session itself catches the `com.searchapk.app:/oauth2redirect` callback, so no entitlement or universal link is needed. The client registers as "Search for iOS". The Google button shows a plain "G" (no logo asset). |
| Parallel account: Continue with Parallel (device grant on `/getKeys/`, code card, "Open Parallel's page again", Cancel) | Adapted | The approval page opens in Safari; the app keeps polling at the server's interval while you approve and come back. |
| Brave Search: API key only | Ported | |
| Several providers signed in at once; signing in again replaces only that provider's sign-in and makes it active | Ported | |
| Resuming a sign-in after the app was killed (pending redirect or device code kept across process death; "Finishing sign-in…") | Deferred | On iOS the sign-in lives in the running task; if the app is terminated mid sign-in you start it again. Android needs this because the browser can evict the app; `ASWebAuthenticationSession` returns in-process. |
| Poll at once when returning from the browser (device sign-in) | Deferred | The next poll happens at the provider's interval (2–5 s) instead. |
| "No browser is available" message | Deferred | iOS always has a system browser surface; the open call reports no failure to show. |
| Reading a 0.4.0 auth record | Ported (unused) | The record format and its migration are kept so the stored JSON matches Android's; no iOS install has such a record. |

## Ask and answer

| Feature | Status | Notes |
| --- | --- | --- |
| Home: wordmark, "Try asking" suggestions, ask bar | Ported | A suggestion uses the default mode and Web focus. |
| Modes Fast / Search / Pro / Research and Focus Web / Academic / News / Social / Code | Ported | Same per-provider mapping (models, effort, context size, domain filters, prompts). |
| Answers in the language of the question: the app detects it on the device, names it to every provider, discards an answer that arrives in another language and asks once more, and leaves out follow-up questions in another language | Adapted | Apple's `NLLanguageRecognizer` instead of ML Kit. The confidence thresholds are the ones Android chose from ML Kit's scores and were not tuned again. |
| Exa API-key answers (`POST /answer`, SSE, citations, related questions) | Ported | |
| Exa account answers (MCP `web_search_exa` then `agent_run`, progress, 30-minute bound, cancellation notice on Stop) | Ported | |
| Parallel answers (`POST /v1/responses`, SSE, `url_citation` numbering, read pages, follow-up questions request) | Ported | |
| Brave answers (`POST /res/v1/chat/completions`, `<citation>` tags, research stages, Knowledge gaps) | Ported | |
| Brave Search-only key: fallback digest of up to ten web results, plan notice once per thread | Ported | |
| Streaming text with a progress line; skeleton while waiting | Ported | The highlight sweeps across the progress text every 1.6 s, as on Android; it stays still when Reduce Motion is on. |
| Numbered citation chips, Sources row, Sources sheet | Adapted | While an answer streams before any source has arrived (an Exa API answer gets its sources at the end), its `[1]` markers are hidden instead of shown as raw text; they become chips once sources exist, as on Android. |
| Markdown answers: headings, lists, tables, code blocks, quotes, links | Ported | Own block parser (`SearchCore/Markdown`). Italic text may render upright: no italic font file is bundled (Android synthesises it). |
| Follow-up in the same thread; suggested questions | Ported | |
| Stop keeps partial text and offers Retry; Retry uses the provider active now | Ported | |
| Copy, Share, Rewrite under a finished answer | Adapted | Share uses the iOS share sheet. |
| Rewrite with another signed-in provider, or try one after a failure; the active provider stays as it is | Ported | |
| "Ask Search" in the share sheet and text-selection menu; nothing is sent until Send | Adapted | An App Shortcut, **Ask Search**, for the Shortcuts app and Siri; a shortcut with "Show in Share Sheet" on takes shared text. A share extension would need its own app ID on a free Apple ID. |
| Code in lists keeps text such as `[7]`, on screen and in exports | Ported | |
| Source images that fail to load leave no blank tile | Ported | |
| Each answer names its provider and mode | Ported | |
| Answers keep streaming when you leave the thread screen | Ported | Inside the running app. iOS suspends a backgrounded app after a short time, which pauses or drops the stream; the turn then ends as failed or stopped and can be retried. |
| Opening a source or link | Adapted | In-app Safari view (`SFSafariViewController`) instead of a Custom Tab; only http and https links open. |
| Error notices: invalid key, out of credits, rate limited, network, server | Ported | Same categories and copy. |
| Per-request read timeouts (60 s; 5 min for an Agent run) | Adapted | `URLSession` idle timeouts: 60 s for plain requests, 1 h for streamed ones (the Android app documents "no idle timeout" for answer streams); 2 h at most per request. A `GET` (key checks, OAuth metadata, Brave news) is sent up to three times when the connection drops, is refused or its DNS lookup fails, or the server answers 502, 503 or 504, waiting 0.5 s and then 1 s; other requests and streams are sent once. |

## Discover, Library, export

| Feature | Status | Notes |
| --- | --- | --- |
| Discover: topics, pull to refresh, story cards, tap asks `Tell me about: <title>` with News focus, open icon opens the publisher page | Ported | Same per-provider requests (Exa `/search` or MCP advanced search, Parallel `/v1/search`, Brave `/res/v1/news/search`). |
| Discover remembers the selected topic across restarts | Deferred | Starts on Top each launch; small state not wired in the prototype. |
| Library: threads by recency, search by title, question or answer, swipe to delete with Undo, row menu, **Not saved** marker | Ported | |
| Export a thread as Markdown, PDF (A4) or plain text through the system file picker | Adapted | The file goes to the iOS share sheet, which offers "Save to Files" and other apps. The file is written off the main thread; "Preparing export…" shows if that takes more than a moment. "Exported" shows once the chosen action completes; nothing shows when the sheet is cancelled. |
| Share thread (kept answers only); each exported answer ends with the AI-and-provider line | Ported | |

## Providers, history and settings

| Feature | Status | Notes |
| --- | --- | --- |
| Home's provider pill opens **Search with**; Settings lists every provider; a new sign-in becomes active | Ported | |
| An answer already running keeps its provider; a follow-up to another provider carries earlier questions only, with a notice before sending | Ported | The notice always shows (Android hides it when there is no room). |
| **Save history** per provider; off by default for Brave Search; turning it off removes that provider's saved answers at the next save | Ported | |
| Kept history in app-private storage, not backed up | Adapted | `Application Support/Search/threads.json`, excluded from backup, written atomically. A save in progress when the setting changes can finish under the old setting; the store is rewritten right after. |
| Damaged or unreadable history file handling (salvage thread by thread, never overwrite an unreadable file) | Ported | |
| Sign out per provider; next signed-in provider becomes active; last one returns to sign-in | Ported | |
| Appearance: System / Light / Dark | Ported | Outlined segmented row with icons; the icons drop when the text size leaves no room for them, as on Android. |
| Default mode | Ported | |
| Clear history | Ported | |
| Open-source licences | Adapted | Lists what the iOS app ships: this app's MIT licence and JetBrains Mono's OFL. The Android list also covers Android-only libraries. |
| Version row | Adapted | Shows the version of the Android release it follows. |

## Design

| Feature | Status | Notes |
| --- | --- | --- |
| JetBrains Mono NL typeface, near-black dark and off-white light themes, hairline borders, large radii, one accent blue | Ported | Same colour tokens. |
| Lens launcher icon and wordmark; letter monograms for providers | Ported | Icon rendered from the Android vector's geometry. |
| Bottom bar Home / Discover / Library; thread, settings and add-provider pushed over it | Adapted | `TabView` inside a `NavigationStack`; iOS back swipe replaces the Android back button. On an iPad the thread, Home and Settings content keep a phone-like reading width (680 pt) centred in the window. |
| Snackbars | Adapted | Inline notices. |

## Not applicable on iOS

Chrome Custom Tabs fallback to the default browser, the Android 8.0 floor, APK
signature checks, the `fixture` build type (replaced by Debug launch arguments),
Android backup rules, TalkBack (VoiceOver labels exist but were not checked).

## Summary

Counts by row above: 37 ported (one of them, the 0.4.0 record migration, has nothing to read on iOS), 14 adapted, 4 deferred (resuming a sign-in after the
app was killed; immediate poll on returning from the browser; "no browser" message;
Discover topic persistence). One smaller visual gap is noted inline: italic text may
render upright.
