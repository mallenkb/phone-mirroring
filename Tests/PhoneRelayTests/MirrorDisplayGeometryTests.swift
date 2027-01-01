import AppKit
import XCTest
@testable import PhoneRelay

final class MirrorDisplayGeometryTests: XCTestCase {
    func testDeviceMatchingIsDefaultAndClassicIsExplicit() {
        XCTAssertEqual(MirrorCornerStyle(storedValue: nil), .matchDevice)
        XCTAssertEqual(MirrorCornerStyle(storedValue: "unknown"), .matchDevice)
        XCTAssertEqual(MirrorCornerStyle(storedValue: "classic"), .classic)
        XCTAssertEqual(MirrorCornerRadii.fallbackRadius(for: CGSize(width: 300, height: 640)), 18, accuracy: 0.001)
        XCTAssertEqual(MirrorCornerRadii.fallbackRadius(for: CGSize(width: 640, height: 300)), 18, accuracy: 0.001)
    }

    func testGeometryScalesIndependentlyOfEncoderResolution() throws {
        let geometry = try XCTUnwrap(MirrorDisplayGeometry.parse(
            #"PR_DISPLAY {"size":[1080,2340],"radii":[90,60,30,0]}"#
        ))
        XCTAssertTrue(geometry.matches(stream: CGSize(width: 720, height: 1560)))
        XCTAssertTrue(geometry.matches(stream: CGSize(width: 584, height: 1280)))
        XCTAssertFalse(geometry.matches(stream: CGSize(width: 1560, height: 720)))
        XCTAssertFalse(geometry.matches(stream: CGSize(width: 1080, height: 1200)))
        XCTAssertFalse(geometry.canReuse(for: geometry.size))
        let rect = CGRect(x: 0, y: 0, width: 360, height: 780)
        XCTAssertEqual(geometry.corners(in: rect.size),
                       MirrorCornerRadii(topLeft: 30, topRight: 20, bottomRight: 10, bottomLeft: 0))
        let path = geometry.path(in: rect)
        XCTAssertTrue(path.contains(CGPoint(x: 1, y: 1)))
        XCTAssertFalse(path.contains(CGPoint(x: 1, y: 779)))
        XCTAssertTrue(path.contains(CGPoint(x: 180, y: 390)))
    }

    func testOnlyUniformCornersCanBeReusedWithACompatibleStream() throws {
        let geometry = try XCTUnwrap(MirrorDisplayGeometry.parse(
            #"PR_DISPLAY {"size":[2400,1080],"radii":[105,105,105,105]}"#
        ))
        XCTAssertTrue(geometry.canReuse(for: CGSize(width: 1600, height: 720)))
        XCTAssertFalse(geometry.canReuse(for: CGSize(width: 720, height: 1600)))
        XCTAssertEqual(geometry.corners(in: CGSize(width: 800, height: 360)), .uniform(35))
    }

    func testOutlineUsesAndroidTopLeftOriginAndOverridesRadii() throws {
        let geometry = try XCTUnwrap(MirrorDisplayGeometry.parse(
            #"PR_DISPLAY {"size":[100,200],"radii":[0,0,0,0],"outline":[[20,0],[100,0],[100,200],[0,200],[0,20],[20,0]]}"#
        ))
        let path = geometry.path(in: CGRect(x: 0, y: 0, width: 200, height: 400))
        XCTAssertFalse(geometry.canReuse(for: geometry.size))
        XCTAssertFalse(path.contains(CGPoint(x: 4, y: 396)))
        XCTAssertTrue(path.contains(CGPoint(x: 4, y: 4)))
        XCTAssertTrue(path.contains(CGPoint(x: 196, y: 396)))
    }

    func testMissingDataAndMalformedShapesNeverClipVideo() throws {
        XCTAssertNil(MirrorDisplayGeometry.parse("unavailable"))
        XCTAssertNil(MirrorDisplayGeometry.parse(#"PR_DISPLAY {"size":[1080,2340]}"#))
        XCTAssertNil(MirrorDisplayGeometry.parse(#"PR_DISPLAY {"size":[0,200],"radii":[1,2,3,4]}"#))
        XCTAssertNil(MirrorDisplayGeometry.parse(#"PR_DISPLAY {"size":[100,200],"radii":[1,2,3,-1]}"#))
        XCTAssertNil(MirrorDisplayGeometry.parse(#"PR_DISPLAY {"size":[100,200],"radii":[90,1,1,1]}"#))
        let geometry = try XCTUnwrap(MirrorDisplayGeometry.parse(
            #"PR_DISPLAY {"size":[100,200],"radii":[0,0,0,0],"outline":[[0,0],[100,0],[100,180],[0,180]]}"#
        ))
        XCTAssertNil(geometry.outline)
        XCTAssertEqual(geometry.radii, .uniform(0))
    }

    @MainActor
    func testFullscreenTemporarilyClearsTheMaskAndClassicRemovesIt() throws {
        let key = AppModel.mirrorCornerStyleDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        let model = AppModel()
        model.mirrorCornerStyle = .matchDevice
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let layer = try XCTUnwrap(controller.renderView.superview?.layer)
        let geometry = try XCTUnwrap(MirrorDisplayGeometry.parse(
            #"PR_DISPLAY {"size":[1080,2340],"radii":[96,96,48,48]}"#
        ))
        controller.setDisplayGeometry(geometry)
        XCTAssertNotNil(layer.mask)
        controller.setFullscreenChromeSuppressedForTesting(true)
        XCTAssertNil(layer.mask)
        XCTAssertEqual(layer.cornerRadius, 0)
        controller.setFullscreenChromeSuppressedForTesting(false)
        XCTAssertNotNil(layer.mask)
        model.mirrorCornerStyle = .classic
        controller.setDisplayGeometry(geometry)
        XCTAssertNil(layer.mask)
        XCTAssertGreaterThanOrEqual(layer.cornerRadius, MirrorContentWindowController.minimumMirrorCornerRadius)
        XCTAssertEqual(AppModel().mirrorCornerStyle, .classic)
    }
}
