import Foundation
import XCTest
@testable import NewsListenApp

// 合成 root と View の配線の字面の構造テスト。現物の一致だけを見ると、走査が空振りしても通ってしまう。
// そのため、同じ判定関数に合成の正例・負例と現物を通し、走査の対象が空でないことと、名指しするシンボルが現物に在ることも見る。

final class PositionSyncResumeWiringRepairOracleTests: XCTestCase {

    // MARK: - 起動の再送（合成 root）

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

    private func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
    }

    // verifies: sync-075 C4（shared-sync-08）
    // kills: 起動の再送をプレイヤーシートの `.task` へ移す／再送の呼出を消す・重ねる／`onboarding.refresh()` と別の `.task` へ分ける
    func testSharedSync08_launchResendIsInTheContentViewTaskNotInThePlayerSheet() {
        // 合成の対照: 在る形は通り、シート側へ移した形・重複・別の `.task` は落ちる。
        XCTAssertTrue(launchResendIsInContentViewTask(lines(launchResendInTask)), "正例: 在る形")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendMovedToSheet)), "負例: シート側へ移した形")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendCalledTwice)), "負例: 呼出が 2 回")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(launchResendOutsideRefreshTask)), "負例: refresh を含まない `.task`")
        XCTAssertFalse(launchResendIsInContentViewTask(lines(".task {\n    await onboarding.refresh()\n}")), "負例: 呼出が無い")

        // 現物。
        let root = SourceGrep.appRoot.appendingPathComponent("NewsListenAppApp.swift")
        let code = ResumeWiringSource.codeLines(in: root)
        XCTAssertFalse(code.isEmpty, "合成 root の非コメント行を読めた")
        XCTAssertTrue(code.contains { $0.contains("PlayerSheetView(vm:") }, "現物にシートの内容が在る")
        XCTAssertTrue(code.contains { $0.contains("await onboarding.refresh()") }, "現物に onboarding.refresh() が在る")
        XCTAssertTrue(launchResendIsInContentViewTask(code), "起動の再送は ContentView の `.task`（onboarding.refresh() と同じブロック）に 1 回だけ在る")

        // 名指しするシンボルが現物に在る。
        let viewModel = SourceGrep.appRoot.appendingPathComponent("Podcast/PodcastViewModel.swift")
        XCTAssertTrue(
            ResumeWiringSource.codeLines(in: viewModel).contains { $0.contains("func resendUnsentPositions()") },
            "resendUnsentPositions() の宣言が現物に在る")
        let sheet = SourceGrep.appRoot.appendingPathComponent("Podcast/PlayerSheetView.swift")
        XCTAssertTrue(
            ResumeWiringSource.codeLines(in: sheet).contains { $0.contains("struct PlayerSheetView") },
            "PlayerSheetView の宣言が現物に在る")
    }

    // MARK: - 確認の表示の式

    private func matchesDialogCall(_ line: String, isActive expression: String) -> Bool {
        let pattern = #"\.resumeChoiceDialog\(vm,\s*isActive:\s*"# + NSRegularExpression.escapedPattern(for: expression) + #"\)"#
        return line.range(of: pattern, options: .regularExpression) != nil
    }

    private func containsGetter(_ line: String, _ expression: String) -> Bool {
        let pattern = #"get:\s*\{\s*"# + NSRegularExpression.escapedPattern(for: expression) + #"\s*\}"#
        return line.range(of: pattern, options: .regularExpression) != nil
    }

    private func containsHelperPassing(_ line: String, _ expression: String) -> Bool {
        let pattern = #"ResumeChoiceModifier\(vm:\s*vm,\s*isActive:\s*"# + NSRegularExpression.escapedPattern(for: expression) + #"\)"#
        return line.range(of: pattern, options: .regularExpression) != nil
    }

    private func count(of needle: String, in lines: [String]) -> Int {
        lines.reduce(0) { $0 + ($1.contains(needle) ? 1 : 0) }
    }

    // verifies: sync-081 C2（shared-sync-14）
    // kills: getter が isActive を使わない／mini と展開の式の取り違え・常時有効／helper が isActive を渡さない
    func testSharedSync14_sheetAndMiniPredicatesHaveSyntheticControls() {
        // 合成の正例・負例（getter・mini・展開・helper の受け渡し）。
        XCTAssertTrue(containsGetter("get: { isActive && vm.resumeChoice != nil },", "isActive && vm.resumeChoice != nil"), "getter 正例")
        XCTAssertFalse(containsGetter("get: { false },", "isActive && vm.resumeChoice != nil"), "getter 負例: 常に false")
        XCTAssertFalse(containsGetter("get: { vm.resumeChoice != nil },", "isActive && vm.resumeChoice != nil"), "getter 負例: isActive なし")

        XCTAssertTrue(
            matchesDialogCall(".resumeChoiceDialog(vm, isActive: vm.presentation == .mini)", isActive: "vm.presentation == .mini"),
            "mini 正例")
        XCTAssertFalse(
            matchesDialogCall(".resumeChoiceDialog(vm, isActive: vm.presentation == .expanded)", isActive: "vm.presentation == .mini"),
            "mini 負例: .expanded")
        XCTAssertFalse(matchesDialogCall(".resumeChoiceDialog(vm, isActive: true)", isActive: "vm.presentation == .mini"), "mini 負例: true")

        XCTAssertTrue(
            matchesDialogCall(".resumeChoiceDialog(vm, isActive: vm.presentation == .expanded)", isActive: "vm.presentation == .expanded"),
            "展開 正例")
        XCTAssertFalse(
            matchesDialogCall(".resumeChoiceDialog(vm, isActive: vm.presentation == .mini)", isActive: "vm.presentation == .expanded"),
            "展開 負例: .mini")
        XCTAssertFalse(matchesDialogCall(".resumeChoiceDialog(vm, isActive: true)", isActive: "vm.presentation == .expanded"), "展開 負例: true")

        XCTAssertTrue(
            containsHelperPassing("modifier(ResumeChoiceModifier(vm: vm, isActive: isActive))", "isActive"), "helper 正例")
        XCTAssertFalse(
            containsHelperPassing("modifier(ResumeChoiceModifier(vm: vm, isActive: false))", "isActive"), "helper 負例: 常に false")

        // 現物。
        let podcastRoot = SourceGrep.appRoot.appendingPathComponent("Podcast")
        let choice = ResumeWiringSource.codeLines(in: podcastRoot.appendingPathComponent("ResumeChoiceView.swift"))
        let mini = ResumeWiringSource.codeLines(in: podcastRoot.appendingPathComponent("MiniPlayerView.swift"))
        let sheet = ResumeWiringSource.codeLines(in: podcastRoot.appendingPathComponent("PlayerSheetView.swift"))
        XCTAssertFalse(choice.isEmpty, "ResumeChoiceView の非コメント行を読めた")
        XCTAssertFalse(mini.isEmpty, "MiniPlayerView の非コメント行を読めた")
        XCTAssertFalse(sheet.isEmpty, "PlayerSheetView の非コメント行を読めた")

        XCTAssertEqual(count(of: "resumeChoiceDialog(", in: mini), 1, "mini に resumeChoiceDialog( が 1 回")
        XCTAssertEqual(count(of: "resumeChoiceDialog(", in: sheet), 1, "sheet に resumeChoiceDialog( が 1 回")

        XCTAssertTrue(choice.contains { containsGetter($0, "isActive && vm.resumeChoice != nil") }, "getter が実ファイルに当たる")
        XCTAssertTrue(mini.contains { matchesDialogCall($0, isActive: "vm.presentation == .mini") }, "mini の式が実ファイルに当たる")
        XCTAssertTrue(sheet.contains { matchesDialogCall($0, isActive: "vm.presentation == .expanded") }, "展開の式が実ファイルに当たる")
        XCTAssertTrue(choice.contains { containsHelperPassing($0, "isActive") }, "helper が isActive をそのまま渡す")

        // 名指しするシンボルが現物に在る。
        XCTAssertTrue(choice.contains { $0.contains("struct ResumeChoiceModifier") }, "ResumeChoiceModifier の宣言が在る")
        XCTAssertTrue(sheet.contains { $0.contains("struct PlayerSheetView") }, "PlayerSheetView の宣言が在る")
    }
}
