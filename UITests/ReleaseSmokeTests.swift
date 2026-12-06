import XCTest

/// Smoke run of the published release binary in the Simulator (workflow `ipa-smoke`): the IPA from the
/// GitHub Release, retargeted to the Simulator and installed under another bundle id
/// (`tools/ipa-to-simulator.sh`). A release build has no test hooks: no `-resetState`, no fixture
/// server. Every request goes to the real provider and no credential is ever typed, so only the
/// sign-in screen and what it reaches are covered; Home, threads, Library and Settings need a real key.
///
/// Environment (set by the workflow with the `TEST_RUNNER_` prefix):
/// - `SMOKE_BUNDLE_ID`: bundle id of the installed release app (required).
/// - `SCREENSHOT_DIR`: where `<name>.png` and `<name>.txt` notes are written.
///
/// The methods run in name order on one install; each one launches the app itself.
final class ReleaseSmokeTests: FixtureUITestCase {
    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    override func setUp() {
        super.setUp()
        guard let bundleId = ProcessInfo.processInfo.environment["SMOKE_BUNDLE_ID"], !bundleId.isEmpty else {
            XCTFail("SMOKE_BUNDLE_ID is not set: the release smoke test drives an installed release app")
            return
        }
        app = XCUIApplication(bundleIdentifier: bundleId)
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    /// 1. Cold launch reaches the sign-in screen: wordmark, value line, the three provider tiles, Exa's
    ///    two account buttons and its key route.
    func test1ColdLaunchShowsSignIn() {
        app.launch()
        waitFor("provider-tile-EXA", timeout: 40)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Search'")).firstMatch.exists,
                      "the wordmark (label Search) should be on the sign-in screen")
        XCTAssertTrue(app.staticTexts["Ask anything. Get answers built from the best of the web."].exists)
        for (id, label) in [("provider-tile-EXA", "Exa"), ("provider-tile-PARALLEL", "Parallel"), ("provider-tile-BRAVE", "Brave Search")] {
            let tile = waitFor(id)
            XCTAssertEqual(tile.label, label)
            XCTAssertTrue(tile.isHittable, "\(id) should be tappable")
        }
        XCTAssertTrue(element("provider-tile-EXA").isSelected, "Exa is the first provider shown")
        assertLabel("account-signin", contains: "Continue with Google")
        assertLabel("account-signin-2", contains: "Continue with email")
        assertLabel("apikey-route", contains: "Use an Exa API key")
        XCTAssertFalse(element("error-notice").exists)
        snap("smoke-01-cold-launch-sign-in")
    }

    /// 2. The tiles switch the routes: Parallel has one account button, Brave Search the key route only.
    func test2TilesSwitchSignInOptions() {
        app.launch()
        waitFor("provider-tile-EXA", timeout: 40)

        tap("provider-tile-PARALLEL")
        XCTAssertTrue(waitFor("provider-tile-PARALLEL").isSelected)
        assertLabel("account-signin", contains: "Continue with Parallel")
        XCTAssertFalse(element("account-signin-2").exists)
        assertLabel("apikey-route", contains: "Use a Parallel API key")
        snap("smoke-02a-tile-parallel")

        tap("provider-tile-BRAVE")
        XCTAssertTrue(waitFor("provider-tile-BRAVE").isSelected)
        assertLabel("apikey-route", contains: "Use a Brave Search API key")
        XCTAssertFalse(element("account-signin").exists, "Brave Search has no account sign-in")
        XCTAssertTrue(app.staticTexts["Brave Search offers no account sign-in, only API keys."].exists)
        snap("smoke-02b-tile-brave")

        tap("provider-tile-EXA")
        assertLabel("account-signin", contains: "Continue with Google")
        assertLabel("apikey-route", contains: "Use an Exa API key")
    }

    /// 3. Brave key sheet: typed text is accepted, and an obviously fake key is sent to
    ///    api.search.brave.com, whose refusal is shown under the field. Nothing is stored.
    func test3FakeBraveKeyIsRefusedByTheProvider() {
        let fakeKey = "not-a-real-key"
        app.launch()
        waitFor("provider-tile-BRAVE", timeout: 40)
        tap("provider-tile-BRAVE")
        tap("apikey-route")
        let field = waitFor("apikey-field")
        snap("smoke-03a-key-sheet")
        field.tap()
        field.typeText(fakeKey)
        // A secure field reads back as dots; reveal it to check (and picture) what was typed.
        let show = app.buttons["Show key"].firstMatch
        if show.waitForExistence(timeout: 3) { show.tap() }
        XCTAssertEqual(element("apikey-field").value as? String, fakeKey, "the field should hold the typed text")
        snap("smoke-03b-key-typed")

        tap("apikey-submit")
        let error = waitFor("apikey-error", timeout: 45)
        let message = error.label
        note("smoke-03c-key-refused", "message under the key field: \(message)")
        snap("smoke-03c-key-refused")
        XCTAssertEqual(message, "Brave Search didn't accept that API key. Check it at api-dashboard.search.brave.com.",
                       "expected Brave's live SUBSCRIPTION_TOKEN_INVALID refusal (see the note for what the app showed)")
        XCTAssertFalse(element("home-view").exists, "a refused key must not sign in")
    }

