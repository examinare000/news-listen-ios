import Foundation
import XCTest
@testable import NewsListenApp

// 主体の離脱・認証・起動時の回収・位置の記録の振る舞いの観測。
// 各テストは、成立する振る舞いの観測と、同じ入口の正方向の対照を組にする。起きないことの観測は、対照が起きた後に見る。

// MARK: - 組み立ての補助（このファイルの中だけ）

private typealias LeaveGatewayFactory = (String?, @escaping @MainActor () -> Void) -> AccountGateway?

private struct LeaveInjectedFailure: Error {}

private func leaveSubject(_ username: String, _ key: SubjectKey?) -> Subject {
    Subject(username: username, displayName: username, role: Role(rawValue: "user"), key: key)
}

private func leaveReceipt(_ token: String, _ username: String, _ key: SubjectKey?) -> LoginReceipt {
    LoginReceipt(token: token, subject: leaveSubject(username, key))
}

private let leaveRecordedAt = Date(timeIntervalSince1970: 1_700_000_000)

private func leaveRecord(_ subject: SubjectKey, _ id: String, sent: Bool = false) -> PositionRecord {
    PositionRecord(subject: subject, episodeId: id, seconds: 10, recordedAt: leaveRecordedAt, isSent: sent)
}

@MainActor
private final class LeaveKeyHistory {
    private(set) var keys: [SubjectKey?] = []
    func record(_ key: SubjectKey?) { keys.append(key) }
}

@MainActor
private final class LeaveIdLog {
    private(set) var ids: [String] = []
    func append(_ id: String) { ids.append(id) }
}

@MainActor
private final class LeaveReceiptLog {
    private(set) var items: [LoginReceipt] = []
    func append(_ receipt: LoginReceipt) { items.append(receipt) }
}

/// 後始末・回収の closure の呼出を、音声と位置で別々に記録する。失敗は `fail…` で注入する。
@MainActor
private final class LeaveHistories {
    let audioReclaims = LeaveKeyHistory()
    let positionReclaims = LeaveKeyHistory()
    let audioClears = LeaveKeyHistory()
    let positionClears = LeaveKeyHistory()
    var preferenceClears = 0
    var failAudioClear = false
    var failPositionClear = false
}

/// 呼出ごとの台本で `fetchMe` を返す。台本が尽きたら失敗させる。
@MainActor
private final class LeaveFetchScript {
    private var steps: [Result<Subject, ApiFailure>]
    init(_ steps: [Result<Subject, ApiFailure>]) { self.steps = steps }

    func next() throws -> Subject {
        guard !steps.isEmpty else { throw UnexpectedGatewayCall(name: "fetchMe") }
        return try steps.removeFirst().get()
    }
}

@MainActor
private func leaveStubFactory(_ script: LeaveFetchScript) -> LeaveGatewayFactory {
    { _, _ in AccountGateway.stub(fetchMe: { try script.next() }, logout: {}) }
}

/// 合成 root の `AppState` と同じ形で、音声の保存庫・位置の記録の持ち主へ結ぶ。回収・削除の closure は、引数を別々の履歴にも記録する。
@MainActor
private func makeLeaveAppState(
    sessionStore: SessionStore,
    gateway: @escaping LeaveGatewayFactory,
    library: OfflineLibrary,
    records: PositionRecords,
    histories: LeaveHistories,
    nowPlaying: NowPlayingCenterSpy = NowPlayingCenterSpy()
) -> AppState {
    AppState(
        sessionStore: sessionStore,
        accountGatewayFactory: gateway,
        clearSubjectPreferences: { histories.preferenceClears += 1 },
        nowPlayingCenter: nowPlaying,
        clearOfflineLibrary: { key in
            histories.audioClears.record(key)
            if histories.failAudioClear { throw LeaveInjectedFailure() }
            try library.remove(subject: key)
        },
        bindOfflineSubject: { key in
            library.bind(subject: key)
            records.bind(subject: key)
        },
        reclaimOfflineLibrary: { key in
            histories.audioReclaims.record(key)
            try library.reclaim(keeping: key)
        },
        clearPositionRecords: { key in
            histories.positionClears.record(key)
            if histories.failPositionClear { throw LeaveInjectedFailure() }
            if let key { try records.remove(subject: key) }
        },
        reclaimPositionRecords: { key in
            histories.positionReclaims.record(key)
            try records.reclaim(keeping: key)
        })
}

/// 2 主体の音声と位置を実体で置いた `AppState` の環境。音声の大きさは自分で持つ `AudioCacheManager` から読む。
@MainActor
private final class LeaveBench {
    let cache = AudioCacheManager(fileManager: PodcastViewModelTests.MockFileManager())
    let library: OfflineLibrary
    let positionStore = InMemoryPositionStore()
    let records: PositionRecords
    let histories = LeaveHistories()
    let lifecycle = PlaybackLifecycleSpy()
    let nowPlaying = NowPlayingCenterSpy()
    let sessionStore: InMemorySessionStore
    let state: AppState

    init(token: String?, gateway: @escaping LeaveGatewayFactory) {
        let library = OfflineLibrary(store: .live(cacheManager: cache))
        let records = PositionRecords(store: positionStore.store)
        let sessionStore = InMemorySessionStore(token: token)
        self.library = library
        self.records = records
        self.sessionStore = sessionStore
        state = makeLeaveAppState(
            sessionStore: sessionStore, gateway: gateway, library: library, records: records,
            histories: histories, nowPlaying: nowPlaying)
        state.registerPlaybackLifecycle(lifecycle)
    }

