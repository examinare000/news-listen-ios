import XCTest
@testable import NewsListenApp

/// 再開の確認を出した後、選ぶ前に再生位置を動かした場面の観測。
/// 選択ごとの結果（seek の有無・再生・記録・送信）が、動かした入口にも先にも依らないことを固定する。
@MainActor
final class ResumeChoiceMovedPositionOracleTests: XCTestCase {

    // MARK: - 観測の型

    /// 確認を出したまま、一時停止中の位置を動かす入口。各 case が動かした後の位置を持つ。
    private enum MovedEntry: CaseIterable {
        case notMoved
        case screenSeek
        case osChangePosition
        case osSkipForward
        case osSkipBackward
        case engineTimeUpdate

        var label: String {
            switch self {
            case .notMoved: return "動かさない"
            case .screenSeek: return "画面のシーク"
            case .osChangePosition: return "OS の位置変更"
            case .osSkipForward: return "OS の送り"
            case .osSkipBackward: return "OS の戻し"
            case .engineTimeUpdate: return "再生エンジンの時刻通知"
            }
        }

        var position: Double {
            switch self {
            case .notMoved: return 100
            case .screenSeek: return 130
            case .osChangePosition: return 70
            case .osSkipForward: return 130
            case .osSkipBackward: return 85
            case .engineTimeUpdate: return 150
            }
        }
    }

    /// 動かした直後・選ぶ直前の観測の写し。
    private struct BeforeChoice {
        let seekLog: [Double]
        let opLog: [String]
        let storedRecord: PositionRecord?
        let otherDevicePosition: Double?
        let chosenAt: Date
    }

    private static let selections: [(ResumeSelection?, String)] = [
        (.thisDevice, "この端末"), (.otherDevice, "別の端末"), (nil, "閉じる"),
    ]

    // MARK: - 入口 × 選択

