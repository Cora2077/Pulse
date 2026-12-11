import XCTest

final class CandleCrosshairUITests: XCTestCase {
    @MainActor
    func testLongPressAndDragInspectDateAndPriceIndependently() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-demo", "--acceptance-a-shares"]
        app.launch()
        let watchlist = app.tabBars.buttons["自选"]
        XCTAssertTrue(watchlist.waitForExistence(timeout: 15))
        watchlist.tap()
        let instrument = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "准备计划（合成）")).firstMatch
        XCTAssertTrue(instrument.waitForExistence(timeout: 8))
        instrument.tap()

        let day = app.buttons["日"]
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        let price = app.staticTexts["candlestick.crosshair.price"]
        let date = app.staticTexts["candlestick.crosshair.date"]
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(x: CGFloat, belowPicker: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: app.frame.width * x, dy: day.frame.maxY + belowPicker))
        }
        let upperLeft = point(x: 0.25, belowPicker: 36)
        let upperRight = point(x: 0.60, belowPicker: 36)
        let lowerRight = point(x: 0.60, belowPicker: 130)
        let volumeRight = point(x: 0.60, belowPicker: 223)

        upperLeft.press(forDuration: 0.6)
        XCTAssertTrue(price.waitForExistence(timeout: 5))
        XCTAssertTrue(date.exists)
        let firstPrice = price.label
        let firstDate = date.label
        XCTAssertNotNil(firstPrice.range(of: #"[.,]\d{2}$"#, options: .regularExpression))

        upperRight.press(forDuration: 0.6)
        XCTAssertEqual(price.label, firstPrice)
        XCTAssertNotEqual(date.label, firstDate)
        let rightDate = date.label

        upperRight.press(forDuration: 0.6, thenDragTo: lowerRight)
        XCTAssertTrue(price.exists)
        XCTAssertNotEqual(price.label, firstPrice)
        XCTAssertEqual(date.label, rightDate)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "K-line crosshair in price pane"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        lowerRight.press(forDuration: 0.6, thenDragTo: volumeRight)
        XCTAssertFalse(price.exists)
        XCTAssertEqual(date.label, rightDate)

        volumeRight.tap()
        XCTAssertFalse(date.exists)
    }
}
