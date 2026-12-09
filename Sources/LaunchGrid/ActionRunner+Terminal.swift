import AppKit
import LaunchGridCore

extension ActionRunner {
    // MARK: Terminal

    /// Writes the job to a `.command` file only the person can read, which deletes itself as
    /// it starts, and opens it in the terminal app chosen in Settings.
    func openInTerminal(_ job: CodeJob) async throws {
        #if APP_STORE
        throw Failure.terminalUnavailable
        #else
        guard !Sandbox.isActive else { throw Failure.terminalUnavailable }
        let command: String
        switch job.program {
        case .shell(let c): command = c
        case .script(let fileName, let arguments):
            let url = try scriptURL(fileName)
            let words = (Self.isAppleScript(url) ? ["/usr/bin/osascript", url.path] : [url.path]) + arguments
            command = words.map(Self.shellQuoted).joined(separator: " ")
        }
        let directory = job.workingDirectory.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        let file = try Self.writeCommandFile(command, directory: directory, argument: job.argument)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let terminal = terminalApp() ?? Self.defaultTerminal
        do {
            _ = try await system.openWith(file, terminal, config)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        // In case the terminal never ran it (it only opened the file, say).
        Task.detached {
            try? await Task.sleep(for: .seconds(60))
            try? FileManager.default.removeItem(at: file)
        }
        #endif
    }

    nonisolated static let defaultTerminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")

    #if !APP_STORE
    nonisolated static func commandFileContents(_ command: String, directory: String, argument: String?) -> String {
        """
        #!/bin/zsh -l
        rm -f -- "$0"
        cd -- \(shellQuoted(directory)) || exit 1
        export LAUNCHGRID_QUERY=\(shellQuoted(argument ?? ""))
        \(command)

        """
    }

    nonisolated static func writeCommandFile(_ command: String, directory: String, argument: String?) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LaunchGrid Commands", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("\(UUID().uuidString).command")
        let data = Data(commandFileContents(command, directory: directory, argument: argument).utf8)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o700]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }
    #endif
}
