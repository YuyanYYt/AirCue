import SwiftUI
import AppKit

extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255, opacity: 1)
    }

    static func adaptive(_ light: Int, _ dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: alpha)
        }))
    }

    // Restrained Obsidian / Graphite / Silver-Gray + Apple Blue Minimalist Palette
    static let obsidian = adaptive(0x18191B, 0x0E0F12)
    static let graphite = adaptive(0xE9EBEF, 0x1D1F24)
    static let mist = adaptive(0xF6F7F9, 0x14161A)
    static let silver = adaptive(0x6D727D, 0x9CA3B0)
    static let accentBlue = adaptive(0x007AFF, 0x0A84FF)

    // Semantic surfaces & compatibility aliases
    static let paper = adaptive(0xF4F5F7, 0x131519, lightAlpha: 0.90, darkAlpha: 0.88)
    static let pane = adaptive(0xE7E9EE, 0x1F2228, lightAlpha: 0.82, darkAlpha: 0.82)
    static let tile = adaptive(0xFFFFFF, 0x22252C, lightAlpha: 0.72, darkAlpha: 0.72)
    static let ink = adaptive(0x141518, 0xF3F4F6)
    static let quiet = silver
    static let rule = adaptive(0x141518, 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.11)
    static let sea = accentBlue
    static let lightSea = adaptive(0x007AFF, 0x0A84FF, lightAlpha: 0.12, darkAlpha: 0.18)
    static let tealDeep = accentBlue
}

private final class AdaptiveVisualEffectView: NSVisualEffectView {
    var reduceTransparencyOverride: Bool = false
    var targetState: NSVisualEffectView.State = .active

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBacking()
    }

    func applyBacking() {
        wantsLayer = true
        let opaque = reduceTransparencyOverride || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        state = opaque ? .inactive : targetState
        if opaque {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let color = isDark
                    ? NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)
                    : NSColor(srgbRed: 0.96, green: 0.965, blue: 0.975, alpha: 1)
                layer?.backgroundColor = color.cgColor
            }
        } else {
            layer?.backgroundColor = nil
        }
    }
}

struct FrostedGlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active
    var reduceTransparency: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = AdaptiveVisualEffectView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if let adaptive = nsView as? AdaptiveVisualEffectView {
            update(adaptive)
        }
    }

    private func update(_ view: AdaptiveVisualEffectView) {
        view.material = material
        view.blendingMode = blendingMode
        view.targetState = state
        view.reduceTransparencyOverride = reduceTransparency
        view.applyBacking()
    }
}

struct AirCueMark: View {
    var size: CGFloat = 36
    var body: some View {
        Canvas { ctx, sz in
            let box = CGRect(origin: .zero, size: sz)
            let radius = sz.width * 0.24
            let squircle = Path(roundedRect: box, cornerRadius: radius, style: .continuous)
            ctx.fill(squircle, with: .linearGradient(
                Gradient(colors: [Color(rgb: 0x27292E), Color(rgb: 0x17181B), Color(rgb: 0x0E0F12)]),
                startPoint: .zero, endPoint: CGPoint(x: sz.width, y: sz.height)
            ))
            let rim = Path(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), cornerRadius: max(1, radius - 0.75), style: .continuous)
            ctx.stroke(rim, with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.24), Color.white.opacity(0.05)]),
                startPoint: CGPoint(x: sz.width / 2, y: 0), endPoint: CGPoint(x: sz.width / 2, y: sz.height)
            ), lineWidth: 1)

            ctx.scaleBy(x: sz.width / 128, y: sz.height / 128)

            var innerArc = Path()
            innerArc.addArc(center: CGPoint(x: 72, y: 69), radius: 21, startAngle: .degrees(0), endAngle: .degrees(84), clockwise: false)
            ctx.stroke(innerArc, with: .color(Color.white.opacity(0.56)), style: StrokeStyle(lineWidth: 5.5, lineCap: .round))

            var outerArc = Path()
            outerArc.addArc(center: CGPoint(x: 72, y: 69), radius: 34, startAngle: .degrees(4), endAngle: .degrees(76), clockwise: false)
            ctx.stroke(outerArc, with: .color(Color.white.opacity(0.26)), style: StrokeStyle(lineWidth: 5.0, lineCap: .round))

            var pointer = Path()
            pointer.move(to: CGPoint(x: 29, y: 26))
            pointer.addCurve(to: CGPoint(x: 39, y: 21), control1: CGPoint(x: 29, y: 21), control2: CGPoint(x: 34.5, y: 18.2))
            pointer.addLine(to: CGPoint(x: 85, y: 48))
            pointer.addCurve(to: CGPoint(x: 84, y: 59.2), control1: CGPoint(x: 89.5, y: 50.6), control2: CGPoint(x: 88.8, y: 57.4))
            pointer.addLine(to: CGPoint(x: 61, y: 67.5))
            pointer.addCurve(to: CGPoint(x: 56.2, y: 72.4), control1: CGPoint(x: 58.8, y: 68.4), control2: CGPoint(x: 57.1, y: 70.2))
            pointer.addLine(to: CGPoint(x: 47.5, y: 95))
            pointer.addCurve(to: CGPoint(x: 36.6, y: 95.4), control1: CGPoint(x: 45.6, y: 99.9), control2: CGPoint(x: 38.8, y: 100.1))
            pointer.addLine(to: CGPoint(x: 29, y: 30))
            pointer.closeSubpath()
            ctx.fill(pointer, with: .color(.white))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

typealias DiveMark = AirCueMark

