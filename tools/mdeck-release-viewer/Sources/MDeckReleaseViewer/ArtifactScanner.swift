import CryptoKit
import Foundation

enum ArtifactScanner {
    static func buildSnapshot(repoURL: URL, targetBranch: String?) throws -> RepoSnapshot {
        let gitData = try GitService.loadBranchData(in: repoURL, targetBranch: targetBranch)
        var buildGroups = scanDistDirectory(in: repoURL)
        var commits = gitData.commits

        correlate(commits: &commits, buildGroups: &buildGroups)

        let commitsByID = Dictionary(uniqueKeysWithValues: commits.map { ($0.id, $0) })

        // Propagate commit info onto individual artifacts for the flat table view
        for idx in buildGroups.indices {
            let commit = buildGroups[idx].matchedCommitID.flatMap { commitsByID[$0] }
            let updatedArtifacts = buildGroups[idx].artifacts.map { artifact -> BuildArtifact in
                var copy = artifact
                copy.linkedCommitShortHash = commit?.shortHash
                copy.linkedCommitSubject = buildGroups[idx].extractedBuildNote ?? commit?.subject
                return copy
            }
            buildGroups[idx] = BuildGroup(
                id: buildGroups[idx].id,
                displayTitle: buildGroups[idx].displayTitle,
                directoryName: buildGroups[idx].directoryName,
                directoryURL: buildGroups[idx].directoryURL,
                buildNumber: buildGroups[idx].buildNumber,
                isStandalone: buildGroups[idx].isStandalone,
                modifiedDate: buildGroups[idx].modifiedDate,
                artifacts: updatedArtifacts,
                variantTags: buildGroups[idx].variantTags,
                verification: buildGroups[idx].verification,
                companionFiles: buildGroups[idx].companionFiles,
                matchedCommitID: buildGroups[idx].matchedCommitID,
                matchSource: buildGroups[idx].matchSource,
                extractedBuildNote: buildGroups[idx].extractedBuildNote,
                baselineCommitID: buildGroups[idx].baselineCommitID
            )
        }

        let refreshedBuildGroupsByID = Dictionary(uniqueKeysWithValues: buildGroups.map { ($0.id, $0) })
        let allArtifacts = buildGroups.flatMap(\.artifacts)

        return RepoSnapshot(
            repoURL: repoURL,
            repoName: repoURL.lastPathComponent,
            activeBranch: gitData.activeBranch,
            selectedBranch: gitData.selectedBranch,
            availableBranches: gitData.availableBranches,
            baseBranchName: gitData.baseBranchName,
            mergeBaseHash: gitData.mergeBaseHash,
            headCommit: commits.first,
            commits: commits,
            commitsByID: commitsByID,
            buildGroups: buildGroups,
            buildGroupsByID: refreshedBuildGroupsByID,
            allArtifacts: allArtifacts,
            loadedAt: Date()
        )
    }

    // MARK: - dist/ Scanning

