import Foundation

enum GitServiceError: LocalizedError {
    case notAGitRepository(URL)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAGitRepository(let url):
            return "目录不是有效的 Git 仓库：\(url.path)"
        case .commandFailed(let detail):
            return "执行 Git 命令失败：\(detail)"
        }
    }
}

struct GitBranchData: Sendable {
    let activeBranch: String
    let selectedBranch: String
    let availableBranches: [String]
    let baseBranchName: String?
    let mergeBaseHash: String?
    let commits: [GitCommit]
}

enum GitService {
    private static let gitExecutable = URL(fileURLWithPath: "/usr/bin/git")

    static func runGit(_ arguments: [String], in repoURL: URL) throws -> String {
        let process = Process()
        process.executableURL = gitExecutable
        process.currentDirectoryURL = repoURL
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        // Drain stdout and stderr concurrently to avoid 64KB pipe buffer deadlocks
        var stdoutData = Data()
        var stderrData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""

        if process.terminationStatus != 0 {
            throw GitServiceError.commandFailed(
                stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "git \(arguments.joined(separator: " ")) (exit \(process.terminationStatus))"
                    : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return stdout
    }

    static func loadBranchData(in repoURL: URL, targetBranch: String?) throws -> GitBranchData {
        // Verify repo
        let topLevel = try? runGit(["rev-parse", "--show-toplevel"], in: repoURL)
        guard topLevel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw GitServiceError.notAGitRepository(repoURL)
        }

        let activeBranch = (try? runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: repoURL))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "HEAD"

        let branchesRaw = (try? runGit(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"],
            in: repoURL
        )) ?? ""

        var availableBranches = branchesRaw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if !availableBranches.contains(activeBranch) && activeBranch != "HEAD" {
            availableBranches.insert(activeBranch, at: 0)
        }

        let selectedBranch: String
        if let targetBranch, availableBranches.contains(targetBranch) {
            selectedBranch = targetBranch
        } else {
            selectedBranch = activeBranch
        }

        // Detect base branch for branch-only commit range
        var baseBranchName: String?
        var mergeBaseHash: String?
        let baseCandidates = ["main", "master", "origin/main", "origin/master"]
            .filter { $0 != selectedBranch }

        for candidate in baseCandidates {
            if let mb = try? runGit(["merge-base", candidate, selectedBranch], in: repoURL) {
                let trimmed = mb.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    baseBranchName = candidate
                    mergeBaseHash = trimmed
                    break
                }
            }
        }

        // Collect set of commit SHAs strictly on this branch since merge-base
        var branchUniqueSet = Set<String>()
        if let mergeBaseHash {
            let uniqueRaw = (try? runGit(
                ["rev-list", "\(mergeBaseHash)..\(selectedBranch)"],
                in: repoURL
            )) ?? ""
            for line in uniqueRaw.components(separatedBy: .newlines) {
                let sha = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sha.isEmpty {
                    branchUniqueSet.insert(sha)
                }
            }
        }

        // Fetch up to max(branchUniqueCount + 80, 300) commits so we get all branch commits + generous history
        let maxCount = max(branchUniqueSet.count + 100, 300)
        let format = "%x1e%H%x1f%h%x1f%cI%x1f%aI%x1f%an%x1f%s%x1f%b"
        let logOutput = try runGit(
            ["log", selectedBranch, "--max-count=\(maxCount)", "--format=\(format)"],
            in: repoURL
        )

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        let isoFractionalFormatter = ISO8601DateFormatter()
        isoFractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        func parseISO(_ raw: String) -> Date {
            isoFormatter.date(from: raw)
                ?? isoFractionalFormatter.date(from: raw)
                ?? Date(timeIntervalSince1970: 0)
        }

