import XCTest
@testable import NewsListenApp

/// ios-slice-oracle-05: shared-inv-01（session が idle でないとき session.episodeId == queue.current?.id）を、
/// 再開の確認の保留・選択の後にも観測し、検査した操作を公開操作の台帳と突き合わせる。
@MainActor
final class PlaybackSharedInvariantOracleTests: XCTestCase {

    // verifies: ios-contract-12・shared-session-04（確認を保留する経路と、3 つの選択の後）
    // kills: 保留の分岐・各選択の分岐でキューの現在位置が動く
    func testSharedInvariantHoldsWhileAResumeChoiceIsPendingAndAfterEachSelection() async throws {
        let selections: [ResumeSelection?] = [.otherDevice, .thisDevice, nil]
        for selection in selections {
            // 2 回目の resolveResume は何もしないので、選択ごとに別の rig から始める。
            let rig = PlaybackEntryRig()
            let c = rig.coordinator
            try await pauseWithResumeChoiceAhead(rig)
            let label = "選択 \(String(describing: selection))"

            c.toggleFromScreen()
            XCTAssertNotNil(c.resumeChoice, "\(label): 確認が保留される")
            XCTAssertNotEqual(c.session, .idle, "\(label): 保留の後")
            XCTAssertEqual(c.session.episodeId, c.queue.current?.id, "\(label): 保留の後")
            XCTAssertEqual(c.session.episodeId, "e", "\(label): 保留の後")

            c.resolveResume(selection)
            XCTAssertNil(c.resumeChoice, "\(label): 確認が解ける")
            XCTAssertNotEqual(c.session, .idle, "\(label): 選択の後")
            XCTAssertEqual(c.session.episodeId, c.queue.current?.id, "\(label): 選択の後")
            XCTAssertEqual(c.session.episodeId, "e", "\(label): 選択の後")
        }
    }

