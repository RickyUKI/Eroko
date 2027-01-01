import XCTest
@testable import ParkCore

final class DisplayFoldTests: XCTestCase {
  private let wide = CGRect(x: 0, y: 0, width: 951, height: 669)
  private let seam = CGRect(x: 455.5, y: 0, width: 40, height: 669)

  func testFlatDisplayAndOrdinaryPhoneKeepOverlay() throws {
    let flat = try XCTUnwrap(DisplayFold(frame: seam, isActive: false, in: wide))
    XCTAssertTrue(flat.isVertical)
    for fold in [nil, flat] {
      let layout = MoviePaneLayout(bounds: wide, fold: fold)
      XCTAssertFalse(layout.isSeparated)
      XCTAssertNil(layout.verticalGap)
      XCTAssertEqual(layout.picture, wide)
      XCTAssertEqual(layout.controls, wide)
    }
    let phone = CGRect(x: 0, y: 0, width: 390, height: 844)
    XCTAssertEqual(MoviePaneLayout(bounds: phone, fold: nil).picture, phone)
  }

  func testSplitWindowDoesNotUseOtherPane() {
    for window in [CGRect(x: 0, y: 0, width: 455.5, height: 669),
                   CGRect(x: 480, y: 0, width: 471, height: 669)] {
      XCTAssertNil(DisplayFold(frame: seam, isActive: true, in: window))
    }
    XCTAssertNil(DisplayFold(frame: .zero, isActive: true, in: wide))
  }

  func testTabletopSeparatesVideoAboveControlsWithAsymmetricMargins() throws {
    let window = CGRect(x: 12, y: 13, width: 610, height: 901)
    let hinge = CGRect(x: 0, y: 430, width: 669, height: 40)
    let fold = try XCTUnwrap(DisplayFold(frame: hinge, isActive: true, in: window))
    let layout = MoviePaneLayout(bounds: window, fold: fold)
    XCTAssertTrue(layout.isSeparated)
    XCTAssertNil(layout.verticalGap)
    XCTAssertEqual(layout.picture, CGRect(x: 12, y: 13, width: 610, height: 417))
    XCTAssertEqual(layout.controls, CGRect(x: 12, y: 470, width: 610, height: 444))
  }

  func testTabletopThresholdExcludesHomeIndicator() throws {
    let window = CGRect(x: 0, y: 0, width: 610, height: 664)
    let fold = try XCTUnwrap(DisplayFold(frame: CGRect(x: 0, y: 400, width: 610, height: 40),
                                         isActive: true, in: window))
    for inset in [0.0, 34.0, 35.0] {
      let safe = CGRect(x: 0, y: 0, width: 610, height: 664 - inset)
      let layout = MoviePaneLayout(bounds: window, fold: fold, safe: safe)
      XCTAssertEqual(layout.isSeparated, inset <= 34)
      XCTAssertFalse(layout.picture.intersects(fold.frame))
      XCTAssertFalse(layout.controls.intersects(fold.frame))
    }
  }

  func testDoubleTapFollowsOffsetBookAndRetainsCenter() {
    let bounds = CGRect(x: 0, y: 0, width: 960, height: 500)
    let gap = CGRect(x: 300, y: 0, width: 60, height: 500)
    for (x, direction) in [(150.0, -1), (230, 0), (330, 0), (520, 0), (610, 1)] {
      XCTAssertEqual(MovieOverlayLayout.skipDirection(at: x, in: bounds, gap: gap), direction)
    }
    XCTAssertEqual(MovieOverlayLayout.skipDirection(at: 230, in: bounds, gap: nil), -1)
    XCTAssertEqual(MovieOverlayLayout.skipDirection(at: 610, in: bounds, gap: nil), 0)
  }

  func testBookKeepsFullPictureAndAvoidsCreaseInBothBarPositions() throws {
    let fold = try XCTUnwrap(DisplayFold(frame: seam, isActive: true, in: wide))
    let layout = MoviePaneLayout(bounds: wide, fold: fold)
    XCTAssertFalse(layout.isSeparated)
    XCTAssertEqual(layout.picture, wide)
    XCTAssertEqual(layout.controls, wide)
    XCTAssertEqual(layout.verticalGap, seam)
    for inset in [0.0, 84.0] {
      let safe = CGRect(x: inset, y: 0, width: 867, height: 644)
      let overlay = MovieOverlayLayout(safe: safe, verticalGap: seam)
      XCTAssertEqual(overlay.area, safe)
      XCTAssertFalse(overlay.feedbackArea.intersects(seam))
      let gap = try XCTUnwrap(overlay.gap)
      XCTAssertLessThanOrEqual(gap.minX + 9, seam.minX)
      XCTAssertGreaterThanOrEqual(gap.maxX - 9, seam.maxX)
    }
  }

