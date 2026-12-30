import AppKit
import SwiftUI

/// NSTableView supplies native multiple selection and virtualization. The
/// context-click location is independent of the selected rows.
struct DataGrid: NSViewRepresentable {
    let workspace: Workspace
    let tab: WorkspaceTab
    @AppStorage("gridFontSize", store: BrowserPreferences.defaults) private var gridFontSize = 14.0

    @TableStylePreference private var style

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        let table = GridTable()
        table.allowsMultipleSelection = true; table.allowsEmptySelection = true
        GridAppearance.configure(table)
        table.setAccessibilityLabel("Data Grid"); table.setAccessibilityIdentifier("Data Grid")
        scroll.documentView = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let table = scroll.documentView as! GridTable
        style.apply(to: table, scroll: scroll)
        if let handler = table.handler, handler.tab === tab {
            handler.update(table, fontSize: gridFontSize, style: style)
            return
        }
        let previousColumns = table.handler?.columns
        table.releaseTab()
        let handler = GridDelegate(workspace: workspace, tab: tab)
        handler.columns = previousColumns ?? []
        handler.applying = true
        table.handler = handler; tab.grid = table
        table.delegate = handler; table.dataSource = handler
        handler.update(table, fontSize: gridFontSize, style: style, switchingTab: true)
        if let origin = tab.gridOrigin {
            let clip = scroll.contentView
            clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        } else if previousColumns != nil {
            // AppKit's top position allows for a floating header above the first row.
            table.scrollToBeginningOfDocument(nil)
        }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? GridTable)?.releaseTab()
    }

    final class GridTable: NSTableView {
        var handler: GridDelegate?
        private weak var pressed: GridDelegate?
        func releaseTab() {
            guard let handler else { return }
            if handler.editing != nil { window?.endEditing(for: self) }
            let tab = handler.tab
            for column in tableColumns { tab.gridWidths[column.title] = column.width }
            tab.gridOrigin = enclosingScrollView?.contentView.bounds.origin
            if tab.grid === self { tab.grid = nil }
            handler.applying = true
            delegate = nil; dataSource = nil
            self.handler = nil
        }
        override func becomeFirstResponder() -> Bool {
            let result = super.becomeFirstResponder()
            if result { handler?.workspace.focusArea = .grid }
            return result
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result && handler?.workspace.focusArea == .grid { handler?.workspace.focusArea = nil }
            return result
        }
        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let r = row(at: point), c = column(at: point)
            if event.clickCount == 1 { pressed = handler }
            super.mouseDown(with: event)
            if r >= 0, tableColumns.indices.contains(c) {
                let previous = handler?.tab.focusedRow
                handler?.tab.focusedRow = r
                handler?.tab.focusedColumn = tableColumns[c].title
                if let previous, previous >= 0, previous < numberOfRows { rowView(atRow: previous, makeIfNecessary: false)?.needsDisplay = true }
                rowView(atRow: r, makeIfNecessary: false)?.needsDisplay = true
            }
            // Following a reference can show another tab between the two clicks.
            if event.clickCount == 2 && pressed === handler && r >= 0 && c >= 0 { handler?.edit(in: self, row: r, column: c) }
        }
        override func rightMouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let menu = handler?.menu(row: row(at: point), column: column(at: point)) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
        func restoreCellFocus() {
            guard let handler, let row = handler.tab.selected, row < numberOfRows else { return }
            scrollRowToVisible(row)
            if let column = tableColumns.firstIndex(where: { $0.title == handler.tab.focusedColumn }) { scrollColumnToVisible(column) }
            window?.makeFirstResponder(self)
            needsDisplay = true
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36, event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty, let handler, let row = handler.tab.selected,
               let column = tableColumns.firstIndex(where: { $0.title == handler.tab.focusedColumn }) {
                handler.edit(in: self, row: row, column: column); return
            }
            if KeyBinding(event: event) == Keymap.saved[.detail] {
                handler?.workspace.showDetails.toggle()
            } else { super.keyDown(with: event) }
        }
        @objc func copy(_ sender: Any?) { handler?.copySelected(format: .text) }
    }

    final class SelectionRow: NSTableRowView {
        weak var grid: NSTableView?
        override var interiorBackgroundStyle: NSView.BackgroundStyle {
            (grid?.numberOfSelectedRows ?? 0) > 1 ? .normal : super.interiorBackgroundStyle
        }
        override func drawSelection(in dirtyRect: NSRect) {
            guard let table = grid as? GridTable else { super.drawSelection(in: dirtyRect); return }
            let row = table.row(for: self)
            guard row >= 0 else { return }
            if table.numberOfSelectedRows > 1 {
                let selected = table.selectedRowIndexes
                NSColor.controlAccentColor.withAlphaComponent(0.045).setFill(); bounds.fill()
                NSColor.controlAccentColor.setFill()
                if row == 0 || !selected.contains(row - 1) { NSRect(x: 0, y: 0, width: bounds.width, height: 1.5).fill() }
                if !selected.contains(row + 1) { NSRect(x: 0, y: bounds.maxY - 1.5, width: bounds.width, height: 1.5).fill() }
                NSRect(x: 0, y: 0, width: 1.5, height: bounds.height).fill()
                NSRect(x: bounds.maxX - 1.5, y: 0, width: 1.5, height: bounds.height).fill()
            } else { super.drawSelection(in: dirtyRect) }
            if let tab = table.handler?.tab, tab.selected == row,
               let index = table.tableColumns.firstIndex(where: { $0.title == tab.focusedColumn }) {
                let cell = convert(table.frameOfCell(atColumn: index, row: row), from: table)
                NSColor.systemOrange.setStroke()
                let path = NSBezierPath(rect: cell.insetBy(dx: 1, dy: 1)); path.lineWidth = 1.5; path.stroke()
            }
        }
    }

    @MainActor final class GridDelegate: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        private static let ascendingIndicator = sortIndicator(descending: false)
        private static let descendingIndicator = sortIndicator(descending: true)

        private static func sortIndicator(descending: Bool) -> NSImage {
            // AppKit scales indicators to a fixed slot. Padding keeps the chevron small.
            let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { _ in
                NSColor.black.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 1.1; path.lineCapStyle = .round; path.lineJoinStyle = .round
                let edge: CGFloat = descending ? 7.5 : 4.5
                let tip: CGFloat = descending ? 4.5 : 7.5
                path.move(to: NSPoint(x: 3, y: edge))
                path.line(to: NSPoint(x: 6, y: tip))
                path.line(to: NSPoint(x: 9, y: edge))
                path.stroke()
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = descending ? "Descending" : "Ascending"
            return image
        }
        let workspace: Workspace
        let tab: WorkspaceTab
        var columns: [(index: Int, name: String)] = []
        var rows: [[SQLValue]] = []
        var markers: [Int: [String: String]] = [:]
        private var references: [String: ColumnReference] = [:]
        /// References by result column, with the positions of all columns in their constraint.
        private var links: [Int: (reference: ColumnReference, positions: [Int])] = [:]
        var style = TableStyle()
        var fontSize = 12.0
        var applying = false
        var editing: (row: Int, column: String, draft: RowChange)?
        init(workspace: Workspace, tab: WorkspaceTab) { self.workspace = workspace; self.tab = tab }

        func update(_ table: GridTable, fontSize: Double, style: TableStyle, switchingTab: Bool = false) {
            let fontChanged = self.fontSize != fontSize || self.style != style
            self.style = style
            self.fontSize = fontSize
            let height = max(22, fontSize + 14)
            if table.rowHeight != height { table.rowHeight = height }
            let display = tab.displayed
            let visible = display.columns.enumerated().filter { !tab.hiddenColumns.contains($0.element) }
            let newMarkers = tab.cellMarkers
            let changedColumns = columns.map(\.name) != visible.map(\.element) || columns.map(\.index) != visible.map(\.offset)
            let newReferences = tab.references, changedReferences = references != newReferences
            if changedColumns || changedReferences || switchingTab {
                references = newReferences; links = [:]
                for (index, name) in display.columns.enumerated() {
                    guard let reference = references[name] else { continue }
                    let positions = reference.columns.compactMap { display.columns.firstIndex(of: $0.local) }
                    if positions.count == reference.columns.count { links[index] = (reference, positions) }
                }
            }
            func automaticWidth(_ index: Int, _ name: String) -> CGFloat {
                let accessory = links[index] == nil ? 0 : GridAppearance.arrowWidth(GridAppearance.arrowSize(fontSize))
                let width = GridAppearance.width(name, index: index, rows: display.rows, fontSize: fontSize, family: style.family, accessory: accessory)
                tab.widthsWithoutArrow[name] = links[index] == nil ? width : nil
                return width
            }
            applying = true
            defer { applying = false }
            if changedColumns {
                for column in table.tableColumns { table.removeTableColumn(column) }
                columns = visible.map { ($0.offset, $0.element) }
                for column in columns {
                    let model = GridAppearance.column(column.name, index: column.index, rows: display.rows, fontSize: fontSize, family: style.family,
                                                      savedWidth: tab.gridWidths[column.name] ?? automaticWidth(column.index, column.name))
                    table.addTableColumn(model)
                }
            } else if switchingTab {
                for (model, column) in zip(table.tableColumns, columns) {
                    let width = tab.gridWidths[column.name] ?? automaticWidth(column.index, column.name)
                    if width != model.width { model.width = width }
                }
            }
            // References arrive after the first rows. A width the user has changed no longer matches.
            for model in table.tableColumns {
                guard let index = Int(model.identifier.rawValue), links[index] != nil, tab.widthsWithoutArrow[model.title] == model.width else { continue }
                model.width = max(model.width, automaticWidth(index, model.title))
            }
            for column in table.tableColumns {
                let sorted = column.title == tab.sortColumn
                let indicator = sorted ? (tab.descending ? Self.descendingIndicator : Self.ascendingIndicator) : nil
                if table.indicatorImage(in: column) !== indicator { table.setIndicatorImage(indicator, in: column) }
                column.headerToolTip = sorted ? column.title + (tab.descending ? " · Descending" : " · Ascending") : nil
            }
            // Reloading would drop an active cell editor, which reloads the table itself when it ends.
            if switchingTab || changedColumns || (changedReferences && editing == nil) || fontChanged || display.rows != rows || markers != newMarkers {
                rows = display.rows; markers = newMarkers; table.reloadData()
            }
            let indices = IndexSet(tab.selectedRows.filter(rows.indices.contains))
            if indices != table.selectedRowIndexes { table.selectRowIndexes(indices, byExtendingSelection: false) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("DataRow")
            let view = (tableView.makeView(withIdentifier: id, owner: self) as? SelectionRow) ?? SelectionRow()
            view.identifier = id; view.grid = tableView
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Int(tableColumn.identifier.rawValue),
                  rows.indices.contains(row), rows[row].indices.contains(column) else { return nil }
            let cell = GridAppearance.cell(in: tableView)
            cell.textField?.delegate = self
            let value = rows[row][column], name = tableColumn.title
            let marker = markers[row]?[name]
            let prefix = marker == "minus.circle" ? "− " : marker == "plus.circle" ? "+ " : marker == nil ? "" : "✎ "
            GridAppearance.show(value, in: cell, size: fontSize, prefix: prefix, style: style)
            cell.textField?.setAccessibilityIdentifier("grid-\(row)-\(name)")
            let link = link(row: row, column: column)
            cell.showReference(link?.reference, values: link?.values ?? [], size: fontSize, identifier: "reference-\(row)-\(name)",
                               target: self, action: #selector(openReference(_:)))
            return cell
        }
        /// Nothing to follow for a NULL key or for one with a pending change.
        private func link(row: Int, column: Int) -> (reference: ColumnReference, values: [SQLValue])? {
            guard let link = links[column], rows.indices.contains(row) else { return nil }
            if let marked = markers[row], link.reference.columns.contains(where: { marked[$0.local] != nil }) { return nil }
            let values = link.positions.map { rows[row][$0] }
            return values.contains(.null) ? nil : (link.reference, values)
        }
        @objc private func openReference(_ sender: NSButton) {
            guard let table = tab.grid else { return }
            let column = table.column(for: sender)
            guard table.tableColumns.indices.contains(column), let index = Int(table.tableColumns[column].identifier.rawValue),
                  let link = link(row: table.row(for: sender), column: index) else { return }
            // The next tab reuses this table view, which refuses focus while it is still empty.
            table.window?.makeFirstResponder(table)
            Task { await workspace.open(link.reference, values: link.values) }
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let table = notification.object as? NSTableView else { return }
            tab.selectedRows = Set(table.selectedRowIndexes)
            table.enumerateAvailableRowViews { view, _ in
                // A row which was already selected does not get AppKit's normal
                // background-style update when another row joins the selection.
                for column in 0..<view.numberOfColumns {
                    if let cell = view.view(atColumn: column) as? NSTableCellView {
                        cell.backgroundStyle = view.interiorBackgroundStyle
                    }
                }
                view.needsDisplay = true
            }
        }
        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard !tab.busy else { return }
            let name = tableColumn.title
            tab.descending = tab.sortColumn == name ? !tab.descending : false
            tab.sortColumn = name; tab.offset = 0
            Task { await workspace.load(tab) }
        }

        func edit(in table: NSTableView, row: Int, column: Int) {
            guard workspace.connected, tab.canEdit(row), columns.indices.contains(column),
                  let draft = tab.editRow(at: row),
                  let field = (table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField else { return }
            let info = columns[column]
            guard tab.schema?.columns.first(where: { $0.name == info.name })?.generated == false else { return }
            tab.keepOpen()
            let value = rows[row][info.index]
            if case .blob = value { tab.editor = draft; return }
            editing = (row, info.name, draft)
            field.stringValue = value == .null ? "" : value.display
            field.isEditable = true; field.isSelectable = true; field.selectText(nil)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let edit = editing, let field = notification.object as? NSTextField else { return }
            editing = nil
            field.isEditable = false; field.isSelectable = false
            let cancelled = (notification.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue
            if !cancelled {
                var draft = edit.draft
                draft.defaults.remove(edit.column)
                let new = SQLValue.text(field.stringValue)
                if let old = draft.original?[edit.column], old != .null && old.display == field.stringValue {
                    draft.changes.removeValue(forKey: edit.column)
                } else { draft.changes[edit.column] = new }
                tab.stage(draft)
            }
            if let table = field.superview?.superview?.superview as? NSTableView { table.reloadData() }
        }

        func copySelected(format: RowCopyFormat, fallback: Int? = nil) {
            let indices = tab.selectedRows.isEmpty ? fallback.map { [$0] } ?? [] : tab.selectedRows.sorted()
            let values = indices.filter(rows.indices.contains).map { i in columns.map { rows[i][$0.index] } }
            do { GridClipboard.copy(try GridClipboard.encode(values, fields: columns.map(\.name), format: format, table: tab.object ?? DatabaseObject(name: tab.title, kind: .table), driver: workspace.profile.driver)) }
            catch { tab.error = error.localizedDescription }
        }

        func menu(row: Int, column: Int) -> NSMenu? {
            guard rows.indices.contains(row), columns.indices.contains(column) else { return nil }
            let field = columns[column], value = rows[row][field.index]
            let selected = tab.selectedRows.isEmpty ? Set([row]) : tab.selectedRows
            let metadata = tab.schema?.columns.first { $0.name == field.name }
            let writable = workspace.connected && tab.canEdit(row) && metadata?.generated == false
            let menu = NSMenu(); menu.autoenablesItems = false
            GridContextMenu.item("Quick Look Editor", in: menu) {
                if self.tab.selectedRows.isEmpty { self.tab.selected = row }
                if self.tab.selectedRows.contains(row) { self.tab.focusedRow = row; self.tab.focusedColumn = field.name }
                self.tab.cellEditor = CellEdit(column: field.name, value: value, draft: self.tab.editRow(at: row), writable: writable, nullable: metadata?.nullable == true)
            }
            GridContextMenu.item("Refresh", in: menu, enabled: workspace.connected) { Task { await self.workspace.load(self.tab) } }
            GridContextMenu.item("Paste", in: menu, enabled: writable && NSPasteboard.general.string(forType: .string) != nil) {
                if let text = NSPasteboard.general.string(forType: .string) { self.set(.text(text), row: row, column: field.name) }
            }
            GridContextMenu.item("Add Row", in: menu, enabled: workspace.connected && tab.canInsert) { self.tab.editor = RowChange(original: nil) }
            GridContextMenu.item("Duplicate", in: menu, enabled: workspace.connected && tab.canInsert) { self.tab.duplicate(selected) }
            let values = GridContextMenu.submenu("Set Value", in: menu)
            GridContextMenu.item("Empty String", in: values, enabled: writable) { self.set(.text(""), row: row, column: field.name) }
            GridContextMenu.item("NULL", in: values, enabled: writable && tab.schema?.columns.first(where: { $0.name == field.name })?.nullable == true) { self.set(.null, row: row, column: field.name) }
            GridContextMenu.item("Default", in: values, enabled: writable && (metadata?.defaultSQL != nil || metadata?.nullable == true || tab.draft(at: row)?.original == nil && row >= tab.result.rows.count)) {
                guard var draft = self.tab.editRow(at: row) else { return }
                draft.changes.removeValue(forKey: field.name)
                if draft.original != nil { draft.defaults.insert(field.name) }
                self.tab.stage(draft)
            }
            GridContextMenu.item("From File…", in: values, enabled: writable) {
                let panel = NSOpenPanel()
                if panel.runModal() == .OK, let url = panel.url {
                    do { self.set(.blob(try Data(contentsOf: url)), row: row, column: field.name) }
                    catch { self.tab.error = error.localizedDescription }
                }
            }
            GridContextMenu.item("Copy", in: menu) { self.copySelected(format: .text, fallback: row) }
            GridContextMenu.item("Copy Cell Value", in: menu) { GridClipboard.copy(value.display) }
            GridContextMenu.item("Copy Column Values on This Page", in: menu) { GridClipboard.copy(self.rows.map { $0[field.index].display }.joined(separator: "\n")) }
            let formats = GridContextMenu.submenu("Copy Rows As", in: menu)
            for format in RowCopyFormat.allCases {
                GridContextMenu.item(format.rawValue, in: formats) { self.copySelected(format: format, fallback: row) }
            }
            let filterMenu = GridContextMenu.submenu("Quick Filter", in: menu)
            let options: [(ColumnFilter.Operation, String)] = value == .null ? [(.isNull, "IS NULL"), (.notNull, "IS NOT NULL")] :
                [(.equals, "="), (.notEquals, "<>"), (.less, "<"), (.greater, ">"), (.contains, "CONTAINS"), (.isNull, "IS NULL"), (.notNull, "IS NOT NULL")]
            for (op, symbol) in options {
                let unary = op == .isNull || op == .notNull
                let label = field.name + " " + symbol + (unary ? "" : " " + ChangeSQL.literal(value, driver: workspace.profile.driver))
                GridContextMenu.item(label, in: filterMenu, enabled: workspace.connected) {
                    let filter = ColumnFilter(column: field.name, operation: op, value: unary ? "" : value.display, typed: unary ? nil : value)
                    self.tab.filters = [filter]; self.tab.appliedFilters = [filter]
                    self.tab.filterEditorVisible = true; self.tab.offset = 0
                    Task { await self.workspace.load(self.tab) }
                }
            }
            GridContextMenu.item("Import CSV…", in: menu, enabled: workspace.connected && tab.canInsert && tab.changes.isEmpty) { self.tab.transfer = .importCSV }
            GridContextMenu.item("Export Current Page…", in: menu, enabled: tab.changes.isEmpty) { self.tab.transfer = .exportPage }
            let deletions = tab.deletions(selected)
            GridContextMenu.item("Mark \(deletions.count) Selected Rows for Deletion…", in: menu, enabled: workspace.connected && !deletions.isEmpty) {
                self.tab.deletionReview = deletions
            }
            return menu
        }
        private func set(_ value: SQLValue, row: Int, column: String) {
            guard var draft = tab.editRow(at: row), tab.schema?.columns.first(where: { $0.name == column })?.generated == false else { return }
            draft.defaults.remove(column)
            if draft.original?[column] == value { draft.changes.removeValue(forKey: column) }
            else { draft.changes[column] = value }
            tab.stage(draft)
        }
    }
}
