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
}
