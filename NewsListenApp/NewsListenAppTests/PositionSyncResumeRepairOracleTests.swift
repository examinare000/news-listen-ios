import Foundation
import XCTest
import os
@testable import NewsListenApp

// 位置の同期（取り込み・再送・完聴・時刻の読み）と再開の確認（再開・選択・閉じる・別の入口）の観測の欠けを埋める。
// production は変えず、`PlaybackEntryRig`（Coordinator・Reporter・記録の持ち主を実物で組み、engine とロック画面だけを double にする）越しに、
// 結果そのもの（rate・seek の履歴・保存された記録・送信の列・件数・`Date`）を assert する。
// 各マスは新しい rig を組み、前のマスの状態を持ち越さない。assert の message はマスの座標を含める。

// MARK: - 共通の補助（このファイルの中だけ）

private let failureNetwork: ApiFailure = .network(URLError(.notConnectedToInternet))
private let failureServer: ApiFailure = .server(status: 503)

/// 位置の書込の呼出を、呼ばれた順に (id, 秒, 記録時刻) で残す。
private final class SendLog: @unchecked Sendable {
    struct Entry: Equatable {
        let id: String
        let seconds: Double
        let recordedAt: Date
    }

    private let lock = OSAllocatedUnfairLock(initialState: [Entry]())

    /// 記録して、その id の何回目の呼出かを返す。
    func append(id: String, seconds: Double, recordedAt: Date) -> Int {
        lock.withLock { entries in
            entries.append(Entry(id: id, seconds: seconds, recordedAt: recordedAt))
            return entries.filter { $0.id == id }.count
        }
    }

    func entries(for id: String) -> [Entry] {
        lock.withLock { $0.filter { $0.id == id } }
    }
}

private enum SendFailureKind: CaseIterable {
    case network
    case server

    var failure: ApiFailure {
        switch self {
        case .network: return failureNetwork
        case .server: return failureServer
        }
    }
}

/// 完聴した a の位置の送信の失敗の後に、再送を起こしうる契機。
private enum ResendTrigger: CaseIterable {
    case connectionRestored
    case launchResend
    case nextSend
    case sameRoundFlush
}

@MainActor
final class PositionSyncResumeRepairOracleTests: XCTestCase {

    // MARK: - 完聴と再送の組み立て

    /// a の位置の 1 回目の書込だけを失敗させる rig。`failCompletion` なら完聴の通知も失敗させる。
    private func makeCompletionRig(
        failing kind: SendFailureKind, failCompletion: Bool, log: SendLog
    ) -> PlaybackEntryRig {
        let failure = kind.failure
        let update: (String, Double, Date) async throws -> Episode = { id, seconds, recordedAt in
            let attempt = log.append(id: id, seconds: seconds, recordedAt: recordedAt)
            if id == "a", attempt == 1 { throw failure }
            return EntryFixture.playable(id, serverPosition: seconds)
        }
        if failCompletion {
            return PlaybackEntryRig(updatePosition: update, markCompleted: { _ in throw failure })
        }
        return PlaybackEntryRig(updatePosition: update)
    }

    /// a を再生して `ended` まで進め、完聴の後始末（位置の 1 回目の送信と通知）が済むのを待つ。
    private func completeA(on rig: PlaybackEntryRig) async throws {
        try await rig.play("a")
        await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
        await rig.engine.send(.ended)
        await rig.waitUntil("完聴の後始末") { rig.completions.count == 1 }
        await rig.settle()
    }

    /// 別の episode b を再生中にして、位置の送信（= 次の送信）を起こせる状態にする。
    private func startB(on rig: PlaybackEntryRig) async throws {
        try await rig.play("b")
        await rig.engine.send(.timeUpdate(seconds: 20, duration: 300))
    }

    private func fire(_ trigger: ResendTrigger, on rig: PlaybackEntryRig) async throws {
        switch trigger {
        case .connectionRestored:
            rig.network.isOnline = false
            rig.network.isOnline = true
        case .launchResend:
            rig.viewModel.resendUnsentPositions()
        case .nextSend:
            // b の一時停止の送信が、未送信の a を再送する（次の送信）。
            try await startB(on: rig)
            rig.coordinator.togglePlayPause()
        case .sameRoundFlush:
            // b の session の flush が、未送信の a を再送する。
            try await startB(on: rig)
            rig.viewModel.flushPosition()
        }
    }

    // MARK: - 取り込み

