import SwiftUI
import AppKit

enum DashPreferences {
    static let appearance = "dashboard.appearance"
    static let startup = "dashboard.startup"
    static let sampleInterval = "dashboard.sampleInterval"
    static let chartStyle = "dashboard.chartStyle"
    static let contentLayout = "dashboard.contentLayout"
    static let desktopGlass = "dashboard.desktopGlass"

    static func colorScheme(_ value:String) -> ColorScheme? {
        switch value { case "light": .light; case "dark": .dark; default: nil }
    }
}

struct DashBackdrop: View {
    @Environment(\.colorScheme) private var appearance
    @AppStorage(DashPreferences.desktopGlass) private var desktopGlass = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = appearance == .dark
        let solid = reduceTransparency || contrast == .increased || !desktopGlass
        let lavender = Color(red:0.52,green:0.40,blue:0.89)
        let blue = Color(red:0.30,green:0.62,blue:0.95)
        let seaGlass = Color(red:0.28,green:0.76,blue:0.71)
        ZStack {
            if !solid { WindowVibrancy() }
            Color(nsColor:.windowBackgroundColor)
                .opacity(solid ? 1 : (dark ? 0.73 : 0.64))
            if contrast != .increased {
                GeometryReader { geo in
                    let breadth = max(geo.size.width,geo.size.height)
                    ZStack {
                        RadialGradient(colors:[lavender.opacity(dark ? 0.26 : 0.19),.clear],
                                       center:.init(x:0.13,y:0.03),startRadius:0,endRadius:breadth*0.68)
                        RadialGradient(colors:[blue.opacity(dark ? 0.18 : 0.13),.clear],
                                       center:.init(x:0.95,y:0.1),startRadius:0,endRadius:breadth*0.56)
                        RadialGradient(colors:[seaGlass.opacity(dark ? 0.17 : 0.12),.clear],
                                       center:.init(x:0.84,y:1.04),startRadius:0,endRadius:breadth*0.61)
                    }
                }
            }
        }.ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct WindowVibrancy: NSViewRepresentable {
    func makeNSView(context:Context) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState
        return effect
    }

    func updateNSView(_ effect:NSVisualEffectView,context:Context) {}
}

extension View {
    func dashboardCard(_ radius:CGFloat = 18) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        return self.background(.background.opacity(0.44),in:shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.075),lineWidth:1).allowsHitTesting(false) }
    }

    func dashboardListCard(_ radius:CGFloat = 20, castsShadow:Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        return self.clipShape(shape)
            .background {
                shape.fill(.thinMaterial)
                    .shadow(color:castsShadow ? .black.opacity(0.17) : .clear,radius:14,x:0,y:8)
            }
            .overlay { shape.strokeBorder(.primary.opacity(0.095),lineWidth:1).allowsHitTesting(false) }
    }

    func dashboardListScrollIndicators() -> some View {
        self.scrollIndicators(.visible,axes:.vertical)
            .contentMargins(.trailing,4,for:.scrollIndicators)
    }

    @ViewBuilder func settingsBubble() -> some View {
        let shape = RoundedRectangle(cornerRadius:28,style:.continuous)
        if #available(macOS 26.0, *) {
            self.background(.thinMaterial,in:shape)
                .glassEffect(.regular,in:shape)
                .shadow(color:.black.opacity(0.20),radius:24,x:0,y:12)
        } else {
            self.background(.regularMaterial,in:shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.12),lineWidth:1) }
                .shadow(color:.black.opacity(0.20),radius:24,x:0,y:12)
        }
    }

    @ViewBuilder func floatingControls() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular.interactive(),in:Capsule())
        } else {
            self.background(.regularMaterial,in:Capsule())
        }
    }
}

struct DashGlyph: View {
    let symbol: String
    let tint: Color
    var dimension: CGFloat = 29
    var body: some View {
        Image(systemName:symbol).font(.system(size:dimension*0.48,weight:.semibold))
            .symbolRenderingMode(.hierarchical).foregroundStyle(tint)
            .frame(width:dimension,height:dimension)
            .background(tint.opacity(0.14),in:RoundedRectangle(cornerRadius:dimension*0.28))
            .accessibilityHidden(true)
    }
}

struct DashboardSettings: View {
    let close: () -> Void
    @AppStorage(DashPreferences.appearance) private var appearance = "system"
    @AppStorage(DashPreferences.startup) private var startup = "overview"
    @AppStorage(DashPreferences.sampleInterval) private var interval = 2