    // verifies: ios-contract-12・shared-session-04（全公開操作の後。分母は値で持つ 22 と公開操作の台帳）
    // kills: 操作の検査漏れ／台帳に増えた操作の見落とし／idle のままの空振り／stop・stopForLogout が session を止めない
    func testSharedInvariantIsComparedAfterEveryLedgerOperationOfTheCoordinator() async throws {
        var inspected: Set<String> = []
        var compared: Set<String> = []
        // 名前だけでなく操作そのものを受け取る。呼び忘れがあれば集合が揃わない。
        func observe(
            _ name: String,
            on c: PlaybackCoordinator,
            file: StaticString = #filePath,
            line: UInt = #line,
            _ operation: @MainActor () async throws -> Void
        ) async rethrows {
            try await operation()
            inspected.insert(name)
            if c.session != .idle {
                XCTAssertEqual(c.session.episodeId, c.queue.current?.id, name, file: file, line: line)
                compared.insert(name)
            }
        }

        let rig = PlaybackEntryRig()
        let c = rig.coordinator
        try rig.cached("a")
        try rig.cached("b")
        try rig.cached("c")
        rig.serve(EntryFixture.playable("x"))

        await observe("startEpisode(_:expandsPlayer:)", on: c) { await c.startEpisode(EntryFixture.playable("a")) }
        await rig.engine.send(.ready)
        await observe("addToQueue(_:)", on: c) { await c.addToQueue(EntryFixture.playable("b")) }
        await observe("playNext(_:)", on: c) { await c.playNext(EntryFixture.playable("c")) }

        await observe("nowPlaying()", on: c) { _ = c.nowPlaying() }
        await observe("upNext()", on: c) { _ = c.upNext() }
        await observe("presentation", on: c) { _ = c.presentation }
        await observe("togglePlayPause()", on: c) { c.togglePlayPause() }
        await observe("toggleFromScreen()", on: c) { c.toggleFromScreen() }
        await observe("seek(to:)", on: c) { c.seek(to: 10) }
        await observe("setSpeed(_:)", on: c) { c.setSpeed(1.5) }
        await observe("minimizePlayer()", on: c) { c.minimizePlayer() }
        await observe("expandPlayer()", on: c) { c.expandPlayer() }
        await observe("dismissError()", on: c) { c.dismissError() }

        await observe("moveUpNext(fromOffsets:toOffset:)", on: c) {
            c.moveUpNext(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        }
        // 現在でないエピソードを消す。現在を消すと session が idle になり、比較が働かない。
        await observe("removeFromQueue(id:)", on: c) { c.removeFromQueue(id: "c") }

        await rig.engine.send(.failed(description: "boom"))
        XCTAssertEqual(c.session.stateKind, "errored")
        await observe("retry()", on: c) { await c.retry() }
        await observe("replayCurrent()", on: c) { await c.replayCurrent() }

        try await observe("startEpisode(id:)", on: c) { try await c.startEpisode(id: "x") }
        await observe("skipToNext()", on: c) { await c.skipToNext() }

        // pausedWithOtherDevice は中で再生を始めるので、別の rig にする。
        let resumeRig = PlaybackEntryRig()
        let resumeCoordinator = resumeRig.coordinator
        try await pauseWithResumeChoiceAhead(resumeRig)
        await observe("toggleFromScreen()", on: resumeCoordinator) { resumeCoordinator.toggleFromScreen() }
        XCTAssertNotNil(resumeCoordinator.resumeChoice, "確認を保留する経路を通る")
        await observe("resolveResume(_:)", on: resumeCoordinator) { resumeCoordinator.resolveResume(.otherDevice) }

        // 止める操作は再生中から呼ぶ。idle から呼ぶと、止めなくなっても結果が変わらない。
        XCTAssertNotEqual(resumeCoordinator.session, .idle, "stopForLogout() の前")
        await observe("stopForLogout()", on: resumeCoordinator) { resumeCoordinator.stopForLogout() }
        XCTAssertEqual(resumeCoordinator.session, .idle, "stopForLogout() の後")

        XCTAssertNotEqual(c.session, .idle, "stop() の前")
        await observe("stop()", on: c) { c.stop() }
        XCTAssertEqual(c.session, .idle, "stop() の後")

        // 再生 Spec の公開操作の列挙。単体の CI は docs を読めないので値で持つ。
        let specOperations: Set<String> = [
            "startEpisode(_:expandsPlayer:)", "startEpisode(id:)", "replayCurrent()", "retry()",
            "togglePlayPause()", "toggleFromScreen()", "resolveResume(_:)", "seek(to:)", "setSpeed(_:)",
            "addToQueue(_:)", "playNext(_:)", "removeFromQueue(id:)", "moveUpNext(fromOffsets:toOffset:)", "skipToNext()",
            "nowPlaying()", "upNext()", "presentation", "dismissError()",
            "stopForLogout()", "stop()", "minimizePlayer()", "expandPlayer()",
        ]
        // 台帳では query だが Spec の列挙に無い読み出し。不変条件の対象外（ios-dec-199）。
        let stateReads: Set<String> = ["session", "queue", "notice", "isAdvancing", "resumeChoice"]
        let ledgerOperations = Set(ArchitectureManifest.operationLedger
            .filter { row in
                guard row.type == "PlaybackCoordinator" else { return false }
                switch row.kind {
                case .command, .query: return true
                case .port, .internal, .readModel, .factory: return false
                }
            }
            .map { $0.name })

        XCTAssertEqual(inspected, specOperations,
                       "検査した操作の差: \(inspected.symmetricDifference(specOperations))")
        XCTAssertEqual(specOperations.intersection(stateReads), [])
        XCTAssertEqual(specOperations.union(stateReads), ledgerOperations,
                       "台帳との差: \(specOperations.union(stateReads).symmetricDifference(ledgerOperations))")
        // stop・stopForLogout の後は idle で不変条件の対象外。ほかの操作の空振りは許さない。
        let expectedCompared = specOperations.subtracting(["stop()", "stopForLogout()"])
        XCTAssertEqual(compared, expectedCompared,
                       "比較が働いた操作の差: \(compared.symmetricDifference(expectedCompared))")
    }

    /// "e" を再開の確認が出る状態で一時停止し、待機列に "b" を置く。
    /// 待機列が空だと、キューを進める欠陥があっても現在位置が動かず比較を通ってしまう。
    private func pauseWithResumeChoiceAhead(_ rig: PlaybackEntryRig) async throws {
        try await rig.pausedWithOtherDevice("e", thisDevice: 100, otherDevice: 200)
        try rig.cached("b")
        await rig.coordinator.addToQueue(EntryFixture.playable("b"))
        XCTAssertEqual(rig.coordinator.queue.upNext.first?.id, "b")
    }
}
