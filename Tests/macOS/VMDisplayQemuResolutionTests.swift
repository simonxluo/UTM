// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import UTM

@MainActor
final class VMDisplayQemuResolutionTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 884)
    private let toolbar = CGSize(width: 0, height: 40)

    func testFullHDGuestFitsWithToolbar() {
        let proposed = CGRect(x: 63, y: -236, width: 1920, height: 1120)
        let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: screen, decorationSize: toolbar)
        XCTAssertTrue(screen.contains(frame))
        XCTAssertEqual(frame.height, screen.height)
        XCTAssertEqual(frame.width, 844 * 16.0 / 9.0, accuracy: 1)
        XCTAssertEqual(frame.maxX, screen.maxX)
    }

    func testWideGuestFitsOnLeftScreen() {
        let left = CGRect(x: -1440, y: 30, width: 1440, height: 900)
        let proposed = CGRect(x: -1500, y: -100, width: 2560, height: 1120)
        let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: left, decorationSize: toolbar)
        XCTAssertTrue(left.contains(frame))
        XCTAssertEqual(frame.width, left.width)
        XCTAssertEqual(frame.height - toolbar.height, 1440 * 1080.0 / 2560.0, accuracy: 1)
        XCTAssertEqual(frame.maxY, left.maxY)
    }

    func testOnlyHeightExceedsVisibleArea() {
        let proposed = CGRect(x: 70, y: -356, width: 900, height: 1240)
        let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: screen, decorationSize: toolbar)
        XCTAssertEqual(frame, CGRect(x: 70, y: 0, width: 633, height: 884))
    }

    func testOnlyWidthExceedsVisibleArea() {
        let proposed = CGRect(x: 0, y: 50, width: 1920, height: 760)
        let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: screen, decorationSize: toolbar)
        XCTAssertEqual(frame, CGRect(x: 0, y: 203, width: 1512, height: 607))
    }

    func testWindowThatFitsStaysAtItsRequestedSize() {
        let proposed = CGRect(x: 80, y: 220, width: 960, height: 580)
        let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: screen, decorationSize: toolbar)
        XCTAssertEqual(frame, proposed)
    }

    func testUnavailableScreenKeepsProposedFrame() {
        let proposed = CGRect(x: 10, y: 20, width: 1920, height: 1120)
        for visible: CGRect? in [nil, .zero, CGRect(x: 0, y: 0, width: 1512, height: toolbar.height)] {
            let frame = VMDisplayQemuMetalWindowController.dynamicWindowFrame(proposed, visibleFrame: visible, decorationSize: toolbar)
            XCTAssertEqual(frame, proposed)
        }
    }

    func testFixedRetinaMinimumUsesPointsBeforeFittingToScreen() {
        let guest = CGSize(width: 1920, height: 1080)
        let available = CGSize(width: 1512, height: 844)
        let size = VMDisplayQemuMetalWindowController.minimumContentSize(for: guest, dynamic: false, pixelsPerPoint: 2, limit: available)
        XCTAssertEqual(size, CGSize(width: 960, height: 540))
        let small = CGSize(width: 800, height: 480)
        let fitted = VMDisplayQemuMetalWindowController.minimumContentSize(for: guest, dynamic: false, pixelsPerPoint: 2, limit: small)
        XCTAssertEqual(fitted, CGSize(width: 800, height: 450))
    }

    func testDynamicMinimumIsInGuestPixels() {
        let guest = CGSize(width: 1920, height: 1080)
        let standard = VMDisplayQemuMetalWindowController.minimumContentSize(for: guest, dynamic: true, pixelsPerPoint: 1, limit: nil)
        let retina = VMDisplayQemuMetalWindowController.minimumContentSize(for: guest, dynamic: true, pixelsPerPoint: 2, limit: nil)
        XCTAssertEqual(standard, CGSize(width: 800, height: 600))
        XCTAssertEqual(retina, CGSize(width: 400, height: 300))
        let limit = CGSize(width: 360, height: 700)
        let fitted = VMDisplayQemuMetalWindowController.minimumContentSize(for: guest, dynamic: true, pixelsPerPoint: 2, limit: limit)
        XCTAssertEqual(fitted, CGSize(width: 360, height: 300))
    }

    func testLetterboxedRetinaPointerUsesGuestCoordinates() {
        func guestPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            VMDisplayQemuMetalWindowController.guestPosition(for: CGPoint(x: x, y: y),
                                                            viewSize: CGSize(width: 1512, height: 945),
                                                            drawableSize: CGSize(width: 3024, height: 1890),
                                                            displaySize: CGSize(width: 1920, height: 1080),
                                                            viewportScale: 1.575, viewportOrigin: .zero)
        }
        XCTAssertEqual(guestPoint(756, 472.5), CGPoint(x: 960, y: 540))
        XCTAssertEqual(guestPoint(0, 945), .zero)
        XCTAssertEqual(guestPoint(1512, 0), CGPoint(x: 1919, y: 1079))
    }

    func testPillarboxedPointerAndViewportOffset() {
        let size = CGSize(width: 1200, height: 600)
        let point = VMDisplayQemuMetalWindowController.guestPosition(for: CGPoint(x: 650, y: 265),
                                                                    viewSize: size, drawableSize: size,
                                                                    displaySize: CGSize(width: 800, height: 600),
                                                                    viewportScale: 1, viewportOrigin: CGPoint(x: 50, y: 35))
        XCTAssertEqual(point, CGPoint(x: 400, y: 300))
    }

    func testPointerIgnoresUninitializedViewport() {
        let size = CGSize(width: 800, height: 600)
        let point = VMDisplayQemuMetalWindowController.guestPosition(for: .zero, viewSize: size, drawableSize: size,
                                                                    displaySize: size, viewportScale: 0, viewportOrigin: .zero)
        XCTAssertNil(point)
    }

    func testFillFitsLockedGuestUntilModeChange() throws {
        let content = CGSize(width: 1512, height: 844)
        let locked = CGSize(width: 1440, height: 900)
        let scale = try XCTUnwrap(VMDisplayQemuMetalWindowController.fittedScale(for: locked, contentSize: content, backingScale: 2))
        XCTAssertEqual(scale * locked.height, 1688, accuracy: 0.001)
        XCTAssertLessThan(scale * locked.width, 3024)
        let target = try XCTUnwrap(VMDisplayQemuMetalWindowController.requestedGuestSize(for: content, pixelsPerPoint: 2, current: locked))
        XCTAssertEqual(target, CGSize(width: 3024, height: 1688))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.fittedScale(for: target, contentSize: content, backingScale: 2), 1)
    }

    func testPendingResizeFitsWideGuestAndKeepsPointerAligned() throws {
        let content = CGSize(width: 960, height: 650)
        let guest = CGSize(width: 2560, height: 1080)
        let scale = try XCTUnwrap(VMDisplayQemuMetalWindowController.fittedScale(for: guest, contentSize: content, backingScale: 2))
        XCTAssertEqual(scale, 0.75)
        let point = VMDisplayQemuMetalWindowController.guestPosition(for: CGPoint(x: 480, y: 325), viewSize: content,
                                                                     drawableSize: CGSize(width: 1920, height: 1300),
                                                                     displaySize: guest, viewportScale: scale, viewportOrigin: .zero)
        XCTAssertEqual(point, CGPoint(x: 1280, y: 540))
    }

    func testEmptyResizeDoesNotSetAnInvalidScale() {
        let valid = CGSize(width: 1024, height: 768)
        for invalid in [CGSize.zero, CGSize(width: 0, height: 600), CGSize(width: 800, height: -1)] {
            XCTAssertNil(VMDisplayQemuMetalWindowController.fittedScale(for: invalid, contentSize: valid, backingScale: 1))
            XCTAssertNil(VMDisplayQemuMetalWindowController.fittedScale(for: valid, contentSize: invalid, backingScale: 1))
        }
        XCTAssertNil(VMDisplayQemuMetalWindowController.fittedScale(for: valid, contentSize: valid, backingScale: 0))
    }

    func testWindowAlreadyMatchesGuest() {
        let size = CGSize(width: 1512, height: 844)
        XCTAssertNil(VMDisplayQemuMetalWindowController.requestedGuestSize(for: size, pixelsPerPoint: 1, current: size))
        let retina = CGSize(width: 3024, height: 1688)
        XCTAssertNil(VMDisplayQemuMetalWindowController.requestedGuestSize(for: size, pixelsPerPoint: 2, current: retina))
    }

    func testFullScreenReconnectUsesCurrentViewInsteadOfSavedWindow() {
        var saved = UTMRegistryEntry.Resolution()
        saved.size = CGSize(width: 1440, height: 900)
        for wasFullScreen in [false, true] {
            saved.isFullscreen = wasFullScreen
            XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: true), .fitWindow)
        }
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(nil, isFullScreen: true), .fitWindow)
    }

    func testWindowedRestoreHonorsLastWindowOrReentersFullScreen() {
        var saved = UTMRegistryEntry.Resolution()
        XCTAssertNil(VMDisplayQemuMetalWindowController.resolutionToRestore(nil, isFullScreen: false))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false), .fitWindow)
        saved.size = CGSize(width: 1920, height: 1200)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false), .useSavedSize(saved.size))
        saved.isFullscreen = true
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false), .enterFullScreen)
    }

    func testExitingFullScreenWhileSpiceIsDisconnectedSurvivesReconnect() throws {
        var saved = UTMRegistryEntry.Resolution()
        saved.size = CGSize(width: 1920, height: 1200)
        saved.isFullscreen = true
        let windowed = try XCTUnwrap(VMDisplayQemuMetalWindowController.resolutionAfterFullScreenChange(
            saved, isFullScreen: false, dynamic: false))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(windowed, isFullScreen: false), .useSavedSize(saved.size))
        XCTAssertEqual(windowed.size, saved.size)
    }

    func testNoResolutionIsInventedBeforeFirstSpiceConnection() {
        XCTAssertNil(VMDisplayQemuMetalWindowController.resolutionAfterFullScreenChange(nil, isFullScreen: true, dynamic: false))
        let saved = VMDisplayQemuMetalWindowController.resolutionAfterFullScreenChange(nil, isFullScreen: true, dynamic: true)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false), .enterFullScreen)
    }

    func testFullScreenUsesViewSizeWhileLockedImageStaysLetterboxed() throws {
        let view = CGSize(width: 1512, height: 949)
        let locked = CGSize(width: 1440, height: 900)
        let fitted = try XCTUnwrap(VMDisplayQemuMetalWindowController.fittedScale(for: locked, contentSize: view, backingScale: 2))
        XCTAssertEqual(fitted * locked.height, 1890, accuracy: 0.001)
        let full = try XCTUnwrap(VMDisplayQemuMetalWindowController.requestedGuestSize(for: view, pixelsPerPoint: 2, current: locked))
        XCTAssertEqual(full, CGSize(width: 3024, height: 1898))
        XCTAssertNil(VMDisplayQemuMetalWindowController.requestedGuestSize(for: view, pixelsPerPoint: 2, current: full))
        let window = CGSize(width: 960, height: 600)
        let restored = VMDisplayQemuMetalWindowController.requestedGuestSize(for: window, pixelsPerPoint: 2, current: full)
        XCTAssertEqual(restored, CGSize(width: 1920, height: 1200))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.requestedGuestSize(for: view, pixelsPerPoint: 1, current: locked), view)
    }

    func testFullScreenRetryRequiresUnchangedGuestAndTarget() throws {
        let view = CGSize(width: 1512, height: 949)
        let locked = CGSize(width: 1440, height: 900)
        let manual = CGSize(width: 1920, height: 1200)
        let request = try XCTUnwrap(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: locked))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: locked), request)
        XCTAssertNil(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: request.target))
        XCTAssertNotEqual(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: manual), request)
        XCTAssertNotEqual(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 1, current: locked), request)
        let window = CGSize(width: 960, height: 600)
        XCTAssertNotEqual(VMDisplayQemuMetalWindowController.guestResize(for: window, pixelsPerPoint: 2, current: locked), request)
    }

    func testFinalSizeUsesBackingPixels() {
        let content = CGSize(width: 960, height: 540.5)
        let target = VMDisplayQemuMetalWindowController.requestedGuestSize(for: content, pixelsPerPoint: 2, current: .zero)
        XCTAssertEqual(target, CGSize(width: 1920, height: 1081))
    }

    func testEmptyContentDoesNotRequestGuestMode() {
        let current = CGSize(width: 1512, height: 844)
        for size in [CGSize.zero, CGSize(width: 0, height: 844), CGSize(width: 1512, height: -1)] {
            XCTAssertNil(VMDisplayQemuMetalWindowController.requestedGuestSize(for: size, pixelsPerPoint: 2, current: current))
        }
    }
}