        var commits: [GitCommit] = []
        let records = logOutput.components(separatedBy: "\u{1e}")
        for record in records {
            let trimmedRecord = record.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRecord.isEmpty { continue }
            let fields = record.components(separatedBy: "\u{1f}")
            guard fields.count >= 6 else { continue }

            let fullHash = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fullHash.isEmpty else { continue }

            let shortHash = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let commitDate = parseISO(fields[2].trimmingCharacters(in: .whitespacesAndNewlines))
            let authorDate = parseISO(fields[3].trimmingCharacters(in: .whitespacesAndNewlines))
            let authorName = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = fields[5].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = fields.count > 6 ? fields[6].trimmingCharacters(in: .whitespacesAndNewlines) : ""

            let isUnique = mergeBaseHash == nil ? true : branchUniqueSet.contains(fullHash)
            let (mentionedBuilds, perBuildNotes) = extractBuildMentions(subject: subject, body: body)

            commits.append(
                GitCommit(
                    id: fullHash,
                    shortHash: shortHash,
                    subject: subject,
                    body: body,
                    authorName: authorName,
                    commitDate: commitDate,
                    authorDate: authorDate,
                    isBranchUnique: isUnique,
                    mentionedBuildNumbers: mentionedBuilds,
                    perBuildNotes: perBuildNotes
                )
            )
        }

