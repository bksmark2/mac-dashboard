import Foundation
import SwiftUI
import Charts

struct SpeedTestView: View {
    @Environment(\.dashboardPageInset) private var pageInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var state = SpeedTestState()

    var body: some View {
        GeometryReader { geometry in
            let diameter = max(120,min(442,geometry.size.width-72,geometry.size.height-165))
            ScrollView(.vertical,showsIndicators:false) {
                VStack(alignment:.leading,spacing:22) {
                    VStack(alignment:.leading,spacing:5) {
                        Text("Speed Test").font(.system(size:36,weight:.semibold))
                        Text("Connection test via Cloudflare").foregroundStyle(.secondary)
                    }
                    Spacer(minLength:0)
                    stage(diameter:diameter)
                        .frame(maxWidth:.infinity,alignment:.center)
                    Spacer(minLength:0)
                }.padding(28).frame(maxWidth:.infinity,minHeight:max(0,geometry.size.height-pageInset),alignment:.topLeading)
            }.contentMargins(.top,pageInset,for:.scrollContent)
            .scrollIndicators(.never,axes:.vertical)
        }
        .safeAreaInset(edge:.bottom,spacing:0) {
            Text("Uses about 96 MB per test.")
                .font(.caption).foregroundStyle(.secondary)
                .help("Results can differ from other tests because servers and methods vary.")
                .frame(maxWidth:.infinity,alignment:.center)
                .padding(.horizontal,16).padding(.bottom,16).padding(.top,8)
        }
        .onDisappear(perform:state.stop)
    }