    /// A・B の音声と未送信の位置を 1 件ずつ置く。
    func seedAssets() throws {
        try library.save(Data([1, 2, 3]), for: "ep-a-audio", subject: subjectA)
        try library.save(Data([4, 5, 6]), for: "ep-b-audio", subject: subjectB)
        positionStore.seed([leaveRecord(subjectA, "ep-a-audio")], for: subjectA)
        positionStore.seed([leaveRecord(subjectB, "ep-b-audio")], for: subjectB)
    }

    func hasAudio(_ subject: SubjectKey) -> Bool { cache.cacheSize(subject: subject) > 0 }
    func positionCount(_ subject: SubjectKey) -> Int { positionStore.stored(for: subject).count }
}

private enum LeaveLoginEntry: String, CaseIterable {
    case password, passkey
}

/// 画面の入口（通常・passkey）から login を 1 回通す。成功の通知はそのまま `completeLogin` へ渡し、届いた通知を記録する。
/// `receipt` が nil のときは、gateway が 401 を返す失敗にする。
@MainActor
private func leaveLogin(
    via entry: LeaveLoginEntry, receipt: LoginReceipt?, state: AppState, received: LeaveReceiptLog
) async {
    let onSuccess: (LoginReceipt) -> Void = { delivered in
        received.append(delivered)
        state.completeLogin(delivered)
    }
    switch entry {
    case .password:
        let gateway = AccountGateway.stub(
            login: { _, _ in
                guard let receipt else { throw ApiFailure.unauthorized }
                return receipt
            },
            logout: {})
        let viewModel = LoginViewModel(authentication: Authentication(gateway: gateway), onSuccess: onSuccess)
        viewModel.username = "bob"
        viewModel.password = "correct-horse-battery"
        await viewModel.submit()
    case .passkey:
        let provider = MockPasskeyProvider()
        provider.assertResult = .success(MockPasskeyProvider.makeAssertionCredential())
        let gateway = AccountGateway.stub(
            passkeyLoginOptions: {
                ("challenge-1", PasskeyAssertionOptions(rpID: "rp.example.com", challenge: Data("c".utf8), allowCredentialIDs: []))
            },
            passkeyLoginVerify: { _, _ in
                guard let receipt else { throw ApiFailure.unauthorized }
                return receipt
            },
            logout: {})
        let viewModel = PasskeyLoginViewModel(signIn: PasskeySignIn(gateway: gateway, provider: provider), onSuccess: onSuccess)
        await viewModel.performLogin()
    }
}

private enum LeaveKeyColumn: String, CaseIterable {
    case missing, malformed, valid

    var userIdField: String {
        switch self {
        case .missing: return ""
        case .malformed: return #","user_id":"bad id!""#
        case .valid: return #","user_id":"user-a""#
        }
    }

    var expectedKey: SubjectKey? { self == .valid ? subjectA : nil }
}

