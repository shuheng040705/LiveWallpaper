import XCTest
import SwiftUI
@testable import LiveWallpaper

final class GalleryLayoutTests: XCTestCase {
    func testAppearanceDefaultsToSystemAndRestoresExplicitChoice() throws {
        let suite = "GalleryAppearanceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppAppearance.saved(in: defaults), .system)
        XCTAssertNil(AppAppearance.system.name)
        for choice in AppAppearance.allCases {
            defaults.set(choice.rawValue, forKey: AppAppearance.key)
            XCTAssertEqual(AppAppearance.saved(in: defaults), choice)
        }
        XCTAssertEqual(AppAppearance.light.name, .aqua)
        XCTAssertEqual(AppAppearance.dark.name, .darkAqua)
        defaults.set("unknown", forKey: AppAppearance.key)
        XCTAssertEqual(AppAppearance.saved(in: defaults), .system)
    }

    func testGridUsesAvailableWidthAndReflowsForInspector() {
        let fullWidth = CGFloat(1170) - 2 * GalleryStyle.inset
        let inspectorWidth = CGFloat(1000 - 332 - 1) - 2 * GalleryStyle.inset
        let size = LibraryView.GridSize.medium.minimum
        XCTAssertEqual(GalleryMetrics.columnCount(width: fullWidth, minimum: size), 4)
        XCTAssertEqual(GalleryMetrics.columnCount(width: inspectorWidth, minimum: size), 2)
        XCTAssertEqual(GalleryMetrics.columnCount(width: 0, minimum: size), 1)
    }

    func testEachGridDensityKeepsThumbnailsInsideContentArea() {
        for width in stride(from: CGFloat(584), through: 1800, by: 7) {
            var previous = Int.max
            for size in LibraryView.GridSize.allCases {
                let count = GalleryMetrics.columnCount(width: width, minimum: size.minimum)
                XCTAssertLessThanOrEqual(count, previous)
                let gaps = CGFloat(count - 1) * GalleryMetrics.spacing
                XCTAssertGreaterThanOrEqual((width - gaps) / CGFloat(count), size.minimum)
                previous = count
            }
        }
    }

    func testHomeShelvesAlignWithoutPartialColumns() {
        XCTAssertEqual(GalleryMetrics.shelfColumns(width: 748), 2)
        XCTAssertEqual(GalleryMetrics.shelfColumns(width: 918), 3)
        XCTAssertEqual(GalleryMetrics.shelfColumns(width: 1458), 5)
    }

    func testHomeAndLibraryHaveMatchingDefaultCoverSizes() {
        for windowWidth in [990, 1170, 1512, 1728, 1920] {
            let width = CGFloat(windowWidth) - 2 * GalleryStyle.inset
            let count = GalleryMetrics.shelfColumns(width: width)
            XCTAssertEqual(count, GalleryMetrics.columnCount(width: width, minimum: LibraryView.GridSize.medium.minimum))
            let side = (width + GalleryMetrics.spacing) / CGFloat(count) - GalleryMetrics.spacing
            XCTAssertGreaterThanOrEqual(side, 240)
        }
    }

    func testFeaturedStripClearsPlayerAndPageButton() {
        for width: CGFloat in [657, 990, 1079, 1080, 1170, 1512, 2048] {
            let strip = GalleryMetrics.stripWidth(width: width)
            let player: CGFloat = width < 1080 ? 144 : 280
            let gap = width - strip - 2 * GalleryMetrics.featureInset(width: width) - player
            XCTAssertGreaterThanOrEqual(gap, 27.99)
            XCTAssertGreaterThanOrEqual(strip, 400)
        }
        XCTAssertEqual(GalleryMetrics.stripWidth(width: 0), 0)
        XCTAssertGreaterThan(GalleryMetrics.dockBottom(height: 640), 42)
    }

    func testFeatureCaptionSeparatesTranslationsAndPreservesNames() {
        let caption = FeatureCaption(" 月色 / Moonlight | 4K ")
        XCTAssertEqual(caption.title, "月色")
        XCTAssertEqual(caption.subtitle, "Moonlight | 4K")
        XCTAssertNil(FeatureCaption("AC/DC").subtitle)
        XCTAssertEqual(FeatureCaption("Ocean\n海洋").subtitle, "海洋")
    }

