import UIKit
import XCTest
@testable import ErmisChatUI

final class ComposerKeyboardHandlerFocusTests: XCTestCase {
    @MainActor
    func testKeyboardHideNotificationDoesNotDismissAnActiveComposer() {
        let parent = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let composer = ComposerViewController()
        let field = composer.textView
        parent.view.addSubview(field)
        field.frame = CGRect(x: 20, y: 100, width: 240, height: 46)
        XCTAssertTrue(field.becomeFirstResponder())
        let handler = ComposerKeyboardHandler(composerParentVC: parent, composerBottomConstraint: nil, composerVC: composer)
        handler.keyboardDidHide(Notification(name: UIResponder.keyboardDidHideNotification))
        drainMainQueue()
        XCTAssertTrue(field.isFirstResponder, "A software-keyboard hide must not revoke input focus, including hardware-keyboard editing.")
    }

    @MainActor
    func testQueuedHideDoesNotRevokeFocusAcquiredBeforeCallback() {
        let parent = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let composer = ComposerViewController()
        let field = composer.textView
        parent.view.addSubview(field)
        field.frame = CGRect(x: 20, y: 100, width: 240, height: 46)
        let handler = ComposerKeyboardHandler(composerParentVC: parent, composerBottomConstraint: nil, composerVC: composer)
        handler.keyboardDidHide(Notification(name: UIResponder.keyboardDidHideNotification))
        XCTAssertTrue(field.becomeFirstResponder())
        drainMainQueue()
        XCTAssertTrue(field.isFirstResponder, "A stale hide callback must not dismiss the newly focused input.")
    }

    @MainActor
    func testResignedComposerStillClearsItsCustomInput() {
        let parent = UIViewController()
        let composer = ComposerViewController()
        let field = composer.textView
        field.inputView = UIView()
        XCTAssertFalse(field.isFirstResponder)
        let handler = ComposerKeyboardHandler(composerParentVC: parent, composerBottomConstraint: nil, composerVC: composer)
        handler.keyboardDidHide(Notification(name: UIResponder.keyboardDidHideNotification))
        drainMainQueue()
        XCTAssertNil(field.inputView)
    }

    func testBannedAndUnbannedSystemCopyUsesCorrectEnglishGrammar() throws {
        guard let enPath = Bundle.ermisChatUI.path(forResource: "en", ofType: "lproj"),
              let enBundle = Bundle(path: enPath) else {
            XCTFail("Missing en.lproj bundle in ErmisChatUI")
            return
        }
        let youBanned = enBundle.localizedString(forKey: "message.system.you-banned", value: nil, table: "Localizable")
        let memberBannedFmt = enBundle.localizedString(forKey: "message.system.member-banned", value: nil, table: "Localizable")
        let youUnbanned = enBundle.localizedString(forKey: "message.system.you-unbanned", value: nil, table: "Localizable")
        let memberUnbannedFmt = enBundle.localizedString(forKey: "message.system.member-unbanned", value: nil, table: "Localizable")

        XCTAssertEqual(youBanned, "You have been banned from interacting in this group by Group Admin")
        XCTAssertEqual(String(format: memberBannedFmt, "Alice"), "Alice has been banned from interacting in this group by Group Admin")
        XCTAssertEqual(youUnbanned, "You have been unbanned and can now interact in this group")
        XCTAssertEqual(String(format: memberUnbannedFmt, "Alice"), "Alice has been unbanned and can now interact in this group")
    }

    @MainActor
    private func drainMainQueue() {
        let completed = expectation(description: "Queued keyboard callback executed")
        DispatchQueue.main.async { completed.fulfill() }
        wait(for: [completed], timeout: 2)
    }
}
