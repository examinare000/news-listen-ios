import XCTest
@testable import NewsListenApp

/// `APIClient` の全 endpoint の失敗の型と、401 の観測の回数。
@MainActor
final class ApiEndpointFailureOracleTests: XCTestCase {

    /// `call` は `endpoint` を呼ぶ `APIClient` の公開メソッドを 1 つ呼ぶ。対応は呼出の method・path で確かめる。
    private struct Row {
        let endpoint: APIEndpoint
        let call: @MainActor (APIClient) async throws -> Void

        var name: String { String(String(describing: endpoint).prefix { $0 != "(" }) }
    }

    private let rows: [Row] = [
        Row(endpoint: .feed) { _ = try await $0.fetchFeed() },
        Row(endpoint: .starredArticles) { _ = try await $0.fetchStarredArticles() },
        Row(endpoint: .starArticle(id: "x")) { try await $0.starArticle(id: "x") },
        Row(endpoint: .unstarArticle(id: "x")) { try await $0.unstarArticle(id: "x") },
        Row(endpoint: .dismissArticle(id: "x")) { try await $0.dismissArticle(id: "x") },
        Row(endpoint: .podcasts) { _ = try await $0.fetchPodcasts() },
        Row(endpoint: .podcast(id: "x")) { _ = try await $0.fetchPodcast(id: "x") },
        Row(endpoint: .updatePlaybackPosition(id: "x")) {
            _ = try await $0.updatePlaybackPosition(podcastId: "x", positionSeconds: 1)
        },
        Row(endpoint: .markCompleted(podcastId: "x")) { try await $0.markCompleted(id: "x") },
        Row(endpoint: .submitQuizAnswers(podcastId: "x")) {
            _ = try await $0.submitQuizAnswers(podcastId: "x", answers: [0])
        },
        Row(endpoint: .sources) { _ = try await $0.fetchSources() },
        Row(endpoint: .addSource) { _ = try await $0.addSource(name: "n", url: "u") },
        Row(endpoint: .updateSource) { _ = try await $0.updateSource(oldURL: "o", name: "n", url: "u") },
        Row(endpoint: .removeSource(url: "u")) { try await $0.removeSource(url: "u") },
        Row(endpoint: .featuredSources) { _ = try await $0.fetchFeaturedSites() },
        Row(endpoint: .onboardingStatus) { _ = try await $0.fetchOnboardingStatus() },
        Row(endpoint: .completeOnboarding) { _ = try await $0.completeOnboarding() },
        Row(endpoint: .preferences) { _ = try await $0.fetchPreferences() },
        Row(endpoint: .updatePreferences) {
            _ = try await $0.updatePreferences(defaultDifficulty: nil, defaultPlaybackSpeed: nil)
        },
        Row(endpoint: .generationQuota) { _ = try await $0.fetchGenerationQuota() },
        Row(endpoint: .listeningStreak) { _ = try await $0.fetchListeningStreak() },
        Row(endpoint: .learningDashboard) { _ = try await $0.fetchLearningDashboard() },
        Row(endpoint: .saveVocabulary) { _ = try await $0.saveVocabulary(podcastId: "x", term: "t") },
        Row(endpoint: .vocabulary) { _ = try await $0.fetchVocabulary() },
        Row(endpoint: .deleteVocabulary(id: "x")) { _ = try await $0.deleteVocabulary(id: "x") },
        Row(endpoint: .vocabularyTestSession) { _ = try await $0.fetchVocabularyTestSession() },
        Row(endpoint: .submitVocabularyTestResult) { _ = try await $0.submitVocabularyTestResult([]) },
        Row(endpoint: .registerDeviceToken) { try await $0.registerDeviceToken("d") },
        Row(endpoint: .unregisterDeviceToken) { try await $0.unregisterDeviceToken("d") },
        Row(endpoint: .login) { _ = try await $0.login(username: "u", password: "p") },
        Row(endpoint: .logout) { try await $0.logout() },
        Row(endpoint: .me) { _ = try await $0.fetchMe() },
        Row(endpoint: .updateProfile) { _ = try await $0.updateProfile(displayName: "n") },
        Row(endpoint: .changePassword) { try await $0.changePassword(current: "c", new: "n") },
        Row(endpoint: .listUsers) { _ = try await $0.listUsers() },
        Row(endpoint: .createUser) {
            _ = try await $0.createUser(username: "u", password: "p", displayName: nil, role: "user")
        },
        Row(endpoint: .updateUser(username: "x")) { _ = try await $0.updateUser(username: "x") },
        Row(endpoint: .deleteUser(username: "x")) { try await $0.deleteUser(username: "x") },
        Row(endpoint: .passkeyRegisterOptions) { _ = try await $0.passkeyRegisterOptions() },
        Row(endpoint: .passkeyRegisterVerify) { try await $0.passkeyRegisterVerify(challengeID: "c", credential: [:]) },
        Row(endpoint: .passkeyLoginOptions) { _ = try await $0.passkeyLoginOptions() },
        Row(endpoint: .passkeyLoginVerify) { _ = try await $0.passkeyLoginVerify(challengeID: "c", credential: [:]) },
        Row(endpoint: .passkeyCredentials) { _ = try await $0.listPasskeyCredentials() },
        Row(endpoint: .passkeyDeleteCredential(id: "x")) { try await $0.deletePasskeyCredential(id: "x") },
        Row(endpoint: .sessions) { _ = try await $0.listSessions() },
        Row(endpoint: .revokeSession(id: "x")) { try await $0.revokeSession(id: "x") },
        Row(endpoint: .revokeOtherSessions) { _ = try await $0.revokeOtherSessions() },
        Row(endpoint: .clientErrors) {
            try await $0.reportClientError(ClientErrorPayload(source: "ios", kind: "k", message: nil, context: nil))
        },
    ]

