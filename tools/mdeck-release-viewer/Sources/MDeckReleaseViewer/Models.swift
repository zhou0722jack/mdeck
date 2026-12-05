import Foundation

// MARK: - Navigation & Filter Enums

enum SidebarSection: String, CaseIterable, Identifiable {
    case overview = "overview"
    case commits = "commits"
    case builds = "builds"
    case allFiles = "allFiles"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "分支总览"
        case .commits: return "提交记录"
        case .builds: return "Build 产物"
        case .allFiles: return "全部 IPA / ZIP"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "sparkles.rectangle.stack"
        case .commits: return "point.3.connected.trianglepath.dotted"
        case .builds: return "shippingbox.fill"
        case .allFiles: return "tablecells"
        }
    }
}

enum CommitScope: String, CaseIterable, Identifiable {
    case branchOnly = "branchOnly"
    case allHistory = "allHistory"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .branchOnly: return "当前分支独有"
        case .allHistory: return "分支完整历史"
        }
    }
}

enum ArtifactFilterKind: String, CaseIterable, Identifiable {
    case all = "全部"
    case ipaOnly = "仅 IPA"
    case zipOnly = "仅 ZIP"
    case dualUI = "多变体 (NewUI/OldUI)"

    var id: String { rawValue }
}

enum BuildSortOrder: String, CaseIterable, Identifiable {
    case buildNumberDesc = "Build 号最新"
    case dateDesc = "修改时间最新"
    case sizeDesc = "总体积最大"

    var id: String { rawValue }
}

enum FileKindFilter: String, CaseIterable, Identifiable {
    case all = "全部文件"
    case ipa = "IPA"
    case zip = "ZIP"

    var id: String { rawValue }
}

// MARK: - Git Models

struct GitCommit: Identifiable, Hashable, Sendable {
    let id: String // full SHA
    let shortHash: String
    let subject: String
    let body: String
    let authorName: String
    let commitDate: Date
    let authorDate: Date
    let isBranchUnique: Bool
    let mentionedBuildNumbers: [Int]
    let perBuildNotes: [Int: String]
    var linkedBuildIDs: [String] = []

    var fullMessage: String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? subject : "\(subject)\n\n\(trimmed)"
    }

    var bodyLines: [String] {
        body
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

struct CommitStatSummary: Hashable, Sendable {
    let filesChanged: [CommitFileChange]
    let summaryLine: String
}

struct CommitFileChange: Identifiable, Hashable, Sendable {
    let id: String
    let path: String
    let statText: String
}

// MARK: - Build & Artifact Models

enum ArtifactKind: String, Hashable, Sendable, Comparable {
    case ipa = "IPA"
    case zip = "ZIP"
    case ciZip = "CI ZIP"

    static func < (lhs: ArtifactKind, rhs: ArtifactKind) -> Bool {
        lhs.sortRank < rhs.sortRank
    }

    var sortRank: Int {
        switch self {
        case .ipa: return 0
        case .zip: return 1
        case .ciZip: return 2
        }
    }

    var isIPA: Bool { self == .ipa }
    var isZIP: Bool { self == .zip || self == .ciZip }
}

struct BuildArtifact: Identifiable, Hashable, Sendable {
    let id: String // absolute path
    let url: URL
    let fileName: String
    let relativePath: String
    let kind: ArtifactKind
    let fileSize: Int64
    let modifiedDate: Date
    let variantTags: [String]
    let buildNumber: Int?
    let buildGroupID: String
    let buildDisplayTitle: String
    let precomputedSHA256: String?
    var linkedCommitShortHash: String?
    var linkedCommitSubject: String?

    var variantSummary: String {
        variantTags.isEmpty ? "Standard" : variantTags.joined(separator: " · ")
    }
}

enum CommitMatchSource: String, Hashable, Sendable {
    case commitMessage = "提交说明精准关联"
    case verificationCommit = "verification.json 精确匹配"
    case baselineCommit = "verification.json 基线提交"
    case nearestTimestamp = "按时间匹配最近提交"
}

struct VerificationCheckItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let status: String
    let passed: Bool?
}

struct VerificationSummary: Hashable, Sendable {
    let sourceFileURL: URL
    let buildVersion: String?
    let appVersion: String?
    let bundleID: String?
    let signatureType: String?
    let uiMode: String?
    let baseIPAName: String?
    let exactCommitSHA: String?
    let baselineCommitSHA: String?
    let githubRunURL: URL?
    let nativeChanges: [String]
    let entitlements: [String]
    let checks: [VerificationCheckItem]
    let keyMarkersPassed: Int
    let keyMarkersTotal: Int
    let artifactSHA256ByFileName: [String: String]

    var allChecksPassed: Bool? {
        guard !checks.isEmpty else { return nil }
        let decided = checks.compactMap(\.passed)
        guard !decided.isEmpty else { return nil }
        return decided.allSatisfy { $0 }
    }
}

struct CompanionFile: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let url: URL
    let size: Int64
}

struct BuildGroup: Identifiable, Hashable, Sendable {
    let id: String // directory name or "__standalone__"
    let displayTitle: String
    let directoryName: String
    let directoryURL: URL
    let buildNumber: Int?
    let isStandalone: Bool
    let modifiedDate: Date
    let artifacts: [BuildArtifact]
    let variantTags: [String]
    let verification: VerificationSummary?
    let companionFiles: [CompanionFile]

    // Populated during correlation
    var matchedCommitID: String?
    var matchSource: CommitMatchSource?
    var extractedBuildNote: String?
    var baselineCommitID: String?

    var ipaFiles: [BuildArtifact] {
        artifacts.filter { $0.kind.isIPA }
    }

    var zipFiles: [BuildArtifact] {
        artifacts.filter { $0.kind.isZIP }
    }

    var totalSize: Int64 {
        artifacts.reduce(0) { $0 + $1.fileSize }
    }

    var hasMultipleVariants: Bool {
        let hasNew = variantTags.contains("NewUI")
        let hasOld = variantTags.contains("OldUI")
        return (hasNew && hasOld) || ipaFiles.count > 1
    }
}

// MARK: - Complete Repository Snapshot

struct RepoSnapshot: Sendable {
    let repoURL: URL
    let repoName: String
    let activeBranch: String
    let selectedBranch: String
    let availableBranches: [String]
    let baseBranchName: String?
    let mergeBaseHash: String?
    let headCommit: GitCommit?
    let commits: [GitCommit]
    let commitsByID: [String: GitCommit]
    let buildGroups: [BuildGroup]
    let buildGroupsByID: [String: BuildGroup]
    let allArtifacts: [BuildArtifact]
    let loadedAt: Date

    var branchUniqueCommitCount: Int {
        commits.filter(\.isBranchUnique).count
    }

    var totalIPACount: Int {
        allArtifacts.filter { $0.kind.isIPA }.count
    }

    var totalZIPCount: Int {
        allArtifacts.filter { $0.kind.isZIP }.count
    }

    var totalArtifactsSize: Int64 {
        allArtifacts.reduce(0) { $0 + $1.fileSize }
    }
}

// MARK: - Formatting Helpers

enum Formatters {
    static let fullTimestamp: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    static let compactTimestamp: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    static let dayHeader: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy年MM月dd日 EEEE"
        return df
    }()

    static let relative: RelativeDateTimeFormatter = {
        let rf = RelativeDateTimeFormatter()
        rf.locale = Locale(identifier: "zh_CN")
        rf.unitsStyle = .short
        return rf
    }()

    static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func exactBytes(_ bytes: Int64) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        return (nf.string(from: NSNumber(value: bytes)) ?? "\(bytes)") + " 字节"
    }
}
