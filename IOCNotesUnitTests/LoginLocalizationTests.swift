// SPDX-FileCopyrightText: 2026 Krateos B.V.
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing

///
/// NextcloudKitUI looks up its login messages in the app bundle, so the app has to carry the translations (XEN-654).
///
@Suite("Login Localization Tests")
struct LoginLocalizationTests {
    @Test(arguments: ["en", "nl", "el", "de", "fr", "cs", "ko"])
    func translatesThePortalOnlyMessage(_ language: String) throws {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let message = bundle.localizedString(forKey: "This app can only sign in to %@.", value: "missing", table: nil)

        #expect(message != "missing")
        #expect(message.contains("%@"))
    }
}
