import ParkCore
import XCTest

final class ComicViewportTests: XCTestCase {
    func testStripGroupsOnlyTheRowsThatShareTheLastScrollPosition() {
        // Use just the mounted rows, in reverse order. No measurements of
        // earlier pages, source pixel sizes or device-specific insets.
        func lastScreen(_ heights: [CGFloat], viewport: CGFloat, gap: CGFloat = 0,
                        remaining: CGFloat = 0) -> ComicStripReading {
            var reading = ComicStripReading()
            var bottom = viewport + remaining
            for (n, height) in heights.reversed().enumerated() {
                reading.merge(.init(index: 20 - Int32(n), count: 21,
                                    frame: CGRect(x: 0, y: bottom - height, width: 400, height: height),
                                    viewport: viewport, gap: gap))
                bottom -= height + gap
            }
            return reading
        }
        let landscape: [CGFloat] = [225, 225, 225, 225]
        let bottom = lastScreen(landscape, viewport: 780)
        XCTAssertEqual(bottom.page, 20)
        XCTAssertEqual(bottom.endPages, 18...20)
        XCTAssertFalse(bottom.isAligned(to: 17))
        for index: Int32 in [18, 19, 20] { XCTAssertTrue(bottom.isAligned(to: index)) }
        XCTAssertNil(lastScreen(landscape, viewport: 780, remaining: 20).endPages)
        XCTAssertEqual(lastScreen(landscape, viewport: 675).endPages, 18...20)
        XCTAssertEqual(lastScreen(landscape, viewport: 675, gap: 10).endPages, 19...20)
        XCTAssertEqual(lastScreen([560, 160, 225], viewport: 780).endPages, 19...20)
        XCTAssertEqual(lastScreen([1350], viewport: 780).endPages, 20...20)
    }

    func testStripDistinguishesAnAlignedJumpFromAnImageCrossingTheReadingLine() {
        func row(_ top: CGFloat) -> ComicStripReading {
            .init(index: 16, count: 21, frame: CGRect(x: 0, y: top, width: 400, height: 225),
                  viewport: 780, gap: 0)
        }
        XCTAssertTrue(row(-0.5).isAligned(to: 16))
        XCTAssertEqual(row(-60).page, 16)
        XCTAssertFalse(row(-60).isAligned(to: 16))
    }

    func testStripUsesLastRowAtBottomEvenWhenPreviousHeightsAreUnknown() {
        // 46 landscape images. Only the three visible rows are measured.
        func page(_ bottom: CGFloat) -> Int32? {
            var reading = ComicStripReading()
            for index: Int32 in [45, 44, 43] {
                let y = bottom - CGFloat(46 - index) * 322.5
                reading.merge(.init(index: index, count: 46,
                                    frame: CGRect(x: 0, y: y, width: 430, height: 322.5),
                                    viewport: 840, gap: 0))
            }
            return reading.page
        }
        XCTAssertEqual(page(850), 43)
        XCTAssertEqual(page(841), 45)
        XCTAssertEqual(page(840), 45)
        XCTAssertEqual(page(780), 45)
        XCTAssertEqual(page(840), 45)
        XCTAssertEqual(page(920), 43)
    }

    func testStripTracksTheReadingLineAndDoesNotCompleteShortChapters() {
        func row(_ index: Int32, _ top: CGFloat, _ height: CGFloat) -> ComicStripReading {
            .init(index: index, count: 4, frame: CGRect(x: 0, y: top, width: 400, height: height),
                  viewport: 800, gap: 10)
        }
        var reading = row(1, -200, 275)
        reading.merge(row(2, 85, 150))
        XCTAssertEqual(reading.page, 1) // The gap belongs to the preceding page.
        reading = row(1, -205, 275)
        reading.merge(row(2, 80, 150))
        XCTAssertEqual(reading.page, 2)
        XCTAssertNil(row(3, 820, 100).page)
        XCTAssertEqual(row(0, 100, 150).page, 0)
        reading = row(0, 0, 150)
        reading.merge(row(3, 480, 150))
        XCTAssertNil(reading.page)
        XCTAssertEqual(reading.endPages, 0...3)
    }

    private func appearance(_ json: String = "{}") throws -> ComicAppearance {
        try JSONDecoder().decode(ComicAppearance.self, from: Data(json.utf8))
    }

    private func book(active: Bool = false, left: CGFloat = 376) throws -> ComicViewport {
        let size = CGSize(width: 832, height: 630)
        let fold = try XCTUnwrap(DisplayFold(frame: CGRect(x: left, y: 0, width: 40, height: 630),
                                             isActive: active, in: CGRect(origin: .zero, size: size)))
        return ComicViewport(size: size, fold: fold)
    }