    static func scanDistDirectory(in repoURL: URL) -> [BuildGroup] {
        let fm = FileManager.default
        let distURL = repoURL.appendingPathComponent("dist", isDirectory: true)
        guard fm.fileExists(atPath: distURL.path) else { return [] }

        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let topEntries = try? fm.contentsOfDirectory(
            at: distURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var groups: [BuildGroup] = []
        var standaloneFiles: [BuildArtifact] = []

        for entry in topEntries {
            let rv = try? entry.resourceValues(forKeys: Set(keys))
            let isDir = rv?.isDirectory ?? false

            if isDir {
                if let group = scanBuildSubdirectory(entry, repoURL: repoURL, fm: fm, keys: keys) {
                    groups.append(group)
                }
            } else if let kind = classifyArtifactKind(fileName: entry.lastPathComponent) {
                let size = Int64(rv?.fileSize ?? 0)
                let modDate = rv?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
                let fileName = entry.lastPathComponent
                standaloneFiles.append(
                    BuildArtifact(
                        id: entry.path,
                        url: entry,
                        fileName: fileName,
                        relativePath: "dist/\(fileName)",
                        kind: kind,
                        fileSize: size,
                        modifiedDate: modDate,
                        variantTags: extractVariantTags(from: fileName),
                        buildNumber: nil,
                        buildGroupID: "__standalone__",
                        buildDisplayTitle: "dist 根目录",
                        precomputedSHA256: nil
                    )
                )
            }
        }

        if !standaloneFiles.isEmpty {
            standaloneFiles.sort { ($0.kind, $0.fileName) < ($1.kind, $1.fileName) }
            let latestMod = standaloneFiles.map(\.modifiedDate).max() ?? Date(timeIntervalSince1970: 0)
            let tags = orderedUnique(standaloneFiles.flatMap(\.variantTags))
            groups.append(
                BuildGroup(
                    id: "__standalone__",
                    displayTitle: "根目录独立包",
                    directoryName: "dist/",
                    directoryURL: distURL,
                    buildNumber: nil,
                    isStandalone: true,
                    modifiedDate: latestMod,
                    artifacts: standaloneFiles,
                    variantTags: tags,
                    verification: nil,
                    companionFiles: []
                )
            )
        }

        // Sort: numbered builds descending, then non-numbered directories, then standalone
        groups.sort { lhs, rhs in
            if lhs.isStandalone != rhs.isStandalone { return !lhs.isStandalone }
            switch (lhs.buildNumber, rhs.buildNumber) {
            case let (a?, b?):
                if a != b { return a > b }
                return lhs.directoryName > rhs.directoryName
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.modifiedDate > rhs.modifiedDate
            }
        }

        return groups
    }

    private static func scanBuildSubdirectory(
        _ dirURL: URL,
        repoURL: URL,
        fm: FileManager,
        keys: [URLResourceKey]
    ) -> BuildGroup? {
        guard let children = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let dirName = dirURL.lastPathComponent
        var buildNumber = extractBuildNumber(from: dirName)

        // Parse verification.json first so we can enrich artifacts with SHA-256
        let verificationURL = dirURL.appendingPathComponent("verification.json")
        let verification = fm.fileExists(atPath: verificationURL.path)
            ? parseVerificationJSON(at: verificationURL)
            : nil

        if buildNumber == nil, let vStr = verification?.buildVersion, let vInt = Int(vStr) {
            buildNumber = vInt
        }

        var artifacts: [BuildArtifact] = []
        var companions: [CompanionFile] = []

        for child in children {
            let rv = try? child.resourceValues(forKeys: Set(keys))
            if rv?.isDirectory == true { continue }

            let fileName = child.lastPathComponent
            let size = Int64(rv?.fileSize ?? 0)
            let modDate = rv?.contentModificationDate ?? Date(timeIntervalSince1970: 0)

            if let kind = classifyArtifactKind(fileName: fileName) {
                if buildNumber == nil {
                    buildNumber = extractBuildNumber(from: fileName)
                }
                let sha = verification?.artifactSHA256ByFileName[fileName]
                let displayTitle = buildNumber.map { "Build \($0)" } ?? dirName
                artifacts.append(
                    BuildArtifact(
                        id: child.path,
                        url: child,
                        fileName: fileName,
                        relativePath: "dist/\(dirName)/\(fileName)",
                        kind: kind,
                        fileSize: size,
                        modifiedDate: modDate,
                        variantTags: extractVariantTags(from: fileName),
                        buildNumber: buildNumber,
                        buildGroupID: dirName,
                        buildDisplayTitle: displayTitle,
                        precomputedSHA256: sha
                    )
                )
            } else if isInterestingCompanionFile(fileName) {
                companions.append(
                    CompanionFile(
                        id: child.path,
                        name: fileName,
                        url: child,
                        size: size
                    )
                )
            }
        }

        guard !artifacts.isEmpty else { return nil }

        // Ensure buildDisplayTitle & buildNumber are consistent if inferred late from filename
        let finalTitle = buildNumber.map { "Build \($0)" } ?? dirName
        artifacts = artifacts.map { a in
            BuildArtifact(
                id: a.id,
                url: a.url,
                fileName: a.fileName,
                relativePath: a.relativePath,
                kind: a.kind,
                fileSize: a.fileSize,
                modifiedDate: a.modifiedDate,
                variantTags: a.variantTags,
                buildNumber: buildNumber,
                buildGroupID: dirName,
                buildDisplayTitle: finalTitle,
                precomputedSHA256: a.precomputedSHA256
            )
        }

        artifacts.sort { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }

        companions.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let latestDate = artifacts.map(\.modifiedDate).max() ?? Date(timeIntervalSince1970: 0)
        let combinedTags = orderedUnique(artifacts.flatMap(\.variantTags))

        return BuildGroup(
            id: dirName,
            displayTitle: finalTitle,
            directoryName: dirName,
            directoryURL: dirURL,
            buildNumber: buildNumber,
            isStandalone: false,
            modifiedDate: latestDate,
            artifacts: artifacts,
            variantTags: combinedTags,
            verification: verification,
            companionFiles: companions
        )
    }

    // MARK: - Classification & Parsing Helpers

    private static func classifyArtifactKind(fileName: String) -> ArtifactKind? {
        let lower = fileName.lowercased()
        if lower.hasSuffix(".ipa") {
            return .ipa
        }
        if lower.hasSuffix(".zip") {
            if lower.contains("github-artifact") {
                return .ciZip
            }
            return .zip
        }
        return nil
    }

    private static func isInterestingCompanionFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "verification.json" || lower == "verification-old-ui.json" { return true }
        if lower == "report.md" || lower == "host-tests.json" { return true }
        if lower == "xcodebuild.log" || lower == "package.log" { return true }
        if lower.hasPrefix("package") && lower.hasSuffix(".py") { return true }
        return false
    }

