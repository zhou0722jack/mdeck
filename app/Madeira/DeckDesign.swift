// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct DeckPalette {
    // Warm milky white is the default ("porcelain" key kept for saved UserDefaults compatibility); `graphite` is the original dark base the other themes build on.
    var background = Color(red: 242 / 255, green: 236 / 255, blue: 225 / 255)
    var surface = Color(red: 255 / 255, green: 253 / 255, blue: 248 / 255)
    var raised = Color(red: 233 / 255, green: 225 / 255, blue: 211 / 255)
    var line = Color(red: 66 / 255, green: 48 / 255, blue: 28 / 255).opacity(0.12)
    var text = Color(red: 34 / 255, green: 28 / 255, blue: 22 / 255)
    var muted = Color(red: 102 / 255, green: 91 / 255, blue: 79 / 255)
    var accent = Color(red: 34 / 255, green: 28 / 255, blue: 22 / 255)
    var second = Color(red: 58 / 255, green: 48 / 255, blue: 38 / 255)
    var onAccent = Color(red: 255 / 255, green: 253 / 255, blue: 248 / 255)
    var isLight = true
    var isStarry = false
    var warmShadow: Color { Color(red: 58 / 255, green: 42 / 255, blue: 24 / 255) }

    static var graphite: DeckPalette {
        var p = DeckPalette()
        p.background = Color(red: 10 / 255, green: 11 / 255, blue: 13 / 255)
        p.surface = Color(red: 18 / 255, green: 20 / 255, blue: 23 / 255)
        p.raised = Color(red: 26 / 255, green: 29 / 255, blue: 34 / 255)
        p.line = Color(red: 38 / 255, green: 42 / 255, blue: 49 / 255)
        p.text = Color(red: 242 / 255, green: 244 / 255, blue: 247 / 255)
        p.muted = Color(red: 154 / 255, green: 163 / 255, blue: 175 / 255)
        p.accent = Color(red: 26 / 255, green: 159 / 255, blue: 1)
        p.second = Color(red: 20 / 255, green: 135 / 255, blue: 219 / 255)
        p.onAccent = Color(red: 3 / 255, green: 17 / 255, blue: 31 / 255)
        p.isLight = false
        return p
    }
}

private struct DeckPaletteKey: EnvironmentKey {
    static let defaultValue = DeckPalette()
}

extension EnvironmentValues {
    var deckPalette: DeckPalette {
        get { self[DeckPaletteKey.self] }
        set { self[DeckPaletteKey.self] = newValue }
    }
}

@MainActor final class DeckAppearance: ObservableObject {
    static let shared = DeckAppearance()
    @Published var theme: String { didSet { guard !loading else { return }; ConfigPreferences.standard.set(theme, forKey: "deck.theme") } }
    @Published var animations: Bool { didSet { guard !loading else { return }; ConfigPreferences.standard.set(animations, forKey: "deck.animations") } }
    @Published var railLabels: Bool { didSet { guard !loading else { return }; ConfigPreferences.standard.set(railLabels, forKey: "deck.railLabels") } }
    @Published var scale: Double { didSet { guard !loading else { return }; ConfigPreferences.standard.set(scale, forKey: "deck.scale") } }
    @Published var rgbSpeed: Double { didSet { guard !loading else { return }; ConfigPreferences.standard.set(rgbSpeed, forKey: "deck.rgbSpeed") } }
    @Published var gradientPrimary: Color { didSet { guard !loading else { return }; Self.saveColor(gradientPrimary, key: "deck.gradientPrimary") } }
    @Published var gradientSecondary: Color { didSet { guard !loading else { return }; Self.saveColor(gradientSecondary, key: "deck.gradientSecondary") } }

    private var loading = false
    private init() {
        let defaults = ConfigPreferences.standard
        theme = defaults.string(forKey: "deck.theme") ?? "porcelain"
        animations = defaults.object(forKey: "deck.animations") as? Bool ?? true
        railLabels = defaults.object(forKey: "deck.railLabels") as? Bool ?? true
        scale = defaults.object(forKey: "deck.scale") as? Double ?? 1
        rgbSpeed = defaults.object(forKey: "deck.rgbSpeed") as? Double ?? 3
        gradientPrimary = Self.readColor(key: "deck.gradientPrimary", fallback: [0.55, 0.36, 0.96])
        gradientSecondary = Self.readColor(key: "deck.gradientSecondary", fallback: [0.13, 0.83, 0.93])
    }
    func reload() {
        loading = true; defer { loading = false }
        let defaults = ConfigPreferences.standard
        theme = defaults.string(forKey: "deck.theme") ?? "porcelain"
        animations = defaults.object(forKey: "deck.animations") as? Bool ?? true
        railLabels = defaults.object(forKey: "deck.railLabels") as? Bool ?? true
        scale = defaults.object(forKey: "deck.scale") as? Double ?? 1
        rgbSpeed = defaults.object(forKey: "deck.rgbSpeed") as? Double ?? 3
        gradientPrimary = Self.readColor(key: "deck.gradientPrimary", fallback: [0.55, 0.36, 0.96])
        gradientSecondary = Self.readColor(key: "deck.gradientSecondary", fallback: [0.13, 0.83, 0.93])
    }

    private static func readColor(key: String, fallback: [Double]) -> Color {
        let values = ConfigPreferences.standard.array(forKey: key) as? [Double] ?? fallback
        guard values.count == 3 else { return Color(red: fallback[0], green: fallback[1], blue: fallback[2]) }
        return Color(red: values[0], green: values[1], blue: values[2])
    }

