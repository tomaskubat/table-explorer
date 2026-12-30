import XCTest

final class ForeignKeyReferenceTests: XCTestCase {
    @MainActor
    func testFollowingAForeignKeyOpensTheReferencedRowInANewTab() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { app.terminate(); try? FileManager.default.removeItem(at: directory) }
        let database = directory.appending(path: "references.sqlite")
        try SQLiteFixture.create(at: database)
        app.launchEnvironment["CONNECTION_BROWSER_LIBRARY"] = directory.path; app.launch()

        app.buttons["New Connection"].click()
        app.buttons["Import from URL"].click()
        app.textFields["Connection URL"].replaceText(with: database.absoluteString)
        app.buttons["Import"].click()
        app.buttons["Save and Connect"].click()
        let window = app.windows["references — references.sqlite"]
        XCTAssertTrue(window.staticTexts["mesto"].waitForExistence(timeout: 6))
        window.staticTexts["mesto"].doubleClick()
        let arrow = window.buttons["reference-0-kod_zeme"]
        XCTAssertTrue(arrow.waitForExistence(timeout: 5))
        XCTAssertTrue(arrow.isEnabled)
        XCTAssertEqual(arrow.label, "Open zeme where kod = CZ")
        XCTAssertFalse(window.buttons["reference-0-nazev"].exists)
        XCTAssertGreaterThanOrEqual(arrow.frame.minX, window.staticTexts["grid-0-kod_zeme"].frame.maxX - 1)
        let source = XCTAttachment(screenshot: window.screenshot())
        source.name = "Foreign key arrows"; source.lifetime = .keepAlways; add(source)

        arrow.click()
        let country = window.staticTexts["grid-0-nazev"]
        XCTAssertTrue(window.buttons["workspace-tab-zeme"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["grid-0-kod"].waitForExistence(timeout: 5))
        XCTAssertEqual(country.value as? String, "Česko")
        XCTAssertFalse(window.staticTexts["grid-1-nazev"].exists)
        XCTAssertEqual(window.textFields["Filter Value"].value as? String, "CZ")
        XCTAssertTrue(window.buttons["workspace-tab-mesto"].exists)
        // The grid has focus, so the row commands apply to the new tab.
        app.menuBars.menuBarItems["Edit"].click()
        XCTAssertTrue(app.menuItems["Add Row"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        let target = XCTAttachment(screenshot: window.screenshot())
        target.name = "Referenced row"; target.lifetime = .keepAlways; add(target)
    }
}
