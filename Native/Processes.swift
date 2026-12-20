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
        let uid = getuid()
        guard uid != 0, pid > 1, pid != getpid() else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,size) == size,
              info.pbi_uid == uid, info.pbi_ruid == uid, info.pbi_svuid == uid,
              info.pbi_flags & UInt32(PROC_FLAG_SYSTEM | PROC_FLAG_PSUGID | PROC_FLAG_INEXIT) == 0,
              info.pbi_ppid != UInt32(getpid()), info.pbi_start_tvsec > 0 else { return nil }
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
    private enum Grouping: String, CaseIterable, Identifiable {
        case all = "All", apps = "Apps", background = "Background"
        var id: Self { self }
        func includes(_ row: ProcessReading) -> Bool {
            switch self {
            case .all: true
            case .apps: row.isApp
            case .background: !row.isApp
            }
        }
    }

    @Environment(\.dashboardPageInset) private var pageInset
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
        @Published var grouping = Grouping.all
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
        let app: NSRunningApplication?
        let date: Date?
        let name: String
        let force: Bool
        var id: pid_t { target.pid }
        var verb: String {
            if app != nil { return force ? "Force Quit" : "Quit App" }
            return force ? "Force End" : "End Process"
        }
    }

    private func offer(_ row: ProcessReading, target: EndableProcess, force: Bool) {
        let app = row.isApp ? NSRunningApplication(processIdentifier:row.pid) : nil
        guard target.stillMatches, !row.isApp || (app?.launchDate != nil && app?.isTerminated == false) else {
            state.notice="The selected process is no longer available."
            return
        }
        state.pending=QuitRequest(target:target,app:app,date:app?.launchDate,name:row.name,force:force)
    }

    private func endAlert(_ request: QuitRequest) -> Alert {
        Alert(title:Text("\(request.verb): \(request.name)?"),
              message:Text("PID \(request.id). " + (request.force || request.app == nil
                           ? "Unsaved work may be lost." : "The app can prompt you to save unsaved work.")),
              primaryButton:.cancel(),
              secondaryButton:.destructive(Text(request.verb)) {
                  guard request.target.stillMatches else {
                      state.notice="The selected process is no longer available."
                      return
                  }
                  let sent: Bool
                  if let app=request.app {
                      guard !app.isTerminated,
                            let current=NSRunningApplication(processIdentifier:request.id),
                            current.launchDate == request.date else {
                          state.notice="The selected app is no longer available."
                          return
                      }
                      sent=request.force ? app.forceTerminate() : app.terminate()
                  } else {
                      sent=request.target.send(force:request.force)
                  }
                  state.notice=sent ? "Termination requested for \(request.name)." : "macOS did not accept the request."
              })
    }

    private var shown: [ProcessReading] {
        let search=state.query.trimmingCharacters(in:.whitespacesAndNewlines)
        return state.rows.filter {
            state.grouping.includes($0) && (search.isEmpty || $0.name.localizedStandardContains(search) || String($0.pid).contains(search))
        }.sorted(using:state.sort)
    }

    var body: some View {
        let visible = shown
        let row = visible.first { $0.pid == state.selected }
        let target = state.selectedTarget.flatMap { $0.pid == row?.pid && $0.stillMatches ? $0 : nil }
        return VStack(alignment:.leading,spacing:16) {
            HStack(alignment:.top) {
                VStack(alignment:.leading,spacing:5) {
                    Text("Processes").font(.system(size:36,weight:.semibold))
                    Text("See what’s using your Mac’s CPU and memory.").foregroundStyle(.secondary)
                }
                Spacer()
                if state.failed {
                    Label("Update unavailable",systemImage:"exclamationmark.circle")
                        .foregroundStyle(.secondary).font(.caption.weight(.medium)).padding(.top,8)
                }
            }
            VStack(spacing:0) {
                HStack(spacing:16) {
                    Picker("Show processes",selection:$state.grouping) {
                        ForEach(Grouping.allCases) { group in Text(group.rawValue).tag(group) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width:252)
                    Spacer(minLength:0)
                    Button {
                        if let row { showInspector(row,target:target) }
                    } label: { Label("Inspect",systemImage:"info.circle") }
                        .disabled(row == nil).help("Inspect the selected process")
                    Button {
                        if let row, let target { offer(row,target:target,force:false) }
                    } label: { Label("End Process",systemImage:"stop.circle") }
                        .disabled(target == nil).help("Request termination for the selected process")
                    HStack(spacing:6) {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Filter by name or PID",text:$state.query).textFieldStyle(.plain)
                        if !state.query.isEmpty {
                            Button { state.query="" } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).accessibilityLabel("Clear filter")
                        }
                    }
                    .padding(.horizontal,9).padding(.vertical,6).background(.primary.opacity(0.055),in:Capsule())
                    .frame(maxWidth:250)
                }.padding(.horizontal,14).padding(.vertical,10).background(.primary.opacity(0.042))
                Divider().opacity(0.65)
                NativeProcessTable(rows:visible,icons:state.icons,selected:state.selected,
                    select:{ id in
                        guard state.selected != id else { return }
                        state.selectedTarget=id.flatMap { EndableProcess.identify($0) }
                        state.selected=id
                    }, changeSort:{ state.sort=$0 },
                    inspect:{ row in showInspector(row,target:EndableProcess.identify(row.pid)) },
                    end:{ row,target in offer(row,target:target,force:false) })
                .overlay {
                    if visible.isEmpty {
                        if state.rows.isEmpty && !state.failed { ProgressView().controlSize(.small).accessibilityLabel("Reading processes") }
                        else { Text(state.failed && state.rows.isEmpty ? "Couldn’t read processes. Retrying…" : "No matching processes.").foregroundStyle(.secondary) }
                    }
                }
            }.dashboardListCard()
            HStack {
                Text(state.notice ?? "\(visible.count) of \(state.rows.count) processes")
                Spacer()
                Text("100% CPU = one core · Memory is resident size")
                    .help("Resident size includes pages shared by multiple processes, so the rows may not add up to system memory usage.")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(28).padding(.top,pageInset)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .task(id:interval) { await monitor() }
        .sheet(item:$state.inspecting) { snapshot in
            LiveInspector(state:state,snapshot:snapshot,render:inspector)
        }
        .onChange(of:state.selected) { _,_ in state.notice=nil }
        .alert(item:Binding(
            get:{ state.inspecting == nil ? state.pending : nil },
            set:{ if state.inspecting == nil { state.pending=$0 } }),content:endAlert)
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
                    Button(row.isApp ? "Quit App" : "End Process") { offer(row,target:target,force:false) }
                    Button(row.isApp ? "Force Quit…" : "Force End…",role:.destructive) { offer(row,target:target,force:true) }
                }
            } else {
                Text("This process can be inspected but can’t be ended here.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            if let notice=state.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(24).frame(width:450,alignment:.leading)
        .onAppear { state.notice=nil }
        .alert(item:$state.pending,content:endAlert)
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
    let select: (pid_t?) -> Void
    let changeSort: ([KeyPathComparator<ProcessReading>]) -> Void
    let inspect: (ProcessReading) -> Void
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

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.style = .plain
        table.setAccessibilityLabel("Processes")
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = []
        table.rowHeight = 24
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for kind in Column.allCases {
            let item = NSTableColumn(identifier:.init(kind.rawValue))
            let spec = kind.configuration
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
        private var menuTarget: EndableProcess?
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
        func menuNeedsUpdate(_ menu:NSMenu) {
            menu.removeAllItems()
            menuPID = nil
            menuTarget = nil
            guard let index = table?.clickedRow, model.rows.indices.contains(index) else { return }
            let pid = model.rows[index].pid
            menuPID = pid
            let inspect = NSMenuItem(title:"Inspect",action:#selector(inspectFromMenu),keyEquivalent:"")
            inspect.target = self
            menu.addItem(inspect)
            if let target = EndableProcess.identify(pid) {
                menuTarget = target
                let end = NSMenuItem(title:"End Process…",action:#selector(endFromMenu),keyEquivalent:"")
                end.target = self
                menu.addItem(end)
            }
        }
        @objc private func inspectFromMenu() {
            if let row = model.rows.first(where:{ $0.pid == menuPID }) { model.inspect(row) }
        }
        @objc private func endFromMenu() {
            if let target = menuTarget, target.stillMatches,
               let row = model.rows.first(where:{ $0.pid == target.pid }) { model.end(row,target) }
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