    private static func saveColor(_ color: Color, key: String) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) {
            ConfigPreferences.standard.set([Double(r), Double(g), Double(b)], forKey: key)
        }
    }

    func palette(at date: Date = .now) -> DeckPalette {
        var p = DeckPalette.graphite
        switch theme {
        case "porcelain":
            p = DeckPalette()
        case "paper":
            p.background = .black; p.surface = Color(white: 0.06); p.raised = Color(white: 0.1)
            p.accent = Color(white: 0.98); p.second = Color(white: 0.85); p.onAccent = .black
        case "blue":
            p.background = Color(red: 0.02, green: 0.025, blue: 0.035)
            p.accent = Color(red: 0.075, green: 0.42, blue: 0.88)
            p.second = Color(red: 0.045, green: 0.31, blue: 0.69); p.onAccent = .white
        case "electric":
            p.background = Color(red: 0.027, green: 0.04, blue: 0.065)
            p.surface = Color(red: 0.06, green: 0.08, blue: 0.13)
            p.accent = Color(red: 0.18, green: 0.53, blue: 1)
        case "gradient":
            p.background = Color(red: 0.045, green: 0.025, blue: 0.075)
            p.surface = Color(red: 0.075, green: 0.055, blue: 0.11)
            p.accent = gradientPrimary
            p.second = gradientSecondary; p.onAccent = .white
        case "starryNight":
            p.isStarry = true
            p.background = Color(red: 0.015, green: 0.045, blue: 0.11)
            p.surface = Color(red: 0.018, green: 0.072, blue: 0.17).opacity(0.69)
            p.raised = Color(red: 0.10, green: 0.20, blue: 0.34).opacity(0.85)
            p.line = Color(red: 0.69, green: 0.89, blue: 1).opacity(0.39)
            p.text = .white
            p.muted = Color(red: 0.81, green: 0.90, blue: 1)
            p.accent = Color(red: 0.49, green: 0.87, blue: 1)
            p.second = Color(red: 0.40, green: 0.72, blue: 1)
            p.onAccent = Color(red: 0.016, green: 0.056, blue: 0.14)
        case "innerGamer":
            let hue = animations ? (date.timeIntervalSinceReferenceDate * rgbSpeed / 30).truncatingRemainder(dividingBy: 1) : 0.3
            p.accent = Color(hue: hue, saturation: 0.85, brightness: 1)
            p.second = Color(hue: (hue + 1 / 6).truncatingRemainder(dividingBy: 1), saturation: 0.8, brightness: 1)
        default: break
        }
        return p
    }
}

struct DeckThemeHost<Content: View>: View {
    @ObservedObject private var appearance = DeckAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewBuilder var content: () -> Content

    var body: some View {
        if appearance.theme == "innerGamer" {
            DeckInnerGamerThemeHost(appearance: appearance, reduced: reduced, content: content)
        } else {
            let palette = appearance.palette(at: .distantPast)
            content()
                .environment(\.deckPalette, palette)
                .tint(palette.accent)
                .toggleStyle(DeckLiquidGlassToggleStyle())
                .preferredColorScheme(palette.isLight ? .light : .dark)
                .font(.system(size: 15 * min(1.3, max(0.8, appearance.scale))))
                .transaction { if !appearance.animations || reduced { $0.disablesAnimations = true } }
        }
    }
}

private struct DeckInnerGamerThemeHost<Content: View>: View {
    @ObservedObject var appearance: DeckAppearance
    var reduced: Bool
    @ObservedObject private var session = LibraryModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @ViewBuilder var content: () -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !appearance.animations || reduced || session.current != nil || scenePhase != .active)) { context in
            let palette = appearance.palette(at: context.date)
            content()
                .environment(\.deckPalette, palette)
                .tint(palette.accent)
                .toggleStyle(DeckLiquidGlassToggleStyle())
                .preferredColorScheme(palette.isLight ? .light : .dark)
                .font(.system(size: 15 * min(1.3, max(0.8, appearance.scale))))
                .transaction { if !appearance.animations || reduced { $0.disablesAnimations = true } }
        }
    }
}

enum DeckDestination: String, CaseIterable, Identifiable {
    case steam, library, stores, desktop, components, apps, settings, updates, diagnostics
    static let allCases: [DeckDestination] = [.steam, .library, .stores, .desktop, .components, .apps, .settings, .updates]
    /// The five tiles of the left Dock; the other routes live under one of them.
    static let dockCases: [DeckDestination] = [.steam, .library, .desktop, .components, .settings]
    var id: String { rawValue }
    var dockOwner: DeckDestination {
        switch self {
        case .stores: return .library
        case .apps: return .desktop
        case .updates, .diagnostics: return .settings
        default: return self
        }
    }
    static func dockIndex(of destination: DeckDestination) -> Int {
        dockCases.firstIndex(of: destination.dockOwner) ?? 0
    }
    var title: String {
        switch self {
        case .steam: return L("Steam")
        case .library: return L("Library")
        case .stores: return L("Stores")
        case .desktop: return L("Desktop")
        case .components: return L("Components")
        case .apps: return L("Apps")
        case .settings: return L("Settings")
        case .updates: return L("Updates")
        case .diagnostics: return L("Diagnostics")
        }
    }
    var icon: String {
        switch self {
        case .steam: return "gamecontroller"
        case .library: return "rectangle.stack"
        case .stores: return "bag"
        case .desktop: return "desktopcomputer"
        case .components: return "square.3.layers.3d"
        case .apps: return "square.grid.2x2"
        case .settings: return "slider.horizontal.3"
        case .updates: return "arrow.down.app"
        case .diagnostics: return "waveform.path.ecg"
        }
    }
}

