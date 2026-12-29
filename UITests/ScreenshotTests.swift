import XCTest

/// Drives the app against the local fixture server (`tools/fixture-server`, started by CI) and saves
/// a screenshot of every main screen. Needs the launch arguments the app honours in Debug builds only:
/// `-resetState` (wipe Keychain record + stored files) and `-fixtureBase <url>` (provider hosts →
/// fixture server).
class FixtureUITestCase: XCTestCase {
    var app: XCUIApplication!
    static let fixtureBase = ProcessInfo.processInfo.environment["FIXTURE_BASE"] ?? "http://127.0.0.1:8787"
    static let fixtureKey = "fixture-key"

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    /// `textSize`: a content size category name (e.g. `UICTContentSizeCategoryAccessibilityL`) the
    /// app runs at instead of the simulator's setting.
    func launch(reset: Bool = true, textSize: String? = nil) {
        var arguments = ["-fixtureBase", Self.fixtureBase]
        if reset { arguments.append("-resetState") }
        if let textSize { arguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launchArguments = arguments
        app.launch()
    }

    /// First element with this accessibility identifier, whatever its type.
    func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @discardableResult
    func waitFor(_ id: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let found = element(id)
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "\(id) did not appear within \(Int(timeout)) s", file: file, line: line)
        return found
    }

    func tap(_ id: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        waitFor(id, timeout: timeout, file: file, line: line).tap()
    }

    /// Attaches a screenshot to the result bundle and, when SCREENSHOT_DIR is set, writes
    /// `<name>.png` there (the simulator shares the host file system).
    func snap(_ name: String) {
        // Let animations and async images settle.
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url.appendingPathComponent("\(name).png"))
        }
    }

    /// Opens the key-entry sheet on the current sign-in surface, types the fixture key and submits.
    func signInWithKey(_ key: String = FixtureUITestCase.fixtureKey, snapAs name: String? = nil) {
        tap("apikey-route")
        let field = waitFor("apikey-field")
        field.tap()
        field.typeText(key)
        if let name {
            // Screenshots blank a secure field, so reveal the (fixture) key for the picture.
            let show = app.buttons["Show key"].firstMatch
            if show.exists { show.tap() }
            snap(name)
        }
        tap("apikey-submit")
    }

    /// Scrolls the visible list back to its top.
    func scrollToTop() {
        for _ in 0..<8 { app.swipeDown(velocity: .fast) }
    }

    /// Taps `id` when it shows up within `timeout`; returns whether it did.
    @discardableResult
    func tapIfPresent(_ id: String, timeout: TimeInterval = 5) -> Bool {
        let found = element(id)
        guard found.waitForExistence(timeout: timeout) else { return false }
        found.tap()
        return true
    }

    /// Closes the half-height sheet `id`: a tap on the dimmed area above it, as a user would. Never
    /// touches the sheet's own rows (a press there opens the row).
    func dismissSheet(_ id: String) {
        for _ in 0..<2 where element(id).exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        }
    }

    /// Leaves a pushed screen: its back control when it has one, else the edge swipe.
    func goBack() {
        for id in ["thread-back", "nav-back"] where element(id).exists {
            element(id).tap()
            return
        }
        let back = app.navigationBars.buttons.firstMatch
        if back.exists && back.isHittable {
            back.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.0, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
        }
    }

    func ask(_ question: String) {
        let field = waitFor("ask-field")
        field.tap()
        field.typeText(question)
        tap("ask-send")
    }
}

