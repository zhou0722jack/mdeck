import SwiftUI

struct CommitsView: View {
    @ObservedObject var viewModel: AppViewModel
    let snapshot: RepoSnapshot

    private var commits: [GitCommit] {
        viewModel.filteredCommits
    }

    private var selectedCommit: GitCommit? {
        if let id = viewModel.selectedCommitID,
           let commit = snapshot.commitsByID[id] {
            return commit
        }
        return commits.first
    }

    var body: some View {
        HSplitView {
            leftListPane
                .frame(minWidth: 320, idealWidth: 390, maxWidth: 520)

            detailPane
                .frame(minWidth: 440, maxWidth: .infinity)
        }
        .onChange(of: viewModel.selectedCommitID) { _, newValue in
            if let sha = newValue {
                viewModel.ensureCommitStatsLoaded(for: sha)
            }
        }
        .onAppear {
            if let sha = selectedCommit?.id {
                viewModel.selectedCommitID = sha
                viewModel.ensureCommitStatsLoaded(for: sha)
            }
        }
    }

    // MARK: - Left Pane

    private var leftListPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("提交范围", selection: $viewModel.commitScope) {
                    ForEach(CommitScope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                HStack {
                    Toggle("仅含 Build 产物", isOn: $viewModel.onlyCommitsWithBuilds)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11.5))

                    Spacer()

                    Text("共 \(commits.count) 条提交")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(12)
            .background(.background.secondary)

            Divider()

            if commits.isEmpty {
                ContentUnavailableView(
                    "无匹配提交",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("请调整搜索关键词或切换范围")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(commits, selection: $viewModel.selectedCommitID) { commit in
                    commitRow(commit)
                        .tag(commit.id)
                        .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
    }

    private func commitRow(_ commit: GitCommit) -> some View {
        let linkedGroups = commit.linkedBuildIDs.compactMap { snapshot.buildGroupsByID[$0] }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(Formatters.fullTimestamp.string(from: commit.commitDate))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(commit.shortHash)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            Text(commit.subject)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(2)

            HStack(spacing: 6) {
                Text(commit.authorName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                if !linkedGroups.isEmpty {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    let label = linkedGroups.count == 1
                        ? linkedGroups[0].displayTitle
                        : "\(linkedGroups.first!.displayTitle) 等 \(linkedGroups.count) 个 Build"
                    HStack(spacing: 3) {
                        Image(systemName: "shippingbox.fill")
                            .font(.system(size: 9))
                        Text(label)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                }

                Spacer()
            }
        }
    }

    // MARK: - Right Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let commit = selectedCommit {
            CommitDetailView(commit: commit, snapshot: snapshot, viewModel: viewModel)
        } else {
            ContentUnavailableView(
                "选择一条提交查看详情",
                systemImage: "point.3.connected.trianglepath.dotted"
            )
        }
    }
}

struct CommitDetailView: View {
    let commit: GitCommit
    let snapshot: RepoSnapshot
    @ObservedObject var viewModel: AppViewModel

    private var linkedGroups: [BuildGroup] {
        commit.linkedBuildIDs.compactMap { snapshot.buildGroupsByID[$0] }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard

                if !commit.bodyLines.isEmpty {
                    SectionCard(title: "提交详细说明", systemImage: "text.alignleft") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(commit.bodyLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }

                linkedBuildsSection

                changedFilesSection
            }
            .padding(20)
        }
        .background(.background)
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Text(commit.subject)
                    .font(.system(size: 18, weight: .bold))
                    .textSelection(.enabled)
                Spacer()
                Button {
                    viewModel.copyToClipboard(commit.fullMessage, label: "已复制完整提交信息")
                } label: {
                    Label("复制简介", systemImage: "doc.on.doc")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            FlowLayout(spacing: 10) {
                Label("提交时间：\(Formatters.fullTimestamp.string(from: commit.commitDate))", systemImage: "clock.fill")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)

                Label(commit.authorName, systemImage: "person.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                CommitHashPill(hash: commit.shortHash) {
                    viewModel.copyToClipboard(commit.id, label: "已复制完整 SHA")
                }

                if commit.isBranchUnique {
                    Text("当前分支独有")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.purple.opacity(0.12), in: Capsule())
                }
            }

            HStack(spacing: 6) {
                Text("完整 SHA:")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(commit.id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var linkedBuildsSection: some View {
        let totalFiles = linkedGroups.flatMap(\.artifacts).count
        SectionCard(
            title: "关联的 Build 产物 (.ipa / .zip)",
            systemImage: "shippingbox.fill",
            trailingText: linkedGroups.isEmpty ? "无直接关联构建" : "\(linkedGroups.count) 个 Build · \(totalFiles) 个文件"
        ) {
            if linkedGroups.isEmpty {
                Text("这条提交没有在提交说明或 verification.json 中直接标明对应的本地 Build 产物。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(linkedGroups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(group.displayTitle)
                                    .font(.system(size: 13.5, weight: .bold))
                                Text("dist/\(group.directoryName)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                ForEach(group.variantTags, id: \.self) { tag in
                                    VariantPill(tag: tag, compact: true)
                                }
                                Spacer()
                                Button("打开 Build 详情") {
                                    viewModel.jumpToBuild(group.id)
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11.5))
                            }

                            if let bNum = group.buildNumber, let note = commit.perBuildNotes[bNum] {
                                Text(note)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }

                            VStack(spacing: 7) {
                                ForEach(group.artifacts) { artifact in
                                    ArtifactFileCard(artifact: artifact, viewModel: viewModel)
                                }
                            }
                        }

                        if group.id != linkedGroups.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var changedFilesSection: some View {
        SectionCard(
            title: "变更文件统计",
            systemImage: "doc.badge.gearshape",
            trailingText: viewModel.commitStatsCache[commit.id]?.summaryLine
        ) {
            if viewModel.loadingCommitStatIDs.contains(commit.id) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取 git show --stat…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else if let stat = viewModel.commitStatsCache[commit.id] {
                if stat.filesChanged.isEmpty {
                    Text("无文件变更统计")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(stat.filesChanged) { file in
                            HStack(spacing: 8) {
                                Text(file.path)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer(minLength: 10)
                                Text(file.statText)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else {
                Button("加载变更文件统计") {
                    viewModel.ensureCommitStatsLoaded(for: commit.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}
