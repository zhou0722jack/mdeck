import SwiftUI

struct BuildsView: View {
    @ObservedObject var viewModel: AppViewModel
    let snapshot: RepoSnapshot

    private var groups: [BuildGroup] {
        viewModel.filteredBuildGroups
    }

    private var selectedGroup: BuildGroup? {
        if let id = viewModel.selectedBuildID,
           let group = snapshot.buildGroupsByID[id] {
            return group
        }
        return groups.first
    }

    var body: some View {
        HSplitView {
            leftListPane
                .frame(minWidth: 330, idealWidth: 400, maxWidth: 540)

            detailPane
                .frame(minWidth: 460, maxWidth: .infinity)
        }
        .onAppear {
            if viewModel.selectedBuildID == nil, let first = groups.first {
                viewModel.selectedBuildID = first.id
            }
        }
    }

    // MARK: - Left Build List Pane

    private var leftListPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Picker("筛选", selection: $viewModel.artifactFilter) {
                        ForEach(ArtifactFilterKind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 165)

                    Picker("排序", selection: $viewModel.buildSortOrder) {
                        ForEach(BuildSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 145)

                    Spacer()

                    Text("\(groups.count) 个 Build")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                if !viewModel.availableVariantTags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            variantFilterChip(title: "全部变体", tag: nil)
                            ForEach(viewModel.availableVariantTags, id: \.self) { tag in
                                variantFilterChip(title: tag, tag: tag)
                            }
                        }
                    }
                }
            }
            .padding(12)
            .background(.background.secondary)

            Divider()

            if groups.isEmpty {
                ContentUnavailableView(
                    "没有匹配的 Build 产物",
                    systemImage: "shippingbox",
                    description: Text("请清除变体筛选或调整搜索关键词")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(groups, selection: $viewModel.selectedBuildID) { group in
                    buildRow(group)
                        .tag(group.id)
                        .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
    }

    private func variantFilterChip(title: String, tag: String?) -> some View {
        let isSelected = viewModel.selectedVariantTag == tag
        return Button {
            viewModel.selectedVariantTag = isSelected && tag != nil ? nil : tag
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.14),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func buildRow(_ group: BuildGroup) -> some View {
        let commit = group.matchedCommitID.flatMap { snapshot.commitsByID[$0] }
        let previewSummary = group.extractedBuildNote ?? commit?.subject

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(group.displayTitle)
                    .font(.system(size: 14, weight: .bold))

                if group.verification?.allChecksPassed == true {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                        .help("verification.json 校验全部通过")
                }

                Text(group.directoryName)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer()

                Text(Formatters.byteCount(group.totalSize))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack(spacing: 6) {
                if !group.ipaFiles.isEmpty {
                    Text("\(group.ipaFiles.count) IPA")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                }
                if !group.zipFiles.isEmpty {
                    Text("\(group.zipFiles.count) ZIP")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }

                ForEach(group.variantTags.prefix(3), id: \.self) { tag in
                    VariantPill(tag: tag, compact: true)
                }

                Spacer()

                Text(Formatters.compactTimestamp.string(from: group.modifiedDate))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if let previewSummary {
                HStack(spacing: 5) {
                    if let shortHash = commit?.shortHash {
                        Text(shortHash)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(previewSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    // MARK: - Right Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let group = selectedGroup {
            BuildDetailView(group: group, snapshot: snapshot, viewModel: viewModel)
        } else {
            ContentUnavailableView(
                "选择一个 Build 查看 IPA 与 ZIP",
                systemImage: "shippingbox.fill"
            )
        }
    }
}

struct BuildDetailView: View {
    let group: BuildGroup
    let snapshot: RepoSnapshot
    @ObservedObject var viewModel: AppViewModel

    private var matchedCommit: GitCommit? {
        group.matchedCommitID.flatMap { snapshot.commitsByID[$0] }
    }

    private var baselineCommit: GitCommit? {
        guard let baseID = group.baselineCommitID, baseID != group.matchedCommitID else { return nil }
        return snapshot.commitsByID[baseID]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard

                artifactsSection

                linkedCommitSection

                if let verification = group.verification {
                    verificationSection(verification)
                }

                if !group.companionFiles.isEmpty {
                    companionFilesSection
                }
            }
            .padding(20)
        }
        .background(.background)
    }

    // MARK: - Header

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(group.displayTitle)
                            .font(.system(size: 22, weight: .bold))
                        if group.verification?.allChecksPassed == true {
                            Label("校验通过", systemImage: "checkmark.seal.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.13), in: Capsule())
                        }
                    }

                    Text(group.directoryURL.path)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        viewModel.openInFinder(group.directoryURL)
                    } label: {
                        Label("打开目录", systemImage: "folder.fill")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        viewModel.copyToClipboard(group.directoryURL.path, label: "已复制目录路径")
                    } label: {
                        Label("复制路径", systemImage: "doc.on.doc")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 12) {
                Label(Formatters.fullTimestamp.string(from: group.modifiedDate), systemImage: "clock")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)

                Label("\(group.ipaFiles.count) 个 IPA · \(group.zipFiles.count) 个 ZIP", systemImage: "doc.on.doc.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                Label("合计 \(Formatters.byteCount(group.totalSize))", systemImage: "internaldrive")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if !group.variantTags.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(group.variantTags, id: \.self) { tag in
                        VariantPill(tag: tag)
                    }
                }
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.75)
        )
    }

    // MARK: - Artifacts Section

    private var artifactsSection: some View {
        SectionCard(
            title: "IPA 与 ZIP 产物文件",
            systemImage: "app.gift.fill",
            trailingText: "支持直接拖拽文件到 Finder / AirDrop / 安装工具"
        ) {
            VStack(spacing: 8) {
                ForEach(group.artifacts) { artifact in
                    ArtifactFileCard(artifact: artifact, viewModel: viewModel)
                }
            }
        }
    }

    // MARK: - Linked Commit Section

    private var linkedCommitSection: some View {
        SectionCard(
            title: "对应分支提交与简介",
            systemImage: "point.3.connected.trianglepath.dotted",
            trailingText: group.matchSource?.rawValue
        ) {
            if let commit = matchedCommit {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        CommitHashPill(hash: commit.shortHash) {
                            viewModel.copyToClipboard(commit.id, label: "已复制提交 SHA")
                        }
                        Text(Formatters.fullTimestamp.string(from: commit.commitDate))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(commit.authorName)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("查看完整提交") {
                            viewModel.jumpToCommit(commit.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Text(commit.subject)
                        .font(.system(size: 13.5, weight: .semibold))
                        .textSelection(.enabled)

                    if let note = group.extractedBuildNote {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(group.displayTitle) 专属变更说明")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(note)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else if !commit.bodyLines.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(commit.bodyLines.prefix(6).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            if commit.bodyLines.count > 6 {
                                Text("… 共 \(commit.bodyLines.count) 行说明，点击「查看完整提交」阅读全部")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }

                    if let base = baselineCommit {
                        Divider()
                        HStack(spacing: 6) {
                            Text("构建基线提交：")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            CommitHashPill(hash: base.shortHash) {
                                viewModel.jumpToCommit(base.id)
                            }
                            Text(base.subject)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("未找到与此 Build 匹配的分支提交记录。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Verification Metadata Section

    private func verificationSection(_ v: VerificationSummary) -> some View {
        SectionCard(
            title: "构建校验与元信息 (verification.json)",
            systemImage: "checkmark.shield.fill",
            trailingText: v.keyMarkersTotal > 0 ? "关键标记 \(v.keyMarkersPassed)/\(v.keyMarkersTotal)" : nil
        ) {
            VStack(alignment: .leading, spacing: 12) {
                // Metadata facts
                let facts: [(String, String)] = [
                    v.appVersion.map { ("版本号", $0) },
                    v.bundleID.map { ("Bundle ID", $0) },
                    v.signatureType.map { ("签名方式", $0) },
                    v.uiMode.map { ("UI 模式", $0) },
                    v.baseIPAName.map { ("基础 IPA", $0) }
                ].compactMap { $0 }

                if !facts.isEmpty {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 200), spacing: 10)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(facts, id: \.0) { label, value in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(label)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                Text(value)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }

                if let ghURL = v.githubRunURL {
                    Link(destination: ghURL) {
                        Label("查看 GitHub Actions 构建记录", systemImage: "arrow.up.right.square")
                            .font(.system(size: 12, weight: .medium))
                    }
                }

                if !v.nativeChanges.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("verification.json 记录的变更清单")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(v.nativeChanges.enumerated()), id: \.offset) { _, change in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•")
                                    .foregroundStyle(Color.accentColor)
                                Text(change)
                                    .font(.system(size: 12))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                if !v.entitlements.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已启用权限 (Entitlements)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 6) {
                            ForEach(v.entitlements, id: \.self) { ent in
                                Text(ent)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .foregroundStyle(.teal)
                            }
                        }
                    }
                }

                if !v.checks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("自动校验项")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 6) {
                            ForEach(v.checks) { item in
                                let tint: Color = item.passed == true ? .green : (item.passed == false ? .red : .secondary)
                                HStack(spacing: 4) {
                                    Image(systemName: item.passed == true ? "checkmark.circle.fill" : (item.passed == false ? "xmark.circle.fill" : "minus.circle"))
                                        .font(.system(size: 10))
                                    Text("\(item.name): \(item.status)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .foregroundStyle(tint)
                                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Companion Files Section

    private var companionFilesSection: some View {
        SectionCard(
            title: "同目录日志与构建文件",
            systemImage: "doc.text.fill",
            trailingText: "\(group.companionFiles.count) 个文件"
        ) {
            FlowLayout(spacing: 8) {
                ForEach(group.companionFiles) { file in
                    Button {
                        viewModel.openFile(file.url)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: file.name.hasSuffix(".json") ? "curlybraces" : (file.name.hasSuffix(".py") ? "terminal" : "doc.text"))
                                .font(.system(size: 11))
                            Text(file.name)
                                .font(.system(size: 11.5, design: .monospaced))
                            Text("(\(Formatters.byteCount(file.size)))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(.separator.opacity(0.6), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("打开文件") { viewModel.openFile(file.url) }
                        Button("在 Finder 中显示") { viewModel.revealInFinder(file.url) }
                        Button("复制路径") { viewModel.copyToClipboard(file.url.path, label: "已复制路径") }
                    }
                }
            }
        }
    }
}
