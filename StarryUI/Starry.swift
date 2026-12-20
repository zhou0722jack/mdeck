import SwiftUI
import CoreMotion

@main
struct Starry: App {
    var body: some Scene {
        WindowGroup {
            Stage()
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}

extension Color {
    static let ink = Color(red: 0.014, green: 0.049, blue: 0.125)
    static let ice = Color(red: 0.47, green: 0.91, blue: 1)
    static let sun = Color(red: 1, green: 0.875, blue: 0.49)
}

@MainActor
final class Tilt: ObservableObject {
    private let sensor = CMMotionManager()
    private var anchor: CMQuaternion?
    @Published private(set) var shift = CGSize.zero

    func configure(_ enabled: Bool) {
        sensor.stopDeviceMotionUpdates()
        anchor = nil
        shift = .zero
        guard enabled, sensor.isDeviceMotionAvailable else { return }
        sensor.deviceMotionUpdateInterval = 1.0 / 30
        sensor.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            guard let sample, let self, self.sensor.isDeviceMotionActive else { return }
            let q = sample.attitude.quaternion
            guard let a = self.anchor else { self.anchor = q; return }
            // Relative rotation about the screen axes avoids a jump at startup.
            let dx = a.w*q.y - a.y*q.w - a.z*q.x + a.x*q.z
            let dy = a.w*q.x - a.x*q.w - a.y*q.z + a.z*q.y
            var x = dx, y = dy
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            switch scene?.interfaceOrientation {
            case .landscapeLeft: (x,y) = (-dy,dx)
            case .landscapeRight: (x,y) = (dy,-dx)
            case .portraitUpsideDown: (x,y) = (-dx,-dy)
            default: break
            }
            let old = self.shift
            self.shift = CGSize(width: old.width * 0.8 + max(-1,min(1,x*5)) * 0.2,
                                height: old.height * 0.8 + max(-1,min(1,y*5)) * 0.2)
        }
    }
}

struct Stage: View {
    @StateObject private var motion = Tilt()
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduce
    @AppStorage("motion") private var sense = true
    @AppStorage("shine") private var shine = true
    @AppStorage("depth") private var depth = 0.65
    @State private var gallery = false
    @State private var page = Page.home
    @State private var drag = CGSize.zero
    @State private var visible = false
    @State private var sweep = false
    private var sensing: Bool { sense && !reduce && phase == .active }
    private var spring: Animation { .spring(response: 0.48, dampingFraction: 0.78) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            let landscape = width > height
            let pad = min(width, height) > 540
            let maxW = min(width - (pad ? 72 : 26), 1150)
            let maxH = min(height - (pad ? 72 : 32), 940)
            let artW = min(maxW, maxH * 1.263)
            let w = max(1, gallery ? artW : maxW)
            let h = max(1, gallery ? artW / 1.263 : maxH)
            let x = reduce ? 0 : max(-1, min(1, motion.shift.width + drag.width / 110))
            let y = reduce ? 0 : max(-1, min(1, motion.shift.height + drag.height / 110))
            ZStack {
                backdrop
                panel(w, h, pad, landscape, x, y)
                    .scaleEffect(visible ? 1 : 0.84)
                    .opacity(visible ? 1 : 0)
                    .rotation3DEffect(.degrees(-y * depth * 13), axis: (1,0,0), perspective: 0.45)
                    .rotation3DEffect(.degrees(x * depth * 13), axis: (0,1,0), perspective: 0.45)
                    .shadow(color: .black.opacity(0.65), radius: 22, x: -x * 12, y: 14 - y * 10)
                    .simultaneousGesture(tiltGesture(allowVertical: gallery))
                if gallery && height - h > 100 {
                    Text("拖动倾斜  ·  轻点画作返回")
                        .font(.footnote).tracking(1).foregroundStyle(.white.opacity(0.82))
                        .offset(y: h / 2 + 36).allowsHitTesting(false)
                }
            }
            .frame(width: width, height: height)
        }
        .background(Color.ink.ignoresSafeArea())
        .onChange(of: sensing, initial: true) { _, new in motion.configure(new) }
        .onDisappear { motion.configure(false) }
        .onAppear {
            withAnimation(reduce ? nil : spring) { visible = true }
            illuminate()
        }
        .onChange(of: gallery) { _, _ in illuminate() }
    }

