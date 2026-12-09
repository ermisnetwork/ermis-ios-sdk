//
// Copyright 2025 Ermis Inc.
//

import Foundation

public struct ChannelAttachmentListPayload: Decodable {
    public let attachments: [ChannelAttachmentPayload]
}

public struct ChannelAttachmentPayload: Decodable {
    public let id: String
    public let attachmentType: ChannelAttachmentType
    public let userId: String
    public let cid: ChannelId
    public let url: String?
    public let thumbUrl: String?
    public let fileName: String
    public let contentType: String
    public let contentLength: Int
    public let contentDiposition: String
    public let messageId: String
    public let createAt: Date?
    public let updatedAt: Date?
    public let fileType: AttachmentFileType
    public var user: ChatUser?

    public var isMedia: Bool {
        switch fileType {
        case .mov, .avi, .wmv, .webm:
            return true
        case .jpeg, .png, .gif, .bmp, .webp:
            return true
        default:
            return false
        }
    }

    public var isImage: Bool {
        switch fileType {
        case .jpeg, .png, .gif, .bmp, .webp, .heic:
            return true
        default:
            return false
        }
    }

    public var isVideo: Bool {
        switch fileType {
            // We can not open .avi, show view it as a file
        case .mov, .wmv, .webm:
            return true
        default:
            return false
        }
    }

    public var isGif: Bool {
        switch fileType {
        case .gif:
            return true
        default:
            return false
        }
    }