    // verifies: sync-080 C3（確認中に位置を動かした場面。shared-sync-12・shared-sync-13）
    func testSharedSync12Sync13_choiceAfterMovingThroughEveryEntrySeeksOnlyForTheOtherDevice() async throws {
        for entry in MovedEntry.allCases {
            for (selection, selectionLabel) in Self.selections {
                let rig = PlaybackEntryRig()
                try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 200)
                rig.coordinator.toggleFromScreen()
                await move(rig, through: entry)
                let context = "\(entry.label) / \(selectionLabel)"
                let before = await prepareChoice(rig, expectedPosition: entry.position, context: context)

                rig.coordinator.resolveResume(selection)

                await assertAfterChoice(
                    rig, before: before, selection: selection, movedPosition: entry.position, context: context)
            }
        }
    }

    // MARK: - 動かした先 × 選択

    // verifies: sync-080 C3（動かした先に依らない選択の規則。shared-sync-12・shared-sync-13）
    func testSharedSync12Sync13_movedDestinationDoesNotChangeTheChoiceRules() async throws {
        let destinations: [(path: [Double], label: String)] = [
            ([70], "70"), ([130], "130"), ([299], "299"), ([200], "200"), ([0], "0"), ([130, 100], "130 の後に 100"),
        ]
        for destination in destinations {
            for (selection, selectionLabel) in Self.selections where selection != nil {
                let rig = PlaybackEntryRig()
                try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 200)
                rig.coordinator.toggleFromScreen()
                for target in destination.path { rig.viewModel.seek(to: target) }
                let context = "先 \(destination.label) / \(selectionLabel)"
                let finalPosition = try XCTUnwrap(destination.path.last)
                let before = await prepareChoice(rig, expectedPosition: finalPosition, context: context)

                rig.coordinator.resolveResume(selection)

                await assertAfterChoice(
                    rig, before: before, selection: selection, movedPosition: finalPosition, context: context)
            }
        }
    }

    // MARK: - 補助

    private func move(_ rig: PlaybackEntryRig, through entry: MovedEntry) async {
        switch entry {
        case .notMoved:
            break
        case .screenSeek:
            rig.viewModel.seek(to: 130)
        case .osChangePosition:
            XCTAssertEqual(rig.spy.invoke(.changePosition(70)), .success, "OS の位置変更が受理される")
        case .osSkipForward:
            XCTAssertEqual(rig.spy.invoke(.skipForward), .success, "OS の送りが受理される")
        case .osSkipBackward:
            XCTAssertEqual(rig.spy.invoke(.skipBackward), .success, "OS の戻しが受理される")
        case .engineTimeUpdate:
            await rig.engine.send(.timeUpdate(seconds: 150, duration: 300))
        }
    }

    /// 動かした後の前提を確かめ、時計を進めて、選ぶ直前の写しを返す。
    private func prepareChoice(
        _ rig: PlaybackEntryRig, expectedPosition: Double, context: String
    ) async -> BeforeChoice {
        await rig.settle()
        XCTAssertNotNil(rig.coordinator.resumeChoice, "前提: 動かした後も確認は出たまま（\(context)）")
        XCTAssertEqual(rig.engine.rate, 0, "前提: 動かした後も再生していない（\(context)）")
        XCTAssertEqual(rig.coordinator.session.stateKind, "paused", "前提: 動かした後も一時停止（\(context)）")
        XCTAssertEqual(rig.coordinator.session.position, expectedPosition, "前提: 動かした後の位置（\(context)）")
        rig.clock.advance(30)
        return BeforeChoice(
            seekLog: rig.engine.seekLog,
            opLog: rig.engine.opLog,
            storedRecord: rig.storedRecord("e"),
            otherDevicePosition: rig.records.otherDevicePosition(for: "e"),
            chosenAt: rig.clock.now)
    }

    private func assertAfterChoice(
        _ rig: PlaybackEntryRig, before: BeforeChoice, selection: ResumeSelection?, movedPosition: Double,
        context: String
    ) async {
        // 型を名指しするのは、domain の型だけを参照するテストとして登録を求められないようにするため（ios-check-08）。
        let coordinator: PlaybackCoordinator = rig.coordinator
        let addedSeeks = Array(rig.engine.seekLog.dropFirst(before.seekLog.count))
        let addedOps = Array(rig.engine.opLog.dropFirst(before.opLog.count))
        XCTAssertNil(coordinator.resumeChoice, "選択で確認が消える（\(context)）")

        switch selection {
        case .thisDevice:
            XCTAssertEqual(addedSeeks, [], "この端末は seek しない（\(context)）")
            XCTAssertEqual(addedOps, ["setRate"], "この端末は再生を再開するだけ（\(context)）")
            XCTAssertGreaterThan(rig.engine.rate, 0, "再生している（\(context)）")
            XCTAssertEqual(coordinator.session.stateKind, "playing", "再生中（\(context)）")
            XCTAssertEqual(coordinator.session.position, movedPosition, "動かした後の位置から再生（\(context)）")
            let expected = PositionRecord(
                subject: subjectA, episodeId: "e", seconds: movedPosition, recordedAt: before.chosenAt, isSent: false)
            XCTAssertEqual(rig.storedRecord("e"), expected, "選択の時刻に動かした位置を記録（\(context)）")
            guard rig.storedRecord("e") == expected else { return }
            await rig.waitUntil("選んだ位置の送信（\(context)）") { rig.storedRecord("e")?.isSent == true }
            XCTAssertEqual(rig.gateway.updates.last?.id, "e", "送信の対象（\(context)）")
            XCTAssertEqual(rig.gateway.updates.last?.seconds, movedPosition, "動かした位置を送信（\(context)）")
            XCTAssertEqual(rig.gateway.recordedAts.last, before.chosenAt, "選択の時刻で送信（\(context)）")
        case .otherDevice:
            XCTAssertEqual(addedSeeks, [200], "別の端末の位置へ seek（\(context)）")
            XCTAssertEqual(addedOps, ["seek", "setRate"], "seek してから再生（\(context)）")
            XCTAssertGreaterThan(rig.engine.rate, 0, "再生している（\(context)）")
            XCTAssertEqual(coordinator.session.stateKind, "playing", "再生中（\(context)）")
            XCTAssertEqual(coordinator.session.position, 200, "別の端末の位置から再生（\(context)）")
        case nil:
            XCTAssertEqual(addedSeeks, [], "閉じても seek しない（\(context)）")
            XCTAssertEqual(addedOps, [], "閉じても engine を操作しない（\(context)）")
            XCTAssertEqual(rig.engine.rate, 0, "閉じても再生しない（\(context)）")
            XCTAssertEqual(coordinator.session.stateKind, "paused", "閉じても一時停止のまま（\(context)）")
            XCTAssertEqual(coordinator.session.position, movedPosition, "閉じても位置は動かした先のまま（\(context)）")
            XCTAssertEqual(rig.storedRecord("e"), before.storedRecord, "閉じても記録は変わらない（\(context)）")
            XCTAssertEqual(
                rig.records.otherDevicePosition(for: "e"), before.otherDevicePosition, "閉じても取り込み印は変わらない（\(context)）")
        }
    }
}