struct DeckNavigation: View {
    @Binding var selection: DeckDestination
    var horizontal: Bool
    var downloadCount: Int = 0
    var compact: Bool = false
    var onSelect: ((DeckDestination) -> Void)? = nil
    @Environment(\.deckPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var appearance = DeckAppearance.shared
    @Namespace private var highlight

    @State private var dockFrames: [DeckDestination: CGRect] = [:]

    private var motion: Animation? {
        reduced || !appearance.animations ? nil : .spring(duration: 0.42, bounce: 0.14)
    }

    var body: some View {
        let itemsView = ForEach(DeckDestination.dockCases) { destination in
            let active = selection.dockOwner == destination
            let radius: CGFloat = horizontal ? 14 : 18
            let tileContent = VStack(spacing: compact || horizontal ? 5 : 10) {
                Image(systemName: destination.icon)
                    .font(.system(size: horizontal ? 20 : compact ? 21 : 25, weight: .medium))
                if horizontal || appearance.railLabels {
                    Text(destination.title)
                        .font(.system(size: horizontal ? 11 : compact ? 12 : 14.5, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(active ? palette.onAccent : (palette.isLight ? Color(red: 86 / 255, green: 75 / 255, blue: 62 / 255) : palette.muted))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if destination == .library {
                    DeckNavigationDownloadBadge(active: active, compact: compact || horizontal, fallbackCount: downloadCount)
                }
            }
            Button { choose(destination) } label: {
                if #available(iOS 26.0, *), !reduceTransparency {
                    tileContent
                        .glassEffect(active ? .regular.tint(palette.accent).interactive() : .regular.interactive(),
                                     in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                        .glassEffectID(destination, in: highlight)
                        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                } else {
                    tileContent
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: radius, style: .continuous)
                                    .fill(LinearGradient(colors: [palette.second, palette.accent], startPoint: .top, endPoint: .bottom))
                                    .shadow(color: (palette.isLight ? palette.warmShadow : palette.accent).opacity(palette.isLight ? 0.20 : 0.28), radius: 8, y: 3)
                                    .matchedGeometryEffect(id: "deck-navigation", in: highlight)
                            } else if palette.isLight {
                                RoundedRectangle(cornerRadius: radius, style: .continuous)
                                    .fill(palette.surface)
                                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
                            } else {
                                RoundedRectangle(cornerRadius: radius, style: .continuous)
                                    .fill(palette.surface.opacity(0.65))
                                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                }
            }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck-nav")) } action: {
                if dockFrames[destination] != $0 { dockFrames[destination] = $0 }
            }
            .accessibilityLabel(destination.title)
            .accessibilityAddTraits(active ? .isSelected : [])
        }
        let tileStack = Group {
            if horizontal {
                HStack(spacing: 8) { itemsView }
            } else {
                VStack(spacing: compact ? 8 : 12) { itemsView }
            }
        }
        return Group {
            if horizontal {
                Group {
                    if #available(iOS 26.0, *), !reduceTransparency {
                        GlassEffectContainer(spacing: 8) { tileStack }
                    } else {
                        tileStack
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity)
                .frame(height: 76)
            } else {
                Group {
                    if #available(iOS 26.0, *), !reduceTransparency {
                        GlassEffectContainer(spacing: compact ? 8 : 12) { tileStack }
                    } else {
                        tileStack
                    }
                }
                .padding(compact ? 8 : 12)
                .frame(width: compact ? 88 : (appearance.railLabels ? 184 : 84))
                .frame(maxHeight: .infinity)
            }
        }
        .background {
            if palette.isStarry {
                DeckNightRail().padding(horizontal ? 3 : 5)
            }
        }
        .coordinateSpace(name: "deck-nav")
        .simultaneousGesture(
            DragGesture(minimumDistance: 10, coordinateSpace: .named("deck-nav"))
                .onChanged { drag in
                    guard let next = nearestDestination(to: drag.location), next != selection.dockOwner else { return }
                    choose(next)
                }
        )
        .overlay(alignment: horizontal ? .top : .trailing) {
            Rectangle()
                .fill(palette.isStarry ? Color.clear : palette.line)
                .frame(width: horizontal ? nil : 1, height: horizontal ? 1 : nil)
                .ignoresSafeArea(edges: horizontal ? .horizontal : .vertical)
        }
    }

    private func nearestDestination(to point: CGPoint) -> DeckDestination? {
        if let hit = dockFrames.first(where: { $0.value.contains(point) })?.key { return hit }
        return dockFrames.min { a, b in
            let da = horizontal ? abs(a.value.midX - point.x) : abs(a.value.midY - point.y)
            let db = horizontal ? abs(b.value.midX - point.x) : abs(b.value.midY - point.y)
            return da < db
        }?.key
    }

    private func choose(_ destination: DeckDestination) {
        if let onSelect { onSelect(destination) } else { withAnimation(motion) { selection = destination } }
    }
}

/// Crisp vector Steam crank-gear glyph matching the HTML prototype's Steam mark.
struct DeckSteamMarkGlyph: View {
    var color: Color = .white
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height) / 24
            let ox = (size.width - 24 * s) * 0.5
            let oy = (size.height - 24 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            let lw = max(1.4, 1.9 * s)
            let strokeStyle = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)