/// `/auth/me` が 200 で `column` の `user_id` を返す live の gateway。
private func leaveLiveGateway(_ column: LeaveKeyColumn) -> LeaveGatewayFactory {
    let body = Data(#"{"username":"alice","role":"user","display_name":"alice"\#(column.userIdField)}"#.utf8)
    return { @MainActor token, observer in
        AccountGateway.live(apiClient: APIClient(
            baseURL: URL(string: "https://api.example.com")!, apiKey: "key", sessionToken: token,
            session: MockURLSession(data: body, statusCode: 200), onUnauthorized: observer))
    }
}

private let leaveFailures: [(name: String, failure: ApiFailure)] = [
    ("通信断", .network(URLError(.notConnectedToInternet))),
    ("5xx", .server(status: 503)),
    ("decode 失敗", .decoding),
]

// MARK: - 振る舞いの観測

@MainActor
final class SubjectLeaveAuthRepairOracleTests: XCTestCase {

    // MARK: 401 の経路

    private func stampedClient(_ harness: AppStateHarness, file: StaticString = #filePath, line: UInt = #line) -> APIClient? {
        let client = harness.currentClient()
        XCTAssertNotNil(client, "client を作れた", file: file, line: line)
        return client
    }

    /// その client で認証の要求を 1 回送る（応答は 401）。
    private func sendRequest(_ client: APIClient?) async {
        guard let client else { return }
        _ = try? await AccountGateway.live(apiClient: client).fetchMe()
    }

    // verifies: sync-020 C4（401 は送った token が今の保存 token のときだけ離脱させる）
    // kills: 旧い token の 401 で離脱する／token 無しの 401 で離脱する／現 token の 401 で離脱しない
    func testIosContract20_unauthorizedLeavesOnlyForTheTokenThatWasSent() async throws {
        // 経路 1: 合成 root の currentClient と同じ形。
        func harnessLoggedOut() -> (harness: AppStateHarness, store: InMemorySessionStore, session: MockURLSession, clears: LeaveKeyHistory) {
            let store = InMemorySessionStore()
            let session = MockURLSession(data: Data("{}".utf8), statusCode: 401)
            let clears = LeaveKeyHistory()
            let harness = makeAppStateHarness(
                session: session, sessionStore: store, clearOfflineLibrary: { clears.record($0) })
            return (harness, store, session, clears)
        }

        // 現 token: A の token で出した要求の 401 は離脱させる。
        do {
            let env = harnessLoggedOut()
            env.harness.login(leaveReceipt("token-a", "alice", subjectA))
            let client = stampedClient(env.harness)
            let before = env.clears.keys.count
            await sendRequest(client)
            XCTAssertEqual(env.harness.state.session, .anonymous, "現 token の 401 で未認証になる")
            XCTAssertNil(env.store.token, "現 token の 401 で token が消える")
            XCTAssertEqual(env.clears.keys.count, before + 1, "現 token の 401 で後始末が 1 回走る")
        }

        // 旧い token: A の client を作った後で B が login した。A の token の 401 は無視する。
        do {
            let env = harnessLoggedOut()
            env.harness.login(leaveReceipt("token-a", "alice", subjectA))
            let oldClient = stampedClient(env.harness)
            env.harness.login(leaveReceipt("token-b", "bob", subjectB))
            let before = env.clears.keys.count
            XCTAssertEqual(before, 1, "前提: B の login が直接交代で A の後始末を 1 回走らせた")
            await sendRequest(oldClient)
            XCTAssertEqual(
                env.session.lastRequest?.value(forHTTPHeaderField: "Authorization")?.contains("token-a"), true,
                "前提: 旧 token で出した要求が 401 を受けた")
            XCTAssertEqual(env.harness.state.currentSubject?.key, subjectB, "旧 token の 401 で B のまま")
            XCTAssertEqual(env.store.token, "token-b", "旧 token の 401 で保存 token が変わらない")
            XCTAssertEqual(env.clears.keys.count, before, "旧 token の 401 の前後で後始末の数が変わらない")
        }

        // nil: 未認証で作った client の要求（Authorization 無し）の 401 は無視する。
        do {
            let env = harnessLoggedOut()
            let anonymousClient = stampedClient(env.harness)
            env.harness.login(leaveReceipt("token-a", "alice", subjectA))
            let before = env.clears.keys.count
            await sendRequest(anonymousClient)
            XCTAssertNotNil(env.session.lastRequest, "前提: token 無しの client で要求が送られた")
            XCTAssertNil(env.session.lastRequest?.value(forHTTPHeaderField: "Authorization"), "前提: 送った要求に Authorization が無い")
            XCTAssertEqual(env.harness.state.currentSubject?.key, subjectA, "token 無しの 401 で A のまま")
            XCTAssertEqual(env.store.token, "token-a", "token 無しの 401 で保存 token が変わらない")
            XCTAssertEqual(env.clears.keys.count, before, "token 無しの 401 の前後で後始末の数が変わらない")
        }

        // 経路 2: resolve() の gateway。
        func scriptedBench(_ scripted: ScriptedURLSession) -> LeaveBench {
            LeaveBench(token: "token-a") { @MainActor token, observer in
                AccountGateway.live(apiClient: APIClient(
                    baseURL: URL(string: "https://api.example.com")!, apiKey: "key", sessionToken: token,
                    session: scripted, onUnauthorized: observer))
            }
        }

        do {
            let scripted = ScriptedURLSession()
            scripted.configure(method: "GET", path: "/auth/me", status: 401)
            let bench = scriptedBench(scripted)
            await bench.state.resolve()
            XCTAssertEqual(bench.state.session, .anonymous, "resolve の 401 で未認証になる")
            XCTAssertNil(bench.sessionStore.token, "resolve の 401 で token が消える")
        }

        do {
            let scripted = ScriptedURLSession()
            scripted.configurePending(method: "GET", path: "/auth/me")
            let bench = scriptedBench(scripted)
            let resolving = Task { await bench.state.resolve() }
            await scripted.waitUntilRequested(method: "GET", path: "/auth/me")
            bench.state.completeLogin(leaveReceipt("token-b", "bob", subjectB))
            let before = bench.histories.audioClears.keys.count
            scripted.release(method: "GET", path: "/auth/me", status: 401)
            await resolving.value
            XCTAssertEqual(bench.state.currentSubject?.key, subjectB, "旧 token の resolve の 401 で B のまま")
            XCTAssertEqual(bench.sessionStore.token, "token-b", "旧 token の resolve の 401 で保存 token が変わらない")
            XCTAssertEqual(bench.histories.audioClears.keys.count, before, "旧 token の resolve の 401 の前後で後始末の数が変わらない")
        }
    }

    // MARK: 離脱の後始末の失敗

    // verifies: sync-021 C7（失敗した手順を全部報告し、残りの手順は実行する）
    // kills: 直接交代だけ失敗の情報を消す／401 の失効だけ失敗の情報を消す／位置の失敗を数えない／失敗で後続の手順を飛ばす
    func testIosContract21_everyDepartureReportsEveryFailedPart() async {
        enum Entry: String, CaseIterable { case logout, expiry, directSwap }
        enum Failure: String, CaseIterable {
            case none, audio, positions, both
            var expected: [SubjectCleanupFailedPart]? {
                switch self {
                case .none: return nil
                case .audio: return [.offlineLibrary]
                case .positions: return [.positionRecords]
                case .both: return [.offlineLibrary, .positionRecords]
                }
            }
        }

        for entry in Entry.allCases {
            for failure in Failure.allCases {
                let label = "\(entry.rawValue)×\(failure.rawValue)"
                let bench = LeaveBench(token: nil, gateway: leaveStubFactory(LeaveFetchScript([])))
                bench.state.completeLogin(leaveReceipt("token-a", "alice", subjectA))
                XCTAssertNil(bench.state.lastCleanupIncomplete, "\(label): 前提: 離脱の前は失敗なし")
                bench.histories.failAudioClear = failure == .audio || failure == .both
                bench.histories.failPositionClear = failure == .positions || failure == .both

                switch entry {
                case .logout: await bench.state.logout()
                case .expiry: bench.state.sessionExpiryObserver(sentToken: "token-a")()
                case .directSwap: bench.state.completeLogin(leaveReceipt("token-b", "bob", subjectB))
                }

                XCTAssertEqual(bench.state.lastCleanupIncomplete?.failedParts, failure.expected, "\(label): 失敗した対象の列")
                XCTAssertEqual(bench.lifecycle.stopForLogoutCallCount, 1, "\(label): 再生の停止が 1 回")
                XCTAssertEqual(bench.nowPlaying.clearCallCount, 1, "\(label): ロック画面の消去が 1 回")
                XCTAssertEqual(bench.histories.preferenceClears, 1, "\(label): 設定の消去が 1 回")
                XCTAssertEqual(bench.histories.audioClears.keys, [subjectA], "\(label): 音声の削除が離脱主体の key で 1 回")
                XCTAssertEqual(bench.histories.positionClears.keys, [subjectA], "\(label): 位置の削除が離脱主体の key で 1 回")
            }
        }
    }

    // MARK: 起動の失敗と回収

    private func assertAssets(
        _ bench: LeaveBench, a: Bool, b: Bool, _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(bench.hasAudio(subjectA), a, "\(label): A の音声", file: file, line: line)
        XCTAssertEqual(bench.hasAudio(subjectB), b, "\(label): B の音声", file: file, line: line)
        XCTAssertEqual(bench.positionCount(subjectA), a ? 1 : 0, "\(label): A の位置", file: file, line: line)
        XCTAssertEqual(bench.positionCount(subjectB), b ? 1 : 0, "\(label): B の位置", file: file, line: line)
    }

    // verifies: sync-061 C1・C3・C4・C5（失敗の間は回収せず、確定で音声と位置を 1 回ずつ回収する）
    // kills: decode 失敗・5xx・通信断で回収する／再試行で位置を全部回収する／再試行で 401 に確定しても位置を回収しない／認証に確定しても回収を済ませたことにする
    func testSharedLeave08_noReclaimAndNoLossBeforeResolutionThenExactlyOnce() async throws {
        for (name, failure) in leaveFailures {
            let subjectOfA = leaveSubject("alice", subjectA)

            // 列 1: 確定の前。
            do {
                let bench = LeaveBench(token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(failure)])))
                try bench.seedAssets()
                await bench.state.resolve()
                XCTAssertEqual(bench.state.session, .unavailable(failure), "\(name) 列1: 状態")
                XCTAssertEqual(bench.sessionStore.token, "token-a", "\(name) 列1: token を保持")
                assertAssets(bench, a: true, b: true, "\(name) 列1")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [], "\(name) 列1: 音声の回収の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [], "\(name) 列1: 位置の回収の履歴")
            }

            // 列 2: 同じ失敗の再試行。
            do {
                let bench = LeaveBench(
                    token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(failure), .failure(failure)])))
                try bench.seedAssets()
                await bench.state.resolve()
                bench.state.retryResolve()
                XCTAssertEqual(bench.state.session, .resolving, "\(name) 列2: 再試行の直後は解決中")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [], "\(name) 列2: 再試行の直後の位置の回収の履歴")
                await bench.state.resolve()
                XCTAssertEqual(bench.state.session, .unavailable(failure), "\(name) 列2: 状態")
                assertAssets(bench, a: true, b: true, "\(name) 列2")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [], "\(name) 列2: 音声の回収の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [], "\(name) 列2: 位置の回収の履歴")
            }

            // 列 3: 再試行で認証に確定。
            do {
                let bench = LeaveBench(
                    token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(failure), .success(subjectOfA)])))
                try bench.seedAssets()
                await bench.state.resolve()
                bench.state.retryResolve()
                await bench.state.resolve()
                XCTAssertEqual(bench.state.currentSubject?.key, subjectA, "\(name) 列3: 認証に確定")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [subjectA], "\(name) 列3: 音声の回収の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [subjectA], "\(name) 列3: 位置の回収の履歴")
                assertAssets(bench, a: true, b: false, "\(name) 列3")
            }

            // 列 4: 再試行で 401。
            do {
                let bench = LeaveBench(
                    token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(failure), .failure(.unauthorized)])))
                try bench.seedAssets()
                await bench.state.resolve()
                bench.state.retryResolve()
                await bench.state.resolve()
                XCTAssertEqual(bench.state.session, .anonymous, "\(name) 列4: 未認証に確定")
                XCTAssertNil(bench.sessionStore.token, "\(name) 列4: token が消える")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [nil], "\(name) 列4: 音声の回収の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [nil], "\(name) 列4: 位置の回収の履歴")
                assertAssets(bench, a: false, b: false, "\(name) 列4")
            }
        }
    }

    // MARK: login による確定

    // verifies: sync-062 C2・C3・C6（通常と passkey の成功の通知が確定の入口まで届き、回収は起動 1 回）
    // kills: 成功の通知を key があると落とす／未確定からの login で位置を 2 回回収する／logout の後の login で再回収する／passkey だけ位置を 2 回回収する
    func testSharedLeave09_bothLoginEntriesConfirmTheSubjectAndReclaimOnce() async throws {
        let unreachable = ApiFailure.network(URLError(.notConnectedToInternet))
        let receiptB = leaveReceipt("token-b", "bob", subjectB)

        for entry in LeaveLoginEntry.allCases {
            let name = entry.rawValue

            // 未確定からの login。
            do {
                let received = LeaveReceiptLog()
                let bench = LeaveBench(token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(unreachable)])))
                try bench.seedAssets()
                await bench.state.resolve()
                guard case .unavailable = bench.state.session else { return XCTFail("\(name): 前提: 未確定") }

                await leaveLogin(via: entry, receipt: receiptB, state: bench.state, received: received)

                XCTAssertEqual(received.items, [receiptB], "\(name): 成功の通知が key つきの receipt のまま 1 回届く")
                XCTAssertEqual(bench.state.currentSubject?.key, subjectB, "\(name): B に確定")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [subjectB], "\(name): 音声の回収の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [subjectB], "\(name): 位置の回収の履歴")
                assertAssets(bench, a: false, b: true, "\(name): login の後")

                // logout → A の login（同じ入口）。
                await bench.state.logout()
                await leaveLogin(
                    via: entry, receipt: leaveReceipt("token-a2", "alice", subjectA), state: bench.state, received: received)
                XCTAssertEqual(bench.state.currentSubject?.key, subjectA, "\(name): 再 login で A に確定")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [subjectB], "\(name): logout の後の login で音声の履歴が増えない")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [subjectB], "\(name): logout の後の login で位置の履歴が増えない")
            }

            // 失敗では通知しない。
            do {
                let received = LeaveReceiptLog()
                let bench = LeaveBench(token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.failure(unreachable)])))
                try bench.seedAssets()
                await bench.state.resolve()

                await leaveLogin(via: entry, receipt: nil, state: bench.state, received: received)

                XCTAssertEqual(received.items, [], "\(name): 失敗では成功の通知が届かない")
                XCTAssertEqual(bench.state.session, .unavailable(unreachable), "\(name): 失敗で状態が変わらない")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [], "\(name): 失敗で音声の履歴が増えない")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [], "\(name): 失敗で位置の履歴が増えない")
            }

            // 対照: getMe で A に確定する。
            do {
                let received = LeaveReceiptLog()
                let bench = LeaveBench(
                    token: "token-a", gateway: leaveStubFactory(LeaveFetchScript([.success(leaveSubject("alice", subjectA))])))
                try bench.seedAssets()
                await bench.state.resolve()
                XCTAssertEqual(received.items, [], "\(name) 対照: getMe の確定は login の成功の通知を出さない")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [subjectA], "\(name) 対照: 音声の履歴")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [subjectA], "\(name) 対照: 位置の履歴")

                await leaveLogin(via: entry, receipt: receiptB, state: bench.state, received: received)
                XCTAssertEqual(bench.state.currentSubject?.key, subjectB, "\(name) 対照: B の login は通る")
                XCTAssertEqual(bench.histories.audioReclaims.keys, [subjectA], "\(name) 対照: B の login の後も音声の履歴は変わらない")
                XCTAssertEqual(bench.histories.positionReclaims.keys, [subjectA], "\(name) 対照: B の login の後も位置の履歴は変わらない")
            }
        }
    }

    // MARK: key の欠けた応答

    private func audioExists(_ rig: PlaybackEntryRig, _ id: String, for subject: SubjectKey) -> Bool {
        rig.library.bind(subject: subject)
        defer { rig.library.bind(subject: nil) }
        return rig.library.has(id)
    }

    /// 合成 root の起動時と同じ「束縛なし」から始めた rig と、その実体へ結んだ `AppState`。
    private func unboundRig(
        _ column: LeaveKeyColumn, online: Bool = true
    ) -> (rig: PlaybackEntryRig, state: AppState, histories: LeaveHistories) {
        let rig = PlaybackEntryRig(online: online)
        rig.library.bind(subject: nil)
        rig.records.bind(subject: nil)
        let histories = LeaveHistories()
        let state = makeLeaveAppState(
            sessionStore: InMemorySessionStore(token: "token-a"), gateway: leaveLiveGateway(column),
            library: rig.library, records: rig.records, histories: histories, nowPlaying: rig.spy)
        return (rig, state, histories)
    }

    // verifies: sync-063 C2〜C4（key の欠けた応答では全主体を回収し、ダウンロードは取得 0・保存 0、再生はキャッシュなしで続く）
    // kills: key 無しのダウンロードに既定の主体を渡す／起動の確定で key が無いと回収を呼ばない／key が無いと再生を拒む・オフラインで拒まない
    func testSharedLeave10_missingKeyRejectsDownloadAndContinuesWithoutCache() async throws {
        // 起動時の回収。ダウンロード・再生とは別の新しい環境で見る。
        for column in LeaveKeyColumn.allCases {
            let (rig, state, histories) = unboundRig(column)
            try rig.library.save(Data([1, 2, 3]), for: "ep-a-cached", subject: subjectA)
            try rig.library.save(Data([4, 5, 6]), for: "ep-b-cached", subject: subjectB)
            rig.store.seed([leaveRecord(subjectA, "ep-a-cached")], for: subjectA)
            rig.store.seed([leaveRecord(subjectB, "ep-b-cached")], for: subjectB)
            XCTAssertTrue(audioExists(rig, "ep-a-cached", for: subjectA), "\(column.rawValue): 前提: A の音声が在る")
            XCTAssertTrue(audioExists(rig, "ep-b-cached", for: subjectB), "\(column.rawValue): 前提: B の音声が在る")
            XCTAssertEqual(rig.store.stored(for: subjectA).count, 1, "\(column.rawValue): 前提: A の位置が在る")
            XCTAssertEqual(rig.store.stored(for: subjectB).count, 1, "\(column.rawValue): 前提: B の位置が在る")

            await state.resolve()

            XCTAssertNotNil(state.currentSubject, "\(column.rawValue): 認証が続く")
            XCTAssertEqual(state.currentSubject?.key, column.expectedKey, "\(column.rawValue): 主体の key")
            let expectedHistory: [SubjectKey?] = [column.expectedKey]
            XCTAssertEqual(histories.audioReclaims.keys, expectedHistory, "\(column.rawValue): 音声の回収の履歴")
            XCTAssertEqual(histories.positionReclaims.keys, expectedHistory, "\(column.rawValue): 位置の回収の履歴")
            XCTAssertEqual(rig.store.stored(for: subjectA).count, column == .valid ? 1 : 0, "\(column.rawValue): A の位置")
            XCTAssertEqual(rig.store.stored(for: subjectB).count, 0, "\(column.rawValue): B の位置")
            XCTAssertEqual(audioExists(rig, "ep-a-cached", for: subjectA), column == .valid, "\(column.rawValue): A の音声")
            XCTAssertFalse(audioExists(rig, "ep-b-cached", for: subjectB), "\(column.rawValue): B の音声")
        }

        // ダウンロード。置いた資産と別の id を使い、資産を置かない新しい環境で見る。
        for column in LeaveKeyColumn.allCases {
            for online in [true, false] {
                let label = "\(column.rawValue)・\(online ? "オンライン" : "オフライン")"
                let (rig, state, _) = unboundRig(column, online: online)
                await state.resolve()
                let fetchLog = LeaveIdLog()
                let downloads = OfflineDownloads(
                    library: rig.library,
                    fetchEpisode: { id in
                        fetchLog.append(id)
                        if !rig.network.isOnline { throw ApiFailure.network(URLError(.notConnectedToInternet)) }
                        return EntryFixture.playable(id)
                    },
                    downloadAudio: { url in try await rig.download.download(url) },
                    currentSubject: { state.currentSubject?.key })

                let outcome: Result<DownloadReceipt, Error>
                do {
                    outcome = .success(try await downloads.download(episodeId: "ep-target"))
                } catch {
                    outcome = .failure(error)
                }

                if column == .valid {
                    XCTAssertEqual(fetchLog.ids, ["ep-target"], "\(label): 取得が 1 回")
                    if online {
                        XCTAssertEqual(try outcome.get(), .saved, "\(label): 保存できる")
                        XCTAssertEqual(rig.gateway.downloads.count, 1, "\(label): ダウンロードが 1 回")
                        XCTAssertTrue(audioExists(rig, "ep-target", for: subjectA), "\(label): 保存される")
                    } else {
                        guard case .failure(let error) = outcome else { return XCTFail("\(label): オフラインでは失敗する") }
                        XCTAssertEqual(
                            error as? DownloadFailure, .api(.network(URLError(.notConnectedToInternet))), "\(label): 失敗の種類")
                        XCTAssertEqual(rig.gateway.downloads.count, 0, "\(label): ダウンロード 0")
                        XCTAssertFalse(audioExists(rig, "ep-target", for: subjectA), "\(label): 保存されない")
                    }
                } else {
                    guard case .failure(let error) = outcome else { return XCTFail("\(label): key が無いとダウンロードを拒む") }
                    XCTAssertTrue(error is DownloadFailure, "\(label): 拒否の種類")
                    XCTAssertEqual(fetchLog.ids, [], "\(label): 取得 0")
                    XCTAssertEqual(rig.gateway.downloads.count, 0, "\(label): ダウンロード 0")
                    XCTAssertFalse(audioExists(rig, "ep-target", for: subjectA), "\(label): 保存 0")
                }
            }
        }

        // 再生元の解決（未保存）。3 列とも同じ期待。
        for column in LeaveKeyColumn.allCases {
            let online = unboundRig(column, online: true)
            await online.state.resolve()
            online.rig.serve(EntryFixture.playable("ep-target"))
            await online.rig.coordinator.startEpisode(EntryFixture.playable("ep-target"))
            XCTAssertEqual(online.rig.gateway.fetches, ["ep-target"], "\(column.rawValue)・オンライン: 取り直しが 1 回")
            XCTAssertNil(online.rig.coordinator.notice, "\(column.rawValue)・オンライン: 知らせは出ない")
            XCTAssertNotEqual(online.rig.coordinator.session.stateKind, "idle", "\(column.rawValue)・オンライン: 再生へ進む")

            let offline = unboundRig(column, online: false)
            await offline.state.resolve()
            offline.rig.serve(EntryFixture.playable("ep-target"))
            await offline.rig.coordinator.startEpisode(EntryFixture.playable("ep-target"))
            XCTAssertEqual(offline.rig.coordinator.notice, .failure(.offlineUncached), "\(column.rawValue)・オフライン: 開始を拒み知らせを出す")
            XCTAssertEqual(offline.rig.gateway.fetches, [], "\(column.rawValue)・オフライン: 取得 0")
            XCTAssertEqual(offline.rig.coordinator.session.stateKind, "idle", "\(column.rawValue)・オフライン: 再生は始まらない")
        }
    }

    // MARK: 離脱と位置の記録

    private func waitForSends(_ log: LeaveIdLog, expected: Int) async {
        for _ in 0..<500 {
            if log.ids.count >= expected { break }
            await Task.yield()
        }
        // 余分な送信が無いことを見るため、達した後も同じ上限の分だけ流す。
        for _ in 0..<500 { await Task.yield() }
    }

    // verifies: sync-064 C3・C4（離脱する主体の記録は未送信も含め送らずに消え、別の主体の記録は残る）
    // kills: 離脱で送信済みだけを残す／401 の失効だけ A の送信済みを残す／logout で B の送信済みを消す／直接交代で B の未送信を消す
    func testSharedLeave11_departureRemovesAllOfTheLeavingSubjectAndNothingElse() async throws {
        enum Departure: String, CaseIterable { case logout, expiry, directSwap, control }

        for departure in Departure.allCases {
            let label = departure.rawValue
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("subject-leave-\(UUID().uuidString)", isDirectory: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let files = PositionRecordFiles(directory: directory)
            let records = PositionRecords(store: .live(files: files))
            let histories = LeaveHistories()
            let state = makeLeaveAppState(
                sessionStore: InMemorySessionStore(),
                gateway: leaveStubFactory(LeaveFetchScript([])),
                library: OfflineLibrary(store: .live(cacheManager: AudioCacheManager(fileManager: PodcastViewModelTests.MockFileManager()))),
                records: records, histories: histories)
            let sends = LeaveIdLog()
            let reporter = PositionReporter(
                updatePosition: { id, seconds, _ in
                    sends.append(id)
                    return EntryFixture.playable(id, serverPosition: seconds)
                },
                markCompleted: { _ in },
                onPositionSaved: { _ in },
                onCompletionRecorded: {},
                beginBackgroundTask: { {} },
                records: records,
                connectivity: makeSilentConnectivity())

            // A の送信済み・未送信を置き、A で確定する（起動の回収はここで済む）。その後で B の記録を置く。
            try files.write([leaveRecord(subjectA, "ep-a-sent", sent: true), leaveRecord(subjectA, "ep-a-unsent")], for: subjectA)
            state.completeLogin(leaveReceipt("token-a", "alice", subjectA))
            try files.write([leaveRecord(subjectB, "ep-b-sent", sent: true), leaveRecord(subjectB, "ep-b-unsent")], for: subjectB)
            let bBefore = files.read(subjectB)
            XCTAssertEqual(files.read(subjectA).count, 2, "\(label): 前提: A の記録が在る")
            XCTAssertEqual(bBefore.count, 2, "\(label): 前提: B の記録が在る")

            switch departure {
            case .logout: await state.logout()
            case .expiry: state.sessionExpiryObserver(sentToken: "token-a")()
            case .directSwap: state.completeLogin(leaveReceipt("token-b", "bob", subjectB))
            case .control: break
            }

            if departure == .control {
                XCTAssertEqual(files.read(subjectA).count, 2, "\(label): 離脱なしでは A の記録が残る")
            } else {
                XCTAssertEqual(files.read(subjectA), [], "\(label): 保存先の A の記録が 0 件")
                XCTAssertEqual(files.read(subjectB).filter(\.isSent), bBefore.filter(\.isSent), "\(label): B の送信済みが不変")
                XCTAssertEqual(files.read(subjectB).filter { !$0.isSent }, bBefore.filter { !$0.isSent }, "\(label): B の未送信が不変")
            }

            let expectedSends: [String]
            switch departure {
            case .logout, .expiry: expectedSends = []
            case .directSwap: expectedSends = ["ep-b-unsent"]
            case .control: expectedSends = ["ep-a-unsent"]
            }
            reporter.resendUnsent()
            await waitForSends(sends, expected: expectedSends.count)
            XCTAssertEqual(sends.ids, expectedSends, "\(label): 再送で送られた id")
        }
    }

    // MARK: 確定の前の位置

    // verifies: sync-066 C2・C3・C5（確定の前は位置の記録を残して送らず、確定の後に今の主体の分だけ再送する）
    // kills: decode 失敗・5xx・通信断で位置を回収する／接続の復帰で位置を回収する／再試行で位置を全部回収する／確定の後に別の主体の分を送る
    func testSharedLeave13SharedSync03_positionsSurviveUntilResolutionThenResend() async throws {
        for (name, failure) in leaveFailures {
            let rig = PlaybackEntryRig()
            rig.records.bind(subject: nil)
            rig.library.bind(subject: nil)
            rig.store.seed([leaveRecord(subjectA, "ep-a-unsent")], for: subjectA)
            rig.store.seed([leaveRecord(subjectB, "ep-b-unsent")], for: subjectB)
            let script = LeaveFetchScript([.failure(failure), .success(leaveSubject("alice", subjectA))])
            let state = makeLeaveAppState(
                sessionStore: InMemorySessionStore(token: "token-a"), gateway: leaveStubFactory(script),
                library: rig.library, records: rig.records, histories: LeaveHistories(), nowPlaying: rig.spy)

            await state.resolve()
            await rig.settle()
            XCTAssertEqual(state.session, .unavailable(failure), "\(name): 失敗の直後は未確定")
            XCTAssertEqual(rig.store.stored(for: subjectA).count, 1, "\(name): 失敗の直後に A の記録が残る")
            XCTAssertEqual(rig.store.stored(for: subjectB).count, 1, "\(name): 失敗の直後に B の記録が残る")
            XCTAssertEqual(rig.gateway.updates.count, 0, "\(name): 失敗の直後は送信 0")

            rig.network.isOnline = false
            rig.network.isOnline = true
            await rig.settle()
            XCTAssertEqual(rig.gateway.updates.count, 0, "\(name): 未確定の間の接続の復帰で送信 0")
            XCTAssertEqual(rig.store.stored(for: subjectA).count, 1, "\(name): 接続の復帰の後も A の記録が残る")
            XCTAssertEqual(rig.store.stored(for: subjectB).count, 1, "\(name): 接続の復帰の後も B の記録が残る")

            state.retryResolve()
            XCTAssertEqual(state.session, .resolving, "\(name): 再試行の直後は解決中")
            XCTAssertEqual(rig.store.stored(for: subjectA).count, 1, "\(name): 再試行の直後に A の記録が残る")
            XCTAssertEqual(rig.store.stored(for: subjectB).count, 1, "\(name): 再試行の直後に B の記録が残る")

            await state.resolve()
            XCTAssertEqual(state.currentSubject?.key, subjectA, "\(name): 認証に確定")
            rig.viewModel.resendUnsentPositions()
            await rig.waitUntil("\(name): 確定の後の再送") { rig.gateway.updates.count >= 1 }
            await rig.settle()
            XCTAssertEqual(rig.gateway.updates.map(\.id), ["ep-a-unsent"], "\(name): 今の主体の未送信だけを送る")
        }
    }

    // MARK: 再送の記録時刻

    // verifies: sync-070 C2〜C4（初回の送信が失敗した記録は、どの契機の再送でも同じ記録時刻のまま再送される）
    // kills: 接続の復帰の再送だけ記録時刻を進める／次の送信の再送だけ記録時刻を進める／起動の再送で記録時刻を取り直す
    func testSharedSync03_unsentRecordIsResentWithTheSameTimeOnEveryTrigger() async throws {
        enum Trigger: String, CaseIterable { case reconnect, launch, nextSend }
        let failures: [(name: String, failure: ApiFailure)] = [
            ("通信断", .network(URLError(.notConnectedToInternet))),
            ("5xx", .server(status: 503)),
        ]

        for (failureName, failure) in failures {
            for trigger in Trigger.allCases {
                let label = "\(failureName)・\(trigger.rawValue)"
                let calls = LeaveIdLog()
                let rig = PlaybackEntryRig(updatePosition: { id, seconds, _ in
                    calls.append(id)
                    if calls.ids.count == 1 { throw failure }
                    return EntryFixture.playable(id, serverPosition: seconds)
                })

                try await rig.play("ep-x")
                await rig.engine.send(.timeUpdate(seconds: 30, duration: 300))
                rig.coordinator.togglePlayPause()
                await rig.waitUntil("\(label): 初回の送信") { rig.gateway.updates.count >= 1 }
                await rig.settle()
                let firstRecordedAt = rig.gateway.recordedAts.first
                XCTAssertEqual(rig.gateway.updates.map(\.id), ["ep-x"], "\(label): 前提: 初回の送信が 1 件")
                XCTAssertEqual(rig.store.stored(for: subjectA).filter { !$0.isSent }.map(\.episodeId), ["ep-x"], "\(label): 前提: 未送信が残る")

                rig.clock.advance(60)
                var expectedUpdates = 2
                switch trigger {
                case .reconnect:
                    rig.network.isOnline = false
                    rig.network.isOnline = true
                case .launch:
                    rig.viewModel.resendUnsentPositions()
                case .nextSend:
                    try await rig.play("ep-y")
                    await rig.engine.send(.timeUpdate(seconds: 20, duration: 300))
                    rig.coordinator.togglePlayPause()
                    expectedUpdates = 3
                }
                await rig.waitUntil("\(label): 再送") { rig.gateway.updates.count >= expectedUpdates }
                await rig.settle()

                let updates = rig.gateway.updates
                let times = rig.gateway.recordedAts
                XCTAssertEqual(updates.count, times.count, "\(label): 前提: 送信と記録時刻の件数が揃う")
                let sendsOfX = updates.indices.filter { updates[$0].id == "ep-x" }
                XCTAssertEqual(sendsOfX.count, 2, "\(label): ep-x の送信が初回と再送の 2 件")
                if sendsOfX.count == 2 {
                    XCTAssertEqual(updates[sendsOfX[1]].seconds, updates[sendsOfX[0]].seconds, "\(label): 秒が初回と等しい")
                    XCTAssertEqual(times[sendsOfX[1]], firstRecordedAt, "\(label): 記録時刻が初回と等しい")
                }
                XCTAssertNotEqual(firstRecordedAt, rig.clock.now, "\(label): 前提: 時計は進んでいる")
            }
        }
    }
}
