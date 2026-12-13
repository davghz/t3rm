import XCTest

extension XCUIApplication {
    /// Rotation can finish before the compact actions move from the menu to the toolbar.
    func landscapeToolbarButton(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let button = buttons[identifier]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            let bounds = frame
            return bounds.width > bounds.height && button.exists &&
                bounds.contains(button.frame) && button.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed,
                       "Landscape toolbar did not expose \(identifier). \(debugDescription)", file: file, line: line)
        return button
    }
}