            let outer = Path(ellipseIn: CGRect(x: ox + 2.6 * s, y: oy + 2.6 * s, width: 18.8 * s, height: 18.8 * s))
            context.stroke(outer, with: .color(color), style: strokeStyle)

            let topRing = Path(ellipseIn: CGRect(x: ox + 11.8 * s, y: oy + 5.4 * s, width: 6.8 * s, height: 6.8 * s))
            context.stroke(topRing, with: .color(color), style: strokeStyle)

            let topDot = Path(ellipseIn: CGRect(x: ox + 14.0 * s, y: oy + 7.6 * s, width: 2.4 * s, height: 2.4 * s))
            context.fill(topDot, with: .color(color))

            let lowRing = Path(ellipseIn: CGRect(x: ox + 6.0 * s, y: oy + 13.0 * s, width: 5.2 * s, height: 5.2 * s))
            context.stroke(lowRing, with: .color(color), style: strokeStyle)

            var rod = Path()
            rod.move(to: pt(12.3, 10.6))
            rod.addLine(to: pt(9.9, 13.4))
            rod.move(to: pt(4.0, 13.6))
            rod.addLine(to: pt(7.0, 15.0))
            context.stroke(rod, with: .color(color), style: strokeStyle)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// Top global chrome matching `mdeck-library.html`: M. mdeck brand mark on left.
struct DeckTopBar: View {
    var onBrandTap: () -> Void
    @Environment(\.deckPalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onBrandTap) {
                HStack(spacing: 9) {
                    Text("M.")
                        .font(.system(size: 10.5, weight: .heavy))
                        .foregroundStyle(palette.onAccent)
                        .frame(width: 22, height: 22)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Text("mdeck")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(palette.text)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)
            if palette.isStarry {
                Label("Starry Night", systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 1, green: 0.91, blue: 0.63))
                    .shadow(color: .black.opacity(0.65), radius: 3)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

struct DeckMark: View {
    @Environment(\.deckPalette) private var palette
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Circle().stroke(palette.text, lineWidth: geometry.size.width * 0.14)
                Rectangle().fill(palette.background).frame(width: geometry.size.width * 0.09).rotationEffect(.degrees(8))
                Circle().fill(palette.accent).padding(geometry.size.width * 0.26)
            }.padding(geometry.size.width * 0.08)
        }.accessibilityHidden(true)
    }
}

struct DeckButtonStyle: PrimitiveButtonStyle {
    var primary = false
    var steamAccent = false
    @Environment(\.deckPalette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *) {
            let sky = steamAccent && palette.isLight
            let accent = sky ? Color(red: 22 / 255, green: 135 / 255, blue: 217 / 255) : palette.accent
            if primary {
                Button(configuration)
                    .font(.system(size: 15, weight: .semibold))
                    .controlSize(.large)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .tint(accent)
            } else {
                Button(configuration)
                    .font(.system(size: 14, weight: .semibold))
                    .controlSize(.large)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        } else {
            Button(configuration)
                .buttonStyle(LegacyStyle(primary: primary, steamAccent: steamAccent))
        }
    }

    private struct LegacyStyle: ButtonStyle {
        var primary = false
        var steamAccent = false
        @Environment(\.deckPalette) private var palette
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduced
        @State private var hovered = false

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            let sky = steamAccent && palette.isLight
            let creamTop = Color(red: 237 / 255, green: 230 / 255, blue: 216 / 255)
            let creamBottom = Color(red: 245 / 255, green: 239 / 255, blue: 228 / 255)
            let pressTint = sky ? Color(red: 22 / 255, green: 135 / 255, blue: 217 / 255) : palette.accent
            configuration.label
                .font(.system(size: primary ? 15 : 14, weight: .semibold))
                .padding(.horizontal, primary ? 20 : 15).frame(minHeight: primary ? 48 : 44)
                .foregroundStyle(primary ? (sky ? Color.white : palette.onAccent) : palette.text)
                .background {
                    if primary {
                        shape.fill(sky
                                   ? LinearGradient(colors: [Color(red: 22 / 255, green: 135 / 255, blue: 217 / 255),
                                                             Color(red: 29 / 255, green: 87 / 255, blue: 194 / 255)],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing)
                                   : LinearGradient(colors: [palette.second, palette.accent], startPoint: .top, endPoint: .bottom))
                            .shadow(color: pressTint.opacity(hovered ? 0.30 : 0.16), radius: hovered ? 12 : 7, y: hovered ? 4 : 2)
                    } else if palette.isLight {
                        shape.fill(configuration.isPressed
                                   ? AnyShapeStyle(palette.raised)
                                   : AnyShapeStyle(LinearGradient(colors: [creamTop, creamBottom], startPoint: .top, endPoint: .bottom)))
                            .shadow(color: palette.warmShadow.opacity(0.08), radius: 5, y: 2)
                    } else {
                        shape.fill(configuration.isPressed ? palette.raised : palette.raised.opacity(0.85))
                    }
                }
                .overlay(shape.stroke(primary ? Color.clear : palette.line, lineWidth: 1))
                .scaleEffect(reduced || !DeckAppearance.shared.animations ? 1 : configuration.isPressed ? 0.96 : hovered ? 1.015 : 1)
                .opacity(enabled ? 1 : 0.42)
                .onHover { hovered = $0 }
                .animation(reduced || !DeckAppearance.shared.animations ? nil : .spring(duration: 0.28, bounce: 0.12), value: configuration.isPressed)
                .animation(reduced || !DeckAppearance.shared.animations ? nil : .easeOut(duration: 0.3), value: hovered)
        }
    }
}

