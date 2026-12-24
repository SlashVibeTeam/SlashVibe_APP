import Foundation
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// Behavior surface of the engine resolver (BYOR): PATH-ordered candidates, `--version` probing and version comparison,
/// no probing when no version is declared. Candidate paths are fixed by injection, or harvested from a stand-in shell script
/// (the user's real shell and rc files are host environment, not pinned in tests).
@Suite
struct DevicePluginEngineResolverTests {
    /// Creates a temporary bin directory and puts a fake engine script in it.
    private func makeBinDirectory(scripts: [String: String]) throws -> URL {
        let bin = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-engine-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in scripts {
            let url = bin.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return bin
    }

    private func makeResolver(searchPath: String) -> DevicePluginEngineResolver {
        DevicePluginEngineResolver(searchPathOverride: searchPath, fallbackDirectories: [])
    }

    @Test
    func resolvesFirstExecutableOnPathWithoutProbingWhenNoVersionDeclared() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-engine-probe-marker-\(UUID().uuidString)")
        let bin = try makeBinDirectory(scripts: [
            "node": #"if [ "$1" = "--version" ]; then touch "\#(marker.path)"; fi; echo v22.11.0"#,
        ])
        defer { try? FileManager.default.removeItem(at: bin) }
        let resolver = makeResolver(searchPath: bin.path)

        let requirement = DevicePluginEngineRequirement(kind: .node, minimumVersion: nil)
        let resolution = await resolver.resolve(requirement)

        #expect(resolution == .resolved(executablePath: bin.appendingPathComponent("node").path))
        // No version declared means no probing: a needless subprocess spawn is pure overhead.
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func versionProbeSatisfiesAndRejects() async throws {
        let oldBin = try makeBinDirectory(scripts: ["node": "echo v18.20.4"])
        let newBin = try makeBinDirectory(scripts: ["node": "echo v22.11.0"])
        defer {
            try? FileManager.default.removeItem(at: oldBin)
            try? FileManager.default.removeItem(at: newBin)
        }
        let requirement = DevicePluginEngineRequirement(kind: .node, minimumVersion: "22")

        // There is only this one candidate and its version is too low: versionUnmet carries the measured version.
        let onlyOld = makeResolver(searchPath: oldBin.path)
        let low = await onlyOld.resolve(requirement)
        #expect(low == .failed(.versionUnmet(requirement: requirement, foundVersion: "18.20.4")))

        // When the first candidate does not satisfy, keep looking further: with old and new coexisting, the new usable version is used.
        let both = makeResolver(searchPath: "\(oldBin.path):\(newBin.path)")
        let recovered = await both.resolve(requirement)
        #expect(recovered == .resolved(executablePath: newBin.appendingPathComponent("node").path))

        // The new version comes first and is hit directly.
        let reversed = makeResolver(searchPath: "\(newBin.path):\(oldBin.path)")
        let high = await reversed.resolve(requirement)
        #expect(high == .resolved(executablePath: newBin.appendingPathComponent("node").path))
    }

    @Test
    func pythonProbesPython3FirstAndParsesPrefixedOutput() async throws {
        let bin = try makeBinDirectory(scripts: ["python3": "echo 'Python 3.12.1 (main)'"])
        defer { try? FileManager.default.removeItem(at: bin) }
        let resolver = makeResolver(searchPath: bin.path)

        let resolution = await resolver.resolve(
            DevicePluginEngineRequirement(kind: .python, minimumVersion: "3.12"))

        #expect(resolution == .resolved(executablePath: bin.appendingPathComponent("python3").path))
    }

    @Test
    func missingEngineReportsNotFound() async throws {
        let bin = try makeBinDirectory(scripts: [:])
        defer { try? FileManager.default.removeItem(at: bin) }
        let resolver = makeResolver(searchPath: bin.path)

        let resolution = await resolver.resolve(
            DevicePluginEngineRequirement(kind: .node, minimumVersion: "22"))

        #expect(resolution == .failed(.notFound(requirement: .init(kind: .node, minimumVersion: "22"))))
    }

    @Test
    func hangingProbeTimesOutAndFallsThrough() async throws {
        // Probe hangs and ignores SIGTERM, with a child holding stdout: after the timeout skip that candidate and look for the next.
        let hungBin = try makeBinDirectory(scripts: ["node": "trap '' TERM; sleep 30"])
        let liveBin = try makeBinDirectory(scripts: ["node": "echo v22.0.0"])
        defer {
            try? FileManager.default.removeItem(at: hungBin)
            try? FileManager.default.removeItem(at: liveBin)
        }
        let resolver = DevicePluginEngineResolver(
            searchPathOverride: "\(hungBin.path):\(liveBin.path)",
            fallbackDirectories: [])

        let resolution = await resolver.resolve(
            DevicePluginEngineRequirement(kind: .node, minimumVersion: "22"))

        #expect(resolution == .resolved(executablePath: liveBin.appendingPathComponent("node").path))
    }

    // MARK: - PATH harvested from the user's shell

    /// A stand-in for `$SHELL`: runs its `-c` command with a PATH chosen by mode, the way zsh reads `~/.zshrc` only when
    /// interactive. `interactive` / `login` are shell snippets run before the command for each mode.
    private func makeShell(interactive: String, login: String) throws -> URL {
        let directory = try makeBinDirectory(scripts: [
            "fake-shell": """
            for last; do :; done
            case "$1" in
              -i) \(interactive) ;;
              *) \(login) ;;
            esac
            export PATH
            eval "$last"
            """,
        ])
        return directory.appendingPathComponent("fake-shell")
    }

    @Test
    func engineOnPathAddedOnlyByInteractiveRcIsFound() async throws {
        // Real case: Node in ~/.local/bin, added to PATH only in ~/.zshrc, was reported notFound.
        let rcBin = try makeBinDirectory(scripts: ["node": "echo v22.14.0"])
        let profileBin = try makeBinDirectory(scripts: [:])
        let shell = try makeShell(interactive: "PATH='\(rcBin.path)'", login: "PATH='\(profileBin.path)'")
        defer {
            try? FileManager.default.removeItem(at: rcBin)
            try? FileManager.default.removeItem(at: profileBin)
            try? FileManager.default.removeItem(at: shell.deletingLastPathComponent())
        }
        let resolver = DevicePluginEngineResolver(fallbackDirectories: [], shellPath: shell.path)

        let resolution = await resolver.resolve(DevicePluginEngineRequirement(kind: .node, minimumVersion: "22.4"))

        #expect(resolution == .resolved(executablePath: rcBin.appendingPathComponent("node").path))
    }

    @Test
    func engineIsStillFoundWhenInteractiveRcBreaks() async throws {
        // An rc that exits early (e.g. `exec tmux` without a terminal) must not cost the engines the login PATH reaches.
        let profileBin = try makeBinDirectory(scripts: ["node": "echo v22.14.0"])
        let shell = try makeShell(interactive: "echo rc noise; exit 1", login: "PATH='\(profileBin.path)'")
        defer {
            try? FileManager.default.removeItem(at: profileBin)
            try? FileManager.default.removeItem(at: shell.deletingLastPathComponent())
        }
        let resolver = DevicePluginEngineResolver(fallbackDirectories: [], shellPath: shell.path)

        let resolution = await resolver.resolve(DevicePluginEngineRequirement(kind: .node, minimumVersion: "22"))

        #expect(resolution == .resolved(executablePath: profileBin.appendingPathComponent("node").path))
    }

    @Test
    func engineIsFoundWhenAppWasLaunchedFromATerminal() async throws {
        // With a controlling terminal an interactive zsh is suspended on terminal access and never prints its PATH; the
        // harvest shell must run without one. Only bites when the test run itself has a terminal (e.g. run from Terminal).
        let rcBin = try makeBinDirectory(scripts: ["node": "echo v22.14.0"])
        let shell = try makeShell(
            interactive: "if (exec 3</dev/tty) 2>/dev/null; then exit 1; fi; PATH='\(rcBin.path)'",
            login: "PATH=/var/empty")
        defer {
            try? FileManager.default.removeItem(at: rcBin)
            try? FileManager.default.removeItem(at: shell.deletingLastPathComponent())
        }
        let resolver = DevicePluginEngineResolver(fallbackDirectories: [], shellPath: shell.path)

        let resolution = await resolver.resolve(DevicePluginEngineRequirement(kind: .node, minimumVersion: "22"))

        #expect(resolution == .resolved(executablePath: rcBin.appendingPathComponent("node").path))
    }

    /// nvm, fnm and volta install into a directory of their own and add it to PATH in the rc file. `missedBefore`: the plugin
    /// already failed to start; otherwise only another plugin harvested the PATH before the engine was installed.
    @Test(.bug(id: "engine-installed-while-the-app-runs-not-found",
               "An engine installed into a new PATH directory was reported missing until the app was relaunched"),
          arguments: [true, false])
    func engineInADirectoryNewlyAddedToTheRcIsFoundOnceTheUserTriesAgain(missedBefore: Bool) async throws {
        let newBin = try makeBinDirectory(scripts: ["node": "echo v22.14.0"])
        let rc = newBin.appendingPathComponent("rc-path")
        try "/var/empty".write(to: rc, atomically: true, encoding: .utf8)
        let shell = try makeShell(interactive: "PATH=$(/bin/cat '\(rc.path)')", login: "PATH=/var/empty")
        defer {
            try? FileManager.default.removeItem(at: newBin)
            try? FileManager.default.removeItem(at: shell.deletingLastPathComponent())
        }
        let resolver = DevicePluginEngineResolver(fallbackDirectories: [], shellPath: shell.path)
        let requirement = DevicePluginEngineRequirement(kind: .node)
        let found = DevicePluginEngineResolution.resolved(executablePath: newBin.appendingPathComponent("node").path)
        #expect(await resolver.pathEnvironment() == "/var/empty")

        try newBin.path.write(to: rc, atomically: true, encoding: .utf8)
        if missedBefore {
            // A launch the user did not ask for keeps the cached PATH: the rc file does not run again.
            #expect(await resolver.resolve(requirement) == .failed(.notFound(requirement: requirement)))
        }
        await resolver.discardPathIfUnresolved(requirement)
        #expect(await resolver.resolve(requirement) == found)

        // Restarting a plugin whose engine was found does not run the rc file again.
        try "/var/empty".write(to: rc, atomically: true, encoding: .utf8)
        await resolver.discardPathIfUnresolved(requirement)
        #expect(await resolver.resolve(requirement) == found)
    }
}
