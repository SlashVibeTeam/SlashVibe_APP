import Darwin
import os
import Foundation
import SlashVibeDomain

/// Engine resolution adapter (BYOR). Candidate order: the PATH harvested from the user's shell → common install directories.
/// The PATH inherited by a GUI app holds only the system directories, so the terminal's PATH is harvested from `$SHELL`, the
/// same way VS Code does: an interactive login shell (`-i -l`) first, because nvm, fnm, volta, conda and the Node tarball's
/// `~/.local/bin` are usually added in `~/.zshrc`, which a non-interactive zsh never reads; then a plain login shell (`-l`)
/// when the interactive one fails, then the host PATH. Version probing runs `<engine> --version`, with a timeout.
/// The PATH is harvested once and cached for the host run (including the fallback -- a bad rc file should not make every
/// launch wait out the full timeout); only `discardPathIfUnresolved` harvests again.
public actor DevicePluginEngineResolver: DevicePluginEngineResolverPort {
    /// Hard timeout for the login-shell harvest and for version probes: hang scenarios such as a bad rc file or the Rosetta
    /// first-launch dialog are closed out by it.
    private static let subprocessTimeoutSeconds: TimeInterval = 3
    /// The interactive rc file runs version-manager and framework init (nvm, oh-my-zsh) that routinely takes over a second on a
    /// cold start; 10 s matches VS Code's shell-environment timeout. Paid at most once per harvest, and only when the rc hangs.
    private static let interactiveHarvestTimeoutSeconds: TimeInterval = 10
    /// Common install directories added after PATH: Apple Silicon and Intel Homebrew prefixes, and `~/.local/bin`, where the
    /// official Node tarball and pipx-style installers put binaries -- reached even when the shell harvest fails.
    private static let defaultFallbackDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true).path,
    ]
    /// The probe subprocess keeps at most this much stdout; probe and PATH output are far smaller.
    private static let stdoutCaptureLimit = 64 * 1024

    private let fileManager: FileManager
    private let fallbackDirectories: [String]
    /// Fixed search paths (injected by tests): once set, no shell harvesting is done.
    private let searchPathOverride: String?
    /// The shell the PATH is harvested from; `$SHELL` unless a test injects a stand-in.
    private let shellPath: String
    /// Shared by concurrent callers so plugins starting together at launch spawn one harvest, not one each.
    private var searchPathTask: Task<String, Never>?
    /// Engines found when they were last looked for. Any other engine may have been installed after the PATH was harvested.
    private var resolved: Set<DevicePluginEngineRequirement> = []

    public init(
        fileManager: FileManager = .default,
        searchPathOverride: String? = nil,
        fallbackDirectories: [String]? = nil,
        shellPath: String? = nil
    ) {
        self.fileManager = fileManager
        self.searchPathOverride = searchPathOverride
        self.fallbackDirectories = fallbackDirectories ?? Self.defaultFallbackDirectories
        self.shellPath = shellPath ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    public func resolve(_ requirement: DevicePluginEngineRequirement) async -> DevicePluginEngineResolution {
        let resolution = await search(for: requirement)
        if case .failed = resolution {
            resolved.remove(requirement)
        } else {
            resolved.insert(requirement)
        }
        return resolution
    }

    public func discardPathIfUnresolved(_ requirement: DevicePluginEngineRequirement) {
        guard !resolved.contains(requirement) else { return }
        // Harvested now, not at the next use: a recognition plugin launches nothing when it is turned on, and its next dictation
        // would wait for the user's rc files.
        if searchPathOverride == nil { searchPathTask = harvestTask() }
    }

    private func search(for requirement: DevicePluginEngineRequirement) async -> DevicePluginEngineResolution {
        let executableNames: [String]
        switch requirement.kind {
        case .node:
            executableNames = ["node"]
        case .python:
            // python3 is the canonical name on macOS and Homebrew; python is the fallback (user-installed environments).
            executableNames = ["python3", "python"]
        }
        var bestFoundVersion: String?
        for directory in await searchDirectories() {
            for name in executableNames {
                let candidate = directory.appendingPathComponent(name, isDirectory: false)
                guard isExecutableFile(candidate) else { continue }
                guard let minimumVersion = requirement.minimumVersion else {
                    return .resolved(executablePath: candidate.path)
                }
                guard let output = await Self.probeVersion(
                    executablePath: candidate.path,
                    timeout: Self.subprocessTimeoutSeconds) else { continue }
                if requirement.isSatisfied(byInstalledVersion: output) {
                    return .resolved(executablePath: candidate.path)
                }
                if bestFoundVersion == nil {
                    bestFoundVersion = Self.leadingVersionText(in: output) ?? output
                }
            }
        }
        if let foundVersion = bestFoundVersion {
            return .failed(.versionUnmet(requirement: requirement, foundVersion: foundVersion))
        }
        return .failed(.notFound(requirement: requirement))
    }

    public func pathEnvironment() async -> String {
        if let searchPathOverride {
            return searchPathOverride
        }
        if let searchPathTask {
            return await searchPathTask.value
        }
        let task = harvestTask()
        searchPathTask = task
        return await task.value
    }

    private func harvestTask() -> Task<String, Never> {
        Task { [shellPath] in await Self.harvestSearchPath(shellPath: shellPath) }
    }

    private func searchDirectories() async -> [URL] {
        var seen = Set<String>()
        var directories: [URL] = []
        for component in await pathEnvironment().split(separator: ":") {
            let url = URL(fileURLWithPath: String(component), isDirectory: true)
            if seen.insert(url.standardizedFileURL.path).inserted {
                directories.append(url)
            }
        }
        for path in fallbackDirectories where !seen.contains(path) {
            directories.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        return directories
    }

    private func isExecutableFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: url.path)
    }

    // MARK: - PATH harvesting

    /// Interactive login shell → login shell → host PATH. Each step down is logged with its reason, because the plugin page
    /// only sees the resulting notFound and cannot tell a missing engine from a PATH that was never harvested.
    private static func harvestSearchPath(shellPath: String) async -> String {
        let interactive = await harvestPath(
            shellPath: shellPath, modeArguments: ["-i", "-l"], timeout: interactiveHarvestTimeoutSeconds)
        switch interactive {
        case .success(let path):
            return path
        case .failure(let reason):
            SlashVibeLog.log(
                "pluginEngine.path interactive shell harvest failed shell=\(shellPath) reason=\(reason); trying login shell",
                category: .devicePlugin, level: .warning)
        }
        let login = await harvestPath(
            shellPath: shellPath, modeArguments: ["-l"], timeout: subprocessTimeoutSeconds)
        switch login {
        case .success(let path):
            return path
        case .failure(let reason):
            SlashVibeLog.log(
                "pluginEngine.path login shell harvest failed shell=\(shellPath) reason=\(reason); using host PATH",
                category: .devicePlugin, level: .error)
            return ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        }
    }

    private struct HarvestFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Extracts PATH between sentinels, so whatever the rc files print around it does not pollute the value. The exit status is
    /// not consulted: a complete sentinel pair proves the command ran, and an rc file can leave a non-zero status behind.
    private static func harvestPath(
        shellPath: String,
        modeArguments: [String],
        timeout: TimeInterval
    ) async -> Result<String, HarvestFailure> {
        let marker = "__SVPATH__"
        let command = "printf '\(marker)%s\(marker)' \"$PATH\""
        let outcome = await runSubprocess(
            executablePath: shellPath, arguments: modeArguments + ["-c", command], timeout: timeout)
        let output: String
        switch outcome {
        case .exited(_, let stdout):
            output = stdout
        case .spawnFailed(let code):
            return .failure(HarvestFailure(description: "spawnFailed errno=\(code)"))
        case .timedOut:
            return .failure(HarvestFailure(description: "timedOut after \(Int(timeout))s"))
        }
        guard let start = output.range(of: marker),
              let end = output.range(of: marker, range: start.upperBound..<output.endIndex) else {
            return .failure(HarvestFailure(description: "noSentinel"))
        }
        let path = String(output[start.upperBound..<end.lowerBound])
        return path.isEmpty ? .failure(HarvestFailure(description: "emptyPath")) : .success(path)
    }

    // MARK: - Subprocess probing

    /// The raw stdout of `<engine> --version` (after trim); a non-zero exit, a spawn failure and a timeout all give nil.
    private static func probeVersion(executablePath: String, timeout: TimeInterval) async -> String? {
        guard case .exited(let status, let stdout) = await runSubprocess(
            executablePath: executablePath, arguments: ["--version"], timeout: timeout), status == 0 else {
            return nil
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func leadingVersionText(in probeOutput: String) -> String? {
        guard let match = probeOutput.firstMatch(of: /\d+(?:\.\d+)*/) else { return nil }
        return String(match.output)
    }

    private enum SubprocessOutcome: Sendable {
        /// `status` is the raw wait status: 0 means exited with code 0.
        case exited(status: Int32, stdout: String)
        case spawnFailed(errno: Int32)
        case timedOut
    }

    /// Runs a probe in a new session (`POSIX_SPAWN_SETSID`) with stdin and stderr on /dev/null. Without a controlling terminal
    /// an interactive shell cannot stop on terminal access -- launched from a terminal, `zsh -i` is suspended with SIGTTIN/SIGTTOU
    /// and never prints -- and an rc file that reads input gets EOF at once. The child leads its own process group, so the timeout
    /// SIGKILLs the whole group: an interactive shell ignores SIGTERM, and a background job its rc started would otherwise keep
    /// the stdout pipe open. The caller is answered by whichever of exit and timeout comes first and never waits on the reader,
    /// so a descendant that left the group and still holds stdout costs one blocked GCD thread, not a hung plugin launch.
    private static func runSubprocess(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> SubprocessOutcome {
        let child: (pid: pid_t, stdout: Int32)
        switch spawnInNewSession(executablePath: executablePath, arguments: arguments) {
        case .success(let spawned):
            child = spawned
        case .failure(let error):
            return .spawnFailed(errno: error.code)
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<SubprocessOutcome, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answerOnce: @Sendable (SubprocessOutcome) -> Bool = { outcome in
                let isFirst = answered.withLock { isAnswered in
                    defer { isAnswered = true }
                    return !isAnswered
                }
                if isFirst {
                    continuation.resume(returning: outcome)
                }
                return isFirst
            }
            DispatchQueue.global(qos: .utility).async {
                _ = answerOnce(readUntilExit(pid: child.pid, stdout: child.stdout))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                if answerOnce(.timedOut) {
                    // The reader has not answered, so it has not reaped the child and the group id is still this child's.
                    kill(-child.pid, SIGKILL)
                }
            }
        }
    }

    private struct SpawnError: Error {
        let code: Int32
    }

    private static func spawnInNewSession(
        executablePath: String,
        arguments: [String]
    ) -> Result<(pid: pid_t, stdout: Int32), SpawnError> {
        var pipeDescriptors: [Int32] = [-1, -1]
        guard pipe(&pipeDescriptors) == 0 else { return .failure(SpawnError(code: errno)) }
        let (readEnd, writeEnd) = (pipeDescriptors[0], pipeDescriptors[1])
        // Keeps both ends out of processes spawned concurrently elsewhere in the app: a leaked write end would hold the pipe open.
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = ([executablePath] + arguments).map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executablePath, &fileActions, &attributes, argv, envp)
        close(writeEnd)
        guard result == 0 else {
            close(readEnd)
            return .failure(SpawnError(code: result))
        }
        return .success((pid, readEnd))
    }

    /// Reads stdout to EOF (keeping the first `stdoutCaptureLimit` bytes and draining the rest, so a noisy child never blocks on
    /// a full pipe), then reaps the child. Blocks; the timeout unblocks it by killing the child's process group.
    private static func readUntilExit(pid: pid_t, stdout: Int32) -> SubprocessOutcome {
        var captured = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(stdout, $0.baseAddress, $0.count) }
            if count > 0 {
                if captured.count < stdoutCaptureLimit {
                    captured.append(contentsOf: buffer[0..<min(count, stdoutCaptureLimit - captured.count)])
                }
            } else if count == 0 || errno != EINTR {
                break
            }
        }
        close(stdout)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        return .exited(status: status, stdout: String(decoding: captured, as: UTF8.self))
    }
}
