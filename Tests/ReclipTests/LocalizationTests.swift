import XCTest
@testable import Reclip

/// Guards the localization chain end to end.
///
/// The failure mode these catch is silent: a missing table, an unbundled `.lproj`, or a key
/// that drifted away from the English copy all degrade to English rather than crashing, so a
/// broken build looks fine until someone switches language. Each check below turns one of
/// those silent degradations into a red test.
final class LocalizationTests: XCTestCase {

    /// Repo root, derived from this file so the test doesn't depend on the working directory.
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // ReclipTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root

    private static let shipped = AppLanguage.allCases.filter { $0 != .system && $0 != .en }

    private func table(_ code: String) throws -> [String: String] {
        let url = Self.root
            .appendingPathComponent("Resources/\(code).lproj/Localizable.strings")
        let dict = NSDictionary(contentsOf: url) as? [String: String]
        return try XCTUnwrap(dict, "no parseable table for \(code) at \(url.path)")
    }

    // MARK: - Tables

    func testEveryShippedLanguageHasATable() throws {
        for lang in Self.shipped {
            let t = try table(lang.resolvedCode)
            XCTAssertFalse(t.isEmpty, "\(lang.rawValue) table is empty")
        }
    }

    /// Every language translates exactly the same key set. A key present in one table and
    /// absent from another is a string that silently reads English in some languages only.
    func testKeySetsMatchAcrossLanguages() throws {
        let reference = Set(try table(AppLanguage.es.resolvedCode).keys)
        XCTAssertGreaterThan(reference.count, 100, "reference table suspiciously small")

        for lang in Self.shipped {
            let keys = Set(try table(lang.resolvedCode).keys)
            XCTAssertEqual(keys.subtracting(reference), [],
                           "\(lang.rawValue) has keys no other language has")
            XCTAssertEqual(reference.subtracting(keys), [],
                           "\(lang.rawValue) is missing keys other languages have")
        }
    }

    /// Catches a table that was never really translated — copied from English, or generated
    /// into the wrong language.
    ///
    /// Deliberately a ratio and not a per-entry check: "Cursor" in Spanish, "Video" in Dutch
    /// and "Microphone" in French are the correct translations, so asserting that no entry
    /// equals its key would need an allowlist of every cognate in nine languages and would
    /// fail on the next correct translation someone adds. A table that is mostly identical
    /// to English, though, is always a mistake — the observed worst case here is French at
    /// ~12%, and a wholly untranslated table scores 100%.
    func testTablesAreActuallyTranslated() throws {
        for lang in Self.shipped {
            let t = try table(lang.resolvedCode)
            let identical = t.filter { $0.key == $0.value }.count
            let ratio = Double(identical) / Double(t.count)
            XCTAssertLessThan(ratio, 0.25,
                              "\(lang.rawValue): \(identical)/\(t.count) entries match English — "
                              + "table looks untranslated")
        }
    }

    /// The long strings are the ones a generator is most likely to leave in English, and a
    /// sentence is never a cognate, so these can be checked exactly.
    func testNoSentenceIsLeftInEnglish() throws {
        for lang in Self.shipped {
            for (key, value) in try table(lang.resolvedCode)
            where key.count > 25 && key == value {
                XCTFail("\(lang.rawValue): sentence left in English — \"\(key)\"")
            }
        }
    }

    /// A translation that drops a `%@`/`%d` placeholder crashes `String(format:)` or prints
    /// the wrong thing, so placeholder counts have to survive translation.
    func testPlaceholdersSurviveTranslation() throws {
        func specifiers(_ s: String) -> Int {
            s.ranges(of: try! Regex("%(@|[0-9]+\\$@|l?[dfu])")).count
        }
        for lang in Self.shipped {
            for (key, value) in try table(lang.resolvedCode) {
                XCTAssertEqual(specifiers(key), specifiers(value),
                               "\(lang.rawValue): placeholder count differs for \"\(key)\"")
            }
        }
    }

    // MARK: - Coverage

    /// Every string literal on a line, each flagged with whether it sits directly inside an
    /// `L(` call.
    ///
    /// Hand-written rather than a regex because a regex pairs quotes left to right, and
    /// interpolation nests them: in
    /// `"\(L(ok ? "granted" : "not granted"))"` the naive pairing produces `" : "` and `"))"`
    /// — fragments that are neither of the two real literals. Tracking interpolation depth is
    /// the only way to pair them correctly, and that is past what a regex can express.
    static func stringLiterals(in line: String) -> [(text: String, wrapped: Bool)] {
        let c = Array(line)
        var out: [(String, Bool)] = []
        var i = 0

        /// True when the quote at `idx` lies anywhere inside an `L( … )` call — not merely
        /// straight after it, since `L(ok ? "yes" : "no")` localizes both branches.
        func insideLCall(_ idx: Int) -> Bool {
            var depth = 0
            var j = idx - 1
            while j >= 0 {
                if c[j] == ")" { depth += 1 }
                else if c[j] == "(" {
                    if depth == 0 { return j >= 1 && c[j - 1] == "L" }
                    depth -= 1
                }
                j -= 1
            }
            return false
        }

        /// Consumes the literal opening at `start`, returning the index just past its close.
        func scanLiteral(from start: Int) -> Int {
            var j = start + 1
            var buf = ""
            while j < c.count {
                if c[j] == "\\", j + 1 < c.count {
                    if c[j + 1] == "(" {                 // \( … ) — skip the expression, but
                        var depth = 1                    // scan literals nested inside it
                        j += 2
                        while j < c.count, depth > 0 {
                            if c[j] == "\"" { j = scanLiteral(from: j); continue }
                            if c[j] == "(" { depth += 1 }
                            if c[j] == ")" { depth -= 1 }
                            j += 1
                        }
                        continue
                    }
                    j += 2                               // any other escape
                    continue
                }
                if c[j] == "\"" { j += 1; break }        // closing quote
                buf.append(c[j])
                j += 1
            }
            out.append((buf, insideLCall(start)))
            return j
        }

        while i < c.count {
            if c[i] == "\"" { i = scanLiteral(from: i) } else { i += 1 }
        }
        return out
    }

