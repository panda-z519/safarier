import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ProfileGroupingModelTests: XCTestCase {
    private func makeModel() throws -> (ManagerModel, SafarierWorkspace) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-group-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let workspace = SafarierWorkspace(root: dir)
        let model = ManagerModel(workspace: workspace)
        return (model, workspace)
    }

    func testCreateReorderAndDissolveGroupPreservesProfiles() throws {
        let (model, workspace) = try makeModel()
        let p1 = Profile(name: "Google", mode: .persistent)
        let p2 = Profile(name: "Muse", mode: .persistent)
        let p3 = Profile(name: "IP 检测", mode: .ephemeral)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        try workspace.profiles.insert(p3)
        model.reload()

        let gMain = try model.createGroup(name: "常用主力", color: .blue, assigningProfileID: p1.id)
        let gMuse = try model.createGroup(name: "Muse 账号", color: .purple, assigningProfileID: p2.id)
        XCTAssertEqual(model.profileGroups.map(\.id), [gMain.id, gMuse.id])
        XCTAssertEqual(model.profiles(inGroup: gMain.id).map(\.id), [p1.id])
        XCTAssertEqual(model.profiles(inGroup: gMuse.id).map(\.id), [p2.id])
        XCTAssertEqual(model.profiles(inGroup: nil).map(\.id), [p3.id])

        // 调整分组顺序：步进上移 + 自动方向拖拽到首位/末尾
        model.stepMoveGroup(gMuse.id, direction: -1)
        XCTAssertEqual(model.profileGroups.map(\.id), [gMuse.id, gMain.id])
        model.moveGroup(gMain.id, relativeTo: gMuse.id)
        XCTAssertEqual(model.profileGroups.map(\.id), [gMain.id, gMuse.id])
        model.moveGroup(gMain.id, relativeTo: gMuse.id)
        XCTAssertEqual(model.profileGroups.map(\.id), [gMuse.id, gMain.id])

        // 解散分组：环境安全保留并退回未分组
        model.dissolveGroup(gMain)
        XCTAssertEqual(model.profileGroups.map(\.id), [gMuse.id])
        XCTAssertEqual(model.profile(p1.id)?.groupID, nil)
        XCTAssertEqual(Set(model.profiles(inGroup: nil).map(\.id)), [p1.id, p3.id])
    }

    func testProfileReorderAndCrossGroupMove() throws {
        let (model, workspace) = try makeModel()
        let p1 = Profile(name: "A", mode: .persistent)
        let p2 = Profile(name: "B", mode: .persistent)
        let p3 = Profile(name: "C", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        try workspace.profiles.insert(p3)
        model.reload()

        let group = try model.createGroup(name: "主力", color: .green)
        model.moveProfile(p1.id, toGroup: group.id)
        model.moveProfile(p2.id, toGroup: group.id)
        XCTAssertEqual(model.profiles(inGroup: group.id).map(\.id), [p1.id, p2.id])

        // 同组上移
        model.stepMoveProfile(p2.id, direction: -1)
        XCTAssertEqual(model.profiles(inGroup: group.id).map(\.id), [p2.id, p1.id])

        // 跨组拖拽插入到指定环境之前
        model.moveProfile(p3.id, toGroup: group.id, relativeTo: p1.id, insertAfter: false)
        XCTAssertEqual(model.profiles(inGroup: group.id).map(\.id), [p2.id, p3.id, p1.id])
    }

    func testSwitchingGroupDoesNotClobberUnsavedEditorDraft() throws {
        let (model, workspace) = try makeModel()
        let p1 = Profile(name: "原名", mode: .persistent)
        try workspace.profiles.insert(p1)
        model.reload()

        let group = try model.createGroup(name: "工作", color: .blue)
        let editor = model.editor(for: p1)
        editor.values.name = "未保存的新名字"
        XCTAssertTrue(editor.hasChanges)

        // 侧边栏切换分组不应清空草稿
        model.moveProfile(p1.id, toGroup: group.id)
        XCTAssertEqual(editor.values.name, "未保存的新名字")
        XCTAssertEqual(editor.values.groupID, group.id)
        XCTAssertEqual(editor.original?.groupID, group.id)
        XCTAssertTrue(editor.hasChanges)
    }

    func testSidebarDragPayloadEncodingAndSafety() {
        let id = UUID()
        XCTAssertEqual(SidebarDragPayload.decode(SidebarDragPayload.encodeProfile(id)), .profile(id))
        XCTAssertEqual(SidebarDragPayload.decode(SidebarDragPayload.encodeGroup(id)), .group(id))
        XCTAssertNil(SidebarDragPayload.decode("普通拖入文本"))
        XCTAssertNil(SidebarDragPayload.decode("safarier-profile:not-a-uuid"))
    }
}
