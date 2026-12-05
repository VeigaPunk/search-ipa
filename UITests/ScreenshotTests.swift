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

    func launch(reset: Bool = true, dark: Bool = false) {
        var arguments = ["-fixtureBase", Self.fixtureBase]
        if reset { arguments.append("-resetState") }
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
        if let name { snap(name) }
        tap("apikey-submit")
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
        snap("08-thread-answer")
        app.swipeUp()
        snap("09-thread-answer-scrolled")
        if element("thread-menu").exists {
            tap("thread-menu")
            snap("10-thread-menu")
            // Dismiss the menu without choosing.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        }
        goBack()

        // Discover and Library.
        waitFor("home-view")
        app.tabBars.buttons["Discover"].tap()
        waitFor("discover-view")
        _ = app.staticTexts.element(boundBy: 6).waitForExistence(timeout: 10)
        snap("11-discover")
        app.tabBars.buttons["Library"].tap()
        waitFor("library-view")
        snap("12-library")

        // Settings, then the dark theme.
        app.tabBars.buttons["Home"].tap()
        tap("open-settings")
        waitFor("settings-view")
        snap("13-settings")
        app.swipeUp()
        snap("14-settings-lower")
        let dark = app.buttons["Dark"].firstMatch
        if dark.waitForExistence(timeout: 5) {
            dark.tap()
            snap("15-settings-dark")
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
        snap("20-thread-exa")

        app.terminate()
        launch(reset: false)
        waitFor("home-view", timeout: 30)
        app.tabBars.buttons["Library"].tap()
        waitFor("library-view")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'heat pump'")).firstMatch.waitForExistence(timeout: 10),
                      "the kept thread should be listed after a relaunch")
        snap("21-library-after-relaunch")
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
        snap("30-exa-login-page")
        link.tap()
        waitFor("home-view", timeout: 30)
        snap("31-home-exa-account")
        ask("Why are grid-scale batteries taking over peak demand")
        waitFor("thread-view", timeout: 30)
        waitFor("answer-copy", timeout: 120)
        snap("32-thread-exa-account")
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
        if element("device-code").waitForExistence(timeout: 3) { snap("40-parallel-device-waiting") }
        waitFor("home-view", timeout: 40)
        snap("41-home-parallel-account")
    }
}