final class ScreenshotTests: FixtureUITestCase {
    /// Sign-in → key entry → Home → provider picker → streamed answer thread → Discover → Library →
    /// Settings (light and dark), all against fixture responses.
    func testMainScreens() {
        launch()

        // Sign-in screen and its provider picker.
        waitFor("provider-tile-EXA", timeout: 30)
        snap("01-sign-in")
        tap("provider-tile-PARALLEL")
        waitFor("account-signin")
        snap("02-sign-in-parallel")
        tap("provider-tile-BRAVE")
        snap("03-sign-in-brave")

        // Key entry (Brave has the key route only).
        signInWithKey(snapAs: "04-key-entry")
        waitFor("home-view", timeout: 30)
        snap("05-home")

        // Add Parallel from Home's "Search with" sheet; it becomes the active provider.
        tap("provider-pill")
        waitFor("switch-PARALLEL")
        snap("06-provider-picker-one")
        tap("switch-PARALLEL")
        signInWithKey()
        waitFor("home-view", timeout: 30)
        tap("provider-pill")
        waitFor("switch-BRAVE")
        snap("07-provider-picker")
        tap("switch-PARALLEL")
        waitFor("home-view")

        // A streamed answer with numbered citations and sources.
        ask("Why are grid-scale batteries taking over peak demand")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 90)
        snap("08-thread-answer-end")
        scrollToTop()
        snap("09-thread-answer-top")
        if tapIfPresent("sources-header") {
            if element("sources-sheet").waitForExistence(timeout: 5) { snap("10-sources-sheet") }
            dismissSheet("sources-sheet")
        }
        app.swipeUp()
        snap("11-thread-answer-middle")
        if element("thread-menu").exists {
            tap("thread-menu")
            snap("12-thread-menu")
            if tapIfPresent("export-thread") {
                if element("export-sheet").waitForExistence(timeout: 5) { snap("13-export-sheet") }
                dismissSheet("export-sheet")
            } else {
                // Dismiss the menu without choosing.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
            }
        }
        goBack()

        // Switch to Brave Search (Save history off by default): the answer is session-only.
        waitFor("home-view")
        tap("provider-pill")
        tap("switch-BRAVE")
        waitFor("home-view")
        ask("fixture:short What does a heat pump do")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 90)
        // Rewrite offers both signed-in providers; picking one leaves Brave Search active.
        tap("answer-rewrite")
        let parallel = app.buttons["Parallel"].firstMatch
        XCTAssertTrue(parallel.waitForExistence(timeout: 5), "Rewrite should offer the other signed-in provider")
        snap("14a-rewrite-with")
        // Close the menu without choosing.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        scrollToTop()
        snap("14-thread-brave-session-only")
        goBack()

        // Discover and Library.
        waitFor("home-view")
        app.tabBars.buttons["Discover"].tap()
        waitFor("discover-view")
        _ = app.staticTexts.element(boundBy: 6).waitForExistence(timeout: 10)
        snap("15-discover")
        app.tabBars.buttons["Library"].tap()
        waitFor("library-view")
        snap("16-library")

        // Settings, then the dark theme.
        app.tabBars.buttons["Home"].tap()
        tap("open-settings")
        waitFor("settings-view")
        snap("17-settings")
        app.swipeUp()
        snap("18-settings-lower")
        let dark = app.buttons["Dark"].firstMatch
        if dark.waitForExistence(timeout: 5) {
            dark.tap()
            snap("19-settings-dark")
            // The kept thread again, in the dark theme.
            goBack()
            waitFor("home-view")
            app.tabBars.buttons["Library"].tap()
            waitFor("library-view")
            let row = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'grid-scale'")).firstMatch
            if row.waitForExistence(timeout: 5) {
                row.tap()
                waitFor("thread-view", timeout: 20)
                scrollToTop()
                snap("20-thread-dark")
            }
        }
    }

    /// The stored key and the kept thread survive a relaunch; Brave's session-only rule is visible.
    func testRelaunchKeepsSignInAndHistory() {
        launch()
        waitFor("provider-tile-EXA", timeout: 30)
        tap("provider-tile-EXA")
        signInWithKey()
        waitFor("home-view", timeout: 30)
        ask("fixture:short How does a heat pump work")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 90)
        snap("30-thread-exa")

        // A slow follow-up: picture it mid-stream, then Stop keeps the partial text.
        ask("fixture:slow And in a cold climate")
        // The progress line ("Searching" and its sweep) while nothing is written yet; best effort,
        // the first text can arrive before the capture.
        if element("answer-progress").waitForExistence(timeout: 3) { snap("31a-thread-progress") }
        waitFor("ask-stop", timeout: 30)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        snap("31-thread-streaming")
        tap("ask-stop")
        waitFor("answer-retry", timeout: 20)
        snap("32-thread-stopped")

        app.terminate()
        launch(reset: false)
        waitFor("home-view", timeout: 30)
        app.tabBars.buttons["Library"].tap()
        waitFor("library-view")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'heat pump'")).firstMatch.waitForExistence(timeout: 10),
                      "the kept thread should be listed after a relaunch")
        snap("33-library-after-relaunch")
    }
}

