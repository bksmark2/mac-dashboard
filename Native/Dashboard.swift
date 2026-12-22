import AppKit
import SwiftUI
import Charts

struct Entry: Decodable, Identifiable, Equatable {
    let name: String, path: String, kind: String
    let bytes: Int64?, can_trash: Bool?, trash_id: String?
    var id: String { path }
}
struct Crumb: Decodable, Identifiable, Equatable {
    let name: String, path: String
    var id: String { path }
}
struct Scan: Decodable, Equatable {
    let entries: [Entry]?, crumbs: [Crumb]?, total: Int64?, scanning: Bool?, incomplete: Bool?, scanned_at: TimeInterval?
}
struct MemoryDetails: Decodable {
    let free: Int64?, wired: Int64?, compressed: Int64?, cached: Int64?, purgeable: Int64?, page_size: Int64?
    let pressure: String?
}
struct DiskDetails: Decodable {
    let available: Int64?
    let filesystem: String?
    let bytes: [Int64]?, operations: [Int64]?
}
struct NetworkDetails: Decodable {
    let mtu: Int64?
    let bytes: [Int64], packets: [Int64?], errors: [Int64?]
}
struct Metrics: Decodable {
    let chip: String?, model: String?, os: String?, thermal: String?, battery_state: String?, network_interface: String?
    let thread_count: Int?, nominal_cpu_hz: Int64?
    let core_types: [String]?
    let memory_details: MemoryDetails?, disk_details: DiskDetails?, network_details: NetworkDetails?
    let gpu_details: GPUDetails?
    let disk_operations_rate: [Int64]?
    let cpu_cores: [Double?]?, core_count: Int?, process_count: Int?, runnable_count: Int?
    let sampled_at: Double?
    let cpu: Double?, gpu: Double?, battery: Double?, battery_temp: Double?, soc_temp: Double?
    let memory_used: Int64?, memory_total: Int64?, swap_used: Int64?, disk_used: Int64?, disk_total: Int64?
    let rx: Int64?, tx: Int64?, disk_read: Int64?, disk_write: Int64?, uptime: Int64?, fan_rpm: Int64?, battery_cycles: Int64?
}
struct GPUDetails: Decodable { let cores: Int?, renderer: Double?, tiler: Double? }
struct APIError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct Failure: Decodable { let error: String }
struct TrashResult: Decodable { let trashed: Bool }
struct TrashRequest: Encodable { let path: String, trash_id: String }

@MainActor final class PerformanceReadings: ObservableObject {
    struct Snapshot {
        var metrics: Metrics?
        var error: String?
        var history: [Metrics] = []
    }

    @Published private(set) var snapshot = Snapshot()
    var metrics: Metrics? { snapshot.metrics }
    var metricsError: String? { snapshot.error }
    var performanceHistory: [Metrics] { snapshot.history }

    func record(_ latest: Metrics) {
        var next = snapshot
        next.metrics = latest
        next.error = nil
        if let time = latest.sampled_at, next.history.last?.sampled_at != time {
            if let cutoff = next.history.firstIndex(where: { ($0.sampled_at ?? 0) >= time - 60 }) {
                if cutoff > 0 { next.history.removeFirst(cutoff) }
            } else {
                next.history.removeAll(keepingCapacity:true)
            }
            if next.history.count >= 61 { next.history.removeFirst(next.history.count - 60) }
            next.history.append(latest)
        }
        snapshot = next
    }

    func report(_ message: String) {
        if snapshot.error != message { snapshot.error = message }
    }
}

