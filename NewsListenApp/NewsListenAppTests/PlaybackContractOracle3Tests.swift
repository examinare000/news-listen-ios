import XCTest
@testable import NewsListenApp

/// 再生の開始・次へ・再開の確認・位置の記録の条件のうち、条件を崩しても落ちるテストが無かったものの観測。
@MainActor
final class PlaybackContractOracle3Tests: XCTestCase {

    private let t1 = Date(timeIntervalSince1970: 1_700_000_000)
    private var t2: Date { t1.addingTimeInterval(1) }
    private var t3: Date { t1.addingTimeInterval(2) }

    // MARK: - 組み立て

    private enum StartRoute: CaseIterable {
        case cached
        case refetchSuccess
        case refetchFailure
    }

    /// `route` の経路で、サーバーの位置が `serverPosition` の `e` を開始する。
    private func start(_ route: StartRoute, serverPosition: Double) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig()
        let server = EntryFixture.playable("e", serverPosition: serverPosition)
        let held: Episode
        switch route {
        case .cached:
            try rig.cached("e")
            held = server
        case .refetchSuccess:
            held = EntryFixture.playable("e", serverPosition: 10)
            rig.serve(server)
        case .refetchFailure:
            rig.fetch.fail("e", with: ApiFailure.server(status: 500))
            held = server
        }
        await rig.coordinator.startEpisode(held)
        return rig
    }

    /// 保存済みの `a` を mini で開始し、40 秒まで再生した状態にする。
    private func playingA(online: Bool = true) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig(online: online)
        try rig.cached("a")
        await rig.coordinator.startEpisode(EntryFixture.playable("a"), expandsPlayer: false)
        await rig.engine.send(.ready)
        await rig.engine.send(.timeUpdate(seconds: 40, duration: 300))
        return rig
    }

    private func record(_ id: String, _ seconds: Double, at: Date, isSent: Bool) -> PositionRecord {
        PositionRecord(subject: subjectA, episodeId: id, seconds: seconds, recordedAt: at, isSent: isSent)
    }

    // MARK: - 開始

    // verifies: sync-008 C5・C6（ios-contract-08）。CI-01
    func testIosContract08_coordinatorStartSeeksOnceAndNotAgainAfterReady() async throws {
        for route in StartRoute.allCases {
            let rig = try await start(route, serverPosition: 30)
            XCTAssertEqual(rig.engine.seekLog, [30], "\(route): 開始の直後")
            await rig.engine.send(.ready)
            await rig.engine.send(.timeUpdate(seconds: 30, duration: 300))
            XCTAssertEqual(rig.engine.seekLog, [30], "\(route): 再生が始まった後に掛け直さない")

            let fromTop = try await start(route, serverPosition: 0)
            XCTAssertNotNil(fromTop.engine.loadedURL, "\(route): 前提: 開始している")
            XCTAssertEqual(fromTop.engine.seekLog, [], "\(route): 位置 0 は seek しない")
        }
    }

    // verifies: sync-015 C2（ios-contract-15）。CI-02
    func testIosContract15_reorderUpNextKeepsACurrentIndexThatIsNotZero() {
        var queue = PlaybackQueue(items: ["a", "b", "c", "d", "e"].map { EntryFixture.playable($0) }, currentIndex: 2)
        XCTAssertEqual(queue.currentIndex, 2, "前提")

        queue.reorderUpNext(fromOffsets: [0], toOffset: 2)

        XCTAssertEqual(queue.currentIndex, 2)
        XCTAssertEqual(queue.current?.id, "c")
        XCTAssertEqual(queue.upNext.map(\.id), ["e", "d"])
        XCTAssertEqual(queue.items.prefix(3).map(\.id), ["a", "b", "c"])
    }

    // verifies: sync-016 C2（ios-contract-16）。CI-03
    func testIosContract16_urlIsReturnedForAnExistingFileThatIsNotInSavedIds() throws {
        let library = OfflineLibrary(
            store: .live(cacheManager: AudioCacheManager(fileManager: PodcastViewModelTests.MockFileManager())))
        library.bind(subject: subjectA)
        try library.save(Data([1, 2, 3]), for: "a", subject: subjectA)
        library.bind(subject: subjectA)
        XCTAssertEqual(library.savedIds, [], "前提: 写しは空で、実体は残る")

        XCTAssertNotNil(library.url("a"))
        XCTAssertTrue(library.has("a"))
    }

    // MARK: - 失敗からの再開と次へ

    // verifies: sync-038 C5（shared-session-02）。CI-08
    func testSharedSession02_togglePlayPauseFromErroredReachesPlayingOfTheSameEpisode() async throws {
        let rig = PlaybackEntryRig()
        try await rig.play("b")
        await rig.engine.send(.failed(description: "boom"))
        XCTAssertEqual(rig.coordinator.session.stateKind, "errored", "前提")

        rig.coordinator.togglePlayPause()
        await rig.waitUntil("再開の読み込み") { rig.coordinator.session.stateKind == "loading" }
        await rig.engine.send(.ready)
        await rig.settle()

        XCTAssertEqual(rig.coordinator.session.stateKind, "playing")
        XCTAssertEqual(rig.coordinator.session.episodeId, "b")
        XCTAssertNotNil(rig.library.url("b"), "前提: 保存した音声がある")
        XCTAssertEqual(rig.engine.loadedURL, rig.library.url("b"))
        XCTAssertGreaterThan(rig.engine.rate, 0)
    }

    // verifies: sync-050 C3（shared-session-14）。CI-18
    func testSharedSession14_skipToNextReachesPlayingOfTheNextEpisode() async throws {
        let rig = PlaybackEntryRig()
        try await rig.play("a")
        try rig.cached("b")
        await rig.coordinator.addToQueue(EntryFixture.playable("b"))

        await rig.coordinator.skipToNext()
        await rig.engine.send(.ready)
        await rig.settle()

        XCTAssertEqual(rig.coordinator.session.stateKind, "playing")
        XCTAssertEqual(rig.coordinator.session.episodeId, "b")
        XCTAssertNotNil(rig.library.url("b"), "前提: 保存した音声がある")
        XCTAssertEqual(rig.engine.loadedURL, rig.library.url("b"))
        XCTAssertGreaterThan(rig.engine.rate, 0)
    }

    // MARK: - 拒否

    private enum Rejection: CaseIterable {
        case offlineUncached
        case generating
        case invalidURL

        var episode: Episode {
            switch self {
            case .offlineUncached: return EntryFixture.playable("b")
            case .generating: return .generating(GeneratingEpisode(content: EntryFixture.content("b")))
            case .invalidURL: return EntryFixture.playable("b", url: "https://[bad")
            }
        }
    }

    // verifies: sync-049 C7（shared-session-13）。CI-17
    func testSharedSession13_rejectedStartSendsNoPositionAndKeepsThePresentation() async throws {
        for rejection in Rejection.allCases {
            let rig = try await playingA(online: rejection != .offlineUncached)
            let presentation = rig.coordinator.presentation

            await rig.coordinator.startEpisode(rejection.episode)
            await rig.settle()

            XCTAssertTrue(rig.gateway.updates.isEmpty, "\(rejection): 位置を送らない \(rig.gateway.updates)")
            XCTAssertEqual(rig.gateway.marks, [], "\(rejection)")
            XCTAssertEqual(rig.coordinator.presentation, presentation, "\(rejection)")
        }

        let accepted = try await playingA()
        try accepted.cached("b")
        await accepted.coordinator.startEpisode(EntryFixture.playable("b"))
        await accepted.settle()
        XCTAssertEqual(accepted.gateway.updates.map(\.id), ["a"], "対照: 受け付けた開始は a の位置を送る")
        XCTAssertEqual(accepted.gateway.updates.map(\.seconds), [40])
        XCTAssertEqual(accepted.coordinator.presentation, .expanded, "対照")
    }

    // verifies: sync-051 C6（shared-session-15）。CI-19
    func testSharedSession15_rejectedSkipSendsNoPositionAndKeepsTheMiniPresentation() async throws {
        for rejection in [Rejection.generating, .offlineUncached] {
            let rig = try await playingA(online: rejection != .offlineUncached)
            await rig.coordinator.addToQueue(rejection.episode)
            XCTAssertEqual(rig.coordinator.presentation, .mini, "\(rejection): 前提")

            await rig.coordinator.skipToNext()
            await rig.settle()

            XCTAssertTrue(rig.gateway.updates.isEmpty, "\(rejection): 位置を送らない \(rig.gateway.updates)")
            XCTAssertEqual(rig.coordinator.presentation, .mini, "\(rejection)")
            XCTAssertNotNil(rig.library.url("a"), "\(rejection): 前提: 保存した音声がある")
            XCTAssertEqual(rig.engine.loadedURL, rig.library.url("a"), "\(rejection)")
        }

        let accepted = try await playingA()
        try accepted.cached("b")
        await accepted.coordinator.addToQueue(EntryFixture.playable("b"))
        await accepted.coordinator.skipToNext()
        await accepted.settle()
        XCTAssertEqual(accepted.gateway.updates.map(\.id), ["a"], "対照: 受け付けた次へは a の位置を送る")
        XCTAssertEqual(accepted.gateway.updates.map(\.seconds), [40])
    }

    // MARK: - 位置の記録の取り込み

    @MainActor
    private final class PositionStartRig {
        enum WaitError: Error { case fetchDidNotStart, startDidNotFinish }

        let store = InMemoryPositionStore()
        let records: PositionRecords
        let library: OfflineLibrary
        let engine = AudioEngineDouble()
        let coordinator: PlaybackCoordinator

        private let arrived = XCTestExpectation(description: "詳細取得の開始")
        private let release: AsyncStream<Void>.Continuation
        private let gateway = EntryGatewayLog()

        init(response: Episode) {
            let records = makeBoundPositionRecords(store: store)
            self.records = records
            let library = OfflineLibrary(store: .live(cacheManager: AudioCacheManager(
                fileManager: PodcastViewModelTests.MockFileManager())))
            library.bind(subject: subjectA)
            self.library = library
            let updates = RecordingPlaybackGateway { EntryFixture.playable($0) }
            let reporter = PositionReporter(
                updatePosition: updates.updatePosition, markCompleted: updates.markCompleted,
                onPositionSaved: { _ in }, onCompletionRecorded: {}, beginBackgroundTask: { {} },
                records: records, connectivity: makeSilentConnectivity())

            let (stream, release) = AsyncStream<Void>.makeStream()
            self.release = release
            coordinator = PlaybackCoordinator(
                engine: engine, nowPlayingCenter: NowPlayingCenterSpy(), library: library,
                reporter: reporter, positionRecords: records,
                fetchEpisode: { @MainActor [gateway, arrived] id in
                    gateway.record(.fetch(id))
                    if gateway.fetches.count == 1 {
                        arrived.fulfill()
                        // finish は到着前にも有効。二度目の取得は保留せず、回数の検査へ進める。
                        var iterator = stream.makeAsyncIterator()
                        _ = await iterator.next()
                    }
                    try Task.checkCancellation()
                    return response
                },
                isOnline: { true }, defaultSpeed: { 1 }, lockScreenSubtitle: { $0 },
                beginBackgroundTask: { {} })
        }

        func start<Value>(_ id: String, whileFetching: @escaping @MainActor () async throws -> Value) async throws -> Value {
            let finished = XCTestExpectation(description: "開始操作の完了")
            let start = Task {
                defer { finished.fulfill() }
                try await coordinator.startEpisode(id: id)
            }
            defer {
                start.cancel()
                release.finish()
            }
            guard await XCTWaiter.fulfillment(of: [arrived], timeout: 2) == .completed else {
                throw WaitError.fetchDidNotStart
            }
            let interactionFinished = XCTestExpectation(description: "取得中の操作の完了")
            let interaction = Task {
                defer {
                    release.finish()
                    interactionFinished.fulfill()
                }
                return try await whileFetching()
            }
            defer { interaction.cancel() }
            guard await XCTWaiter.fulfillment(of: [interactionFinished, finished], timeout: 2) == .completed else {
                throw WaitError.startDidNotFinish
            }
            XCTAssertEqual(gateway.fetches, [id])
            try await start.value
            return try await interaction.value
        }
    }

    func testFetchedPositionPreservesTheNewSubjectsPendingRecord() async throws {
        let rig = PositionStartRig(response: EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: t3))
        let original = try XCTUnwrap(rig.records.record(episodeId: "e", seconds: 10, at: t1))
        let pending = PositionRecord(subject: subjectB, episodeId: "e", seconds: 100, recordedAt: t1, isSent: false)
        rig.store.seed([pending], for: subjectB)
        XCTAssertFalse(rig.library.has("e"))

        let writes = try await rig.start("e") {
            rig.records.bind(subject: subjectB)
            XCTAssertEqual(rig.records.unsent(), [pending])
            XCTAssertNil(rig.records.otherDevicePosition(for: "e"))
            return rig.store.writeCount
        }

        XCTAssertEqual(rig.records.unsent(), [pending])
        XCTAssertNil(rig.records.otherDevicePosition(for: "e"))
        XCTAssertEqual(rig.store.stored(for: subjectA), [original])
        XCTAssertEqual(rig.store.stored(for: subjectB), [pending])
        XCTAssertEqual(rig.store.writeCount, writes)
        // 照会自身の書き込みを上の計測に含めず、保存値から見えない高水位も確かめる。
        let probe = EntryFixture.playable("e", serverPosition: 60, serverRecordedAt: t2)
        XCTAssertEqual(rig.records.settle(pending, response: probe), probe)
    }

    func testFetchedPositionIsSavedForTheSameSubjectAfterALaterStart() async throws {
        let rig = PositionStartRig(response: EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: t3))
        try rig.library.save(Data([1, 2, 3]), for: "next", subject: subjectA)
        let nextURL = try XCTUnwrap(rig.library.url("next"))
        rig.records.record(episodeId: "e", seconds: 100, at: t2)

        let (queue, session) = try await rig.start("e") {
            await rig.coordinator.startEpisode(EntryFixture.playable("next"))
            XCTAssertEqual(rig.coordinator.queue.current?.id, "next")
            XCTAssertEqual(rig.coordinator.session.stateKind, "loading")
            XCTAssertEqual(rig.engine.loadedURL, nextURL)
            return (rig.coordinator.queue, rig.coordinator.session)
        }

        XCTAssertEqual(rig.store.stored(for: subjectA), [record("e", 30, at: t3, isSent: true)])
        XCTAssertTrue(rig.records.unsent().isEmpty)
        XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), 30)
        XCTAssertEqual(rig.coordinator.queue, queue)
        XCTAssertEqual(rig.coordinator.session, session)
        XCTAssertEqual(rig.engine.loadedURL, nextURL)
    }

    // verifies: sync-074 C2・C4（shared-sync-07）。CI-11
    func testSharedSync07_startEpisodeByIdAbsorbsTheFetchedResponseOnTheNetworkBranch() async throws {
        let rig = PlaybackEntryRig()
        rig.records.record(episodeId: "e", seconds: 100, at: t2)
        rig.serve(EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: t3))
        XCTAssertFalse(rig.library.has("e"), "前提: 保存していない")

        try await rig.coordinator.startEpisode(id: "e")

        XCTAssertEqual(rig.storedRecord("e"), record("e", 30, at: t3, isSent: true))
        XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), 30)

        for serverTime in [t2, t1, nil] {
            let kept = PlaybackEntryRig()
            kept.records.record(episodeId: "e", seconds: 100, at: t2)
            kept.serve(EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: serverTime))
            try await kept.coordinator.startEpisode(id: "e")
            XCTAssertEqual(
                kept.storedRecord("e"), record("e", 100, at: t2, isSent: false),
                "対照: 新しくない値 \(String(describing: serverTime)) は取り込まない")
        }
    }

    // verifies: sync-074 C2・C4（shared-sync-07）。CI-25
    func testSharedSync07_startEpisodeByIdAbsorbsTheFetchedResponseForASavedEpisode() async throws {
        let rig = PlaybackEntryRig()
        try rig.cached("e")
        rig.records.record(episodeId: "e", seconds: 100, at: t2)
        rig.serve(EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: t3))
        XCTAssertTrue(rig.library.has("e"), "前提: 保存済み")
        XCTAssertEqual(rig.storedRecord("e"), record("e", 100, at: t2, isSent: false), "前提: 端末の記録")

        try await rig.coordinator.startEpisode(id: "e")

        XCTAssertEqual(rig.storedRecord("e"), record("e", 30, at: t3, isSent: true))
        XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), 30)
        XCTAssertEqual(rig.gateway.fetches, ["e"])
        await rig.settle()
        XCTAssertEqual(rig.engine.loadedURL, rig.library.url("e"), "保存した音声から始まる")

        for serverTime in [t2, t1, nil] {
            let kept = PlaybackEntryRig()
            try kept.cached("e")
            kept.records.record(episodeId: "e", seconds: 100, at: t2)
            kept.serve(EntryFixture.playable("e", serverPosition: 30, serverRecordedAt: serverTime))
            try await kept.coordinator.startEpisode(id: "e")
            let label = "対照: 新しくない値 \(String(describing: serverTime))"
            XCTAssertEqual(kept.storedRecord("e"), record("e", 100, at: t2, isSent: false), label)
            XCTAssertNil(kept.records.otherDevicePosition(for: "e"), label)
            XCTAssertEqual(kept.coordinator.session.loadingResumePosition, 100, label)
        }
    }

    // MARK: - 完聴と再送

    // verifies: sync-075 C6（shared-sync-08）。CI-12
    func testSharedSync08_failedCompletionEventIsNeverSentAgain() async throws {
        var positionFailuresLeft = 1
        let rig = PlaybackEntryRig(
            updatePosition: { id, seconds, _ in
                if positionFailuresLeft > 0 {
                    positionFailuresLeft -= 1
                    throw ApiFailure.network(URLError(.notConnectedToInternet))
                }
                return EntryFixture.playable(id, serverPosition: seconds)
            },
            markCompleted: { _ in throw ApiFailure.network(URLError(.notConnectedToInternet)) })
        try await rig.play("a")
        await rig.engine.send(.timeUpdate(seconds: 299, duration: 300))
        await rig.engine.send(.ended)
        await rig.waitUntil("完聴の処理が終わる") { rig.completions.count == 1 }
        XCTAssertEqual(rig.gateway.marks, ["a"], "前提: 完聴を 1 回送って失敗した")

        rig.network.isOnline = false
        rig.network.isOnline = true
        await rig.waitUntil("接続の復帰で位置は再送される") { rig.storedRecord("a")?.isSent == true }
        await rig.settle()
        XCTAssertEqual(rig.gateway.marks, ["a"], "接続の復帰で完聴は送り直さない")

        rig.viewModel.resendUnsentPositions()
        await rig.settle()
        XCTAssertEqual(rig.gateway.marks, ["a"], "起動時の再送でも完聴は送り直さない")
    }

    // MARK: - 再開の確認

    // verifies: sync-077 C3（shared-sync-10）。CI-13
    func testSharedSync10_differenceIsMeasuredFromTheSessionPositionAtTheTimeOfTheTap() async throws {
        let apart = PlaybackEntryRig()
        try await apart.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 110)
        apart.coordinator.seek(to: 130)
        apart.coordinator.toggleFromScreen()
        XCTAssertEqual(
            apart.coordinator.resumeChoice,
            ResumeChoice(episodeId: "e", thisDeviceSeconds: 130, otherDeviceSeconds: 110))

        let near = PlaybackEntryRig()
        try await near.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 120)
        near.coordinator.seek(to: 110)
        near.coordinator.toggleFromScreen()
        XCTAssertNil(near.coordinator.resumeChoice)
        XCTAssertEqual(near.coordinator.session.stateKind, "playing")
    }

    // verifies: sync-080 C4（shared-sync-13）。CI-22
    func testSharedSync13_choosingThisDeviceRecordsThePositionAtTheTimeOfTheChoice() async throws {
        let rig = PlaybackEntryRig()
        try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 200)
        rig.coordinator.toggleFromScreen()
        XCTAssertNotNil(rig.coordinator.resumeChoice, "前提: 確認が出ている")
        rig.coordinator.seek(to: 130)
        XCTAssertNotNil(rig.coordinator.resumeChoice, "前提: seek の後も確認は出たまま")
        await rig.settle()
        rig.clock.advance(30)
        let chosenAt = rig.clock.now

        rig.coordinator.resolveResume(.thisDevice)

        XCTAssertEqual(rig.storedRecord("e"), record("e", 130, at: chosenAt, isSent: false))
        await rig.waitUntil("選んだ位置の送信") { rig.storedRecord("e")?.isSent == true }
        XCTAssertEqual(rig.gateway.updates.last?.seconds, 130)
        XCTAssertEqual(rig.gateway.recordedAts.last, chosenAt)
    }

    // verifies: sync-079 C3（shared-sync-12）。CI-26
    func testSharedSync12_tailWindowOfTheChosenOtherDevicePositionUsesTheDtoDuration() async throws {
        let inWindow = try await choosingOtherDevice(299)
        XCTAssertEqual(inWindow.engine.seekLog.last, 0, "DTO の総時間 300 の末尾の窓に入る")

        let outside = try await choosingOtherDevice(200)
        XCTAssertEqual(outside.engine.seekLog.last, 200, "対照: 窓の外はそのまま")
    }

    /// DTO の総時間 300・engine の総時間 310 で一時停止し、別の端末の `seconds` を選ぶ。
    private func choosingOtherDevice(_ seconds: Double) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig()
        try await rig.play("e", duration: 300)
        await rig.engine.send(.timeUpdate(seconds: 100, duration: 310))
        rig.coordinator.togglePlayPause()
        rig.absorbOtherDevice("e", seconds: seconds, duration: 300)
        if case .paused(let episode, _, let duration, _) = rig.coordinator.session {
            XCTAssertEqual(duration, 310, "前提: セッションの総時間")
            XCTAssertEqual(episode.content.durationSeconds, 300, "前提: DTO の総時間")
        } else {
            XCTFail("前提: 一時停止している \(rig.coordinator.session)")
        }
        rig.coordinator.toggleFromScreen()
        XCTAssertNotNil(rig.coordinator.resumeChoice, "前提: 確認が出ている")
        rig.coordinator.resolveResume(.otherDevice)
        return rig
    }

    // MARK: - 記録時刻の書式

    // verifies: sync-076 C1（shared-sync-09）。CI-23
    func testSharedSync09_recordedAtIsFormattedInUtcUnderANonUtcDefaultTimeZone() async throws {
        let original = NSTimeZone.default
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        defer { NSTimeZone.default = original }
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-16T10:00:00Z"))
        XCTAssertEqual(Calendar.current.timeZone.secondsFromGMT(for: base), 32400, "前提: 現在のカレンダーは東京の時差を使う")

        XCTAssertEqual(PositionSyncRules.format(base), "2026-11-16T10:00:00.000Z")

        let session = MockURLSession(data: Data("{}".utf8), statusCode: 200)
        let client = APIClient(baseURL: URL(string: "https://api.example.com")!, apiKey: "key", session: session)
        // 応答の decode は見ない。送った body だけを読む。
        _ = try? await client.updatePlaybackPosition(podcastId: "e", positionSeconds: 1, recordedAt: base)
        let body = try XCTUnwrap(session.lastRequest?.httpBody)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["recorded_at"] as? String, "2026-11-16T10:00:00.000Z")
    }
}