extension ScreenshotTests {
    /// A wrong key is refused by the provider's key check and nothing is stored.
    func testRejectedKeyShowsTheProviderMessage() {
        launch()
        waitFor("provider-tile-PARALLEL", timeout: 30)
        tap("provider-tile-PARALLEL")
        tap("apikey-route")
        let field = waitFor("apikey-field")
        field.tap()
        field.typeText("not-a-real-key")
        let show = app.buttons["Show key"].firstMatch
        if show.exists { show.tap() }
        tap("apikey-submit")
        waitFor("apikey-error", timeout: 30)
        snap("34-key-rejected")
        XCTAssertFalse(element("home-view").exists, "a refused key must not sign in")
    }

    /// Accessibility text size: citation pills in answer text, and the theme picker dropping its
    /// icons so the words keep the room.
    func testLargeTextThreadAndSettings() {
        launch(textSize: "UICTContentSizeCategoryAccessibilityL")
        waitFor("provider-tile-BRAVE", timeout: 30)
        tap("provider-tile-BRAVE")
        signInWithKey()
        waitFor("home-view", timeout: 30)
        ask("fixture:short What does a heat pump do")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 90)
        scrollToTop()
        app.swipeUp()
        snap("35-thread-large-text")
        goBack()
        waitFor("home-view")
        tap("open-settings")
        waitFor("settings-view")
        let picker = element("theme-picker")
        for _ in 0..<6 where !(picker.exists && picker.isHittable) { app.swipeUp() }
        snap("36-settings-large-text")
    }
}

/// Account routes. They leave the app (system sign-in sheet, Safari), so they run in their own
/// non-gating CI step.
final class AccountSignInTests: FixtureUITestCase {
    /// Exa: authorization code + PKCE in ASWebAuthenticationSession against the fixture's login page.
    func testExaAccountSignIn() {
        launch()
        waitFor("provider-tile-EXA", timeout: 30)
        tap("provider-tile-EXA")
        tap("account-signin")

        // System consent alert of ASWebAuthenticationSession.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let consent = springboard.buttons["Continue"]
        if consent.waitForExistence(timeout: 15) { consent.tap() }

        let link = app.webViews.links.matching(NSPredicate(format: "label CONTAINS[c] 'Google'")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 30), "the fixture login page should show")
        snap("40-exa-login-page")
        link.tap()
        waitFor("home-view", timeout: 30)
        snap("41-home-exa-account")
        ask("Why are grid-scale batteries taking over peak demand")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 120)
        snap("42-thread-exa-account")
    }

    /// Parallel: device grant; the approval page opens in Safari.
    func testParallelDeviceSignIn() {
        launch()
        waitFor("provider-tile-PARALLEL", timeout: 30)
        tap("provider-tile-PARALLEL")
        tap("account-signin")

        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        let approve = safari.webViews.links.matching(NSPredicate(format: "label CONTAINS[c] 'Approve'")).firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 40), "the fixture approval page should open in Safari")
        approve.tap()
        app.activate()
        if element("device-code").waitForExistence(timeout: 3) { snap("43-parallel-device-waiting") }
        waitFor("home-view", timeout: 40)
        snap("44-home-parallel-account")
    }
}
