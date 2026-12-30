import Foundation
import QuietDeskCore

func runMacUpdateDeltaChecks() {
    run("macOS delta preserves changed binaries, deletions, empty directories and permissions") {
        let files = FileManager.default
        let work = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("work/mac-update-delta-checks")
        let fixture = work.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: fixture) }
        let base = fixture.appendingPathComponent("old.app")
        let target = fixture.appendingPathComponent("new.app")
        let restored = fixture.appendingPathComponent("restored.app")
        let patch = fixture.appendingPathComponent("update.qdelta")
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        try files.createDirectory(at: target.appendingPathComponent("empty"), withIntermediateDirectories: true)

        // Incompressible, deterministic contents make a small patch evidence of byte reuse.
        var state: UInt32 = 19
        let binary = Data((0..<196_608).map { _ -> UInt8 in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
        try binary.write(to: base.appendingPathComponent("binary"))
        try Data().write(to: base.appendingPathComponent("removed"))
        var changed = binary
        changed.insert(contentsOf: [1, 2, 3], at: 23_456)
        changed.replaceSubrange(155_555..<155_582, with: [23])
        try changed.write(to: target.appendingPathComponent("binary"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.appendingPathComponent("binary").path)
        try Data(repeating: 3, count: 25_000).write(to: target.appendingPathComponent("added"))
        try MacUpdateDelta.create(from: base, to: target, patch: patch)
        let original = try Data(contentsOf: patch)
        try check(original.count < 100_000, "Delta failed to reuse shifted binary data")
        try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: restored)
        try check(try files.contentsOfDirectory(atPath: restored.path).sorted() == ["added", "binary", "empty"], "Incorrect tree")
        for name in ["added", "binary", "empty"] {
            let result = restored.appendingPathComponent(name), reference = target.appendingPathComponent(name)
            try check(files.contentsEqual(atPath: result.path, andPath: reference.path), "Content changed at \(name)")
            let mode = try files.attributesOfItem(atPath: result.path)[.posixPermissions] as? Int
            let expected = try files.attributesOfItem(atPath: reference.path)[.posixPermissions] as? Int
            try check(mode != nil && mode == expected, "Permissions changed at \(name)")
        }
        try rejects("Delta wrote into its source bundle") {
            try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: base.appendingPathComponent("nested"))
        }
        try rejects("Delta overwrote an existing destination") {
            try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: restored)
        }

        let incomplete = fixture.appendingPathComponent("incomplete.app")
        var tampered = original
        tampered[tampered.startIndex + "QuietDesk-macOS-delta-v1\n".utf8.count + 32] ^= 1 // target tree digest
        for bytes in [tampered, Data(original.dropLast()), original + Data([0])] {
            try bytes.write(to: patch)
            try rejects("Invalid delta accepted") { try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: incomplete) }
            try check(!files.fileExists(atPath: incomplete.path), "Partial output remained")
        }
        try original.write(to: patch)
        try Data([0x7f]).write(to: base.appendingPathComponent("removed"))
        try rejects("Modified base accepted") { try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: incomplete) }
        try files.createSymbolicLink(at: target.appendingPathComponent("link"), withDestinationURL: base)
        try rejects("Generated delta from a tree containing a symlink") {
            try MacUpdateDelta.create(from: base, to: target, patch: patch)
        }
    }
}