    private var backdrop: some View {
        GeometryReader { g in
            Image("Dusk.jpg").resizable().scaledToFill()
                .frame(width: g.size.width, height: g.size.height)
                .clipped().overlay(Color.ink.opacity(0.68))
            Canvas { ctx, size in
                for i in 1...128 {
                    let point = CGPoint(x: CGFloat((i * 713) % 1327) / 1327 * size.width,
                                        y: CGFloat((i * i * 29) % 997) / 997 * size.height)
                    let r = CGFloat(i % 4 + 1) * 0.32
                    ctx.fill(Path(ellipseIn: CGRect(x: point.x, y: point.y, width: 2*r, height: 2*r)),
                             with: .color(i % 8 == 0 ? .sun.opacity(0.7) : .white.opacity(0.32)))
                }
            }
        }.ignoresSafeArea()
    }

    private func illuminate() {
        guard !reduce else { return }
        sweep = false
        withAnimation(.easeInOut(duration: 1.5).delay(0.15)) { sweep = true }
    }

    private func tiltGesture(allowVertical: Bool) -> some Gesture {
        DragGesture(minimumDistance: 9, coordinateSpace: .global)
            .onChanged { value in
                if allowVertical || abs(value.translation.width) > abs(value.translation.height) {
                    drag = value.translation
                }
            }
            .onEnded { _ in withAnimation(spring) { drag = .zero } }
    }

    private func panel(_ w: CGFloat, _ h: CGFloat, _ pad: Bool, _ landscape: Bool,
                       _ x: CGFloat, _ y: CGFloat) -> some View {
        let rim = RoundedRectangle(cornerRadius: pad ? 30 : 24, style: .continuous)
        return ZStack {
            Image("Night.jpg").resizable().scaledToFill()
                .frame(width: w, height: h)
                .scaleEffect(gallery ? 1 : 1.045)
                .offset(x: gallery ? 0 : -x * 6, y: gallery ? 0 : -y * 6)
                .clipped().accessibilityHidden(true)
            if !gallery {
                Dashboard(page: $page, pad: pad, landscape: landscape) { showArt(true) }
                    .transition(.opacity.combined(with: .scale(scale: 0.965)))
            } else {
                Button { showArt(false) } label: {
                    Color.clear.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("返回控制中心")
            }
            if shine {
                Gloss(x: x, y: y, sweep: sweep, width: w, height: h)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: w, height: h)
        .clipShape(rim)
        .overlay(rim.strokeBorder(
            LinearGradient(colors: [.white.opacity(0.9), .ice.opacity(0.34), .white.opacity(0.2),
                                    .ice.opacity(0.89), .white.opacity(0.58)],
                           startPoint: UnitPoint(x: 0.12 + x*0.3, y: 0), endPoint: .bottomTrailing),
            lineWidth: 1.15).allowsHitTesting(false))
        .background(rim.fill(Color.blue.opacity(0.67)).offset(y: 2.5))
    }

    private func showArt(_ show: Bool) {
        withAnimation(reduce ? .linear(duration: 0.15) : spring) { gallery = show }
    }
}

struct Gloss: View {
    let x: CGFloat
    let y: CGFloat
    let sweep: Bool
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        ZStack {
            RadialGradient(colors: [.white.opacity(0.19), .cyan.opacity(0.08), .clear],
                           center: UnitPoint(x: 0.71 - x*0.69, y: 0.06 + y*0.65),
                           startRadius: 1, endRadius: width * 0.44)
            LinearGradient(colors: [.clear, .white.opacity(0.045), .white.opacity(0.24), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: width * 0.36, height: height * 2)
                .rotationEffect(.degrees(22))
                .offset(x: (sweep ? 1 : -1) * (width + height * 0.5))
        }
        .frame(width: width, height: height)
        .blendMode(.screen)
    }
}
