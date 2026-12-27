import Foundation
import Testing
@testable import TendrilCore

@Suite struct FailureReasonTests {
    private func reason(_ command: String, _ stderr: String) -> FailureReason {
        FailureReason(GitError(arguments: ["--no-pager", command, "-q"], exitCode: 128, stderr: stderr))
    }

    @Test func commonFailuresAreExplained() {
        let network = reason("fetch", "ssh: Could not resolve hostname github.com: nodename nor servname provided\nfatal: Could not read from remote repository.\n")
        #expect(network.text.hasPrefix("Couldn’t connect") && !network.offersTerminal)
        // 元の出力も残す
        #expect(network.text.contains("nodename nor servname"))
        // 毎回付く決まり文句に押し出されず、肝心の行が残る
        let missing = reason("fetch", "fatal: '/x.git' does not appear to be a git repository\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.\n")
        #expect(missing.text.contains("'/x.git' does not appear") && !missing.text.contains("Please make sure"))
        let auth = reason("push", "git@example.com: Permission denied (publickey).\nfatal: Could not read from remote repository.\n")
        #expect(auth.text.hasPrefix("Couldn’t sign in") && auth.offersTerminal)
        #expect(reason("fetch", "fatal: could not read Username for 'https://example.com': terminal prompts disabled").text.hasPrefix("Couldn’t sign in"))
        #expect(reason("fetch", "remote: Repository not found.\nfatal: repository 'https://example.com/x.git/' not found").text.hasPrefix("Couldn’t find"))
        #expect(reason("push", " ! [remote rejected] main -> main (protected branch hook declined)").text.hasPrefix("The remote refused"))
        #expect(!reason("add", "fatal: Unable to create '/x/.git/index.lock': File exists.").offersTerminal)
    }

    @Test func otherFailuresShowTheOutput() {
        // フックの中のネットワークの失敗を、Commit の失敗の説明にしない
        #expect(reason("commit", "hook: Could not resolve host: example.com") == reason("commit", "hint: x\nhook: Could not resolve host: example.com\n"))
        #expect(reason("commit", "hook: Could not resolve host: example.com").text == "hook: Could not resolve host: example.com")
        #expect(reason("commit", "").text == "Exit code 128")
        #expect(reason("commit", "lint failed").offersTerminal)
        #expect(!FailureReason(OperationError("x")).offersTerminal && FailureReason(OperationError("x", offersTerminal: true)).offersTerminal)
    }
}
