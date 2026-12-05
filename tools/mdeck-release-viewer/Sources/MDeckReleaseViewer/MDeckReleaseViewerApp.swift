import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
enum MDeckReleaseViewerEntry {
    static func main() {
        if CommandLine.arguments.contains("--dump-summary") {
            let path = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") })
                ?? AppViewModel.defaultRepoPath
            do {
                let snap = try ArtifactScanner.buildSnapshot(
                    repoURL: URL(fileURLWithPath: path, isDirectory: true),
                    targetBranch: nil
                )
                print("Repo: \(snap.repoName)")
                print("ActiveBranch: \(snap.activeBranch) (base: \(snap.baseBranchName ?? "none"))")
                print("BranchUniqueCommits: \(snap.branchUniqueCommitCount) / LoadedCommits: \(snap.commits.count)")
                print("BuildGroups: \(snap.buildGroups.count) (IPAs: \(snap.totalIPACount), ZIPs: \(snap.totalZIPCount), TotalSize: \(Formatters.byteCount(snap.totalArtifactsSize)))")
                print("Top 5 commits:")
                for c in snap.commits.prefix(5) {
                    print("  \(c.shortHash) | \(Formatters.fullTimestamp.string(from: c.commitDate)) | builds=\(c.linkedBuildIDs.count) | \(c.subject)")
                }
                print("Sample builds (123, 118, 85, 23):")
                for id in ["native-build123", "native-build118", "native-build85", "native-build23"] {
                    if let g = snap.buildGroupsByID[id] {
                        let cHash = g.matchedCommitID.flatMap { snap.commitsByID[$0]?.shortHash } ?? "none"
                        let notePreview = g.extractedBuildNote.map { String($0.prefix(70)) } ?? "nil"
                        let shaCount = g.artifacts.filter { $0.precomputedSHA256 != nil }.count
                        print("  \(g.displayTitle): files=\(g.artifacts.count) (IPA=\(g.ipaFiles.count), ZIP=\(g.zipFiles.count), preSHA=\(shaCount)), tags=\(g.variantTags), commit=\(cHash) [\(g.matchSource?.rawValue ?? "none")], note=\(notePreview)")
                    }
                }
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        MDeckReleaseViewerApp.main()
    }
}

struct MDeckReleaseViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("MDeck Builds — 分支提交与构建产物") {
            MainContentView(viewModel: viewModel)
                .frame(minWidth: 1020, minHeight: 660)
                .onAppear {
                    if viewModel.snapshot == nil && !viewModel.isLoading {
                        viewModel.load()
                    }
                }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("切换仓库目录…") {
                    viewModel.chooseRepositoryFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("刷新分支与产物") {
                    viewModel.refresh()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }

            CommandMenu("视图") {
                Button("分支总览") { viewModel.activeSection = .overview }
                    .keyboardShortcut("1", modifiers: [.command])
                Button("提交记录") { viewModel.activeSection = .commits }
                    .keyboardShortcut("2", modifiers: [.command])
                Button("Build 产物") { viewModel.activeSection = .builds }
                    .keyboardShortcut("3", modifiers: [.command])
                Button("全部 IPA / ZIP") { viewModel.activeSection = .allFiles }
                    .keyboardShortcut("4", modifiers: [.command])
            }
        }
    }
}

struct MainContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        ZStack(alignment: .bottom) {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebar
                    .navigationSplitViewColumnWidth(min: 215, ideal: 235, max: 280)
            } detail: {
                detailContent
            }
            .searchable(text: $viewModel.searchText, placement: .toolbar, prompt: searchPrompt)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    if let snap = viewModel.snapshot {
                        BranchBadge(name: snap.selectedBranch)
                    }
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        viewModel.chooseRepositoryFolder()
                    } label: {
                        Label("切换仓库", systemImage: "folder.badge.gearshape")
                    }
                    .help("选择其他本地 Git 仓库目录 (⌘O)")

                    Button {
                        viewModel.refresh()
                    } label: {
                        if viewModel.isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(viewModel.isLoading)
                    .help("重新扫描 Git 提交与 dist/ 构建产物 (⌘R)")
                }
            }

            if let toast = viewModel.toastMessage {
                ToastBanner(message: toast)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var searchPrompt: String {
        switch viewModel.activeSection {
        case .overview: return "搜索提交简介、SHA、时间或 Build 号…"
        case .commits: return "搜索提交简介、说明、SHA 或 Build 号…"
        case .builds: return "搜索 Build 号、IPA/ZIP 文件名或变体…"
        case .allFiles: return "过滤文件名、Build 号、变体或提交…"
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: sidebarSelectionBinding) {
                Section("导航") {
                    ForEach(SidebarSection.allCases) { section in
                        HStack {
                            Label(section.title, systemImage: section.systemImage)
                            Spacer()
                            if let count = badgeCount(for: section) {
                                Text("\(count)")
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(.quaternary.opacity(0.75), in: Capsule())
                            }
                        }
                        .tag(section)
                    }
                }

                if let snap = viewModel.snapshot {
                    Section("当前仓库与分支") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.connected.to.line.below.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(snap.repoName)
                                    .font(.system(size: 12.5, weight: .bold))
                                Spacer()
                            }

                            Menu {
                                ForEach(snap.availableBranches, id: \.self) { branch in
                                    Button {
                                        viewModel.switchBranch(to: branch)
                                    } label: {
                                        if branch == snap.selectedBranch {
                                            Label(branch, systemImage: "checkmark")
                                        } else {
                                            Text(branch)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.purple)
                                    Text(snap.selectedBranch)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .menuStyle(.borderlessButton)
                            .help("只读切换查看不同本地分支的提交历史")

                            Text(snap.repoURL.path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        .padding(.vertical, 4)
                    }

                    Section("产物统计") {
                        LabeledContent("IPA 安装包", value: "\(snap.totalIPACount)")
                        LabeledContent("ZIP 归档包", value: "\(snap.totalZIPCount)")
                        LabeledContent("总占用空间", value: Formatters.byteCount(snap.totalArtifactsSize))
                    }
                    .font(.system(size: 11.5))
                }
            }
            .listStyle(.sidebar)

            if let snap = viewModel.snapshot {
                Divider()
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.green)
                    Text("已刷新 \(Formatters.compactTimestamp.string(from: snap.loadedAt))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    private var sidebarSelectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { viewModel.activeSection },
            set: { newValue in
                if let newValue {
                    viewModel.activeSection = newValue
                }
            }
        )
    }

    private func badgeCount(for section: SidebarSection) -> Int? {
        guard let snap = viewModel.snapshot else { return nil }
        switch section {
        case .overview: return nil
        case .commits: return snap.branchUniqueCommitCount
        case .builds: return snap.buildGroups.count
        case .allFiles: return snap.allArtifacts.count
        }
    }

    // MARK: - Detail Content

    @ViewBuilder
    private var detailContent: some View {
        if let error = viewModel.errorMessage {
            ContentUnavailableView {
                Label("加载仓库失败", systemImage: "exclamationmark.triangle.fill")
            } description: {
                Text(error)
            } actions: {
                Button("选择仓库目录") { viewModel.chooseRepositoryFolder() }
                    .buttonStyle(.borderedProminent)
                Button("重试") { viewModel.refresh() }
                    .buttonStyle(.bordered)
            }
        } else if let snap = viewModel.snapshot {
            switch viewModel.activeSection {
            case .overview:
                OverviewView(viewModel: viewModel, snapshot: snap)
            case .commits:
                CommitsView(viewModel: viewModel, snapshot: snap)
            case .builds:
                BuildsView(viewModel: viewModel, snapshot: snap)
            case .allFiles:
                AllFilesTableView(viewModel: viewModel, snapshot: snap)
            }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("正在扫描分支提交与 dist/ 构建产物…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
