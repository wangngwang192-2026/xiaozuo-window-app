import XCTest
final class ScreenshotTests: XCTestCase {
    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
    func testScreenshots() {
        let app = XCUIApplication(); app.launch()
        sleep(6); shot("01-launch")
        // Tap lower-center of the chat window where the login/composer input sits.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)).tap()
        sleep(3); shot("02-keyboard")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30)).tap()
        sleep(2); shot("03-after")
    }
}
