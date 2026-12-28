import Foundation
import Testing
@testable import TendrilCore

@Suite struct GitRunnerTests {
    private func sh(_ script: String, input: Data? = nil) async throws -> String {
        String(decoding: try await GitRunner.execute("/bin/sh", ["-c", script], input: input, in: "/tmp"), as: UTF8.self)
    }

    private func failure(_ script: String) async -> GitError? {
        do { _ = try await sh(script); return nil } catch { return error as? GitError }
    }

    private func check(_ i: Int) async throws {
        switch i % 3 {
        case 0:
            let output = try await sh("echo \(i)")
            #expect(output == "\(i)\n")
        case 1:
            let output = try await sh("cat", input: Data("in\(i)".utf8))
            #expect(output == "in\(i)")
        default:
            let error = await failure("echo e\(i) >&2; exit \(i % 100 + 1)")
            #expect(error?.exitCode == Int32(i % 100 + 1))
            #expect(error?.stderr == "e\(i)\n")
        }
    }

    /// 同時に動かしても、出力・終了コード・入力が、ほかの呼び出しと混ざらない
    @Test func manyAtOnceKeepTheirResults() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<150 { group.addTask { try await check(i) } }
            try await group.waitForAll()
        }
    }

    /// 出力を閉じてから少し動き続けるものも、終わるまで待つ
    @Test func waitsForExitAfterOutputCloses() async throws {
        let error = await failure("exec >&- 2>&-; sleep 0.2; exit 7")
        #expect(error?.exitCode == 7)
    }

    @Test func largeOutputDoesNotBlock() async throws {
        let output = try await sh("head -c 3000000 /dev/zero | tr '\\0' x; head -c 3000000 /dev/zero >&2")
        #expect(output.count == 3_000_000)
    }

    @Test func cancelEndsQuickly() async throws {
        let clock = ContinuousClock(), start = clock.now
        let running = (0..<4).map { _ in Task { try await GitRunner.execute("/bin/sleep", ["20"], in: "/tmp") } }
        try await Task.sleep(for: .milliseconds(200))
        running.forEach { $0.cancel() }
        for task in running { await #expect(throws: CancellationError.self) { try await task.value } }
        #expect(clock.now - start < .seconds(10))
    }

    @Test func missingExecutableFails() async {
        await #expect(throws: (any Error).self) { try await GitRunner.execute("/nonexistent/git", [], in: "/tmp") }
    }
}
