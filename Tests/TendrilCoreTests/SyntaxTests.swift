import Foundation
import Testing
@testable import TendrilCore

struct SyntaxTests {
    /// 「種類:文字」を並べたもの
    private func tokens(_ path: String, _ text: String) throws -> [String] {
        try #require(Syntax.of(path: path)).tokens(in: text).map { "\($0.kind):\((text as NSString).substring(with: $0.range))" }
    }

    @Test func swift() throws {
        #expect(try tokens("a/B.swift", #"    let cart = Cart(items, saved: true, 0.10) // 型"#)
            == ["keyword:let", "type:Cart", "constant:true", "constant:0.10", "comment:// 型"])
        #expect(try tokens("B.swift", "func total(_ x: Int) { log(.default) }") == ["keyword:func", "function:total", "type:Int", "function:log"])
    }

    @Test func コメントと文字列は先に始まったほうを取る() throws {
        #expect(try tokens("a.ts", #"get("https://a.b/\"c", 'x') // "d""#)
            == ["function:get", #"string:"https://a.b/\"c""#, "string:'x'", #"comment:// "d""#])
        #expect(try tokens("a.kt", "a /* 1 */ + 2") == ["comment:/* 1 */", "constant:2"])
        #expect(try tokens("a.kt", " * return 1") == ["comment: * return 1"])
        // 絵文字のあとも、位置がずれない
        #expect(try tokens("a.swift", #"f("🏔️", 1)"#) == ["function:f", #"string:"🏔️""#, "constant:1"])
    }

    @Test func シャープのコメント() throws {
        #expect(try tokens("a.sh", ##"if [ $# = 0 ]; then echo "${#a}" # 無し"##)
            == ["keyword:if", "constant:0", "keyword:then", ##"string:"${#a}""##, "comment:# 無し"])
        #expect(try tokens("Gemfile", "gem 'a' # b") == ["string:'a'", "comment:# b"])
        #expect(try tokens("a.py", "def f(self): return None") == ["keyword:def", "function:f", "keyword:self", "keyword:return", "constant:None"])
        #expect(try tokens("a.go", "func f() int") == ["keyword:func", "function:f"])
    }

    @Test func キーと値() throws {
        #expect(try tokens("a.json", #"  "Name": "a", "n": 1, "b": null"#)
            == [#"key:"Name""#, #"string:"a""#, #"key:"n""#, "constant:1", #"key:"b""#, "constant:null"])
        #expect(try tokens("a.yml", "  - runs-on: 'x' # Y") == ["key:runs-on", "string:'x'", "comment:# Y"])
        #expect(try tokens("a.yml", "url: http://Example.com") == ["key:url"])
    }

    @Test func 知らない言語と長すぎる行には付けない() throws {
        #expect(Syntax.of(path: "a.txt") == nil)
        #expect(Syntax.of(path: "LICENSE") == nil)
        #expect(try tokens("a.js", String(repeating: "f(1);", count: 1000)).isEmpty)
    }

    @Test func 閉じない引用符が続いても遅くならない() throws {
        let time = try ContinuousClock().measure {
            for path in ["a.swift", "a.kt", "a.ts", "a.rb", "a.sh", "a.json", "a.yml"] {
                _ = try tokens(path, String(repeating: #"\"a "#, count: 490))
                _ = try tokens(path, String(repeating: "/*'- ", count: 390))
            }
        }
        #expect(time < .seconds(1))
    }
}
