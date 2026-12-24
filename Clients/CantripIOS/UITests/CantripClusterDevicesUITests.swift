import XCTest

/// Settings › Devices in a cluster: the approval stays locked until this phone may approve, a wrong code is
/// refused, and one approval lets the device in. Run against the throwaway cluster in
/// `Clients/CantripGatewayMac/windows/tests/clusterDemoHost.ts` with `TEST_RUNNER_CANTRIP_UITEST_HOME_URL`,
/// `TEST_RUNNER_CANTRIP_UITEST_HOME_TOKEN` and `TEST_RUNNER_CANTRIP_UITEST_CLUSTER_CONTROL` (its control URL).
/// `TEST_RUNNER_CANTRIP_UITEST_SHOTS=<folder>` saves screenshots, named after
/// `TEST_RUNNER_CANTRIP_UITEST_SHOT_PREFIX`.
@MainActor
final class CantripClusterDevicesUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    private var app: XCUIApplication!

    func testAPhoneIsEnrolledThenLetsADeviceJoin() async throws {
        let (name, code) = try await open("again")
        try await approve("Approve \(name)…", name: name, code: code, shots: "")
        let member = app.buttons["settings.section.member.desk-b"].firstMatch
        show(member)
        member.tap()
        XCTAssertTrue(app.staticTexts["Capabilities"].firstMatch.waitForExistence(timeout: 10))
        save("member")
    }

    /// The page finds the device by itself: nothing here presses Find a Device to Adopt.
    func testAPhoneAdoptsADeviceThatShowsReadyToAdopt() async throws {
        let (name, code) = try await open("adoptable")
        try await approve("Adopt \(name)…", name: name, code: code, shots: "adopt-")
    }

    /// The first phone that proves itself approves at once: nobody confirms anything on the main device.
    func testTheFirstPhoneAdoptsWithNobodyAtTheMainDevice() async throws {
        let (name, code) = try await open("first", proves: true)
        let adopt = app.buttons["Adopt \(name)…"].firstMatch
        XCTAssertTrue(adopt.waitForExistence(timeout: 40))
        XCTAssertFalse(adopt.isEnabled, "locked until this phone may approve")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Use This Device to Approve'")).firstMatch.tap()
        let confirm = app.buttons["cluster.approval.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        save("first-enroll")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        XCTAssertTrue(adopt.wait(for: \.isEnabled, toEqual: true, timeout: 15), "it approves right away")
        save("first-approves")
        adopt.tap()
        let field = app.textFields["cluster.approval.code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(code)
        app.buttons["cluster.approval.confirm.top"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["cluster.done"].firstMatch.waitForExistence(timeout: 15))
        save("first-joined")
    }

    /// The code of a new device nobody is in front of, and stopping its offer.
    func testAPhoneShowsANewDevicesCodeAndStopsItsOffer() async throws {
        _ = try await open("alone", proves: true)
        let get = app.buttons["Get This Device Adopted…"].firstMatch
        XCTAssertTrue(app.staticTexts.firstMatch.waitForExistence(timeout: 40))
        show(get)
        XCTAssertTrue(get.waitForExistence(timeout: 20))
        XCTAssertTrue(get.isEnabled)
        get.tap()
        let code = app.staticTexts["cluster.code"].firstMatch
        XCTAssertTrue(code.waitForExistence(timeout: 15))
        let shown = try await control("shown") as! [String: String]
        XCTAssertEqual(shown["kind"], "ready")
        XCTAssertEqual(code.label.filter(\.isNumber), shown["code"], "the code that device waits for")
        save("code-shown")
        app.buttons["Done"].firstMatch.tap()
        let stop = app.buttons["Stop Offering This Device"].firstMatch
        show(stop)
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'code sent to'")).firstMatch.exists)
        save("code-offering")
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 15))
        let after = try await control("shown") as! [String: String]
        XCTAssertEqual(after["kind"], "off")
        save("code-stopped")
    }

    /// A service moves to the other device and back from its own page. Run against two real Mac hosts:
    /// `CANTRIP_SERVICE_DEMO=<file>` with `ClusterHostTests.ServiceDemoHost`, which writes their address and token there.
    func testAServiceMovesFromItsOwnPage() async throws {
        guard let home = environment["CANTRIP_UITEST_SERVICES_URL"], let token = environment["CANTRIP_UITEST_SERVICES_TOKEN"] else {
            throw XCTSkip("Start ServiceDemoHost and set CANTRIP_UITEST_SERVICES_URL and _SERVICES_TOKEN")
        }
        continueAfterFailure = false
        start(home, token)
        let row = app.buttons["settings.section.service.builds"].firstMatch
        XCTAssertTrue(app.staticTexts.firstMatch.waitForExistence(timeout: 40))
        show(row)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Services"].firstMatch.exists, "under a heading of its own")
        save("services-list")
        row.tap()
        XCTAssertTrue(app.staticTexts["Runs on"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Any device with macos"].firstMatch.exists)
        save("service-page")
        for step in ["there", "back"] {
            let move = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Move to '")).firstMatch
            XCTAssertTrue(move.waitForExistence(timeout: 60))
            let target = String(move.label.dropFirst("Move to ".count))
            show(move)
            move.tap()
            let confirm = app.buttons.matching(NSPredicate(format: "label == %@", move.label))
            XCTAssertTrue(app.staticTexts["Builds pauses for a moment while it moves."].firstMatch.waitForExistence(timeout: 10))
            save("service-confirm-\(step)")
            confirm.allElementsBoundByIndex.last { $0.isHittable }?.tap()
            XCTAssertTrue(app.staticTexts["Running on \(target)"].firstMatch.waitForExistence(timeout: 60), "it runs on \(target) now")
            save("service-moved-\(step)")
        }
    }

    /// An open upgrade shows where each device is, and Pause, Resume and Stop work. Run against three real Mac hosts:
    /// `CANTRIP_UPGRADE_DEMO=<file>` with `ClusterHostTests.UpgradeDemoHost`, which writes their address and token there.
    func testAnUpgradeIsPausedGoesOnAndIsStopped() async throws {
        guard let home = environment["CANTRIP_UITEST_UPGRADE_URL"], let token = environment["CANTRIP_UITEST_UPGRADE_TOKEN"] else {
            throw XCTSkip("Start UpgradeDemoHost and set CANTRIP_UITEST_UPGRADE_URL and _UPGRADE_TOKEN")
        }
        continueAfterFailure = false
        start(home, token)
        func status(_ start: String) -> XCUIElement { app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch }
        let pause = app.buttons["Pause Upgrade"].firstMatch, resume = app.buttons["Resume Upgrade"].firstMatch, stop = app.buttons["Stop Upgrade"].firstMatch
        XCTAssertTrue(app.staticTexts.firstMatch.waitForExistence(timeout: 40))
        show(pause)
        XCTAssertTrue(pause.waitForExistence(timeout: 20))
        XCTAssertTrue(status("Upgrading to ").exists)
        XCTAssertTrue(status("Skipped while it is held").exists, "a held device says so")
        save("upgrade-running")
        // This host has Home turned off, so a poll fails every two seconds: that must not move the button.
        let place = pause.frame
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(pause.frame, place, "the page stays where it is")
        }
        pause.tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 20))
        XCTAssertTrue(status("Paused").exists)
        XCTAssertFalse(pause.exists)
        save("upgrade-paused")
        show(resume)
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 20))
        show(stop)
        stop.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'keep it. The others stay as they are.'")).firstMatch.waitForExistence(timeout: 10))
        save("upgrade-confirm")
        app.buttons.matching(NSPredicate(format: "label == 'Stop Upgrade'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        XCTAssertTrue(status("Stopped").waitForExistence(timeout: 20))
        XCTAssertTrue(pause.waitForNonExistence(timeout: 10))
        let again = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Upgrade All Devices to'")).firstMatch
        XCTAssertTrue(again.waitForExistence(timeout: 30), "it can be started again")
        save("upgrade-stopped")
    }

    private func start(_ host: String, _ token: String, proves: Bool = false) {
        app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", host, "-CantripUITestRemoteToken", token,
                               "-CantripUITestLane", "home", "-CantripUITestSettings", "devices"]
        if proves { app.launchArguments.append("-CantripUITestPhoneProof") }
        if environment["CANTRIP_UITEST_LANDSCAPE"] != nil { app.launchArguments.append("-CantripUITestLandscape") }
        app.launch()
    }

    /// Starts a device that wants in, then the app on its Devices page, or on the page of the host the route names.
    private func open(_ route: String, proves: Bool = false) async throws -> (name: String, code: String) {
        guard let home = environment["CANTRIP_UITEST_HOME_URL"], let homeToken = environment["CANTRIP_UITEST_HOME_TOKEN"],
              environment["CANTRIP_UITEST_CLUSTER_CONTROL"] != nil else {
            throw XCTSkip("Start tests/clusterDemoHost.ts and set CANTRIP_UITEST_HOME_URL, _HOME_TOKEN and _CLUSTER_CONTROL")
        }
        continueAfterFailure = false
        let device = try await control(route) as! [String: String]
        start(device["url"] ?? home, device["token"] ?? homeToken, proves: proves)
        return (device["name"]!, device["code"]!)
    }

    /// Enrols this phone when needed, has a wrong code refused, then lets the device in.
    private func approve(_ label: String, name: String, code: String, shots: String) async throws {
        let approve = app.buttons[label].firstMatch
        func find() { XCTAssertTrue(approve.waitForExistence(timeout: 40), "\(label) is at the top of the page") }
        find()
        save(shots + "devices")
        if !approve.isEnabled {
            let enroll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Use This Device to Approve'")).firstMatch
            if shots.isEmpty { show(enroll) } else { XCTAssertTrue(enroll.isHittable, "what unlocks it is on the same screen") }
            enroll.tap()
            let confirm = app.buttons["cluster.approval.confirm"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 10))
            save(shots + "enroll")
            confirm.tap()
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 10), "the key went to the coordinator")
            XCTAssertFalse(approve.exists && approve.isEnabled, "still locked until the coordinator trusts it")
            let trusted = try await control("trust") as! [Int]
            XCTAssertEqual(trusted, [200])
            app.terminate()
            app.launch()
            find()
        }
        XCTAssertTrue(approve.isEnabled, "this phone may approve now")
        show(approve)
        approve.tap()
        let field = app.textFields["cluster.approval.code"].firstMatch, confirm = app.buttons["cluster.approval.confirm"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(confirm.isEnabled, "no code yet")
        save(shots + "approve")
        field.tap()
        field.typeText(code == "000000" ? "111111" : "000000")
        let top = app.buttons["cluster.approval.confirm.top"].firstMatch
        XCTAssertTrue(top.isHittable && top.isEnabled, "the keyboard doesn't cover it")
        save(shots + "code")
        top.tap()
        XCTAssertTrue(app.descendants(matching: .any)["cluster.approval.error"].firstMatch.waitForExistence(timeout: 10), "a wrong code is refused")
        save(shots + "refused")
        var devices = (try await control("devices") as! [String: Any])["devices"] as! [String]
        XCTAssertFalse(devices.contains(name), "and nothing joined")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + code)
        top.tap()
        XCTAssertTrue(app.descendants(matching: .any)["cluster.done"].firstMatch.waitForExistence(timeout: 15), "the page says it joined")
        save(shots + "joined")
        devices = (try await control("devices") as! [String: Any])["devices"] as! [String]
        XCTAssertTrue(devices.contains(name))
    }

    /// Scrolls until the control rests in the middle of the screen; a tap while the list still moves only stops it.
    private func show(_ element: XCUIElement) {
        let window = app.windows.firstMatch, height = window.frame.height
        for _ in 0..<16 {
            if element.exists, element.frame.minY > height * 0.15, element.frame.maxY < height * 0.8 { return }
            let below = !element.exists || element.frame.midY > height / 2
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: below ? 0.65 : 0.4))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: below ? 0.35 : 0.7)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    private func control(_ route: String) async throws -> Any {
        let url = URL(string: environment["CANTRIP_UITEST_CLUSTER_CONTROL"]!)!.appendingPathComponent(route)
        return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: url).0)
    }

    private func save(_ name: String) {
        let shot = XCUIScreen.main.screenshot(), attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let folder = environment["CANTRIP_UITEST_SHOTS"] else { return }
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: folder)
            .appendingPathComponent("\(environment["CANTRIP_UITEST_SHOT_PREFIX"] ?? "cluster")-\(name).png"))
    }
}
