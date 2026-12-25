import XCTest
final class ScreenshotTests: XCTestCase {
    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
    func testScreenshots() {
        let app = XCUIApplication(); app.launch()
        sleep(8); shot("01-launch")
        // Tap where the composer/login input sits, wait for keyboard
        // animation to fully settle, then shoot; retry lower if needed.
        for dy in [0.86, 0.78, 0.62] {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            sleep(2)
            if app.keyboards.firstMatch.exists { break }
        }
        sleep(2); shot("02-keyboard")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30)).tap()
        sleep(2); shot("03-after")
    }
}
