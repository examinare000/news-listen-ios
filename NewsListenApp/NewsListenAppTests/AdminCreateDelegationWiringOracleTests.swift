import Foundation
import XCTest

final class AdminCreateDelegationWiringOracleTests: XCTestCase {
    private func codeLines(_ source: String) -> [String] {
        source.components(separatedBy: "\n").filter { !SourceGrep.isCommentLine($0) }
    }

    private func createBody(_ source: String) -> [String]? {
        let lines = codeLines(source)
        guard let start = lines.firstIndex(where: { $0.contains("func create(") }),
              let range = ArchitectureScan.bodyRange(of: start, in: lines) else { return nil }
        return ArchitectureScan.maskStringLiterals(Array(lines[range])).map { line in
            guard let comment = line.range(of: "//") else { return line }
            return String(line[..<comment.lowerBound])
        }
    }

    private func delegatesCreation(_ body: [String]) -> Bool {
        let pattern = #"(?<![\w.])(self\.)?administration\.create\("#
        return body.contains { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    private func validatesDirectly(_ body: [String]) -> Bool {
        body.contains { $0.contains("PasswordPolicy.validate(") }
    }

    private func assertCreation(
        _ source: String, delegates: Bool, validates: Bool, delegationOnly: Bool,
        label: String, hasBody: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) {
        let body = createBody(source)
        if hasBody {
            XCTAssertTrue(body?.isEmpty == false, "\(label) 作成本体", file: file, line: line)
        } else {
            XCTAssertNil(body, label, file: file, line: line)
        }

        let delegated = body.map(delegatesCreation) == true
        let direct = body.map(validatesDirectly) == true
        XCTAssertEqual(delegated, delegates, "\(label) 委譲", file: file, line: line)
        XCTAssertEqual(direct, validates, "\(label) 規則の直接呼出", file: file, line: line)
        XCTAssertEqual(body != nil && delegated && !direct, delegationOnly, "\(label) 委譲のみ", file: file, line: line)
    }

    func testIosContract22_adminCreateDelegatesToUserAdministrationWithControls() throws {
        let call = "try await administration.create(username: a, password: b, displayName: c, role: d)"
        let check = "if case .failure = PasswordPolicy.validate(newPassword) { return }"
        func source(_ create: String?, delete: String = "await load()") -> String {
            let creation = create.map { "func create() async {\n\($0)\n}\n" } ?? ""
            return creation + "func delete(username: String) async {\n\(delete)\n}"
        }

        let multiline = """
        try await administration.create(
            username: a,
            password: b,
            displayName: c,
            role: d
        )
        """
        assertCreation(source(multiline), delegates: true, validates: false, delegationOnly: true, label: "複数行")
        assertCreation(source(call), delegates: true, validates: false, delegationOnly: true, label: "1行")
        assertCreation(source("try await self.administration.create(username: a, password: b, displayName: c, role: d)"),
                       delegates: true, validates: false, delegationOnly: true, label: "self")
        assertCreation(source(check), delegates: false, validates: true, delegationOnly: false, label: "規則だけ")
        for negative in [
            "try await administration.createUser(username: a)",
            "try await administration.setRole(username: a, role: d)",
            "try await gateway.createUser(a, b, c, d)",
            "try await readministration.create(username: a)",
            "try await other.administration.create(username: a)",
            "// try await administration.create(",
            "await load() // administration.create( は呼ばない",
            #"errorMessage = "administration.create( に失敗""#,
        ] {
            assertCreation(source(negative), delegates: false, validates: false, delegationOnly: false, label: negative)
        }
        assertCreation(source("await load()", delete: call),
                       delegates: false, validates: false, delegationOnly: false, label: "別の関数")
        assertCreation(source("\(check)\n\(call)"),
                       delegates: true, validates: true, delegationOnly: false, label: "委譲前の検査")
        assertCreation(source(nil, delete: call),
                       delegates: false, validates: false, delegationOnly: false, label: "作成関数なし", hasBody: false)

        let viewURL = SourceGrep.appRoot.appendingPathComponent("Admin/AdminUsersViewModel.swift")
        let useCaseURL = SourceGrep.appRoot.appendingPathComponent("Admin/Application/UserAdministration.swift")
        let view = try String(contentsOf: viewURL, encoding: .utf8)
        let useCase = try String(contentsOf: useCaseURL, encoding: .utf8)
        XCTAssertTrue(codeLines(view).contains { $0.contains("private let administration: UserAdministration") }, viewURL.path)
        XCTAssertTrue(codeLines(useCase).contains { $0.contains("func create(") }, useCaseURL.path)
        assertCreation(view, delegates: true, validates: false, delegationOnly: true, label: viewURL.path)
    }
}
