//
//  DictionaryLinkUITests.swift
//  SkarnikUITests
//
//  The link to the same headword in the other dictionary (Бел-Рус ⇄ ТСБМ). UI tests skip the Remote
//  Config fetch, so the link is the default footer row, shown after the translation loads. The link
//  itself comes from the bundled index.
//

import XCTest

final class DictionaryLinkUITests: SkarnikUITestCase {

    func testFooterRowOpensTheSameWordInTsbmAndBack() {
        openWord("прывітанне", in: .belRus)
        tapFooterLink("No ТСБМ link after the translation")
        assertWordScreen("прывітанне", in: .tsbm)

        // The ТСБМ entry links back to Бел-Рус.
        tapFooterLink("No Бел-Рус link after the definition")
        assertWordScreen("прывітанне", in: .belRus)
    }

    /// The row sits after the translation, so it may be below the fold on a small screen.
    private func tapFooterLink(_ message: String) {
        waitForTranslation()
        let link = waitFor(element("wordDetails.dictionaryLink.footer"), message)
        for _ in 0..<3 where !link.isHittable { app.swipeUp() }
        link.tap()
    }
}
