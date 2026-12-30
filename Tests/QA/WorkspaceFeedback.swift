import QuartzCore
import SwiftUI

@main struct WorkspaceFeedback {
    @MainActor final class CloseCount { var value = 0 }
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                if CommandLine.arguments.contains("--completion-only") {
                    try filterCompletion()
                    exit(0)
                }
                if CommandLine.arguments.contains("--commit-feedback-only") {
                    try await commitFeedback()
                    exit(0)
                }
                if CommandLine.arguments.contains("--direct-sql-only") {
                    try await directSQL()
                    exit(0)
                }
                if CommandLine.arguments.contains("--references-only") {
                    try await navigatorLayout(); try await references(); try await crossDatabaseReferences()
                    exit(0)
                }
                try await removeFilters()
                if !CommandLine.arguments.contains("--filters-only") {
                    try await run(); try await refreshData(); try await previewTabs(); try await sharedConnections(); try await directSQL(); try await commitFeedback(); try filterCompletion()
                    try await navigatorLayout(); try await references(); try await crossDatabaseReferences()
                }
                exit(0)
            }
            catch { print(error.localizedDescription); exit(1) }
        }
        NSApplication.shared.run()
    }

    @MainActor static func commitFeedback() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile()
        profile.name = "Commit feedback"; profile.driver = .sqlite; profile.filePath = directory.appending(path: "edits.sqlite").path
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession()
        let database = try await session.open(profile, password: "")
        _ = try await session.query("CREATE TABLE cities(id INTEGER PRIMARY KEY, name TEXT)")
        _ = try await session.query("INSERT INTO cities VALUES(1,'Brno'),(2,'Praha')")
        let object = DatabaseObject(name: "cities", kind: .table)
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                  notebook: QueryNotebook(directory: directory, profile: profile.id))
        await workspace.start(); await workspace.open(object)
        let tab = workspace.active!
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw BrowserError("FAIL: " + label) }
            print("PASS: " + label)
        }
        workspace.focusArea = .items; workspace.showFilters()
        try check(tab.filters.count == 1 && tab.filters[0].operation == .raw && tab.filterFocusRequest != nil,
                  "the filter command creates a raw SQL condition and requests input focus")
        tab.filters[0].value = "id = 1"
        let filterID = tab.filters[0].id, focusRequest = tab.filterFocusRequest
        workspace.showFilters()
        try check(tab.filters.count == 1 && tab.filters[0].id == filterID && tab.filters[0].value == "id = 1" && tab.filterFocusRequest != focusRequest,
                  "reopening filters preserves the SQL draft and requests focus again")
        tab.filters = [ColumnFilter(column: "name", operation: .isNull)]; workspace.showFilters()
        try check(tab.filters.count == 2 && tab.filters.last?.operation == .raw, "the filter command provides an input when existing conditions have no value field")
        tab.filters = []; tab.filterEditorVisible = false
        var edit = tab.editRow(at: 0)!
        edit.changes["name"] = .text("Brno's centre"); tab.stage(edit)
        let update = try ChangeSQL.statement(edit, object: object, schema: tab.schema!, driver: .sqlite).preview
        workspace.log.removeAll()
        await workspace.commit(tab)
        try check(tab.changes.isEmpty && tab.result.rows[0][1] == .text("Brno's centre"), "committing a row saves the inline draft")
        try check(workspace.log.entries.filter { $0.text == update }.count == 1,
                  "the console records the committed UPDATE once with its actual escaped value")
        try check(workspace.log.entries.first?.text == update, "the committed UPDATE appears before the refreshed SELECT")

        let insert = RowChange(original: nil, changes: ["name": .text("Ostrava")])
        tab.stage(insert); workspace.log.removeAll()
        await workspace.commit(tab)
        try check(tab.changes.isEmpty && workspace.log.entries.contains { $0.text.hasPrefix("INSERT INTO") }, "the console also records committed INSERTs")
        var deletion = tab.editRow(at: 2)!
        deletion.deleted = true; tab.stage(deletion); workspace.log.removeAll()
        await workspace.commit(tab)
        try check(tab.changes.isEmpty && tab.result.rows.count == 2 && workspace.log.entries.contains { $0.text.hasPrefix("DELETE FROM") },
                  "the console also records committed DELETEs")

        var first = tab.editRow(at: 0)!, second = tab.editRow(at: 1)!
        first.changes["name"] = .text("Rolled back"); second.changes["name"] = .text("Conflicting draft")
        tab.stage([first, second])
        _ = try await session.query("UPDATE cities SET name='External change' WHERE id=2")
        workspace.log.removeAll(); await workspace.commit(tab)
        let rows = try await session.query("SELECT name FROM cities ORDER BY id")
        try check(tab.changes.count == 2 && tab.commitError != nil && rows.rows[0][0] == .text("Brno's centre"),
                  "a conflicting commit rolls back the batch and preserves drafts")
        try check(!workspace.log.entries.contains { $0.text.hasPrefix("UPDATE ") }, "rolled back changes are not logged as committed SQL")

        _ = try await session.query("CREATE TABLE preview(id INTEGER PRIMARY KEY, note TEXT, rank INTEGER DEFAULT 7)")
        let previewObject = DatabaseObject(name: "preview", kind: .table)
        let schema = try await session.schema(of: previewObject, driver: .sqlite)
        let literal = "A; WHERE SET, 'quoted'\n" + String(repeating: "long_value_", count: 30)
        let insertion = try ChangeSQL.statement(RowChange(original: nil, changes: ["id": .integer("1"), "note": .text(literal)]),
                                               object: previewObject, schema: schema, driver: .sqlite)
        _ = try await session.query(insertion.formattedPreview)
        let inserted = try await session.query("SELECT * FROM preview")
        try check(inserted.rows == [[.integer("1"), .text(literal), .integer("7")]], "formatted INSERT preserves long literals, semicolons, quotes and defaults")
        let original = Dictionary(uniqueKeysWithValues: zip(inserted.columns, inserted.rows[0]))
        let replacement = RowChange(original: original, changes: ["note": .text("Replaced; value"), "rank": .integer("9")])
        let updatePreview = try ChangeSQL.statement(replacement, object: previewObject, schema: schema, driver: .sqlite)
        try check(updatePreview.formattedPreview.contains("\nSET\n  ") && updatePreview.formattedPreview.contains(",\n  ") && updatePreview.formattedPreview.contains("\nWHERE\n  "),
                  "formatted UPDATE separates clauses and assignments onto indented lines")
        _ = try await session.query(updatePreview.formattedPreview)
        let updated = try await session.query("SELECT * FROM preview")
        try check(updated.rows == [[.integer("1"), .text("Replaced; value"), .integer("9")]], "formatted UPDATE keeps the original statement's meaning")
        let batch = insertion.formattedPreview + "\n\n" + updatePreview.formattedPreview
        try check(SQLDocument.statements(in: batch, driver: .sqlite).count == 2, "formatted preview separates statements without splitting semicolons inside literals")
        var removal = RowChange(original: Dictionary(uniqueKeysWithValues: zip(updated.columns, updated.rows[0])))
        removal.deleted = true
        let deletionPreview = try ChangeSQL.statement(removal, object: previewObject, schema: schema, driver: .sqlite)
        _ = try await session.query(deletionPreview.formattedPreview)
        let deleted = try await session.query("SELECT * FROM preview")
        try check(deleted.rows.isEmpty && deletionPreview.formattedPreview.contains("\nWHERE\n"), "formatted DELETE remains executable and separates its predicate")
        await session.close()
    }

    @MainActor static func removeFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile()
        profile.name = "Filters"; profile.driver = .sqlite; profile.filePath = directory.appending(path: "filters.sqlite").path
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession()
        let database = try await session.open(profile, password: "")
        _ = try await session.query("CREATE TABLE cities(id INTEGER PRIMARY KEY, name TEXT)")
        _ = try await session.query("INSERT INTO cities VALUES (1,'Brno'),(2,'Praha')")
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                  notebook: QueryNotebook(directory: directory, profile: profile.id))
        await workspace.start()
        await workspace.open(DatabaseObject(name: "cities", kind: .table))
        let tab = workspace.active!
        tab.filterEditorVisible = true
        tab.filters = [ColumnFilter(column: "name", operation: .equals, value: "Brno")]
        await workspace.applyFilters(tab)
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw BrowserError("FAIL: " + label) }
            print("PASS: " + label)
        }
        try check(tab.result.rows.count == 1, "filter removal starts with a filtered table")
        let controls = FilterConditions(workspace: workspace, tab: tab)
        let filters = Binding(get: { tab.filters }, set: { tab.filters = $0 })
        func remove(_ index: Int) async throws {
            let request = tab.requestID
            controls.removeCondition(filters[index])
            for _ in 0..<50 {
                if tab.requestID != request && !tab.busy { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw BrowserError("FAIL: removing an applied filter did not finish reloading data")
        }
        try await remove(0)
        try check(tab.filters.isEmpty && !tab.filterEditorVisible, "removing the last filter closes the filter panel")
        try check(tab.appliedFilters.isEmpty && tab.result.rows.count == 2, "removing an applied filter restores all rows")

        tab.filters = [ColumnFilter(column: "name", operation: .equals, value: "Brno"),
                       ColumnFilter(column: "id", operation: .greater, value: "0")]
        tab.filterEditorVisible = true
        await workspace.applyFilters(tab)
        let remainingID = tab.filters[1].id
        try await remove(0)
        try check(tab.filterEditorVisible && tab.filters.map(\.id) == [remainingID] && tab.appliedFilters.map(\.id) == [remainingID] && tab.result.rows.count == 2,
                  "removing the first applied filter preserves remaining conditions")
        tab.filters.append(ColumnFilter(column: "name", operation: .equals, value: "Praha"))
        let request = tab.requestID
        controls.removeCondition(filters[1])
        try await Task.sleep(for: .milliseconds(20))
        try check(tab.filters.map(\.id) == [remainingID] && tab.appliedFilters.map(\.id) == [remainingID] && tab.requestID == request,
                  "removing a draft filter leaves the applied query unchanged")
        filters[0].value.wrappedValue = "1"
        await workspace.applyFilters(tab)
        try check(tab.result.rows == [[.integer("2"), .text("Praha")]], "remaining filter bindings stay editable after removal")
        tab.limit = 1; tab.offset = 1
        try await remove(0)
        try check(tab.offset == 0 && tab.totalCount == 2 && tab.result.rows.count == 1,
                  "removing the last applied filter resets pagination and restores the row count")
        workspace.showFilters()
        let unchanged = tab.requestID
        controls.removeCondition(filters[0])
        try check(tab.filters.isEmpty && !tab.filterEditorVisible && tab.requestID == unchanged,
                  "removing the last unapplied filter also closes the panel without reloading")
        await session.close()
    }

    @MainActor static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile()
        profile.driver = .sqlite; profile.filePath = directory.appending(path: "feedback.sqlite").path
        profile.name = "Feedback"
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession(), registry = WorkspaceRegistry()
        let closed = CloseCount()
        registry.onLastConnectionClosed = { closed.value += 1 }
        let database = try await session.open(profile, password: "")
        _ = try await session.query("CREATE TABLE cities(id INTEGER PRIMARY KEY, name TEXT)")
        _ = try await session.query("INSERT INTO cities VALUES (1, 'Brno'), (2, 'Praha')")
        _ = try await session.query("CREATE TABLE countries(id INTEGER PRIMARY KEY, name TEXT)")
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                  notebook: registry.notebook(for: profile.id, directory: directory))
        registry.add(workspace)
        await workspace.start()
        await workspace.open(DatabaseObject(name: "cities", kind: .table))
        let city = workspace.active!
        await workspace.open(DatabaseObject(name: "countries", kind: .table))
        let country = workspace.active!
        workspace.activeID = city.id
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1150, height: 660),
                              styleMask: [.titled, .resizable, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceHostView(registry: registry))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func draw() async throws {
            try await Task.sleep(for: .milliseconds(80))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
        }
        func tables(in view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tables(in: $0) }
        }
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }
        try await draw()
        let grid = city.grid!
        let navigator = tables(in: window.contentView!).first { !($0 is DataGrid.GridTable) }!
        check(navigator.selectedRow == 0, "initially active table is selected in the navigator")
        let widths = grid.tableColumns.map(\.width)
        city.sortColumn = "name"; city.descending = false
        await workspace.load(city); try await draw()
        let nameColumn = grid.tableColumns.first { $0.title == "name" }!
        let ascending = grid.indicatorImage(in: nameColumn)
        check(ascending != nil, "ascending sort has a column header indicator")
        city.descending = true
        await workspace.load(city); try await draw()
        let descending = grid.indicatorImage(in: nameColumn)
        check(descending != nil && descending !== ascending, "descending sort changes the header indicator")
        city.sortColumn = nil; await workspace.load(city); try await draw()
        check(grid.tableColumns.allSatisfy { grid.indicatorImage(in: $0) == nil }, "clearing sort removes all indicators")
        grid.handler!.tableView(grid, didClick: nameColumn); try await draw()
        check(city.sortColumn == "name" && !city.descending && grid.indicatorImage(in: nameColumn) != nil,
              "clicking a header sets the sort and its indicator")
        grid.handler!.tableView(grid, didClick: nameColumn); try await draw()
        check(city.descending && city.result.rows.first?.last == .text("Praha") && grid.indicatorImage(in: nameColumn) === descending,
              "clicking the header again reverses both the rows and indicator")
        check(grid.tableColumns.map(\.width) == widths, "sorting preserves column widths")
        let frame = grid.enclosingScrollView!.convert(grid.enclosingScrollView!.bounds, to: nil)
        city.busy = true; try await draw()
        let loadingFrame = grid.enclosingScrollView!.convert(grid.enclosingScrollView!.bounds, to: nil)
        check(frame == loadingFrame, "loading leaves the grid position and size unchanged")
        if let path = ProcessInfo.processInfo.environment["WORKSPACE_FEEDBACK_SCREENSHOT"], let view = window.contentView,
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
        }
        city.busy = false; try await draw()
        workspace.focusArea = .grid
        window.makeFirstResponder(grid)
        let responder = window.firstResponder
        workspace.activeID = country.id; try await draw()
        check(navigator.selectedRow == 1, "switching tabs selects the corresponding table")
        check(window.firstResponder === responder && workspace.focusArea == .grid, "navigator synchronization leaves focus in the grid")
        workspace.newQuery(); try await draw()
        check(navigator.selectedRow == -1, "SQL tabs clear the navigator selection")
        workspace.closeTab(workspace.active!); try await draw()
        check(navigator.selectedRow == 1, "closing a tab selects the newly active table")
        workspace.activeID = city.id; try await draw()
        check(navigator.selectedRow == 0, "switching back selects the first table")
        workspace.closeTab(country); try await draw()
        let singleGrid = city.grid!
        let singleFrame = singleGrid.enclosingScrollView!.convert(singleGrid.enclosingScrollView!.bounds, to: nil)
        city.busy = true; try await draw()
        check(singleGrid.enclosingScrollView!.convert(singleGrid.enclosingScrollView!.bounds, to: nil) == singleFrame,
              "loading a single open table also preserves the layout")
        city.busy = false
        workspace.rememberOnClose()
        let restoredSession = DatabaseSession()
        _ = try await restoredSession.open(profile, password: "")
        let restored = Workspace(profile: profile, session: restoredSession, database: database, password: "", sshPassword: "",
                                 notebook: workspace.notebook)
        await restored.start()
        registry.remove(workspace)
        registry.add(restored)
        try await draw()
        let restoredNavigator = tables(in: window.contentView!).first { !($0 is DataGrid.GridTable) }!
        check(restoredNavigator.selectedRow == 0 && restored.active?.object?.name == "cities",
              "restored active tabs select the matching table on first display")
        for _ in 0..<25 {
            if restored.active?.grid?.tableColumns.isEmpty == false { break }
            try await draw()
        }
        check(restored.active?.grid?.tableColumns.contains { $0.title == "name" && restored.active?.grid?.indicatorImage(in: $0) != nil } == true,
              "restored sorting displays its header indicator")
        restored.newQuery(); restored.active!.sql = "SELECT 42;"; try await draw()
        window.performClose(nil); try await draw()
        if let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn); try await draw()
            check(window.isVisible && restored.active?.sql == "SELECT 42;", "canceling connection close preserves unsaved SQL")
            window.performClose(nil); try await draw()
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .alertThirdButtonReturn); try await draw()
                check(!window.isVisible, "discarding SQL closes the connection on the first attempt")
                check(closed.value == 1, "closing the last connection requests the saved connections window exactly once")
            } else { check(false, "closing a connection still guards unsaved SQL after canceling") }
        } else { check(false, "closing a connection protects unsaved SQL") }
        await session.close()
        if failures > 0 { throw BrowserError("\(failures) workspace feedback checks failed") }
    }

    @MainActor static func refreshData() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile()
        profile.name = "Refresh"; profile.driver = .sqlite; profile.filePath = directory.appending(path: "refresh.sqlite").path
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession()
        let database = try await session.open(profile, password: "")
        _ = try await session.query("CREATE TABLE cities(id INTEGER PRIMARY KEY, name TEXT)")
        _ = try await session.query("INSERT INTO cities VALUES(1,'Brno'),(2,'Praha'),(3,'Ostrava')")
        _ = try await session.query("CREATE VIEW city_names AS SELECT name FROM cities")
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                  notebook: QueryNotebook(directory: directory, profile: profile.id))
        await workspace.start()
        await workspace.open(DatabaseObject(name: "cities", kind: .table))
        let tab = workspace.active!
        tab.appliedFilters = [ColumnFilter(column: "id", operation: .greater, value: "0")]
        tab.filters = [ColumnFilter(column: "id", operation: .equals, value: "99")]
        tab.sortColumn = "id"; tab.descending = true; tab.limit = 1; tab.offset = 1
        tab.hiddenColumns = ["id"]
        await workspace.load(tab)
        tab.selected = 0; tab.focusedColumn = "name"
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw BrowserError("FAIL: " + label) }
            print("PASS: " + label)
        }
        let map = Keymap(Data())
        try check(map[.refresh] == KeyBinding("r") && map.issue(map[.refresh], for: .refresh) == nil,
                  "refresh defaults to Command-R without a shortcut conflict")
        _ = try await session.query("UPDATE cities SET name='External update' WHERE id=2")
        await workspace.refresh(tab)
        try check(tab.result.rows == [[.integer("2"), .text("External update")]], "refresh fetches externally changed rows")
        try check(tab.offset == 1 && tab.limit == 1 && tab.sortColumn == "id" && tab.descending && tab.totalCount == 3,
                  "refresh preserves the current page, page size, and sorting")
        try check(tab.appliedFilters.first?.value == "0" && tab.filters.first?.value == "99" && tab.hiddenColumns == ["id"],
                  "refresh preserves applied filters, unapplied filter edits, and hidden columns")
        try check(tab.selectedRows == [0] && tab.focusedRow == 0 && tab.focusedColumn == "name",
                  "refresh preserves the selected row and column")
        let request = tab.requestID
        tab.busy = true; await workspace.refresh(tab); tab.busy = false
        try check(tab.requestID == request, "refresh does not start another request while data is loading")
        var draft = tab.editRow(at: 0)!
        draft.changes["name"] = .text("Local draft"); tab.stage(draft)
        await workspace.refresh(tab)
        try check(!workspace.canRefreshActiveTable && tab.requestID == request && tab.displayed.rows.first?.last == .text("Local draft"),
                  "refresh protects uncommitted row edits")
        tab.discard(); tab.showStructure = true; await workspace.refresh(tab)
        try check(!workspace.canRefreshActiveTable && tab.requestID == request, "data refresh is unavailable in structure mode")
        tab.showStructure = false; workspace.connected = false; await workspace.refresh(tab)
        try check(!workspace.canRefreshActiveTable && tab.requestID == request, "data refresh is unavailable while disconnected")
        workspace.connected = true
        workspace.newQuery(text: "UPDATE cities SET name='Never executed'")
        await workspace.refresh(workspace.active!)
        let result = try await session.query("SELECT name FROM cities WHERE id=2")
        try check(!workspace.canRefreshActiveTable && result.rows == [[.text("External update")]],
                  "refresh does not execute SQL editor text")
        await workspace.open(DatabaseObject(name: "city_names", kind: .view))
        let view = workspace.active!
        _ = try await session.query("UPDATE cities SET name='View update' WHERE id=2")
        await workspace.refresh(view)
        try check(workspace.canRefreshActiveTable && view.result.rows.contains([.text("View update")]),
                  "refresh also reloads database views")
        await session.close()
    }

    @MainActor static func previewTabs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = BrowserPreferences.defaults, key = BrowserPreferences.previewTabKey
        let original = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        defer { defaults.set(original, forKey: key) }
        var profile = ConnectionProfile()
        profile.driver = .sqlite; profile.filePath = directory.appending(path: "preview.sqlite").path
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession()
        let database = try await session.open(profile, password: "")
        let objects = ["cities", "countries", "places"].map { DatabaseObject(name: $0, kind: .table) }
        for object in objects {
            _ = try await session.query("CREATE TABLE \(object.name)(id INTEGER PRIMARY KEY, name TEXT)")
        }
        let notebook = QueryNotebook(directory: directory, profile: profile.id)
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "", notebook: notebook)
        await workspace.start()
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw BrowserError("FAIL: " + label) }
            print("PASS: " + label)
        }
        let (cities, countries, places) = (objects[0], objects[1], objects[2])
        await workspace.open(cities, preview: true)
        try check(workspace.active?.isPreview == true, "preview tabs are enabled by default")
        await workspace.open(countries, preview: true)
        try check(workspace.tabs.map(\.object) == [countries] && workspace.active?.isPreview == true,
                  "a new preview replaces the previous preview in the same slot")
        let countryID = workspace.activeID
        await workspace.open(countries)
        await workspace.open(cities, preview: true)
        let cityID = workspace.activeID
        await workspace.open(countries, preview: true)
        try check(workspace.activeID == countryID && workspace.active?.isPreview == false && workspace.tabs.last?.id == cityID,
                  "explicit open keeps the same tab and selecting a permanent tab preserves the preview")
        let otherSession = DatabaseSession()
        _ = try await otherSession.open(profile, password: "")
        let other = Workspace(profile: profile, session: otherSession, database: database, password: "", sshPassword: "", notebook: notebook)
        other.startupState = workspace.stateForReopening()
        await other.start()
        await other.open(places, preview: true)
        try check(workspace.tabs.last?.id == cityID && workspace.tabs.last?.isPreview == true && other.tabs.map(\.object) == [countries, places],
                  "restored previews stay replaceable and each connection has its own preview")
        await workspace.open(cities, preview: true)
        workspace.active?.stage(RowChange(original: nil, changes: ["name": .text("Draft city")]))
        await workspace.open(places, preview: true)
        try check(workspace.tabs.contains { $0.id == cityID && !$0.isPreview && !$0.changes.isEmpty },
                  "editing a preview keeps the row draft when another preview opens")

        let registry = WorkspaceRegistry()
        registry.add(workspace); registry.add(other)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1150, height: 660),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceHostView(registry: registry))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        defaults.set(false, forKey: key)
        for _ in 0..<30 {
            if registry.orderedSessions.allSatisfy({ $0.tabs.allSatisfy { !$0.isPreview } }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(workspace.active?.object == places && other.active?.object == places
                    && registry.orderedSessions.allSatisfy({ $0.tabs.allSatisfy { !$0.isPreview } }),
                  "turning previews off keeps the current previews open in both connections")
        workspace.closeTab(workspace.active!)
        await workspace.open(places, preview: true)
        try check(workspace.tabs.count == 3 && workspace.tabs.allSatisfy { !$0.isPreview },
                  "turning previews off opens new objects as permanent tabs")
        await otherSession.close(); await session.close()
    }

    @MainActor static func directSQL() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        BrowserPreferences.defaults.set("Run immediately", forKey: "querySafety")
        defer { BrowserPreferences.defaults.removeObject(forKey: "querySafety") }
        var profile = ConnectionProfile()
        profile.name = "Direct SQL"; profile.driver = .sqlite; profile.environment = "production"
        profile.filePath = directory.appending(path: "query.sqlite").path
        _ = try SQLiteHandle(path: profile.filePath, create: true)
        let session = DatabaseSession()
        let database = try await session.open(profile, password: "")
        let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                  notebook: QueryNotebook(directory: directory, profile: profile.id))
        await workspace.start()
        workspace.newQuery(text: "CREATE TABLE direct_sql(id INTEGER)")
        let tab = workspace.active!
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack {
            QueryPane(workspace: workspace, tab: tab)
            QueryResultsPane(workspace: workspace, tab: tab)
        })
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        tab.runRequest = UUID()
        for _ in 0..<50 {
            if !tab.executions.isEmpty || window.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard window.attachedSheet == nil, tab.executions.count == 1, tab.error == nil else {
            throw BrowserError("FAIL: Run immediately executes SQL editor writes without a review sheet on a production-tagged fixture")
        }
        print("PASS: Run immediately executes SQL editor writes without a review sheet on a production-tagged fixture")

        let first = "SELECT 1 AS id, 'Brno' AS city UNION ALL SELECT 2, 'Praha' UNION ALL SELECT 3, 'Ostrava'"
        await workspace.run([first, "SELECT 'second result' AS label"], on: tab)
        try await Task.sleep(for: .milliseconds(100))
        guard tab.executions.count == 2 && tab.result.rows == [[.text("second result")]] else {
            throw BrowserError("FAIL: a SQL script keeps both statement results")
        }
        tab.selectExecution(0)
        try await Task.sleep(for: .milliseconds(100))
        func resultGrid(in view: NSView) -> ResultTable.QueryTable? {
            (view as? ResultTable.QueryTable) ?? view.subviews.lazy.compactMap(resultGrid).first
        }
        guard let table = window.contentView.flatMap(resultGrid), let coordinator = table.coordinator,
              table.numberOfRows == 3 else { throw BrowserError("FAIL: the first result is displayed in the grid when selected") }

        let board = NSPasteboard.general
        let previous = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        var copiedAt = board.changeCount
        defer {
            if board.changeCount == copiedAt {
                board.clearContents()
                if !previous.isEmpty { board.writeObjects(previous) }
            }
        }
        func copy(_ format: String, from scope: String, row: Int, column: Int) throws -> String {
            guard let menu = coordinator.menu(in: table, row: row, column: column)?.item(withTitle: scope)?.submenu,
                  let item = menu.item(withTitle: format), let action = item.action,
                  NSApp.sendAction(action, to: item.target, from: item) else {
                throw BrowserError("FAIL: the result grid offers \(format) in \(scope)")
            }
            copiedAt = board.changeCount
            return board.string(forType: .string) ?? ""
        }
        table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)
        guard tab.selectedRows == [0, 2] else { throw BrowserError("FAIL: the result grid retains multiple selected rows") }
        let json = try copy("JSON", from: "Copy Rows As", row: 0, column: 1)
        let copied = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        guard copied?.compactMap({ $0["city"] as? String }) == ["Brno", "Ostrava"] else {
            throw BrowserError("FAIL: Copy Rows As JSON uses the selected rows")
        }
        print("PASS: Copy Rows As JSON uses the selected rows")

        coordinator.tableView(table, didClick: table.tableColumns[1])
        guard tab.selectedResultColumn == 1, tab.selectedRows.isEmpty,
              table.highlightedTableColumn === table.tableColumns[1] else {
            throw BrowserError("FAIL: the result grid can select an entire column")
        }
        let dump = try copy("SQL Dump", from: "Copy Column As", row: -1, column: 1)
        for statement in SQLDocument.statements(in: dump, driver: .sqlite) { _ = try await session.query(statement.sql) }
        let restored = try await session.query("SELECT * FROM query_result")
        guard restored.columns == ["city"], restored.rows == [[.text("Brno")], [.text("Praha")], [.text("Ostrava")]] else {
            throw BrowserError("FAIL: the selected column's SQL dump recreates the entire column")
        }
        print("PASS: the selected column's SQL dump recreates the entire column")
        await session.close()
    }

    @MainActor static func sharedConnections() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = WorkspaceRegistry()
        let closed = CloseCount()
        registry.onLastConnectionClosed = { closed.value += 1 }
        func makeWorkspace(_ name: String) async throws -> Workspace {
            var profile = ConnectionProfile()
            profile.name = name; profile.driver = .sqlite
            profile.filePath = directory.appending(path: name + ".sqlite").path
            _ = try SQLiteHandle(path: profile.filePath, create: true)
            let session = DatabaseSession()
            let database = try await session.open(profile, password: "")
            let workspace = Workspace(profile: profile, session: session, database: database, password: "", sshPassword: "",
                                      notebook: registry.notebook(for: profile.id, directory: directory))
            await workspace.start()
            return workspace
        }
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw BrowserError("FAIL: " + label) }
            print("PASS: " + label)
        }
        let first = try await makeWorkspace("Zulu"), second = try await makeWorkspace("Alpha")
        registry.add(first)
        first.newQuery(); first.active!.sql = "SELECT 'first draft';"
        let draftID = first.activeID
        let window = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 1150, height: 660),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceHostView(registry: registry))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func draw() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await draw()
        let number = window.windowNumber
        registry.add(second); try await draw()
        try check(registry.active === second && first.window === window && second.window === window && window.windowNumber == number,
                  "opening a second connection reuses the same window")
        try check(registry.orderedSessions.map(\.id) == [first.id, second.id], "new connections follow earlier connections in the session rail")
        registry.activate(first.id); try await draw()
        try check(first.activeID == draftID && first.active?.sql == "SELECT 'first draft';" && first.active?.unsavedSQL == true,
                  "switching connections preserves SQL tabs and unsaved text")
        registry.cycle(forward: true); try await draw()
        try check(registry.active === second, "workspace navigation cycles connections in the shared window")
        second.newQuery(); second.active!.busy = true
        window.performClose(nil); try await draw()
        let running = window.attachedSheet
        try check(running != nil && registry.sessions.count == 2, "closing the shared window guards a running background connection")
        window.endSheet(running!, returnCode: .alertFirstButtonReturn); try await draw()
        registry.requestClose(first); try await draw()
        let prompt = window.attachedSheet
        try check(prompt != nil && registry.active === first, "closing an inactive connection reviews that connection's unsaved SQL")
        window.endSheet(prompt!, returnCode: .alertFirstButtonReturn); try await draw()
        try check(registry.sessions.count == 2 && first.active?.unsavedSQL == true,
                  "canceling a connection close preserves both sessions")
        registry.requestClose(first); try await draw()
        window.endSheet(window.attachedSheet!, returnCode: .alertThirdButtonReturn); try await draw()
        try check(registry.sessions.count == 1 && registry.active === second && second.active?.busy == true && window.isVisible,
                  "closing one connection leaves the other connection and its running query open")
        try check(closed.value == 0, "closing one of several connections does not request the saved connections window")
        second.active!.busy = false
        let third = try await makeWorkspace("Third")
        third.newQuery(); third.active!.sql = "SELECT 'third draft';"
        registry.add(third); registry.activate(second.id); try await draw()
        BrowserPreferences.defaults.set(true, forKey: "reopenWorkspaces")
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        let startup = StartupWindowFile.consume(in: directory)
        try check(startup.map(\.profile) == [second.profile.id, third.profile.id] && startup.first?.active == true,
                  "startup restoration remembers connection order and which connection was active")
        window.performClose(nil); try await draw()
        try check(window.attachedSheet != nil && registry.active === third,
                  "closing the shared window also guards unsaved SQL in an inactive connection")
        window.endSheet(window.attachedSheet!, returnCode: .alertThirdButtonReturn); try await draw()
        try check(registry.sessions.isEmpty && !window.isVisible, "closing the shared window releases all approved connections")
    }
}
