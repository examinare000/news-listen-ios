import Combine
import Foundation
import XCTest
import os
@testable import NewsListenApp

/// 再生セッションとキューの条件のうち、条件を崩しても落ちるテストが無かったものの観測。
/// 各テストは、入口・状態・値の表のマスごとに新しい rig を組み、前のマスの記録・キュー・表示を持ち越さない。
@MainActor
final class PlaybackSessionQueueRepairOracleTests: XCTestCase {

    // MARK: - 補助（このファイルの中だけ）

    private final class RepairCatalogBox {
        var catalog: EpisodeCatalog?
    }

    private final class RepairCallCounter: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: 0)
        func next() -> Int { lock.withLock { state in
            state += 1
            return state
        } }
    }

    private enum RepairDisplay: CaseIterable {
        case mini
        case expanded

        var presentation: PlayerPresentation { self == .mini ? .mini : .expanded }
    }

    private enum RepairRejection: CaseIterable {
        case offlineUncached
        case generating
        case invalidURL

        var reason: PlaybackErrorReason { self == .offlineUncached ? .offlineUncached : .invalidSource }

        /// 一覧の行としての b。
        var podcast: Podcast {
            switch self {
            case .offlineUncached: return EntryFixture.podcast("b")
            case .generating: return EntryFixture.podcast("b", status: "processing")
            case .invalidURL: return EntryFixture.podcast("b", audioUrl: "http://[")
            }
        }

        /// キューに置く値・取得の応答としての b。
        var episode: Episode {
            switch self {
            case .offlineUncached: return EntryFixture.playable("b")
            case .generating: return .generating(GeneratingEpisode(content: EntryFixture.content("b")))
            case .invalidURL: return EntryFixture.playable("b", url: "http://[")
            }
        }
    }

    private enum RepairFailureKind: CaseIterable {
        case network
        case server
        case unauthorized

        var failure: ApiFailure {
            switch self {
            case .network: return .network(URLError(.notConnectedToInternet))
            case .server: return .server(status: 503)
            case .unauthorized: return .unauthorized
            }
        }

        /// 再送の行で未送信を作る 1 回目の失敗。列の種類と別にして、再送前後の値を区別できるようにする。
        var other: ApiFailure {
            self == .network ? .server(status: 503) : .network(URLError(.notConnectedToInternet))
        }
    }

    /// 次送り・手動開始の拒否の前後で比べる値の集合（知らせは別に比べる）。
    private struct RepairSnapshot: Equatable {
        var itemIds: [String]
        var currentIndex: Int?
        var currentId: String?
        var session: PlaybackState
        var loadedURL: URL?
        var rate: Float
        var presentation: PlayerPresentation
        var updateCount: Int
        var notice: PlaybackNotice?
    }

    private func snapshot(_ rig: PlaybackEntryRig) -> RepairSnapshot {
        RepairSnapshot(
            itemIds: rig.coordinator.queue.items.map(\.id),
            currentIndex: rig.coordinator.queue.currentIndex,
            currentId: rig.coordinator.queue.current?.id,
            session: rig.coordinator.session,
            loadedURL: rig.engine.loadedURL,
            rate: rig.engine.rate,
            presentation: rig.coordinator.presentation,
            updateCount: rig.gateway.updates.count,
            notice: rig.coordinator.notice)
    }

    /// 保存済みの a を開始して `ready` にし、40 秒まで再生した状態にする（`display` が mini なら最小化する）。
    /// `extraSeed` は a と同じ一覧に入れる。
    private func playingA(
        _ display: RepairDisplay, online: Bool = true, extraSeed: [Podcast] = []
    ) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig(online: online)
        try await rig.seed([EntryFixture.podcast("a", durationSeconds: 300)] + extraSeed)
        try await rig.play("a")
        if display == .mini { rig.viewModel.minimizePlayer() }
        await rig.engine.send(.timeUpdate(seconds: 40, duration: 300))
        return rig
    }

    private func fetchCount(_ rig: PlaybackEntryRig, _ id: String) -> Int {
        rig.gateway.fetches.filter { $0 == id }.count
    }

    private func serverPosition(_ episode: Episode?) -> Double? {
        if case .playable(let playable)? = episode { return playable.serverPosition }
        return nil
    }

    private func isLoading(_ rig: PlaybackEntryRig, _ id: String) -> Bool {
        rig.coordinator.session.stateKind == "loading" && rig.coordinator.session.episodeId == id
    }

    // MARK: - 開始の再開位置

    private enum RepairStartEntry: CaseIterable {
        case listSaved
        case listRefetchSuccess
        case listRefetchFailure
        case startById
        case autoAdvance
    }

    private static let freshURL = "https://cdn.example.com/a-fresh.mp3"

    /// 端末の記録なしで、サーバーの値が `value` のエピソードを `entry` の入口で開始し、`loading` の直後の rig を返す。
    /// 各枝を通ったことは、取得の件数と読み込んだ URL で前提として確かめる。
    private func startFresh(_ entry: RepairStartEntry, value: Double) async throws -> (rig: PlaybackEntryRig, id: String) {
        let rig = PlaybackEntryRig()
        switch entry {
        case .listSaved:
            try await rig.seed([EntryFixture.podcast("a", playbackPositionSeconds: value, durationSeconds: 300)])
            try rig.cached("a")
            await rig.viewModel.startEpisode(episodeId: "a")
            XCTAssertEqual(fetchCount(rig, "a"), 0, "\(entry): 保存済みの枝は取得しない")
            XCTAssertNotNil(rig.library.url("a"), "\(entry): 前提: 保存した音声がある")
            XCTAssertEqual(rig.engine.loadedURL, rig.library.url("a"), "\(entry): 保存した音声を読み込む")
            return (rig, "a")
        case .listRefetchSuccess:
            rig.serve(EntryFixture.playable("a", url: Self.freshURL, serverPosition: value))
            try await rig.seed([EntryFixture.podcast("a", playbackPositionSeconds: value, durationSeconds: 300)])
            await rig.viewModel.startEpisode(episodeId: "a")
            XCTAssertEqual(fetchCount(rig, "a"), 1, "\(entry): 取り直す")
            XCTAssertEqual(rig.engine.loadedURL, URL(string: Self.freshURL), "\(entry): 応答の URL を読み込む")
            return (rig, "a")
        case .listRefetchFailure:
            rig.fetch.fail("a", with: ApiFailure.server(status: 503))
            try await rig.seed([EntryFixture.podcast("a", playbackPositionSeconds: value, durationSeconds: 300)])
            await rig.viewModel.startEpisode(episodeId: "a")
            XCTAssertEqual(fetchCount(rig, "a"), 1, "\(entry): 取り直しを試みる")
            XCTAssertEqual(
                rig.engine.loadedURL, URL(string: "https://cdn.example.com/a.mp3"), "\(entry): 失敗したら一覧の URL を保持する")
            return (rig, "a")
        case .startById:
            rig.serve(EntryFixture.playable("a", serverPosition: value))
            await rig.viewModel.startEpisode(id: "a")
            XCTAssertEqual(fetchCount(rig, "a"), 1, "\(entry): 取得する")
            XCTAssertEqual(rig.engine.loadedURL, URL(string: "https://cdn.example.com/a.mp3"), "\(entry): 応答の URL を読み込む")
            return (rig, "a")
        case .autoAdvance:
            try await rig.play("a")
            rig.serve(EntryFixture.playable("b", serverPosition: value))
            await rig.coordinator.addToQueue(EntryFixture.playable("b"))
            await rig.engine.send(.ended)
            await rig.waitUntil("b の読み込み") { self.isLoading(rig, "b") }
            XCTAssertEqual(fetchCount(rig, "b"), 1, "\(entry): 取得する")
            return (rig, "b")
        }
    }

    func testIosContract08_nonPositiveServerPositionStartsAtZeroOnEveryBranch() async throws {
        for entry in RepairStartEntry.allCases {
            for value in [-5.0, 0.0, 30.0] {
                let (rig, _) = try await startFresh(entry, value: value)
                let coordinate = "\(entry) × サーバーの値 \(value)"
                XCTAssertEqual(rig.coordinator.session.stateKind, "loading", "\(coordinate): 前提: 開始の直後")

                if value > 0 {
                    XCTAssertEqual(rig.coordinator.session.loadingResumePosition, value, "\(coordinate): 正の値はそのまま再開位置")
                    XCTAssertEqual(rig.engine.seekLog, [value], "\(coordinate): 正の値の対照は 1 回だけ seek する")
                } else {
                    XCTAssertEqual(rig.coordinator.session.loadingResumePosition, 0, "\(coordinate): 0 以下は 0 から始める")
                    XCTAssertEqual(
                        rig.engine.seekLog.filter { $0 > 0 }, [], "\(coordinate): 0 より大きい位置へ seek しない \(rig.engine.seekLog)")
                }
            }
        }
    }

    // MARK: - 待機列の並べ替え

    private enum RepairSelection: CaseIterable {
        case single
        case multiple
        case partiallyOutOfRange
        case destinationOutOfRange

        /// `upNext` が `count` 件のときの選択と移動先。
        func arguments(upNextCount count: Int) -> (source: IndexSet, destination: Int) {
            switch self {
            case .single: return ([0], count)
            case .multiple: return ([0, 2], count)
            case .partiallyOutOfRange: return ([0, count], 0)
            case .destinationOutOfRange: return ([0], count + 1)
            }
        }
    }

    private static let queueIds = ["a", "b", "c", "d", "e", "f"]

    /// 現在位置 `current`（nil は未再生）のキューに、`selection` を適用した後の `items`（`Array.move` の結果を値で書く）。
    private func expectedItems(current: Int?, _ selection: RepairSelection) -> [String] {
        switch (current, selection) {
        case (0, .single): return ["a", "c", "d", "e", "f", "b"]
        case (0, .multiple): return ["a", "c", "e", "f", "b", "d"]
        case (1, .single): return ["a", "b", "d", "e", "f", "c"]
        case (1, .multiple): return ["a", "b", "d", "f", "c", "e"]
        case (nil, .single): return ["b", "c", "d", "e", "f", "a"]
        case (nil, .multiple): return ["b", "d", "e", "f", "a", "c"]
        default: return Self.queueIds
        }
    }

    private func assertReordered(
        _ queue: PlaybackQueue<Episode>, current: Int?, _ selection: RepairSelection, _ coordinate: String
    ) {
        let items = expectedItems(current: current, selection)
        XCTAssertEqual(queue.items.map(\.id), items, "\(coordinate): items")
        XCTAssertEqual(queue.currentIndex, current, "\(coordinate): currentIndex は動かない")
        XCTAssertEqual(queue.current?.id, current.map { Self.queueIds[$0] }, "\(coordinate): 現在のエピソード")
        XCTAssertEqual(queue.upNext.map(\.id), current.map { Array(items[($0 + 1)...]) } ?? items, "\(coordinate): upNext")
    }

    /// 現在位置 `current` の Coordinator を、公開の操作だけで組む。nil はオフライン・未保存で全項目を足し、開始を拒否させる。
    private func coordinatorQueue(current: Int?) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig(online: current != nil)
        if let current {
            for id in Self.queueIds { try rig.cached(id) }
            for id in Self.queueIds { await rig.coordinator.addToQueue(EntryFixture.playable(id)) }
            if current != 0 { await rig.coordinator.startEpisode(EntryFixture.playable(Self.queueIds[current])) }
        } else {
            for id in Self.queueIds { await rig.coordinator.addToQueue(EntryFixture.playable(id)) }
        }
        XCTAssertEqual(rig.coordinator.queue.items.map(\.id), Self.queueIds, "前提: 現在 \(String(describing: current)) の全項目")
        XCTAssertEqual(rig.coordinator.queue.currentIndex, current, "前提: 現在位置 \(String(describing: current))")
        return rig
    }

    func testIosContract15_reorderUpNextNeverMovesCurrentIndexAndIgnoresOutOfRange() async throws {
        let currents: [Int?] = [0, 1, 5, nil]
        for current in currents {
            for selection in RepairSelection.allCases {
                let coordinate = "現在 \(String(describing: current)) × \(selection)"

                var queue = PlaybackQueue(items: Self.queueIds.map { EntryFixture.playable($0) }, currentIndex: current)
                let upNextCount = queue.upNext.count
                let (source, destination) = selection.arguments(upNextCount: upNextCount)
                queue.reorderUpNext(fromOffsets: source, toOffset: destination)
                assertReordered(queue, current: current, selection, "queue \(coordinate)")

                let rig = try await coordinatorQueue(current: current)
                XCTAssertEqual(rig.coordinator.queue.upNext.count, upNextCount, "coordinator \(coordinate): 前提: 待機列の件数")
                rig.coordinator.moveUpNext(fromOffsets: source, toOffset: destination)
                assertReordered(rig.coordinator.queue, current: current, selection, "coordinator \(coordinate)")
            }
        }
    }

    // MARK: - 全削除

    func testIosContract16_removeAllEmptiesEverySavedEpisodeAtOnce() throws {
        let states: [(a: [String], b: [String])] = [
            ([], []),
            (["a1"], []),
            (["a1", "a2"], []),
            (["a1", "a2"], ["b1"]),
        ]
        for state in states {
            let coordinate = "A \(state.a) / B \(state.b)"
            let rig = PlaybackEntryRig()
            for id in state.a { try rig.library.save(Data([1, 2, 3]), for: id, subject: subjectA) }
            for id in state.b { try rig.library.save(Data([1, 2, 3]), for: id, subject: subjectB) }
            XCTAssertEqual(rig.library.savedIds, Set(state.a), "\(coordinate): 前提: 保存した分")
            for id in state.a { XCTAssertTrue(rig.library.has(id), "\(coordinate): 前提: \(id) の実体がある") }

            for attempt in ["1 回目", "2 回目"] {
                try rig.downloads.removeAll()

                XCTAssertEqual(rig.library.savedIds, [], "\(coordinate) \(attempt): 直後に savedIds が空")
                for id in state.a { XCTAssertFalse(rig.library.has(id), "\(coordinate) \(attempt): \(id) の実体が無い") }
            }

            // bind は savedIds を空に戻すので、A の検査をすべて終えた後に B へ束縛して実体を確かめる。
            if let bId = state.b.first {
                rig.library.bind(subject: subjectB)
                XCTAssertTrue(rig.library.has(bId), "\(coordinate): 別の主体の実体は残る")
            }
        }
    }

    // MARK: - errored からの再開

    private enum RepairErroredOrigin: CaseIterable {
        case autoRefetchFailed
        case autoRefetchSucceeded
        case manualRefetchFailed
        case manualSaved

        var isSaved: Bool { self == .manualSaved }
    }

    private enum RepairResumeEntry: CaseIterable {
        case retry
        case togglePlayPause
        case toggleFromScreen
    }

    /// キュー `[a, b]` で b が現在の `errored` にした rig。取り直しの失敗・成功は `hold` と `release` で作る。
    private func erroredB(_ origin: RepairErroredOrigin) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig()
        try await rig.play("a")
        switch origin {
        case .autoRefetchFailed, .autoRefetchSucceeded:
            let succeeds = origin == .autoRefetchSucceeded
            if succeeds { rig.serve(EntryFixture.playable("b")) }
            rig.fetch.hold("b")
            await rig.coordinator.addToQueue(EntryFixture.playable("b"))
            await rig.engine.send(.ended)
            await rig.waitUntil("b の取り直しの待ち") { rig.fetch.parkedCount("b") == 1 }
            rig.fetch.release("b", throwing: succeeds ? nil : ApiFailure.server(status: 503))
            await rig.waitUntil("b の読み込み") { self.isLoading(rig, "b") }
        case .manualRefetchFailed:
            try await rig.seed([EntryFixture.podcast("b")])
            rig.fetch.hold("b")
            let started = Task { await rig.viewModel.startEpisode(episodeId: "b") }
            await rig.waitUntil("b の取り直しの待ち") { rig.fetch.parkedCount("b") == 1 }
            rig.fetch.release("b", throwing: ApiFailure.server(status: 503))
            await started.value
        case .manualSaved:
            try await rig.seed([EntryFixture.podcast("b")])
            try rig.cached("b")
            await rig.viewModel.startEpisode(episodeId: "b")
        }
        XCTAssertTrue(isLoading(rig, "b"), "\(origin): 前提: b を読み込み中")
        await rig.engine.send(.failed(description: nil))
        XCTAssertEqual(rig.coordinator.session.stateKind, "errored", "\(origin): 前提: errored")
        XCTAssertEqual(rig.coordinator.queue.items.map(\.id), ["a", "b"], "\(origin): 前提: キュー")
        XCTAssertEqual(rig.coordinator.queue.current?.id, "b", "\(origin): 前提: 現在は b")
        return rig
    }

    func testSharedSession02_retryAndToggleAfterBothFailuresResolveAgainAndPlay() async throws {
        for origin in RepairErroredOrigin.allCases {
            for entry in RepairResumeEntry.allCases {
                let coordinate = "\(origin) × \(entry)"
                let rig = try await erroredB(origin)
                let before = fetchCount(rig, "b")
                if !origin.isSaved {
                    rig.serve(EntryFixture.playable("b"))
                    rig.fetch.hold("b")
                }

                var resumed: Task<Void, Never>?
                switch entry {
                case .retry: resumed = Task { await rig.viewModel.retry() }
                case .togglePlayPause: rig.coordinator.togglePlayPause()
                case .toggleFromScreen: rig.coordinator.toggleFromScreen()
                }
                if !origin.isSaved {
                    await rig.waitUntil("\(coordinate): 取り直しの待ち") { rig.fetch.parkedCount("b") == 1 }
                    rig.fetch.release("b")
                }
                await resumed?.value
                await rig.waitUntil("\(coordinate): b の読み込み") { self.isLoading(rig, "b") }
                await rig.engine.send(.ready)
                await rig.settle()

                XCTAssertEqual(
                    fetchCount(rig, "b"), before + (origin.isSaved ? 0 : 1), "\(coordinate): 未保存なら再生元の解決からやり直す")
                XCTAssertEqual(rig.coordinator.session.stateKind, "playing", "\(coordinate): ready の後は再生中")
                XCTAssertEqual(rig.coordinator.session.episodeId, "b", "\(coordinate): b が再生される")
                XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): rate が正")
                XCTAssertEqual(rig.coordinator.queue.items.map(\.id), ["a", "b"], "\(coordinate): キューの並び")
                XCTAssertEqual(rig.coordinator.queue.current?.id, "b", "\(coordinate): 現在は b")
            }
        }
    }

    // MARK: - 待機列が空の次送り

    private enum RepairSessionKind: CaseIterable {
        case playing
        case buffering
        case paused
    }

    func testSharedSession16_skipToNextWithEmptyUpNextChangesNothing() async throws {
        for display in RepairDisplay.allCases {
            for kind in RepairSessionKind.allCases {
                let coordinate = "\(display) × \(kind)"
                let rig = try await playingA(display)
                switch kind {
                case .playing: break
                case .buffering: await rig.engine.send(.buffering)
                case .paused: rig.coordinator.togglePlayPause()
                }
                await rig.settle()
                XCTAssertEqual(rig.coordinator.session.stateKind, "\(kind)", "\(coordinate): 前提: 状態")
                XCTAssertEqual(rig.coordinator.presentation, display.presentation, "\(coordinate): 前提: 表示")
                XCTAssertTrue(rig.coordinator.queue.upNext.isEmpty, "\(coordinate): 前提: 待機列が空")
                if kind == .paused {
                    XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 前提: 一時停止の rate は 0")
                } else {
                    XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): 前提: rate が正")
                }
                let before = snapshot(rig)

                await rig.viewModel.skipToNext()
                await rig.settle()

                XCTAssertEqual(snapshot(rig), before, "\(coordinate): 表示・session・URL・rate・キュー・知らせ・位置の送信が変わらない")
                XCTAssertNil(rig.coordinator.notice, "\(coordinate): 知らせは出ない")
            }
        }

        let control = try await playingA(.expanded)
        try control.cached("b")
        await control.coordinator.addToQueue(EntryFixture.playable("b"))
        await control.viewModel.skipToNext()
        await control.settle()
        XCTAssertEqual(control.gateway.updates.map(\.id), ["a"], "対照: 受け付けた次送りは a の位置を送る")
        XCTAssertEqual(control.gateway.updates.map(\.seconds), [40], "対照: 送る位置は 40")
    }

    // MARK: - 位置の応答の一覧への反映

    private enum RepairPositionTrigger: CaseIterable {
        case pause
        case periodic
        case completion
        case reconnect
        case launchResend

        var resendsAfterFailure: Bool { self == .reconnect || self == .launchResend }
    }

    func testIosContract13_positionResponseValueReachesTheCatalog() async throws {
        for trigger in RepairPositionTrigger.allCases {
            let coordinate = "\(trigger)"
            let box = RepairCatalogBox()
            let calls = RepairCallCounter()
            let failsFirst = trigger.resendsAfterFailure
            let rig = PlaybackEntryRig(
                onPositionSaved: { episode in box.catalog?.applyPositionSaved(episode) },
                updatePosition: { id, _, _ in
                    if failsFirst, calls.next() == 1 { throw ApiFailure.network(URLError(.notConnectedToInternet)) }
                    return EntryFixture.playable(id, serverPosition: 99)
                })
            box.catalog = rig.catalog
            try await rig.seed([
                EntryFixture.podcast("a", playbackPositionSeconds: 7),
                EntryFixture.podcast("z", playbackPositionSeconds: 3),
            ])
            try await rig.play("a")
            XCTAssertEqual(serverPosition(rig.catalog.episode(id: "a")), 7, "\(coordinate): 前提: 一覧の a の初期値")

            switch trigger {
            case .pause:
                await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                rig.coordinator.togglePlayPause()
                await rig.waitUntil("\(coordinate): 位置の送信") { rig.gateway.updates.count == 1 }
            case .periodic:
                await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                rig.clock.advance(15)
                await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                await rig.waitUntil("\(coordinate): 位置の送信") { rig.gateway.updates.count == 1 }
            case .completion:
                await rig.engine.send(.ended)
                await rig.waitUntil("\(coordinate): 完聴の後始末") { rig.completions.count == 1 }
            case .reconnect, .launchResend:
                await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                rig.coordinator.togglePlayPause()
                await rig.waitUntil("\(coordinate): 1 回目の失敗") {
                    rig.reporter.lastSyncFailure != nil && rig.gateway.updates.count == 1
                }
                XCTAssertEqual(serverPosition(rig.catalog.episode(id: "a")), 7, "\(coordinate): 前提: 失敗の間は一覧が変わらない")
                if trigger == .reconnect {
                    rig.network.isOnline = false
                    rig.network.isOnline = true
                } else {
                    rig.viewModel.resendUnsentPositions()
                }
                await rig.waitUntil("\(coordinate): 再送") { rig.gateway.updates.count == 2 }
            }
            await rig.settle()

            XCTAssertEqual(serverPosition(rig.catalog.episode(id: "a")), 99, "\(coordinate): 応答の位置が一覧に入る（送信値ではない）")
            XCTAssertEqual(serverPosition(rig.catalog.episode(id: "z")), 3, "\(coordinate): 別の id は変わらない")
        }
    }

    // MARK: - 送信失敗の表示

    private enum RepairFailingSender: CaseIterable {
        case completionNotice
        case pause
        case periodic
        case resend
    }

    func testIosContract13_failedCompletionNotificationAppearsInLastSyncFailure() async throws {
        for sender in RepairFailingSender.allCases {
            for kind in RepairFailureKind.allCases {
                let coordinate = "\(sender) × \(kind)"
                let failure = kind.failure
                let calls = RepairCallCounter()
                let rig: PlaybackEntryRig
                switch sender {
                case .completionNotice:
                    rig = PlaybackEntryRig(markCompleted: { _ in throw failure })
                case .pause, .periodic:
                    rig = PlaybackEntryRig(updatePosition: { _, _, _ in throw failure })
                case .resend:
                    let first = kind.other
                    rig = PlaybackEntryRig(updatePosition: { _, _, _ in
                        throw calls.next() == 1 ? first : failure
                    })
                }

                switch sender {
                case .completionNotice:
                    try await rig.play("a", duration: 0)
                    XCTAssertNil(rig.reporter.lastSyncFailure, "\(coordinate): 前提: 直前は nil")
                    await rig.engine.send(.ended)
                    await rig.waitUntil("\(coordinate): 完聴の後始末") { rig.completions.count == 1 }
                    await rig.settle()
                    XCTAssertEqual(rig.gateway.marks, ["a"], "\(coordinate): 前提: 完聴を通知した")
                    XCTAssertTrue(rig.gateway.updates.isEmpty, "\(coordinate): 前提: 位置の送信は続かない \(rig.gateway.updates)")
                case .pause:
                    try await rig.play("a")
                    await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                    XCTAssertNil(rig.reporter.lastSyncFailure, "\(coordinate): 前提: 直前は nil")
                    rig.coordinator.togglePlayPause()
                    await rig.waitUntil("\(coordinate): 位置の送信") { rig.gateway.updates.count == 1 }
                    await rig.settle()
                case .periodic:
                    try await rig.play("a")
                    await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                    XCTAssertNil(rig.reporter.lastSyncFailure, "\(coordinate): 前提: 直前は nil")
                    rig.clock.advance(15)
                    await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                    await rig.waitUntil("\(coordinate): 位置の送信") { rig.gateway.updates.count == 1 }
                    await rig.settle()
                case .resend:
                    try await rig.play("a")
                    await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                    rig.coordinator.togglePlayPause()
                    await rig.waitUntil("\(coordinate): 1 回目の失敗") {
                        rig.reporter.lastSyncFailure != nil && rig.gateway.updates.count == 1
                    }
                    XCTAssertEqual(rig.reporter.lastSyncFailure, kind.other, "\(coordinate): 前提: 再送前は列と別の種類")
                    XCTAssertNotEqual(rig.reporter.lastSyncFailure, failure, "\(coordinate): 前提: 再送前の値は期待値と違う")
                    rig.viewModel.resendUnsentPositions()
                    await rig.waitUntil("\(coordinate): 再送") { rig.gateway.updates.count == 2 }
                    await rig.settle()
                    XCTAssertEqual(rig.gateway.updates.count, 2, "\(coordinate): 再送で送信が 1 件増える")
                }

                XCTAssertEqual(rig.reporter.lastSyncFailure, failure, "\(coordinate): 最後に終わった送信の失敗が現れる")
            }
        }

        try await assertSuccessfulSendClearsTheFailure()
        try await assertCompletionFailureFollowedByPositionSuccessEndsAtNil()
    }

    /// 対照: 次の送信の成功で `lastSyncFailure` が nil に戻る。
    private func assertSuccessfulSendClearsTheFailure() async throws {
        let failure = RepairFailureKind.server.failure
        let calls = RepairCallCounter()
        let rig = PlaybackEntryRig(updatePosition: { id, seconds, _ in
            if calls.next() == 1 { throw failure }
            return EntryFixture.playable(id, serverPosition: seconds)
        })
        try await rig.play("a")
        await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
        rig.coordinator.togglePlayPause()
        await rig.waitUntil("1 回目の失敗") { rig.reporter.lastSyncFailure != nil && rig.gateway.updates.count == 1 }
        XCTAssertEqual(rig.reporter.lastSyncFailure, failure, "対照の前提: 失敗が現れている")

        rig.viewModel.resendUnsentPositions()
        await rig.waitUntil("再送") { rig.gateway.updates.count == 2 }
        await rig.settle()

        XCTAssertNil(rig.reporter.lastSyncFailure, "対照: 次の送信の成功で nil に戻る")
    }

    /// 対照: 完聴の通知が失敗し、続く位置の送信が成功すれば、最後に終わった送信の結果の nil になる。
    private func assertCompletionFailureFollowedByPositionSuccessEndsAtNil() async throws {
        let failure = RepairFailureKind.network.failure
        let rig = PlaybackEntryRig(markCompleted: { _ in throw failure })
        var observed: [ApiFailure?] = []
        let subscription = rig.reporter.$lastSyncFailure.sink { observed.append($0) }
        defer { subscription.cancel() }
        try await rig.play("a")

        await rig.engine.send(.ended)
        await rig.waitUntil("完聴の後始末") { rig.completions.count == 1 }
        await rig.settle()

        XCTAssertEqual(rig.gateway.marks, ["a"], "対照の前提: 完聴を通知した")
        XCTAssertEqual(rig.gateway.updates.map(\.seconds), [300], "対照の前提: 続けて位置を送った")
        XCTAssertTrue(observed.contains { $0 == failure }, "対照の前提: 完聴の通知の失敗がいったん現れた \(observed)")
        XCTAssertNil(rig.reporter.lastSyncFailure, "対照: 位置の送信の成功が最後なので nil")
    }

    // MARK: - 次送りの後の表示形態

    private enum RepairNextSource: CaseIterable {
        case saved
        case refetchSuccess
        case refetchFailure
    }

    func testSharedSession14_skipToNextKeepsThePresentation() async throws {
        for source in RepairNextSource.allCases {
            for display in RepairDisplay.allCases {
                let coordinate = "\(source) × \(display)"
                let rig = try await playingA(display)
                XCTAssertEqual(rig.coordinator.presentation, display.presentation, "\(coordinate): 前提: 呼出の前の表示")
                switch source {
                case .saved:
                    try rig.cached("b")
                case .refetchSuccess:
                    rig.serve(EntryFixture.playable("b"))
                    rig.fetch.hold("b")
                case .refetchFailure:
                    rig.fetch.hold("b")
                }
                await rig.coordinator.addToQueue(EntryFixture.playable("b"))

                let afterCall: PlayerPresentation
                if source == .saved {
                    await rig.viewModel.skipToNext()
                    afterCall = rig.coordinator.presentation
                } else {
                    let skipped = Task { await rig.viewModel.skipToNext() }
                    await rig.waitUntil("\(coordinate): 取り直しの待ち") { rig.fetch.parkedCount("b") == 1 }
                    afterCall = rig.coordinator.presentation
                    rig.fetch.release("b", throwing: source == .refetchFailure ? ApiFailure.server(status: 503) : nil)
                    await skipped.value
                }
                XCTAssertTrue(isLoading(rig, "b"), "\(coordinate): 前提: b を読み込み中")
                let whileLoading = rig.coordinator.presentation
                await rig.engine.send(.ready)
                let afterReady = rig.coordinator.presentation
                XCTAssertEqual(rig.coordinator.session.stateKind, "playing", "\(coordinate): 前提: ready の後は再生中")

                XCTAssertEqual(afterCall, display.presentation, "\(coordinate): 呼出の直後")
                XCTAssertEqual(whileLoading, display.presentation, "\(coordinate): loading")
                XCTAssertEqual(afterReady, display.presentation, "\(coordinate): ready の後")
            }
        }
    }

    // MARK: - 手動開始の拒否

    private enum RepairManualEntry: CaseIterable {
        case listRow
        case coordinatorExpanding
        case coordinatorNotExpanding
        case startById
    }

    /// `rejection` の b を `entry` の入口で開始する前の状態を作る。a が `display` で再生中、キューは `[a, z]`。
    private func manualStartRig(_ display: RepairDisplay, rejection: RepairRejection?) async throws -> PlaybackEntryRig {
        let rig = try await playingA(display, extraSeed: [rejection?.podcast ?? EntryFixture.podcast("b")])
        await rig.coordinator.addToQueue(EntryFixture.playable("z"))
        if let rejection {
            if rejection == .invalidURL { XCTAssertNil(URL(string: "http://["), "前提: 作れない URL") }
            switch rejection {
            case .offlineUncached:
                rig.serve(EntryFixture.playable("b"))
                rig.network.isOnline = false
            case .generating:
                rig.fetch.respond("b", with: rejection.episode)
            case .invalidURL:
                rig.serve(rejection.episode)
            }
        } else {
            try rig.cached("b")
            rig.serve(EntryFixture.playable("b"))
        }
        XCTAssertEqual(rig.coordinator.queue.items.map(\.id), ["a", "z"], "前提: キュー")
        XCTAssertEqual(rig.coordinator.session.stateKind, "playing", "前提: a が再生中")
        XCTAssertGreaterThan(rig.engine.rate, 0, "前提: rate が正")
        return rig
    }

    private func startManually(_ entry: RepairManualEntry, _ rig: PlaybackEntryRig) async throws {
        switch entry {
        case .listRow:
            await rig.viewModel.startEpisode(episodeId: "b")
        case .coordinatorExpanding, .coordinatorNotExpanding:
            let episode = try XCTUnwrap(rig.catalog.episode(id: "b"), "前提: 一覧に b がある")
            await rig.coordinator.startEpisode(episode, expandsPlayer: entry == .coordinatorExpanding)
        case .startById:
            await rig.viewModel.startEpisode(id: "b")
        }
    }

    func testSharedSession13_rejectedManualStartLeavesPlaybackAndQueueUntouched() async throws {
        for entry in RepairManualEntry.allCases {
            for rejection in RepairRejection.allCases {
                for display in RepairDisplay.allCases {
                    let coordinate = "\(entry) × \(rejection) × \(display)"
                    let rig = try await manualStartRig(display, rejection: rejection)
                    await rig.settle()
                    let before = snapshot(rig)
                    XCTAssertEqual(before.currentId, "a", "\(coordinate): 前提: 現在は a")
                    XCTAssertEqual(before.presentation, display.presentation, "\(coordinate): 前提: 表示")

                    try await startManually(entry, rig)
                    await rig.settle()

                    var expected = before
                    expected.notice = .failure(rejection.reason)
                    XCTAssertEqual(snapshot(rig), expected, "\(coordinate): キュー・session・URL・rate・表示・位置の送信が不変で、知らせだけが出る")
                }
            }

            for display in RepairDisplay.allCases {
                let coordinate = "対照 \(entry) × \(display)"
                let rig = try await manualStartRig(display, rejection: nil)
                try await startManually(entry, rig)
                await rig.settle()
                XCTAssertEqual(rig.gateway.updates.map(\.id), ["a"], "\(coordinate): 受け付けた開始は a の位置を送る")
                XCTAssertEqual(rig.gateway.updates.map(\.seconds), [40], "\(coordinate): 送る位置は 40")
                XCTAssertNil(rig.coordinator.notice, "\(coordinate): 知らせは出ない")
                XCTAssertEqual(rig.coordinator.queue.current?.id, "b", "\(coordinate): b に移る")
            }
        }
    }

    // MARK: - 次送りの拒否

    func testSharedSession15_rejectedSkipToNextLeavesPlaybackUntouched() async throws {
        for rejection in RepairRejection.allCases {
            for display in RepairDisplay.allCases {
                let coordinate = "\(rejection) × \(display)"
                let rig = try await playingA(display)
                await rig.coordinator.addToQueue(rejection.episode)
                if rejection == .invalidURL { XCTAssertNil(URL(string: "http://["), "\(coordinate): 前提: 作れない URL") }
                if rejection == .offlineUncached { rig.network.isOnline = false }
                XCTAssertEqual(rig.coordinator.queue.upNext.first?.id, "b", "\(coordinate): 前提: 次は b")
                XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): 前提: rate が正")
                await rig.settle()
                let before = snapshot(rig)

                await rig.viewModel.skipToNext()
                await rig.settle()

                var expected = before
                expected.notice = .failure(rejection.reason)
                XCTAssertEqual(snapshot(rig), expected, "\(coordinate): キュー全体・session・URL・rate・表示・位置の送信が不変で、知らせだけが出る")
            }
        }

        for display in RepairDisplay.allCases {
            let rig = try await playingA(display)
            try rig.cached("b")
            await rig.coordinator.addToQueue(EntryFixture.playable("b"))
            await rig.viewModel.skipToNext()
            await rig.settle()
            XCTAssertEqual(rig.gateway.updates.map(\.id), ["a"], "対照 \(display): 受け付けた次送りは a の位置を送る")
            XCTAssertEqual(rig.gateway.updates.map(\.seconds), [40], "対照 \(display): 送る位置は 40")
            XCTAssertNil(rig.coordinator.notice, "対照 \(display): 知らせは出ない")
        }
    }
}
