import AppKit
import Foundation
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    /// The checkout that contains this app: build-app.sh puts the bundle in
    /// <repo>/dist, and `swift run` starts inside the repo. Falls back to home.
    nonisolated static let defaultRepoPath: String = {
        let fm = FileManager.default
        for start in [Bundle.main.bundleURL, URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)] {
            var dir = start.standardizedFileURL
            while true {
                if fm.fileExists(atPath: dir.appendingPathComponent(".git").path) { return dir.path }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return fm.homeDirectoryForCurrentUser.path
    }()
    private static let savedRepoKey = "MDeckReleaseViewer.RepoPath"

    @Published var repoURL: URL
    @Published var snapshot: RepoSnapshot?
    @Published var isLoading = false
    @Published var errorMessage: String?

    // Navigation
    @Published var activeSection: SidebarSection = .overview
    @Published var selectedCommitID: String?
    @Published var selectedBuildID: String?
    @Published var selectedFileID: String?

    // Filters & Search
    @Published var searchText = ""
    @Published var commitScope: CommitScope = .branchOnly
    @Published var onlyCommitsWithBuilds = false
    @Published var artifactFilter: ArtifactFilterKind = .all
    @Published var buildSortOrder: BuildSortOrder = .buildNumberDesc
    @Published var selectedVariantTag: String? = nil
    @Published var flatFileKindFilter: FileKindFilter = .all

    // Lazy caches
    @Published var commitStatsCache: [String: CommitStatSummary] = [:]
    @Published var loadingCommitStatIDs: Set<String> = []
    private var scanID = UUID()
    @Published var computedSHA256Cache: [String: String] = [:]
    @Published var computingSHA256IDs: Set<String> = []

    // Toast feedback
    @Published var toastMessage: String?
    private var toastTask: Task<Void, Never>?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.savedRepoKey)
        let candidatePath: String
        if let saved, FileManager.default.fileExists(atPath: saved) {
            candidatePath = saved
        } else {
            candidatePath = Self.defaultRepoPath
        }
        self.repoURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
    }

    // MARK: - Loading

    func load(targetBranch: String? = nil) {
        // Artifact IDs are paths. Even an equal-sized replacement needs a fresh digest.
        let scan = UUID()
        scanID = scan
        computedSHA256Cache.removeAll()
        computingSHA256IDs.removeAll()
        let url = repoURL
        let branchToLoad = targetBranch ?? snapshot?.selectedBranch
        isLoading = true
        errorMessage = nil

        Task.detached(priority: .userInitiated) {
            do {
                let snap = try ArtifactScanner.buildSnapshot(repoURL: url, targetBranch: branchToLoad)
                await MainActor.run {
                    guard self.scanID == scan else { return }
                    self.snapshot = snap
                    self.isLoading = false
                    self.reconcileSelection(with: snap)
                }
            } catch {
                await MainActor.run {
                    guard self.scanID == scan else { return }
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    func refresh() {
        commitStatsCache.removeAll()
        load(targetBranch: snapshot?.selectedBranch)
    }

    func switchBranch(to branch: String) {
        commitStatsCache.removeAll()
        selectedCommitID = nil
        load(targetBranch: branch)
    }

    func chooseRepositoryFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择 Git 仓库目录"
        panel.message = "请选择包含 .git 和 dist/ 的项目目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = repoURL

        if panel.runModal() == .OK, let chosen = panel.url {
            repoURL = chosen
            UserDefaults.standard.set(chosen.path, forKey: Self.savedRepoKey)
            snapshot = nil
            selectedCommitID = nil
            selectedBuildID = nil
            selectedFileID = nil
            commitStatsCache.removeAll()
            load(targetBranch: nil)
        }
    }

    private func reconcileSelection(with snap: RepoSnapshot) {
        if let cid = selectedCommitID, snap.commitsByID[cid] == nil {
            selectedCommitID = nil
        }
        if selectedCommitID == nil {
            selectedCommitID = filteredCommits(in: snap).first?.id ?? snap.commits.first?.id
        }

        if let bid = selectedBuildID, snap.buildGroupsByID[bid] == nil {
            selectedBuildID = nil
        }
        if selectedBuildID == nil {
            selectedBuildID = snap.buildGroups.first?.id
        }
    }

    // MARK: - Filtered Collections

    var filteredCommits: [GitCommit] {
        guard let snapshot else { return [] }
        return filteredCommits(in: snapshot)
    }

    private func filteredCommits(in snapshot: RepoSnapshot) -> [GitCommit] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return snapshot.commits.filter { commit in
            if commitScope == .branchOnly && !commit.isBranchUnique {
                return false
            }
            if onlyCommitsWithBuilds && commit.linkedBuildIDs.isEmpty {
                return false
            }
            if query.isEmpty { return true }

            if commit.shortHash.lowercased().contains(query) { return true }
            if commit.id.lowercased().contains(query) { return true }
            if commit.subject.lowercased().contains(query) { return true }
            if commit.body.lowercased().contains(query) { return true }
            if commit.authorName.lowercased().contains(query) { return true }
            if Formatters.fullTimestamp.string(from: commit.commitDate).lowercased().contains(query) { return true }
            if commit.mentionedBuildNumbers.contains(where: { "build \($0)".contains(query) || "\($0)" == query }) {
                return true
            }
            for bid in commit.linkedBuildIDs {
                if let group = snapshot.buildGroupsByID[bid],
                   group.displayTitle.lowercased().contains(query)
                    || group.artifacts.contains(where: { $0.fileName.lowercased().contains(query) }) {
                    return true
                }
            }
            return false
        }
    }

    var availableVariantTags: [String] {
        guard let snapshot else { return [] }
        var counts: [String: Int] = [:]
        for group in snapshot.buildGroups {
            for tag in group.variantTags {
                counts[tag, default: 0] += 1
            }
        }
        let preferredOrder = ["NewUI", "OldUI", "FSR", "BlockCache", "CEF4GiB", "MixedCheckpoint", "Madeira", "GitHub CI"]
        let sorted = counts.keys.sorted { a, b in
            let ia = preferredOrder.firstIndex(of: a) ?? Int.max
            let ib = preferredOrder.firstIndex(of: b) ?? Int.max
            if ia != ib { return ia < ib }
            return (counts[a] ?? 0) > (counts[b] ?? 0)
        }
        return sorted
    }

    var filteredBuildGroups: [BuildGroup] {
        guard let snapshot else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = snapshot.buildGroups.filter { group in
            switch artifactFilter {
            case .all: break
            case .ipaOnly: if group.ipaFiles.isEmpty { return false }
            case .zipOnly: if group.zipFiles.isEmpty { return false }
            case .dualUI: if !group.hasMultipleVariants { return false }
            }

            if let selectedVariantTag, !group.variantTags.contains(selectedVariantTag) {
                return false
            }

            if query.isEmpty { return true }
            if group.displayTitle.lowercased().contains(query) { return true }
            if group.directoryName.lowercased().contains(query) { return true }
            if let num = group.buildNumber, "\(num)".contains(query) { return true }
            if group.variantTags.contains(where: { $0.lowercased().contains(query) }) { return true }
            if group.artifacts.contains(where: { $0.fileName.lowercased().contains(query) }) { return true }
            if let note = group.extractedBuildNote, note.lowercased().contains(query) { return true }
            if let cid = group.matchedCommitID, let commit = snapshot.commitsByID[cid] {
                if commit.shortHash.lowercased().contains(query) || commit.subject.lowercased().contains(query) {
                    return true
                }
            }
            return false
        }

        switch buildSortOrder {
        case .buildNumberDesc:
            return filtered
        case .dateDesc:
            return filtered.sorted { $0.modifiedDate > $1.modifiedDate }
        case .sizeDesc:
            return filtered.sorted { $0.totalSize > $1.totalSize }
        }
    }

    var filteredFlatArtifacts: [BuildArtifact] {
        guard let snapshot else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return snapshot.allArtifacts.filter { item in
            switch flatFileKindFilter {
            case .all: break
            case .ipa: if !item.kind.isIPA { return false }
            case .zip: if !item.kind.isZIP { return false }
            }

            if query.isEmpty { return true }
            if item.fileName.lowercased().contains(query) { return true }
            if item.buildDisplayTitle.lowercased().contains(query) { return true }
            if item.variantSummary.lowercased().contains(query) { return true }
            if let shortHash = item.linkedCommitShortHash, shortHash.lowercased().contains(query) { return true }
            if let subj = item.linkedCommitSubject, subj.lowercased().contains(query) { return true }
            return false
        }
    }

    // MARK: - Cross Navigation

    func jumpToBuild(_ buildID: String) {
        selectedBuildID = buildID
        activeSection = .builds
    }

    func jumpToCommit(_ commitID: String) {
        if let commit = snapshot?.commitsByID[commitID], !commit.isBranchUnique {
            commitScope = .allHistory
        }
        selectedCommitID = commitID
        activeSection = .commits
        ensureCommitStatsLoaded(for: commitID)
    }

    // MARK: - Lazy Data Loaders

    func ensureCommitStatsLoaded(for sha: String) {
        guard commitStatsCache[sha] == nil, !loadingCommitStatIDs.contains(sha) else { return }
        loadingCommitStatIDs.insert(sha)
        let url = repoURL

        Task.detached(priority: .utility) {
            let result = try? GitService.loadCommitStat(in: url, sha: sha)
            await MainActor.run {
                self.loadingCommitStatIDs.remove(sha)
                if let result {
                    self.commitStatsCache[sha] = result
                }
            }
        }
    }

    func sha256(for artifact: BuildArtifact) -> String? {
        artifact.precomputedSHA256 ?? computedSHA256Cache[artifact.id]
    }

    func computeSHA256(for artifact: BuildArtifact) {
        guard !isLoading, sha256(for: artifact) == nil, !computingSHA256IDs.contains(artifact.id) else { return }
        computingSHA256IDs.insert(artifact.id)
        let fileURL = artifact.url
        let artifactID = artifact.id
        let scan = scanID

        Task.detached(priority: .userInitiated) {
            let result = Result { try ArtifactScanner.computeSHA256(for: fileURL) }
            await MainActor.run {
                guard self.scanID == scan else { return }
                self.computingSHA256IDs.remove(artifactID)
                switch result {
                case .success(let hash): self.computedSHA256Cache[artifactID] = hash
                case .failure(let error): self.showToast("无法计算 \(fileURL.lastPathComponent) 的 SHA-256。\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Native macOS Actions

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openInFinder(_ directoryURL: URL) {
        NSWorkspace.shared.open(directoryURL)
    }

    func openFile(_ fileURL: URL) {
        NSWorkspace.shared.open(fileURL)
    }

    func copyToClipboard(_ text: String, label: String = "已复制到剪贴板") {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showToast(label)
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            toastMessage = message
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.25)) {
                    self.toastMessage = nil
                }
            }
        }
    }
}
