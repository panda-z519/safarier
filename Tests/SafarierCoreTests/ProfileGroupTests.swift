import XCTest
@testable import SafarierCore

final class ProfileGroupTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-group-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testLegacyProfileJSONDecodesWithNilGroupID() throws {
        let json = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "旧版环境",
          "mode": "persistent",
          "createdAt": 0
        }
        """
        let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertNil(profile.groupID)
    }

    func testProfileGroupValidationRejectsEmptyAndTooLongNames() {
        XCTAssertThrowsError(try ProfileGroup(name: "   ").validate()) { error in
            XCTAssertEqual(error as? ProfileGroupValidationError, .emptyName)
        }
        let longName = String(repeating: "a", count: ProfileGroup.maxNameLength + 1)
        XCTAssertThrowsError(try ProfileGroup(name: longName).validate()) { error in
            XCTAssertEqual(error as? ProfileGroupValidationError, .nameTooLong(65))
        }
        XCTAssertNoThrow(try ProfileGroup(name: "主力账号", color: .blue).validate())
    }

    func testDuplicatedProfilePreservesGroupID() {
        let groupID = UUID()
        let original = Profile(name: "Muse", mode: .persistent, groupID: groupID)
        let copy = original.duplicated(name: "Muse 副本")
        XCTAssertEqual(copy.groupID, groupID)
        XCTAssertNotEqual(copy.id, original.id)
    }

    func testMutateAllPersistsOrderAndRollsBackOnValidationFailure() throws {
        let dir = try makeTempDir()
        let repo = ProfileRepository.profiles(in: dir)
        let a = Profile(name: "A", mode: .persistent)
        let b = Profile(name: "B", mode: .persistent)
        let c = Profile(name: "C", mode: .ephemeral)
        try repo.insert(a)
        try repo.insert(b)
        try repo.insert(c)

        try repo.mutateAll { records in
            records.reverse()
        }
        XCTAssertEqual(try repo.all().map(\.id), [c.id, b.id, a.id])

        // 校验失败时不应覆盖原有顺序与数据。
        XCTAssertThrowsError(try repo.mutateAll { records in
            records[0].name = "   "
        })
        XCTAssertEqual(try repo.all().map(\.name), ["C", "B", "A"])
    }
}