struct DeckIconButton: View {
    let title: String
    let symbol: String
    var action: () -> Void
    @Environment(\.deckPalette) private var palette
    var body: some View {
        if #available(iOS 26.0, *) {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(title)
        } else {
            Button(action: action) {
                Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                    .frame(width: 42, height: 42).contentShape(RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).foregroundStyle(palette.muted).accessibilityLabel(title)
        }
    }
}

struct DeckPageHeading<Trailing: View>: View {
    var title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.deckPalette) private var palette
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 25, weight: .bold)).foregroundStyle(palette.text)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(palette.muted) }
            Spacer(minLength: 2)
            trailing()
        }.padding(.horizontal, 20).padding(.vertical, 10)
    }
}

struct DeckFormSkin: ViewModifier {
    var overDeck = false
    @Environment(\.deckPalette) private var palette
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                if palette.isStarry {
                    if !overDeck { DeckNightSky(still: true).ignoresSafeArea(.container) }
                } else {
                    palette.background.ignoresSafeArea(.container)
                }
            }
            .tint(palette.accent)
            .toggleStyle(DeckLiquidGlassToggleStyle())
    }
}

struct DeckSettingsRoute: Identifiable {
    let page: SettingsPages.Page
    var id: SettingsPages.Page { page }
}

enum DeckSetupTab: String, CaseIterable, Identifiable {
    case overview, controller, launcher, storage, diagnostics
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return L("Overview")
        case .controller: return L("Controller")
        case .launcher: return L("Launcher")
        case .storage: return L("Storage")
        case .diagnostics: return L("Diagnostics")
        }
    }
}

private struct DeckSetupTabsVerticalKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var deckSetupTabsVertical: Bool {
        get { self[DeckSetupTabsVerticalKey.self] }
        set { self[DeckSetupTabsVerticalKey.self] = newValue }
    }
}

struct DeckSetupTabs: View {
    @Binding var selected: DeckSetupTab
    @Environment(\.deckPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.deckSetupTabsVertical) private var vertical
    @Namespace private var indicator
    @State private var tabFrames: [DeckSetupTab: CGRect] = [:]
    var body: some View {
        if vertical {
            let rows = VStack(spacing: 4) {
                ForEach(DeckSetupTab.allCases) { tab in
                    let isOn = selected == tab
                    Button {
                        withAnimation(reduced ? nil : .spring(duration: 0.34, bounce: 0.12)) { selected = tab }
                    } label: {
                        let label = HStack {
                            Text(tab.title)
                                .font(.system(size: 13.5, weight: isOn ? .semibold : .medium))
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .foregroundStyle(isOn ? palette.onAccent : palette.muted)
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        if #available(iOS 26.0, *), !reduceTransparency {
                            if isOn {
                                label
                                    .glassEffect(.regular.tint(palette.accent).interactive(),
                                                 in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .glassEffectID("setup-tab-v", in: indicator)
                            } else {
                                label
                            }
                        } else {
                            label
                                .background {
                                    if isOn {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(LinearGradient(colors: [palette.second, palette.accent], startPoint: .top, endPoint: .bottom))
                                            .shadow(color: (palette.isLight ? palette.warmShadow : palette.accent).opacity(0.20), radius: 8, y: 4)
                                            .matchedGeometryEffect(id: "setup-tab-v", in: indicator)
                                    }
                                }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck-setup-tabs-v")) } action: {
                        if tabFrames[tab] != $0 { tabFrames[tab] = $0 }
                    }
                }
            }
            Group {
                if #available(iOS 26.0, *), !reduceTransparency {
                    GlassEffectContainer(spacing: 4) { rows }
                } else {
                    rows
                }
            }
            .padding(8)
            .coordinateSpace(name: "deck-setup-tabs-v")
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named("deck-setup-tabs-v"))
                    .onChanged { drag in
                        guard let next = tabFrames.min(by: { abs($0.value.midY - drag.location.y) < abs($1.value.midY - drag.location.y) })?.key,
                              next != selected else { return }
                        withAnimation(reduced ? nil : .spring(duration: 0.28, bounce: 0.12)) { selected = next }
                    }
            )
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(palette.surface)
                    .shadow(color: palette.isLight ? palette.warmShadow.opacity(0.08) : .clear, radius: 12, y: 5)
            }
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.line, lineWidth: 1))
        } else {
            let strip = HStack(spacing: 4) {
                ForEach(DeckSetupTab.allCases) { tab in
                    let isOn = selected == tab
                    Button {
                        withAnimation(reduced ? nil : .spring(duration: 0.34, bounce: 0.12)) { selected = tab }
                    } label: {
                        let label = Text(tab.title).font(.system(size: 12.5, weight: isOn ? .semibold : .medium))
                            .padding(.horizontal, 15).padding(.vertical, 10)
                            .foregroundStyle(isOn ? palette.text : palette.muted)
                        if #available(iOS 26.0, *), !reduceTransparency {
                            if isOn {
                                label
                                    .glassEffect(.regular.interactive(), in: Capsule())
                                    .glassEffectID("setup-tab", in: indicator)
                            } else {
                                label
                            }
                        } else {
                            label
                                .background {
                                    if isOn {
                                        Color.clear
                                            .modifier(DeckLiquidGlassPill())
                                            .matchedGeometryEffect(id: "setup-tab", in: indicator)
                                    }
                                }
                        }
                    }.buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : [])
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck-setup-tabs")) } action: {
                        if tabFrames[tab] != $0 { tabFrames[tab] = $0 }
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if #available(iOS 26.0, *), !reduceTransparency {
                        GlassEffectContainer(spacing: 4) { strip }
                    } else {
                        strip
                    }
                }
                .padding(4)
                .coordinateSpace(name: "deck-setup-tabs")
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8, coordinateSpace: .named("deck-setup-tabs"))
                        .onChanged { drag in
                            guard let next = tabFrames.min(by: { abs($0.value.midX - drag.location.x) < abs($1.value.midX - drag.location.x) })?.key,
                                  next != selected else { return }
                            withAnimation(reduced ? nil : .spring(duration: 0.28, bounce: 0.12)) { selected = next }
                        }
                )
            }
            .background(palette.raised, in: Capsule())
            .overlay(Capsule().stroke(palette.line, lineWidth: 1))
            .clipShape(Capsule())
        }
    }
}