    private func stage(diameter:CGFloat) -> some View {
        VStack(spacing:18) {
            if state.result != nil || state.phase != nil {
            VStack(spacing:12) {
                HStack(alignment:.top,spacing:16) {
                    metric("Download",text(state.down,unit:"Mbps"),"arrow.down",.teal)
                    metric("Upload",text(state.result?.up,unit:"Mbps"),"arrow.up",.indigo)
                }
                Divider()
                HStack(spacing:12) {
                    quality("Ping",text(state.quality?.ping,unit:"ms"))
                    quality("Jitter",text(state.quality?.jitter,unit:"ms"))
                    quality("Loss",state.quality.map { String(format:"%.0f%%",$0.loss) } ?? "—")
                }.help("ICMP probes to Cloudflare before the transfer. Jitter is the average change between consecutive replies.")
            }.padding(16).dashboardCard(17)
        }

        if !state.downloadTrace.isEmpty || !state.uploadTrace.isEmpty {
                Chart {
                    ForEach(Array(state.downloadTrace.enumerated()), id: \.offset) { i, value in
                        LineMark(x:.value("Sample",i),y:.value("Mbps",value),series:.value("Phase","Download"))
                            .foregroundStyle(Color.teal)
                    }
                    ForEach(Array(state.uploadTrace.enumerated()), id: \.offset) { i, value in
                        LineMark(x:.value("Sample",i),y:.value("Mbps",value),series:.value("Phase","Upload"))
                            .foregroundStyle(Color.indigo)
                    }
                }.frame(height:44).chartXAxis(.hidden).chartYAxis(.hidden)
                 .accessibilityLabel("Download and upload speed history")
            }
            VStack(spacing:16) {
                if let phase = state.phase {
                    if let rate = state.liveRate {
                        gauge(rate,diameter:diameter)
                    } else {
                        ProgressView().controlSize(.regular).frame(height:diameter)
                    }
                    Text(phase).foregroundStyle(.secondary)
                    Button("Stop Test",action:state.stop)
                } else {
                    Button(action:state.start) {
                        ZStack {
                            StartPulseRings(reduceMotion:reduceMotion || state.hasRun).allowsHitTesting(false)
                            Text("Go")
                                .font(.system(size:diameter*0.135,weight:.semibold))
                        }.frame(width:diameter,height:diameter).contentShape(Circle())
                    }.buttonStyle(.plain)
                     .accessibilityLabel(state.result == nil ? "Run speed test" : "Run speed test again")
                }
                if let error = state.error {
                    Label(error,systemImage:"exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }.frame(maxWidth:.infinity).multilineTextAlignment(.center)
        }.frame(maxWidth:680,alignment:.center)
    }

    private func gauge(_ rate:Double,diameter:CGFloat) -> some View {
        SpeedInstrumentDial(rate:rate,uploading:state.uploading,diameter:diameter,reduceMotion:reduceMotion)
            .accessibilityElement(children:.ignore).accessibilityLabel("Current speed").accessibilityValue(text(rate,unit:"Mbps"))
    }

    private func metric(_ title:String,_ value:String,_ icon:String,_ tint:Color)->some View {
        VStack(alignment:.leading,spacing:7) {
            Label(title,systemImage:icon).font(.caption.weight(.medium)).foregroundStyle(tint)
            Text(value).font(.system(.title2,design:.rounded).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func quality(_ title:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().fontWeight(.medium)
        }.font(.caption).frame(maxWidth:.infinity,alignment:.leading)
    }

    private func text(_ value:Double?,unit:String)->String {
        value.map{String(format:"%.1f %@",$0,unit)} ?? "—"
    }

}

/// A calibrated, non-linear instrument scale: more detail at everyday speeds.
private struct SpeedInstrumentDial: View {
    @Environment(\.colorScheme) private var colorScheme
    let rate: Double
    let uploading: Bool
    let diameter: CGFloat
    let reduceMotion: Bool
    private static let marks: [Double] = [0, 10, 25, 50, 100, 250, 500, 1000]

    private var fraction: Double {
        let reading = max(0,rate)
        let marks = Self.marks
        for index in 1..<marks.count where reading < marks[index] {
            let local = (reading - marks[index-1]) / (marks[index] - marks[index-1])
            return (Double(index-1) + local) / Double(marks.count-1)
        }
        return 1
    }

    var body: some View {
        let dark = colorScheme == .dark
        let tint: Color = uploading ? .indigo : .teal
        let amount = fraction
        ZStack {
            Circle()
                .fill(.thinMaterial)
                .overlay {
                    Circle().fill(RadialGradient(
                        colors:[tint.opacity(dark ? 0.18 : 0.13), .clear, .black.opacity(dark ? 0.40 : 0.12)],
                        center:.init(x:0.36,y:0.26),startRadius:0,endRadius:diameter*0.68))
                }
                .overlay {
                    Circle().strokeBorder(LinearGradient(
                        colors:[.white.opacity(dark ? 0.40 : 0.82), .white.opacity(0.06), .black.opacity(dark ? 0.62 : 0.22)],
                        startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:1.2)
                }
                .shadow(color:.black.opacity(dark ? 0.28 : 0.12),radius:diameter*0.035,y:diameter*0.016)
            Circle().strokeBorder(.primary.opacity(0.08),lineWidth:0.75)
                .padding(diameter*0.023)
            face(dark:dark)
            Circle().trim(from:0,to:0.75)
                .stroke(.primary.opacity(0.12),style:StrokeStyle(lineWidth:diameter*0.013,lineCap:.round))
                .rotationEffect(.degrees(135)).padding(diameter*0.089)
            if amount > 0 {
                Circle().trim(from:0,to:0.75*amount)
                    .stroke(AngularGradient(colors:[tint.opacity(0.48),tint,tint,tint],center:.center),
                            style:StrokeStyle(lineWidth:diameter*0.013,lineCap:.round))
                    .rotationEffect(.degrees(135)).padding(diameter*0.089)
            }
            SpeedNeedle()
                .fill(LinearGradient(colors:[tint.opacity(0.60), tint, .primary.opacity(0.92)],
                                      startPoint:.leading,endPoint:.trailing))
                .frame(width:diameter,height:diameter)
                .rotationEffect(.degrees(135+270*amount))
                .shadow(color:.black.opacity(0.22),radius:2,y:1)
            Circle().fill(.primary.opacity(0.88)).frame(width:diameter*0.040)
                .overlay { Circle().fill(tint).frame(width:diameter*0.018) }
            VStack(spacing:2) {
                Text(rate,format:.number.precision(.fractionLength(1)))
                    .font(.system(size:diameter*0.112,weight:.semibold).monospacedDigit())
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text("Mbps").font(.system(size:max(9,diameter*0.033),weight:.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal,diameter*0.06).padding(.vertical,diameter*0.014)
            .frame(width:diameter*0.47)
            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:diameter*0.055))
            .overlay {
                RoundedRectangle(cornerRadius:diameter*0.055).strokeBorder(.primary.opacity(0.09),lineWidth:0.75)
            }
            .offset(y:diameter*0.264)
        }
        .frame(width:diameter,height:diameter)
        .animation(reduceMotion ? nil : .easeOut(duration:0.18),value:amount)
    }

    private func face(dark: Bool) -> some View {
        Canvas { context,size in
            let d=min(size.width,size.height)
            let center=CGPoint(x:size.width/2,y:size.height/2)
            // Fine concentric machining texture, without an image or full-surface blur.
            for index in 0..<18 {
                let r=d*(0.205+Double(index)*0.014)
                let circle=Path(ellipseIn:CGRect(x:center.x-r,y:center.y-r,width:2*r,height:2*r))
                context.stroke(circle,with:.color(.primary.opacity(index.isMultiple(of:3) ? 0.032 : 0.014)),lineWidth:0.65)
            }
            let total=(Self.marks.count-1)*5
            for index in 0...total {
                let isMajor=index.isMultiple(of:5)
                let angle=(135+270*Double(index)/Double(total))*Double.pi/180
                func point(_ radius: Double) -> CGPoint {
                    CGPoint(x:center.x+cos(angle)*d*radius,y:center.y+sin(angle)*d*radius)
                }
                var tick=Path()
                tick.move(to:point(0.378))
                tick.addLine(to:point(isMajor ? 0.345 : 0.363))
                context.stroke(tick,with:.color(.primary.opacity(isMajor ? 0.57 : 0.27)),
                               style:StrokeStyle(lineWidth:isMajor ? 1.45 : 0.8,lineCap:.round))
                if isMajor {
                    let label=Text(String(Int(Self.marks[index/5])))
                        .font(.system(size:max(7,d*0.030),weight:.medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(dark ? 0.80 : 0.73))
                    let anchor: CGPoint
                    if index == 0 || index == total {
                        // Keep the end labels clear of the inset readout, even at minimum size.
                        anchor = CGPoint(x:center.x + d*(index == 0 ? -0.318 : 0.318), y:center.y + d*0.215)
                    } else {
                        anchor = point(0.300)
                    }
                    context.draw(label,at:anchor)
                }
            }
        }.accessibilityHidden(true)
    }
}

private struct SpeedNeedle: Shape {
    func path(in rect: CGRect) -> Path {
        let d=min(rect.width,rect.height)
        let x=rect.midX, y=rect.midY
        var needle=Path()
        needle.move(to:CGPoint(x:x-d*0.053,y:y-d*0.011))
        needle.addQuadCurve(to:CGPoint(x:x+d*0.345,y:y),control:CGPoint(x:x+d*0.112,y:y-d*0.009))
        needle.addQuadCurve(to:CGPoint(x:x-d*0.053,y:y+d*0.011),control:CGPoint(x:x+d*0.112,y:y+d*0.009))
        needle.addQuadCurve(to:CGPoint(x:x-d*0.053,y:y-d*0.011),control:CGPoint(x:x-d*0.072,y:y))
        needle.closeSubpath()
        return needle
    }
}

private struct StartPulseRings: View {
    let reduceMotion: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval:1.0/30,paused:reduceMotion)) { context in
            let phase=(context.date.timeIntervalSinceReferenceDate/2.5).truncatingRemainder(dividingBy:1)
            let beat = reduceMotion || phase >= 0.15 ? 0 : sin(.pi*phase/0.15)
            let wave = reduceMotion ? 0.48 : max(0,min(1,(phase-0.09)/0.70))
            let opacity = reduceMotion ? 0.20 : sin(.pi*wave)*pow(1-wave,0.65)*0.63
            ZStack {
                Circle().strokeBorder(Color.accentColor.opacity(opacity),lineWidth:1)
                    .scaleEffect(0.86+0.14*wave)
                Circle().strokeBorder(Color.accentColor,lineWidth:2)
                    .scaleEffect(0.832+0.043*beat)
            }
        }.accessibilityHidden(true)
    }
}

@MainActor private final class SpeedTestState: ObservableObject {
    private var test: Task<Void,Never>? = nil
    @Published var phase: String? = nil
    @Published var error: String? = nil
    @Published var result: SpeedTestResult? = nil
    @Published var quality: PingQuality? = nil
    @Published var hasRun = false
    @Published var liveRate: Double? = nil
    @Published var down: Double? = nil
    @Published var response: Double? = nil
    @Published var uploading = false
    @Published var downloadTrace:[Double] = []
    @Published var uploadTrace:[Double] = []
    func start() {
        guard test == nil else { return }
        hasRun=true;quality=nil
        result=nil;error=nil;down=nil;response=nil;liveRate=nil;uploading=false
        downloadTrace=[];uploadTrace=[]
        phase="Measuring ping…"
        test=Task {
            do {
                let probes=await PingQuality.measure()
                try Task.checkCancellation()
                quality=probes
                phase="Connecting to Cloudflare…"
                let latest=try await ConnectionSpeedTest.measure(
                    progress:{ self.phase=$0 },
                    responseReady:{ self.response=$0 },
                    downloadReady:{ self.down=$0; self.uploading=true; self.liveRate=0 },
                    rate:{ value,isUpload in
                        self.liveRate=value
                        if isUpload {self.uploadTrace.append(value)} else {self.downloadTrace.append(value)}
                    })

                try Task.checkCancellation()
                result=latest;down=latest.down;response=latest.response
            } catch {
                if Task.isCancelled {return}
                let stage = self.uploading ? "Upload" : (self.response != nil ? "Download" : "Response check")
                if let failure = error as? SpeedTestFailure {
                    self.error="\(stage): \(failure.reason)"
                } else {
                    self.error="\(stage) failed. Try again."
                }
            }
            phase=nil
            liveRate=nil
            test=nil
        }
    }

    func stop() { test?.cancel();test=nil;phase=nil;liveRate=nil }
}

private struct SpeedTestResult { let down:Double;let up:Double;let response:Double }
private struct PingQuality: Sendable {
    let ping:Double?
    let jitter:Double?
    let loss:Double

    static func parse(_ output:String)->Self? {
        let lines=output.split(separator:"\n")
        guard let summary=lines.first(where:{$0.contains("packets transmitted")}),
              let sent=summary.split(separator:" ").first.flatMap({Int($0)}),sent>0,
              let lossText=summary.split(separator:",").first(where:{$0.contains("packet loss")}),
              let loss=lossText.split(separator:" ").first.flatMap({Double($0.dropLast())}),
              (0...100).contains(loss) else {return nil}
        let samples=lines.compactMap { line -> (seq:Int,time:Double)? in
            guard let sequence=line.range(of:"icmp_seq="),let timestamp=line.range(of:"time="),
                  let seq=line[sequence.upperBound...].split(separator:" ").first.flatMap({Int($0)}),
                  let time=line[timestamp.upperBound...].split(separator:" ").first.flatMap({Double($0)}),
                  time.isFinite,time>=0 else {return nil}
            return (seq,time)
        }.sorted{$0.seq<$1.seq}
        let changes=zip(samples,samples.dropFirst()).compactMap { a,b in
            b.seq == a.seq+1 ? abs(b.time-a.time) : nil
        }
        let ping=samples.isEmpty ? nil : samples.map(\.time).reduce(0,+)/Double(samples.count)
        let jitter=changes.isEmpty ? nil : changes.reduce(0,+)/Double(changes.count)
        return Self(ping:ping,jitter:jitter,loss:loss)
    }

    static func measure() async -> Self? {
        await Task.detached(priority:.utility) {
            let process=Process()
            let output=Pipe()
            process.executableURL=URL(fileURLWithPath:"/sbin/ping")
            process.arguments=["-n","-c","8","-i","0.25","-W","1000","-t","4","speed.cloudflare.com"]
            process.environment=["LC_ALL":"C"]
            process.standardOutput=output
            process.standardError=FileHandle.nullDevice
            do {try process.run()} catch {return nil}
            let data=output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return parse(String(decoding:data,as:UTF8.self))
        }.value
    }
}

private struct SpeedTestFailure: Error { let reason:String }
private enum ConnectionSpeedTest {
    private static let endpoint="https://speed.cloudflare.com"
    private static let downloadBytes=8_000_000
    private static let uploadBytes=8_000_000
    private static let lanes=4
    private static let downloadsPerLane=2

    @MainActor static func measure(progress:(String)->Void,responseReady:(Double)->Void,
         downloadReady:(Double)->Void,rate:@escaping @MainActor (Double,Bool)->Void) async throws -> SpeedTestResult {
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
        config.httpShouldSetCookies=false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource=18
        config.httpMaximumConnectionsPerHost=lanes
        let counter=TransferCounter()
        let session=URLSession(configuration:config,delegate:counter,delegateQueue:nil)
        func sampler(upload:Bool) -> Task<Void,Never> {
            Task { @MainActor in
                var last:Int64=0
                var at=ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    do {try await Task.sleep(nanoseconds:200_000_000)} catch {return}
                    let total=counter.total(upload:upload)
                    let now=ProcessInfo.processInfo.systemUptime
                    if total>last {rate(Double(total-last)*8/(now-at)/1e6,upload)}
                    last=total;at=now
                }
            }
        }
        defer { session.invalidateAndCancel() }
        func url(_ path:String)throws->URL {
            guard let url=URL(string:endpoint+path) else {throw URLError(.badURL)}
            return url
        }
        @Sendable func validate(_ response:URLResponse)throws {
            guard let http=response as? HTTPURLResponse else {throw URLError(.badServerResponse)}
            guard (200..<300).contains(http.statusCode) else {
                throw SpeedTestFailure(reason:"Cloudflare returned HTTP \(http.statusCode).")
            }
        }
        let latencyRequest=try url("/__down?bytes=1")
        let (_,warm)=try await session.data(from:latencyRequest)
        try validate(warm)
        var latencies:[Double]=[]
        for _ in 0..<3 {
            let start=ProcessInfo.processInfo.systemUptime
            let (_,response)=try await session.data(from:latencyRequest)
            try validate(response)
            latencies.append((ProcessInfo.processInfo.systemUptime-start)*1000)
        }

        try Task.checkCancellation()
        let responseTime=latencies.sorted()[1]
        responseReady(responseTime)
        progress("Measuring download…")
        rate(0,false)
        let downSampler=sampler(upload:false)
        defer {downSampler.cancel()}
        let dl=ProcessInfo.processInfo.systemUptime
        let downloadURL=try url("/__down?bytes=\(downloadBytes)")
        let received=try await withThrowingTaskGroup(of:Int.self) { group in
            for _ in 0..<lanes {
                group.addTask {
                    var bytes=0
                    for _ in 0..<downloadsPerLane {
                        try Task.checkCancellation()
                        let (count,response)=try await counter.download(session:session,url:downloadURL)
                        try validate(response)
                        guard count==downloadBytes else {
                            throw SpeedTestFailure(reason:"The server sent an incomplete test file.")
                        }
                        bytes+=count
                    }
                    return bytes
                }
            }
            var sum=0
            for try await bytes in group {sum+=bytes}
            return sum
        }
        let downloadSeconds=ProcessInfo.processInfo.systemUptime-dl
        downSampler.cancel()
        guard received==downloadBytes*lanes*downloadsPerLane, downloadSeconds>0 else {
            throw SpeedTestFailure(reason:"The server sent an incomplete test file.")
        }

        try Task.checkCancellation()
        let downloadRate=Double(received)*8/downloadSeconds/1e6
        rate(downloadRate,false)
        downloadReady(downloadRate)
        progress("Measuring upload…")
        rate(0,true)
        let upSampler=sampler(upload:true)
        defer {upSampler.cancel()}
        var request=URLRequest(url:try url("/__up"))
        request.httpMethod="POST"
        request.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
        let payload=Data(count:uploadBytes)
        let up=ProcessInfo.processInfo.systemUptime
        let uploadRequest=request
        try await withThrowingTaskGroup(of:Void.self) { group in
            for _ in 0..<lanes {
                group.addTask {
                    try Task.checkCancellation()
                    let (_,upload)=try await session.upload(for:uploadRequest,from:payload)
                    try validate(upload)
                }
            }
            try await group.waitForAll()
        }
        let uploadSeconds=ProcessInfo.processInfo.systemUptime-up
        guard uploadSeconds>0 else {throw URLError(.cannotDecodeContentData)}
        let uploadRate=Double(uploadBytes*lanes)*8/uploadSeconds/1e6
        rate(uploadRate,true)
        return SpeedTestResult(down:downloadRate,up:uploadRate,response:responseTime)
    }
}
private final class TransferCounter:NSObject,URLSessionDownloadDelegate,@unchecked Sendable {
    private let lock=NSLock()
    private var received:[Int:Int64]=[:]
    private var sent:[Int:Int64]=[:]
    private var completions:[Int:CheckedContinuation<(Int,URLResponse),Error>]=[:]
    private var results:[Int:Result<(Int,URLResponse),Error>]=[:]

    func download(session:URLSession,url:URL) async throws -> (Int,URLResponse) {
        let task=session.downloadTask(with:url)
        let id=task.taskIdentifier
        return try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let completed=lock.withLock {
                    if let early=results.removeValue(forKey:id) {return Optional(early)}
                    completions[id]=continuation
                    return nil
                }
                if let completed {continuation.resume(with:completed)} else {task.resume()}
            }
        },onCancel:{task.cancel()})
    }

    func total(upload:Bool)->Int64 {lock.withLock { (upload ? sent : received).values.reduce(0,+) }}

    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {
        let result=Result {
            guard let response=downloadTask.response else {throw URLError(.badServerResponse)}
            let size=try location.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            return (size,response)
        }
        lock.withLock {results[downloadTask.taskIdentifier]=result}
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        guard task is URLSessionDownloadTask else {return}
        let (continuation,result)=lock.withLock {
            let id=task.taskIdentifier
            let continuation=completions.removeValue(forKey:id)
            let stored=results.removeValue(forKey:id)
            let final=error.map {Result<(Int,URLResponse),Error>.failure($0)}
                ?? stored ?? .failure(URLError(.badServerResponse))
            if continuation == nil {results[id]=final}
            return (continuation,final)
        }
        continuation?.resume(with:result)
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,
                    totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        lock.withLock {received[downloadTask.taskIdentifier]=totalBytesWritten}
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didSendBodyData bytesSent:Int64,totalBytesSent:Int64,
                    totalBytesExpectedToSend:Int64) {
        lock.withLock {sent[task.taskIdentifier]=totalBytesSent}
    }

    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void) {
        completionHandler(nil)
    }
}
