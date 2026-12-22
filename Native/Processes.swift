import AppKit
import SwiftUI

struct ProcessReading: Identifiable, Sendable {
    let pid: Int32
    let parent: Int32
    let group: Int32
    let owner: String
    let status: String
    let cpuTime: String
    let cpu: Double
    let memory: Int64
    let executable: String
    var applicationName: String?
    var threads: Int? = nil
    var sortableThreads: Int { threads ?? -1 }
    var cpuSeconds: Double {
        let chunks=cpuTime.split(separator:"-",maxSplits:1)
        let clock=chunks.last?.split(separator:":").compactMap { Double($0) } ?? []
        let days=chunks.count > 1 ? (Double(chunks[0]) ?? 0) : 0
        return days*86400 + clock.reduce(0) { $0 * 60 + $1 }
    }
    var id: Int32 { pid }
    var isApp: Bool { applicationName != nil }
    var name: String { applicationName ?? (executable as NSString).lastPathComponent }

    static func parse(_ output: String) -> [Self] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields=line.split(maxSplits:8,whereSeparator:{$0 == " " || $0 == "\t"})
            guard fields.count == 9, let pid=Int32(fields[0]), pid >= 0,
                  let parent=Int32(fields[1]), parent >= 0,
                  let group=Int32(fields[2]), group >= 0,
                  let cpu=Double(fields[4]), cpu.isFinite, cpu >= 0,
                  let kib=Int64(fields[5]), (0...Int64.max/1024).contains(kib) else { return nil }
            let executable=fields[8].trimmingCharacters(in:.whitespaces)
            guard !executable.isEmpty else { return nil }
            return Self(pid:pid,parent:parent,group:group,owner:String(fields[3]),status:String(fields[6]),
                        cpuTime:String(fields[7]),cpu:cpu,memory:kib*1024,executable:executable)
        }
    }

    var stateLabel: String {
        switch status.first {
        case "R": "Runnable"
        case "S", "I": "Sleeping"
        case "U": "Waiting"
        case "T": "Stopped"
        case "Z": "Exited (zombie)"
        default: "Unknown"
        }
    }

    var threadCount: Int? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let bytes = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid,PROC_PIDTASKINFO,0,&info,bytes) == bytes, info.pti_threadnum > 0 else { return nil }
        return Int(info.pti_threadnum)
    }

    static func sample() throws -> [Self] {
        let process=Process(), stdout=Pipe()
        process.executableURL=URL(fileURLWithPath:"/bin/ps")
        // Read executable names only, never command-line arguments.
        process.arguments=["-ww","-A","-o","pid=","-o","ppid=","-o","pgid=","-o","user=","-o","%cpu=","-o","rss=","-o","state=","-o","time=","-o","comm="]
        process.environment=["LC_ALL":"C"]
        process.standardOutput=stdout
        process.standardError=FileHandle.nullDevice
        try process.run()
        let data=stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        let rows=parse(String(decoding:data,as:UTF8.self)).filter { $0.pid != process.processIdentifier }
        guard !rows.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return rows.map { row in
            var snapshot=row
            snapshot.threads=row.threadCount
            return snapshot
        }
    }
}

/// Only normal signals under the current user, never privilege escalation.
struct EndableProcess: Equatable {
    let pid: pid_t
    private let seconds: UInt64
    private let microseconds: UInt64

    static func identify(_ pid: pid_t) -> Self? {
        guard geteuid() != 0, pid > 1, pid != getpid(), Darwin.kill(pid,0) == 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,size) == size,
              info.pbi_flags & UInt32(PROC_FLAG_INEXIT) == 0,
              info.pbi_start_tvsec > 0 else { return nil }
        return Self(pid:pid,seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec)
    }

    var stillMatches: Bool { Self.identify(pid) == self }

    func send(force: Bool) -> Bool {
        guard stillMatches else { return false }
        return Darwin.kill(pid,force ? SIGKILL : SIGTERM) == 0
    }
}