    public var isFile: Bool {
        // Can not play .avi, show view it as a file.
        switch fileType {
        case .generic, .doc, .docx, .pdf, .ppt, .pptx, .tar, .xls, .zip, .x7z, .xz, .ods, .odt, .xlsx, .avi:
            return true
        default:
            return false
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case attachmentType = "attachment_type"
        case userId = "user_id"
        case cid
        case url
        case thumbUrl = "thumb_url"
        case fileName = "file_name"
        case contentType = "content_type"
        case contentLength = "content_length"
        case contentDiposition = "content_disposition"
        case messageId = "message_id"
        case createAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        attachmentType: ChannelAttachmentType,
        userId: String,
        cid: ChannelId,
        url: String?,
        thumbUrl: String? = nil,
        fileName: String,
        contentType: String = "",
        contentLength: Int = 0,
        contentDiposition: String = "",
        messageId: String,
        createAt: Date?,
        updatedAt: Date? = nil,
        user: ChatUser? = nil
    ) {
        self.id = id
        self.attachmentType = attachmentType
        self.userId = userId
        self.cid = cid
        self.url = url
        self.thumbUrl = thumbUrl
        self.fileName = fileName
        self.contentType = contentType
        self.contentLength = contentLength
        self.contentDiposition = contentDiposition
        self.messageId = messageId
        self.createAt = createAt
        self.updatedAt = updatedAt ?? createAt
        self.fileType = AttachmentFileType(mimeType: contentType)
        self.user = user
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.attachmentType = try container.decodeIfPresent(ChannelAttachmentType.self, forKey: .attachmentType) ?? .file
        self.userId = try container.decode(String.self, forKey: .userId)
        self.cid = try container.decode(ChannelId.self, forKey: .cid)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.thumbUrl = try container.decodeIfPresent(String.self, forKey: .thumbUrl)
        self.fileName = try container.decodeIfPresent(String.self, forKey: .fileName) ?? ""
        self.contentType = try container.decodeIfPresent(String.self, forKey: .contentType) ?? ""
        self.contentLength = try container.decodeIfPresent(Int.self, forKey: .contentLength) ?? 0
        self.contentDiposition = try container.decodeIfPresent(String.self, forKey: .contentDiposition) ?? ""
        self.messageId = try container.decodeIfPresent(String.self, forKey: .messageId) ?? ""
        self.createAt = try container.decodeIfPresent(Date.self, forKey: .createAt)
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        self.fileType = AttachmentFileType(mimeType: contentType)
    }
}

/// Extracts and merges Channel Info `Links` items across Standard, E2EE, and hybrid channels.
enum ChannelLinkAttachmentExtractor {
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?)]}>")

    static func cleanedLinkURLString(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.unicodeScalars.last, trailingPunctuation.contains(last) {
            value.unicodeScalars.removeLast()
        }
        guard !value.isEmpty else { return nil }
        guard let url = URL(string: value)?.enrichedURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url.absoluteString
    }

    static func normalizedDedupeKey(messageId: String, urlString: String) -> String {
        let cleaned = cleanedLinkURLString(urlString) ?? urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: cleaned) else {
            return "\(messageId)::\(cleaned.lowercased())"
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.path == "/" {
            components.path = ""
        }
        let normalized = components.string ?? cleaned
        return "\(messageId)::\(normalized)"
    }

    static func displayTitle(explicitTitle: String?, urlString: String) -> String {
        if let explicit = explicitTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let host = URL(string: urlString)?.host, !host.isEmpty {
            return host
        }
        return urlString
    }

    static func extractFromMessage(
        messageId: String,
        cid: ChannelId,
        userId: String,
        user: ChatUser?,
        createdAt: Date?,
        updatedAt: Date?,
        text: String,
        linkAttachments: [MessageLinkAttachment],
        detector: TextLinkDetector = TextLinkDetector()
    ) -> [ChannelAttachmentPayload] {
        var items: [ChannelAttachmentPayload] = []
        var seenKeys = Set<String>()
        var linkIndex = 0

        func appendLink(rawURL: String, title: String?, thumbURL: String?) {
            guard let cleaned = cleanedLinkURLString(rawURL) else { return }
            let key = normalizedDedupeKey(messageId: messageId, urlString: cleaned)
            guard seenKeys.insert(key).inserted else { return }
            let normalizedThumb = thumbURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            items.append(
                ChannelAttachmentPayload(
                    id: "\(messageId):link:\(linkIndex)",
                    attachmentType: .linkPreview,
                    userId: userId,
                    cid: cid,
                    url: cleaned,
                    thumbUrl: (normalizedThumb?.isEmpty == false) ? normalizedThumb : nil,
                    fileName: displayTitle(explicitTitle: title, urlString: cleaned),
                    contentType: "link",
                    contentLength: 0,
                    contentDiposition: "",
                    messageId: messageId,
                    createAt: createdAt,
                    updatedAt: updatedAt ?? createdAt,
                    user: user
                )
            )
            linkIndex += 1
        }

        for attachment in linkAttachments {
            let payload = attachment.payload
            let raw = payload.titleLink?.absoluteString ?? payload.originalURL.absoluteString
            let thumb = payload.previewURL?.absoluteString ?? payload.assetURL?.absoluteString
            appendLink(rawURL: raw, title: payload.title, thumbURL: thumb)
        }

        if !text.isEmpty {
            for detected in detector.links(in: text) {
                let raw = detected.originalText.contains("://")
                    ? detected.originalText
                    : detected.url.absoluteString
                appendLink(rawURL: raw, title: nil, thumbURL: nil)
            }
        }

        return items
    }

    static func mergeAndSort(
        serverItems: [ChannelAttachmentPayload],
        localItems: [ChannelAttachmentPayload]
    ) -> [ChannelAttachmentPayload] {
        var mergedByKey: [String: ChannelAttachmentPayload] = [:]

        func richnessScore(_ item: ChannelAttachmentPayload) -> Int {
            var score = 0
            if let thumb = item.thumbUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !thumb.isEmpty {
                score += 2
            }
            let title = item.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = item.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let host = URL(string: url)?.host ?? ""
            if !title.isEmpty && title != url && title != host {
                score += 1
            }
            return score
        }

        for item in serverItems + localItems {
            guard let url = item.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let key = normalizedDedupeKey(messageId: item.messageId, urlString: url)
            if let existing = mergedByKey[key] {
                if richnessScore(item) > richnessScore(existing) {
                    mergedByKey[key] = item
                }
            } else {
                mergedByKey[key] = item
            }
        }

        let referenceNow = Date()
        return mergedByKey.values.sorted { lhs, rhs in
            let lDate = lhs.createAt ?? referenceNow
            let rDate = rhs.createAt ?? referenceNow
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.id < rhs.id
        }
    }
}