  func testSmallEmbeddedPlayerMovesOnlyControlsToLargerSide() throws {
    let inline = CGRect(x: 90, y: 80, width: 490, height: 250)
    let fold = try XCTUnwrap(DisplayFold(frame: seam, isActive: true, in: inline))
    let fallback = MoviePaneLayout(bounds: inline, fold: fold)
    XCTAssertFalse(fallback.isSeparated)
    XCTAssertEqual(fallback.picture, inline)
    let overlay = MovieOverlayLayout(safe: inline, verticalGap: try XCTUnwrap(fallback.verticalGap))
    XCTAssertNil(overlay.gap)
    XCTAssertLessThan(overlay.area.maxX, seam.minX)
    XCTAssertTrue(inline.contains(overlay.area))
  }

  func testScrubbingAcrossOffsetGapKeepsEveryTimeReachable() {
    let scale = MovieRailScale(width: 800, gap: 420...480)
    for x in [420.0, 451.0, 480.0] {
      XCTAssertEqual(scale.fraction(at: x), 420.0 / 740, accuracy: 0.00001)
    }
    XCTAssertEqual(scale.position(0), 0)
    XCTAssertEqual(scale.position(1), 800)
    for n in 0...1000 {
      let value = Double(n) / 1000
      let x = scale.position(value)
      XCTAssertTrue(x <= 420 || x >= 480)
      XCTAssertEqual(scale.fraction(at: x), value, accuracy: 0.00001)
    }
  }

  func testOrdinarySliderUsesFullWidthAndClampsDrags() {
    let scale = MovieRailScale(width: 280, gap: nil)
    XCTAssertEqual(scale.position(0.5), 140)
    XCTAssertEqual(scale.fraction(at: 70), 0.25)
    XCTAssertEqual(scale.fraction(at: -30), 0)
    XCTAssertEqual(scale.fraction(at: 320), 1)
  }
}

extension DisplayFoldTests {
  func testSinglePaneUsesOnlyTheActiveLocalDivision() throws {
    let rect = CGRect(x: 40, y: 15, width: 600, height: 800)
    let book = CGRect(x: 219, y: 15, width: 20, height: 800)
    let table = CGRect(x: 40, y: 405, width: 600, height: 20)
    XCTAssertEqual(try XCTUnwrap(DisplayFold(frame: book, isActive: false, in: rect)).preferredPane(in: rect), rect)
    let right = try XCTUnwrap(DisplayFold(frame: book, isActive: true, in: rect)).preferredPane(in: rect)
    XCTAssertGreaterThan(right.minX, book.maxX)
    XCTAssertEqual(right.maxX, rect.maxX)
    let lower = try XCTUnwrap(DisplayFold(frame: table, isActive: true, in: rect)).preferredPane(in: rect)
    XCTAssertGreaterThan(lower.minY, table.maxY)
    XCTAssertEqual(lower.maxY, rect.maxY)
  }

  func testAccentContrastOnGlassAndSolidButtons() {
    let seeds: [UInt32] = [0x5144CE, 0xFFC96442, 0xFFB8862F, 0xFF5F8A62, 0xFF4F6FB8,
                           0xFF8A5C9E, 0xFFC25878, 0, 0xFFFFFFFF, 0x00FF00]
    let choices = ParkAccent.choices.map(\.seed)
    XCTAssertEqual(Set(choices).count, choices.count)
    for seed in seeds + choices {
      let light = ParkContrast.readableAccent(seed, dark: false)
      let dark = ParkContrast.readableAccent(seed, dark: true)
      XCTAssertGreaterThanOrEqual(ParkContrast.ratio(light, 0xF4F4FB), 4.5)
      XCTAssertGreaterThanOrEqual(ParkContrast.ratio(light, 0xFFFFFF), 4.5)
      XCTAssertGreaterThanOrEqual(ParkContrast.ratio(dark, 0x4A4955), 4.5)
    }
    XCTAssertEqual(ParkContrast.readableAccent(0x5144CE, dark: false), 0x5144CE)
    XCTAssertEqual(ParkContrast.readableAccent(0xFFC3BAFF, dark: true), 0xC3BAFF)
  }

  func testBadgeContrast() {
    XCTAssertTrue(ParkContrast.prefersBlack(rgb: 0xD97757))
    XCTAssertTrue(ParkContrast.prefersBlack(rgb: 0xC96442))
    XCTAssertTrue(ParkContrast.prefersBlack(rgb: 0x00ff00))
    XCTAssertFalse(ParkContrast.prefersBlack(rgb: 0x0000ff))
    XCTAssertFalse(ParkContrast.prefersBlack(rgb: 0x333333))
  }
}