struct ProcessResources: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: Int
        let descriptor: String
        let kind: String
        let address: String
    }
    let entries: [Entry]

    static func parse(_ output:String) -> Self {
        var entries:[Entry]=[]
        var fd="", type="", transport=""
        for line in output.split(whereSeparator:\.isNewline) {
            let value=String(line.dropFirst())
            switch line.first {
            case "f": fd=value; type=""; transport=""
            case "t": type=value
            case "P": transport=value
            case "n":
                guard !fd.isEmpty, !value.isEmpty else { continue }
                entries.append(Entry(id:entries.count,descriptor:fd,kind:transport.isEmpty ? type : transport,address:value))
            default: break
            }
        }
        return Self(entries:entries)
    }

    static func load(pid: pid_t) throws -> Self {
        guard pid > 0 else { throw CocoaError(.fileReadNoPermission) }
        let process=Process(), stdout=Pipe()
        process.executableURL=URL(fileURLWithPath:"/usr/sbin/lsof")
        process.arguments=["-nP","-a","-p",String(pid),"-FftnP","-S","2"]
        process.environment=["LC_ALL":"C"]
        process.standardOutput=stdout
        process.standardError=FileHandle.nullDevice
        try process.run()
        let timeout=DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+6,execute:timeout)
        defer { timeout.cancel() }
        let data=stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadNoPermission) }
        return parse(String(decoding:data,as:UTF8.self))
    }
}

private struct ProcessResourcesView: View {
    let pid: pid_t
    @StateObject private var state = ResourceState()
    @MainActor private final class ResourceState: ObservableObject {
        @Published var value: ProcessResources?
        @Published var unavailable=false
        @Published var generation=0
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("Open files, sockets and ports").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { state.generation += 1 } label: { Label("Refresh",systemImage:"arrow.clockwise") }
            }
            if let value=state.value, !value.entries.isEmpty {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(value.entries) { entry in
                            HStack(alignment:.top,spacing:10) {
                                Text(entry.descriptor).monospacedDigit().frame(width:34,alignment:.leading)
                                Text(entry.kind).foregroundStyle(.secondary).frame(width:50,alignment:.leading)
                                Text(entry.address).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                            }.font(.caption).padding(.vertical,6).padding(.horizontal,12)
                            if entry.id != value.entries.last?.id { Divider().opacity(0.5).padding(.horizontal,12) }
                        }
                    }
                }.dashboardListScrollIndicators().dashboardListCard(12)
            } else if state.unavailable {
                Text("Files and ports are unavailable. The process may have exited or macOS may not grant access.")
                    .foregroundStyle(.secondary)
            } else if state.value != nil {
                Text("No files or ports reported.").foregroundStyle(.secondary)
            } else { ProgressView().controlSize(.small).frame(maxWidth:.infinity,maxHeight:.infinity) }
        }.frame(height:230,alignment:.topLeading)
         .task(id:state.generation) {
             state.value=nil
             state.unavailable=false
             do {
                 let result=try await Task.detached(priority:.utility) { try ProcessResources.load(pid:pid) }.value
                 if !Task.isCancelled { state.value=result }
             } catch { if !Task.isCancelled { state.unavailable=true } }
         }
    }
}

struct ProcessesView: View {
    let panelCornerRadius: CGFloat
    @AppStorage(DashPreferences.sampleInterval) private var interval = 2
    @StateObject private var state = ProcessState()
    @MainActor private final class ProcessState: ObservableObject {
        @Published var rows: [ProcessReading] = []
        @Published var filesOpen=false
        struct AppKey: Equatable {
            let launchDate: Date?
            let bundle: URL?
            let name: String?
            let regular: Bool
        }
        private var appKeys: [pid_t:AppKey] = [:]
        private(set) var icons: [pid_t:NSImage] = [:]
        private(set) var appNames: [pid_t:String] = [:]

