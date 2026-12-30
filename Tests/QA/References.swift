import SwiftUI

@MainActor extension WorkspaceFeedback {
    private static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw BrowserError("FAIL: " + label) }
        print("PASS: " + label)
    }
    private static func table(_ name: String, in database: String? = nil) -> DatabaseObject {
        DatabaseObject(name: name, kind: .table, database: database)
    }
    private static func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(type, in: $0) }
    }
    private static func arrow(_ grid: DataGrid.GridTable, _ row: Int, _ column: String) -> GridAppearance.ReferenceArrow? {
        guard let index = grid.tableColumns.firstIndex(where: { $0.title == column }),
              let cell = grid.view(atColumn: index, row: row, makeIfNecessary: true) as? GridAppearance.ValueCell else { return nil }
        return descendants(GridAppearance.ReferenceArrow.self, in: cell).first { !$0.isHidden }
    }
    private static func snapshot(_ window: NSWindow, _ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["WORKSPACE_REFERENCE_SCREENSHOTS"], let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: directory).appending(path: name + ".png"))
    }

    /// Sends a real click. The mouse-up is queued first because a pressed control tracks the mouse until it arrives.
    private static func click(_ view: NSView, count: Int = 1, at spot: CGPoint? = nil) -> CGPoint {
        let window = view.window!, point = spot ?? view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        window.sendEvent(event(.leftMouseDown))
        return point
    }

    @MainActor private final class Stage {
        let directory: URL, session = DatabaseSession(), registry = WorkspaceRegistry(), window: NSWindow
        private(set) var workspace: Workspace!

        init(_ profile: ConnectionProfile, password: String = "", setUp: [String] = []) async throws {
            directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var profile = profile
            if profile.driver == .sqlite {
                profile.filePath = directory.appending(path: "references.sqlite").path
                _ = try SQLiteHandle(path: profile.filePath, create: true)
            }
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1150, height: 660),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let database = try await session.open(profile, password: password)
            for sql in setUp { _ = try await session.query(sql) }
            workspace = Workspace(profile: profile, session: session, database: database, password: password, sshPassword: "",
                                  notebook: registry.notebook(for: profile.id, directory: directory))
            registry.add(workspace)
            await workspace.start()
            window.contentView = NSHostingView(rootView: WorkspaceHostView(registry: registry))
            window.orderFront(nil)
        }
        func draw() async throws {
            try await Task.sleep(for: .milliseconds(120))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func settle(until condition: () -> Bool) async throws {
            for _ in 0..<60 where !condition() { try await draw() }
            try await draw()
        }
        func close() async {
            window.orderOut(nil); await session.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func navigatorLayout() async throws {
        var profile = ConnectionProfile(); profile.name = "Navigator"; profile.driver = .sqlite
        let stage = try await Stage(profile, setUp: ["CREATE TABLE cities(id INTEGER PRIMARY KEY)"])
        try await stage.draw()
        let root = stage.window.contentView!
        let split = descendants(NSSplitView.self, in: root).first { $0.isVertical && $0.arrangedSubviews.count >= 3 }!
        var insets: Set<Int> = [], widths: Set<Int> = []
        for position in [182.0, 230, 285] {
            split.setPosition(position, ofDividerAt: 0); try await stage.draw()
            let tabs = descendants(NSSegmentedControl.self, in: root).first { $0.label(forSegment: 0) == "Items" }!
            let field = descendants(NSTextField.self, in: root).first { $0.isEditable && $0.placeholderString == "Search for item" || $0.accessibilityLabel() == "Search for item" }!
            let control = tabs.convert(tabs.bounds, to: nil), text = field.convert(field.bounds, to: nil)
            let segments = (tabs.accessibilityChildren() ?? []).flatMap { ($0 as? NSAccessibilityProtocol)?.accessibilityChildren() ?? [] }
                .compactMap { ($0 as? NSAccessibilityProtocol)?.accessibilityFrame().width }
            // ChromeSearchField pads its text by 7 pt, and AppKit draws a plain text field 2 pt inside its frame.
            try snapshot(stage.window, "navigator-\(Int(position))")
            try check(abs(control.maxX - text.maxX - 5) < 0.6, "navigator tabs end with the search field at \(Int(position)) pt")
            insets.insert(Int((text.minX - control.minX).rounded())); widths.insert(Int(control.width))
            try check(tabs.segmentDistribution == .fillEqually && segments.count == 3 && segments.max()! - segments.min()! <= 1.01,
                      "navigator tabs have equal widths at \(Int(position)) pt")
        }
        let tabs = descendants(NSSegmentedControl.self, in: root).first { $0.label(forSegment: 0) == "Items" }!
        tabs.selectedSegment = 2; tabs.sendAction(tabs.action, to: tabs.target); try await stage.draw()
        try check(stage.workspace.navigator == "History", "choosing a navigator tab switches the sidebar")
        stage.workspace.navigator = "Queries"; try await stage.draw()
        try check(tabs.selectedSegment == 1, "the navigator tabs follow the workspace state")
        try check(insets.count == 1 && widths.count == 3, "navigator tabs start with the search field and follow the sidebar width")
        await stage.close()
    }

    static func references() async throws {
        var profile = ConnectionProfile(); profile.name = "References"; profile.driver = .sqlite
        let stage = try await Stage(profile, setUp: [
            "PRAGMA foreign_keys=OFF",
            "CREATE TABLE Zeme(Kod TEXT PRIMARY KEY, nazev TEXT)",
            "INSERT INTO Zeme VALUES('CZ','Česko'),('SK','Slovensko')",
            "CREATE TABLE region(country TEXT, code INTEGER, name TEXT, PRIMARY KEY(code, country))",
            "INSERT INTO region VALUES('CZ',1,'Praha'),('SK',1,'Bratislava'),('CZ',2,'Brno')",
            """
            CREATE TABLE place(id INTEGER PRIMARY KEY, zeme TEXT REFERENCES zeme(kod), region_code INTEGER, region_country TEXT,
                parent_id INTEGER REFERENCES place, ghost INTEGER REFERENCES missing_table(id), wrong INTEGER REFERENCES zeme(absent), note TEXT,
                FOREIGN KEY(region_code, region_country) REFERENCES region)
            """,
            "INSERT INTO place VALUES(1,'CZ',1,'SK',NULL,7,1,'first'),(2,NULL,1,NULL,1,NULL,NULL,'second'),(3,'SK',2,'CZ',2,8,2,'third')",
            "CREATE TABLE pair(a INTEGER REFERENCES place(id), b TEXT, FOREIGN KEY(a, b) REFERENCES region(code, country))",
            "CREATE TABLE mixed(a INTEGER REFERENCES place(id) REFERENCES missing_table(id), b INTEGER REFERENCES missing_one(id) REFERENCES missing_two(id))",
            "CREATE TABLE land(code TEXT PRIMARY KEY)",
            "CREATE TABLE visit(land_code TEXT REFERENCES land(code), note TEXT)",
            "INSERT INTO land VALUES('a rather long country code')",
            "INSERT INTO visit VALUES('a rather long country code','x')",
            "CREATE VIEW place_names AS SELECT zeme, note FROM place"
        ])
        let workspace = stage.workspace!, session = stage.session
        let place = table("place")
        let found = try await session.references(of: place, driver: .sqlite)
        try check(Set(found.keys) == ["zeme", "region_code", "region_country", "parent_id", "ghost", "wrong"], "only foreign key columns have a reference")
        try check(found["zeme"] == ColumnReference(object: table("Zeme"), columns: [.init(local: "zeme", referenced: "Kod")], readable: true),
                  "a referenced table and column take their real names regardless of case in the constraint")
        try check(found["region_code"] == ColumnReference(object: table("region"), columns: [.init(local: "region_code", referenced: "code"), .init(local: "region_country", referenced: "country")], readable: true)
                    && found["region_code"] == found["region_country"],
                  "an implicit composite reference resolves the parent's primary key in key order")
        try check(found["parent_id"] == ColumnReference(object: place, columns: [.init(local: "parent_id", referenced: "id")], readable: true),
                  "an implicit self-reference resolves its own primary key")
        try check(found["ghost"]?.readable == false && found["ghost"]?.object.name == "missing_table", "a reference to a missing table is not readable")
        try check(found["wrong"]?.readable == false, "a reference to a missing column is not readable")
        let pair = try await session.references(of: table("pair"), driver: .sqlite)
        let first = try await session.query("SELECT \"table\" FROM pragma_foreign_key_list('pair') WHERE id=0")
        try check(pair["a"]?.object.name == first.rows[0][0].display && pair["b"]?.object.name == "region",
                  "a column in several constraints uses the first one")
        let mixed = try await session.references(of: table("mixed"), driver: .sqlite)
        let order = try await session.query("SELECT \"table\" FROM pragma_foreign_key_list('mixed') ORDER BY id")
        try check(order.rows.map { $0[0].display } == ["missing_two", "missing_one", "missing_table", "place"]
                    && mixed["a"]?.object == place && mixed["a"]?.readable == true, "a readable constraint is preferred to an earlier unreadable one")
        try check(mixed["b"]?.object.name == "missing_two" && mixed["b"]?.readable == false, "a column without a readable constraint keeps its first one")

        await workspace.open(place)
        let source = workspace.active!
        try await stage.settle { source.grid?.numberOfRows == 3 }
        try check(!workspace.log.entries.contains { $0.text.contains("LIMIT 0") && !$0.text.contains("OFFSET") }, "reading references adds nothing to the console")
        let grid = source.grid!
        try check(arrow(grid, 0, "zeme")?.isEnabled == true && arrow(grid, 0, "region_code")?.isEnabled == true, "referencing values show an arrow")
        try check(arrow(grid, 0, "note") == nil && arrow(grid, 0, "id") == nil, "other columns have no arrow")
        try check(arrow(grid, 1, "zeme") == nil && arrow(grid, 0, "parent_id") == nil, "NULL values have no arrow")
        try check(arrow(grid, 1, "region_code") == nil, "a composite key with a NULL part has no arrow")
        let dim = arrow(grid, 0, "ghost")!
        try check(!dim.isEnabled && dim.toolTip == "This login cannot read missing_table" && dim.hitTest(dim.superview!.convert(CGPoint(x: dim.frame.midX, y: dim.frame.midY), to: dim.superview)) == nil,
                  "an unreadable target shows a disabled arrow that lets clicks through")
        let live = arrow(grid, 0, "region_code")!, cell = live.superview as! NSTableCellView
        try await stage.draw()
        let element = live.cell!
        try check(live.toolTip == "Open region where code = 1 and country = SK" && live.accessibilityIdentifier() == "reference-0-region_code"
                    && element.accessibilityRole() == .button && live.accessibilityLabel() == live.toolTip, "the arrow describes its target to assistive tools")
        try check(cell.textField!.frame.maxX <= live.frame.minX && live.frame.maxX <= cell.bounds.maxX && abs(live.frame.midY - cell.bounds.midY) < 0.6 && cell.textField!.alignment == .right,
                  "a right-aligned value ends before the centered arrow")
        try check(live.pointSize == 9 && live.fittingSize.width <= live.frame.width - 4 && live.frame.width >= 18, "the small arrow keeps padding around it as a click target")
        let hit = grid.hitTest(grid.superview!.convert(live.convert(CGPoint(x: live.bounds.midX, y: live.bounds.midY), to: nil), from: nil))
        try check(hit === live, "the table routes a click on the arrow to the arrow")
        let text = (cell.textField!.stringValue as NSString).size(withAttributes: [.font: cell.textField!.font!]).width
        try check(cell.textField!.frame.width >= text, "an automatic column width leaves room for the arrow")
        grid.selectRowIndexes([0], byExtendingSelection: false); stage.window.makeFirstResponder(grid)
        try await stage.draw(); try snapshot(stage.window, "references-light")
        let row = grid.rowView(atRow: 0, makeIfNecessary: true)!
        row.isEmphasized = true; try await stage.draw()
        try check(arrow(grid, 0, "zeme")!.contentTintColor == .alternateSelectedControlTextColor && arrow(grid, 1, "parent_id")!.contentTintColor == .secondaryLabelColor,
                  "arrows switch to the selection's text color on an emphasized row")
        try snapshot(stage.window, "references-emphasized")
        stage.window.appearance = NSAppearance(named: .darkAqua); try await stage.draw(); try snapshot(stage.window, "references-dark")
        stage.window.appearance = nil

        // The same cell instance serves columns with and without references.
        let reused = GridAppearance.ValueCell(), field = NSTextField(labelWithString: "1")
        reused.textField = field; reused.addSubview(field); reused.frame = CGRect(x: 0, y: 0, width: 100, height: 28)
        reused.showReference(found["zeme"], values: [.text("CZ")], size: 14, identifier: "a", target: grid, action: #selector(NSTableView.reloadData as (NSTableView) -> () -> Void))
        reused.layoutSubtreeIfNeeded()
        let narrow = field.frame.width
        reused.showReference(nil, values: [], size: 14, identifier: "b", target: grid, action: #selector(NSTableView.reloadData as (NSTableView) -> () -> Void))
        reused.layoutSubtreeIfNeeded()
        try check(descendants(NSButton.self, in: reused).allSatisfy(\.isHidden) && field.frame.width == 94 && narrow < 94, "a reused cell drops the arrow and restores the text width")
        reused.showReference(found["ghost"], values: [.integer("7")], size: 14, identifier: "c", target: grid, action: #selector(NSTableView.reloadData as (NSTableView) -> () -> Void))
        let again = descendants(NSButton.self, in: reused)
        try check(again.count == 1 && !again[0].isHidden && !again[0].isEnabled, "a reused cell takes the state of its new reference")

        let metadata = source.references
        source.references = [:]; try await stage.draw()
        try check(arrow(grid, 0, "zeme") == nil, "losing reference metadata removes visible arrows")
        source.references = metadata; try await stage.draw()
        try check(arrow(grid, 0, "zeme") != nil, "new reference metadata refreshes visible cells")

        var edit = source.editRow(at: 0)!
        edit.changes["region_country"] = .text("CZ"); source.stage(edit); try await stage.draw()
        try check(arrow(grid, 0, "region_code") == nil && arrow(grid, 0, "region_country") == nil && arrow(grid, 0, "zeme") != nil,
                  "an edited key hides its arrows until it is saved")
        source.discard()
        var deletion = source.editRow(at: 0)!; deletion.deleted = true
        source.stage([deletion, RowChange(original: nil, changes: ["zeme": .text("CZ")])]); try await stage.draw()
        try check(arrow(grid, 0, "zeme") == nil && arrow(grid, 3, "zeme") == nil, "deleted and inserted rows have no arrows")
        source.discard(); try await stage.draw()

        await workspace.open(table("Zeme")); workspace.activeID = source.id; try await stage.draw()
        stage.window.makeFirstResponder(nil)
        let count = workspace.tabs.count
        workspace.log.removeAll()
        arrow(source.grid!, 0, "zeme")!.performClick(nil)
        try await stage.settle { workspace.active !== source && workspace.active?.totalCount != nil }
        let opened = workspace.active!
        try check(workspace.tabs.count == count + 1 && workspace.tabs.last === opened && !opened.isPreview && opened.object == table("Zeme") && opened.title == "Zeme",
                  "following a reference appends and activates a new tab even when the table is already open")
        try check(opened.result.rows == [[.text("CZ"), .text("Česko")]] && opened.totalCount == 1, "the new tab shows only the referenced row")
        try check(opened.filterEditorVisible && opened.filters == opened.appliedFilters && opened.filters.map(\.column) == ["Kod"]
                    && opened.filters[0].operation == .equals && opened.filters[0].value == "CZ" && opened.filters[0].typed == .text("CZ"),
                  "the new tab shows the applied filter in its filter editor")
        try check(workspace.log.entries.count == 1, "the new tab loads once, already filtered")
        try check(opened.grid != nil && stage.window.firstResponder === opened.grid, "the new tab's grid has keyboard focus")
        try check(source.editor == nil && source.changes.isEmpty && source.grid == nil, "following a reference does not edit the source")
        try snapshot(stage.window, "references-opened")

        workspace.activeID = source.id; try await stage.settle { source.grid != nil }
        arrow(source.grid!, 0, "region_country")!.performClick(nil)
        try await stage.settle { workspace.active !== source && workspace.active?.totalCount != nil }
        try check(workspace.active!.filters.map(\.column) == ["code", "country"] && workspace.active!.filters[0].typed == .integer("1")
                    && workspace.active!.result.rows == [[.text("SK"), .integer("1"), .text("Bratislava")]], "a composite reference filters on every key column")

        workspace.activeID = source.id; try await stage.settle { source.grid != nil }
        arrow(source.grid!, 2, "parent_id")!.performClick(nil)
        try await stage.settle { workspace.active !== source && workspace.active?.totalCount != nil }
        try check(workspace.active!.object == place && workspace.active!.result.rows.map(\.first) == [.integer("2")] && source.appliedFilters.isEmpty,
                  "a self-reference opens the same table in another tab")

        workspace.activeID = source.id; try await stage.settle { source.grid != nil }
        let before = workspace.tabs.count
        source.selected = nil; source.focusedColumn = nil; try await stage.draw()
        let faded = arrow(source.grid!, 0, "ghost")!
        _ = click(faded); try await stage.draw()
        try check(workspace.tabs.count == before && source.focusedRow == 0 && source.focusedColumn == "ghost", "a mouse click on an unreadable arrow reaches its cell")
        source.selected = 2; source.focusedColumn = "note"; try await stage.draw()
        let spot = click(arrow(source.grid!, 0, "zeme")!)
        try await stage.settle { workspace.active !== source && workspace.active?.totalCount != nil }
        let followed = workspace.active!
        try check(workspace.tabs.count == before + 1 && followed.object == table("Zeme") && source.selectedRows == [2] && source.focusedColumn == "note", "a mouse click follows the arrow without selecting its row")
        followed.filterEditorVisible = false; try await stage.draw()
        _ = click(followed.grid!, count: 2, at: spot); try await stage.draw()
        try check(workspace.tabs.count == before + 1 && followed.grid!.handler!.editing == nil, "the second half of a double click does not edit the new tab")
        let name = followed.grid!.view(atColumn: 1, row: 0, makeIfNecessary: true)!
        _ = click(name); _ = click(name, count: 2); try await stage.draw()
        try check(followed.grid!.handler!.editing?.column == "nazev", "a double click in one tab still edits its cell")
        stage.window.makeFirstResponder(followed.grid); try await stage.draw()

        let tabs = workspace.tabs.count
        await workspace.open(found["ghost"]!, values: [.integer("7")]); await workspace.open(found["zeme"]!, values: [.null])
        try check(workspace.tabs.count == tabs, "unreadable and NULL references open nothing")
        await workspace.open(DatabaseObject(name: "place_names", kind: .view))
        try check(workspace.active!.references.isEmpty && workspace.active!.result.rows.count == 3, "views have no references")

        try await lateReferences(stage)

        let old = try JSONDecoder().decode(DatabaseObject.self, from: Data(#"{"name":"place","kind":"Table"}"#.utf8))
        try check(old == place, "objects saved before database qualifiers still decode")
        await stage.close()
    }

    /// References load after the rows, when the columns already have their widths.
    private static func lateReferences(_ stage: Stage) async throws {
        let workspace = stage.workspace!, visit = table("visit")
        let page = try await stage.session.page(of: visit, filters: [], sortColumn: nil, descending: false, offset: 0, limit: 10, keyColumns: [])
        let schema = try await stage.session.schema(of: visit, driver: .sqlite)
        let references = try await stage.session.references(of: visit, driver: .sqlite)
        func show(_ prepare: (WorkspaceTab) -> Void = { _ in }) async throws -> (WorkspaceTab, NSTableColumn) {
            let tab = WorkspaceTab(title: visit.title, object: visit)
            tab.schema = schema; tab.result = page.result; tab.totalCount = page.count; prepare(tab)
            workspace.tabs.append(tab); workspace.activeID = tab.id
            try await stage.settle { tab.grid?.tableColumns.isEmpty == false }
            return (tab, tab.grid!.tableColumns[0])
        }
        let allowance = GridAppearance.arrowWidth(GridAppearance.arrowSize(14))
        let (automatic, column) = try await show()
        let before = column.width, other = automatic.grid!.tableColumns[1].width
        automatic.references = references; try await stage.draw()
        try check(arrow(automatic.grid!, 0, "land_code") != nil && column.width == before + allowance && automatic.grid!.tableColumns[1].width == other,
                  "a reference that arrives late widens its automatic column only")
        automatic.references = [:]; try await stage.draw()
        automatic.references = references; try await stage.draw()
        try check(column.width == before + allowance, "refreshing references neither shrinks nor widens the column again")

        let (dragged, narrow) = try await show()
        narrow.width = 90; dragged.references = references; try await stage.draw()
        try check(narrow.width == 90, "a late reference keeps a width the user just changed")
        let (saved, fixed) = try await show { $0.gridWidths["land_code"] = before }
        saved.references = references; try await stage.draw()
        try check(fixed.width == before && arrow(saved.grid!, 0, "land_code") != nil, "a late reference keeps a saved width")
        let (away, _) = try await show()
        workspace.activeID = automatic.id; try await stage.settle { automatic.grid != nil }
        away.references = references; workspace.activeID = away.id; try await stage.settle { away.grid != nil }
        try check(away.grid!.tableColumns[0].width == before + allowance, "a reference that arrives while another tab is shown still gets its room")

        let place = table("place")
        await workspace.open(place, newTab: true)
        let edited = workspace.active!, known = edited.references
        edited.references = [:]; try await stage.settle { edited.grid?.numberOfRows == 3 }
        let grid = edited.grid!, note = grid.tableColumns.firstIndex { $0.title == "note" }!
        grid.handler!.edit(in: grid, row: 0, column: note)
        let field = (grid.view(atColumn: note, row: 0, makeIfNecessary: true) as! NSTableCellView).textField!
        field.currentEditor()?.string = "typed"
        edited.references = known; try await stage.draw()
        try check(grid.handler!.editing?.column == "note" && field.currentEditor()?.string == "typed", "references that arrive during an edit leave the cell editor alone")
        stage.window.makeFirstResponder(grid); try await stage.draw()
        try check(edited.changes.first?.changes == ["note": .text("typed")] && arrow(grid, 0, "zeme") != nil, "arrows appear once the edit ends")
        edited.discard()
    }

    private static func listening(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    static func crossDatabaseReferences() async throws {
        guard listening(33461) else { print("SKIP: cross-database references need the MariaDB fixture in Tests/Fixtures/MariaDB"); return }
        var profile = ConnectionProfile()
        profile.name = "Shop"; profile.port = "33461"; profile.user = "browser"; profile.database = "refs_shop"; profile.verifyTLS = false
        let stage = try await Stage(profile, password: "local-fixture")
        let workspace = stage.workspace!, session = stage.session
        let orders = table("orders"), crm = table("customers", in: "refs_crm"), shop = table("customers")
        let found = try await session.references(of: orders, driver: .mariaDB)
        try check(found["customer_id"]?.object == crm && found["customer_id"]?.readable == true, "a reference to another database keeps its database")
        try check(found["local_customer_id"]?.object == shop && workspace.objects.contains(shop), "a reference inside the current database is a plain catalog object")
        try check(found["region_code"] == ColumnReference(object: table("regions", in: "refs_crm"), columns: [.init(local: "region_country", referenced: "country"), .init(local: "region_code", referenced: "code")], readable: true),
                  "a composite MariaDB reference keeps its key order")
        try check(found["ledger_id"]?.object == table("ledgers", in: "refs_private") && found["ledger_id"]?.readable == false, "a table without privileges is not readable")
        try check(found["parent_id"]?.object == orders, "a MariaDB self-reference stays in the current database")

        // Another session's lock on a referenced table blocks the probe, but not the rows.
        let blocker = DatabaseSession(); _ = try await blocker.open(profile, password: "local-fixture")
        _ = try await blocker.query("LOCK TABLES customers WRITE")
        let opening = Task { await workspace.open(orders) }
        for _ in 0..<40 where workspace.active?.totalCount == nil { try await stage.draw() }
        let shown = workspace.active?.result.rows.count, early = workspace.active?.references.isEmpty, busy = workspace.active?.busy
        _ = try await blocker.query("UNLOCK TABLES"); await blocker.close(); await opening.value
        try check(shown == 3 && early == true && busy == false && workspace.active?.references.count == 6, "a locked referenced table does not hold back the first page")
        let source = workspace.active!
        try await stage.settle { source.grid?.numberOfRows == 3 }
        try check(arrow(source.grid!, 0, "ledger_id")?.isEnabled == false && arrow(source.grid!, 2, "region_country") == nil, "arrows reflect MariaDB privileges and NULLs")
        try snapshot(stage.window, "references-mariadb")
        stage.window.makeFirstResponder(nil)
        arrow(source.grid!, 0, "customer_id")!.performClick(nil)
        try await stage.settle { workspace.active !== source && workspace.active?.totalCount != nil }
        let tab = workspace.active!
        try check(tab.title == "refs_crm.customers" && tab.object == crm && tab.result.rows == [[.integer("5"), .text("CRM Bob"), .text("retail")]],
                  "a cross-database tab reads the referenced database")
        try check(stage.window.firstResponder === tab.grid, "a cross-database tab takes keyboard focus")
        try snapshot(stage.window, "references-cross-database")
        try check(tab.schema?.columns.map(\.name) == ["id", "name", "segment"] && tab.canEdit(0), "the schema comes from the referenced database")

        func names(_ database: String) async throws -> [String] {
            try await session.query("SELECT name FROM \(database).customers ORDER BY id").rows.map { $0[0].display }
        }
        let shopNames = try await names("refs_shop"), crmNames = try await names("refs_crm")
        var edit = tab.editRow(at: 0)!; edit.changes["name"] = .text("Edited"); tab.stage(edit)
        let preview = try ChangeSQL.statement(edit, object: crm, schema: tab.schema!, driver: .mariaDB)
        try check(preview.preview.hasPrefix("UPDATE `refs_crm`.`customers` SET"), "the change preview names the database")
        await workspace.commit(tab)
        let edited = try await names("refs_crm"), untouched = try await names("refs_shop")
        let commitError = tab.commitError
        _ = try await session.query("UPDATE refs_crm.customers SET name='CRM Bob' WHERE id=5")
        try check(commitError == nil && edited == ["CRM Alice", "Edited", "CRM Carol"] && untouched == shopNames && tab.result.rows[0][1] == .text("Edited"),
                  "committing in a cross-database tab changes only the referenced database")
        tab.stage(RowChange(original: nil, changes: ["id": .integer("90"), "name": .text("Inserted")]))
        await workspace.commit(tab)
        tab.appliedFilters = [ColumnFilter(column: "id", operation: .equals, value: "90", typed: .integer("90"))]
        await workspace.load(tab)
        try check(tab.result.rows.count == 1, "inserting in a cross-database tab adds the row there")
        tab.stage(tab.deletions([0])); await workspace.commit(tab)
        let restored = try await names("refs_crm"), stillUntouched = try await names("refs_shop")
        try check(restored == crmNames && stillUntouched == shopNames, "deleting in a cross-database tab removes the row there")

        func section(_ name: String, of object: DatabaseObject) async throws -> [[String]] {
            try await session.structure(object, driver: .mariaDB, section: name).rows.map { $0.map(\.display) }
        }
        let columns = try await section("Columns", of: crm), indexes = try await section("Indexes", of: crm)
        let triggers = try await section("Triggers", of: crm), ddl = try await section("DDL", of: crm)
        let keys = try await section("Foreign Keys", of: table("contacts", in: "refs_crm")), shopTriggers = try await section("Triggers", of: shop)
        try check(columns.count == 3 && indexes.contains { $0.contains("ix_crm_segment") } && triggers.map(\.first) == ["customers_guard"] && shopTriggers.isEmpty
                    && ddl[0][1].contains("segment") && keys.map(\.first) == ["fk_contact_customer"], "every structure section describes the referenced database")
        let nested = try await session.references(of: table("contacts", in: "refs_crm"), driver: .mariaDB)
        try check(nested["customer_id"]?.object == crm, "references of a cross-database table resolve against its own database")

        let defaults = BrowserPreferences.defaults
        defaults.set(true, forKey: "estimateRows"); defaults.set(1, forKey: "estimateThreshold")
        let estimated = try await session.page(of: table("regions", in: "refs_crm"), filters: [], sortColumn: nil, descending: false, offset: 0, limit: 2, keyColumns: [])
        defaults.removeObject(forKey: "estimateRows"); defaults.removeObject(forKey: "estimateThreshold")
        try check(estimated.estimated && estimated.result.rows.count == 2, "row estimates read the referenced database's statistics")

        func export(_ format: ExportFormat) async throws -> String {
            let file = stage.directory.appending(path: UUID().uuidString)
            _ = try await session.export(ExportRequest(destination: file, overwrite: false, driver: .mariaDB, format: format, scope: .table, csv: CSVSettings(), object: crm,
                columns: ["id", "name"], rows: [], read: TableRead(object: crm, filters: [], sortColumn: "id", descending: false),
                includeDDL: true, includeData: true, includeDrop: false, outputTable: crm.name))
            return try String(contentsOf: file, encoding: .utf8)
        }
        let csv = try await export(.csv), sql = try await export(.sql)
        try check(csv.contains("CRM Alice") && !csv.contains("Shop") && sql.contains("ix_crm_segment") && sql.contains("CRM Carol"), "exports read the referenced database")
        let copied = try GridClipboard.encode([[.integer("1")]], fields: ["id"], format: .sql, table: crm, driver: .mariaDB)
        try check(copied == "INSERT INTO `refs_crm`.`customers` (`id`) VALUES (1);", "copied INSERT statements name the database")

        let tabTarget = ImportCSVView.Target.existing(crm), localTarget = ImportCSVView.Target.existing(shop)
        try check(workspace.database(of: tabTarget.object) == "refs_crm" && workspace.database(of: localTarget.object) == "refs_shop"
                    && workspace.database(of: ImportCSVView.Target.newTable.object) == "refs_shop", "the import sheet names the database of its destination")
        let input = stage.directory.appending(path: "import.csv")
        try "id,name\n91,Imported\n".write(to: input, atomically: true, encoding: .utf8)
        var settings = CSVSettings(); settings.header = true; settings.delimiter = ","
        _ = try await session.importCSV(CSVDocument(file: input, settings: settings), mapping: ["id", "name"], object: crm, driver: .mariaDB)
        let imported = try await names("refs_crm"), notImported = try await names("refs_shop")
        _ = try await session.query("DELETE FROM refs_crm.customers WHERE id=91")
        try check(imported.last == "Imported" && notImported == shopNames, "CSV import writes to the referenced database")
        let refused = try? await session.planObjectOperation(ObjectOperationTarget(object: crm, operation: .drop), driver: .mariaDB, name: "", definition: "", includeData: false, unique: false)
        try check(refused == nil, "object operations refuse a table from another database")

        workspace.rememberOnClose()
        let other = DatabaseSession(); _ = try await other.open(profile, password: "local-fixture")
        let reopened = Workspace(profile: profile, session: other, database: "refs_shop", password: "local-fixture", sshPassword: "", notebook: workspace.notebook)
        await reopened.start()
        try check(reopened.tabs.map(\.object) == [orders], "restoring skips cross-database tabs and keeps the others")
        try await workspace.switchDatabase(to: "refs_crm")
        try check(workspace.tabs.isEmpty, "switching the database closes cross-database tabs")
        await other.close(); await stage.close()
    }
}
