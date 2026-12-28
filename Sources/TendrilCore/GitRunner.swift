import Foundation

public struct GitError: Error, LocalizedError, Sendable {
    public let arguments: [String]
    public let exitCode: Int32
    public let stderr: String

    public var errorDescription: String? {
        let first = stderr.split(separator: "\n").first.map(String.init) ?? String(localized: "exit code \(Int(exitCode))", bundle: #bundle)
        // -c のあとは設定の値なので、git の操作の名前ではない
        let name = arguments.enumerated().first { !$1.hasPrefix("-") && ($0 == 0 || arguments[$0 - 1] != "-c") }?.element
        let command = "git \(name ?? "")"
        return String(localized: "\(command) failed: \(first)", bundle: #bundle)
    }
}

/// `git` コマンドを呼び出す。
public struct GitRunner: Sendable {
    public let executable: String

    public init(executable: String = "/usr/bin/git") {
        self.executable = executable
    }

    /// 同時に動かす git プロセスの数を抑える
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static let environment: [String: String] = {
        // 起動元の GIT_DIR などに影響されないよう、GIT_ で始まる変数は引き継がない
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        // メッセージは英語にそろえ、フックの中では日本語も扱えるようにする
        env["LC_ALL"] = "en_US.UTF-8"
        // 画面から起動すると PATH が短く、フックが使うコマンドが見つからないので補う
        env["PATH"] = [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin", "/opt/homebrew/bin", "/usr/local/bin",
                       NSHomeDirectory() + "/.local/bin"].joined(separator: ":")
        env["GIT_OPTIONAL_LOCKS"] = "0"     // status が index を書き換えないようにする
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_LITERAL_PATHSPECS"] = "1"  // ファイル名の * や : を記号として扱わない
        return env
    }()

    public func run(_ arguments: [String], input: Data? = nil, in directory: String) async throws -> Data {
        // core.fsmonitor に書かれたコマンドは、状態を調べるだけで動く。一覧に出すだけのリポジトリのものを動かさない
        try await Self.execute(executable, ["--no-pager", "-c", "core.fsmonitor=false"] + arguments, input: input, in: directory)
    }

    /// git 以外（gh）の呼び出しにも使う
    static func execute(_ executable: String, _ arguments: [String], input: Data? = nil,
                        in directory: String) async throws -> Data {
        let job = GitJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.addOperation {
                    continuation.resume(with: Result {
                        try job.run(executable: executable, arguments: arguments, input: input,
                                    directory: directory, environment: Self.environment)
                    })
                }
            }
        } onCancel: {
            job.cancel()
        }
    }
}

private final class GitJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
    }

    func run(executable: String, arguments: [String], input: Data?, directory: String,
             environment: [String: String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        // パイプだと相手が先に終わったときにアプリごと落ちるので、一時ファイルから渡す
        var inputFile: URL?
        defer { if let inputFile { try? FileManager.default.removeItem(at: inputFile) } }
        if let input {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("tendril-input-\(UUID().uuidString)")
            inputFile = url
            try input.write(to: url)
            process.standardInput = try FileHandle(forReadingFrom: url)
        }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        // waitUntilExit は、いくつか同時に動かすと、終わったことに 60 ミリ秒ほど遅れて気づく。知らせてもらうほうが速い
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try process.run()
            self.process = process
        }

        // 片方のパイプが詰まって止まらないよう、stderr は別スレッドで読む
        let stderrBox = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            stderrBox.data = err.fileHandleForReading.readDataToEndOfFile()
        }
        let output = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        exited.wait()

        let wasCancelled = lock.withLock { () -> Bool in
            self.process = nil
            return cancelled
        }
        if wasCancelled { throw CancellationError() }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw GitError(arguments: arguments, exitCode: process.terminationStatus,
                           stderr: String(decoding: stderrBox.data, as: UTF8.self))
        }
        return output
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}