        // The largest display is the 27-point inspector icon. A 64-pixel
        // thumbnail stays sharp on Retina without keeping oversized source icons.
        private func thumbnail(_ icon: NSImage) -> NSImage? {
            let pixels = 64
            guard icon.isValid, icon.size.width > 0, icon.size.height > 0,
                  let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,
                      bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,
                      colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
                  let context = NSGraphicsContext(bitmapImageRep:bitmap) else { return nil }
            let canvas = NSRect(x:0,y:0,width:pixels,height:pixels)
            let scale = min(canvas.width/icon.size.width,canvas.height/icon.size.height)
            let size = NSSize(width:icon.size.width*scale,height:icon.size.height*scale)
            let rect = NSRect(x:(canvas.width-size.width)/2,y:(canvas.height-size.height)/2,
                              width:size.width,height:size.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.clear(canvas)
            context.imageInterpolation = .high
            icon.draw(in:rect,from:.zero,operation:.sourceOver,fraction:1)
            NSGraphicsContext.restoreGraphicsState()
            bitmap.size = NSSize(width:32,height:32)
            let image = NSImage(size:bitmap.size)
            image.addRepresentation(bitmap)
            return image
        }

        func updateApps(_ running: [NSRunningApplication]) {
            var next: [pid_t:AppKey] = [:]
            next.reserveCapacity(running.count)
            for app in running {
                let pid = app.processIdentifier
                let key = AppKey(launchDate:app.launchDate,bundle:app.bundleURL,name:app.localizedName,
                                 regular:app.activationPolicy == .regular)
                next[pid] = key
                if appKeys[pid] != key {
                    icons[pid] = app.icon.flatMap(thumbnail)
                    appNames[pid] = key.regular ? key.name : nil
                }
            }
            for pid in appKeys.keys where next[pid] == nil {
                icons[pid] = nil
                appNames[pid] = nil
            }
            appKeys = next
        }
        @Published var query = ""
        @Published var sort = [KeyPathComparator(\ProcessReading.cpu,order:.reverse)]
        @Published var failed = false
        @Published var selected: ProcessReading.ID?
        var selectedTarget: EndableProcess?
        var inspectTarget: EndableProcess?
        @Published var inspecting: ProcessReading?
        @Published var notice: String?
        @Published var pending: QuitRequest?
    }

    private struct LiveInspector<Content: View>: View {
        @ObservedObject var state: ProcessState
        let snapshot: ProcessReading
        let render: (ProcessReading,EndableProcess?,String?)->Content
        var body: some View {
            let current=state.rows.first { $0.pid == snapshot.pid && $0.executable == snapshot.executable }
            let target=state.inspectTarget.flatMap { $0.stillMatches ? $0 : nil }
            return render(current ?? snapshot,target,state.rows.first { $0.pid == snapshot.parent }?.name)
        }
    }

    private func showInspector(_ row: ProcessReading,target: EndableProcess?) {
        state.inspectTarget=target
        state.filesOpen=false
        state.inspecting=row
    }

    private struct QuitRequest: Identifiable {
        let target: EndableProcess
        let name: String
        let owner: String
        let path: String
        var id: pid_t { target.pid }
    }

    private func offer(_ row: ProcessReading, target: EndableProcess) {
        guard target.stillMatches else {
            state.notice = "The process exited or can’t be signaled."
            return
        }
        state.pending = QuitRequest(target:target,name:row.name,owner:row.owner,path:row.executable)
    }

    private func finish(_ request:QuitRequest, force:Bool) {
        guard request.target.stillMatches else {
            state.notice = "The process exited or can’t be signaled."
            return
        }
        state.notice = request.target.send(force:force)
            ? "\(force ? "Force quit" : "Terminate") sent to \(request.name)."
            : "macOS did not accept the signal for \(request.name)."
    }

    private func quitPresented(inInspector:Bool) -> Binding<Bool> {
        Binding(get:{ (state.inspecting != nil) == inInspector && state.pending != nil },
                set:{ if !$0 && (state.inspecting != nil) == inInspector { state.pending=nil } })
    }

    @ViewBuilder private func quitActions(_ request:QuitRequest) -> some View {
        Button("Terminate") { finish(request,force:false) }
        Button("Force Quit",role:.destructive) { finish(request,force:true) }
        Button("Cancel",role:.cancel) {}
    }

    private func quitMessage(_ request:QuitRequest) -> Text {
        Text("PID \(request.id) · \(request.owner)\n\(request.path)\n\nUnsaved work may be lost.")
    }

    private func reveal(_ row: ProcessReading) {
        let path = row.executable
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath:path) else {
            state.notice = "No accessible executable to show in Finder."
            return
        }
        let url = NSRunningApplication(processIdentifier: row.pid)?.bundleURL ?? URL(fileURLWithPath:path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func copy(_ row: ProcessReading) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Process: \(row.name)\nPID: \(row.pid)\nExecutable: \(row.executable)",forType:.string)
        state.notice = "Copied process details."
    }