    static func extractBuildNumber(from text: String) -> Int? {
        let patterns = [
            #"(?:^|[-_])build(\d+)(?:$|[^0-9])"#,
            #"Build(\d+)"#
        ]
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: text, range: range),
               let num = Int(ns.substring(with: match.range(at: 1))) {
                return num
            }
        }
        return nil
    }

    static func extractVariantTags(from fileName: String) -> [String] {
        var tags: [String] = []
        let lower = fileName.lowercased()

        if lower.contains("newui") { tags.append("NewUI") }
        if lower.contains("oldui") { tags.append("OldUI") }
        if lower.contains("fsr") { tags.append("FSR") }
        if lower.contains("blockcache") { tags.append("BlockCache") }
        if lower.contains("cef4gib") { tags.append("CEF4GiB") }
        if lower.contains("cefearlypools") { tags.append("CEFEarlyPools") }
        if lower.contains("cefearlydiagnostics") { tags.append("CEFEarlyDiagnostics") }
        if lower.contains("mixedcheckpoint") { tags.append("MixedCheckpoint") }
        if lower.contains("steam-startup") { tags.append("Steam-Startup") }
        if lower.contains("github-artifact") { tags.append("GitHub CI") }
        if lower.hasPrefix("madeira") { tags.append("Madeira") }

        return tags
    }

    private static func parseVerificationJSON(at url: URL) -> VerificationSummary? {
        guard let data = try? Data(contentsOf: url),
              let rawObj = try? JSONSerialization.jsonObject(with: data),
              let dict = rawObj as? [String: Any] else {
            return nil
        }

        func stringValue(_ keys: [String]) -> String? {
            for k in keys {
                if let s = dict[k] as? String, !s.isEmpty { return s }
                if let n = dict[k] as? NSNumber { return n.stringValue }
            }
            return nil
        }

        let buildVersion = stringValue(["build_version", "CFBundleVersion", "build"])
        let appVersion = stringValue(["version", "CFBundleShortVersionString"])
        let bundleID = stringValue(["bundle_id", "CFBundleIdentifier"])
        let signatureType = stringValue(["signature_type"])
        let uiMode = stringValue(["ui_mode"])
        let baseIPARaw = stringValue(["base_ipa"])
        let baseIPAName = baseIPARaw.map { URL(fileURLWithPath: $0).lastPathComponent }

        let exactCommitSHA = stringValue(["commit"])
        let baselineCommitSHA = stringValue(["git_head", "source_commit"])
        let githubRunURL = stringValue(["github_run"]).flatMap { URL(string: $0) }
        let nativeChanges = (dict["native_changes"] as? [String]) ?? []

        var entitlements: [String] = []
        if let entDict = dict["entitlements"] as? [String: Any] {
            for (k, v) in entDict.sorted(by: { $0.key < $1.key }) {
                if let b = v as? Bool, b {
                    entitlements.append(k)
                }
            }
        }

        var checks: [VerificationCheckItem] = []
        func parseCheckDict(_ sub: [String: Any]) {
            for (k, v) in sub.sorted(by: { $0.key < $1.key }) {
                if let s = v as? String {
                    let upper = s.uppercased()
                    let passed: Bool? = upper == "PASSED" || upper == "OK" || upper == "TRUE"
                        ? true
                        : (upper == "FAILED" || upper == "ERROR" || upper == "FALSE" ? false : nil)
                    checks.append(VerificationCheckItem(id: k, name: k, status: s, passed: passed))
                } else if let b = v as? Bool {
                    checks.append(VerificationCheckItem(id: k, name: k, status: b ? "PASSED" : "FALSE", passed: b))
                }
            }
        }
        if let validationDict = dict["validation"] as? [String: Any] {
            parseCheckDict(validationDict)
        }
        if let checksDict = dict["checks"] as? [String: Any] {
            parseCheckDict(checksDict)
        }

        var keyMarkersPassed = 0
        var keyMarkersTotal = 0
        if let markerDict = dict["key_marker_checks"] as? [String: Any] {
            keyMarkersTotal = markerDict.count
            for (_, v) in markerDict {
                if let b = v as? Bool, b {
                    keyMarkersPassed += 1
                }
            }
        }

        var shaMap: [String: String] = [:]
        if let artifactsArr = dict["artifacts"] as? [[String: Any]] {
            for item in artifactsArr {
                if let path = item["path"] as? String,
                   let sha = item["sha256"] as? String {
                    shaMap[URL(fileURLWithPath: path).lastPathComponent] = sha
                }
            }
        }
        if let ipaName = dict["ipa"] as? String, let ipaSHA = dict["ipa_sha256"] as? String {
            shaMap[URL(fileURLWithPath: ipaName).lastPathComponent] = ipaSHA
        }
        if let zipName = dict["zip"] as? String, let zipSHA = dict["zip_sha256"] as? String {
            shaMap[URL(fileURLWithPath: zipName).lastPathComponent] = zipSHA
        }
        if let ghSHA = dict["github_artifact_sha256"] as? String {
            shaMap["github-artifact.zip"] = ghSHA
        }

        return VerificationSummary(
            sourceFileURL: url,
            buildVersion: buildVersion,
            appVersion: appVersion,
            bundleID: bundleID,
            signatureType: signatureType,
            uiMode: uiMode,
            baseIPAName: baseIPAName,
            exactCommitSHA: exactCommitSHA,
            baselineCommitSHA: baselineCommitSHA,
            githubRunURL: githubRunURL,
            nativeChanges: nativeChanges,
            entitlements: entitlements,
            checks: checks,
            keyMarkersPassed: keyMarkersPassed,
            keyMarkersTotal: keyMarkersTotal,
            artifactSHA256ByFileName: shaMap
        )
    }

    // MARK: - Commit <-> Build Correlation

    private static func correlate(commits: inout [GitCommit], buildGroups: inout [BuildGroup]) {
        // Build index: buildNumber -> best commit index
        // Prefer commits on this branch (isBranchUnique), and among those, the newest commit that explicitly mentions the build
        var buildNumberToCommitIndex: [Int: Int] = [:]

        for (idx, commit) in commits.enumerated() {
            for bNum in commit.mentionedBuildNumbers {
                if let existingIdx = buildNumberToCommitIndex[bNum] {
                    let existing = commits[existingIdx]
                    // Prefer branch-unique commit, or if both same, prefer commit that has a specific per-build note
                    if !existing.isBranchUnique && commit.isBranchUnique {
                        buildNumberToCommitIndex[bNum] = idx
                    } else if existing.isBranchUnique == commit.isBranchUnique,
                              existing.perBuildNotes[bNum] == nil,
                              commit.perBuildNotes[bNum] != nil {
                        buildNumberToCommitIndex[bNum] = idx
                    }
                } else {
                    buildNumberToCommitIndex[bNum] = idx
                }
            }
        }

        func findCommitIndex(matchingSHA prefix: String) -> Int? {
            let clean = prefix.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 7 else { return nil }
            return commits.firstIndex { $0.id.lowercased().hasPrefix(clean) || clean.hasPrefix($0.id.lowercased()) }
        }

        var commitIndexToLinkedBuilds: [Int: [String]] = [:]

        for gIdx in buildGroups.indices {
            let group = buildGroups[gIdx]
            if group.isStandalone { continue }

            // Track baseline commit separately if verification.json has git_head / source_commit
            if let baseSHA = group.verification?.baselineCommitSHA,
               let baseCommitIdx = findCommitIndex(matchingSHA: baseSHA) {
                buildGroups[gIdx].baselineCommitID = commits[baseCommitIdx].id
            }

            // Priority 1: Explicit build number mention in commit subject/body
            if let bNum = group.buildNumber, let cIdx = buildNumberToCommitIndex[bNum] {
                let matched = commits[cIdx]
                buildGroups[gIdx].matchedCommitID = matched.id
                buildGroups[gIdx].matchSource = .commitMessage
                buildGroups[gIdx].extractedBuildNote = matched.perBuildNotes[bNum]
                commitIndexToLinkedBuilds[cIdx, default: []].append(group.id)
                continue
            }

            // Priority 2: Exact "commit" field in verification.json (e.g., CI-built native-build23)
            if let exactSHA = group.verification?.exactCommitSHA,
               let cIdx = findCommitIndex(matchingSHA: exactSHA) {
                let matched = commits[cIdx]
                buildGroups[gIdx].matchedCommitID = matched.id
                buildGroups[gIdx].matchSource = .verificationCommit
                commitIndexToLinkedBuilds[cIdx, default: []].append(group.id)
                continue
            }

            // Priority 3: Baseline SHA from verification.json ("git_head" / "source_commit")
            if let baseSHA = group.verification?.baselineCommitSHA,
               let cIdx = findCommitIndex(matchingSHA: baseSHA) {
                buildGroups[gIdx].matchedCommitID = commits[cIdx].id
                buildGroups[gIdx].matchSource = .baselineCommit
                continue
            }

            // Priority 4: Nearest preceding commit on this branch by timestamp
            // (Commits are ordered newest-first; find first commit with commitDate <= modifiedDate + 2h,
            // or otherwise the closest commit in time.)
            let targetTime = group.modifiedDate.timeIntervalSince1970
            let candidatePool = commits.enumerated().filter { $0.element.isBranchUnique }
            let pool = candidatePool.isEmpty ? Array(commits.enumerated()) : candidatePool

            if let preceding = pool.first(where: { $0.element.commitDate.timeIntervalSince1970 <= targetTime + 7200 }) {
                buildGroups[gIdx].matchedCommitID = preceding.element.id
                buildGroups[gIdx].matchSource = .nearestTimestamp
            } else if let closest = pool.min(by: {
                abs($0.element.commitDate.timeIntervalSince1970 - targetTime)
                    < abs($1.element.commitDate.timeIntervalSince1970 - targetTime)
            }) {
                buildGroups[gIdx].matchedCommitID = closest.element.id
                buildGroups[gIdx].matchSource = .nearestTimestamp
            }
        }

        // Attach exact-linked builds to each commit (already sorted newest build first since buildGroups is sorted)
        for (cIdx, groupIDs) in commitIndexToLinkedBuilds {
            commits[cIdx].linkedBuildIDs = groupIDs
        }
    }

    // MARK: - Streaming SHA-256

    static func computeSHA256(for fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        return try computeSHA256 { try handle.read(upToCount: 1024 * 1024) }
    }

    static func computeSHA256(read: () throws -> Data?) throws -> String {
        var hasher = SHA256()
        while let chunk = try autoreleasepool(invoking: read), !chunk.isEmpty {
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}
