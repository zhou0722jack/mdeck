import AppKit
import SwiftUI

// MARK: - Flow Layout for Wrapping Pills

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
            totalWidth = max(totalWidth, currentX - spacing)
        }

        return CGSize(width: min(maxWidth, totalWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
        }
    }
}

// MARK: - Badges & Pills

struct KindBadge: View {
    let kind: ArtifactKind
    var compact: Bool = false

    private var tint: Color {
        switch kind {
        case .ipa: return .blue
        case .zip: return .orange
        case .ciZip: return .teal
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: kind.isIPA ? "app.gift.fill" : "doc.zipper")
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
            Text(kind.rawValue)
                .font(.system(size: compact ? 10 : 11, weight: .bold, design: .rounded))
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .foregroundStyle(tint)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.75))
    }
}

struct VariantPill: View {
    let tag: String
    var compact: Bool = false

    static func color(for tag: String) -> Color {
        switch tag {
        case "NewUI": return .green
        case "OldUI": return .secondary
        case "FSR": return .indigo
        case "BlockCache": return .cyan
        case "CEF4GiB": return .purple
        case "MixedCheckpoint": return .orange
        case "Steam-Startup": return .blue
        case "GitHub CI": return .teal
        case "Madeira": return .brown
        default: return .secondary
        }
    }

    var body: some View {
        let tint = Self.color(for: tag)
        Text(tag)
            .font(.system(size: compact ? 10 : 11, weight: .medium))
            .padding(.horizontal, compact ? 6 : 7)
            .padding(.vertical, compact ? 1.5 : 2.5)
            .foregroundStyle(tint)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

struct BranchBadge: View {
    let name: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .semibold))
            Text(name)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(.purple)
        .background(Color.purple.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.purple.opacity(0.28), lineWidth: 0.75))
    }
}

struct CommitHashPill: View {
    let hash: String
    var onTap: (() -> Void)? = nil

    var body: some View {
        Button {
            onTap?()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "number")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(hash)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(.quaternary.opacity(0.75), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("点击复制提交哈希")
    }
}

struct BuildChipButton: View {
    let group: BuildGroup
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.blue)
                Text(group.displayTitle)
                    .font(.system(size: 11, weight: .semibold))
                if !group.ipaFiles.isEmpty {
                    Text("\(group.ipaFiles.count) IPA")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.blue)
                }
                if !group.zipFiles.isEmpty {
                    Text("\(group.zipFiles.count) ZIP")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help("点击查看 \(group.displayTitle) 的 IPA 与 ZIP 产物")
    }
}

// MARK: - KPI Card

struct KPICard: View {
    let title: String
    let value: String
    let subtitle: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Spacer()
            }
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 0.75)
        )
    }
}

// MARK: - Native macOS Share / AirDrop Button

struct ShareFileButton: NSViewRepresentable {
    let fileURL: URL

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "共享") ?? NSImage(),
            target: context.coordinator,
            action: #selector(Coordinator.share(_:))
        )
        button.bezelStyle = .accessoryBarAction
        button.isBordered = true
        button.toolTip = "共享 / AirDrop 此文件"
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.fileURL = fileURL
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL)
    }

    final class Coordinator: NSObject {
        var fileURL: URL
        init(fileURL: URL) { self.fileURL = fileURL }

        @objc func share(_ sender: NSView) {
            let picker = NSSharingServicePicker(items: [fileURL])
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}

// MARK: - Rich Artifact File Card (IPA / ZIP)

struct ArtifactFileCard: View {
    let artifact: BuildArtifact
    @ObservedObject var viewModel: AppViewModel
    var showBuildLabel: Bool = false

    private var sha: String? {
        viewModel.sha256(for: artifact)
    }

    private var isComputingSHA: Bool {
        viewModel.computingSHA256IDs.contains(artifact.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                KindBadge(kind: artifact.kind)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(artifact.fileName)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        if showBuildLabel {
                            Text(artifact.buildDisplayTitle)
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                    }

                    HStack(spacing: 10) {
                        Label(Formatters.byteCount(artifact.fileSize), systemImage: "internaldrive")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .help(Formatters.exactBytes(artifact.fileSize))

                        Label(Formatters.fullTimestamp.string(from: artifact.modifiedDate), systemImage: "clock")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button {
                        viewModel.revealInFinder(artifact.url)
                    } label: {
                        Label("Finder", systemImage: "folder")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("在 Finder 中定位此文件")

                    Button {
                        viewModel.copyToClipboard(artifact.url.path, label: "已复制文件路径")
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("复制完整文件路径")

                    ShareFileButton(fileURL: artifact.url)
                        .frame(width: 28, height: 22)
                }
            }

            HStack(spacing: 8) {
                if !artifact.variantTags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(artifact.variantTags, id: \.self) { tag in
                            VariantPill(tag: tag, compact: true)
                        }
                    }
                }

                Spacer(minLength: 6)

                if let sha {
                    Button {
                        viewModel.copyToClipboard(sha, label: "已复制 SHA-256")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                            Text("SHA-256: \(String(sha.prefix(16)))…")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("点击复制完整 SHA-256:\n\(sha)")
                } else if isComputingSHA {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("计算 SHA-256…")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button {
                        viewModel.computeSHA256(for: artifact)
                    } label: {
                        Label("计算 SHA-256", systemImage: "number.square")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.separator.opacity(0.65), lineWidth: 0.75)
        )
        .onDrag {
            NSItemProvider(contentsOf: artifact.url) ?? NSItemProvider()
        }
        .contextMenu {
            Button("在 Finder 中显示") {
                viewModel.revealInFinder(artifact.url)
            }
            Button("复制完整路径") {
                viewModel.copyToClipboard(artifact.url.path, label: "已复制文件路径")
            }
            Button("复制文件名") {
                viewModel.copyToClipboard(artifact.fileName, label: "已复制文件名")
            }
            Divider()
            if let sha {
                Button("复制 SHA-256") {
                    viewModel.copyToClipboard(sha, label: "已复制 SHA-256")
                }
            } else {
                Button("计算 SHA-256") {
                    viewModel.computeSHA256(for: artifact)
                }
            }
        }
    }
}

// MARK: - Section Card Container

struct SectionCard<Content: View>: View {
    let title: String
    let systemImage: String
    var trailingText: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let trailingText {
                    Text(trailingText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.75)
        )
    }
}

// MARK: - Toast Overlay

struct ToastBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator.opacity(0.6), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }
}