    private var shown: [ProcessReading] {
        let search=state.query.trimmingCharacters(in:.whitespacesAndNewlines)
        return state.rows.filter {
            search.isEmpty || $0.name.localizedStandardContains(search) || $0.owner.localizedStandardContains(search) || String($0.pid).contains(search)
        }.sorted(using:state.sort)
    }

    var body: some View {
        let visible = shown
        let row = visible.first { $0.pid == state.selected }
        let target = state.selectedTarget.flatMap { $0.pid == row?.pid && $0.stillMatches ? $0 : nil }
        return VStack(spacing:0) {
            HStack(spacing:10) {
                Image(systemName:"list.bullet.indent")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Processes").font(.title2.weight(.semibold))
                if state.failed {
                    Label("Update unavailable",systemImage:"exclamationmark.circle")
                        .foregroundStyle(.secondary).font(.caption.weight(.medium))
                } else {
                    Text(visible.count.formatted())
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal,7).padding(.vertical,3)
                        .background(.primary.opacity(0.055),in:Capsule())
                        .accessibilityLabel("\(visible.count) processes")
                }
                Spacer()
                if let notice=state.notice {
                    Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.padding(.horizontal,18).padding(.top,13).padding(.bottom,5)
            VStack(spacing:0) {
                HStack(spacing:12) {
                    HStack(spacing:6) {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Filter by name, user, or PID",text:$state.query).textFieldStyle(.plain)
                        if !state.query.isEmpty {
                            Button { state.query="" } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).accessibilityLabel("Clear filter")
                        }
                    }
                    .padding(.horizontal,9).padding(.vertical,6).background(.primary.opacity(0.055),in:Capsule())
                    .frame(minWidth:140,maxWidth:280)
                    Spacer(minLength:0)
                    HStack(spacing:6) {
                        rowAction("Inspect", symbol:"info.circle", key:"I", enabled:row != nil) {
                            if let row { showInspector(row,target:target) }
                        }
                        rowAction("Finder", symbol:"folder", key:"E", enabled:row != nil) {
                            if let row { reveal(row) }
                        }
                        rowAction("Copy", symbol:"doc.on.doc", key:"C", enabled:row != nil) {
                            if let row { copy(row) }
                        }
                        rowAction("End", symbol:"stop.circle", key:"K", enabled:target != nil) {
                            if let row, let target { offer(row,target:target) }
                        }
                    }.fixedSize()
                }.padding(.horizontal,16).padding(.top,5).padding(.bottom,10)
                Divider().opacity(0.5)
                NativeProcessTable(rows:visible,icons:state.icons,selected:state.selected,selectedTarget:target,
                    select:{ id in
                        guard state.selected != id else { return }
                        state.selectedTarget=id.flatMap { EndableProcess.identify($0) }
                        state.selected=id
                    }, changeSort:{ state.sort=$0 },
                    inspect:{ row in showInspector(row,target:EndableProcess.identify(row.pid)) },
                    reveal:reveal, copy:copy,
                    end:{ row,target in offer(row,target:target) })
                .overlay {
                    if visible.isEmpty {
                        if state.rows.isEmpty && !state.failed { ProgressView().controlSize(.small).accessibilityLabel("Reading processes") }
                        else { Text(state.failed && state.rows.isEmpty ? "Couldn’t read processes. Retrying…" : "No matching processes.").foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .dashboardListCard(panelCornerRadius,castsShadow:false)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .task(id:interval) { await monitor() }
        .sheet(item:$state.inspecting) { snapshot in
            LiveInspector(state:state,snapshot:snapshot,render:inspector)
        }
        .onChange(of:state.selected) { _,_ in state.notice=nil }
        .alert("End \(state.pending?.name ?? "process")?",isPresented:quitPresented(inInspector:false),
            presenting:state.pending,actions:quitActions,message:quitMessage)
    }

    private func rowAction(_ title:String,symbol:String,key:String,enabled:Bool,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:5) {
                Image(systemName:symbol).accessibilityHidden(true)
                Text(title)
                Text(key).font(.system(.caption2,design:.monospaced,weight:.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal,4).padding(.vertical,1)
                    .background(.primary.opacity(0.07),in:RoundedRectangle(cornerRadius:4))
                    .accessibilityHidden(true)
            }.font(.callout).padding(.horizontal,2)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!enabled)
        .help("\(title) · \(key) with the table focused")
    }

    private func inspector(_ row: ProcessReading,target:EndableProcess?,parentName:String?) -> some View {
        let threads=row.threads
        return VStack(alignment:.leading,spacing:18) {
            HStack {
                if let icon=state.icons[row.pid] { Image(nsImage:icon).resizable().frame(width:27,height:27) }
                else { Image(systemName:"gearshape").foregroundStyle(.secondary) }
                Text(row.name).font(.title2.weight(.semibold)).lineLimit(1)
                Spacer()
                Button("Done") { state.inspecting=nil }.keyboardShortcut(.cancelAction)
            }
            Picker("Inspector view",selection:$state.filesOpen) {
                Text("Statistics").tag(false)
                Text("Open Files & Ports").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if state.filesOpen {
                ProcessResourcesView(pid:row.pid).id(row.pid)
            } else {
            Grid(alignment:.leading,horizontalSpacing:28,verticalSpacing:9) {
                GridRow { detail("PID",String(row.pid)); detail("Process group",String(row.group)) }
                GridRow { detail("Parent process",parentName.map { "\($0) (\(row.parent))" } ?? String(row.parent)) }
                GridRow { detail("User",row.owner); detail("State",row.stateLabel) }
                GridRow { detail("CPU", (row.cpu/100).formatted(.percent.precision(.fractionLength(1)))); detail("CPU time",row.cpuTime) }
                GridRow { detail("Resident memory",ByteCountFormatter.string(fromByteCount:row.memory,countStyle:.memory)); detail("Threads",threads.map { String($0) } ?? "Unavailable") }
            }
            Divider()
            detail("Executable",row.executable).textSelection(.enabled).lineLimit(3)
            }
            if let target {
                HStack {
                    Button("End Process…") { offer(row,target:target) }
                }
            } else {
                Text("This process can be inspected but can’t be ended here.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            if let notice=state.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(24).frame(width:450,alignment:.leading)
        .onAppear { state.notice=nil }
        .alert("End \(state.pending?.name ?? "process")?",isPresented:quitPresented(inInspector:true),
            presenting:state.pending,actions:quitActions,message:quitMessage)
    }

    private func detail(_ name: String,_ value: String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }.frame(maxWidth:.infinity,alignment:.leading)

    }

    @MainActor private func monitor() async {
        while !Task.isCancelled {
            do {
                let latest=try await Task.detached(priority:.utility) { try ProcessReading.sample() }.value
                guard !Task.isCancelled else { return }
                state.updateApps(NSWorkspace.shared.runningApplications)
                state.rows=latest.map { row in
                    var row=row
                    row.applicationName=state.appNames[row.pid]
                    return row
                }
                if state.failed { state.failed=false }
            } catch {
                if Task.isCancelled { return }
                if !state.failed { state.failed=true }
            }
            do { try await Task.sleep(for:.seconds(min(5,max(1,interval)))) }
            catch { return }
        }
    }
}


/// Avoid creating a SwiftUI hosting view for every live table cell. The native
/// table only requests rows it displays and reuses lightweight AppKit cells.
private struct NativeProcessTable: NSViewRepresentable {
    let rows: [ProcessReading]
    let icons: [pid_t:NSImage]
    let selected: pid_t?
    let selectedTarget: EndableProcess?
    let select: (pid_t?) -> Void
    let changeSort: ([KeyPathComparator<ProcessReading>]) -> Void
    let inspect: (ProcessReading) -> Void
    let reveal: (ProcessReading) -> Void
    let copy: (ProcessReading) -> Void
    let end: (ProcessReading,EndableProcess) -> Void

    enum Column: String, CaseIterable {
        case name,cpu,time,threads,memory,pid,user
        var configuration: (title:String,min:CGFloat,ideal:CGFloat,max:CGFloat) {
            switch self {
            case .name: ("Process Name",155,315,1200)
            case .cpu: ("% CPU",61,82,105)
            case .time: ("CPU Time",71,95,140)
            case .threads: ("Threads",60,74,96)
            case .memory: ("Memory",86,112,154)
            case .pid: ("PID",48,65,90)
            case .user: ("User",88,100,130)
            }
        }
        func comparator(ascending:Bool) -> KeyPathComparator<ProcessReading> {
            let order: SortOrder = ascending ? .forward : .reverse
            return switch self {
            case .name: KeyPathComparator(\ProcessReading.name,order:order)
            case .cpu: KeyPathComparator(\ProcessReading.cpu,order:order)
            case .time: KeyPathComparator(\ProcessReading.cpuSeconds,order:order)
            case .threads: KeyPathComparator(\ProcessReading.sortableThreads,order:order)
            case .memory: KeyPathComparator(\ProcessReading.memory,order:order)
            case .pid: KeyPathComparator(\ProcessReading.pid,order:order)
            case .user: KeyPathComparator(\ProcessReading.owner,order:order)
            }
        }
    }

    enum RowAction: Equatable {
        case inspect, reveal, copy, end
        static func key(_ key: String, modifiers: NSEvent.ModifierFlags) -> Self? {
            guard modifiers.intersection([.command,.option,.control]).isEmpty else { return nil }
            switch key.lowercased() {
            case "i", "\r": return .inspect
            case "e": return .reveal
            case "c": return .copy
            case "k": return .end
            default: return nil
            }
        }
    }

    private final class KeyboardTable: NSTableView {
        var handle: ((RowAction) -> Bool)?
        override func keyDown(with event: NSEvent) {
            if let key = event.charactersIgnoringModifiers,
               let action = RowAction.key(key,modifiers:event.modifierFlags),
               handle?(action) == true { return }
            super.keyDown(with:event)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyboardTable()
        table.handle = { [weak coordinator = context.coordinator] action in
            coordinator?.performSelected(action) ?? false
        }
        table.style = .plain
        table.setAccessibilityLabel("Processes")
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.rowHeight = 27
        table.intercellSpacing = NSSize(width:8,height:0)
        table.headerView = DashboardHeaderView(frame:NSRect(x:0,y:0,width:0,height:25))
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for kind in Column.allCases {
            let item = NSTableColumn(identifier:.init(kind.rawValue))
            let spec = kind.configuration
            item.headerCell = DashboardColumnHeader(textCell:spec.title)
            item.title = spec.title
            item.minWidth = spec.min
            item.maxWidth = spec.max
            item.width = spec.ideal
            item.resizingMask = kind == .name ? [.autoresizingMask,.userResizingMask] : [.userResizingMask]
            item.sortDescriptorPrototype = NSSortDescriptor(key:kind.rawValue,ascending:kind != .cpu)
            table.addTableColumn(item)
        }
        table.sortDescriptors = [NSSortDescriptor(key:Column.cpu.rawValue,ascending:false)]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.inspectClicked)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(self,table:table)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private var model: NativeProcessTable
        private var loaded = false
        private var syncing = false
        private var menuPID: pid_t?

        private weak var table: NSTableView?
        private let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        private let appPlaceholder = NSImage(systemSymbolName:"app.fill",accessibilityDescription:nil)
        private let processPlaceholder = NSImage(systemSymbolName:"gearshape",accessibilityDescription:nil)
        private let bytes: ByteCountFormatter = {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .memory
            return formatter
        }()
        init(_ model: NativeProcessTable) { self.model = model }

        func update(_ next:NativeProcessTable,table:NSTableView) {
            syncing = true
            defer { syncing = false }
            self.table = table
            let sameOrder = loaded && model.rows.count == next.rows.count &&
                zip(model.rows,next.rows).allSatisfy { $0.pid == $1.pid }
            model = next
            if sameOrder {
                let shown = table.rows(in:table.visibleRect)
                if shown.location != NSNotFound, shown.length > 0 {
                    let end = min(shown.location+shown.length,next.rows.count)
                    if end > shown.location {
                        table.reloadData(forRowIndexes:IndexSet(integersIn:shown.location..<end),
                                         columnIndexes:IndexSet(integersIn:0..<table.numberOfColumns))
                    }
                }
            } else {
                table.reloadData()
            }
            loaded = true
            let wanted = next.selected.flatMap { pid in next.rows.firstIndex { $0.pid == pid } } ?? -1
            if table.selectedRow != wanted {
                if wanted >= 0 { table.selectRowIndexes(IndexSet(integer:wanted),byExtendingSelection:false) }
                else { table.deselectAll(nil) }
            }
        }

        func numberOfRows(in tableView:NSTableView) -> Int { model.rows.count }

        func tableView(_ tableView:NSTableView,rowViewForRow row:Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("dashboard.process-row")
            if let reused=tableView.makeView(withIdentifier:id,owner:nil) as? DashboardProcessRow { return reused }
            let view = DashboardProcessRow()
            view.identifier = id
            return view
        }

        func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int) -> NSView? {
            guard model.rows.indices.contains(row), let id = tableColumn?.identifier,
                  let column = Column(rawValue:id.rawValue) else { return nil }
            let reading = model.rows[row]
            let cell = tableView.makeView(withIdentifier:id,owner:nil) as? ProcessCell ?? ProcessCell(id:id,withIcon:column == .name)
            let label = cell.label
            label.textColor = .labelColor
            switch column {
            case .name:
                label.stringValue = reading.name
                let icon = model.icons[reading.pid]
                cell.icon?.image = icon ?? (reading.isApp ? appPlaceholder : processPlaceholder)
                cell.icon?.contentTintColor = icon == nil ? (reading.isApp ? .systemBlue : .secondaryLabelColor) : nil
                cell.toolTip = reading.name
            case .cpu:
                label.stringValue = reading.cpu.formatted(number)
                if reading.cpu >= 10 { label.textColor = .systemBlue }
            case .time: label.stringValue = reading.cpuTime
            case .threads: label.stringValue = reading.threads.map(String.init) ?? "—"
            case .memory: label.stringValue = bytes.string(fromByteCount:reading.memory)
            case .pid: label.stringValue = String(reading.pid); label.textColor = .secondaryLabelColor
            case .user: label.stringValue = reading.owner; label.textColor = .secondaryLabelColor
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification:Notification) {
            guard !syncing, let row = table?.selectedRow else { return }
            model.select(model.rows.indices.contains(row) ? model.rows[row].pid : nil)
        }

        func tableView(_ tableView:NSTableView,sortDescriptorsDidChange oldDescriptors:[NSSortDescriptor]) {
            guard !syncing else { return }
            let sort = tableView.sortDescriptors.compactMap { descriptor in
                descriptor.key.flatMap(Column.init(rawValue:))?.comparator(ascending:descriptor.ascending)
            }
            if !sort.isEmpty { model.changeSort(sort) }
        }

        @objc func inspectClicked() {
            guard let index = table?.clickedRow, model.rows.indices.contains(index) else { return }
            model.inspect(model.rows[index])
        }
        func performSelected(_ action:RowAction) -> Bool {
            guard let index = table?.selectedRow, model.rows.indices.contains(index) else { return false }
            let row = model.rows[index]
            return perform(action,row:row,endTarget:row.pid == model.selected ? model.selectedTarget : nil)
        }

        private func perform(_ action:RowAction,row:ProcessReading,endTarget:EndableProcess?) -> Bool {
            switch action {
            case .inspect: model.inspect(row)
            case .reveal: model.reveal(row)
            case .copy: model.copy(row)
            case .end:
                guard let target=endTarget, target.stillMatches else { return false }
                model.end(row,target)
            }
            return true
        }

        func menuNeedsUpdate(_ menu:NSMenu) {
            menu.removeAllItems()
            menuPID = nil
            menuTarget = nil
            guard let index = table?.clickedRow, model.rows.indices.contains(index) else { return }
            let row = model.rows[index]
            menuPID = row.pid
            menuTarget = EndableProcess.identify(row.pid)
            let entries: [(String,Selector)] = [
                ("Inspect",#selector(inspectFromMenu)), ("Show in Finder",#selector(revealFromMenu)),
                ("Copy Details",#selector(copyFromMenu))
            ] + (menuTarget == nil ? [] : [
                ("End Process…",#selector(endFromMenu))
            ])
            for (title,action) in entries {
                let item = NSMenuItem(title:title,action:action,keyEquivalent:"")
                item.target = self
                menu.addItem(item)
            }
        }
        private var menuTarget: EndableProcess?
        private func performMenu(_ action:RowAction) {
            guard let row=model.rows.first(where:{ $0.pid == menuPID }) else { return }
            _ = perform(action,row:row,endTarget:menuTarget)
        }
        @objc private func inspectFromMenu() { performMenu(.inspect) }
        @objc private func revealFromMenu() { performMenu(.reveal) }
        @objc private func copyFromMenu() { performMenu(.copy) }
        @objc private func endFromMenu() { performMenu(.end) }
    }

    private final class DashboardHeaderView: NSTableHeaderView {
        override func draw(_ dirtyRect:NSRect) {
            guard let table=tableView else { return }
            let sort=table.sortDescriptors.first
            for (index,column) in table.tableColumns.enumerated() {
                let rect=headerRect(ofColumn:index)
                guard dirtyRect.intersects(rect) else { continue }
                column.headerCell.draw(withFrame:rect,in:self)
                if sort?.key == column.identifier.rawValue,
                   let ascending=sort?.ascending {
                    let attributes: [NSAttributedString.Key:Any] = [
                        .font:NSFont.systemFont(ofSize:10,weight:.semibold),.foregroundColor:NSColor.controlAccentColor
                    ]
                    (ascending ? "↑" : "↓").draw(at:NSPoint(x:rect.maxX-15,y:rect.midY-6),withAttributes:attributes)
                }
            }
        }
    }

    private final class DashboardColumnHeader: NSTableHeaderCell {
        override func draw(withFrame frame:NSRect,in view:NSView) {
            let font=NSFont.systemFont(ofSize:11,weight:.semibold)
            let attributes: [NSAttributedString.Key:Any] = [.font:font,.foregroundColor:NSColor.secondaryLabelColor]
            let text=stringValue as NSString
            let height=text.size(withAttributes:attributes).height
            text.draw(in:NSRect(x:frame.minX+6,y:frame.midY-height/2,width:max(0,frame.width-19),height:height),
                      withAttributes:attributes)
            NSColor.separatorColor.withAlphaComponent(0.35).setFill()
            NSBezierPath(rect:NSRect(x:frame.minX,y:frame.maxY-1,width:frame.width,height:1)).fill()
        }
    }

    private final class DashboardProcessRow: NSTableRowView {
        override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

        override func drawSelection(in dirtyRect:NSRect) {
            guard isSelected else { return }
            let opacity:CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.32 : (isEmphasized ? 0.21 : 0.12)
            NSColor.controlAccentColor.withAlphaComponent(opacity).setFill()
            NSBezierPath(roundedRect:bounds.insetBy(dx:4,dy:1),xRadius:7,yRadius:7).fill()
        }

        override func drawSeparator(in dirtyRect:NSRect) {
            guard !isSelected else { return }
            NSColor.separatorColor.withAlphaComponent(0.19).setFill()
            NSBezierPath(rect:NSRect(x:8,y:bounds.maxY-0.5,width:max(0,bounds.width-16),height:0.5)).fill()
        }
    }

    private final class ProcessCell: NSTableCellView {
        let label = NSTextField(labelWithString:"")
        let icon: NSImageView?
        init(id:NSUserInterfaceItemIdentifier,withIcon:Bool) {
            icon = withIcon ? NSImageView() : nil
            super.init(frame:.zero)
            identifier = id
            label.lineBreakMode = .byTruncatingTail
            label.usesSingleLineMode = true
            label.font = withIcon || id.rawValue == Column.user.rawValue
                ? .systemFont(ofSize:NSFont.systemFontSize)
                : .monospacedDigitSystemFont(ofSize:NSFont.systemFontSize,weight:.regular)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            textField = label
            var leading = leadingAnchor
            if let icon {
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.setAccessibilityElement(false)
                addSubview(icon)
                imageView = icon
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo:leadingAnchor,constant:3),
                    icon.centerYAnchor.constraint(equalTo:centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant:16),
                    icon.heightAnchor.constraint(equalToConstant:16),
                ])
                leading = icon.trailingAnchor
            }
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo:leading,constant:withIcon ? 7 : 4),
                label.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-4),
                label.centerYAnchor.constraint(equalTo:centerYAnchor)
            ])
        }
        required init?(coder:NSCoder) { nil }
    }
}
