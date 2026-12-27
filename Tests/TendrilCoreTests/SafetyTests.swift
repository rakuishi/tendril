import Foundation
import Testing
@testable import TendrilCore

@Suite struct SafetyTests {
    /// 設定に書かれたコマンドを、状態を調べるだけで動かさない
    @Test func fsmonitorCommandIsNotRun() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first"); try s.write("a.txt", "2\n")
        let script = s.root + "/monitor.sh", marker = s.root + "/ran"
        try "#!/bin/sh\ntouch '\(marker)'\nexit 1\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        try s.git("config", "core.fsmonitor", script)

        let client = GitClient()
        let status = try await client.status(in: s.repo)
        #expect(status.changedFileCount == 1)
        _ = try await client.stage(status.files, in: s.repo)
        #expect(!FileManager.default.fileExists(atPath: marker))
        // 無効にしなければ動くこと（この確認自体が正しいこと）
        try s.git("status")
        #expect(FileManager.default.fileExists(atPath: marker))
    }

    @Test func errorNamesTheCommandNotTheOption() {
        let error = GitError(arguments: ["--no-pager", "-c", "core.fsmonitor=false", "fetch", "-q"], exitCode: 1, stderr: "x")
        #expect(error.localizedDescription.contains("git fetch"))
    }
}
