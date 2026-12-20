import SwiftUI
import Charts

private enum Resource: String, CaseIterable, Identifiable {
    case cpu = "CPU", memory = "Memory", disk = "Disk", network = "Network", gpu = "GPU"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .disk: "internaldrive"
        case .network: "arrow.up.arrow.down"
        case .gpu: "display"
        }
    }
    var tint: Color {
        switch self {
        case .cpu: .blue
        case .memory: .purple
        case .disk: .teal
        case .network: .orange
        case .gpu: .pink
        }
    }
    var subtitle: String {
        switch self {
        case .cpu: "Processor utilization"
        case .memory: "Unified memory in use"
        case .disk: "Read and write throughput"
        case .network: "Receive and send throughput"
        case .gpu: "Graphics utilization"
        }
    }
    var isRate: Bool { self == .disk || self == .network }
    var labels: [String] {
        switch self {
        case .disk: ["Read", "Write"]
        case .network: ["Received", "Sent"]
        default: [subtitle]
        }
    }
    func readings(_ m: Metrics) -> [Double?] {
        switch self {
        case .cpu: [m.cpu]
        case .gpu: [m.gpu]
        case .memory:
            if let used = m.memory_used, let total = m.memory_total, total > 0 {
                [min(100, Double(used) * 100 / Double(total))]
            } else { [nil] }
        case .disk: [m.disk_read.map(Double.init), m.disk_write.map(Double.init)]
        case .network: [m.rx.map(Double.init), m.tx.map(Double.init)]
        }
    }
    func summary(_ m: Metrics?) -> String {
        switch self {
        case .cpu: utilizationText(m?.cpu)
        case .gpu: utilizationText(m?.gpu)
        case .memory: m?.memory_used == nil ? "—" : size(m?.memory_used)
        case .disk: m?.disk_read == nil ? "—" : size(m?.disk_read) + "/s read"
        case .network: m?.rx == nil ? "—" : size(m?.rx) + "/s down"
        }
    }
}
private func utilizationText(_ ratio: Double?) -> String {
    ratio.map { String(format:"%.0f%%", $0) } ?? "—"
}
private func bandwidth(_ n: Int64?) -> String { n.map { size($0) + "/s" } ?? "—" }