        return GitBranchData(
            activeBranch: activeBranch,
            selectedBranch: selectedBranch,
            availableBranches: availableBranches,
            baseBranchName: baseBranchName,
            mergeBaseHash: mergeBaseHash,
            commits: commits
        )
    }

    static func loadCommitStat(in repoURL: URL, sha: String) throws -> CommitStatSummary {
        let output = try runGit(
            ["show", "--stat=120", "--format=", sha],
            in: repoURL
        )

        var files: [CommitFileChange] = []
        var summaryLine = ""

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let pipeIndex = line.firstIndex(of: "|") {
                let path = line[..<pipeIndex].trimmingCharacters(in: .whitespaces)
                let stat = line[line.index(after: pipeIndex)...].trimmingCharacters(in: .whitespaces)
                files.append(CommitFileChange(id: path, path: path, statText: stat))
            } else if line.contains("changed") || line.contains("insertion") || line.contains("deletion") {
                summaryLine = line
            }
        }

        return CommitStatSummary(filesChanged: files, summaryLine: summaryLine)
    }

    // MARK: - Build Number & Per-Build Note Parsing

    static func extractBuildMentions(subject: String, body: String) -> ([Int], [Int: String]) {
        var found = Set<Int>()
        var notes: [Int: String] = [:]

        // Parse subject first
        collectBuildNumbers(from: subject, into: &found)

        // Parse body bullet blocks (handling multi-line bullets like Builds 102-104)
        let rawLines = body.components(separatedBy: .newlines)
        var bulletBlocks: [String] = []
        var currentBlock = ""

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !currentBlock.isEmpty {
                    bulletBlocks.append(currentBlock)
                    currentBlock = ""
                }
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if !currentBlock.isEmpty {
                    bulletBlocks.append(currentBlock)
                }
                currentBlock = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if !currentBlock.isEmpty && (line.hasPrefix("  ") || line.hasPrefix("\t")) {
                currentBlock += " " + trimmed
            } else {
                if !currentBlock.isEmpty {
                    bulletBlocks.append(currentBlock)
                    currentBlock = ""
                }
                bulletBlocks.append(trimmed)
            }
        }
        if !currentBlock.isEmpty {
            bulletBlocks.append(currentBlock)
        }

        // Check each block for leading "Build X:" or "Builds X-Y:" notes
        let leadingRangeRegex = try? NSRegularExpression(
            pattern: #"^Builds?\s+(\d+)\s*[-–~]\s*(\d+)\s*[:：]\s*(.+)$"#,
            options: [.caseInsensitive]
        )
        let leadingSlashRegex = try? NSRegularExpression(
            pattern: #"^Builds?\s+(\d+)\s*/\s*(\d+)\s*[:：]\s*(.+)$"#,
            options: [.caseInsensitive]
        )
        let leadingSingleRegex = try? NSRegularExpression(
            pattern: #"^Build\s+#?(\d+)\s*[:：]\s*(.+)$"#,
            options: [.caseInsensitive]
        )

        for block in bulletBlocks {
            let ns = block as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            if let match = leadingRangeRegex?.firstMatch(in: block, range: fullRange),
               let start = Int(ns.substring(with: match.range(at: 1))),
               let end = Int(ns.substring(with: match.range(at: 2))),
               end >= start, end - start <= 40 {
                let noteText = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                for num in start...end {
                    found.insert(num)
                    if notes[num] == nil { notes[num] = noteText }
                }
                continue
            }

            if let match = leadingSlashRegex?.firstMatch(in: block, range: fullRange),
               let first = Int(ns.substring(with: match.range(at: 1))),
               let second = Int(ns.substring(with: match.range(at: 2))) {
                let noteText = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                found.insert(first)
                found.insert(second)
                if notes[first] == nil { notes[first] = noteText }
                if notes[second] == nil { notes[second] = noteText }
                continue
            }

            if let match = leadingSingleRegex?.firstMatch(in: block, range: fullRange),
               let num = Int(ns.substring(with: match.range(at: 1))) {
                let noteText = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                found.insert(num)
                if notes[num] == nil { notes[num] = noteText }
                continue
            }
        }

        // If subject itself didn't list a range/build, check body for explicit mentions only when subject had none
        // (avoids pulling in historical references like "Reused Build 84 runtime" from body prose)
        if found.isEmpty {
            // Check only explicit "Build <N> IPA/ZIP" or "for Build <N>" in body if subject had no builds
            let bodyBuildRegex = try? NSRegularExpression(
                pattern: #"\b(?:Build\s+(\d+)\s+(?:IPA|ZIP)|for\s+Build\s+(\d+))"#,
                options: [.caseInsensitive]
            )
            let ns = body as NSString
            let matches = bodyBuildRegex?.matches(in: body, range: NSRange(location: 0, length: ns.length)) ?? []
            for m in matches {
                for idx in 1...2 {
                    let r = m.range(at: idx)
                    if r.location != NSNotFound, let num = Int(ns.substring(with: r)) {
                        found.insert(num)
                    }
                }
            }
        }

        let sortedBuilds = found.sorted(by: >)
        return (sortedBuilds, notes)
    }

    private static func collectBuildNumbers(from text: String, into found: inout Set<Int>) {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // 1. Ranges: "Builds 116-123"
        if let regex = try? NSRegularExpression(pattern: #"\bBuilds?\s+(\d+)\s*[-–~]\s*(\d+)\b"#, options: [.caseInsensitive]) {
            for m in regex.matches(in: text, range: fullRange) {
                if let start = Int(ns.substring(with: m.range(at: 1))),
                   let end = Int(ns.substring(with: m.range(at: 2))),
                   end >= start, end - start <= 50 {
                    for n in start...end { found.insert(n) }
                }
            }
        }

        // 2. Slash pairs: "Build 87/88"
        if let regex = try? NSRegularExpression(pattern: #"\bBuilds?\s+(\d+)\s*/\s*(\d+)\b"#, options: [.caseInsensitive]) {
            for m in regex.matches(in: text, range: fullRange) {
                if let a = Int(ns.substring(with: m.range(at: 1))) { found.insert(a) }
                if let b = Int(ns.substring(with: m.range(at: 2))) { found.insert(b) }
            }
        }

        // 3. Single build: "Build 109", "(Build 30)", "build to 50", "version 0.2.0 build 8"
        let singlePatterns = [
            #"\bBuild\s+#?(\d+)\b"#,
            #"\bbuild\s+to\s+(\d+)\b"#,
            #"\bversion\s+[0-9.]+\s+build\s+(\d+)\b"#
        ]
        for pattern in singlePatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                for m in regex.matches(in: text, range: fullRange) {
                    if let num = Int(ns.substring(with: m.range(at: 1))) {
                        found.insert(num)
                    }
                }
            }
        }
    }
}