@MainActor final class Dashboard: ObservableObject {
    let telemetry = PerformanceReadings()
    @Published var scan: Scan?
    @Published var path = ""
    @Published var storageError: String?
    @Published var cleanupReview: CleanupReview?
    @Published var cleanupError: String?
    @Published var cleanupBusy = false
    @Published var cleanupSelections:Set<String> = []
    @Published var cleanupOutcome:String?
    @Published var confirmCleanup = false
    @Published var busy = false
    @Published var loaded = false
    @Published var page: Page? = Page.startup(
        arguments:CommandLine.arguments, preference:UserDefaults.standard.string(forKey:DashPreferences.startup))
    @Published private var folders = FolderHistory()
    private var swipe = FolderSwipe()
    private var inputMonitor: Any?
    var canGoBack: Bool { !folders.previous.isEmpty }
    var canGoForward: Bool { !folders.next.isEmpty }
    @Published var action: FileAction?
    @Published var settingsOpen = CommandLine.arguments.contains("--settings")
    private var scanTask: Task<Void, Never>?
    private var helper: Process?
    private let token = UUID().uuidString + UUID().uuidString
    private var port: Int?
    private let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    func start() throws {
        if helper?.isRunning == true { return }
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "macbook-dashboard-engine") else {
            throw APIError(message: "The bundled Rust engine is missing.")
        }
        let process = Process()
        let choice = Int.random(in: 23000...54000)
        process.executableURL = executable
        process.arguments = ["--port", String(choice)]
        process.environment = ProcessInfo.processInfo.environment.merging(["MACDASH_NATIVE_TOKEN": token]) { _, new in new }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        helper = process
        port = choice
    }
    func stop() { if helper?.isRunning == true { helper?.terminate() } }

    private func request<T: Decodable>(_ route: String, query: [URLQueryItem] = [], body: Data? = nil, allowRestart:Bool = true) async throws -> T {
        try start()
        guard let port else { throw APIError(message: "The local engine could not start.") }
        var url = URLComponents()
        url.scheme = "http"; url.host = "127.0.0.1"; url.port = port; url.path = route
        if !query.isEmpty { url.queryItems = query }
        guard let address = url.url else { throw APIError(message: "Invalid local request.") }
        var req = URLRequest(url: address)
        if route.hasPrefix("/api/cleanup") { req.timeoutInterval = 30 }
        req.setValue(token, forHTTPHeaderField: "X-MacDash-Token")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("http://127.0.0.1:\(port)", forHTTPHeaderField: "Origin")
        }
        for attempt in 0..<5 {
            do {
                let (data, response) = try await client.data(for: req)
                guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
                    throw APIError(message: (try? JSONDecoder().decode(Failure.self, from: data).error) ?? "The local engine couldn’t complete that request.")
                }
                return try JSONDecoder().decode(T.self, from: data)
            } catch let error as URLError where body == nil && error.code == .cannotConnectToHost {
                // Spawn returns before Rust binds its loopback socket. Retry reads only.
                guard attempt < 4 else {
                    throw APIError(message:"The local engine didn’t start. Reconnecting automatically.")
                }
                if allowRestart, helper?.isRunning != true {
                    try start()
                    return try await request(route, query:query, body:body, allowRestart:false)
                }
                try await Task.sleep(for:.milliseconds(75 * (1 << attempt)))
            }
        }
        throw APIError(message:"The local engine didn’t start.")
    }

    func monitor() async {
        while !Task.isCancelled {
            do {
                let latest: Metrics = try await request("/api/metrics")
                try Task.checkCancellation()
                if telemetry.metrics == nil { NSLog("Mac Dashboard connected to its local Rust engine") }
                telemetry.record(latest)
            } catch {
                if Task.isCancelled { return }
                telemetry.report(telemetry.metrics == nil ? "Connecting to the local engine…" : "Live readings interrupted. Showing last sample.")
            }
            let rate = UserDefaults.standard.integer(forKey:DashPreferences.sampleInterval)
            try? await Task.sleep(for: .seconds([1,2,5].contains(rate) ? rate : 2))
        }
    }

    func navigate(_ direction: FolderHistory.Direction) {
        guard let target = folders.move(direction) else { return }
        load(target, recording: false)
    }

    func installTrackpad() {
        guard inputMonitor == nil else { return }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .otherMouseUp]) { [weak self] event in
            guard let self, self.page == .storage, self.action == nil, !self.settingsOpen,
                  event.window?.isKeyWindow == true, event.window?.attachedSheet == nil else { return event }
            if event.type == .otherMouseUp {
                if event.buttonNumber == 3, self.canGoBack { self.navigate(.back); return nil }
                if event.buttonNumber == 4, self.canGoForward { self.navigate(.forward); return nil }
                return event
            }
            guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return event }
            let phase = event.phase
            if phase.contains(.cancelled) { self.swipe.cancel(); return event }
            if phase.contains(.began) { self.swipe.begin() }
            let physicalX = Double(event.scrollingDeltaX) * (event.isDirectionInvertedFromDevice ? 1 : -1)
            self.swipe.accumulate(x:physicalX,y:Double(event.scrollingDeltaY))
            if phase.contains(.ended), let direction = self.swipe.finish() {
                self.navigate(direction)
            }
            return event
        }
    }

    func removeTrackpad() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        swipe.cancel()
    }

    func pauseStorage() {
        scanTask?.cancel()
        scanTask = nil
    }

    func load(_ folder: String, recording: Bool = true) {
        if recording { folders.visit(folder) }
        pauseStorage()
        if path != folder { scan = nil }
        path = folder
        loaded = true
        if !busy && scan == nil { busy = true }
        if storageError != nil { storageError = nil }
        scanTask = Task {
            let query = [URLQueryItem(name:"path", value:folder), URLQueryItem(name:"preview", value:"1")]
            while !Task.isCancelled {
                var delay = 4
                do {
                    let result: Scan = try await request("/api/storage", query: query)
                    try Task.checkCancellation()
                    if (result.scanning != true || result.total != nil || scan?.total == nil), scan != result { scan = result }
                    let measuring = result.scanning == true
                    if busy != measuring { busy = measuring }
                    if storageError != nil { storageError = nil }
                    delay = measuring ? 2 : 4
                } catch {
                    if Task.isCancelled { return }
                    if busy { busy = false }
                    let message = error.localizedDescription
                    if storageError != message { storageError = message }
                    delay = 15
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }
    func reviewCleanup() async {
        guard !cleanupBusy else { return }
        cleanupBusy = true; cleanupError = nil
        defer { cleanupBusy = false }
        do {
            try start()
            for attempt in 0..<4 {
                do { cleanupReview = try await request("/api/cleanup"); cleanupSelections.removeAll(); return }
                catch let e as URLError where e.code == .cannotConnectToHost && attempt < 3 {
                    try await Task.sleep(for:.milliseconds(180))
                }
            }
        } catch { if !Task.isCancelled { cleanupError = error.localizedDescription } }
    }
    func removeCleanupSelection() async {
        guard !cleanupBusy, let review=cleanupReview else { return }
        let picks=review.suggestions.filter { $0.can_move != false }.flatMap { group in
            group.files.filter { cleanupSelections.contains(group.id+"/"+$0.id) }.map {
                CleanupPick(category:group.id,name:$0.name,id:$0.id)
            }
        }
        guard !picks.isEmpty, picks.count <= 200 else {
            cleanupError = "Choose at most 200 files at a time."; return
        }
        cleanupBusy=true; cleanupError=nil; cleanupOutcome=nil
        do {
            let body=try JSONEncoder().encode(CleanupRemoval(picks:picks))
            let result:CleanupResult=try await request("/api/cleanup/trash",body:body)
            cleanupOutcome="Moved \(result.moved) to Trash. "+(result.skipped > 0 ? "\(result.skipped) changed or could not be moved." : "")
            cleanupBusy=false
            await reviewCleanup()
        } catch { cleanupBusy=false; cleanupError=error.localizedDescription }
    }
    private func removeStorageItem(_ item: Entry,permanent:Bool) async throws -> Bool {
        guard let id=item.trash_id,item.can_trash == true else { return false }
        let body=try JSONEncoder().encode(TrashRequest(path:item.path,trash_id:id))
        let result:TrashResult=try await request(permanent ? "/api/delete" : "/api/trash",body:body)
        return result.trashed
    }

    func trash(_ item: Entry, permanent: Bool) async {
        let folder=path
        do {
            if try await removeStorageItem(item,permanent:permanent), folder == path {
                load(folder,recording:false)
            }
        } catch { storageError=error.localizedDescription }
    }

    func removeStorageSelection(_ items:[Entry],permanent:Bool,folder:String) async -> (removed:Int, skipped:Int) {
        guard path == folder, !items.isEmpty else { return (0,items.count) }
        var removed=0
        for item in items {
            guard !Task.isCancelled, path == folder else { break }
            do {
                if try await removeStorageItem(item,permanent:permanent) { removed += 1 }
            } catch {
                // A failed identity or permission check only skips that entry.
            }
        }
        if removed > 0, path == folder { load(folder,recording:false) }
        return (removed,items.count-removed)
    }

    func reveal(_ entry: Entry) { reveal([entry]) }
    func reveal(_ entries: [Entry]) {
        let urls=entries.map { entry in
            var url=URL(fileURLWithPath:"/System/Volumes/Data",isDirectory:true)
            for part in entry.path.split(separator:"/") { url.appendPathComponent(String(part)) }
            return url
        }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}

func size(_ n: Int64?) -> String {
    n.map { ByteCountFormatter.string(fromByteCount:$0, countStyle:.file) } ?? "—"
}
func percent(_ n: Double?) -> String { n.map { String(format:"%.0f%%", $0) } ?? "—" }
func temp(_ n: Double?) -> String { n.map { String(format:"%.1f °C", $0) } ?? "—" }
func uptime(_ n: Int64?) -> String { n.map { "\($0 / 3600)h \(($0 % 3600) / 60)m" } ?? "—" }

@main struct MacDashApp: App {
    @StateObject private var model = Dashboard()
    @AppStorage(DashPreferences.appearance) private var appearance = "system"
    @AppStorage(DashPreferences.desktopGlass) private var desktopGlass = false
    var body: some Scene {
        Window("Mac Dashboard", id:"main") {
            DashboardView(model:model)
                .background { SeamlessWindowChrome(translucent:desktopGlass).frame(width:0,height:0).allowsHitTesting(false) }
                .preferredColorScheme(DashPreferences.colorScheme(appearance))
                .onAppear { model.installTrackpad() }
                .onDisappear { model.removeTrackpad() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in model.stop() }
                .frame(minWidth:760,minHeight:560)
        }.windowStyle(.hiddenTitleBar)
        .defaultSize(width:1060,height:750)
        .commands {
            CommandGroup(replacing:.appSettings) {
                Button("Settings…") { model.settingsOpen.toggle() }
                    .keyboardShortcut(",",modifiers:.command)
            }
            CommandMenu("Go") {
                Button("Back") { model.navigate(.back) }
                    .keyboardShortcut("[",modifiers:.command)
                    .disabled(model.page != .storage || model.settingsOpen || model.action != nil || !model.canGoBack)
                Button("Forward") { model.navigate(.forward) }
                    .keyboardShortcut("]",modifiers:.command)
                    .disabled(model.page != .storage || model.settingsOpen || model.action != nil || !model.canGoForward)
            }
        }
    }
}
enum Page: String, CaseIterable, Identifiable {
    case overview = "Performance", processes = "Processes", storage = "Storage", cleanup = "Cleanup", speed = "Speed Test"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: "waveform.path"
        case .processes: "list.bullet.rectangle"
        case .storage: "chart.pie.fill"
        case .cleanup: "sparkles"
        case .speed: "speedometer"
        }
    }
    var tint: Color {
        switch self {
        case .overview: .indigo
        case .processes: .blue
        case .storage: .teal
        case .cleanup: .mint
        case .speed: .orange
        }
    }
    static func startup(arguments: [String], preference: String?) -> Page {
        if arguments.contains("--overview") || arguments.contains("--performance") { return .overview }
        if arguments.contains("--processes") { return .processes }
        if arguments.contains("--storage") { return .storage }
        if arguments.contains("--cleanup") { return .cleanup }
        if arguments.contains("--speed-test") { return .speed }
        switch preference {
        case "processes": return .processes
        case "storage": return .storage
        case "cleanup": return .cleanup
        case "speed": return .speed
        default: return .overview // Keeps the original "overview" preference valid.
        }
    }
}
struct DashboardView: View {
    @ObservedObject var model: Dashboard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(DashPreferences.contentLayout) private var contentLayout = "card"
    private var asCard: Bool { contentLayout == "card" }
    var body: some View {
        ZStack {
            navigation
                .accessibilityHidden(model.settingsOpen)
                .allowsHitTesting(!model.settingsOpen)
            if model.settingsOpen {
                Color.black.opacity(0.19).ignoresSafeArea().accessibilityHidden(true)
                GeometryReader { geo in
                    DashboardSettings { model.settingsOpen = false }
                        .frame(width:min(460,max(1,geo.size.width-32)),
                               height:min(500,max(1,geo.size.height-28)))
                        .settingsBubble()
                        .accessibilityAddTraits(.isModal)
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                }
                .transition(.scale(scale:0.97).combined(with:.opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration:0.17),value:model.settingsOpen)
        .onExitCommand { if model.settingsOpen { model.settingsOpen = false } }
    }
    private var navigation: some View {
        let page = model.page ?? .overview
        return Group {
            if page == .processes {
                let edgeInset: CGFloat = 8
                let outerCornerRadius: CGFloat = 23
                ProcessesView(panelCornerRadius:outerCornerRadius - edgeInset)
                    .padding(.horizontal,edgeInset)
                    .padding(.top,asCard ? 46 : 61)
                    .padding(.bottom,edgeInset)
            } else {
                Group {
                    if page == .storage { StorageView(model:model) }
                    else if page == .cleanup { CleanupView(model:model) }
                    else if page == .speed { SpeedTestView() }
                    else { Overview(model:model,telemetry:model.telemetry) }
                }
                .environment(\.dashboardPageInset,asCard ? 46 : 53)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .modifier(DashboardPageFrame(asCard:asCard))
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(DashBackdrop())
        // Floating, independent of the content's scroll position.
        .overlay(alignment:.top) {
            if asCard {
                DashboardCardTabs(page:page,select:{ model.page = $0 })
                    .padding(.top,11)
            } else {
                DashboardDock(page:page,select:{ model.page = $0 })
            }
        }
        .ignoresSafeArea(.container,edges:.top)
    }
}

struct DashboardCardTabs: View {
    let page: Page
    let select: (Page)->Void
    @StateObject private var pointer = DockPointer()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing:4) {
            ForEach(Array(Page.allCases.enumerated()),id:\.element.id) { index,tab in
                let selected = page == tab
                Button { select(tab) } label: {
                    Label(tab.rawValue,systemImage:tab.icon)
                        .font(.system(size:12,weight:selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal,13)
                        .frame(height:28)
                        .background {
                            if selected {
                                Capsule().fill(.primary.opacity(0.095))
                            } else if pointer.hovered == index {
                                Capsule().fill(.primary.opacity(0.055))
                            }
                        }
                        .background(.background.opacity(0.82),in:Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { pointer.hovered = index }
                    else if pointer.hovered == index { pointer.hovered = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration:0.14),value:page)
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Dashboard tabs")
    }
}

struct DashboardDock: View {
    let page: Page
    let select: (Page)->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var pointer = DockPointer()

    var body: some View {
        HStack(spacing:3) {
            ForEach(Array(Page.allCases.enumerated()),id:\.element.id) { index,tab in
                dockButton(index:index,name:tab.rawValue,symbol:tab.icon,tint:tab.tint,selected:page == tab) {
                    select(tab)
                }
            }
        }
        .padding(.top,9).padding(.bottom,8)
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Dashboard navigation")
    }

    private func dockButton(index:Int,name:String,symbol:String,tint:Color,selected:Bool,action:@escaping ()->Void) -> some View {
        let focused = pointer.hovered == index
        let lift = DockLift.amount(index:index,hovered:pointer.hovered)
        return Button(action:action) {
            ZStack(alignment:.bottom) {
                orb(symbol:symbol,tint:tint,emphasized:focused || selected)
                    .shadow(color:tint.opacity(lift*0.32),radius:7,y:3)
                    .scaleEffect(reduceMotion ? 1 : 1 + lift*0.88,anchor:.center)
                    .offset(y:reduceMotion ? -14 : -14-lift*2)
                Circle().fill(selected ? tint : Color.clear).frame(width:4,height:4).padding(.bottom,2)
            }
            .frame(width:59,height:49)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .overlay(alignment:.bottom) {
                if focused {
                    Text(name).font(.system(size:11,weight:.semibold))
                        .fixedSize().padding(.horizontal,9).padding(.vertical,4)
                        .background(.regularMaterial,in:Capsule())
                        .overlay { Capsule().strokeBorder(.primary.opacity(0.12),lineWidth:1) }
                        .shadow(color:.black.opacity(0.16),radius:4,y:2)
                        .offset(y:25).transition(.opacity)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onHover { inside in
                if inside { pointer.hovered = index }
                else if pointer.hovered == index { pointer.hovered = nil }
            }
            .animation(reduceMotion ? nil : .spring(response:0.29,dampingFraction:0.68),value:lift)
            .accessibilityLabel(name)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func orb(symbol:String,tint:Color,emphasized:Bool) -> some View {
        Image(systemName:symbol).font(.system(size:12,weight:.semibold))
            .symbolRenderingMode(.hierarchical).foregroundStyle(tint)
            .frame(width:27,height:27)
            .background(tint.opacity(emphasized ? 0.21 : 0.12),in:Circle())
            .background {
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular,in:Circle())
                } else {
                    Circle().fill(.thinMaterial)
                }
            }
            .overlay {
                Circle().strokeBorder(.linearGradient(colors:[.white.opacity(0.60),tint.opacity(0.26)],
                                                           startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:0.7)
            }
            .accessibilityHidden(true)
    }

}

final class DockPointer: ObservableObject {
    @Published var hovered: Int?
}

struct StorageView: View {
    @StateObject private var rowLayout = StorageRowLayout()
    @Environment(\.dashboardPageInset) private var pageInset
    @ObservedObject var model: Dashboard
    private var selected:[Entry] { rowLayout.selection.matching(model.scan?.entries ?? []) }
    var body: some View {
        ScrollView(.vertical,showsIndicators:false) {
            VStack(alignment:.leading,spacing:18) {
                HStack(alignment:.firstTextBaseline) {
                    Text("Storage").font(.system(size:36,weight:.semibold))
                    Spacer()

                }
                HStack(spacing:4) {
                    Button("Macintosh HD") { model.load("") }.buttonStyle(.borderless)
                    ForEach(Array((model.scan?.crumbs ?? []).dropFirst())) { crumb in
                        Image(systemName:"chevron.right").font(.caption2).foregroundStyle(.secondary)
                        Button(crumb.name) { model.load(crumb.path) }.buttonStyle(.borderless)
                    }
                }.lineLimit(1)
                HStack {
                    if model.busy {
                        ProgressView().controlSize(.small)
                        Text(model.scan?.total == nil ? "Measuring folder… You can navigate while this runs." : "Measuring in the background · Showing saved sizes")
                    } else if let date = model.scan?.scanned_at {
                        Label("Updates automatically", systemImage:"arrow.trianglehead.clockwise")
                            .help("Last measured \(Date(timeIntervalSince1970:date).formatted(date:.abbreviated,time:.shortened))")
                    }
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary)
                if let error = model.storageError {
                    Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
                if model.scan?.incomplete == true {
                    Label("Some locations couldn’t be read. Cloud folders are excluded.",systemImage:"info.circle").font(.caption).foregroundStyle(.secondary)
                }
                if let entries = model.scan?.entries {
                    if let total = model.scan?.total, total > 0 { DiskRing(entries:entries,total:total) { model.load($0.path) } }
                    VStack(spacing:0) {
                        if !entries.isEmpty { selectAllRow(entries) }
                        if entries.count > 8 {
                            ScrollView {
                                LazyVStack(spacing:0) { storageRows(entries) }
                            }
                            .dashboardListScrollIndicators()
                            .frame(height:360)
                            .id(model.path)
                        } else {
                            storageRows(entries)
                        }
                        if entries.isEmpty && !model.busy {
                            Text("No measurable items in this folder.").foregroundStyle(.secondary).padding(20)
                        }
                    }
                    .dashboardListCard()
                    .onGeometryChange(for:Bool.self) { $0.size.width >= 680 } action: { rowLayout.expanded=$0 }
                }
            }.padding(28)
        }.contentMargins(.top,pageInset,for:.scrollContent)
        .scrollIndicators(.never,axes:.vertical)
        .onChange(of:model.path) { _,_ in rowLayout.reset() }
        .onChange(of:model.scan?.entries) { _,entries in
            if let entries { rowLayout.selection.reconcile(entries) }
        }
        .sheet(item:$rowLayout.batch) { batch in batchReview(batch) }
        .onAppear { model.load(model.path, recording: false) }
        .onDisappear { model.pauseStorage() }
        .sheet(item:$model.action) { choice in
            VStack(alignment:.leading,spacing:14) {
                Text("Move to Trash?").font(.title2.weight(.semibold))
                Text(choice.entry.name).font(.headline)
                Text("/"+choice.entry.path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                Text("You can recover this item from Trash until it’s emptied.").foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { model.action = nil }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash",role:.destructive) {
                        model.action = nil
                        Task { await model.trash(choice.entry,permanent:false) }
                    }
                }
            }.padding(24).frame(width:470)
        }
    }
    private func storageRows(_ entries:[Entry]) -> some View {
        ForEach(entries) { entry in
            StorageRow(model:model,entry:entry,expanded:rowLayout.expanded,
                       checked:Binding(get:{ rowLayout.selection.contains(entry) },
                                       set:{ rowLayout.selection.set(entry,selected:$0) }),
                       removalBusy:rowLayout.working)
            if entry.id != entries.last?.id { Divider().opacity(0.6).padding(.horizontal,14) }
        }
    }

    private func selectAllRow(_ entries:[Entry]) -> some View {
        let eligible=entries.filter(\.isStorageRemovable)
        let count=selected.count
        let allSelected = !eligible.isEmpty && count == eligible.count
        let symbol = allSelected ? "checkmark.square.fill" : count > 0 ? "minus.square.fill" : "square"
        return VStack(spacing:0) {
            HStack {
                Button {
                    if allSelected { rowLayout.reset() }
                    else { rowLayout.selection.selectAll(in:entries) }
                } label: {
                    Label(allSelected ? "Deselect All" : "Select All",systemImage:symbol)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(count > 0 ? Color.accentColor : .secondary)
                        .padding(.vertical,4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(eligible.isEmpty || rowLayout.working)
                .help(eligible.count == entries.count ? "Select every item shown in this folder" :
                      "Only removable items are selected. Protected items are skipped.")
                Spacer(minLength:12)
                selectionBar
            }.padding(.horizontal,14).padding(.vertical,5)
            Divider().opacity(0.65)
        }
        .background(.primary.opacity(0.042))
    }

    private var selectionBar: some View {
        let entries=selected
        let canDelete = !rowLayout.working && !entries.isEmpty &&
            entries.allSatisfy { $0.can_trash == true && $0.trash_id != nil }
        return HStack(spacing:10) {
            if rowLayout.working {
                ProgressView().controlSize(.small)
                Text("Removing selected items…").font(.callout.weight(.medium))
            } else if let result=rowLayout.feedback, entries.isEmpty {
                Text(result).font(.callout)
            } else if !entries.isEmpty {
                Text("\(entries.count) selected").font(.callout.weight(.semibold))
                Button("Clear") { rowLayout.reset() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Button(role:.destructive) {
                guard canDelete else { return }
                let batch=StorageBatch(folder:model.path,entries:entries,permanent:true)
                if entries.count == 1 { runBatch(batch) }
                else { rowLayout.batch=batch }
            } label: {
                Image(systemName:"trash.fill").font(.system(size:15,weight:.semibold))
                    .foregroundStyle(canDelete ? Color.red : Color.secondary.opacity(0.45))
                    .frame(width:31,height:29)
                    .background((canDelete ? Color.red.opacity(0.13) : Color.clear),in:Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain).disabled(!canDelete)
            .accessibilityLabel("Delete selection permanently")
            .help(entries.isEmpty ? "Select files or folders first" :
                  canDelete ? "Delete the selection permanently without using Trash" :
                              "One or more selected items require Finder permission")
        }
        .fixedSize(horizontal:true,vertical:false)
    }

    private func runBatch(_ batch:StorageBatch) {
        rowLayout.batch=nil
        rowLayout.working=true
        Task {
            let outcome=await model.removeStorageSelection(batch.entries,permanent:batch.permanent,folder:batch.folder)
            rowLayout.working=false
            rowLayout.reset()
            guard model.path == batch.folder else { return }
            rowLayout.feedback="Deleted: \(outcome.removed)" + (outcome.skipped > 0 ? " · Skipped: \(outcome.skipped)" : "")
        }
    }

    private func batchReview(_ batch: StorageBatch) -> some View {
        VStack(alignment:.leading,spacing:14) {
            Text(batch.permanent ? "Delete \(batch.entries.count) permanently?" : "Move \(batch.entries.count) to Trash?")
                .font(.title2.weight(.semibold))
            Text(batch.permanent ? "These items won’t go to Trash and can’t be recovered there." : "These items can be recovered until Trash is emptied.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment:.leading,spacing:7) {
                    ForEach(batch.entries) { entry in
                        Label(entry.name,systemImage:entry.kind == "folder" ? "folder" : "doc")
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }
                }
            }.dashboardListScrollIndicators()
                .frame(maxHeight:min(210,CGFloat(batch.entries.count)*26)).dashboardListCard(12)
            HStack {
                Spacer()
                Button("Cancel") { rowLayout.batch=nil }.keyboardShortcut(.cancelAction)
                Button("Delete Permanently",role:.destructive) { runBatch(batch) }
            }
        }.padding(24).frame(width:500)
    }
}

extension Entry {
    var isStorageRemovable: Bool { can_trash == true && trash_id != nil }
}

struct StorageSelection {
    private var items:[String:Entry]=[:]
    func contains(_ entry:Entry) -> Bool {
        guard let item=items[entry.path] else { return false }
        return entry.isStorageRemovable && item.trash_id == entry.trash_id && item.kind == entry.kind
    }
    mutating func set(_ entry:Entry,selected:Bool) { items[entry.path]=selected && entry.isStorageRemovable ? entry : nil }
    mutating func selectAll(in current:[Entry]) {
        items=Dictionary(uniqueKeysWithValues:current.filter(\.isStorageRemovable).map { ($0.path,$0) })
    }
    func matching(_ current:[Entry]) -> [Entry] { items.isEmpty ? [] : current.filter(contains) }
    mutating func reconcile(_ current:[Entry]) {
        items=Dictionary(uniqueKeysWithValues:matching(current).map { ($0.path,$0) })
    }
}

private struct StorageBatch: Identifiable {
    let id=UUID()
    let folder:String
    let entries:[Entry]
    let permanent:Bool
}

private final class StorageRowLayout: ObservableObject {
    @Published var expanded=false
    @Published var selection=StorageSelection()
    @Published var batch:StorageBatch?
    @Published var working=false
    @Published var feedback:String?
    func reset() { selection=StorageSelection(); batch=nil; feedback=nil }
}

struct StorageRow: View {
    @ObservedObject var model: Dashboard
    let entry: Entry
    let expanded: Bool
    @Binding var checked: Bool
    let removalBusy: Bool

    var body: some View {
        HStack(spacing:12) {
            Toggle("Select "+entry.name,isOn:$checked)
                .labelsHidden().toggleStyle(.checkbox).fixedSize()
                .accessibilityLabel("Select "+entry.name).disabled(removalBusy || !entry.isStorageRemovable)
            if entry.kind == "folder" {
                Button { model.load(entry.path) } label: { Label(entry.name,systemImage:"folder").lineLimit(1) }
                    .buttonStyle(.borderless)
            } else { Label(entry.name,systemImage:"doc").lineLimit(1) }
            Color.clear.frame(minWidth:8,maxWidth:.infinity,minHeight:26)
                .contentShape(Rectangle())
                .onTapGesture { if !removalBusy && entry.isStorageRemovable { checked.toggle() } }
                .accessibilityHidden(true)
            Text(size(entry.bytes)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            Button { model.reveal(entry) } label: {
                Group {
                    if expanded { Label("Show in Finder",systemImage:"arrow.up.forward.app") }
                    else { Image(systemName:"arrow.up.forward.app") }
                }
                .font(.caption.weight(.medium)).lineLimit(1)
                .padding(.horizontal,8).padding(.vertical,5)
                .background(.primary.opacity(0.06),in:Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.borderless).help("Show "+entry.name+" in Finder")
            .accessibilityLabel("Show "+entry.name+" in Finder").fixedSize()
        }
        .padding(.horizontal,14).padding(.vertical,9)
        .background(checked ? Color.accentColor.opacity(0.08) : .clear)
    }
}

struct FileAction: Identifiable {
    let entry: Entry
    var id: String { entry.id }
}
struct DiskRing: View {
    let total: Int64
    private let wedges: [Wedge]
    let open: (Entry) -> Void
    @StateObject private var pointer = ChartPointer()
    @AppStorage(DashPreferences.chartStyle) private var chartStyle = "native"
    private var usesNativeChart: Bool { chartStyle != "glass" }
    let palette: [Color] = [.blue,.mint,.purple,.orange,.cyan,.pink,.indigo,.green,.gray]
    init(entries: [Entry], total: Int64, open: @escaping (Entry) -> Void) {
        self.total = total; self.open = open
        self.wedges = Self.makeWedges(entries:entries,total:total)
    }
    struct Wedge: Identifiable {
        let entry: Entry?, start: Double, end: Double, name: String, bytes: Int64
        var id: String { entry?.path ?? "other" }
    }
    private static func makeWedges(entries:[Entry],total:Int64) -> [Wedge] {
        let shown = Array(entries.lazy.filter { ($0.bytes ?? 0) > 0 }.prefix(8))
        var items: [(entry:Entry?,name:String,bytes:Int64)] = shown.map { ($0,$0.name,$0.bytes ?? 0) }
        let rest = total - shown.reduce(0) { $0 + ($1.bytes ?? 0) }
        if rest > 0 { items.append((nil,"Other items",rest)) }
        let widths = RingComposition.widths(items.map(\.bytes))
        var cursor = RingComposition.start(widths)
        return zip(items,widths).map { item,width in
            defer { cursor += width }
            return Wedge(entry:item.entry,start:cursor,end:cursor+width,name:item.name,bytes:item.bytes)
        }
    }

    var body: some View {
        let slices = wedges
        let focused = slices.first { $0.id == pointer.hovered }
        VStack(spacing:16) {
            GeometryReader { geo in
                let width = geo.size.width
                let labelWidth = min(142,max(92,width * 0.18))
                let ringMargin = min(126,max(84,width * 0.165))
                let diameter = max(48,min(442,width - ringMargin * 2 - 50,geo.size.height-24))
                let ringBox = CGSize(width:diameter,height:diameter)
                let labels = RingCallouts.arrange(angles:slices.map { ($0.start + $0.end)/2 },
                                                  box:geo.size,radius:diameter/2,labelWidth:labelWidth)
                ZStack(alignment:.topLeading) {
                    ForEach(labels) { label in
                        let slice = slices[label.id]
                        let color = palette[label.id % palette.count]
                        let active = pointer.hovered == slice.id
                        Path { p in
                            p.move(to:label.tip)
                            p.addCurve(to:label.end,
                                       control1:label.elbow,
                                       control2:CGPoint(x:label.elbow.x + (label.end.x-label.elbow.x)*0.65,y:label.end.y))
                        }.stroke(active ? color.opacity(0.82) : Color.secondary.opacity(0.34),
                                 style:StrokeStyle(lineWidth:active ? 1.25 : 0.75,lineCap:.round))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    ZStack {
                        Circle().fill(.radialGradient(colors:[.indigo.opacity(0.025),.cyan.opacity(0.075),.clear],
                                                     center:.center,startRadius:diameter*0.19,endRadius:diameter*0.55))
                            .scaleEffect(1.13).allowsHitTesting(false)
                        if usesNativeChart {
                            nativeRing(slices,diameter:diameter)
                        } else {
                            glassRing(slices,box:ringBox,diameter:diameter)
                        }
                        VStack(spacing:5) {
                            Text(size(focused?.bytes ?? total))
                                .font(.system(size:36,weight:.semibold,design:.rounded))
                                .monospacedDigit().contentTransition(.numericText()).lineLimit(1).minimumScaleFactor(0.65)
                            Text(focused?.name ?? "Measured storage")
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            if let focused {
                                let share = Double(focused.bytes) / Double(total)
                                Text(share.formatted(.percent.precision(.significantDigits(3))))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }.frame(width:diameter*0.58).allowsHitTesting(false)
                    }.frame(width:diameter,height:diameter)
                        .position(x:width/2,y:geo.size.height/2)
                    ForEach(labels) { label in
                        let w = slices[label.id]
                        Group {
                            if let entry = w.entry, entry.kind == "folder" {
                                Button {
                                    pointer.hovered = nil
                                    open(entry)
                                } label: { badge(w,palette[label.id % palette.count],right:label.isRight,width:labelWidth) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text("Open \(w.name), \(size(w.bytes))"))
                                    .help(w.name)
                            } else {
                                badge(w,palette[label.id % palette.count],right:label.isRight,width:labelWidth).help(w.name)
                            }
                        }.onHover { inside in
                            if inside { pointer.hovered = w.id }
                            else if pointer.hovered == w.id { pointer.hovered = nil }
                        }.position(label.center)
                    }
                }
            }.frame(height:462).frame(maxWidth:790).frame(maxWidth:.infinity)
        }.padding(.horizontal,5).padding(.vertical,9)
            .frame(maxWidth:.infinity)
            .onChange(of: slices.map(\.id)) { _,_ in setHovered(nil) }
            .onChange(of: chartStyle) { _,_ in setHovered(nil) }
    }

    private func setHovered(_ id:String?) {
        if pointer.hovered != id { pointer.hovered = id }
    }

    private func activate(_ wedge:Wedge?) {
        guard let entry = wedge?.entry, entry.kind == "folder" else { return }
        setHovered(nil)
        open(entry)
    }

    private func nativeRing(_ slices:[Wedge],diameter:Double) -> some View {
        let scale = slices.first?.start ?? -90
        return Chart(Array(slices.enumerated()),id:\.element.id) { index, wedge in
            let active = pointer.hovered == nil || pointer.hovered == wedge.id
            let tint = palette[index % palette.count]
            let share = Double(wedge.bytes) / Double(total)
            SectorMark(angle:.value("Bytes",Double(wedge.bytes)),
                       innerRadius:.ratio(0.68),outerRadius:.ratio(1),
                       angularInset:slices.count == 1 ? 0 : min(3.2,diameter * share * 0.3))
                .cornerRadius(12)
                .foregroundStyle(.linearGradient(colors:[tint.opacity(active ? 0.72 : 0.38),
                                                         tint.opacity(active ? 0.98 : 0.57)],
                                                 startPoint:.topLeading,endPoint:.bottomTrailing))
                .accessibilityLabel(wedge.name)
                .accessibilityValue(size(wedge.bytes) + ", " + share.formatted(.percent.precision(.significantDigits(3))))
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { movement in
                        switch movement {
                        case .active(let point):
                            setHovered(nativeWedge(at:point,proxy:proxy,geo:geo,slices:slices)?.id)
                        case .ended: setHovered(nil)
                        }
                    }
                    .onTapGesture(count:1,coordinateSpace:.local) { point in
                        activate(nativeWedge(at:point,proxy:proxy,geo:geo,slices:slices))
                    }
                    .accessibilityHidden(true)
            }
        }
        .rotationEffect(.degrees(scale+90))
        .frame(width:diameter,height:diameter)
    }

    private func nativeWedge(at point:CGPoint,proxy:ChartProxy,geo:GeometryProxy,slices:[Wedge]) -> Wedge? {
        guard let frame = proxy.plotFrame.map({ geo[$0] }) else { return nil }
        let radius = min(frame.width,frame.height)/2
        let distance = hypot(point.x-frame.midX,point.y-frame.midY)
        guard distance >= radius*0.68, distance <= radius else { return nil }
        let angle = proxy.angle(at:CGPoint(x:point.x-frame.minX,y:point.y-frame.minY))
        guard let amount: Double = proxy.value(atAngle:angle) else { return nil }
        var end = 0.0
        return slices.first { wedge in
            end += Double(wedge.bytes)
            return amount < end
        }
    }

    private func glassRing(_ slices:[Wedge],box:CGSize,diameter:Double) -> some View {
        ZStack {
            ForEach(Array(slices.enumerated()),id:\.element.id) { i,w in
                let arc = ArcSlice(start:w.start,end:w.end)
                let color = palette[i % palette.count]
                let active = pointer.hovered == w.id
                glassBubble(arc,color:color,active:active)
                    .opacity(pointer.hovered == nil || active ? 1 : 0.68)
            }
        }.frame(width:diameter,height:diameter)
            .contentShape(Rectangle())
            .onContinuousHover { movement in
                switch movement {
                case .active(let position):
                    setHovered(hit(position,in:box,radius:diameter/2,slices:slices)?.id)
                case .ended: setHovered(nil)
                }
            }
            .onTapGesture(count:1,coordinateSpace:.local) { position in
                activate(hit(position,in:box,radius:diameter/2,slices:slices))
            }
            .accessibilityHidden(true)
    }

    private func glassBubble(_ arc:ArcSlice,color:Color,active:Bool) -> some View {
        let finish = LinearGradient(
            stops:[.init(color:.white.opacity(0.62),location:0),
                   .init(color:color.opacity(0.16),location:0.31),
                   .init(color:color.opacity(0.42),location:0.7),
                   .init(color:.black.opacity(0.24),location:1)],
            startPoint:.topLeading,endPoint:.bottomTrailing)
        return ZStack {
            arc.fill(color.opacity(0.22)).offset(y:3.5).blur(radius:4)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular.tint(color.opacity(0.47)),in:arc)
            } else {
                arc.fill(.ultraThinMaterial)
                arc.fill(color.opacity(0.58))
            }
            arc.fill(finish)
            arc.fill(.radialGradient(colors:[.white.opacity(0.47),.white.opacity(0.12),.clear],
                                     center:arc.highlight,startRadius:0,endRadius:62))
            arc.stroke(.linearGradient(colors:[.white.opacity(active ? 0.96 : 0.79),
                                              .white.opacity(0.12),color.opacity(0.55)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing),
                       lineWidth:active ? 2.8 : 1.65).clipShape(arc)
        }.shadow(color:color.opacity(active ? 0.36 : 0.19),radius:active ? 10 : 6,y:3)
    }

    private func badge(_ w:Wedge,_ color:Color,right:Bool,width:Double) -> some View {
        let active = pointer.hovered == w.id
        return HStack(spacing:6) {
            if right { labelDot(color,active:active) }
            VStack(alignment:right ? .leading : .trailing,spacing:2) {
                Text(w.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.middle)
                Text(size(w.bytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !right { labelDot(color,active:active) }
        }.padding(.horizontal,4)
            .frame(width:width,height:35,alignment:right ? .leading : .trailing)
            .contentShape(Rectangle())
    }
    private func labelDot(_ color:Color,active:Bool) -> some View {
        Circle().fill(color.opacity(active ? 1 : 0.78))
            .frame(width:5,height:5)
            .accessibilityHidden(true)
    }
    private func hit(_ p:CGPoint,in box:CGSize,radius:Double,slices:[Wedge]) -> Wedge? {
        let rect = CGRect(x:box.width/2-radius,y:box.height/2-radius,width:radius*2,height:radius*2)
        return pointer.hitPaths(for:rect,slices:slices).firstIndex { $0.contains(p) }.map { slices[$0] }
    }
}

private final class ChartPointer: ObservableObject {
    @Published var hovered: String?
    private var rect = CGRect.null
    private var arcs: [ArcSlice] = []
    private var paths: [Path] = []
    func hitPaths(for bounds:CGRect,slices:[DiskRing.Wedge]) -> [Path] {
        let current = slices.map { ArcSlice(start:$0.start,end:$0.end) }
        if rect != bounds || arcs != current {
            rect = bounds
            arcs = current
            paths = current.map { $0.path(in:bounds) }
        }
        return paths
    }
}
