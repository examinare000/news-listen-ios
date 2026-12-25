import Foundation
import XCTest
@testable import NewsListenApp

// 主体の離脱・認証・設定の入口の字面の構造テスト（合成 root の配線を含む）。
// 現物の一致だけを見ると、走査が空振りしても通ってしまう。そのため、同じ判定関数に合成の正例・負例と現物を通し、
// 走査の対象が空でないことと、名指しするシンボルが現物に在ることも見る。

final class SubjectLeaveAuthWiringRepairOracleTests: XCTestCase {

    // MARK: - 共通の補助

    private func codeLines(_ relative: String, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        let lines = ResumeWiringSource.codeLines(in: SourceGrep.appRoot.appendingPathComponent(relative))
        XCTAssertFalse(lines.isEmpty, "\(relative) の非コメント行を読めた", file: file, line: line)
        return lines
    }

    private func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
    }

    private func hit(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 最初に `needle` を含む行から、最初に開く `{` に対応する `}` までの行。見つからなければ nil。
    private func body(containing needle: String, in lines: [String]) -> [String]? {
        guard let start = lines.firstIndex(where: { $0.contains(needle) }),
              let range = ArchitectureScan.bodyRange(of: start, in: lines) else { return nil }
        return Array(lines[range])
    }

    /// `opening` を含む非コメント行から、その行で開いた丸括弧が閉じる行までのブロック（文字列リテラルの中の括弧は数えない）。
    private func parenthesizedBlocks(opening: String, in lines: [String]) -> [[String]] {
        let masked = ArchitectureScan.maskStringLiterals(lines)
        var blocks: [[String]] = []
        for start in lines.indices where masked[start].contains(opening) {
            var depth = 0
            var opened = false
            var end: Int?
            scan: for index in start..<lines.count {
                for character in masked[index] {
                    if character == "(" {
                        depth += 1
                        opened = true
                    } else if character == ")" {
                        depth -= 1
                        if opened && depth == 0 {
                            end = index
                            break scan
                        }
                    }
                }
            }
            if let end { blocks.append(Array(lines[start...end])) }
        }
        return blocks
    }

    private func count(of needle: String, in lines: [String]) -> Int {
        lines.filter { $0.contains(needle) }.count
    }

    // MARK: - 401 の観測先へ送信時の token を渡す配線

    /// 合成 root の `currentClient` のブロックが、保存 token を 1 度だけ読み、同じ値を client の生成と観測先へ渡す。
    private func currentClientPassesSentToken(_ block: [String]) -> Bool {
        block.contains { $0.contains("let token = sessionStore.token") }
            && block.contains { $0.contains("makeClient(token: token") }
            && block.contains { $0.contains("sessionExpiryObserver(sentToken: token)") }
            && !block.contains { hit(#"onUnauthorized:\s*\{\s*\}"#, $0) }
    }

    /// `makeClient` の本体が、受け取った観測先をそのまま `APIClient` へ渡す。
    private func makeClientForwardsObserver(_ body: [String]) -> Bool {
        body.contains { hit(#"APIClient\([^)]*onUnauthorized:\s*onUnauthorized\)"#, $0) }
            && !body.contains { hit(#"onUnauthorized:\s*\{\s*\}"#, $0) }
    }

    /// `accountGatewayFactory` の closure が、受け取った token と観測先をそのまま `makeClient` へ渡す。
    private func factoryForwardsTokenAndObserver(_ body: [String]) -> Bool {
        body.contains { hit(#"makeClient\(token:\s*token,\s*onUnauthorized:\s*onUnauthorized\)"#, $0) }
            && !body.contains { hit(#"onUnauthorized:\s*\{\s*\}"#, $0) }
    }

    /// `sessionExpiryObserver(sentToken:` の呼出（宣言の行を除く）の引数。
    private func observerCallArguments(in lines: [String]) -> (arguments: [String], declarations: [String], unparsed: [String]) {
        var arguments: [String] = []
        var declarations: [String] = []
        var unparsed: [String] = []
        for line in lines where line.contains("sessionExpiryObserver(sentToken:") {
            if hit(#"\bfunc\s+sessionExpiryObserver\("#, line) {
                declarations.append(line)
                continue
            }
            // 1 行で引数を読めない呼出は、読み飛ばさずに不合格にする。
            guard let range = line.range(of: #"sessionExpiryObserver\(sentToken:\s*([^)]*)\)"#, options: .regularExpression) else {
                unparsed.append(line)
                continue
            }
            let call = String(line[range])
            let argument = call
                .replacingOccurrences(of: "sessionExpiryObserver(sentToken:", with: "")
                .dropLast()
            arguments.append(argument.trimmingCharacters(in: .whitespaces))
        }
        return (arguments, declarations, unparsed)
    }

    private func observerArgumentsAreSentTokens(_ lines: [String]) -> Bool {
        let (arguments, declarations, unparsed) = observerCallArguments(in: lines)
        return !arguments.isEmpty
            && unparsed.isEmpty
            && declarations.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("func ") }
            && Set(arguments).isSubset(of: ["token", "t0"])
    }

    // verifies: sync-020 C4（合成 root の client が送信時の token を観測先へ渡す）
    // kills: 観測先へ送信時の token を渡さない／`resolve()` の観測先へ nil を渡す／`makeClient` が観測先を `APIClient` へ渡さない
    func testIosContract20_productionClientsPassTheSentTokenToTheExpiryObserver() {
        // 合成の対照: 正は通り、負（nil を渡す・観測先を空にする）は落ちる。
        let goodCurrentClient = lines("""
            let currentClient: @MainActor () -> APIClient? = {
                let token = sessionStore.token
                return Self.makeClient(token: token, onUnauthorized: box.state?.sessionExpiryObserver(sentToken: token) ?? {})
            }
            """)
        let nilObserver = lines("""
            let currentClient: @MainActor () -> APIClient? = {
                let token = sessionStore.token
                return Self.makeClient(token: token, onUnauthorized: box.state?.sessionExpiryObserver(sentToken: nil) ?? {})
            }
            """)
        let emptyObserver = lines("""
            let currentClient: @MainActor () -> APIClient? = {
                let token = sessionStore.token
                return Self.makeClient(token: token, onUnauthorized: {})
            }
            """)
        XCTAssertTrue(currentClientPassesSentToken(goodCurrentClient), "正例: currentClient が送信時の token を渡す")
        XCTAssertFalse(currentClientPassesSentToken(nilObserver), "負例: 観測先へ nil を渡す")
        XCTAssertFalse(currentClientPassesSentToken(emptyObserver), "負例: 観測先が空の closure")

        XCTAssertTrue(
            makeClientForwardsObserver(lines("return APIClient(baseURL: url, apiKey: key, sessionToken: token, onUnauthorized: onUnauthorized)")),
            "正例: makeClient が観測先を渡す")
        XCTAssertFalse(
            makeClientForwardsObserver(lines("return APIClient(baseURL: url, apiKey: key, sessionToken: token, onUnauthorized: {})")),
            "負例: makeClient が観測先を空にする")
        XCTAssertFalse(
            makeClientForwardsObserver(lines("return APIClient(baseURL: url, apiKey: key, sessionToken: token)")),
            "負例: makeClient が観測先を渡さない")

        XCTAssertTrue(
            factoryForwardsTokenAndObserver(lines("Self.makeClient(token: token, onUnauthorized: onUnauthorized).map { AccountGateway.live(apiClient: $0) }")),
            "正例: factory が token と観測先を渡す")
        XCTAssertFalse(
            factoryForwardsTokenAndObserver(lines("Self.makeClient(token: token, onUnauthorized: {}).map { AccountGateway.live(apiClient: $0) }")),
            "負例: factory が観測先を空にする")
        XCTAssertFalse(
            factoryForwardsTokenAndObserver(lines("Self.makeClient(token: nil, onUnauthorized: onUnauthorized).map { AccountGateway.live(apiClient: $0) }")),
            "負例: factory が token を捨てる")

        XCTAssertTrue(observerArgumentsAreSentTokens(lines("""
            func sessionExpiryObserver(sentToken: String?) -> @MainActor () -> Void {
            let a = sessionExpiryObserver(sentToken: token)
            let b = sessionExpiryObserver(sentToken: t0)
            """)), "正例: 引数が token か t0")
        XCTAssertFalse(observerArgumentsAreSentTokens(lines("""
            func sessionExpiryObserver(sentToken: String?) -> @MainActor () -> Void {
            let a = sessionExpiryObserver(sentToken: nil)
            """)), "負例: 引数が nil")
        XCTAssertFalse(observerArgumentsAreSentTokens(lines("let a = sessionExpiryObserver(sentToken: token)\nlet b = sessionExpiryObserver(sentToken:\n    nil)")), "負例: 引数が次の行に分かれた呼出")
        XCTAssertFalse(observerArgumentsAreSentTokens(lines("let a = sessionExpiryObserver(sentToken: other)")), "負例: 引数が token でも t0 でもない")
        XCTAssertFalse(observerArgumentsAreSentTokens(lines("func sessionExpiryObserver(sentToken: String?) {")), "負例: 呼出が無い")

        // 現物。
        let root = codeLines("NewsListenAppApp.swift")
        XCTAssertTrue(root.contains { $0.contains("makeClient(token:") }, "現物に makeClient の呼出が在る")

        let currentClient = body(containing: "let currentClient: @MainActor () -> APIClient? = {", in: root)
        XCTAssertNotNil(currentClient, "currentClient の定義が現物に在る")
        XCTAssertTrue(currentClientPassesSentToken(currentClient ?? []), "currentClient が送信時の token を client と観測先へ渡す")

        let makeClient = body(containing: "func makeClient(token:", in: root)
        XCTAssertNotNil(makeClient, "makeClient の宣言が現物に在る")
        XCTAssertTrue(makeClientForwardsObserver(makeClient ?? []), "makeClient が受け取った観測先を APIClient へ渡す")

        let factory = body(containing: "accountGatewayFactory: { token, onUnauthorized in", in: root)
        XCTAssertNotNil(factory, "accountGatewayFactory の closure が現物に在る")
        XCTAssertTrue(factoryForwardsTokenAndObserver(factory ?? []), "accountGatewayFactory が token と観測先をそのまま makeClient へ渡す")

        // production の全ファイルの呼出。宣言の行は除き、除いたのが宣言 1 行だけであることを固定する。
        let production = SourceGrep.swiftFiles().flatMap { ResumeWiringSource.codeLines(in: $0) }
        XCTAssertFalse(production.isEmpty, "production の非コメント行を読めた")
        let (arguments, declarations, unparsed) = observerCallArguments(in: production)
        XCTAssertEqual(declarations.count, 1, "sessionExpiryObserver の宣言は 1 行だけ")
        XCTAssertEqual(unparsed, [], "引数を読めない呼出が無い")
        XCTAssertTrue(observerArgumentsAreSentTokens(production), "全呼出の引数が token か t0 で、nil が無い")
        XCTAssertFalse(arguments.contains("nil"), "観測先へ nil を渡す呼出が無い")
        XCTAssertGreaterThanOrEqual(arguments.count, 1, "呼出を 1 件以上読めた")

        // APIClient の構築は makeClient とプレビュー用の gateway の外に無い。
        let constructions = SourceGrep.swiftFiles().flatMap { url -> [String] in
            ResumeWiringSource.codeLines(in: url)
                .filter { hit(#"\bAPIClient\("#, $0) }
                .map { _ in SourceGrep.relativePath(url) }
        }
        XCTAssertEqual(Set(constructions), ["NewsListenAppApp.swift", "Networking/Gateways/PreviewGateways.swift"], "APIClient の構築の置き場")
        XCTAssertEqual(
            (makeClient ?? []).filter { hit(#"\bAPIClient\("#, $0) }.count,
            constructions.filter { $0 == "NewsListenAppApp.swift" }.count,
            "合成 root の APIClient の構築は makeClient の本体の中だけ")

        // 名指しするシンボルが現物に在る。
        let appState = codeLines("AppState.swift")
        XCTAssertTrue(appState.contains { $0.contains("func sessionExpiryObserver(sentToken:") }, "sessionExpiryObserver の宣言が現物に在る")
    }

    // MARK: - パスワード規則の入口

    private let lengthRead = #"\b(new|password|newPassword)\.(count|utf8|utf16|unicodeScalars)\b"#
    private let bound = #"(\bminLength\b|\bmaxLength\b|(?<![\w.])(12|20)(?![\w.]))"#

    /// 入力の長さの読み出し、または長さの境界との大小の比較・範囲を、規則の呼出を介さずに自分で書いている行か。
    private func comparesLengthItself(_ line: String) -> Bool {
        if hit(lengthRead, line) { return true }
        if hit(bound + #"\s*(<=|>=|==|!=|<|(?<!-)>)"#, line) { return true }
        if hit(#"(<=|>=|==|!=|<|(?<!-)>)\s*"# + bound, line) { return true }
        if hit(bound + #"\s*(\.\.\.|\.\.<)"#, line) { return true }
        if hit(#"(\.\.\.|\.\.<)\s*"# + bound, line) { return true }
        return false
    }

    private func callsSharedRule(_ body: [String]) -> Bool {
        body.contains { $0.contains("PasswordPolicy.validate(") }
    }

    private func entryBody(_ relative: String, declaration: String) -> [String] {
        body(containing: declaration, in: codeLines(relative)) ?? []
    }

    // verifies: sync-022 C2〜C5（4 つの入口が同じパスワード規則を使う）
    // kills: 入口が validate を呼ばず長さを自分で比べる／validate を残したまま独自の比較を足す／管理画面が validate で直接判定して application を通さない
    func testIosContract22_fourEntriesUseTheSharedPasswordRule() {
        // 合成の対照: 自分で比べる行は当たり、規則の呼出・文言の組み立て・別の入力は当たらない。
        for positive in [
            "if new.count < PasswordPolicy.minLength {",
            "if password.count > 20 {",
            "let range = (PasswordPolicy.minLength...PasswordPolicy.maxLength)",
            "let size = newPassword.utf16",
        ] {
            XCTAssertTrue(comparesLengthItself(positive), "正例: \(positive)")
        }
        for negative in [
            "if case .failure(let violation) = PasswordPolicy.validate(new) {",
            "\"\\(PasswordPolicy.minLength)〜\\(PasswordPolicy.maxLength)文字\"",
            "guard !newUsername.isEmpty else {",
            "func make() -> PasswordPolicy.Result {",
        ] {
            XCTAssertFalse(comparesLengthItself(negative), "負例: \(negative)")
        }
        XCTAssertTrue(callsSharedRule(lines("if case .failure = PasswordPolicy.validate(new) {")), "正例: 規則の呼出")
        XCTAssertFalse(callsSharedRule(lines("if new.count < 12 {")), "負例: 規則の呼出が無い")

        let entries: [(name: String, relative: String, declaration: String, callsRule: Bool)] = [
            ("AccountProfile.changePassword", "Auth/Application/AccountProfile.swift", "func changePassword(", true),
            ("設定の事前の検査", "Settings/AccountSettingsViewModel.swift", "func changePassword(", true),
            ("UserAdministration.create", "Admin/Application/UserAdministration.swift", "func create(", true),
            ("AdminUsersViewModel.create", "Admin/AdminUsersViewModel.swift", "func create(", false),
        ]
        for entry in entries {
            let entryLines = entryBody(entry.relative, declaration: entry.declaration)
            XCTAssertFalse(entryLines.isEmpty, "\(entry.name) の本体を読めた")
            XCTAssertEqual(
                callsSharedRule(entryLines), entry.callsRule,
                entry.callsRule
                    ? "\(entry.name) は共通の規則（PasswordPolicy.validate）を呼ぶ"
                    : "\(entry.name) は規則を直接呼ばず application へ渡す")
            XCTAssertEqual(entryLines.filter { comparesLengthItself($0) }, [], "\(entry.name) は長さを自分で比べない")
        }

        // 管理画面は application の create を呼ぶ。
        let adminBody = entryBody("Admin/AdminUsersViewModel.swift", declaration: "func create(")
        XCTAssertTrue(adminBody.contains { $0.contains("administration.create(") }, "管理画面は administration.create( を経由する")

        // 名指しするシンボルが現物に在る。
        let policy = codeLines("Auth/Domain/PasswordPolicy.swift")
        XCTAssertTrue(policy.contains { $0.contains("func validate(") }, "PasswordPolicy.validate の宣言が現物に在る")
    }

    // MARK: - 設定の入口

    private let extensionPattern = #"\bextension\s+PreferenceRegistry\b"#
    private let keyStringEntry = #"\b(func|subscript)\b[^{]*\(\s*[^)]*:\s*String\b"#
    private let functionName = #"\bfunc\s+[A-Za-z0-9_]+"#

    private func functionNames(in lines: [String]) -> Set<String> {
        Set(lines.compactMap { line -> String? in
            guard let range = line.range(of: functionName, options: .regularExpression) else { return nil }
            return line[range].split(separator: " ").last.map(String.init)
        })
    }

    /// `extension PreferenceRegistry` のブロックの中の、key を `String` で受ける入口。
    private func keyEntriesInRegistryExtensions(_ lines: [String]) -> [String] {
        var found: [String] = []
        for index in lines.indices where hit(extensionPattern, lines[index]) {
            guard let range = ArchitectureScan.bodyRange(of: index, in: lines) else { continue }
            found += lines[range].filter { hit(keyStringEntry, $0) }
        }
        return found
    }

    // verifies: sync-023 C3（key 文字列で読み書きする入口が無い）
    // kills: registry に key 文字列で読む入口を足す／別ファイルの extension に subscript(key: String) を足す
    func testIosContract23_registryScansHaveSyntheticControlsAndNonEmptyInput() {
        // 走査の入力が空でなく、registry のファイルを含む。
        let production = SourceGrep.swiftFiles()
        XCTAssertFalse(production.isEmpty, "production の .swift を読めた")
        XCTAssertTrue(
            production.map { SourceGrep.relativePath($0) }.contains("Settings/PreferenceRegistry.swift"),
            "走査の対象に registry のファイルが含まれる")

        // 合成の対照。extension の式。
        XCTAssertTrue(hit(extensionPattern, "extension PreferenceRegistry {"), "正例: extension")
        XCTAssertTrue(hit(extensionPattern, "extension PreferenceRegistry: Sendable {"), "正例: 準拠つき extension")
        XCTAssertFalse(hit(extensionPattern, "extension PreferenceRegistryTests {"), "負例: 名前の続く extension")
        XCTAssertFalse(hit(extensionPattern, "extension PreferenceStorage {"), "負例: 別の型の extension")
        // 関数名の抽出の式。
        XCTAssertEqual(functionNames(in: ["    func get<Value>(_ setting: PreferenceSetting<Value>) -> Value {"]), ["get"], "正例: 関数名")
        XCTAssertEqual(functionNames(in: ["    static func live(registry: PreferenceRegistry) -> PreferenceStorage {"]), ["live"], "正例: static の関数名")
        XCTAssertEqual(functionNames(in: ["    var seenAchievements: Int { 1 }"]), [], "負例: 関数でない宣言")
        // key を String で受ける入口の式（func・subscript・static func の 3 形）。
        let keyEntries = [
            "    func string(forKey key: String) -> String? { nil }",
            "    subscript(key: String) -> String? { nil }",
            "    static func value(for key: String) -> Int? { nil }",
        ]
        for entry in keyEntries { XCTAssertTrue(hit(keyStringEntry, entry), "正例: \(entry)") }
        for typed in [
            "    func get<Value>(_ setting: PreferenceSetting<Value>) -> Value {",
            "    func set<Value>(_ setting: PreferenceSetting<Value>, _ value: Value) -> Bool {",
            "    func clearSubjectScoped() {",
        ] {
            XCTAssertFalse(hit(keyStringEntry, typed), "負例: 型つきの入口 \(typed)")
        }
        // 置き場 × 形: 別ファイルの extension の中の 3 形は検出し、別の型の extension の中は検出しない。
        for entry in keyEntries {
            XCTAssertEqual(
                keyEntriesInRegistryExtensions(["extension PreferenceRegistry {", entry, "}"]), [entry],
                "正例: extension の中の入口 \(entry)")
            XCTAssertEqual(
                keyEntriesInRegistryExtensions(["extension PreferenceRegistryTests {", entry, "}"]), [],
                "負例: 別の型の extension の中 \(entry)")
        }

        // 現物。
        let registry = codeLines("Settings/PreferenceRegistry.swift")
        let extensions = production.filter { url in
            ResumeWiringSource.codeLines(in: url).contains { hit(extensionPattern, $0) }
        }
        XCTAssertEqual(extensions.map { SourceGrep.relativePath($0) }, [], "PreferenceRegistry の extension が無い")
        XCTAssertEqual(functionNames(in: registry), ["get", "set", "clearSubjectScoped", "live"], "registry のファイルの関数名の集合")
        let declaration = registry.firstIndex { $0.contains("final class PreferenceRegistry") }
        XCTAssertNotNil(declaration, "PreferenceRegistry の宣言が現物に在る")
        let registryBody = declaration.flatMap { ArchitectureScan.bodyRange(of: $0, in: registry) }.map { Array(registry[$0]) } ?? []
        XCTAssertFalse(registryBody.isEmpty, "PreferenceRegistry の本体を読めた")
        XCTAssertEqual(registryBody.filter { hit(keyStringEntry, $0) }, [], "本体に key を String で受ける func・subscript が無い")
        XCTAssertEqual(registry.filter { hit(keyStringEntry, $0) }, [], "ファイル全体にも key を String で受ける入口が無い")
    }

    // MARK: - ダウンロードへ渡す主体

    /// `OfflineDownloads(` と `ContentView(` の構築ブロックが、主体の key を既定値なしで渡している。
    private func downloadsReceiveSubjectKeyWithoutFallback(_ lines: [String]) -> Bool {
        let downloads = parenthesizedBlocks(opening: "OfflineDownloads(", in: lines)
        let content = parenthesizedBlocks(opening: "ContentView(", in: lines)
        guard downloads.count == 1, content.count == 1, let downloadsBlock = downloads.first, let contentBlock = content.first else {
            return false
        }
        func exactlyOne(_ marker: String, equalTo expected: String, in block: [String]) -> Bool {
            let matching = block.filter { $0.contains(marker) }
            guard matching.count == 1, let line = matching.first else { return false }
            let compact = line.filter { !$0.isWhitespace }.trimmingCharacters(in: CharacterSet(charactersIn: ","))
            return compact == expected && !line.contains("??") && !line.contains("SubjectKey(")
        }
        return exactlyOne("currentSubject:", equalTo: "currentSubject:currentSubjectKey", in: downloadsBlock)
            && exactlyOne("currentSubjectKey:", equalTo: "currentSubjectKey:{appState.currentSubject?.key}", in: contentBlock)
    }

    private let syntheticRootGood = """
        let curation = FeedCuration(gateway: gateway, currentSubject: currentSubjectKey)
        let downloads = OfflineDownloads(
            library: library,
            fetchEpisode: gateway.fetchEpisode,
            downloadAudio: gateway.downloadAudio,
            currentSubject: currentSubjectKey
        )
        ContentView(
            apiClient: client,
            currentSubjectKey: { appState.currentSubject?.key },
            audioEngine: engine
        )
        """

    private let syntheticRootFallback = """
        let downloads = OfflineDownloads(
            library: library,
            downloadAudio: gateway.downloadAudio,
            currentSubject: { currentSubjectKey() ?? SubjectKey("fallback") }
        )
        ContentView(
            apiClient: client,
            currentSubjectKey: { appState.currentSubject?.key }
        )
        """

    /// 負の構築のブロックの外に、正しい形の行（別の型の構築）が在る。ブロックの外の正しい行で合格してはいけない。
    private let syntheticRootGoodLineOutsideTheBlock = """
        let curation = FeedCuration(gateway: gateway, currentSubject: currentSubjectKey)
        let downloads = OfflineDownloads(
            library: library,
            currentSubject: { currentSubjectKey() ?? SubjectKey("fallback") }
        )
        ContentView(
            currentSubjectKey: { appState.currentSubject?.key }
        )
        """

    private let syntheticRootContentFallback = """
        let downloads = OfflineDownloads(
            library: library,
            currentSubject: currentSubjectKey
        )
        ContentView(
            currentSubjectKey: { appState.currentSubject?.key ?? SubjectKey("fallback") }
        )
        """

    // verifies: sync-063 C2・C4（ダウンロードが主体の key を既定値なしで受ける配線）
    // kills: key なしのダウンロードに既定の主体を渡す／ContentView が key に既定値を足す
    func testSharedLeave10_downloadsReceiveTheSubjectKeyWithoutFallback() {
        // 合成の対照。
        XCTAssertTrue(downloadsReceiveSubjectKeyWithoutFallback(lines(syntheticRootGood)), "正例: 現物と同じ形")
        XCTAssertFalse(downloadsReceiveSubjectKeyWithoutFallback(lines(syntheticRootFallback)), "負例: ダウンロードの主体に既定値")
        XCTAssertFalse(
            downloadsReceiveSubjectKeyWithoutFallback(lines(syntheticRootGoodLineOutsideTheBlock)),
            "負例: ブロックの外の正しい行で合格しない")
        XCTAssertFalse(downloadsReceiveSubjectKeyWithoutFallback(lines(syntheticRootContentFallback)), "負例: ContentView の key に既定値")
        XCTAssertFalse(downloadsReceiveSubjectKeyWithoutFallback(lines("let none = 1")), "負例: 構築が無い")

        // 現物。
        let root = codeLines("NewsListenAppApp.swift")
        let downloads = parenthesizedBlocks(opening: "OfflineDownloads(", in: root)
        let content = parenthesizedBlocks(opening: "ContentView(", in: root)
        XCTAssertEqual(downloads.count, 1, "OfflineDownloads の構築がちょうど 1 つ")
        XCTAssertEqual(content.count, 1, "ContentView の構築がちょうど 1 つ")
        XCTAssertGreaterThanOrEqual(downloads.first?.count ?? 0, 1, "OfflineDownloads の構築のブロックを取れた")
        XCTAssertGreaterThanOrEqual(content.first?.count ?? 0, 1, "ContentView の構築のブロックを取れた")
        XCTAssertTrue(downloadsReceiveSubjectKeyWithoutFallback(root), "ダウンロードと ContentView が主体の key を既定値なしで受け渡す")
    }

    // MARK: - 起動の再送の配線

    /// 行 `index` を囲む `{ … }` のブロック（開きの行・閉じの行）を、外側から内側の順で返す。
    private func enclosingBlocks(of index: Int, in lines: [String]) -> [(open: Int, close: Int)] {
        var stack: [Int] = []
        var blocks: [(open: Int, close: Int)] = []
        for (number, line) in lines.enumerated() {
            for character in line {
                if character == "{" {
                    stack.append(number)
                } else if character == "}", let open = stack.popLast() {
                    blocks.append((open, number))
                }
            }
        }
        return blocks
            .filter { $0.open <= index && index <= $0.close }
            .sorted { $0.open < $1.open || ($0.open == $1.open && $0.close > $1.close) }
    }

    /// `resendUnsentPositions()` の呼出がちょうど 1 回で、`await onboarding.refresh()` を含む `.task` のブロックの中に在り、
    /// `PlayerSheetView(vm:` を含むシートの内容には無い。
    private func launchResendIsInContentViewTask(_ lines: [String]) -> Bool {
        let calls = lines.indices.filter { lines[$0].contains("resendUnsentPositions()") }
        guard calls.count == 1, let call = calls.first else { return false }
        let blocks = enclosingBlocks(of: call, in: lines)
        guard let task = blocks.last(where: { lines[$0.open].contains(".task {") }),
              lines[task.open...task.close].contains(where: { $0.contains("await onboarding.refresh()") })
        else { return false }
        let insideSheet = blocks.contains { block in
            lines[block.open].contains(".sheet(")
                && lines[block.open...block.close].contains { $0.contains("PlayerSheetView(vm:") }
        }
        return !insideSheet
    }

    private let launchResendInTask = """
        .sheet(isPresented: playerSheetBinding) {
            PlayerSheetView(vm: playerViewModel)
        }
        .task {
            playerViewModel.resendUnsentPositions()
            await onboarding.refresh()
            await refreshStreak()
        }
        """

    private let launchResendMovedToSheet = """
        .sheet(isPresented: playerSheetBinding) {
            PlayerSheetView(vm: playerViewModel)
                .task {
                    playerViewModel.resendUnsentPositions()
                }
        }
        .task {

            await onboarding.refresh()
            await refreshStreak()
        }
        """

    private let launchResendCalledTwice = """
        .task {
            playerViewModel.resendUnsentPositions()
            playerViewModel.resendUnsentPositions()
            await onboarding.refresh()
        }
        """

    private let launchResendOutsideRefreshTask = """
        .task {
            playerViewModel.resendUnsentPositions()
        }
        .task {
            await onboarding.refresh()
        }
        """

    // verifies: sync-066 C5・sync-070 C2〜C3（起動の再送は ContentView の `.task` に在りシートに無い）
    // kills: 起動の再送をプレイヤーシートの `.task` へ移す／再送の呼出を消す・重ねる／`onboarding.refresh()` と別の `.task` へ分ける
    func testSharedSync03_launchResendIsInTheContentViewTaskNotInThePlayerSheet() {
        XCTAssertTrue(launchResendIsInContentViewTask(lines(launchResendInTask)), "正例: 在る形")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendMovedToSheet)), "負例: シートの `.task` へ移した形")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendCalledTwice)), "負例: 呼出が 2 回")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendOutsideRefreshTask)), "負例: refresh を含まない `.task`")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(".task {\n    await onboarding.refresh()\n}")), "負例: 呼出が無い")

        // 現物。
        let root = codeLines("NewsListenAppApp.swift")
        XCTAssertTrue(root.contains { $0.contains("PlayerSheetView(vm:") }, "現物にシートの内容が在る")
        XCTAssertTrue(root.contains { $0.contains("await onboarding.refresh()") }, "現物に onboarding.refresh() が在る")
        XCTAssertTrue(launchResendIsInContentViewTask(root), "起動の再送は ContentView の `.task`（onboarding.refresh() と同じブロック）に 1 回だけ在る")
        XCTAssertEqual(count(of: "resendUnsentPositions()", in: root), 1, "呼出がちょうど 1 回")

        // 名指しするシンボルが現物に在る。
        XCTAssertTrue(
            codeLines("Podcast/PodcastViewModel.swift").contains { $0.contains("func resendUnsentPositions()") },
            "resendUnsentPositions() の宣言が現物に在る")
        XCTAssertTrue(
            codeLines("Podcast/PlayerSheetView.swift").contains { $0.contains("struct PlayerSheetView") },
            "PlayerSheetView の宣言が現物に在る")
    }
}
