import SwiftUI

struct OverviewView: View {
    @ObservedObject var viewModel: AppViewModel
    let snapshot: RepoSnapshot

    @State private var expandedCommitIDs: Set<String> = []

    private var timelineCommits: [GitCommit] {
        viewModel.filteredCommits
    }

    private var groupedByDay: [(dayKey: String, date: Date, commits: [GitCommit])] {
        let cal = Calendar.current
        var buckets: [(dayKey: String, date: Date, commits: [GitCommit])] = []
        var indexByKey: [String: Int] = [:]

        for commit in timelineCommits {
            let startOfDay = cal.startOfDay(for: commit.commitDate)
            let key = Formatters.dayHeader.string(from: startOfDay)
            if let existingIdx = indexByKey[key] {
                buckets[existingIdx].commits.append(commit)
            } else {
                indexByKey[key] = buckets.count
                buckets.append((dayKey: key, date: startOfDay, commits: [commit]))
            }
        }
        return buckets
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                branchHeroHeader

                kpiStrip

                if let latestBuild = snapshot.buildGroups.first {
                    latestBuildSpotlight(latestBuild)
                }

                timelineSection
            }
            .padding(20)
        }
        .background(.background)
    }

    // MARK: - Hero Header

    private var branchHeroHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(snapshot.repoName)
                        .font(.system(size: 22, weight: .bold))
                    BranchBadge(name: snapshot.selectedBranch)
                    if let base = snapshot.baseBranchName {
                        Text("对比 \(base) 领先 \(snapshot.branchUniqueCommitCount) 次提交")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary.opacity(0.65), in: Capsule())
                    }
                }

                if let head = snapshot.headCommit {
                    HStack(spacing: 8) {
                        Text("最新提交：")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        CommitHashPill(hash: head.shortHash) {
                            viewModel.copyToClipboard(head.id, label: "已复制最新提交 SHA")
                        }
                        Text(Formatters.fullTimestamp.string(from: head.commitDate))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(head.subject)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            Spacer(minLength: 10)

            Button {
                let distURL = snapshot.repoURL.appendingPathComponent("dist", isDirectory: true)
                viewModel.openInFinder(distURL)
            } label: {
                Label("打开 dist 目录", systemImage: "folder.fill")
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.75)
        )
    }

    // MARK: - KPI Cards

    private var kpiStrip: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 155, maximum: 260), spacing: 12)],
            spacing: 12
        ) {
            KPICard(
                title: "分支独有提交",
                value: "\(snapshot.branchUniqueCommitCount)",
                subtitle: snapshot.baseBranchName.map { "自 \($0) 分叉以来" } ?? "当前分支总计",
                systemImage: "point.3.connected.trianglepath.dotted",
                tint: .purple
            )
            KPICard(
                title: "Build 版本数",
                value: "\(snapshot.buildGroups.count)",
                subtitle: snapshot.buildGroups.first.map { "最新 \($0.displayTitle)" } ?? "暂无产物",
                systemImage: "shippingbox.fill",
                tint: .indigo
            )
            KPICard(
                title: "IPA 安装包",
                value: "\(snapshot.totalIPACount)",
                subtitle: "可直接拖拽或 AirDrop",
                systemImage: "app.gift.fill",
                tint: .blue
            )
            KPICard(
                title: "ZIP 归档包",
                value: "\(snapshot.totalZIPCount)",
                subtitle: "含打包归档与 CI 产物",
                systemImage: "doc.zipper",
                tint: .orange
            )
            KPICard(
                title: "产物总占用",
                value: Formatters.byteCount(snapshot.totalArtifactsSize),
                subtitle: "共 \(snapshot.allArtifacts.count) 个文件",
                systemImage: "internaldrive.fill",
                tint: .teal
            )
        }
    }

    // MARK: - Latest Build Spotlight

    private func latestBuildSpotlight(_ latest: BuildGroup) -> some View {
        SectionCard(
            title: "最新构建产物 · \(latest.displayTitle)",
            systemImage: "bolt.circle.fill",
            trailingText: Formatters.fullTimestamp.string(from: latest.modifiedDate)
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("dist/\(latest.directoryName)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    ForEach(latest.variantTags, id: \.self) { tag in
                        VariantPill(tag: tag, compact: true)
                    }
                    Spacer()
                    Button("查看详情") {
                        viewModel.jumpToBuild(latest.id)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12, weight: .medium))
                }

                if let note = latest.extractedBuildNote {
                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let cid = latest.matchedCommitID, let commit = snapshot.commitsByID[cid] {
                    Text(commit.subject)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                VStack(spacing: 8) {
                    ForEach(latest.artifacts) { artifact in
                        ArtifactFileCard(artifact: artifact, viewModel: viewModel)
                    }
                }
            }
        }
    }

    // MARK: - Timeline Section

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label("分支提交与 Build 时间线", systemImage: "calendar.day.timeline.left")
                    .font(.system(size: 15, weight: .bold))

                Spacer()

                Picker("范围", selection: $viewModel.commitScope) {
                    ForEach(CommitScope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)

                Toggle("仅显示含 Build 产物的提交", isOn: $viewModel.onlyCommitsWithBuilds)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            if groupedByDay.isEmpty {
                ContentUnavailableView(
                    "没有匹配的提交记录",
                    systemImage: "magnifyingglass",
                    description: Text("请尝试调整搜索词或切换过滤条件")
                )
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(groupedByDay, id: \.dayKey) { bucket in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text(bucket.dayKey)
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.secondary)
                                Text("\(bucket.commits.count) 次提交")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                                Rectangle()
                                    .fill(.separator.opacity(0.5))
                                    .frame(height: 1)
                            }

                            ForEach(bucket.commits) { commit in
                                timelineCommitCard(commit)
                            }
                        }
                    }
                }
            }
        }
    }

    private func timelineCommitCard(_ commit: GitCommit) -> some View {
        let linkedGroups = commit.linkedBuildIDs.compactMap { snapshot.buildGroupsByID[$0] }
        let isExpanded = expandedCommitIDs.contains(commit.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(Formatters.fullTimestamp.string(from: commit.commitDate))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)

                        CommitHashPill(hash: commit.shortHash) {
                            viewModel.copyToClipboard(commit.id, label: "已复制 SHA \(commit.shortHash)")
                        }

                        Text(commit.authorName)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Text("· \(Formatters.relative.localizedString(for: commit.commitDate, relativeTo: Date()))")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }

                    Text(commit.subject)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if !commit.bodyLines.isEmpty || !linkedGroups.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                if isExpanded {
                                    expandedCommitIDs.remove(commit.id)
                                } else {
                                    expandedCommitIDs.insert(commit.id)
                                }
                            }
                        } label: {
                            Label(isExpanded ? "收起" : "展开", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button {
                        viewModel.jumpToCommit(commit.id)
                    } label: {
                        Text("详情")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if !linkedGroups.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(linkedGroups) { group in
                        BuildChipButton(group: group) {
                            viewModel.jumpToBuild(group.id)
                        }
                    }
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    if !commit.bodyLines.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(commit.bodyLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    if !linkedGroups.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("直接访问此提交关联的 IPA / ZIP（共 \(linkedGroups.flatMap(\.artifacts).count) 个文件）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(linkedGroups) { group in
                                ForEach(group.artifacts) { artifact in
                                    ArtifactFileCard(artifact: artifact, viewModel: viewModel, showBuildLabel: true)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.75)
        )
    }
}