struct DeckPendingFeatureButton: View {
    var title: String
    var symbol: String
    @State private var notice = false
    var body: some View {
        Button { notice = true } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Text("Not connected").font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert(title, isPresented: $notice) { Button("OK", role: .cancel) {} } message: {
            Text("This control is retained. Its mdeck integration is not implemented yet.")
        }
    }
}

struct DeckSettingsTiles: View {
    let pages: [SettingsPages.Page]
    var focused: SettingsPages.Page? = nil
    var select: (SettingsPages.Page) -> Void
    @Environment(\.deckPalette) private var palette
    var body: some View {
        VStack(spacing: 0) {
            ForEach(pages.filter(\.shown), id: \.self) { page in
                Button { select(page) } label: {
                    HStack(spacing: 13) {
                        Image(systemName: page.symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(palette.text)
                            .frame(width: 32, height: 32)
                            .background(palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Text(page.title).foregroundStyle(palette.text).font(.system(size: 14, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                    }.padding(.horizontal, 16).padding(.vertical, 13).frame(minHeight: 58).contentShape(Rectangle())
                        .background(focused == page ? palette.accent.opacity(0.10) : .clear)
                }.buttonStyle(.plain)
                if page != pages.filter(\.shown).last { Divider().overlay(palette.line).padding(.leading, 61) }
            }
        }
        .background(palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.surface)
                .shadow(color: palette.isLight ? palette.warmShadow.opacity(0.09) : .clear, radius: 8, y: 4)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(
                LinearGradient(
                    colors: palette.isLight ? [Color.white.opacity(0.95), palette.line] : [palette.line, palette.line],
                    startPoint: .top, endPoint: .bottom
                ),
                lineWidth: 1
            )
        )
    }
}

struct DeckAppearanceControls: View {
    @ObservedObject private var appearance = DeckAppearance.shared
    var body: some View {
        Section("Appearance") {
            Picker("Theme", selection: $appearance.theme) {
                Text("Porcelain").tag("porcelain")
                Text("Graphite").tag("graphite")
                Text("Paper").tag("paper")
                Text("Blue").tag("blue")
                Text("Electric").tag("electric")
                Text("Gradient").tag("gradient")
                Text("Inner Gamer").tag("innerGamer")
                Text("Starry Night").tag("starryNight")
            }
            Toggle("Animations", isOn: $appearance.animations)
            if appearance.theme == "starryNight" {
                DeckNightControls()
            }
            Toggle("Sidebar labels", isOn: $appearance.railLabels)
            LabeledContent("Interface scale") { DeckLiquidGlassSlider(value: $appearance.scale, in: 0.8...1.3, step: 0.05) }
            if appearance.theme == "innerGamer" { LabeledContent("RGB speed") { DeckLiquidGlassSlider(value: $appearance.rgbSpeed, in: 1...10, step: 1) } }
            if appearance.theme == "gradient" {
                ColorPicker("Primary color", selection: $appearance.gradientPrimary, supportsOpacity: false)
                ColorPicker("Secondary color", selection: $appearance.gradientSecondary, supportsOpacity: false)
            }
        }
    }
}

/// Apple Liquid Glass capsule pill highlight used behind active tab selectors.
private struct DeckNavigationDownloadBadge: View {
    var active: Bool
    var compact: Bool
    var fallbackCount: Int
    @Environment(\.deckPalette) private var palette
    @ObservedObject private var steam = SteamOwnedLibrary.shared

    var body: some View {
        let count = max(fallbackCount, steam.downloads.count)
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(active ? Color.white : palette.onAccent)
                .padding(.horizontal, 6).frame(minWidth: 22, minHeight: 22)
                .background(active ? Color.white.opacity(0.24) : palette.accent, in: Capsule())
                .padding(compact ? 6 : 10)
                .accessibilityHidden(true)
        }
    }
}

struct DeckLiquidGlassPill: ViewModifier {
    @Environment(\.deckPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            let fill = palette.isLight ? palette.surface : palette.accent.opacity(0.24)
            let stroke = reduceTransparency ? palette.line : Color.white.opacity(palette.isLight ? 0.82 : 0.22)
            content
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(stroke, lineWidth: 1))
        }
    }
}