    /// Every user-facing literal must go through `L()`.
    ///
    /// This is the check that would have caught the state this subsystem was in halfway
    /// through: the inspector fully translated while the toolbar was still English, which
    /// nothing failed on because an unlocalized string renders perfectly well — in English.
    /// Scanning the source is the only way to see it, so the scan is the test.
    func testNoUserFacingLiteralBypassesL() throws {
        let sources = Self.root.appendingPathComponent("Sources/Reclip")
        let files = try FileManager.default.contentsOfDirectory(at: sources,
                                                                includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10, "source scan found suspiciously few files")

        let renders = #/\b(?:Text|Button|Label|TextField|Toggle|Picker|Feedback|Status)\s*\(|\.(?:help|accessibilityLabel|accessibilityHint)\s*\(/#
        // Symbol names, identifiers, punctuation and format specifiers are not copy.
        let exempt = #/^(?:Reclip|[a-z0-9.]+|[\s\d.,:;×–\-%()]*|%.*)$/#

        var offenders: [String] = []
        for file in files {
            let src = try String(contentsOf: file, encoding: .utf8)
            for (n, line) in src.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                // Doc comments demonstrate call sites without being one.
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                guard line.firstMatch(of: renders) != nil else { continue }
                for (text, isWrapped) in Self.stringLiterals(in: String(line)) {
                    if isWrapped || text.count < 2 { continue }
                    if text.wholeMatch(of: exempt) != nil { continue }
                    offenders.append("\(file.lastPathComponent):\(n + 1)  \"\(text)\"")
                }
            }
        }
        XCTAssertEqual(offenders, [],
                       "\(offenders.count) user-facing literal(s) not wrapped in L():\n"
                       + offenders.joined(separator: "\n"))
    }

    /// Every key reached through `L("…")` in the source must exist in every table, or that
    /// string silently renders English in some languages.
    func testEveryLiteralKeyIsTranslated() throws {
        let sources = Self.root.appendingPathComponent("Sources/Reclip")
        let files = try FileManager.default.contentsOfDirectory(at: sources,
                                                                includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        // A literal regex, so the capture is typed. `try Regex(_:)` builds one at runtime with
        // `AnyRegexOutput`, whose captures aren't reachable by position.
        let call = #/\bL\(\s*"((?:[^"\\]|\\.)+)"/#

        var keys: Set<String> = []
        for file in files {
            let src = try String(contentsOf: file, encoding: .utf8)
            for line in src.split(separator: "\n", omittingEmptySubsequences: false) {
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                for m in line.matches(of: call) where !m.1.contains("\\(") {
                    keys.insert(String(m.1))
                }
            }
        }
        XCTAssertGreaterThan(keys.count, 50, "found suspiciously few L(\"…\") call sites")

        for lang in Self.shipped {
            let t = try table(lang.resolvedCode)
            let missing = keys.subtracting(t.keys).sorted()
            XCTAssertEqual(missing, [],
                           "\(lang.rawValue) is missing \(missing.count) key(s) used in source")
        }
    }

    // MARK: - Packaging

    /// `Localization.loadTable` reads out of `Bundle.main`, which only works if the bundle
    /// script copies the `.lproj` directories in. This asserts the script still does.
    func testBundleScriptCopiesLocalizations() throws {
        let script = try String(contentsOf: Self.root.appendingPathComponent("scripts/bundle.sh"),
                                encoding: .utf8)
        XCTAssertTrue(script.contains("Resources/*.lproj"),
                      "bundle.sh no longer copies .lproj directories — the app would ship English-only")
    }

    /// The App Store reads supported languages from CFBundleLocalizations, not from what is
    /// actually in Contents/Resources. The two drifting apart mislists the app.
    func testInfoPlistListsEveryShippedLanguage() throws {
        let url = Self.root.appendingPathComponent("packaging/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: Any])
        let listed = Set(try XCTUnwrap(plist["CFBundleLocalizations"] as? [String]))
        let expected = Set(AppLanguage.allCases.filter { $0 != .system }.map(\.rawValue))
        XCTAssertEqual(listed, expected,
                       "CFBundleLocalizations and AppLanguage disagree")
    }

    // MARK: - Resolution

    @MainActor
    func testExplicitLanguageResolvesToItself() {
        for lang in Self.shipped {
            XCTAssertEqual(lang.resolvedCode, lang.rawValue)
        }
    }

    @MainActor
    func testEnglishUsesTheKeysThemselves() {
        XCTAssertTrue(Localization.loadTable(code: "en").isEmpty,
                      "English should resolve through the keys, not a table")
    }

    @MainActor
    func testUnknownKeyFallsBackToItself() {
        let key = "a string that is not in any table"
        XCTAssertEqual(Localization.shared.string(key), key)
    }
}
