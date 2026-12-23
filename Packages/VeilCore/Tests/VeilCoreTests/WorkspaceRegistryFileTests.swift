import Foundation
import Testing
import VeilCore

struct WorkspaceRegistryFileTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("veil-registry-\(UUID().uuidString)")
    }

    @Test func concurrentRunsKeepEachOthersEntries() throws {
        // Each run reads the table, takes a while (probing, spawning), then
        // writes it back with its own entry added, as `veil` does.
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = WorkspaceRegistryFile(directory: directory)
        let runs = 8

        DispatchQueue.concurrentPerform(iterations: runs) { run in
            guard let lock = try? file.lock() else { return }
            defer { lock.unlock() }
            var table = file.load()
            Thread.sleep(forTimeInterval: 0.02)
            table["/project/\(run)"] = .init(host: "127.0.0.1", port: 6700 + run, pid: 100)
            try? file.save(table)
        }

        #expect(file.load().count == runs)
    }

    @Test func savedTableLoadsBack() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = WorkspaceRegistryFile(directory: directory)
        let table: WorkspaceRegistry.Table = ["/p": .init(host: "h", port: 6800, pid: 7)]

        try file.save(table)

        #expect(file.load() == table)
    }

    @Test func missingFileLoadsEmpty() {
        #expect(WorkspaceRegistryFile(directory: temporaryDirectory()).load().isEmpty)
    }

    @Test func stateFilesUseOwnerOnlyPermissions() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = WorkspaceRegistryFile(directory: directory)

        let lock = try file.lock()
        try file.save(["/p": .init(host: "127.0.0.1", port: 6800, pid: 7)])
        lock.unlock()

        func mode(of url: URL) throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let number = try #require(attrs[.posixPermissions] as? NSNumber)
            return number.intValue & 0o777
        }

        #expect(try mode(of: directory) == 0o700)
        #expect(try mode(of: directory.appendingPathComponent("registry.json")) == 0o600)
        #expect(try mode(of: directory.appendingPathComponent("registry.lock")) == 0o600)
    }

    @Test func saveTightensPermissionsOfPreexistingWorldReadableRegistry() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let registryURL = directory.appendingPathComponent("registry.json")
        try Data("{}".utf8).write(to: registryURL)
        #expect(chmod(registryURL.path, 0o644) == 0)

        let file = WorkspaceRegistryFile(directory: directory)
        let updated: WorkspaceRegistry.Table = ["/p": .init(host: "127.0.0.1", port: 6800, pid: 7)]
        try file.save(updated)

        let attrs = try FileManager.default.attributesOfItem(atPath: registryURL.path)
        let number = try #require(attrs[.posixPermissions] as? NSNumber)
        #expect((number.intValue & 0o777) == 0o600)
        #expect(file.load() == updated)
    }

    @Test func stateDirectoryHonorsOnlyAbsoluteXdgStateHome() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(
            WorkspaceRegistryFile.stateDirectory(
                environment: ["XDG_STATE_HOME": "/tmp/custom-state"], home: home
            ).path == "/tmp/custom-state/veil")
        #expect(
            WorkspaceRegistryFile.stateDirectory(
                environment: ["XDG_STATE_HOME": "relative/state"], home: home
            ).path == "/Users/someone/.local/state/veil")
        #expect(
            WorkspaceRegistryFile.stateDirectory(
                environment: ["XDG_STATE_HOME": ""], home: home
            ).path == "/Users/someone/.local/state/veil")
        #expect(
            WorkspaceRegistryFile.stateDirectory(environment: [:], home: home).path
                == "/Users/someone/.local/state/veil")
    }
}
