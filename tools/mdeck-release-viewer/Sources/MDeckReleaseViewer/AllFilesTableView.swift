import SwiftUI

struct AllFilesTableView: View {
    @ObservedObject var viewModel: AppViewModel
    let snapshot: RepoSnapshot

    @State private var sortOrder: [KeyPathComparator<SortableArtifactRow>] = [
        .init(\.buildSortValue, order: .reverse),
        .init(\.kindRank, order: .forward)
    ]

    struct SortableArtifactRow: Identifiable {
        let artifact: BuildArtifact

        var id: String { artifact.id }
        var buildSortValue: Int { artifact.buildNumber ?? -1 }
        var kindRank: Int { artifact.kind.sortRank }
        var fileName: String { artifact.fileName }
        var variantSummary: String { artifact.variantSummary }
        var fileSize: Int64 { artifact.fileSize }
        var modifiedDate: Date { artifact.modifiedDate }
        var commitDisplay: String {
            if let h = artifact.linkedCommitShortHash, let s = artifact.linkedCommitSubject {
                return "\(h) · \(s)"
            }
            return artifact.linkedCommitSubject ?? "—"
        }
    }

    private var rows: [SortableArtifactRow] {
        viewModel.filteredFlatArtifacts
            .map(SortableArtifactRow.init)
            .sorted(using: sortOrder)
    }

    private var selectedArtifact: BuildArtifact? {
        guard let id = viewModel.selectedFileID else { return nil }
        return snapshot.allArtifacts.first { $0.id == id }
    }

    private var totalFilteredSize: Int64 {
        viewModel.filteredFlatArtifacts.reduce(0) { $0 + $1.fileSize }
    }

    var body: some View {
        VStack(spacing: 0) {
            topFilterBar

            Divider()

            Table(rows, selection: $viewModel.selectedFileID, sortOrder: $sortOrder) {
                TableColumn("Build", value: \.buildSortValue) { row in
                    Text(row.artifact.buildDisplayTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                }
                .width(min: 76, ideal: 92, max: 120)

                TableColumn("类型", value: \.kindRank) { row in
                    KindBadge(kind: row.artifact.kind, compact: true)
                }
                .width(min: 62, ideal: 72, max: 86)

                TableColumn("文件名", value: \.fileName) { row in
                    Text(row.artifact.fileName)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .width(min: 200, ideal: 290)

                TableColumn("变体", value: \.variantSummary) { row in
                    Text(row.artifact.variantSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .width(min: 95, ideal: 150, max: 210)

                TableColumn("大小", value: \.fileSize) { row in
                    Text(Formatters.byteCount(row.artifact.fileSize))
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                }
                .width(min: 75, ideal: 88, max: 110)

                TableColumn("修改时间", value: \.modifiedDate) { row in
                    Text(Formatters.compactTimestamp.string(from: row.artifact.modifiedDate))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 125, ideal: 135, max: 155)

                TableColumn("关联提交 / 简介", value: \.commitDisplay) { row in
                    Text(row.commitDisplay)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .width(min: 180, ideal: 260)
            }
            .contextMenu(forSelectionType: String.self) { items in
                if let firstID = items.first,
                   let artifact = snapshot.allArtifacts.first(where: { $0.id == firstID }) {
                    Button("在 Finder 中显示") {
                        viewModel.revealInFinder(artifact.url)
                    }
                    Button("跳转到 \(artifact.buildDisplayTitle) 详情") {
                        viewModel.jumpToBuild(artifact.buildGroupID)
                    }
                    Divider()
                    Button("复制完整路径") {
                        viewModel.copyToClipboard(artifact.url.path, label: "已复制文件路径")
                    }
                    Button("复制文件名") {
                        viewModel.copyToClipboard(artifact.fileName, label: "已复制文件名")
                    }
                }
            } primaryAction: { items in
                if let firstID = items.first,
                   let artifact = snapshot.allArtifacts.first(where: { $0.id == firstID }) {
                    viewModel.revealInFinder(artifact.url)
                }
            }

            Divider()

            bottomActionBar
        }
    }

    private var topFilterBar: some View {
        HStack(spacing: 12) {
            Picker("文件类型", selection: $viewModel.flatFileKindFilter) {
                ForEach(FileKindFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)

            Text("共 \(rows.count) 个文件 · 合计 \(Formatters.byteCount(totalFilteredSize))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer()

            Text("双击任意行即可在 Finder 中定位")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.background.secondary)
    }

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            if let artifact = selectedArtifact {
                KindBadge(kind: artifact.kind, compact: true)
                Text(artifact.relativePath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Spacer()

                Button {
                    viewModel.jumpToBuild(artifact.buildGroupID)
                } label: {
                    Label("查看 \(artifact.buildDisplayTitle)", systemImage: "shippingbox")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    viewModel.copyToClipboard(artifact.url.path, label: "已复制文件路径")
                } label: {
                    Label("复制路径", systemImage: "doc.on.doc")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    viewModel.revealInFinder(artifact.url)
                } label: {
                    Label("在 Finder 中显示", systemImage: "folder")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                ShareFileButton(fileURL: artifact.url)
                    .frame(width: 28, height: 22)
            } else {
                Text("选择一行以查看快捷操作")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.background.secondary)
    }
}