/// Apple iOS 26 Liquid Glass slider with an elongated pill thumb that morphs into a clear refractive lens while dragging.
struct DeckLiquidGlassSlider<V: BinaryFloatingPoint>: View {
    @Binding var value: V
    let range: ClosedRange<V>
    var step: V? = nil
    var onEditingChanged: ((Bool) -> Void)? = nil

    @Environment(\.deckPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var appearance = DeckAppearance.shared
    @State private var dragging = false
    @State private var velocityStretch: CGFloat = 0
    @State private var lastDragX: CGFloat? = nil

    init(value: Binding<V>, in range: ClosedRange<V>, step: V? = nil, onEditingChanged: ((Bool) -> Void)? = nil) {
        self._value = value
        self.range = range
        self.step = step
        self.onEditingChanged = onEditingChanged
    }

    private var span: Double { max(0.0001, Double(range.upperBound - range.lowerBound)) }
    private var fraction: Double { min(1, max(0, (Double(value) - Double(range.lowerBound)) / span)) }

    private func applyFraction(_ nextFraction: Double) {
        var raw = Double(range.lowerBound) + min(1, max(0, nextFraction)) * span
        if let step, Double(step) > 0 {
            let s = Double(step)
            raw = (raw / s).rounded() * s
        }
        value = V(min(Double(range.upperBound), max(Double(range.lowerBound), raw)))
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            let doubleBinding = Binding<Double>(
                get: { Double(value) },
                set: { value = V($0) }
            )
            let doubleRange = Double(range.lowerBound)...Double(range.upperBound)
            Group {
                if let step, Double(step) > 0 {
                    Slider(value: doubleBinding, in: doubleRange, step: Double(step)) { editing in
                        onEditingChanged?(editing)
                    }
                } else {
                    Slider(value: doubleBinding, in: doubleRange) { editing in
                        onEditingChanged?(editing)
                    }
                }
            }
            .frame(minWidth: 110)
        } else {
        let motionEnabled = appearance.animations && !reduceMotion
        GeometryReader { geometry in
            let thumbW: CGFloat = 38
            let thumbH: CGFloat = 23
            let usable = max(1, geometry.size.width - thumbW)
            let centerX = thumbW / 2 + CGFloat(fraction) * usable
            let fillW = min(geometry.size.width, max(8, centerX + (dragging ? 4 : 0)))
            let trackH: CGFloat = dragging && motionEnabled ? 9 : 7
            let xScale = dragging && motionEnabled ? (1.24 + min(abs(velocityStretch), 0.14)) : 1.0
            let yScale = dragging && motionEnabled ? (1.18 - min(abs(velocityStretch) * 0.4, 0.08)) : 1.0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.isLight ? palette.raised : Color.white.opacity(0.14))
                    .frame(height: trackH)
                    .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                Capsule()
                    .fill(LinearGradient(colors: [palette.second, palette.accent], startPoint: .leading, endPoint: .trailing))
                    .frame(width: fillW, height: trackH)
                thumb
                    .frame(width: thumbW, height: thumbH)
                    .scaleEffect(x: xScale, y: yScale)
                    .shadow(color: (palette.isLight ? palette.warmShadow : .black).opacity(dragging ? 0.30 : (palette.isLight ? 0.22 : 0.38)),
                            radius: dragging ? 12 : 6, y: dragging ? 6 : 3)
                    .position(x: centerX, y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .allowsHitTesting(isEnabled)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        if !dragging {
                            dragging = true
                            lastDragX = drag.location.x
                            onEditingChanged?(true)
                        }
                        if let prevX = lastDragX {
                            let delta = (drag.location.x - prevX) / 48
                            velocityStretch = min(0.14, max(-0.14, delta))
                        }
                        lastDragX = drag.location.x
                        applyFraction(Double(drag.location.x - thumbW / 2) / Double(usable))
                    }
                    .onEnded { drag in
                        guard isEnabled else { dragging = false; velocityStretch = 0; lastDragX = nil; return }
                        applyFraction(Double(drag.location.x - thumbW / 2) / Double(usable))
                        dragging = false
                        velocityStretch = 0
                        lastDragX = nil
                        onEditingChanged?(false)
                    }
            )
            .animation(motionEnabled ? .spring(duration: 0.28, bounce: 0.18) : nil, value: dragging)
        }
        .frame(minWidth: 110)
        .frame(height: 32)
        .opacity(isEnabled ? 1 : 0.42)
        .accessibilityElement()
        .accessibilityValue("\(Int((fraction * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            let delta = (step.map(Double.init) ?? (span / 10)) / span
            switch direction {
            case .increment: applyFraction(fraction + delta)
            case .decrement: applyFraction(fraction - delta)
            @unknown default: break
            }
        }
        }
    }

    @ViewBuilder private var thumb: some View {
        let rim = LinearGradient(
            colors: dragging
                ? [Color.white.opacity(0.98), Color(red: 140 / 255, green: 215 / 255, blue: 1).opacity(0.45), Color.white.opacity(0.85)]
                : [Color.white.opacity(0.95), Color.white.opacity(0.22), Color.white.opacity(0.48)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        if reduceTransparency {
            Capsule().fill(palette.surface).overlay(Capsule().stroke(palette.line, lineWidth: 1))
        } else if dragging {
            if #available(iOS 26.0, *) {
                Capsule()
                    .fill(Color.white.opacity(0.10))
                    .overlay(Capsule().stroke(rim, lineWidth: 1.4))
                    .glassEffect(.clear.interactive(), in: Capsule())
            } else {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule().fill(
                            LinearGradient(colors: [Color.white.opacity(0.42), .clear], startPoint: .top, endPoint: .center)
                        )
                    )
                    .overlay(Capsule().stroke(rim, lineWidth: 1.3))
            }
        } else {
            Capsule()
                .fill(palette.isLight ? Color(red: 255 / 255, green: 253 / 255, blue: 249 / 255) : Color.white.opacity(0.92))
                .overlay(
                    Capsule().fill(
                        LinearGradient(colors: [Color.white.opacity(0.70), .clear], startPoint: .top, endPoint: .center)
                    )
                )
                .overlay(Capsule().stroke(rim, lineWidth: 1.1))
        }
    }
}

