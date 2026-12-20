// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Shared by the launcher tab and the Appearance sheet.
struct DeckNightControls: View {
    @ConfigStorage("deck.starry.tone") private var tone = 0
    @ConfigStorage("deck.starry.speed") private var speed = 1.0
    @ConfigStorage("deck.starry.flow") private var flow = true
    @ConfigStorage("deck.starry.stars") private var stars = true
    @ConfigStorage("deck.starry.gloss") private var gloss = true
    @ConfigStorage("deck.starry.pan") private var pan = true

    var body: some View {
        Picker("Painting tone", selection: $tone) {
            Text("Original colors").tag(0)
            Text("Deep blue").tag(1)
            Text("Warm gold").tag(2)
            Text("Silver gray").tag(3)
        }
        LabeledContent("Motion speed") {
            DeckLiquidGlassSlider(value: $speed, in: 0.25...2, step: 0.05)
            Text(verbatim: String(format: "%.2f×", speed))
                .font(.caption.monospacedDigit())
        }
        Toggle("Flowing brushstrokes", isOn: $flow)
        Toggle("Twinkling stars", isOn: $stars)
        Toggle("Moving reflections", isOn: $gloss)
        Toggle("Drifting view", isOn: $pan)
    }
}

/// Only the painting subscribes to frame ticks. No timeline surrounds the library grid.
struct DeckNightSky: View {
    var still = false
    @ObservedObject private var session = LibraryModel.shared
    @ObservedObject private var appearance = DeckAppearance.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ConfigStorage("deck.starry.tone") private var tone = 0
    @ConfigStorage("deck.starry.speed") private var speed = 1.0
    @ConfigStorage("deck.starry.flow") private var flow = true
    @ConfigStorage("deck.starry.stars") private var stars = true
    @ConfigStorage("deck.starry.gloss") private var gloss = true
    @ConfigStorage("deck.starry.pan") private var pan = true
    @State private var start = Date()
    @State private var elapsed = 0.0

    private var running: Bool {
        !still && appearance.animations && !reduceMotion && phase == .active && session.current == nil
            && (flow || stars || gloss || pan)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let rate = min(2.0, max(0.25, speed))
            let active = running
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !active)) { tick in
                let seconds = elapsed + (active ? max(0, tick.date.timeIntervalSince(start)) * rate : 0)
                let time = Float(seconds.truncatingRemainder(dividingBy: 3600))
                Image("DeckStarryNight.jpg")
                    .resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .layerEffect(ShaderLibrary.deckNightSky(
                        .float2(size), .float(time), .float(Float(tone)),
                        .float(flow ? 1 : 0), .float(stars ? 1 : 0),
                        .float(gloss ? 1 : 0), .float(pan ? 1 : 0)),
                        maxSampleOffset: CGSize(width: 28, height: 28))
                    .overlay(Color(red: 0.008, green: 0.032, blue: 0.085)
                        .opacity(reduceTransparency ? 0.80 : 0.39))
            }
            .onChange(of: active) { old, _ in
                let now = Date()
                if old { elapsed += max(0, now.timeIntervalSince(start)) * rate }
                start = now
            }
            .onChange(of: rate) { old, _ in
                let now = Date()
                if active { elapsed += max(0, now.timeIntervalSince(start)) * old }
                start = now
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Leave the navigation gestures and accessibility elements on the original tiles.
struct DeckNightRail: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let tint = Color(red: 0.02, green: 0.12, blue: 0.29)
        ZStack {
            if opaque {
                shape.fill(tint)
            } else if #available(iOS 26.0, *) {
                Color.clear.glassEffect(.clear.tint(tint.opacity(0.54)), in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
                shape.fill(tint.opacity(0.44))
            }
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.77), .cyan.opacity(0.22),
                                                       .white.opacity(0.13), .white.opacity(0.55)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing),
                               lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.26), radius: 10, y: 5)
        .allowsHitTesting(false)
    }
}
