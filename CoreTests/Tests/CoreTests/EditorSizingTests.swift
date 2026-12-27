import XCTest
@testable import Core

final class EditorSizingTests: XCTestCase {
    func testLimitsOnALargeScreen() {
        // 900 pt tall, 104 pt of fixed bars: 60 % (540) is the cap; 900 - 104 - 28 - 160 = 608 leaves room.
        let l = EditorSizing.limits(available: 900, fixed: 104)
        XCTAssertEqual(l.lowerBound, 180, accuracy: 1e-9)
        XCTAssertEqual(l.upperBound, 540, accuracy: 1e-9)
    }

    func testLimitsKeepRoomForTracks() {
        // The keyboard is open: 900 - 234 - 28 - 160 = 478 is below 60 %.
        let l = EditorSizing.limits(available: 900, fixed: 234)
        XCTAssertEqual(l.upperBound, 478, accuracy: 1e-9)
    }

    func testLimitsNeverBelowMinimum() {
        let l = EditorSizing.limits(available: 300, fixed: 234)
        XCTAssertEqual(l.lowerBound, 180, accuracy: 1e-9)
        XCTAssertEqual(l.upperBound, 180, accuracy: 1e-9)
    }

    func testClamp() {
        let l = 180.0...500.0
        XCTAssertEqual(EditorSizing.clamp(100, l), 180, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.clamp(900, l), 500, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.clamp(300, l), 300, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.clamp(.nan, l), 236, accuracy: 1e-9)
    }

    func testDoubleTapTogglesSmallAndHalf() {
        let l = EditorSizing.limits(available: 900, fixed: 104)
        XCTAssertEqual(EditorSizing.toggled(current: 236, available: 900, limits: l), 450, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.toggled(current: 450, available: 900, limits: l), 236, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.toggled(current: 520, available: 900, limits: l), 236, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.toggled(current: 190, available: 900, limits: l), 450, accuracy: 1e-9)
    }

    func testDoubleTapWhenHalfIsNoBiggerThanSmall() {
        let l = EditorSizing.limits(available: 400, fixed: 0)   // upper 212
        XCTAssertEqual(EditorSizing.toggled(current: 212, available: 400, limits: l), 212, accuracy: 1e-9)
    }

    func testAdjust() {
        let l = 180.0...300.0
        XCTAssertEqual(EditorSizing.adjusted(236, increment: true, limits: l), 276, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.adjusted(276, increment: true, limits: l), 300, accuracy: 1e-9)
        XCTAssertEqual(EditorSizing.adjusted(200, increment: false, limits: l), 180, accuracy: 1e-9)
    }
}
