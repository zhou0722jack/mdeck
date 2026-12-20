import SwiftUI

struct Controls: View {
    let page: Page
    let glass: Double
    @AppStorage("motion") private var sense = true
    @AppStorage("shine") private var shine = true
    @AppStorage("depth") private var depth = 0.65
    @AppStorage("glass") private var density = 0.53
    @AppStorage("renderer") private var renderer = "DXMT"
    @AppStorage("fps") private var fps = "60 FPS"
    @AppStorage("resolution") private var resolution = "1600 × 900"
    @AppStorage("sync") private var sync = true
    @AppStorage("preset") private var preset = "均衡"
    @AppStorage("scale") private var scale = 1.0
    @AppStorage("gamepad") private var gamepad = true
    @AppStorage("touch") private var touch = true
    @AppStorage("mouse") private var mouse = "触控板"
    @AppStorage("sensitivity") private var sensitivity = 0.55
    @AppStorage("volume") private var volume = 0.8
    @AppStorage("mute") private var mute = false
    @AppStorage("audio") private var audio = "立体声"
    @State private var reset = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: 248, maximum: 520), spacing: 12, alignment: .top)]
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
            switch page {
            case .home:
                graphics
                appearance
                input
                audioPane
            case .display:
                graphics
                Pane(title: "显示选项", icon: "rectangle.inset.filled", glass: glass) {
                    choice("分辨率", $resolution, ["1280 × 720", "1600 × 900", "1920 × 1080"])
                    choice("画面预设", $preset, ["流畅", "均衡", "精细"])
                    slider("渲染比例", $scale, range: 0.5...1.5)
                }
            case .input:
                input
                Pane(title: "指针", icon: "cursorarrow", glass: glass) {
                    slider("移动速度", $sensitivity)
                }
            case .sound:
                audioPane
            case .look:
                appearance
                Pane(title: "玻璃面板", icon: "square.stack.3d.up", glass: glass) {
                    slider("面板不透明度", $density, range: 0.25...0.92)
                    slider("倾斜幅度", $depth)
                    Button("恢复默认外观") { reset = true }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Color.sun)
                        .confirmationDialog("恢复默认外观？", isPresented: $reset, titleVisibility: .visible) {
                            Button("恢复默认") {
                                sense = true
                                shine = true
                                density = 0.53
                                depth = 0.65
                            }
                        }
                }
            }
        }
        .tint(Color(red: 0.16, green: 0.84, blue: 0.64))
        Text(footnote)
            .font(.footnote).foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 10))
    }

    private var footnote: String {
        if page == .look {
            return reduce ? "系统已开启「减弱动态效果」，倾斜动效已暂停。" : "左右拖动画框，或倾斜设备。轻点「赏画」隐藏控件，再轻点画作返回。"
        }
        return "界面演示 · 外观实时生效，游戏设置仅保存在本机。"
    }

    private var graphics: some View {
        Pane(title: "图形渲染", icon: "cube", glass: glass) {
            choice("渲染器", $renderer, ["DXMT", "MoltenVK", "KosmicKrisp"])
            choice("帧率上限", $fps, ["30 FPS", "60 FPS", "90 FPS", "120 FPS", "不限"])
            Toggle("垂直同步", isOn: $sync).frame(minHeight: 44)
        }
    }

    private var appearance: some View {
        Pane(title: "星月夜外观", icon: "sparkles", glass: glass) {
            Toggle("重力感应", isOn: $sense).frame(minHeight: 44).disabled(reduce)
            Toggle("镜面反光", isOn: $shine).frame(minHeight: 44)
            if page != .look {
                slider("面板不透明度", $density, range: 0.25...0.92)
            }
        }
    }

    private var input: some View {
        Pane(title: "触控与手柄", icon: "gamecontroller", glass: glass) {
            Toggle("虚拟手柄", isOn: $gamepad).frame(minHeight: 44)
            Toggle("触控输入", isOn: $touch).frame(minHeight: 44)
            choice("鼠标模式", $mouse, ["触控板", "直接触控", "相对移动"])
        }
    }

    private var audioPane: some View {
        Pane(title: "音频输出", icon: "speaker.wave.2", glass: glass) {
            choice("声道", $audio, ["立体声", "单声道", "环绕声"])
            Toggle("静音", isOn: $mute).frame(minHeight: 44)
            slider("主音量", $volume).disabled(mute).opacity(mute ? 0.45 : 1)
        }
    }

    private func choice(_ label: String, _ value: Binding<String>, _ choices: [String]) -> some View {
        Menu {
            Picker(label, selection: value) {
                ForEach(choices, id: \.self) { option in Text(option).tag(option) }
            }
        } label: {
            HStack(spacing: 5) {
                Text(label).foregroundStyle(.white)
                Spacer(minLength: 2)
                Text(value.wrappedValue).foregroundStyle(Color.ice)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    .foregroundStyle(Color.ice)
            }
            .lineLimit(1).minimumScaleFactor(0.75).frame(minHeight: 44)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func slider(_ label: String, _ value: Binding<Double>,
                        range: ClosedRange<Double> = 0...1) -> some View {
        VStack(spacing: 1) {
            HStack {
                Text(label)
                Spacer()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit().foregroundStyle(Color.ice)
            }
            Slider(value: value, in: range, step: 0.01)
                .tint(Color.ice).accessibilityLabel(label)
        }.padding(.top, 9)
    }
}