    func testInnerDefaultDoesNotOverrideScrollOrExplicitOptOut() throws {
        let viewport = try book()
        let defaults = try appearance()
        let disabled = try appearance(#"{"readerDual":"off"}"#)
        XCTAssertTrue(viewport.dual(appearance: defaults, mode: .leftToRight, override: nil))
        XCTAssertTrue(viewport.dual(appearance: defaults, mode: .rightToLeft, override: nil))
        XCTAssertFalse(viewport.dual(appearance: defaults, mode: .vertical, override: true))
        XCTAssertFalse(viewport.dual(appearance: disabled, mode: .leftToRight, override: nil))
        XCTAssertTrue(viewport.dual(appearance: disabled, mode: .rightToLeft, override: true))
        XCTAssertFalse(viewport.dual(appearance: defaults, mode: .leftToRight, override: false))
    }

    func testOrdinaryDisplayKeepsItsPolicyRegardlessOfInnerSwitch() throws {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390),
                     CGSize(width: 1024, height: 768)] {
            let viewport = ComicViewport(size: size)
            var value = try appearance()
            XCTAssertFalse(viewport.dual(appearance: value, mode: .leftToRight, override: true))
            value.dual = "landscape"
            XCTAssertEqual(viewport.dual(appearance: value, mode: .rightToLeft, override: true),
                           size.width > size.height)
            value.dual = "always"
            XCTAssertTrue(viewport.dual(appearance: value, mode: .leftToRight, override: false))
            XCTAssertEqual(viewport.gutter, 0)
            XCTAssertEqual(viewport.excludedWidth, 0)
            XCTAssertNil(viewport.singlePane)
        }
    }

    func testBookAvoidsOffsetFoldAndKeepsSinglePagesOnWiderSide() throws {
        let flat = try book()
        XCTAssertNil(flat.singlePane)
        let book = try book(active: true)
        XCTAssertEqual(book.gutter, 40)
        XCTAssertEqual(book.leftWidth, 376)
        XCTAssertEqual(book.singlePane, CGRect(x: 416, y: 0, width: 416, height: 630))
        XCTAssertEqual(book.excludedWidth, 416)
        XCTAssertFalse(try self.book(active: true, left: 120).canPair)
    }

    func testTabletopUsesOnePageAboveHinge() throws {
        let bounds = CGRect(x: 0, y: 0, width: 620, height: 920)
        for active in [true, false] {
            let fold = try XCTUnwrap(DisplayFold(frame: CGRect(x: 0, y: 440, width: 620, height: 40),
                                                 isActive: active, in: bounds))
            let layout = ComicViewport(size: bounds.size, fold: fold)
            XCTAssertEqual(layout.canPair, !active)
            XCTAssertEqual(layout.singlePane?.maxY, active ? 440 : nil)
            XCTAssertEqual(layout.reservedBottom, active ? 480 : 0)
            XCTAssertEqual(layout.lowerPane?.minY, active ? 480 : nil)
            XCTAssertNil(layout.bookColumns(in: bounds.size))
        }
    }

    func testBookColumnsStayOnEitherSideOfAnOffCenterActiveFold() throws {
        let size = CGSize(width: 832, height: 630)
        for left: CGFloat in [240, 376, 440, 552] {
            let layout = try book(active: true, left: left)
            let columns = try XCTUnwrap(layout.bookColumns(in: size))
            XCTAssertEqual(columns.count, 2)
            XCTAssertEqual(columns[0].size, columns[1].size)
            XCTAssertLessThanOrEqual(columns[0].maxX, left)
            XCTAssertGreaterThanOrEqual(columns[1].minX, left + 40)
            XCTAssertGreaterThanOrEqual(columns[0].minX, 0)
            XCTAssertLessThanOrEqual(columns[1].maxX, size.width)
            XCTAssertEqual(layout.reservedBottom, 0)
            XCTAssertNil(layout.lowerPane)
        }
        XCTAssertNil(try book(active: true, left: 239).bookColumns(in: size))
        XCTAssertNil(try book(active: false).bookColumns(in: size))
        XCTAssertNil(ComicViewport(size: size).bookColumns(in: size))
    }

    func testSelectedSourceSurvivesReflowIncludingSecondPageAndWideHalves() {
        for rtl in [true, false] {
            let ratios = [0.7, 0.7, 0.7, 1.6, 0.8, 0.7, 0.7]
            let book = ComicSpread.pages(aspects: ratios, dual: true, coverSingle: true, splitWide: true, rtl: rtl)
            let single = ComicSpread.pages(aspects: ratios, dual: false, coverSingle: true, splitWide: true, rtl: rtl)
            XCTAssertEqual(book.map(\.first), [0, 1, 3, 4, 6])
            XCTAssertEqual(book.map(\.second), [nil, 2, nil, 5, nil])
            XCTAssertEqual(ComicSpread.ordinal(containing: 2, trailingHalf: false, in: book), 1)
            XCTAssertEqual(ComicSpread.ordinal(containing: 2, trailingHalf: false, in: single), 2)
            XCTAssertEqual(ComicSpread.ordinal(containing: 3, trailingHalf: true, in: book), 2)
            XCTAssertEqual(ComicSpread.ordinal(containing: 3, trailingHalf: true, in: single), 4)
            XCTAssertEqual(single[4].half, rtl ? .left : .right)
            XCTAssertEqual(ComicSpread.ordinal(containing: 6, trailingHalf: false, in: book), 4)
            XCTAssertNil(ComicSpread.ordinal(containing: 7, trailingHalf: false, in: book))
        }
    }
}
