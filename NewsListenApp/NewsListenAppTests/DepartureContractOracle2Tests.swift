import XCTest
@testable import NewsListenApp

/// 主体の離脱・起動時の解決と回収・合成 root と設定の配線の条件のうち、条件を崩しても落ちるテストが無かったものの観測。
///
/// 字面の観測は、判定を合成の文字列の正例・負例に通してから、本物のファイルに当てる。
@MainActor
final class DepartureContractOracle2Tests: XCTestCase {

    private let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 組み立て

    @MainActor
    private final class ReclaimLog {
        private(set) var keys: [SubjectKey?] = []
        func record(_ key: SubjectKey?) { keys.append(key) }
    }

    /// `AppState` を直接組み、実 `PositionRecords` と `InMemoryPositionStore` へ結ぶ。
    @MainActor
    private final class PositionRig {
        let store = InMemoryPositionStore()
        let records: PositionRecords
        let reclaims = ReclaimLog()
        let state: AppState

        init(urlSession: URLSessionProtocol, token: String? = nil) {
            let records = PositionRecords(store: store.store)
            self.records = records
            let reclaims = self.reclaims
            state = AppState(
                sessionStore: InMemorySessionStore(token: token),
                accountGatewayFactory: { token, onUnauthorized in
                    AccountGateway.live(apiClient: APIClient(
                        baseURL: URL(string: "https://api.example.com")!, apiKey: "key", sessionToken: token,
                        session: urlSession, onUnauthorized: onUnauthorized))
                },
                nowPlayingCenter: NowPlayingCenterSpy(),
                clearOfflineLibrary: { _ in },
                bindOfflineSubject: { records.bind(subject: $0) },
                clearPositionRecords: { key in if let key { try records.remove(subject: key) } },
                reclaimPositionRecords: { key in
                    reclaims.record(key)
                    try records.reclaim(keeping: key)
                })
        }
    }

    private func storedValue(_ subject: SubjectKey, _ id: String, isSent: Bool) -> PositionRecord {
        PositionRecord(subject: subject, episodeId: id, seconds: 10, recordedAt: recordedAt, isSent: isSent)
    }

    private func codeLines(_ relative: String) -> [String] {
        ResumeWiringSource.codeLines(in: SourceGrep.appRoot.appendingPathComponent(relative))
    }

