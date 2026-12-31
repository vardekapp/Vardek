import AppKit
import EdgeShellKit
import Security
import VardekIPC

/// Launch exactly our child and communicate only through inherited pipe handles.
/// An existing listener is never probed, adopted, or given credentials.
@MainActor
final class DaemonLauncher {
    private var spawned: Process?
    private var session: NativeDaemonClient?

    func start(development: Bool, invalidated: @escaping @Sendable (NativeDaemonClient) -> Void) async throws -> NativeDaemonClient {
        let daemonURL: URL
        let resources: URL
        var childRequirement: SecRequirement?
        var arguments = ["--native-session", "--app-version", Vardek.version]
        if development {
            #if DEBUG
            daemonURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent().appendingPathComponent("EdgeDaemon")
            resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            arguments.append("--development")
            #else
            throw URLError(.unsupportedURL)
            #endif
        } else {
            guard Bundle.main.bundleIdentifier == "com.vardek.app",
                  let executable = Bundle.main.executableURL, let root = Bundle.main.resourceURL else {
                throw URLError(.cannotOpenFile)
            }
            daemonURL = executable.deletingLastPathComponent().appendingPathComponent("EdgeDaemon")
            resources = root
            childRequirement = try NativeDaemonTrust.validatedChildRequirement(app: Bundle.main.bundleURL, daemon: daemonURL)
        }
        arguments += ["--root", resources.path]
        let input = Pipe(), output = Pipe()
        let process = Process()
        process.executableURL = daemonURL
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        // Diagnostics never share the framed response channel.
        process.standardError = FileHandle.standardError
        // Development builds keep the developer's shell; a release child gets only what a Finder launch has.
        if !development { process.environment = ChildEnvironment.sanitized(ProcessInfo.processInfo.environment) }
        // The pinned cdhash was checked against a file, just above, and is checked again after the
        // spawn. Neither covers the moment between, so the kernel is told whom to accept and kills
        // anything else before it runs (ADR 0004).
        if !development { try process.requireAtLaunch(identifier: VardekCodeIdentity.daemonIdentifier) }
        // Nothing is sent to the child and nothing from it is trusted until validateRunningChild passes.
        try process.run()
        do {
            if let childRequirement { try NativeDaemonTrust.validateRunningChild(pid: process.processIdentifier, requirement: childRequirement) }
        } catch {
            // Failed validation: not our daemon, so not trusted to honour SIGTERM either.
            process.killGroup()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            throw error
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        spawned = process
        let client = NativeDaemonClient(input: output.fileHandleForReading, output: input.fileHandleForWriting, invalidated: invalidated)
        session = client
        process.terminationHandler = { _ in client.invalidate() }
        do {
            // Proof is the owned channel to the validated child, not this JSON/status.
            let reply = try await client.request(method: "GET", path: "/api/status")
            guard reply.status == 200, process.isRunning else { throw URLError(.cannotConnectToHost) }
            return client
        } catch {
            stopIfSpawned()
            throw URLError(.cannotConnectToHost)
        }
    }

    /// `quitting`: the shell exits next, so wait here for the child instead of on a timer.
    func stopIfSpawned(quitting: Bool = false) {
        session?.invalidate()
        session = nil
        spawned?.terminate(killingAfter: 2, blocking: quitting)
        spawned = nil
    }
}