    @AppStorage(DashPreferences.chartStyle) private var chartStyle = "native"
    @AppStorage(DashPreferences.contentLayout) private var contentLayout = "card"
    @AppStorage(DashPreferences.desktopGlass) private var desktopGlass = false

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack(spacing:14) {
                    DashGlyph(symbol:"slider.horizontal.3",tint:.indigo,dimension:48)
                    VStack(alignment:.leading,spacing:4) {
                        Text("Settings").font(.system(size:30,weight:.semibold))
                        Text("Make the dashboard feel like yours.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action:close) {
                        Image(systemName:"xmark").font(.system(size:12,weight:.semibold)).padding(8)
                    }
                    .buttonStyle(.borderless).floatingControls()
                    .accessibilityLabel("Close Settings")
                }.padding(.bottom,5)
                group("Appearance",icon:"circle.lefthalf.filled",tint:.indigo) {
                    Picker("Theme",selection:$appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }.pickerStyle(.segmented)
                    Divider()
                    Picker("Page layout",selection:$contentLayout) {
                        Text("As a card").tag("card")
                        Text("Edge to edge").tag("edge")
                    }.pickerStyle(.segmented)
                    Divider()
                    Toggle("Live desktop blur",isOn:$desktopGlass)
                        .help("Off uses less memory while keeping the dashboard tint and glass controls.")
                }
                group("Dashboard",icon:"gauge.with.dots.needle.67percent",tint:.blue) {
                    Picker("Open to",selection:$startup) {
                        Text("Performance").tag("overview")
                        Text("Processes").tag("processes")
                        Text("Storage").tag("storage")
                        Text("Cleanup").tag("cleanup")
                        Text("Speed Test").tag("speed")
                    }
                    Divider()
                    Picker("Live stats refresh",selection:$interval) {
                        Text("Every second").tag(1)
                        Text("Every 2 seconds").tag(2)
                        Text("Every 5 seconds").tag(5)
                    }
                }
                group("Storage",icon:"chart.pie.fill",tint:.teal) {
                    Picker("Chart style",selection:$chartStyle) {
                        Text("Swift Charts").tag("native")
                        Text("Glass bubbles").tag("glass")
                    }
                    Text("Scan results stay on this Mac. The scanner skips cloud folders.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(24)
        }.scrollIndicators(.hidden)
    }

    private func group<Content:View>(_ title:String,icon:String,tint:Color,@ViewBuilder content:() -> Content) -> some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) { DashGlyph(symbol:icon,tint:tint); Text(title).font(.headline) }
            content()
        }.frame(maxWidth:.infinity,alignment:.leading).padding(14).dashboardCard(16)
    }
}

func tileTint(_ icon:String) -> Color {
    switch icon {
    case "thermometer.medium": .orange
    case "battery.75percent": .green
    case "network","arrow.left.arrow.right": .teal
    case "cpu","display": .indigo
    default: .blue
    }
}

// Let the system own close/minimize/full-screen, with no separate chrome surface.
struct SeamlessWindowChrome: NSViewRepresentable {
    let translucent:Bool
    func makeNSView(context:Context) -> Surface { let view=Surface(); view.translucent=translucent; return view }
    func updateNSView(_ view:Surface,context:Context) {
        if view.translucent != translucent { view.translucent=translucent; view.applyOpacity() }
    }

    final class Surface: NSView {
        var translucent=false
        func applyOpacity() {
            window?.isOpaque = !translucent
            window?.backgroundColor = translucent ? .clear : .windowBackgroundColor
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            if window.toolbar == nil {
                let spacingToolbar = NSToolbar(identifier:"DashboardWindowControls")
                spacingToolbar.allowsUserCustomization = false
                spacingToolbar.showsBaselineSeparator = false
                window.toolbar = spacingToolbar
            }
            window.toolbarStyle = .unified
            applyOpacity()
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
        }
    }
}

private struct DashboardPageInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 53
}

extension EnvironmentValues {
    var dashboardPageInset: CGFloat {
        get { self[DashboardPageInsetKey.self] }
        set { self[DashboardPageInsetKey.self] = newValue }
    }
}

struct DashboardPageFrame: ViewModifier {
    let asCard: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if !asCard {
            content
        } else if #available(macOS 26.0, *) {
            surface(content,
                    shape:ConcentricRectangle(corners:.concentric(minimum:.fixed(15))))
                .padding(.horizontal,8)
                .padding(.bottom,8)
                .padding(.top,7)
                .containerShape(RoundedRectangle(cornerRadius:23,style:.continuous))
        } else {
            surface(content,shape:RoundedRectangle(cornerRadius:15,style:.continuous))
                .padding(.horizontal,8)
                .padding(.bottom,8)
                .padding(.top,7)
        }
    }

    private func surface<S:Shape>(_ content:Content,shape:S) -> some View {
        content
            .background {
                if solid || contrast == .increased {
                    shape.fill(Color(nsColor:.windowBackgroundColor))
                } else {
                    shape.fill(.primary.opacity(scheme == .dark ? 0.034 : 0.024))
                }
            }
            .overlay {
                if solid || contrast == .increased {
                    shape.stroke(.primary.opacity(contrast == .increased ? 0.62 : 0.26),lineWidth:1.5)
                } else {
                    ZStack {
                        shape.stroke(.white.opacity(scheme == .dark ? 0.075 : 0.19),lineWidth:5)
                        shape.stroke(.linearGradient(
                            colors:scheme == .dark
                              ? [.white.opacity(0.47),.white.opacity(0.20),.white.opacity(0.30)]
                              : [.white.opacity(0.95),.white.opacity(0.42),.indigo.opacity(0.28)],
                            startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:1.5)
                    }.allowsHitTesting(false)
                }
            }
    }
}
