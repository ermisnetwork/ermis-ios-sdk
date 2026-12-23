//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared

/// The middleware listens for `UserUpdatedEvent` and `UserProfileUpdatedEvent` and updates the database accordingly.
struct UserUpdateMiddleware: EventMiddleware {
    func handle(event: Event, session: DatabaseSession) -> Event? {
        if let userUpdatedEvent = event as? UserUpdatedEventDTO {
            do {
                try session.saveUser(payload: userUpdatedEvent.user, projectId: userUpdatedEvent.payload.getProjectId())
            } catch {
                log.error("Failed to update user in the database, error: \(error)")
            }
            return event
        }

        if let profileEvent = event as? UserProfileUpdatedEventDTO {
            let resolvedProjectId = profileEvent.projectId.isEmpty
                ? (session.currentUser?.users.first?.projectId ?? "")
                : profileEvent.projectId
            let snapshot = UserProfileSnapshotPayload(
                name: profileEvent.name,
                avatar: profileEvent.avatar,
                v: profileEvent.version
            )
            let updated = session.mergeProfileSnapshots(
                [profileEvent.userId: snapshot],
                projectId: resolvedProjectId,
                cache: nil
            )
            if !updated.isEmpty {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisUserProfilesDidUpdate, object: nil)
                }
            }
            return event
        }

        return event
    }
}
