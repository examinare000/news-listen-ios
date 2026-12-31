import Foundation
import XCTest
@testable import NewsListenApp

// 全パスの削除を拒否すると、失敗時に別主体まで消す誤りが隠れる。
private final class SubjectRemovalFailureFileManager: FileManagerProtocol {
    private let storage: PodcastViewModelTests.MockFileManager
    private let protectedPath: String

    init(storage: PodcastViewModelTests.MockFileManager, protectedPath: String) {
        self.storage = storage
        self.protectedPath = protectedPath
    }

    func removeItem(at url: URL) throws {
        if url.path == protectedPath || url.path.hasPrefix(protectedPath + "/") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try storage.removeItem(at: url)
    }

    func fileExists(atPath path: String) -> Bool { storage.fileExists(atPath: path) }
    func cachesDirectory() -> URL { storage.cachesDirectory() }
    func fileSize(atPath path: String) -> Int64? { storage.fileSize(atPath: path) }
    func write(_ data: Data, to url: URL) throws { try storage.write(data, to: url) }

    func createDirectory(at url: URL, withIntermediateDirectories create: Bool, attributes: [FileAttributeKey: Any]?) throws {
        try storage.createDirectory(at: url, withIntermediateDirectories: create, attributes: attributes)
    }

    func contentsOfDirectory(atPath path: String) throws -> [String] {
        try storage.contentsOfDirectory(atPath: path)
    }
}

@MainActor
final class RemoveAllOtherSubjectOracleTests: XCTestCase {
    private enum Entry: CaseIterable {
        case removeAll, clearCache
    }

    func testIosContract16_removeAllOnceKeepsTheOtherSubjectsSavedAudio() async throws {
        try await checkAllStates(refuseRemovalOfA: false)
    }

    func testIosContract16_failedRemoveAllKeepsTheOtherSubjectsSavedAudio() async throws {
        try await checkAllStates(refuseRemovalOfA: true)
    }

    private func checkAllStates(refuseRemovalOfA: Bool) async throws {
        for entry in Entry.allCases {
            for aCount in 0...2 {
                for bCount in 1...2 {
                    try await checkRemoval(entry, aCount: aCount, bCount: bCount, refuseRemovalOfA: refuseRemovalOfA)
                }
            }
        }
    }

    private func checkRemoval(_ entry: Entry, aCount: Int, bCount: Int, refuseRemovalOfA: Bool) async throws {
        let coordinate = "\(entry) A=\(aCount) B=\(bCount)"
        let storage = PodcastViewModelTests.MockFileManager()
        let protectedPath = storage.cachesDirectory()
            .appendingPathComponent("NewsListenApp/audio").appendingPathComponent(subjectA.rawValue).path
        let manager: FileManagerProtocol = refuseRemovalOfA
            ? SubjectRemovalFailureFileManager(storage: storage, protectedPath: protectedPath)
            : storage
        let cacheManager = AudioCacheManager(fileManager: manager)
        let library = OfflineLibrary(store: .live(cacheManager: cacheManager))
        library.bind(subject: subjectA)
        let downloads = OfflineDownloads(
            library: library,
            fetchEpisode: { _ in throw ApiFailure.server(status: 500) },
            downloadAudio: { _ in Data() },
            currentSubject: { subjectA }
        )
        let aPath = cacheManager.cachedURL(for: "a1", subject: subjectA).deletingLastPathComponent().path
        let bPath = cacheManager.cachedURL(for: "b1", subject: subjectB).deletingLastPathComponent().path
        XCTAssertEqual(aPath, protectedPath, "\(coordinate) A の削除対象")
        func filesOfB() -> [String: Data] {
            storage.files.filter { $0.key.hasPrefix(bPath + "/") }
        }

        let a = [("a1", Data([1])), ("a2", Data([2, 3]))].prefix(aCount)
        let b = [("b1", Data([4, 5, 6])), ("b2", Data([7, 8, 9, 10]))].prefix(bCount)
        for (id, data) in a { try library.save(data, for: id, subject: subjectA) }
        for (id, data) in b { try library.save(data, for: id, subject: subjectB) }
        let aIds = a.map(\.0)
        let bIds = b.map(\.0)
        XCTAssertEqual(library.savedIds, Set(aIds), "\(coordinate) 削除前の A")
        let before = filesOfB()
        XCTAssertFalse(before.isEmpty, "\(coordinate) 削除前の B の実体")
        XCTAssertEqual(before.count, bCount, "\(coordinate) 削除前の B の件数")

        // A が空ならディレクトリがなく、削除を拒否する保存庫でも成功する。
        let shouldFail = refuseRemovalOfA && aCount > 0
        switch entry {
        case .removeAll:
            if shouldFail {
                XCTAssertThrowsError(try downloads.removeAll(), coordinate) { error in
                    guard case DownloadFailure.store = error else {
                        return XCTFail("\(coordinate) 保存庫の失敗を期待したが \(error)")
                    }
                }
            } else {
                XCTAssertNoThrow(try downloads.removeAll(), coordinate)
            }
        case .clearCache:
            let settings = SettingsViewModel(
                isAPIAvailable: { false }, library: library, downloads: downloads,
                curation: FeedCuration(gateway: .live(client: { nil }), undoGracePeriod: .seconds(4), currentSubject: { nil }),
                sources: SourceSubscriptions(gateway: .live(client: { nil }))
            )
            let aBytes = Int64(a.reduce(0) { $0 + $1.1.count })
            await settings.loadCacheSize()
            XCTAssertEqual(settings.cacheSizeBytes, aBytes, "\(coordinate) 削除前の容量")
            await settings.clearCache()
            XCTAssertEqual(settings.errorMessage, shouldFail ? "キャッシュの削除に失敗しました" : nil, coordinate)
            XCTAssertEqual(settings.cacheSizeBytes, shouldFail ? aBytes : 0, "\(coordinate) 削除後の容量")
        }

        XCTAssertEqual(library.savedIds, shouldFail ? Set(aIds) : [], "\(coordinate) 削除後の A")
        for id in aIds {
            XCTAssertEqual(library.has(id), shouldFail, "\(coordinate) A の実体 \(id)")
        }
        if !refuseRemovalOfA {
            XCTAssertFalse(storage.fileExists(atPath: aPath), "\(coordinate) A のディレクトリと配下")
        }

        // bind で savedIds がリセットされるため、A に束縛したまま初回直後の両主体を確かめる。
        XCTAssertEqual(filesOfB(), before, "\(coordinate) 束縛変更前の B の全パスとバイト列")
        library.bind(subject: subjectB)
        for id in bIds {
            XCTAssertTrue(library.has(id), "\(coordinate) B の実体 \(id)")
            XCTAssertNotNil(library.url(id), "\(coordinate) B の URL \(id)")
        }
        XCTAssertEqual(library.usage(), Int64(b.reduce(0) { $0 + $1.1.count }), "\(coordinate) B の容量")
        library.refresh(candidateIds: aIds + bIds)
        XCTAssertEqual(library.savedIds, Set(bIds), "\(coordinate) 更新後の B")
    }
}