    func testTrackpadTurnsOnceAndAbsorbsMomentum() {
        var gesture = HomePageGesture()
        XCTAssertEqual(gesture.handle(x: 0, y: -8, precise: true, phase: .began, momentum: [],
                                      time: 0, browsing: false, atTop: false), .consume)
        XCTAssertEqual(gesture.handle(x: 1, y: -6, precise: true, phase: .changed, momentum: [],
                                      time: 0.02, browsing: false, atTop: false), .turn)
        XCTAssertEqual(gesture.handle(x: 0, y: -20, precise: true, phase: .changed, momentum: [],
                                      time: 0.4, browsing: true, atTop: true), .consume)
        XCTAssertEqual(gesture.handle(x: 0, y: -35, precise: true, phase: [], momentum: .changed,
                                      time: 0.7, browsing: true, atTop: true), .consume)
    }

    func testReturningToTopRequiresNewGestureToTurn() {
        var gesture = HomePageGesture()
        XCTAssertEqual(gesture.handle(x: 0, y: 20, precise: true, phase: .began, momentum: [],
                                      time: 0, browsing: true, atTop: false), .pass)
        XCTAssertEqual(gesture.handle(x: 0, y: 40, precise: true, phase: .changed, momentum: [],
                                      time: 0.1, browsing: true, atTop: true), .pass)
        XCTAssertEqual(gesture.handle(x: 0, y: 30, precise: true, phase: [], momentum: .began,
                                      time: 0.2, browsing: true, atTop: true), .pass)
        XCTAssertEqual(gesture.handle(x: 0, y: 18, precise: true, phase: .began, momentum: [],
                                      time: 0.3, browsing: true, atTop: true), .turn)
    }

    func testHorizontalScrollStaysNativeAndWheelTurnsByNotch() {
        var gesture = HomePageGesture()
        XCTAssertEqual(gesture.handle(x: 18, y: -4, precise: true, phase: .began, momentum: [],
                                      time: 0, browsing: false, atTop: false), .pass)
        XCTAssertEqual(gesture.handle(x: 2, y: -16, precise: true, phase: .changed, momentum: [],
                                      time: 0.1, browsing: false, atTop: false), .pass)
        XCTAssertEqual(gesture.handle(x: 0, y: -1, precise: false, phase: [], momentum: [],
                                      time: 1, browsing: false, atTop: false), .turn)
        XCTAssertEqual(gesture.handle(x: 0, y: -1, precise: false, phase: [], momentum: [],
                                      time: 1.1, browsing: true, atTop: true), .consume)
        XCTAssertEqual(gesture.handle(x: 0, y: -1, precise: false, phase: [], momentum: [],
                                      time: 1.5, browsing: true, atTop: true), .pass)
    }

    @MainActor func testCoverPreservesWideAndTallImageEdges() throws {
        for size in [CGSize(width: 96, height: 32), CGSize(width: 32, height: 96)] {
            // A center crop would lose both red edge strips. Stretching would fill the padding.
            let wide = size.width > size.height
            let image = NSImage(size: size, flipped: false) { bounds in
                NSColor.red.setFill()
                bounds.fill()
                NSColor.blue.setFill()
                bounds.insetBy(dx: wide ? 16 : 0, dy: wide ? 0 : 16).fill()
                return true
            }
            let renderer = ImageRenderer(content: GalleryImage(image: image).frame(width: 96, height: 96))
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            func pixel(_ x: Int, _ y: Int) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            }
            for end in [8, 87] {
                let color = try pixel(wide ? end : 48, wide ? 48 : end)
                XCTAssertGreaterThan(color.redComponent, 0.9)
                XCTAssertLessThan(color.blueComponent, 0.1)
            }
            XCTAssertGreaterThan(try pixel(48, 48).blueComponent, 0.9)
            XCTAssertLessThan(try pixel(8, 8).alphaComponent, 0.2)
        }
    }
}