struct Filled: ButtonStyle {
    var color: Color = .accentBlue
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 12 : 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, small ? 13 : 16)
            .frame(height: small ? 30 : 38)
            .background(
                LinearGradient(
                    colors: [color.opacity(0.92), color],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: small ? 9 : 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: small ? 9 : 11, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            )
            .shadow(color: color.opacity(configuration.isPressed ? 0.10 : 0.22), radius: 6, y: 2)
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct Soft: ButtonStyle {
    var emphasis = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(emphasis ? Color.accentBlue : Color.ink)
            .padding(.horizontal, 11)
            .frame(height: 29)
            .background(emphasis ? Color.lightSea : Color.tile, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .stroke(emphasis ? Color.accentBlue.opacity(0.30) : Color.rule, lineWidth: 0.8)
            )
            .opacity(configuration.isPressed ? 0.68 : 1)
    }
}

struct Card<Content: View>: View {
    let spacing: CGFloat
    let padding: CGFloat
    let content: Content
    init(_ spacing: CGFloat = 12, padding: CGFloat = 13, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.padding = padding
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 13.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13.5, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.20), Color.rule],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            )
            .shadow(color: Color.black.opacity(0.05), radius: 5, y: 2)
    }
}

struct SectionTitleBadge: View {
    let icon: String
    let title: String
    var tint: Color = .accentBlue

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.ink)
        }
    }
}

struct RecessedFieldShell<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }
    var body: some View {
        content
            .padding(.horizontal, 9)
            .frame(minHeight: 28)
            .background(Color.pane.opacity(0.68), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.rule, lineWidth: 0.75)
            )
    }
}

struct KeyHint: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(Color.quiet)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
    }
}

struct DotLabel: View {
    let text: String
    var live = false
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(live ? Color.accentBlue : Color.orange).frame(width: 6.5, height: 6.5)
            Text(text).font(.system(size: 11.5, weight: .medium))
        }.foregroundStyle(Color.quiet)
    }
}

struct RiskBadge: View {
    let risk: RiskLevel
    private var tint: Color {
        switch risk {
        case .low: return Color.silver
        case .medium: return Color.orange
        case .high: return Color.red
        }
    }
    var body: some View {
        Text(risk.label)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.13), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.32), lineWidth: 0.6))
    }
}

struct VoiceOrb: View {
    @ObservedObject var state: Session
    @ObservedObject var voice: VoiceInput
    var compact = false
    var body: some View {
        let outerSize: CGFloat = compact ? 72 : 86
        let innerSize: CGFloat = compact ? 54 : 66
        let activeLevel = state.prefs.usesWebRTCVoiceSession ? state.webrtcLevel : voice.level
        Button { state.startVoice() } label: {
            ZStack {
                Circle()
                    .fill(state.listening ? Color.accentBlue.opacity(0.16) : Color.graphite.opacity(0.65))
                    .frame(width: outerSize, height: outerSize)
                    .scaleEffect(state.reduceMotion ? 1 : (1 + activeLevel * 0.14))
                    .animation(state.reduceMotion ? nil : .easeOut(duration: 0.14), value: activeLevel)
                Circle()
                    .fill(state.listening
                          ? LinearGradient(colors: [Color.accentBlue, Color.accentBlue.opacity(0.84)], startPoint: .topLeading, endPoint: .bottomTrailing)
                          : LinearGradient(colors: [Color(rgb: 0x26282E), Color(rgb: 0x15161A)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: innerSize, height: innerSize)
                    .overlay(Circle().stroke(Color.white.opacity(state.listening ? 0.28 : 0.14), lineWidth: 0.9))
                    .shadow(color: (state.listening ? Color.accentBlue : Color.black).opacity(0.24), radius: 10, y: 4)
                Image(systemName: state.listening ? "waveform" : "mic.fill")
                    .font(.system(size: compact ? 22 : 26, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: outerSize, height: outerSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.listening ? "结束持续聆听" : "开始持续聆听")
        .help("点击一次持续聆听，再点一次停止（按住快捷键可对讲）")
    }
}

struct Viewport: View {
    let cg: CGImage
    var point: UnitPoint?
    var body: some View {
        Image(decorative: cg, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .overlay {
                GeometryReader { g in
                    if let p = point {
                        Circle()
                            .fill(Color.accentBlue.opacity(0.20))
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.accentBlue, lineWidth: 1.8))
                            .overlay(Circle().fill(Color.accentBlue).frame(width: 5, height: 5))
                            .position(x: g.size.width * CGFloat(p.x) / 1000, y: g.size.height * CGFloat(p.y) / 1000)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.rule, lineWidth: 0.9))
    }
}

struct ReviewView: View {
    @ObservedObject var state: Session
    let card: ReviewCard
    var showImage = true
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: card.risk == .high ? "exclamationmark.shield.fill" : "hand.raised.fill")
                    .foregroundStyle(card.risk == .high ? Color.red : Color.orange)
                Text(card.title).font(.system(size: 14.5, weight: .semibold))
                RiskBadge(risk: card.risk)
                Spacer()
                Text(card.app).font(.caption).foregroundStyle(Color.quiet).lineLimit(1)
            }
            if showImage, let img = card.picture {
                Viewport(cg: img, point: card.point).frame(maxWidth: .infinity, maxHeight: 190)
            }
            ScrollView {
                Text(card.detail)
                    .font(.system(size: 14, weight: .medium))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 62)
            Text(card.reason)
                .font(.system(size: 12))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消任务") { state.respond(false, card: card.id) }.buttonStyle(Soft())
                Spacer()
                Button(card.localOnly ? "允许模拟操作" : "仅允许这一步") {
                    state.respond(true, card: card.id)
                }.buttonStyle(Filled(color: card.risk == .high ? .red : .accentBlue, small: true))
            }
        }.foregroundStyle(Color.ink)
    }
}

// Refer to the property wrapper explicitly. The CLI tools SDK omits the newer State macro plug-in.
typealias ViewState<Value> = SwiftUI.State<Value>
