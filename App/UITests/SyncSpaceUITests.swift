import XCTest

/// End-to-end flows against the real UI, SwiftData store and sync engine. Only the network is simulated
/// (in-process loopback server), which makes "go offline" a deterministic switch instead of a flaky radio.
///
/// `-UITesting` starts empty and in memory; `-DemoMode` starts with seeded projects and a teammate.
final class SyncSpaceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launch(_ argument: String) {
        app.launchArguments = [argument]
        app.launch()
    }

    // MARK: Helpers

    /// Looks an element up by accessibility identifier whatever its XCUIElement type is. SwiftUI containers
    /// (stacks, scroll views, combined elements) surface as different types across OS versions, so tests
    /// do not depend on that.
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @discardableResult
    private func createProject(named name: String) -> XCUIElement {
        element("new-project-button").tap()
        let field = element("new-project-name-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        element("create-project-button").tap()
        let board = element("board-screen")
        XCTAssertTrue(board.waitForExistence(timeout: 5), "Creating a project should open its board")
        return board
    }

    private func addTask(titled title: String, to column: String = "todo") {
        let add = element("add-task-\(column)")
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let field = element("add-task-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(title + "\n")
    }

    private func card(_ title: String) -> XCUIElement { element("task-card-\(title)") }

    /// Flips the demo "Offline" switch in the account menu. The app always starts online, so tests call
    /// this once to go offline and once more to come back (reading a menu toggle's state is unreliable).
    private func toggleOffline() {
        element("account-menu").tap()
        let toggle = element("demo-offline-toggle")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap() // choosing a menu item closes the menu
    }

    // MARK: Tests

    func testCreateProjectAndTask() {
        launch("-UITesting")
        createProject(named: "Launch plan")
        addTask(titled: "Write release notes")
        XCTAssertTrue(card("Write release notes").waitForExistence(timeout: 5))
    }

    func testTasksCreatedOfflineAreKeptAndSyncOnReconnect() {
        launch("-UITesting")
        createProject(named: "Offline project")

        toggleOffline()
        let bar = element("sync-status-bar")
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "Going offline should show the status bar")

        addTask(titled: "Created offline")
        XCTAssertTrue(card("Created offline").waitForExistence(timeout: 5), "Offline edits must appear immediately")

        toggleOffline()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: bar)
        waitForExpectations(timeout: 15) // outbox drained and nothing left to report
        XCTAssertTrue(card("Created offline").exists)
    }

    func testMoveTaskBetweenColumnsWithContextMenu() {
        launch("-UITesting")
        createProject(named: "Moves")
        addTask(titled: "Ship it")

        XCTAssertTrue(card("Ship it").waitForExistence(timeout: 5))
        card("Ship it").press(forDuration: 1.0)
        app.buttons["Move to"].tap()
        app.buttons["In Progress"].tap()

        let doing = element("column-doing")
        XCTAssertTrue(doing.descendants(matching: .any)["task-card-Ship it"].waitForExistence(timeout: 5))
    }

    func testDragTaskIntoAnotherColumn() {
        launch("-UITesting")
        createProject(named: "Drag")
        addTask(titled: "Drag me")

        let source = card("Drag me")
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let target = element("column-doing")
        XCTAssertTrue(target.waitForExistence(timeout: 5))

        // On a phone the next column is only partly on screen (the board pages horizontally), so aim at
        // its visible left edge unless its centre is reachable. The empty area of a column accepts drops.
        let dropPoint = target.isHittable ? CGVector(dx: 0.5, dy: 0.3) : CGVector(dx: 0.03, dy: 0.3)
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.6, thenDragTo: target.coordinate(withNormalizedOffset: dropPoint))

        XCTAssertTrue(target.descendants(matching: .any)["task-card-Drag me"].waitForExistence(timeout: 5))
    }

    func testConflictScenarioShowsBannerAndMineCanBeRestored() {
        launch("-DemoMode")
        let row = element("project-row-Website Relaunch")
        XCTAssertTrue(row.waitForExistence(timeout: 10))

        element("account-menu").tap()
        element("demo-conflict-scenario").tap()

        let banner = element("conflicts-banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 15), "A concurrent edit should surface a review banner")
        banner.tap()

        XCTAssertTrue(element("conflicts-screen").waitForExistence(timeout: 5))
        element("restore-mine-button").tap()
        app.buttons["Done"].tap()

        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: banner)
        waitForExpectations(timeout: 10)
    }
}