    /// 4. Exa account button: the system web sign-in sheet opens Exa's real sign-in page; Cancel returns
    ///    to the sign-in screen, idle and without an error. Nobody signs in.
    func test4ExaAccountOpensWebSignInAndCancels() {
        app.launch()
        waitFor("provider-tile-EXA", timeout: 40)
        tap("account-signin")

        // ASWebAuthenticationSession first asks whether the app may use the site to sign in.
        let consent = consentAlert(timeout: 30)
        if let consent {
            note("smoke-04a-consent", "consent alert: \(consent.label)")
            snap("smoke-04a-consent")
            consent.buttons["Continue"].tap()
        } else {
            // A sign-in that failed before the sheet (discovery, registration) shows its message here.
            let notice = element("error-notice")
            note("smoke-04a-consent", notice.exists ? "no consent alert; app shows: \(notice.label)" : "no consent alert and no message")
            snap("smoke-04a-no-consent")
            XCTFail("the system sign-in consent did not appear")
            return
        }

        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 40), "the web sign-in sheet should show a web page")
        // Wait for the page to render something (any text or link) before picturing it.
        let content = web.descendants(matching: .any).matching(NSPredicate(format: "label != ''")).firstMatch
        _ = content.waitForExistence(timeout: 30)
        RunLoop.current.run(until: Date().addingTimeInterval(4))
        let texts = web.staticTexts.allElementsBoundByIndex.prefix(20).map(\.label).filter { !$0.isEmpty }
        let links = web.links.allElementsBoundByIndex.prefix(20).map(\.label).filter { !$0.isEmpty }
        // The sheet's address label (e.g. auth.exa.ai) belongs to the Safari view service, not the app.
        let exaHost = NSPredicate(format: "label CONTAINS[c] 'exa.ai'")
        let viewService = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        let inService = viewService.descendants(matching: .any).matching(exaHost).firstMatch
        let host = inService.exists ? inService : app.descendants(matching: .any).matching(exaHost).firstMatch
        note("smoke-04b-exa-sign-in-page", """
            address/label mentioning exa.ai: \(host.exists ? host.label : "(none)")
            page texts: \(texts)
            page links: \(links)
            """)
        snap("smoke-04b-exa-sign-in-page")
        XCTAssertTrue(host.exists || texts.contains { $0.localizedCaseInsensitiveContains("exa") },
                      "the sheet should show Exa's sign-in page")

        cancelWebSheet()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.webViews.firstMatch)
        wait(for: [gone], timeout: 20)
        XCTAssertTrue(waitFor("provider-tile-EXA", timeout: 20).isHittable, "back on the sign-in screen")
        // Idle again: the account buttons are enabled (no spinner) and a cancel leaves no message.
        let idle = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: waitFor("account-signin"))
        wait(for: [idle], timeout: 10)
        XCTAssertTrue(element("provider-tile-EXA").isSelected)
        XCTAssertFalse(element("error-notice").exists, "cancelling should not show an error")
        snap("smoke-04c-after-cancel")
    }

    /// 5. Terminate and relaunch: back on the sign-in screen; then landscape and back to portrait.
    func test5RelaunchAndRotate() {
        app.launch()
        waitFor("provider-tile-EXA", timeout: 40)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()
        waitFor("provider-tile-EXA", timeout: 40)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(waitFor("account-signin").exists)
        snap("smoke-05a-relaunched")

        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(app.state, .runningForeground, "still running in landscape")
        XCTAssertTrue(element("provider-tile-EXA").exists)
        note("smoke-05b-landscape", "device orientation: landscapeLeft; tile frame: \(element("provider-tile-EXA").frame); window: \(app.windows.firstMatch.frame)")
        snap("smoke-05b-landscape")

        XCUIDevice.shared.orientation = .portrait
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(app.state, .runningForeground, "still running back in portrait")
        XCTAssertTrue(waitFor("provider-tile-EXA").isHittable)
        tap("provider-tile-BRAVE")
        assertLabel("apikey-route", contains: "Use a Brave Search API key")
        snap("smoke-05c-portrait-again")
    }

    // MARK: Helpers

    /// `id`'s accessibility label contains `text` (a button's label also carries its icon's name).
    private func assertLabel(_ id: String, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        let label = waitFor(id, file: file, line: line).label
        XCTAssertTrue(label.contains(text), "\(id): label '\(label)' should contain '\(text)'", file: file, line: line)
    }

    /// The "wants to use … to sign in" alert, whichever process shows it.
    private func consentAlert(timeout: TimeInterval) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for owner in [springboard, app!] {
                let alert = owner.alerts.firstMatch
                if alert.exists && alert.buttons["Continue"].exists { return alert }
            }
            if element("error-notice").exists { return nil }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return nil
    }

    /// Closes the web sign-in sheet with its Cancel button, or by swiping it down.
    private func cancelWebSheet() {
        let viewService = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        for owner in [app!, viewService] {
            let cancel = owner.buttons["Cancel"].firstMatch
            if cancel.exists && cancel.isHittable {
                cancel.tap()
                note("smoke-04-cancel", "closed with the Cancel button")
                return
            }
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        note("smoke-04-cancel", "no Cancel button found; swiped the sheet down")
    }

    /// Attaches `text` and writes it as `<name>.txt` next to the screenshots.
    private func note(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? Data((text + "\n").utf8).write(to: url.appendingPathComponent("\(name).txt"))
        }
    }
}