struct Overview: View {
    @Environment(\.dashboardPageInset) private var pageInset
    let model: Dashboard
    @ObservedObject var telemetry: PerformanceReadings
    @AppStorage("performance.resource") private var resource = Resource.cpu
    var body: some View {
        ScrollView(.vertical,showsIndicators:false) {
            VStack(alignment:.leading,spacing:22) {
                HStack(alignment:.top) {
                    VStack(alignment:.leading,spacing:5) {
                        Text("Performance").font(.system(size:36,weight:.semibold))
                        Text([telemetry.metrics?.chip,telemetry.metrics?.os].compactMap{$0}.joined(separator:" · "))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let error = telemetry.metricsError {
                        Label(error, systemImage:"exclamationmark.circle")
                            .foregroundStyle(.secondary)
                            .font(.caption.weight(.medium)).padding(.top,8)
                    } else if telemetry.metrics == nil {
                        Text("Connecting").foregroundStyle(.secondary)
                            .font(.caption.weight(.medium)).padding(.top,8)
                    }
                }
                HStack(alignment:.top,spacing:18) {
                    picker.containerRelativeFrame(.horizontal) { width, _ in min(228,max(178,width*0.20)) }
                    VStack(alignment:.leading,spacing:15) {
                        if resource == .cpu {
                            CorePerformanceGrid(samples:telemetry.performanceHistory,latest:telemetry.metrics)
                            cpuSummary
                        } else {
                            PerformanceGraph(resource:resource, samples:telemetry.performanceHistory, latest:telemetry.metrics)
                            details
                        }
                        if (resource == .cpu || resource == .gpu), let m=telemetry.metrics { hardware(m) }
                    }.frame(maxWidth:.infinity)
                }
            }.padding(28)
        }.contentMargins(.top,pageInset,for:.scrollContent)
            .scrollIndicators(.never,axes:.vertical)
            .task { await model.monitor() }
    }

    private var picker: some View {
        VStack(spacing:4) {
            ForEach(Resource.allCases) { item in
                Button { resource = item } label: {
                    HStack(spacing:9) {
                        Image(systemName:item.symbol).foregroundStyle(item.tint)
                            .frame(width:29,height:29)
                            .background(item.tint.opacity(0.13),in:RoundedRectangle(cornerRadius:9))
                            .accessibilityHidden(true)
                        VStack(alignment:.leading,spacing:2) {
                            Text(item.rawValue).font(.subheadline.weight(.semibold))
                            Text(item.summary(telemetry.metrics)).lineLimit(1)
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength:0)
                    }.padding(7).frame(maxWidth:.infinity,alignment:.leading)
                        .background(resource == item ? item.tint.opacity(0.12) : .clear,in:RoundedRectangle(cornerRadius:11))
                        .contentShape(RoundedRectangle(cornerRadius:11))
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(resource == item ? .isSelected : [])
            }
        }.padding(7).dashboardCard(17)
    }

    private var cpuSummary: some View {
        let m=telemetry.metrics
        return HStack(alignment:.top,spacing:22) {
            VStack(alignment:.leading,spacing:12) {
                HStack(alignment:.top,spacing:14) {
                    cpuStat("Utilization",utilizationText(m?.cpu))
                    cpuStat("Threads",m?.thread_count.map{$0.formatted()} ?? "—")
                }
                HStack(alignment:.top,spacing:14) {
                    cpuStat("Processes",m?.process_count.map{$0.formatted()} ?? "—")
                    cpuStat("Uptime",uptime(m?.uptime))
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            Divider()
            VStack(alignment:.leading,spacing:7) {
                cpuFact("Chip",m?.chip ?? "—")
                cpuFact("Logical cores",m?.core_count.map(String.init) ?? "—")
                if let types=m?.core_types {
                    cpuFact("Performance cores",String(types.filter{$0=="Performance"}.count))
                    cpuFact("Efficiency cores",String(types.filter{$0=="Efficiency"}.count))
                }
                cpuFact("Running processes",m?.runnable_count.map{$0.formatted()} ?? "—")
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.padding(15).fixedSize(horizontal:false,vertical:true).dashboardCard(15)
    }

    private func cpuStat(_ title:String,_ value:String,hint:String?=nil)->some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3,design:.rounded).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
            if let hint { Text(hint).font(.caption2).foregroundStyle(.secondary) }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func cpuFact(_ title:String,_ value:String)->some View {
        HStack(spacing:6) {
            Text(title).foregroundStyle(.secondary).fixedSize(horizontal:true,vertical:false)
            Spacer(minLength:0)
            Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.font(.caption)
    }

    private var details: some View {
        let m=telemetry.metrics
        return VStack(alignment:.leading,spacing:12) {
            switch resource {
            case .cpu: EmptyView()
            case .memory:
                let vm=m?.memory_details
                HStack(spacing:18) {
                    cpuStat("In use",size(m?.memory_used))
                    cpuStat("Installed",size(m?.memory_total))
                    cpuStat("Pressure",vm?.pressure ?? "—")
                }.padding(15).dashboardCard(15)
                diagnostic("Memory breakdown",subtitle:"macOS categories describe different views of the same memory; they don’t add up to capacity.") {
                    cpuFact("Wired",size(vm?.wired)).help("Memory that must stay resident in RAM.")
                    cpuFact("Compressed",size(vm?.compressed)).help("RAM occupied by compressed pages.")
                    cpuFact("File-backed",size(vm?.cached)).help("Pages backed by files, including cached file data.")
                    cpuFact("Purgeable",size(vm?.purgeable)).help("Pages macOS can reclaim when needed.")
                    cpuFact("Free pages",size(vm?.free))
                    cpuFact("Swap used",size(m?.swap_used)).help("Disk space macOS uses for swapped memory pages.")
                }
            case .disk:
                let d=m?.disk_details
                HStack(spacing:18) {
                    cpuStat("Read",bandwidth(m?.disk_read))
                    cpuStat("Write",bandwidth(m?.disk_write))
                    cpuStat("Available",size(d?.available))
                }.padding(15).dashboardCard(15)
                diagnostic("Data volume",subtitle:"Space available to apps on the startup Data volume.") {
                    cpuFact("Capacity",size(m?.disk_total))
                    cpuFact("Used",size(m?.disk_used))
                    if let format=d?.filesystem { cpuFact("Filesystem",format) }
                }
                diagnostic("Disk activity",subtitle:"Totals from macOS storage drivers, including any attached drives they report.") {
                    cpuFact("Read operations",ops(pair(m?.disk_operations_rate,0)))
                    cpuFact("Write operations",ops(pair(m?.disk_operations_rate,1)))
                    cpuFact("Total read",size(pair(d?.bytes,0)))
                    cpuFact("Total written",size(pair(d?.bytes,1)))
                }
            case .network:
                let n=m?.network_details
                HStack(spacing:18) {
                    cpuStat("Receiving",bandwidth(m?.rx))
                    cpuStat("Sending",bandwidth(m?.tx))
                    cpuStat("Interface",m?.network_interface ?? "—")
                }.padding(15).dashboardCard(15)
                diagnostic("Interface totals",subtitle:"These counters are for the interface carrying the default route, not a speed test.") {
                    if let mtu=n?.mtu { cpuFact("Maximum packet size (MTU)","\(mtu.formatted()) bytes") }
                    HStack(spacing:8) {
                        Spacer()
                        Text("Received").frame(width:84,alignment:.trailing)
                        Text("Sent").frame(width:84,alignment:.trailing)
                    }.font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    networkRow("Data",size(pair(n?.bytes,0)),size(pair(n?.bytes,1)))
                    networkRow("Packets",quantity(pair(n?.packets,0) ?? nil),quantity(pair(n?.packets,1) ?? nil))
                    networkRow("Errors",quantity(pair(n?.errors,0) ?? nil),quantity(pair(n?.errors,1) ?? nil))
                }
            case .gpu:
                HStack(spacing:18) {
                    cpuStat("Utilization",utilizationText(m?.gpu))
                    if let cores=m?.gpu_details?.cores { cpuStat("GPU cores",cores.formatted()) }
                    cpuStat("Chip",m?.chip ?? "—")
                }.padding(15).dashboardCard(15)
                if let gpu=m?.gpu_details, gpu.renderer != nil || gpu.tiler != nil {
                    diagnostic("GPU engine activity",subtitle:"Live readings by engine, not by individual core.") {
                        HStack(spacing:10) {
                            if let renderer=gpu.renderer {
                                UtilizationMiniChart(title:"Renderer",samples:telemetry.performanceHistory,
                                    end:m?.sampled_at ?? Date().timeIntervalSince1970,reading:renderer,
                                    kind:nil,tint:.pink,readingFor:{$0.gpu_details?.renderer},square:false)
                            }
                            if let tiler=gpu.tiler {
                                UtilizationMiniChart(title:"Tiler",samples:telemetry.performanceHistory,
                                    end:m?.sampled_at ?? Date().timeIntervalSince1970,reading:tiler,
                                    kind:nil,tint:.purple,readingFor:{$0.gpu_details?.tiler},square:false)
                            }
                        }
                    }
                }
            }
        }
    }

    private func pair<T>(_ values:[T]?,_ index:Int)->T? {
        guard let values,values.indices.contains(index) else {return nil}
        return values[index]
    }

    private func quantity(_ value:Int64?)->String { value.map{$0.formatted()} ?? "—" }
    private func ops(_ value:Int64?)->String { value.map{$0.formatted()+" ops/s"} ?? "—" }

    private func networkRow(_ label:String,_ received:String,_ sent:String)->some View {
        HStack(spacing:8) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(received).frame(width:84,alignment:.trailing)
            Text(sent).frame(width:84,alignment:.trailing)
        }.font(.caption.monospacedDigit())
    }

    private func diagnostic<Content:View>(_ title:String,subtitle:String,@ViewBuilder content:()->Content)->some View {
        VStack(alignment:.leading,spacing:9) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
            Divider()
            content()
        }.frame(maxWidth:.infinity,alignment:.leading).padding(15).dashboardCard(15)
    }

    private func hardware(_ m: Metrics) -> some View {
        VStack(alignment:.leading,spacing:9) {
            Text("Power & thermals").font(.headline)
            LazyVGrid(columns:[GridItem(.adaptive(minimum:135),spacing:9)],spacing:9) {
                if m.battery != nil { detail("Battery",utilizationText(m.battery),hint:m.battery_state) }
                if m.battery_temp != nil { detail("Battery temperature",temp(m.battery_temp)) }
                if m.battery_cycles != nil { detail("Battery cycles",m.battery_cycles.map(String.init) ?? "—") }
                detail("Chip temperature",temp(m.soc_temp))
                detail("Fans",m.fan_rpm.map{"\($0) rpm"} ?? "—")
                detail("Thermal state",m.thermal?.capitalized ?? "—")
            }
        }
    }

    private func detail(_ name: String,_ value: String,hint: String? = nil)->some View {
        VStack(alignment:.leading,spacing:4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.headline,design:.rounded).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
            if let hint { Text(hint).font(.caption2).foregroundStyle(.secondary) }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(10).dashboardCard(12)
    }
}

private struct CorePerformanceGrid: View {
    let samples: [Metrics]
    let latest: Metrics?

    var body: some View {
        let readings=latest?.cpu_cores ?? []
        let count=latest?.core_count ?? readings.count
        let types=latest?.core_types ?? []
        let end=latest?.sampled_at ?? Date().timeIntervalSince1970
        VStack(alignment:.leading,spacing:11) {
            HStack(alignment:.firstTextBaseline) {
                VStack(alignment:.leading,spacing:2) {
                    Text("CPU").font(.system(.title2,design:.rounded,weight:.semibold))
                    Text(count == 0 ? "Activity by core" : "Activity by core · \(count) logical cores")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment:.trailing,spacing:2) {
                    Text(utilizationText(latest?.cpu)).font(.system(.title2,design:.rounded).monospacedDigit()).foregroundStyle(Color.blue)
                    Text("Total CPU").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if count > 0 {
                BalancedCoreGrid {
                    ForEach(0..<count,id:\.self) { i in
                        let kind=types.indices.contains(i) ? types[i] : nil
                        UtilizationMiniChart(title:"Core \(i+1)",samples:samples,end:end,
                            reading:readings.indices.contains(i) ? readings[i] : nil,
                            kind:kind,tint:kind == "Efficiency" ? .teal : .blue,
                            readingFor:{ sample in
                                guard let values=sample.cpu_cores,values.indices.contains(i) else {return nil}
                                return values[i]
                            },square:true)
                    }
                }
                HStack {
                    Text("Last 60 seconds")
                    Spacer()
                    Text("0–100% on every chart")
                }.font(.caption2).foregroundStyle(.secondary)
            } else {
                Text(latest == nil ? "Waiting for the first sample…" : "Per-core readings aren’t available.")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.vertical,24)
            }
        }.padding(15).frame(maxWidth:.infinity,alignment:.leading).dashboardCard(17)
    }
}

private struct UtilizationMiniChart: View {
    let title: String
    let samples: [Metrics]
    let end: Double
    let reading: Double?
    let kind: String?
    let tint: Color
    let readingFor: (Metrics)->Double?
    let square: Bool
    private struct Sample: Identifiable {
        let time: Double
        let amount: Double
        var id: Double { time }
    }
    var body: some View {
        let points=samples.compactMap { m -> Sample? in
            guard let t=m.sampled_at,t>=end-60,let value=readingFor(m) else {return nil}
            return Sample(time:t-end,amount:value)
        }
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:4) {
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength:2)
                Text(utilizationText(reading)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Canvas { context, size in
                guard size.width > 0, size.height > 4 else { return }
                let rect = CGRect(x:2,y:2,width:max(1,size.width-4),height:size.height-4)
                func position(_ point: Sample) -> CGPoint {
                    CGPoint(x:rect.minX + rect.width * min(1,max(0,(point.time+60)/60)),
                            y:rect.maxY - rect.height * min(1,max(0,point.amount/100)))
                }

                var guides=Path()
                for fraction in [0.25,0.5,0.75] {
                    let y=rect.minY + rect.height * fraction
                    guides.move(to:CGPoint(x:rect.minX,y:y))
                    guides.addLine(to:CGPoint(x:rect.maxX,y:y))
                }
                context.stroke(guides,with:.color(tint.opacity(0.13)),lineWidth:1)

                guard let first=points.first, let last=points.last else { return }
                let start=position(first), end=position(last)
                var trace=Path()
                trace.move(to:start)
                for point in points.dropFirst() { trace.addLine(to:position(point)) }
                var area=trace
                area.addLine(to:CGPoint(x:end.x,y:rect.maxY))
                area.addLine(to:CGPoint(x:start.x,y:rect.maxY))
                area.closeSubpath()
                context.fill(area,with:.linearGradient(.init(colors:[tint.opacity(0.36),tint.opacity(0.04)]),
                                                       startPoint:CGPoint(x:0,y:rect.minY),
                                                       endPoint:CGPoint(x:0,y:rect.maxY)))
                context.stroke(trace,with:.color(tint),style:StrokeStyle(lineWidth:1.35,lineCap:.round,lineJoin:.round))
                context.fill(Path(ellipseIn:CGRect(x:end.x-2,y:end.y-2,width:4,height:4)),with:.color(tint))
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .accessibilityHidden(true)
            if let kind {
                Text(kind).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(tint).frame(maxWidth:.infinity,alignment:.leading)
            }
        }
        .padding(8)
        .aspectRatio(square ? 1 : nil,contentMode:.fit)
        .frame(height:square ? nil : 120)
        .background(tint.opacity(0.055),in:RoundedRectangle(cornerRadius:10))
        .overlay { RoundedRectangle(cornerRadius:10).strokeBorder(tint.opacity(0.16),lineWidth:1) }
        .accessibilityElement(children:.combine)
        .help("\(title) activity over the last 60 seconds")
    }
}

private struct PerformanceGraph: View {
    let resource: Resource
    let samples: [Metrics]
    let latest: Metrics?
    private struct Point: Identifiable {
        let time: Double
        let series: Int
        let amount: Double
        var id: String { "\(series)-\(time)" }
    }
    var body: some View {
        let end=latest?.sampled_at ?? Date().timeIntervalSince1970
        let points=samples.flatMap { sample -> [Point] in
            guard let time=sample.sampled_at, time >= end-60 else { return [] }
            return resource.readings(sample).enumerated().compactMap { index,value in
                value.map { Point(time:time-end,series:index,amount:$0) }
            }
        }
        let maxValue=resource.isRate ? max(1024,(points.map(\.amount).max() ?? 0)*1.12) : 100
        return VStack(alignment:.leading,spacing:11) {
            HStack(alignment:.firstTextBaseline) {
                VStack(alignment:.leading,spacing:2) {
                    Text(resource.rawValue).font(.system(.title2,design:.rounded,weight:.semibold))
                    Text(resource.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(resource.summary(latest)).font(.system(.title2,design:.rounded).monospacedDigit()).foregroundStyle(resource.tint)
            }
            Chart(points) { point in
                if !resource.isRate {
                    AreaMark(x:.value("Seconds ago",point.time),y:.value("Value",point.amount))
                        .foregroundStyle(.linearGradient(colors:[resource.tint.opacity(0.33),resource.tint.opacity(0.03)],startPoint:.top,endPoint:.bottom))
                }
                LineMark(x:.value("Seconds ago",point.time),y:.value("Value",point.amount),series:.value("Series",point.series))
                    .foregroundStyle(point.series == 0 ? resource.tint : Color.indigo)
                    .lineStyle(StrokeStyle(lineWidth:2,lineCap:.round,dash:point.series == 0 ? [] : [5,3]))
            }
            .chartXScale(domain:-60.0...0.0).chartYScale(domain:0...maxValue)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position:.trailing,values:.automatic(desiredCount:3)) { axis in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                    AxisValueLabel {
                        if let value=axis.as(Double.self) {
                            Text(resource.isRate ? bandwidth(Int64(value)) : utilizationText(value)).font(.caption2)
                        }
                    }
                }
            }.frame(height:190).accessibilityLabel(resource.subtitle + " over the last minute")
                .overlay {
                    if points.isEmpty {
                        Text(latest == nil || resource.isRate || resource == .cpu ? "Collecting samples…" : "No data reported")
                            .font(.caption).foregroundStyle(.secondary).allowsHitTesting(false)
                    }
                }
            HStack {
                Text("60 seconds ago")
                Spacer()
                if resource.isRate {
                    Label(resource.labels[0],systemImage:"minus").foregroundStyle(resource.tint)
                    Label(resource.labels[1],systemImage:"ellipsis").foregroundStyle(.indigo)
                }
                Spacer()
                Text("Now")
            }.font(.caption2).foregroundStyle(.secondary)
        }.padding(15).dashboardCard(17)
    }
}
