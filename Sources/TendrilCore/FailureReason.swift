import Foundation

/// 失敗の理由を、利用者に見せる形にしたもの
public struct FailureReason: Equatable, Sendable {
    public let text: String
    /// アプリの中では解決できず、続きをターミナルで行うか
    public let offersTerminal: Bool

    public init(_ error: any Error) {
        switch error {
        case let error as OperationError:
            (text, offersTerminal) = (error.message, error.offersTerminal)
        case let error as GitError:
            // 英語の出力は、説明が付いても残す。読み違えていても、本当の理由がわかるようにするため
            if let known = Self.explain(error) {
                text = [known.text, Self.output(error, lines: 3)].filter { !$0.isEmpty }.joined(separator: "\n\n")
                offersTerminal = known.offersTerminal
            } else {
                // フックの出力は最後のほうに理由があることが多い
                let output = Self.output(error, lines: 12)
                text = output.isEmpty ? String(localized: "Exit code \(Int(error.exitCode))", bundle: #bundle) : output
                offersTerminal = true
            }
        default:
            (text, offersTerminal) = (error.localizedDescription, false)
        }
    }

    private static func output(_ error: GitError, lines: Int) -> String {
        // 毎回付く決まり文句は除く。肝心の行が、最後の数行からはみ出すため
        let boilerplate = ["hint:", "Please make sure you have the correct access rights", "and the repository exists."]
        return error.stderr.split(separator: "\n").filter { line in !boilerplate.contains { line.hasPrefix($0) } }
            .suffix(lines).joined(separator: "\n")
    }

    /// よくある失敗の説明
    private static func explain(_ error: GitError) -> (text: String, offersTerminal: Bool)? {
        func has(_ parts: String...) -> Bool { parts.contains { error.stderr.localizedCaseInsensitiveContains($0) } }
        if has("index.lock': File exists") {
            return (String(localized: "Another git operation is running. Try again when it finishes.", bundle: #bundle), false)
        }
        if error.arguments.contains("commit") {
            if has("Please tell me who you are", "empty ident name") {
                return (String(localized: "Your name and email for commits aren’t set. Set user.name and user.email with git config in Terminal.", bundle: #bundle), true)
            }
            if has("failed to sign the data", "gpg failed to sign") {
                return (String(localized: "Couldn’t sign the commit. Check your signing settings in Terminal.", bundle: #bundle), true)
            }
        }
        guard error.arguments.contains("fetch") || (error.arguments.contains("push") && !error.arguments.contains("stash")) else { return nil }
        if has("[remote rejected]") {
            return (String(localized: "The remote refused the push, for example because the branch is protected.", bundle: #bundle), false)
        }
        if has("Host key verification failed") {
            return (String(localized: "This server hasn’t been verified yet. Run “git fetch” once in Terminal and check it.", bundle: #bundle), true)
        }
        if has("Authentication failed", "Permission denied (", "could not read Username", "could not read Password", "terminal prompts disabled") {
            return (String(localized: "Couldn’t sign in to the remote. Run “git fetch” once in Terminal and sign in.", bundle: #bundle), true)
        }
        if has("Could not resolve host", "Connection timed out", "Operation timed out", "Connection refused", "Network is unreachable",
               "No route to host", "Failed to connect", "Couldn't connect to server") {
            return (String(localized: "Couldn’t connect to the remote. Check your network, then try again.", bundle: #bundle), false)
        }
        if has("Repository not found", "does not appear to be a git repository") || (has("repository '") && has("' not found")) {
            return (String(localized: "Couldn’t find the remote repository. Check its URL and your access.", bundle: #bundle), true)
        }
        return nil
    }
}