    /// 表の endpoint の case 名が、`APIEndpoint` の宣言と過不足なく一致することを確かめる。
    private func assertRowsCoverEveryDeclaredEndpoint(file: StaticString = #filePath, line: UInt = #line) {
        let declaration = #"^    case ([a-z][A-Za-z0-9]*)"#
        func declaredName(_ text: String) -> String? {
            guard let range = text.range(of: declaration, options: .regularExpression) else { return nil }
            return text[range].split(separator: " ").last.map(String.init)
        }
        XCTAssertEqual(declaredName("    case podcast(id: String)"), "podcast", "合成: 宣言", file: file, line: line)
        XCTAssertNil(declaredName(#"        case .feed: return "/feed""#), "合成: switch の枝", file: file, line: line)

        let source = SourceGrep.appRoot.appendingPathComponent("Networking/APIEndpoint.swift")
        let declared = Set(ResumeWiringSource.codeLines(in: source).compactMap(declaredName))
        XCTAssertFalse(declared.isEmpty, file: file, line: line)
        XCTAssertEqual(Set(rows.map(\.name)), declared, file: file, line: line)
    }

    /// `row` を呼び、投げられた error を返す。呼んだ要求が `row.endpoint` のものであることも確かめる。
    private func failure(
        of row: Row,
        session: MockURLSession,
        sessionToken: String? = nil,
        onUnauthorized: (@MainActor () -> Void)? = nil
    ) async -> Error? {
        let client = APIClient(
            baseURL: URL(string: "https://api.example.com")!, apiKey: "key", sessionToken: sessionToken,
            session: session, onUnauthorized: onUnauthorized)
        var thrown: Error?
        do {
            try await row.call(client)
        } catch {
            thrown = error
        }
        XCTAssertEqual(session.lastRequest?.httpMethod, row.endpoint.method, row.name)
        XCTAssertEqual(session.lastRequest?.url?.path, row.endpoint.path, row.name)
        return thrown
    }

    // verifies: sync-018 C1（ios-contract-18）。CI-04
    func testIosContract18_everyEndpointFailsOnlyWithApiFailure() async {
        assertRowsCoverEveryDeclaredEndpoint()
        var decodingFailures: [String] = []
        for row in rows {
            let serverError = await failure(of: row, session: MockURLSession(data: Data(), statusCode: 500))
            XCTAssertEqual(serverError as? ApiFailure, .server(status: 500), "\(row.name): \(String(describing: serverError))")

            let transportError = await failure(
                of: row, session: MockURLSession(mode: .transportError(URLError(.timedOut))))
            if let apiFailure = transportError as? ApiFailure, case .network = apiFailure {
            } else {
                XCTFail("\(row.name): network にならない: \(String(describing: transportError))")
            }

            let notJSON = await failure(of: row, session: MockURLSession(data: Data("not json".utf8), statusCode: 200))
            if let notJSON {
                XCTAssertEqual(notJSON as? ApiFailure, .decoding, "\(row.name): \(notJSON)")
                decodingFailures.append(row.name)
            }
        }
        XCTAssertFalse(decodingFailures.isEmpty, "本文を読む endpoint を 1 つ以上通る")
    }

    // verifies: sync-020 C4（ios-contract-20）。CI-16
    func testIosContract20_everyEndpointCallsTheUnauthorizedObserverExactlyOnce() async {
        assertRowsCoverEveryDeclaredEndpoint()
        for row in rows {
            var observed = 0
            let error = await failure(
                of: row, session: MockURLSession(data: Data(), statusCode: 401), sessionToken: "tA",
                onUnauthorized: { observed += 1 })
            XCTAssertEqual(error as? ApiFailure, .unauthorized, "\(row.name): \(String(describing: error))")
            XCTAssertEqual(observed, 1, row.name)

            var observedWithoutToken = 0
            _ = await failure(
                of: row, session: MockURLSession(data: Data(), statusCode: 401),
                onUnauthorized: { observedWithoutToken += 1 })
            XCTAssertEqual(observedWithoutToken, 0, "\(row.name): token の無い要求の 401 は観測しない")
        }
    }
}
