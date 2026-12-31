// SPDX-FileCopyrightText: 2026 Krateos B.V.
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing

///
/// NextcloudKitUI looks up its login messages in the app bundle, so the app has to carry the translations (XEN-654, XEN-687).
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

    @Test(
        arguments: ["en", "nl", "el", "de", "fr", "cs", "ko"],
        ["Login Failed", "Accounts from other Apps", "Sign-in could not be completed. Please try again."]
    )
    func translatesTheSignInScreenMessage(_ language: String, _ key: String) throws {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))

        #expect(bundle.localizedString(forKey: key, value: "missing", table: nil) != "missing")
    }

    ///
    /// The package's key names Nextcloud, so every bundled language has to override it with a value which does not (XEN-693).
    ///
    @Test(arguments: ["en", "nl", "el", "de", "fr", "cs", "ko"])
    func namesXeniaCloudUnderTheServerAddress(_ language: String) throws {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let key = "The address of your Nextcloud web interface when you open it in your browser."
        let message = bundle.localizedString(forKey: key, value: "missing", table: nil)

        #expect(message != "missing")
        #expect(!message.localizedCaseInsensitiveContains("nextcloud"))
    }
}