    private enum AbsorbEntrance: CaseIterable {
        case listLoad
        case idStartStored
        case idStartNetwork
        case refetchBeforeStart
    }

    private enum AbsorbRecordState: CaseIterable {
        case unsent
        case sent
    }

    private enum AbsorbResponse: CaseIterable {
        case older
        case untimed
        case sameTime
        case newer
        case noRecord
    }

    // verifies: sync-074 C4（shared-sync-07）
    // kills: 古い・時刻なし・同時刻の応答で記録の一部（送信済みの印・秒・時刻）を書き換える／同時刻で取り込み印だけ立てる／
    //        新しい応答を取り込まない／記録が無いのに作る
    func testSharedSync07_olderUntimedOrEqualResponsesKeepTheWholeRecordOnEveryEntry() async throws {
        for entrance in AbsorbEntrance.allCases {
            for state in AbsorbRecordState.allCases {
                for response in AbsorbResponse.allCases {
                    let coordinate = "\(entrance) × \(state) × \(response)"
                    let rig = PlaybackEntryRig()
                    let recordedAt = rig.clock.now
                    let responseSeconds: Double = (response == .newer || response == .noRecord) ? 250 : 30
                    let responseTime: Date?
                    switch response {
                    case .older: responseTime = recordedAt.addingTimeInterval(-1)
                    case .untimed: responseTime = nil
                    case .sameTime: responseTime = recordedAt
                    case .newer, .noRecord: responseTime = recordedAt.addingTimeInterval(60)
                    }

                    // 入口ごとの前提（一覧・保存済みの音声・取得の応答）。
                    switch entrance {
                    case .listLoad:
                        break
                    case .idStartStored:
                        try rig.cached("e")
                    case .idStartNetwork:
                        break
                    case .refetchBeforeStart:
                        try await rig.seed([EntryFixture.podcast("e")])
                    }

                    // 一覧の取得 × 新しい応答では、再生中の session が取り込みで動かないことも見る。
                    var liveBefore: (session: PlaybackState, seekLog: [Double])?
                    if entrance == .listLoad, response == .newer {
                        try await rig.play("p")
                        await rig.engine.send(.timeUpdate(seconds: 40, duration: 300))
                        liveBefore = (rig.coordinator.session, rig.engine.seekLog)
                    }

                    // 記録の状態。「記録なし」の列は e に記録を作らず、状態の行は無関係な x に置く（x は取り込みで動かない）。
                    let recordedId = response == .noRecord ? "x" : "e"
                    let original: PositionRecord
                    switch state {
                    case .unsent:
                        rig.records.record(episodeId: recordedId, seconds: 100, at: recordedAt)
                        original = PositionRecord(
                            subject: subjectA, episodeId: recordedId, seconds: 100, recordedAt: recordedAt, isSent: false)
                    case .sent:
                        original = PositionRecord(
                            subject: subjectA, episodeId: recordedId, seconds: 100, recordedAt: recordedAt, isSent: true)
                        rig.store.seed([original], for: subjectA)
                        rig.records.bind(subject: subjectA)
                    }

                    // 入口を起こす（応答の直後・次の送信より前に比べる）。
                    switch entrance {
                    case .listLoad:
                        try await rig.loadList([EntryFixture.podcast(
                            "e", playbackPositionSeconds: responseSeconds, serverRecordedAt: responseTime)])
                    case .idStartStored, .idStartNetwork:
                        rig.serve(EntryFixture.playable("e", serverPosition: responseSeconds, serverRecordedAt: responseTime))
                        try await rig.coordinator.startEpisode(id: "e")
                    case .refetchBeforeStart:
                        rig.serve(EntryFixture.playable("e", serverPosition: responseSeconds, serverRecordedAt: responseTime))
                        await rig.viewModel.startEpisode(episodeId: "e")
                    }

                    switch response {
                    case .older, .untimed, .sameTime:
                        XCTAssertEqual(rig.storedRecord("e"), original, "\(coordinate): 記録全体が不変")
                        XCTAssertNil(rig.records.otherDevicePosition(for: "e"), "\(coordinate): 取り込み印は立たない")
                    case .newer:
                        XCTAssertEqual(
                            rig.storedRecord("e"),
                            PositionRecord(
                                subject: subjectA, episodeId: "e", seconds: 250, recordedAt: recordedAt.addingTimeInterval(60),
                                isSent: true),
                            "\(coordinate): 新しい応答は送信済みの記録に置き換わる")
                        XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), 250, "\(coordinate): 取り込み印が応答の値")
                    case .noRecord:
                        XCTAssertNil(rig.storedRecord("e"), "\(coordinate): 記録を作らない")
                        XCTAssertNil(rig.records.otherDevicePosition(for: "e"), "\(coordinate): 取り込み印は立たない")
                        XCTAssertEqual(rig.storedRecord("x"), original, "\(coordinate): 無関係な記録は不変")
                    }
                    if let liveBefore {
                        XCTAssertEqual(rig.coordinator.session, liveBefore.session, "\(coordinate): 再生中の session は取り込みで動かない")
                        XCTAssertEqual(rig.engine.seekLog, liveBefore.seekLog, "\(coordinate): 取り込みで seek しない")
                    }
                }
            }
        }
    }

    // MARK: - 完聴と再送

    // verifies: sync-075 C4（shared-sync-08）
    // kills: 契機ごとに記録時刻をずらして再送する（次の送信・接続の復帰・同じ回の flush）／再送で値を変える／再送しない
    func testSharedSync08_completionPositionIsResentWithTheSameTimeOnEveryTrigger() async throws {
        for kind in SendFailureKind.allCases {
            for trigger in ResendTrigger.allCases {
                let coordinate = "\(kind) × \(trigger)"
                let log = SendLog()
                let rig = makeCompletionRig(failing: kind, failCompletion: false, log: log)
                try await completeA(on: rig)

                let first = try XCTUnwrap(log.entries(for: "a").first, "\(coordinate): 前提: 1 回目の送信が在る")
                XCTAssertEqual(log.entries(for: "a").count, 1, "\(coordinate): 前提: 1 回目だけ")
                XCTAssertGreaterThan(first.seconds, 0, "\(coordinate): 前提: 完聴の位置は正")
                XCTAssertEqual(rig.storedRecord("a")?.isSent, false, "\(coordinate): 前提: 失敗で未送信のまま")

                rig.clock.advance(30)
                try await fire(trigger, on: rig)
                await rig.waitUntil("\(coordinate): a の再送") { log.entries(for: "a").count == 2 }
                await rig.waitUntil("\(coordinate): 送信済みの印") { rig.storedRecord("a")?.isSent == true }
                await rig.settle()

                let sends = log.entries(for: "a")
                XCTAssertEqual(sends.count, 2, "\(coordinate): 契機ごとの再送は 1 回")
                guard sends.count >= 2 else { continue }
                XCTAssertEqual(sends[1].seconds, first.seconds, "\(coordinate): 同じ値")
                XCTAssertEqual(sends[1].recordedAt, first.recordedAt, "\(coordinate): 同じ記録時刻（契機の時刻でない）")
                XCTAssertEqual(rig.storedRecord("a")?.isSent, true, "\(coordinate): 保存された記録が送信済み")
            }
        }
    }

    private enum CompletionRoute: CaseIterable {
        case ended
        case direct
    }

    // verifies: sync-075 C5（shared-sync-08）
    // kills: 値 0 で記録を書く／値 0 の位置を送る（`ended` を経る経路・`listenCompleted` を直接呼ぶ経路）／値 > 0 で位置を送らない
    func testSharedSync08_zeroCompletionValueRecordsAndSendsNothing() async throws {
        for route in CompletionRoute.allCases {
            for isZero in [true, false] {
                let coordinate = "\(route) × \(isZero ? "v = 0" : "v > 0")"
                let rig = PlaybackEntryRig()
                if isZero {
                    try await rig.play("a", duration: 0)
                } else {
                    try await rig.play("a")
                    await rig.engine.send(.timeUpdate(seconds: 10, duration: 300))
                }
                let writesBefore = rig.store.writeCount

                switch route {
                case .ended: await rig.engine.send(.ended)
                case .direct: rig.reporter.listenCompleted(id: "a")
                }
                await rig.waitUntil("\(coordinate): 完聴の後始末") { rig.completions.count == 1 }
                await rig.settle()

                XCTAssertEqual(rig.gateway.marks, ["a"], "\(coordinate): 完聴の通知は値に依らず 1 回")
                if isZero {
                    XCTAssertEqual(rig.store.writeCount, writesBefore, "\(coordinate): 保存しない")
                    XCTAssertNil(rig.storedRecord("a"), "\(coordinate): 記録が無い")
                    XCTAssertTrue(rig.gateway.updates.isEmpty, "\(coordinate): 位置を送らない \(rig.gateway.updates)")
                } else {
                    XCTAssertNotNil(rig.storedRecord("a"), "\(coordinate): 対照: 記録が在る")
                    XCTAssertGreaterThan(rig.store.writeCount, writesBefore, "\(coordinate): 対照: 保存する")
                    XCTAssertEqual(rig.gateway.updates.count, 1, "\(coordinate): 対照: 位置を 1 回送る")
                    XCTAssertEqual(rig.gateway.updates.first?.id, "a", "\(coordinate): 対照: a の位置")
                }
            }
        }
    }

    // verifies: sync-075 C6（shared-sync-08）
    // kills: 失敗した完聴の通知を、契機（次の送信・接続の復帰・同じ回の flush・起動の再送）で再送する
    func testSharedSync08_failedCompletionEventIsNotResentByAnyLaterTrigger() async throws {
        for kind in SendFailureKind.allCases {
            for trigger in ResendTrigger.allCases {
                let coordinate = "\(kind) × \(trigger)"
                let log = SendLog()
                let rig = makeCompletionRig(failing: kind, failCompletion: true, log: log)
                try await completeA(on: rig)

                XCTAssertEqual(rig.gateway.marks, ["a"], "\(coordinate): 前提: 完聴の通知は 1 回失敗した")
                XCTAssertEqual(log.entries(for: "a").count, 1, "\(coordinate): 前提: 位置の 1 回目も失敗した")
                XCTAssertEqual(rig.storedRecord("a")?.isSent, false, "\(coordinate): 前提: a の記録は未送信で残る")

                rig.clock.advance(30)
                try await fire(trigger, on: rig)
                // 契機の位置の再送が届いた後でなければ、通知の不在は意味を持たない。
                await rig.waitUntil("\(coordinate): a の位置の再送") { log.entries(for: "a").count == 2 }
                await rig.settle()

                XCTAssertEqual(rig.gateway.marks, ["a"], "\(coordinate): 完聴の通知は増えない")
            }
        }
    }

    // MARK: - 時刻の読み

    private func podcastRow(id: String, recordedAtText: String) throws -> Podcast {
        let base = EntryFixture.podcast(id, playbackPositionSeconds: 30)
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        object["playback_position_recorded_at"] = recordedAtText
        return try JSONDecoder().decode(Podcast.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // verifies: sync-076 C8（shared-sync-09）
    // kills: 小数 4 桁以上で 0.1 ミリ秒を残す／四捨五入する／時差つきの表記だけ丸めない／7 桁以上だけ四捨五入する
    func testSharedSync09_subMillisecondDigitsAreTruncatedOnEveryForm() async throws {
        // 2026-05-31T06:00:00.123Z。期待値は production を通さず、整数のエポックミリ秒から作る。
        let expected = Date(timeIntervalSince1970: Double(1_780_207_200_123) / 1000)
        let forms: [(zone: String, wall: String)] = [
            ("Z", "2026-05-31T06:00:00"),
            ("+00:00", "2026-05-31T06:00:00"),
            ("+09:00", "2026-05-31T15:00:00"),
            ("-05:00", "2026-05-31T01:00:00"),
        ]
        for form in forms {
            for fraction in ["1239", "123999", "123999999"] {
                let text = "\(form.wall).\(fraction)\(form.zone)"
                let parsed = try XCTUnwrap(PositionSyncRules.parse(text), "\(text): 読める")
                XCTAssertEqual(parsed, expected, "\(text): `.123` の時刻と等しい")
                XCTAssertFalse(PositionSyncRules.isNewer(parsed, than: expected), "\(text): 結果は `.123` より新しくない")
                XCTAssertFalse(PositionSyncRules.isNewer(expected, than: parsed), "\(text): `.123` は結果より新しくない")
            }
            // 対照: `.124` は `.1239` より新しい。
            let plain = try XCTUnwrap(PositionSyncRules.parse("\(form.wall).1239\(form.zone)"))
            let next = try XCTUnwrap(PositionSyncRules.parse("\(form.wall).124\(form.zone)"))
            XCTAssertTrue(PositionSyncRules.isNewer(next, than: plain), "\(form.zone): 対照: `.124` は `.1239` より新しい")
        }

        // 応答の decode を通した取り込み: 記録 `.123` に `.1239` の応答は置き換わらない。対照: `.124` は置き換わる。
        let same = PlaybackEntryRig()
        same.records.record(episodeId: "e", seconds: 100, at: expected)
        try await same.loadList([podcastRow(id: "e", recordedAtText: "2026-05-31T06:00:00.1239Z")])
        XCTAssertEqual(
            same.storedRecord("e"),
            PositionRecord(subject: subjectA, episodeId: "e", seconds: 100, recordedAt: expected, isSent: false),
            "`.1239` の応答は `.123` の記録を置き換えない")
        XCTAssertNil(same.records.otherDevicePosition(for: "e"), "取り込み印は立たない")

        let newer = PlaybackEntryRig()
        newer.records.record(episodeId: "e", seconds: 100, at: expected)
        try await newer.loadList([podcastRow(id: "e", recordedAtText: "2026-05-31T06:00:00.124Z")])
        XCTAssertEqual(newer.storedRecord("e")?.seconds, 30, "対照: `.124` の応答は記録を置き換える")
        XCTAssertEqual(newer.records.otherDevicePosition(for: "e"), 30, "対照: 取り込み印が立つ")
    }

    // MARK: - 再開

    private enum ResumeEntrance: CaseIterable {
        case screenButton
        case togglePlayPause
        case remotePlay
    }

    // verifies: sync-077 C6（shared-sync-10）
    // kills: 差が 15 秒未満の再開の直後に出力を止める（前・後ろ）／リモートの再生だけ取り込み印で止める／差 15 秒ちょうどで確認を出さない
    func testSharedSync10_justUnderThresholdResumesAudiblyFromThisDevice() async throws {
        let otherPositions: [Double?] = [114.999, 85.001, 115, 85, nil]
        for entrance in ResumeEntrance.allCases {
            for other in otherPositions {
                let coordinate = "\(entrance) × \(other.map { "\($0)" } ?? "印なし")"
                let rig = PlaybackEntryRig()
                if let other {
                    try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: other)
                } else {
                    try await rig.play("e")
                    await rig.engine.send(.timeUpdate(seconds: 100, duration: 300))
                    rig.coordinator.togglePlayPause()
                }
                XCTAssertEqual(rig.coordinator.session.stateKind, "paused", "\(coordinate): 前提: 一時停止")
                XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 前提: 直前の rate は 0")
                let seekBefore = rig.engine.seekLog

                switch entrance {
                case .screenButton: rig.coordinator.toggleFromScreen()
                case .togglePlayPause: rig.coordinator.togglePlayPause()
                case .remotePlay: XCTAssertEqual(rig.spy.invoke(.play), .success, "\(coordinate): リモートの再生")
                }

                let asks = entrance == .screenButton && (other == 115 || other == 85)
                if asks {
                    XCTAssertEqual(
                        rig.coordinator.resumeChoice,
                        ResumeChoice(episodeId: "e", thisDeviceSeconds: 100, otherDeviceSeconds: other ?? 0),
                        "\(coordinate): 確認が出る")
                    XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 確認の間は rate 0 のまま")
                    XCTAssertEqual(rig.coordinator.session.stateKind, "paused", "\(coordinate): 一時停止のまま")
                } else {
                    XCTAssertNil(rig.coordinator.resumeChoice, "\(coordinate): 確認なし")
                    XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): 直後に出力が鳴る")
                    XCTAssertEqual(rig.coordinator.session.stateKind, "playing", "\(coordinate): 再生中")
                    XCTAssertEqual(rig.coordinator.session.position, 100, "\(coordinate): 位置は不変")
                }
                XCTAssertEqual(rig.engine.seekLog, seekBefore, "\(coordinate): seek しない")
            }
        }
    }

    /// 確認が出ている状態（エンジンの総時間 310 秒・DTO の総時間 300 秒・この端末 100 秒で一時停止）にする。
    private func askingRig(otherDevice: Double, defaultSpeed: Float = 1.0) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig(defaultSpeed: defaultSpeed)
        try await rig.play("e", duration: 300)
        await rig.engine.send(.timeUpdate(seconds: 100, duration: 310))
        rig.coordinator.togglePlayPause()
        rig.absorbOtherDevice("e", seconds: otherDevice, duration: 300)
        rig.coordinator.toggleFromScreen()
        XCTAssertEqual(
            rig.coordinator.resumeChoice,
            ResumeChoice(episodeId: "e", thisDeviceSeconds: 100, otherDeviceSeconds: otherDevice),
            "前提: 確認が出ている（別の端末 \(otherDevice)）")
        return rig
    }

    // verifies: sync-079 C4（shared-sync-12）
    // kills: 末尾でない位置を選んだ直後に出力を止める／末尾の窓を通さずに seek する／seek と速度の設定の順が逆／速度を設定しない
    func testSharedSync12_chosenOtherDevicePositionIsPlayedIncludingTheTailWindow() async throws {
        for (other, expectedSeek) in [(200.0, 200.0), (299.0, 0.0)] {
            let coordinate = "別の端末 \(other)"
            let rig = try await askingRig(otherDevice: other)
            let opsBefore = rig.engine.opLog.count
            XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 前提: 選ぶ前の rate は 0")

            rig.coordinator.resolveResume(.otherDevice)

            XCTAssertEqual(Array(rig.engine.opLog.dropFirst(opsBefore)), ["seek", "setRate"], "\(coordinate): seek の後に速度の設定")
            XCTAssertEqual(rig.engine.seekLog.last, expectedSeek, "\(coordinate): seek の先")
            XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): 選んだ直後に出力が鳴る")
            XCTAssertEqual(rig.coordinator.session.stateKind, "playing", "\(coordinate): 再生中")
            XCTAssertNil(rig.coordinator.resumeChoice, "\(coordinate): 確認は消える")
        }
    }

    // verifies: sync-079 C6・sync-081 C8（shared-sync-12・shared-sync-14）
    // kills: 閉じると出力だけ再生する／閉じたときに取り込んだ位置へ seek する／閉じると取り込み印を外す／閉じた後に確認が出なくなる
    func testSharedSync12Sync14_closingTheChoiceStaysSilentAndAsksAgain() async throws {
        for other in [200.0, 299.0, 50.0] {
            let coordinate = "別の端末 \(other)"
            let rig = try await askingRig(otherDevice: other)
            let seekBefore = rig.engine.seekLog
            let sessionBefore = rig.coordinator.session
            XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 前提: 閉じる前の rate は 0")

            rig.coordinator.resolveResume(nil)

            XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 閉じた後も rate 0")
            XCTAssertEqual(rig.engine.seekLog, seekBefore, "\(coordinate): seek しない")
            XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), other, "\(coordinate): 取り込み印は不変")
            XCTAssertNil(rig.coordinator.resumeChoice, "\(coordinate): 確認は消える")
            XCTAssertEqual(rig.coordinator.session, sessionBefore, "\(coordinate): 一時停止のまま")

            rig.coordinator.toggleFromScreen()
            XCTAssertEqual(
                rig.coordinator.resumeChoice,
                ResumeChoice(episodeId: "e", thisDeviceSeconds: 100, otherDeviceSeconds: other),
                "\(coordinate): 次の再生ボタンで確認がもう一度出る")

            // 対照: 別の端末の位置を選ぶと rate が正になる。
            let chosen = try await askingRig(otherDevice: other)
            chosen.coordinator.resolveResume(.otherDevice)
            XCTAssertGreaterThan(chosen.engine.rate, 0, "\(coordinate): 対照: 選ぶと出力が鳴る")
        }
    }

    // verifies: sync-080 C3（位置を動かさない場面。shared-sync-13）
    // kills: この端末を選んだ直後に出力を止める／動かしていないのに seek を足す／別の端末の選択で seek しない
    func testSharedSync13_choosingThisDeviceWithoutMovingPlaysWithoutSeek() async throws {
        for speed in [Float(1.0), Float(1.5)] {
            let coordinate = "速度 \(speed)"
            let thisDevice = try await askingRig(otherDevice: 200, defaultSpeed: speed)
            let seekBefore = thisDevice.engine.seekLog
            XCTAssertEqual(thisDevice.engine.rate, 0, "\(coordinate): 前提: 選ぶ前の rate は 0")

            thisDevice.coordinator.resolveResume(.thisDevice)

            XCTAssertEqual(thisDevice.engine.rate, speed, "\(coordinate): 選んだ後の rate は速度の値")
            XCTAssertEqual(thisDevice.engine.seekLog, seekBefore, "\(coordinate): この端末の選択は seek しない")
            XCTAssertEqual(thisDevice.coordinator.session.stateKind, "playing", "\(coordinate): 再生中")

            // 対照: 別の端末の選択は、必要な seek が 1 つ増える。
            let otherDevice = try await askingRig(otherDevice: 200, defaultSpeed: speed)
            let otherSeekBefore = otherDevice.engine.seekLog
            otherDevice.coordinator.resolveResume(.otherDevice)
            XCTAssertEqual(otherDevice.engine.seekLog, otherSeekBefore + [200], "\(coordinate): 対照: seek が 1 つ増える")
            XCTAssertGreaterThan(otherDevice.engine.rate, 0, "\(coordinate): 対照: 出力が鳴る")
        }
    }

    // MARK: - 別の入口

    private enum AnotherEntry: CaseIterable {
        case startOtherEpisode
        case skipToNext
        case replayCurrent
        case remotePlay
        case remoteTogglePlayPause
        case interruptionEnd

        var startsPlayback: Bool {
            switch self {
            case .startOtherEpisode, .skipToNext, .replayCurrent: return true
            case .remotePlay, .remoteTogglePlayPause, .interruptionEnd: return false
            }
        }

        var targetId: String {
            switch self {
            case .startOtherEpisode, .skipToNext: return "f"
            case .replayCurrent, .remotePlay, .remoteTogglePlayPause, .interruptionEnd: return "e"
            }
        }

        var moments: [EntryMoment] {
            startsPlayback ? [.loading, .afterReady, .pausedAgain] : [.afterReady, .pausedAgain]
        }
    }

    private enum EntryMoment {
        case loading
        case afterReady
        case pausedAgain
    }

    private struct EntrySnapshot: Equatable {
        let seekLog: [Double]
        let records: [PositionRecord]
        let loadingResumePosition: Double?
        let session: PlaybackState
        let rate: Float
        let hasChoice: Bool
    }

    private func snapshot(_ rig: PlaybackEntryRig) -> EntrySnapshot {
        EntrySnapshot(
            seekLog: rig.engine.seekLog,
            records: rig.store.stored(for: subjectA).sorted { $0.episodeId < $1.episodeId },
            loadingResumePosition: rig.coordinator.session.loadingResumePosition,
            session: rig.coordinator.session,
            rate: rig.engine.rate,
            hasChoice: rig.coordinator.resumeChoice != nil)
    }

    /// e で確認が出ている rig。別の入口（f の開始・次へ送り）のための音声と一覧も置く。
    private func openChoiceRig(_ entry: AnotherEntry) async throws -> PlaybackEntryRig {
        let rig = PlaybackEntryRig()
        if entry == .interruptionEnd {
            try await rig.play("e")
            await rig.engine.send(.timeUpdate(seconds: 100, duration: 300))
            await rig.engine.send(.interrupted)
            rig.absorbOtherDevice("e", seconds: 200)
            rig.coordinator.toggleFromScreen()
        } else {
            try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 200)
            rig.coordinator.toggleFromScreen()
        }
        try rig.cached("f")
        try await rig.seed([EntryFixture.podcast("f")])
        if entry == .skipToNext {
            await rig.coordinator.addToQueue(EntryFixture.playable("f"))
        }
        XCTAssertEqual(
            rig.coordinator.resumeChoice,
            ResumeChoice(episodeId: "e", thisDeviceSeconds: 100, otherDeviceSeconds: 200),
            "\(entry): 前提: 確認が出ている")
        return rig
    }

    private func perform(_ entry: AnotherEntry, on rig: PlaybackEntryRig) async {
        switch entry {
        case .startOtherEpisode: await rig.viewModel.startEpisode(episodeId: "f")
        case .skipToNext: await rig.coordinator.skipToNext()
        case .replayCurrent: await rig.coordinator.replayCurrent()
        case .remotePlay: XCTAssertEqual(rig.spy.invoke(.play), .success, "\(entry): OS のメディア操作 play")
        case .remoteTogglePlayPause:
            XCTAssertEqual(rig.spy.invoke(.togglePlayPause), .success, "\(entry): OS のメディア操作 togglePlayPause")
        case .interruptionEnd: await rig.engine.send(.interruptionEnded(shouldResume: true))
        }
    }

    private func advance(_ entry: AnotherEntry, on rig: PlaybackEntryRig, to moment: EntryMoment) async {
        switch moment {
        case .loading:
            break
        case .afterReady:
            if entry.startsPlayback { await rig.engine.send(.ready) }
        case .pausedAgain:
            if entry.startsPlayback { await rig.engine.send(.ready) }
            rig.coordinator.togglePlayPause()
        }
    }

    private func assertEntryReached(_ entry: AnotherEntry, _ moment: EntryMoment, on rig: PlaybackEntryRig) {
        let coordinate = "\(entry) × \(moment)"
        let session = rig.coordinator.session
        XCTAssertEqual(session.episodeId, entry.targetId, "\(coordinate): 対象の id")
        XCTAssertNil(rig.coordinator.resumeChoice, "\(coordinate): 確認は消えている")
        switch moment {
        case .loading:
            XCTAssertEqual(session.stateKind, "loading", "\(coordinate): 入口の直後は loading")
        case .afterReady:
            XCTAssertEqual(session.stateKind, "playing", "\(coordinate): ready の後は playing")
            XCTAssertGreaterThan(rig.engine.rate, 0, "\(coordinate): ready の後の rate は正")
            let expectedURL = rig.library.url(entry.targetId) ?? URL(string: "https://cdn.example.com/\(entry.targetId).mp3")
            XCTAssertEqual(rig.engine.loadedURL, expectedURL, "\(coordinate): 対象の音声を読み込んでいる")
        case .pausedAgain:
            XCTAssertEqual(session.stateKind, "paused", "\(coordinate): 一時停止に戻した")
            XCTAssertEqual(rig.engine.rate, 0, "\(coordinate): 一時停止の rate は 0")
        }
    }

    /// 入口を起こし、`moment` まで進めて、選択を送る（`nil` は送らない）。選択の前に時計を進め、記録し直しを区別できるようにする。
    private func run(
        _ entry: AnotherEntry, at moment: EntryMoment, selecting selection: ResumeSelection?
    ) async throws -> (snapshot: EntrySnapshot, rig: PlaybackEntryRig) {
        let rig = try await openChoiceRig(entry)
        await perform(entry, on: rig)
        await advance(entry, on: rig, to: moment)
        if selection == nil { assertEntryReached(entry, moment, on: rig) }
        rig.clock.advance(30)
        if let selection { rig.coordinator.resolveResume(selection) }
        await rig.settle()
        return (snapshot(rig), rig)
    }

    /// 閉じた後（別の入口で消えた後）に新しい取り込みが通常どおり置き換わり、次の開始がその値を使う。
    private func assertNormalSyncAfterwards(_ rig: PlaybackEntryRig, _ coordinate: String) async {
        rig.absorbOtherDevice("e", seconds: 150, after: 120)
        XCTAssertEqual(rig.storedRecord("e")?.seconds, 150, "\(coordinate): 新しい取り込みで記録が置き換わる")
        XCTAssertEqual(rig.records.otherDevicePosition(for: "e"), 150, "\(coordinate): 取り込み印が 150")
        await rig.viewModel.startEpisode(episodeId: "e")
        XCTAssertEqual(rig.coordinator.session.loadingResumePosition, 150, "\(coordinate): 次の開始が取り込んだ値を使う")
    }

    // verifies: sync-082 C2・C4・C5・C6・C9（shared-sync-15）
    // kills: 確認中の開始が、確認を消すだけで開始しない／開始の直後に一時停止する／閉じた確認の選択を loading・playing・paused の再生に適用する
    func testSharedSync15_anotherEntryStartsPlaybackAndTheClosedChoiceHasNoEffect() async throws {
        for entry in AnotherEntry.allCases {
            for moment in entry.moments {
                let coordinate = "\(entry) × \(moment)"
                let (control, controlRig) = try await run(entry, at: moment, selecting: nil)
                XCTAssertFalse(control.hasChoice, "\(coordinate): 選択なし: 確認は消えている")

                for selection in [ResumeSelection.otherDevice, .thisDevice] {
                    let (after, rig) = try await run(entry, at: moment, selecting: selection)
                    XCTAssertEqual(after.seekLog, control.seekLog, "\(coordinate): \(selection): seek の履歴が選択なしと同じ")
                    XCTAssertEqual(after.records, control.records, "\(coordinate): \(selection): 保存された記録が選択なしと同じ")
                    XCTAssertEqual(
                        after.loadingResumePosition, control.loadingResumePosition,
                        "\(coordinate): \(selection): loading の再開位置が選択なしと同じ")
                    XCTAssertEqual(after.session, control.session, "\(coordinate): \(selection): session が選択なしと同じ")
                    XCTAssertEqual(after.rate, control.rate, "\(coordinate): \(selection): rate が選択なしと同じ")
                    if moment == .afterReady { await assertNormalSyncAfterwards(rig, "\(coordinate): \(selection)") }
                }
                if moment == .afterReady { await assertNormalSyncAfterwards(controlRig, "\(coordinate): 選択なし") }
            }
        }

        // 対照: 確認が開いている間の選択は効く。
        let open = try await openChoiceRig(.remotePlay)
        open.coordinator.resolveResume(.otherDevice)
        XCTAssertEqual(open.engine.seekLog.last, 200, "対照: 開いている確認の選択は seek する")
    }
}
