// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import UTM

@MainActor
final class VMDisplayQemuResolutionTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 884)
    private let toolbar = CGSize(width: 0, height: 40)

    func testHostCursorSettingRoundTripsWithoutChangingOldMachines() throws {
        var display = UTMQemuConfigurationDisplay()
        for enabled in [false, true, false] {
            display.usesHostCursor = enabled
            let data = try PropertyListEncoder().encode(display)
            let fields = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(fields["HostCursor"] as? Bool, enabled ? true : nil)
            XCTAssertEqual(try PropertyListDecoder().decode(UTMQemuConfigurationDisplay.self, from: data).usesHostCursor, enabled)
        }
    }

    #if UTM_SPICE_HOST_CURSOR
    func testHostCursorScalesImageAndHotspotTogether() throws {
        let image = NSImage(size: NSSize(width: 32, height: 24))
        let source = NSCursor(image: image, hotSpot: NSPoint(x: 12, y: 6))
        XCTAssertTrue(VMMetalView.scaledCursor(source, scale: 1) === source)
        XCTAssertNil(VMMetalView.scaledCursor(source, scale: 0))
        XCTAssertNil(VMMetalView.scaledCursor(source, scale: .infinity))
        XCTAssertNil(VMMetalView.scaledCursor(source, scale: 20))
        let result = try XCTUnwrap(VMMetalView.scaledCursor(source, scale: 0.75))
        XCTAssertEqual(result.image.size, NSSize(width: 24, height: 18))
        XCTAssertEqual(result.hotSpot, NSPoint(x: 9, y: 4.5))
        XCTAssertEqual(source.image.size, NSSize(width: 32, height: 24))
        XCTAssertEqual(source.hotSpot, NSPoint(x: 12, y: 6))
    }
    #endif

    func testScreenChangeReplacesStaleMetalFrameRate() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer {
            window.delegate = nil
            window.close()
        }
        let controller = VMDisplayQemuMetalWindowController(window: window)
        let view = VMMetalView(frame: .zero, device: nil)
        controller.metalView = view
        let maximum = (window.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 0
        guard maximum > 0 else { throw XCTSkip("No display refresh rate available") }
        let limit = UserDefaults.standard.integer(forKey: "QEMURendererFPSLimit")
        let expected = limit > 0 ? min(maximum, limit) : maximum
        view.preferredFramesPerSecond = expected == 60 ? 30 : 60
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        XCTAssertEqual(view.preferredFramesPerSecond, expected)
    }

    func testMetalFrameRateFollowsScreenAndRespectsLimit() {
        let screens = [60, 120, 60]
        XCTAssertEqual(screens.map { VMDisplayQemuMetalWindowController.preferredFrameRate(screenMaximum: $0, limit: 0) },
                       [60, 120, 60])
        XCTAssertEqual(screens.map { VMDisplayQemuMetalWindowController.preferredFrameRate(screenMaximum: $0, limit: 90) },
                       [60, 90, 60])
        XCTAssertEqual(VMDisplayQemuMetalWindowController.preferredFrameRate(screenMaximum: 0, limit: 45), 45)
        XCTAssertNil(VMDisplayQemuMetalWindowController.preferredFrameRate(screenMaximum: 0, limit: 0))
    }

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
                                                            viewportScale: 1.575, viewportOrigin: .zero)?.point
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
        XCTAssertEqual(point?.point, CGPoint(x: 400, y: 300))
        XCTAssertEqual(point?.cursorScale, 1)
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
        XCTAssertEqual(point?.point, CGPoint(x: 1280, y: 540))
        XCTAssertEqual(point?.cursorScale, 0.375)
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

    func testFixedResolutionWaitsForBothDisplayAndAgentAndDoesNotRetry() {
        let desktop = CGSize(width: 3840, height: 1864)
        var request = VMDisplayQemuMetalWindowController.FixedResolutionRequest()
        XCTAssertNil(request.target(agentReady: false, current: desktop))
        XCTAssertNil(request.target(agentReady: true, current: .zero))
        XCTAssertEqual(request.target(agentReady: true, current: desktop), CGSize(width: 1920, height: 1200))
        XCTAssertNil(request.target(agentReady: true, current: desktop))
        XCTAssertNil(request.target(agentReady: false, current: desktop))
        XCTAssertNil(request.target(agentReady: true, current: CGSize(width: 1280, height: 720)))
    }

    func testFixedResolutionNeverOverridesLaterGameModeIfGuestAlreadyMatched() {
        var request = VMDisplayQemuMetalWindowController.FixedResolutionRequest()
        XCTAssertNil(request.target(agentReady: true, current: CGSize(width: 1920, height: 1200)))
        XCTAssertNil(request.target(agentReady: true, current: CGSize(width: 1600, height: 900)))
    }

    func testFixedRetinaGameIsCenteredWithoutCroppingAndPointerTracksEdges() throws {
        let view = CGSize(width: 1920, height: 932)
        let drawable = CGSize(width: 3840, height: 1864)
        let game = CGSize(width: 1920, height: 1200)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: game)?.target, drawable)
        XCTAssertNil(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 2, current: game, fixed: true))
        XCTAssertNil(VMDisplayQemuMetalWindowController.guestResize(for: view, pixelsPerPoint: 1, current: game, fixed: true))
        let scale = try XCTUnwrap(VMDisplayQemuMetalWindowController.fittedScale(for: game, contentSize: view, backingScale: 2))
        XCTAssertEqual(scale * game.height, drawable.height, accuracy: 0.001)
        XCTAssertLessThan(scale * game.width, drawable.width)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            VMDisplayQemuMetalWindowController.guestPosition(for: CGPoint(x: x, y: y), viewSize: view,
                                                            drawableSize: drawable, displaySize: game,
                                                            viewportScale: scale, viewportOrigin: .zero)?.point
        }
        let center = try XCTUnwrap(point(960, 466))
        XCTAssertEqual(center.x, 960, accuracy: 0.001)
        XCTAssertEqual(center.y, 600, accuracy: 0.001)
        XCTAssertEqual(point(0, 932), .zero)
        XCTAssertEqual(point(1920, 0), CGPoint(x: 1919, y: 1199))
    }

    func testNativeCursorFallsBackToClampedGuestAtAllFourMargins() throws {
        func hit(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat = 1.5) throws -> (point: CGPoint, cursorScale: CGFloat) {
            try XCTUnwrap(VMDisplayQemuMetalWindowController.guestPosition(
                for: CGPoint(x: x, y: y), viewSize: CGSize(width: 1920, height: 1010),
                drawableSize: CGSize(width: 3840, height: 2020), displaySize: CGSize(width: 1920, height: 1200),
                viewportScale: scale, viewportOrigin: .zero))
        }
        XCTAssertEqual(try hit(960, 505).cursorScale, 0.75)
        XCTAssertEqual(try hit(239, 505).cursorScale, 0)
        XCTAssertEqual(try hit(240, 505).cursorScale, 0.75)
        XCTAssertEqual(try hit(1680, 505).cursorScale, 0)
        XCTAssertEqual(try hit(960, 956).cursorScale, 0)
        XCTAssertEqual(try hit(960, 54).cursorScale, 0)
        XCTAssertEqual(try hit(0, 1010).point, .zero)
        XCTAssertEqual(try hit(1920, 0).point, CGPoint(x: 1919, y: 1199))
        let externalScale = CGFloat(2020) / 1200
        XCTAssertEqual(try hit(151, 505, externalScale).cursorScale, 0)
        XCTAssertEqual(try hit(153, 505, externalScale).cursorScale, externalScale / 2)
    }

    func testFixedRestoreUsesSavedSizeForWindowOnly() {
        var saved = UTMRegistryEntry.Resolution()
        saved.size = CGSize(width: 3840, height: 2020)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(nil, isFullScreen: false, fixed: true), .fitWindow)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false, fixed: true), .restoreWindow(saved.size))
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false), .useSavedSize(saved.size))
        saved.isFullscreen = true
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: false, fixed: true), .enterFullScreen)
        XCTAssertEqual(VMDisplayQemuMetalWindowController.resolutionToRestore(saved, isFullScreen: true, fixed: true), .fitWindow)
    }

    func testEmptyContentDoesNotRequestGuestMode() {
        let current = CGSize(width: 1512, height: 844)
        for size in [CGSize.zero, CGSize(width: 0, height: 844), CGSize(width: 1512, height: -1)] {
            XCTAssertNil(VMDisplayQemuMetalWindowController.requestedGuestSize(for: size, pixelsPerPoint: 2, current: current))
        }
    }
}
