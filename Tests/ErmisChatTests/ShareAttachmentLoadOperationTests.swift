//
// Copyright 2026 Ermis Inc.
//

import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ErmisChat
@testable import ErmisChatUI

#if canImport(UIKit)
import UIKit

final class ShareAttachmentLoadOperationTests: XCTestCase {
    private var stagingRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-load-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let stagingRoot {
            try? FileManager.default.removeItem(at: stagingRoot)
        }
        try super.tearDownWithError()
    }

    private func makeTestImage(width: Int = 32, height: Int = 20, alpha: Bool = false) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = !alpha
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { context in
            if alpha {
                UIColor.clear.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                UIColor.systemBlue.withAlphaComponent(0.75).setFill()
                context.fill(CGRect(x: 4, y: 4, width: width - 8, height: height - 8))
            } else {
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
    }

    private func runOperation(provider: NSItemProvider) throws -> (String?, AnyAttachmentPayload?) {
        let queue = OperationQueue()
        let expectation = expectation(description: "AttachmentLoadOperation completed")
        var outcome: Result<(String?, AnyAttachmentPayload?), Error>?
        let op = AttachmentLoadOperation(provider: provider, stagingDirectory: stagingRoot) { result in
            outcome = result
            expectation.fulfill()
        }
        queue.addOperation(op)
        wait(for: [expectation], timeout: 10)
        return try XCTUnwrap(outcome).get()
    }

    private func decodeImagePayload(_ attachment: AnyAttachmentPayload) throws -> ImageAttachmentPayload {
        let data = try JSONEncoder.ermis.encode(attachment.payload.asAnyEncodable)
        return try JSONDecoder.ermis.decode(ImageAttachmentPayload.self, from: data)
    }

    /// IOS-018 exact reproduction:
    /// Third-party iOS apps frequently pass an in-memory `UIImage` under `UTType.image`.
    /// Foundation's `loadFileRepresentation(forTypeIdentifier: "public.image")` writes an
    /// `NSKeyedArchiver` binary plist (`bplist00`) named `image` (no extension), causing E2EE
    /// preview generation and UIKit decoding to fail silently after 100% upload/download.
    func testUIImageItemProviderDoesNotStageBplistAndProducesDecodableImageAndE2eePreview() throws {
        let image = makeTestImage(width: 32, height: 20)
        let provider = NSItemProvider(item: image, typeIdentifier: UTType.image.identifier)

        let (text, maybeAttachment) = try runOperation(provider: provider)
        XCTAssertNil(text)
        let attachment = try XCTUnwrap(maybeAttachment)
        XCTAssertEqual(attachment.type, .image)

        let stagedURL = try XCTUnwrap(attachment.localFileURL)
        let bytes = try Data(contentsOf: stagedURL)
        XCTAssertFalse(bytes.starts(with: Data("bplist00".utf8)), "Must never stage NSKeyedArchiver bplist00 as an image")
        XCTAssertTrue(["jpg", "jpeg", "png"].contains(stagedURL.pathExtension.lowercased()), "Unexpected extension: \(stagedURL.pathExtension)")

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(stagedURL as CFURL, nil))
        XCTAssertGreaterThan(CGImageSourceGetCount(source), 0)
        let cgType = try XCTUnwrap(CGImageSourceGetType(source) as String?)
        XCTAssertTrue([UTType.jpeg.identifier, UTType.png.identifier].contains(cgType), "Unexpected image UTI: \(cgType)")
        XCTAssertNotNil(UIImage(contentsOfFile: stagedURL.path))

        let previewData = E2eeAttachmentPreparationCoordinator.makePreview(
            at: stagedURL,
            isVideo: false,
            duration: nil
        )
        XCTAssertNotNil(previewData, "E2EE image preview must succeed so timeline renders immediately")

        let payload = try decodeImagePayload(attachment)
        XCTAssertEqual(payload.originalWidth, 32)
        XCTAssertEqual(payload.originalHeight, 20)
        XCTAssertTrue(["image/jpeg", "image/png"].contains(payload.file.mimeType ?? ""))
    }

    func testUIImageObjectProviderStagesWebFriendlyImageNotTiff() throws {
        let image = makeTestImage(width: 24, height: 18)
        let provider = NSItemProvider(object: image)

        let (_, maybeAttachment) = try runOperation(provider: provider)
        let attachment = try XCTUnwrap(maybeAttachment)
        XCTAssertEqual(attachment.type, .image)

        let stagedURL = try XCTUnwrap(attachment.localFileURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(stagedURL as CFURL, nil))
        let cgType = try XCTUnwrap(CGImageSourceGetType(source) as String?)
        XCTAssertNotEqual(cgType, UTType.tiff.identifier, "TIFF bytes break cross-platform display")
        XCTAssertTrue([UTType.jpeg.identifier, UTType.png.identifier].contains(cgType))
        XCTAssertTrue(["jpg", "jpeg", "png"].contains(stagedURL.pathExtension.lowercased()))
        XCTAssertNotNil(UIImage(contentsOfFile: stagedURL.path))
    }

    func testExtensionlessImageFileProviderNormalizesExtensionMimeAndResolution() throws {
        let sourceDir = stagingRoot.appendingPathComponent("external-source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let rawFile = sourceDir.appendingPathComponent("CFNetworkDownload_9911")
        let pngBytes = try XCTUnwrap(makeTestImage(width: 40, height: 28, alpha: true).pngData())
        try pngBytes.write(to: rawFile)

        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(rawFile, false, nil)
            return nil
        }

        let (_, maybeAttachment) = try runOperation(provider: provider)
        let attachment = try XCTUnwrap(maybeAttachment)
        XCTAssertEqual(attachment.type, .image)

        let stagedURL = try XCTUnwrap(attachment.localFileURL)
        XCTAssertEqual(stagedURL.pathExtension.lowercased(), "png")
        let payload = try decodeImagePayload(attachment)
        XCTAssertEqual(payload.file.mimeType, "image/png")
        XCTAssertEqual(payload.originalWidth, 40)
        XCTAssertEqual(payload.originalHeight, 28)
        XCTAssertNotNil(E2eeAttachmentPreparationCoordinator.makePreview(at: stagedURL, isVideo: false, duration: nil))
    }

    func testSymlinkImageFileCopiesActualBytesIntoSharedContainer() throws {
        let externalDir = stagingRoot.appendingPathComponent("other-app-sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let realTarget = externalDir.appendingPathComponent("shared_photo.jpg")
        let jpegBytes = try XCTUnwrap(makeTestImage(width: 22, height: 16).jpegData(compressionQuality: 0.9))
        try jpegBytes.write(to: realTarget)

        let symlinkURL = externalDir.appendingPathComponent("link_photo.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realTarget)

        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(symlinkURL, false, nil)
            return nil
        }

        let (_, maybeAttachment) = try runOperation(provider: provider)
        let attachment = try XCTUnwrap(maybeAttachment)
        let stagedURL = try XCTUnwrap(attachment.localFileURL)

        // Simulate source app sandbox cleanup/revocation after Share Extension exits.
        try FileManager.default.removeItem(at: realTarget)
        try FileManager.default.removeItem(at: symlinkURL)

        let values = try stagedURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        XCTAssertNotEqual(values.isSymbolicLink, true)
        XCTAssertNotNil(UIImage(contentsOfFile: stagedURL.path))
    }

    func testTiffImageFileTranscodesToJpegForCrossPlatformDisplay() throws {
        let sourceDir = stagingRoot.appendingPathComponent("tiff-source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let tiffFile = sourceDir.appendingPathComponent("weird_share.tiff")

        let cgImage = try XCTUnwrap(makeTestImage(width: 30, height: 18).cgImage)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            tiffFile as CFURL,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.tiff.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(tiffFile, false, nil)
            return nil
        }

        let (_, maybeAttachment) = try runOperation(provider: provider)
        let attachment = try XCTUnwrap(maybeAttachment)
        let stagedURL = try XCTUnwrap(attachment.localFileURL)
        XCTAssertEqual(stagedURL.pathExtension.lowercased(), "jpg")

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(stagedURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let payload = try decodeImagePayload(attachment)
        XCTAssertEqual(payload.file.mimeType, "image/jpeg")
        XCTAssertEqual(payload.originalWidth, 30)
        XCTAssertEqual(payload.originalHeight, 18)
    }

    func testRemoteImageURLFallbackDoesNotFailWithFileCopyError() throws {
        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/shared-photo.jpg"))
        let provider = NSItemProvider()
        provider.registerItem(forTypeIdentifier: UTType.image.identifier) { completion, _, _ in
            completion?(remoteURL as NSURL, nil)
        }

        let (text, attachment) = try runOperation(provider: provider)
        XCTAssertNil(attachment)
        XCTAssertEqual(text, remoteURL.absoluteString)
    }

    func testAttachmentStorageSandboxedURLOmitsTrailingDotWhenExtensionEmpty() throws {
        let baseDir = stagingRoot.appendingPathComponent("LocalAttachments", isDirectory: true)
        let storage = AttachmentStorage(baseURL: baseDir)
        let attachmentId = AttachmentId(cid: .init(type: .team, id: "ios-018"), messageId: "msg-1", index: 0)
        let noExtURL = stagingRoot.appendingPathComponent("extensionless_file")

        let sandboxed = storage.sandboxedURL(for: attachmentId, temporaryURL: noExtURL)
        XCTAssertFalse(sandboxed.lastPathComponent.hasSuffix("."), "Must not produce trailing dot: \(sandboxed.lastPathComponent)")
        XCTAssertEqual(sandboxed.lastPathComponent, "team:ios-018-msg-1-0")
    }

    func testArchivedUIImageDataFallbackUnarchivesAndStagesDecodableImage() throws {
        let image = makeTestImage(width: 26, height: 14)
        let archivedData = try NSKeyedArchiver.archivedData(withRootObject: image, requiringSecureCoding: true)
        XCTAssertTrue(archivedData.starts(with: Data("bplist00".utf8)))

        let provider = NSItemProvider()
        provider.registerItem(forTypeIdentifier: UTType.image.identifier) { completion, _, _ in
            completion?(archivedData as NSData, nil)
        }

        let (_, maybeAttachment) = try runOperation(provider: provider)
        let attachment = try XCTUnwrap(maybeAttachment)
        let stagedURL = try XCTUnwrap(attachment.localFileURL)
        let bytes = try Data(contentsOf: stagedURL)
        XCTAssertFalse(bytes.starts(with: Data("bplist00".utf8)))
        XCTAssertNotNil(UIImage(contentsOfFile: stagedURL.path))
        XCTAssertNotNil(E2eeAttachmentPreparationCoordinator.makePreview(at: stagedURL, isVideo: false, duration: nil))
    }

    func testOriginalDownloadPreferredExtensionMapsWebpGifAndBmp() {
        func makeAsset(mime: String) -> E2eeAttachmentManifestAssetV1 {
            E2eeAttachmentManifestAssetV1(
                assetId: UUID().uuidString.lowercased(),
                kind: .original,
                cipherSize: 128,
                cipherSha256: String(repeating: "a", count: 64),
                frameSize: 65536,
                contentKey: Data(repeating: 1, count: 32).base64EncodedString(),
                noncePrefix: Data(repeating: 2, count: 12).base64EncodedString(),
                plaintextSize: 100,
                plaintextSha256: String(repeating: "b", count: 64),
                display: ["name": .string("image"), "mime_type": .string(mime)]
            )
        }

        XCTAssertEqual(E2eeAttachmentOriginalDownloadCoordinator.preferredExtension(for: makeAsset(mime: "image/webp")), "webp")
        XCTAssertEqual(E2eeAttachmentOriginalDownloadCoordinator.preferredExtension(for: makeAsset(mime: "image/gif")), "gif")
        XCTAssertEqual(E2eeAttachmentOriginalDownloadCoordinator.preferredExtension(for: makeAsset(mime: "image/bmp")), "bmp")
    }
}
#endif
