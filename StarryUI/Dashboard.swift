import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case home = "主页", display = "画面", input = "操控", sound = "声音", look = "外观"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: "square.grid.2x2"
        case .display: "display"
        case .input: "gamecontroller"
        case .sound: "waveform"
        case .look: "paintpalette"
        }
    }
}

struct Dashboard: View {
    @Binding var page: Page
    let pad: Bool
    let landscape: Bool
    let art: () -> Void
    @AppStorage("glass") private var glass = 0.53
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Namespace private var nav
    private var sidebar: Bool { pad || landscape }

    var body: some View {
        HStack(spacing: 0) {
            if sidebar { rail }
            VStack(spacing: 0) {
                header
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: pad ? 16 : 12) {
                        if page == .home { hero }
                        Controls(page: page, glass: opaque ? 0.94 : glass)
                    }
                    .padding(.horizontal, pad ? 22 : 13)
                    .padding(.top, 3)
                    .padding(.bottom, 24)
                }
                .id(page)
                .scrollBounceBehavior(.basedOnSize)
                .transition(.opacity)
                if !sidebar {
                    HStack(spacing: 3) {
                        ForEach(Page.allCases) { tab($0, rail: false) }
                    }
                    .padding(7).background(Color.ink.opacity(0.83))
                    .overlay(alignment: .top) { Divider().overlay(Color.ice.opacity(0.35)) }
                }
            }
        }
        .background(LinearGradient(colors: [.ink.opacity(0.52), .ink.opacity(0.20), .ink.opacity(0.48)],
                                   startPoint: .top, endPoint: .bottom))
        .foregroundStyle(.white)
        .tint(.ice)
    }

    private var rail: some View {
        VStack(alignment: .leading, spacing: pad ? 10 : 2) {
            HStack(spacing: 7) {
                Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.sun)
                Text("Madeira").font(.system(size: pad ? 18 : 14, weight: .bold, design: .rounded))
            }
            .padding(.leading, 9).frame(height: pad ? 60 : 40)
            Divider().padding(.bottom, pad ? 9 : 1)
            ScrollView(showsIndicators: false) {
                VStack(spacing: pad ? 8 : 1) {
                    ForEach(Page.allCases) { tab($0, rail: true) }
                }
            }.scrollBounceBehavior(.basedOnSize)
            if pad {
                Text("UI   /   01").font(.caption2.monospaced()).tracking(2).opacity(0.65).padding(10)
            }
        }
        .padding(pad ? 13 : 7)
        .frame(width: pad ? 148 : 115)
        .background(Color.ink.opacity(opaque ? 0.97 : 0.74))
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color.ice.opacity(0.34)).frame(width: 0.7)
        }
    }

    private func tab(_ item: Page, rail: Bool) -> some View {
        let selected = item == page
        let layout = rail ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 3))
        return Button {
            withAnimation(reduce ? nil : .snappy(duration: 0.28)) { page = item }
        } label: {
            layout {
                Image(systemName: item.icon).frame(width: 22).font(.system(size: 17, weight: .medium))
                Text(item.rawValue).font(.system(size: rail ? 15 : 11, weight: .semibold))
            }
            .foregroundStyle(selected ? Color.white : Color.white.opacity(0.78))
            .padding(.leading, rail ? 12 : 0)
            .frame(maxWidth: .infinity, minHeight: pad ? 48 : 44, alignment: rail ? .leading : .center)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 13)
                        .fill(LinearGradient(colors: [.cyan.opacity(0.42), .blue.opacity(0.28)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.ice.opacity(0.55)))
                        .matchedGeometryEffect(id: "tab", in: nav)
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var header: some View {
        HStack(spacing: 10) {
            if !sidebar { Image(systemName: "sparkles").foregroundStyle(Color.sun) }
            Text(page == .home ? "控制中心" : page.rawValue + "设置")
                .font(.system(size: pad ? 23 : 19, weight: .bold))
            Spacer()
            Button(action: art) {
                Label("赏画", systemImage: "photo")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(Color.ink.opacity(0.53), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.36)))
                    .frame(minHeight: 44)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, pad ? 23 : 16)
        .frame(height: pad ? 74 : 56)
        .shadow(color: .black.opacity(0.65), radius: 4)
    }

    private var hero: some View {
        Button(action: art) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("MADEIRA    /    UI DEMO").font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(2.2).foregroundStyle(Color.sun)
                    Text("星月夜").tracking(5).font(.system(size: pad ? 36 : 29, weight: .bold, design: .serif))
                    Text("Vincent van Gogh   ·   1889").font(.caption).opacity(0.88)
                }
                .shadow(color: .black, radius: 4)
                Spacer()
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 15))
                    .frame(width: 36, height: 36).background(Color.ink.opacity(0.42), in: Circle())
            }
            .padding(.horizontal, pad ? 24 : 16)
            .frame(height: pad ? 147 : (landscape ? 102 : 123))
            .background(LinearGradient(colors: [.ink.opacity(0.67), .ink.opacity(0.04)],
                                       startPoint: .leading, endPoint: .trailing))
            .clipShape(RoundedRectangle(cornerRadius: 19))
            .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Color.white.opacity(0.43), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("全屏欣赏星月夜")
    }
}

struct Pane<Content: View>: View {
    let title: String
    let icon: String
    let glass: Double
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Label(title, systemImage: icon)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color.ice)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
            Divider().overlay(Color.ice.opacity(0.38)).padding(.bottom, 4)
            content
        }
        .font(.system(size: 15, weight: .medium))
        .shadow(color: .black.opacity(0.42), radius: 2, y: 1)
        .padding(.horizontal, 15).padding(.bottom, 9)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shape.fill(Color.ink.opacity(glass))
            shape.fill(LinearGradient(colors: [.ice.opacity(0.13), .clear, .blue.opacity(0.08)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.69), .ice.opacity(0.25), .ice.opacity(0.53)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.9)
        }
    }
}
