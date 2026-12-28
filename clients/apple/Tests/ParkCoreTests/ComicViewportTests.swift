import ParkCore
import XCTest

final class ComicViewportTests: XCTestCase {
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
        }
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
