import XCTest
@testable import ErmisChat

final class SharedAttachmentStorageTests: XCTestCase {
    func testAttachmentStorageUsesConfiguredAppGroupBaseURL() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-attachment-storage-\(UUID().uuidString)", isDirectory: true)
        let appGroupAttachments = root.appendingPathComponent("AppGroupLocalAttachments", isDirectory: true)
        let stagedDir = root.appendingPathComponent("SharedPendingAttachments", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stagedFile = stagedDir.appendingPathComponent("sample.pdf")
        let payload = Data("hello-e2ee-share".utf8)
        try payload.write(to: stagedFile)

        let storage = AttachmentStorage(baseURL: appGroupAttachments)
        let attachmentId = AttachmentId(cid: .init(type: .team, id: "r3-02"), messageId: "msg-1", index: 0)
        let storedURL = try storage.storeAttachmentPreservingOriginal(id: attachmentId, temporaryURL: stagedFile)

        XCTAssertTrue(storedURL.path.hasPrefix(appGroupAttachments.path))
        XCTAssertEqual(try Data(contentsOf: storedURL), payload)
        XCTAssertEqual(storage.sandboxedURL(for: attachmentId, temporaryURL: stagedFile), storedURL)
    }
}
