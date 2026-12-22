#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
dir="$(mktemp -d)"
trap '/bin/rm -rf -- "$dir"' EXIT
{
  print 'import AppKit; import SwiftUI; import Darwin'
  awk '/^struct ProcessReading/{on=1} /^private struct ProcessResourcesView/{exit} on' Processes.swift
  sed -n '/^private struct NativeProcessTable:/,$p' Processes.swift
} > "$dir/TableTest.swift"
cat >> "$dir/TableTest.swift" <<'SWIFT'
@main struct TableTest {
    @MainActor static func main() {
        _ = NSApplication.shared
        let rows = ProcessReading.parse("""
        42 1 4 local 12.5 2048 R+ 0:12.34 /Applications/Alpha.app/Contents/MacOS/Alpha
        43 1 4 local 1.0 1024 S 0:01.00 /usr/libexec/beta
        """)
        precondition(rows.count == 2)
        var picked: pid_t?
        var actions: [String] = []
        var sorts: [KeyPathComparator<ProcessReading>] = []
        func model(_ rows:[ProcessReading],_ selected:pid_t?) -> NativeProcessTable {
            NativeProcessTable(rows:rows,icons:[:],selected:selected,selectedTarget:nil,select:{ picked=$0 },
                changeSort:{ sorts=$0 },inspect:{ actions.append("inspect:\($0.pid)") },reveal:{ actions.append("reveal:\($0.pid)") },copy:{ actions.append("copy:\($0.pid)") },end:{ _,_ in })
        }
        let coordinator = model(rows,42).makeCoordinator()
        let table = NSTableView(frame:NSRect(x:0,y:0,width:900,height:500))
        let columns = NativeProcessTable.Column.allCases.map { column in
            let col = NSTableColumn(identifier:.init(column.rawValue))
            table.addTableColumn(col)
            return col
        }
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.update(model(rows,42),table:table)
        precondition(table.numberOfRows == 2 && table.selectedRow == 0)
        precondition(coordinator.performSelected(.inspect))
        precondition(coordinator.performSelected(.reveal))
        precondition(coordinator.performSelected(.copy))
        precondition(!coordinator.performSelected(.end))
        precondition(actions == ["inspect:42","reveal:42","copy:42"])
        precondition(NativeProcessTable.RowAction.key("\r",modifiers:[]) == .inspect)
        precondition(NativeProcessTable.RowAction.key("k",modifiers:[]) == .end)
        precondition(NativeProcessTable.RowAction.key("c",modifiers:[.command]) == nil)
        let first = coordinator.tableView(table,viewFor:columns[0],row:0) as? NSTableCellView
        precondition(first?.textField?.stringValue == "Alpha")
        precondition(first?.imageView?.image != nil)
        coordinator.update(model(rows.reversed(),42),table:table)
        precondition(table.selectedRow == 1 && picked == nil)
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        precondition(picked == 43)
        table.sortDescriptors = [NSSortDescriptor(key:"cpu",ascending:false)]
        coordinator.tableView(table,sortDescriptorsDidChange:[])
        precondition(rows.reversed().sorted(using:sorts).map(\.pid) == [42,43])
        coordinator.update(model([],43),table:table)
        precondition(table.numberOfRows == 0 && table.selectedRow == -1)
        print("PASS: native process table values, icons, sort, filter, and selection across reordering.")
    }
}
SWIFT
xcrun swiftc -parse-as-library "$dir/TableTest.swift" -o "$dir/test"
"$dir/test"