    private func hit(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private func trimmed(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }

    /// 全 production の非コメント行（相対パスと行）。
    private func productionLines() -> [(path: String, text: String)] {
        SourceGrep.swiftFiles().flatMap { url in
            ResumeWiringSource.codeLines(in: url).map { (path: SourceGrep.relativePath(url), text: $0) }
        }
    }

    // MARK: - 離脱と起動時の回収

    // verifies: sync-064 C4（shared-leave-11）。CI-10
    func testSharedLeave11_logoutAndExpiryKeepTheOtherSubjectsRecords() async {
        for departsByLogout in [true, false] {
            let label = departsByLogout ? "logout" : "失効"
            let rig = PositionRig(urlSession: MockURLSession(data: Data("{}".utf8), statusCode: 200))
            rig.state.completeLogin(LoginReceipt(
                token: "tA",
                subject: Subject(username: "alice", displayName: "alice", role: Role(rawValue: "user"), key: subjectA)))
            rig.records.record(episodeId: "a", seconds: 10, at: recordedAt)
            // 起動時の回収が済んだ後に置く（先に置くと回収が消す）。
            rig.store.seed([storedValue(subjectB, "b", isSent: true)], for: subjectB)
            XCTAssertEqual(rig.store.stored(for: subjectA).map(\.episodeId), ["a"], "\(label): 前提")

            if departsByLogout {
                await rig.state.logout()
            } else {
                rig.state.handle(failure: .unauthorized, sentToken: "tA")
            }

            XCTAssertEqual(rig.store.stored(for: subjectB).map(\.episodeId), ["b"], "\(label): 他の主体の記録は残る")
            XCTAssertTrue(rig.store.stored(for: subjectA).isEmpty, "\(label): 対照: 後始末は走った")
        }
    }

    // verifies: sync-063 C6（shared-leave-10）。CI-20
    func testSharedLeave10_missingOrMalformedUserIdReclaimsThePositionRecordsOfEverySubject() async {
        for userIdField in ["", #","user_id":"bad id""#] {
            let rig = await resolved(userIdField: userIdField)
            XCTAssertNotNil(rig.state.currentSubject, "前提: 認証済み \(userIdField)")
            XCTAssertNil(rig.state.currentSubject?.key, "前提: 主体キーが無い \(userIdField)")
            XCTAssertEqual(rig.reclaims.keys, [nil], userIdField)
            XCTAssertTrue(rig.store.subjectNames.isEmpty, "全主体の記録を回収する \(rig.store.subjectNames)")
        }

        let valid = await resolved(userIdField: #","user_id":"user-a""#)
        XCTAssertEqual(valid.reclaims.keys, [subjectA], "対照")
        XCTAssertEqual(valid.store.subjectNames, [subjectA.rawValue], "対照: 現在の主体の記録だけが残る")
    }

    /// A と B の記録がある端末で、`/auth/me` が `userIdField` を足した本文を返す起動の解決を行う。
    private func resolved(userIdField: String) async -> PositionRig {
        let session = ScriptedURLSession()
        session.configure(
            method: "GET", path: "/auth/me", status: 200,
            body: Data(#"{"username":"alice","role":"user","display_name":"alice"\#(userIdField)}"#.utf8))
        let rig = PositionRig(urlSession: session, token: "tA")
        rig.store.seed([storedValue(subjectA, "a", isSent: false)], for: subjectA)
        rig.store.seed([storedValue(subjectB, "b", isSent: false)], for: subjectB)
        await rig.state.resolve()
        return rig
    }

    // verifies: sync-020 C2（ios-contract-20）。CI-15
    func testIosContract20_everyNonUnauthorizedFailureOfFetchMeBecomesUnavailableAndKeepsTheToken() async {
        let failures: [ApiFailure] = [
            .network(URLError(.timedOut)), .forbidden, .notFound(subject: .session), .conflict,
            .rateLimited(retryAfter: 3), .validation, .server(status: 500), .decoding, .unknown(status: 418),
        ]
        for failure in failures {
            let (state, store) = await resolvedFailing(failure)
            XCTAssertEqual(state.session, .unavailable(failure), "\(failure)")
            XCTAssertEqual(store.token, "tA", "\(failure)")
        }

        let (expired, store) = await resolvedFailing(.unauthorized)
        XCTAssertEqual(expired.session, .anonymous, "対照")
        XCTAssertNil(store.token, "対照")
    }

    private func resolvedFailing(_ failure: ApiFailure) async -> (AppState, InMemorySessionStore) {
        let store = InMemorySessionStore(token: "tA")
        let gateway = AccountGateway.stub(fetchMe: { throw failure })
        let state = AppState(
            sessionStore: store,
            accountGatewayFactory: { _, _ in gateway },
            nowPlayingCenter: NowPlayingCenterSpy(),
            clearOfflineLibrary: { _ in })
        await state.resolve()
        return (state, store)
    }

    // MARK: - 合成 root の配線

    private func linesFollowingLoginView(_ lines: [String]) -> [String] {
        lines.indices.filter { lines[$0].contains("LoginView(") }
            .map { index in index + 1 < lines.count ? trimmed(lines[index + 1]) : "" }
    }

    // verifies: sync-062 C2（shared-leave-09）。CI-09
    func testSharedLeave09_rootLoginClosureCallsCompleteLoginUnconditionally() {
        let opening = "    LoginView(authentication: authentication, passkeySignIn: passkeySignIn) {"
        let call = "        appState.completeLogin($0)"
        let expected = ["appState.completeLogin($0)"]
        XCTAssertEqual(linesFollowingLoginView([opening, call]), expected, "合成: 直後の呼出")
        let conditional = "        if currentClient() == nil { appState.completeLogin($0) }"
        XCTAssertNotEqual(linesFollowingLoginView([opening, conditional]), expected, "合成: 条件付き")
        let guarded = "        guard currentClient() == nil else { return }"
        XCTAssertNotEqual(linesFollowingLoginView([opening, guarded, call]), expected, "合成: 間に guard")
        let dropped = "        Task { await pushRegistration.registerIfPossible() }"
        XCTAssertNotEqual(linesFollowingLoginView([opening, dropped]), expected, "合成: 呼ばない")

        let lines = codeLines("NewsListenAppApp.swift")
        XCTAssertFalse(lines.isEmpty)
        XCTAssertEqual(linesFollowingLoginView(lines), expected)
    }

    private struct LaunchWiring: Equatable {
        var resendLines = 1
        var precededByTask = true
        var resendInResolvingBranch = 0
        var contentViewInAuthenticatedBranch = 1
        var contentViewOutsideBranch = 0
    }

    private let resendCall = "playerViewModel.resendUnsentPositions()"

    private func launchWiring(_ lines: [String]) -> LaunchWiring {
        let resendIndices = lines.indices.filter { lines[$0].contains(resendCall) }
        let precededByTask = !resendIndices.isEmpty
            && resendIndices.allSatisfy { $0 > 0 && trimmed(lines[$0 - 1]) == ".task {" }
        let resolving = branch(label: "case .resolving:", after: "switch appState.session", in: lines)
        let authenticated = branch(label: "case .authenticated:", after: "switch appState.session", in: lines)
        let allContentViews = lines.filter { $0.contains("ContentView(") }.count
        let inside = authenticated.filter { $0.contains("ContentView(") }.count
        return LaunchWiring(
            resendLines: resendIndices.count,
            precededByTask: precededByTask,
            resendInResolvingBranch: resolving.filter { $0.contains(resendCall) }.count,
            contentViewInAuthenticatedBranch: inside,
            contentViewOutsideBranch: allContentViews - inside)
    }

    /// `anchor` を含む最初の行より後で `label` から始まる枝。枝は label の次の行から、
    /// indent が label 以下で `case `・`default`・`}` のどれかで始まる最初の行の手前まで。無ければ空。
    private func branch(label: String, after anchor: String, in lines: [String]) -> [String] {
        guard let anchorIndex = lines.firstIndex(where: { $0.contains(anchor) }),
              let labelIndex = lines[anchorIndex...].firstIndex(where: { trimmed($0).hasPrefix(label) })
        else { return [] }
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        let rest = lines[(labelIndex + 1)...]
        let end = rest.firstIndex { line in
            indent(line) <= indent(lines[labelIndex])
                && ["case ", "default", "}"].contains { trimmed(line).hasPrefix($0) }
        }
        return Array(lines[(labelIndex + 1)..<(end ?? lines.count)])
    }

    private func syntheticRoot(resolvingTask: [String] = [], contentViewModifier: [String]) -> [String] {
        [
            "    switch appState.session {",
            "    case .resolving:",
            "        ProgressView()",
            "            .task {",
        ] + resolvingTask + [
            "                if await appState.resolve() {}",
            "            }",
            "    case .authenticated:",
            "        ContentView(apiClient: client)",
            "    }",
            "    TabView()",
        ] + contentViewModifier
    }

    // verifies: sync-066 C5・sync-070 C2（shared-leave-13・shared-sync-03）。CI-21
    func testSharedSync03_launchResendIsWiredInTheContentViewTaskOfTheAuthenticatedBranch() async {
        let resend = "            \(resendCall)"
        let wired = syntheticRoot(contentViewModifier: ["        .task {", resend, "        }"])
        XCTAssertEqual(launchWiring(wired), LaunchWiring(), "合成: 現物と同じ並び")
        let onAppear = syntheticRoot(contentViewModifier: ["        .onAppear {", resend, "        }"])
        XCTAssertNotEqual(launchWiring(onAppear), LaunchWiring(), "合成: onAppear")
        let taskById = syntheticRoot(contentViewModifier: ["        .task(id: x) {", resend, "        }"])
        XCTAssertNotEqual(launchWiring(taskById), LaunchWiring(), "合成: task(id:)")
        let whileResolving = syntheticRoot(resolvingTask: [resend], contentViewModifier: [])
        XCTAssertNotEqual(launchWiring(whileResolving), LaunchWiring(), "合成: 解決中の枝")
        let missing = syntheticRoot(contentViewModifier: [])
        XCTAssertNotEqual(launchWiring(missing), LaunchWiring(), "合成: 行が無い")

        let lines = codeLines("NewsListenAppApp.swift")
        XCTAssertFalse(lines.isEmpty)
        XCTAssertFalse(
            branch(label: "case .resolving:", after: "switch appState.session", in: lines).isEmpty, "解決中の枝を読めた")
        XCTAssertEqual(launchWiring(lines), LaunchWiring())

        let rig = PlaybackEntryRig()
        rig.records.record(episodeId: "e", seconds: 100, at: rig.clock.now)
        XCTAssertTrue(rig.gateway.updates.isEmpty, "前提: 未送信が 1 件")
        rig.viewModel.resendUnsentPositions()
        await rig.waitUntil("未送信の再送") { rig.storedRecord("e")?.isSent == true }
        XCTAssertEqual(rig.gateway.updates.map(\.id), ["e"])
    }

    // MARK: - 案内文・設定の key・registry の入口

    // verifies: sync-022 C6（ios-contract-22）。CI-05
    func testIosContract22_lengthGuidanceIsBuiltFromPasswordPolicyBounds() {
        let fromPolicy = #"\(PasswordPolicy.minLength)〜\(PasswordPolicy.maxLength)文字"#
        let literal = #"[0-9]+〜[0-9]+文字"#
        XCTAssertTrue(hit(literal, #"let lengthMessage = "ユーザーIDと12〜20文字のパスワードを入力してください""#), "合成: 直書き")
        XCTAssertTrue(hit(literal, #""新しいパスワードは12〜20文字にしてください""#), "合成: 直書き")
        XCTAssertFalse(hit(literal, #""新しいパスワードは\#(fromPolicy)にしてください""#), "合成: 定数から組む")

        for path in ["Settings/AccountSettingsViewModel.swift", "Admin/AdminUsersViewModel.swift"] {
            let lines = codeLines(path)
            XCTAssertFalse(lines.isEmpty, path)
            XCTAssertEqual(lines.filter { $0.contains(fromPolicy) }.count, 1, path)
            XCTAssertEqual(lines.filter { hit(literal, $0) }, [], path)
        }
    }

    // verifies: sync-023 C2（ios-contract-23）。CI-06
    func testIosContract23_preferenceKeyLiteralsOutsideTheRegistryAreExactlyTheWireKeys() {
        let keyPattern = [
            #""default_difficulty""#, #""default_playback_speed""#, #""weekly_goal_episodes""#,
            #""seen_achievement_ids""#, #""article_open_mode""#, #""time_format""#,
            #""sfx_enabled""#, #""haptics_enabled""#,
        ].joined(separator: "|")
        XCTAssertTrue(hit(keyPattern, #"_ = UserDefaults.standard.string(forKey: "default_difficulty")"#), "合成: key")
        XCTAssertFalse(hit(keyPattern, #"let x = "difficulty""#), "合成: key でない")

        let registry = "Settings/PreferenceRegistry.swift"
        let lines = productionLines()
        XCTAssertFalse(lines.isEmpty)
        let hits = lines.filter { hit(keyPattern, $0.text) }
        XCTAssertFalse(hits.filter { $0.path == registry }.isEmpty, "registry の宣言を読めた")
        let outside = Dictionary(grouping: hits.filter { $0.path != registry }, by: \.path)
            .mapValues { Set($0.map { trimmed($0.text) }) }
        XCTAssertEqual(outside, [
            "Networking/APIClient.swift": [
                #"if let defaultDifficulty { body["default_difficulty"] = defaultDifficulty }"#,
                #"if let defaultPlaybackSpeed { body["default_playback_speed"] = defaultPlaybackSpeed }"#,
                #"if let weeklyGoalEpisodes { body["weekly_goal_episodes"] = weeklyGoalEpisodes }"#,
            ],
            "Models/Preferences.swift": [
                #"case defaultDifficulty = "default_difficulty""#,
                #"case defaultPlaybackSpeed = "default_playback_speed""#,
                #"case weeklyGoalEpisodes = "weekly_goal_episodes""#,
            ],
        ])
        let defaultsOutside = lines.filter { $0.path != registry && $0.text.contains("UserDefaults") }
        XCTAssertEqual(defaultsOutside.map { "\($0.path): \(trimmed($0.text))" }, [])
    }

    // verifies: sync-023 C3（ios-contract-23）。CI-07
    func testIosContract23_registryDeclaresNoEntryThatTakesAKeyString() {
        let keyStringEntry = #"\b(func|subscript)\b[^{]*\(\s*[^)]*:\s*String\b"#
        XCTAssertTrue(
            hit(keyStringEntry, "    func string(forKey key: String) -> String? { defaults.string(forKey: key) }"),
            "合成: key 文字列で読む入口")
        XCTAssertFalse(
            hit(keyStringEntry, "    func get<Value>(_ setting: PreferenceSetting<Value>) -> Value {"), "合成: get")
        XCTAssertFalse(
            hit(keyStringEntry, "    func set<Value>(_ setting: PreferenceSetting<Value>, _ value: Value) -> Bool {"),
            "合成: set")

        let lines = codeLines("Settings/PreferenceRegistry.swift")
        XCTAssertFalse(lines.isEmpty)
        let names = lines.compactMap { line -> String? in
            guard let range = line.range(of: #"\bfunc\s+[A-Za-z0-9_]+"#, options: .regularExpression) else { return nil }
            return line[range].split(separator: " ").last.map(String.init)
        }
        XCTAssertEqual(Set(names), ["get", "set", "clearSubjectScoped", "live"])
        XCTAssertEqual(lines.filter { hit(keyStringEntry, $0) }, [])
        let extensions = productionLines().filter { hit(#"\bextension\s+PreferenceRegistry\b"#, $0.text) }
        XCTAssertEqual(extensions.map(\.path), [])
    }

    // MARK: - 確認の dialog と既定の再生速度

    // verifies: sync-081 C2（shared-sync-14）。CI-14
    func testSharedSync14_dialogHelperPassesIsActiveThroughToTheModifier() {
        let passThrough = #"ResumeChoiceModifier\(vm:\s*vm,\s*isActive:\s*isActive\)"#
        XCTAssertTrue(hit(passThrough, "        modifier(ResumeChoiceModifier(vm: vm, isActive: isActive))"), "合成: 素通し")
        XCTAssertFalse(hit(passThrough, "        modifier(ResumeChoiceModifier(vm: vm, isActive: false))"), "合成: 定数")
        XCTAssertFalse(hit(passThrough, "        modifier(ResumeChoiceModifier(vm: vm, isActive: true))"), "合成: 定数")

        let constructions = codeLines("Podcast/ResumeChoiceView.swift").filter { $0.contains("ResumeChoiceModifier(") }
        XCTAssertEqual(constructions.count, 1, "\(constructions)")
        XCTAssertEqual(constructions.filter { hit(passThrough, $0) }, constructions)
    }

    // verifies: sync-009 C3・sync-046 C4（ios-contract-09・shared-session-10）。CI-24
    func testIosContract09SharedSession10_defaultSpeedWritePathsStayInsideSettings() {
        let registryWrite = #"\.set\("#
        let speedWrite = #"\.playbackSpeed\("#
        let registryConstruction = #"PreferenceRegistry\("#
        let rootWrite = "defaultSpeed: { let r = PreferenceRegistry(); r.set(r.defaultPlaybackSpeed, 2.0); "
            + "return Float(preferencesStore.defaultPlaybackSpeed) },"
        XCTAssertTrue(hit(registryWrite, rootWrite), "合成: registry への書込")
        XCTAssertTrue(hit(registryConstruction, rootWrite), "合成: registry の構築")
        XCTAssertTrue(hit(speedWrite, "storage.write(.playbackSpeed(v))"), "合成: 保存 port への書込")
        for harmless in [
            "let ids = Set(get(seenAchievementIds))", "case playbackSpeed(Double)", "let registry: PreferenceRegistry",
        ] {
            for pattern in [registryWrite, speedWrite, registryConstruction] {
                XCTAssertFalse(hit(pattern, harmless), "合成: \(harmless) は \(pattern) に当たらない")
            }
        }

        let lines = productionLines()
        XCTAssertFalse(lines.isEmpty)
        func paths(_ pattern: String) -> [String] { lines.filter { hit(pattern, $0.text) }.map(\.path) }
        let inSettings: (String) -> Bool = { $0.hasPrefix("Settings/") }

        let setPaths = paths(registryWrite)
        XCTAssertEqual(setPaths.filter { !inSettings($0) }, [])
        XCTAssertFalse(setPaths.filter(inSettings).isEmpty)
        let speedPaths = paths(speedWrite)
        XCTAssertEqual(speedPaths.filter { !inSettings($0) && !$0.hasPrefix("Networking/") }, [])
        XCTAssertFalse(speedPaths.filter(inSettings).isEmpty)
        XCTAssertEqual(paths(registryConstruction).filter { !inSettings($0) }, ["NewsListenAppApp.swift"])
    }
}