/// Apple iOS 26 Liquid Glass toggle style with clear lens morphing during touch or horizontal swipe.
struct DeckLiquidGlassToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *) {
            Toggle(configuration)
                .toggleStyle(.switch)
        } else {
            ToggleRow(configuration: configuration)
        }
    }

    private struct ToggleRow: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            HStack(spacing: 12) {
                Button {
                    guard isEnabled else { return }
                    configuration.isOn.toggle()
                } label: {
                    HStack {
                        configuration.label
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                SwitchPill(isOn: configuration.$isOn)
            }
            .contentShape(Rectangle())
        }
    }

    private struct SwitchPill: View {
        @Binding var isOn: Bool
        @Environment(\.deckPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ObservedObject private var appearance = DeckAppearance.shared
        @State private var pressing = false
        @State private var dragDeltaX: CGFloat = 0

        var body: some View {
            let motionEnabled = appearance.animations && !reduceMotion
            let trackOff = palette.isLight ? Color(red: 214 / 255, green: 203 / 255, blue: 184 / 255) : Color.white.opacity(0.20)
            let trackOn = Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255)
            let xOffset: CGFloat = pressing ? min(11, max(-11, (isOn ? 11 : -11) + dragDeltaX)) : (isOn ? 11 : -11)
            let liveOn: Bool = pressing ? (xOffset >= 0) : isOn

            ZStack {
                Capsule()
                    .fill(liveOn ? trackOn : trackOff)
                    .overlay(Capsule().stroke(liveOn ? Color.clear : palette.line, lineWidth: 1))
                    .shadow(color: (palette.isLight ? palette.warmShadow : .black).opacity(0.12), radius: 2, y: 1)
                knob
                    .frame(width: 32, height: 24)
                    .scaleEffect(x: pressing && motionEnabled ? 1.24 : 1.0, y: pressing && motionEnabled ? 1.16 : 1.0)
                    .shadow(color: (palette.isLight ? palette.warmShadow : .black).opacity(pressing ? 0.28 : 0.20),
                            radius: pressing ? 8 : 4, y: pressing ? 4 : 2)
                    .offset(x: xOffset)
            }
            .frame(width: 56, height: 30)
            .opacity(isEnabled ? 1 : 0.42)
            .animation(motionEnabled && !pressing ? .spring(duration: 0.28, bounce: 0.16) : nil, value: isOn)
            .animation(motionEnabled ? .easeOut(duration: 0.16) : nil, value: liveOn)
            .animation(motionEnabled ? .spring(duration: 0.22, bounce: 0.16) : nil, value: pressing)
            .allowsHitTesting(isEnabled)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        if !pressing { pressing = true }
                        dragDeltaX = value.translation.width
                    }
                    .onEnded { value in
                        guard isEnabled else { pressing = false; dragDeltaX = 0; return }
                        let finalOffset = min(11, max(-11, (isOn ? 11 : -11) + value.translation.width))
                        if abs(value.translation.width) >= 6 {
                            isOn = finalOffset >= 0
                        } else {
                            isOn.toggle()
                        }
                        pressing = false
                        dragDeltaX = 0
                    }
            )
            .accessibilityAction { isOn.toggle() }
        }

        @ViewBuilder private var knob: some View {
            let rim = LinearGradient(
                colors: pressing
                    ? [Color.white.opacity(0.98), Color(red: 140 / 255, green: 215 / 255, blue: 1).opacity(0.42), Color.white.opacity(0.84)]
                    : [Color.white.opacity(0.95), Color.white.opacity(0.24), Color.white.opacity(0.45)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            if reduceTransparency {
                Capsule().fill(palette.surface).overlay(Capsule().stroke(palette.line, lineWidth: 1))
            } else if pressing {
                if #available(iOS 26.0, *) {
                    Capsule()
                        .fill(Color.white.opacity(0.12))
                        .overlay(Capsule().stroke(rim, lineWidth: 1.4))
                        .glassEffect(.clear.interactive(), in: Capsule())
                } else {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Capsule().fill(
                                LinearGradient(colors: [Color.white.opacity(0.40), .clear], startPoint: .top, endPoint: .center)
                            )
                        )
                        .overlay(Capsule().stroke(rim, lineWidth: 1.3))
                }
            } else {
                Capsule()
                    .fill(Color(red: 255 / 255, green: 253 / 255, blue: 249 / 255))
                    .overlay(
                        Capsule().fill(
                            LinearGradient(colors: [Color.white.opacity(0.75), .clear], startPoint: .top, endPoint: .center)
                        )
                    )
                    .overlay(Capsule().stroke(rim, lineWidth: 1.0))
            }
        }
    }
}
