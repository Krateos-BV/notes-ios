// SPDX-FileCopyrightText: 2026 XeniaCloud
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import iOCNotes

@Suite("Privacy Manifest Tests")
struct PrivacyManifestTests {
    private func manifest() throws -> [String: Any] {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"), "The app bundle has no privacy manifest")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try #require(plist as? [String: Any])
    }

    @Test("The app bundle declares no tracking")
    func noTracking() throws {
        #expect(try manifest()["NSPrivacyTracking"] as? Bool == false)
    }

    @Test("The app bundle declares the required-reason APIs it links")
    func requiredReasonAPIs() throws {
        let entries = try #require(try manifest()["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let declared = Set(entries.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })

        #expect(declared == [
            "NSPrivacyAccessedAPICategoryUserDefaults",
            "NSPrivacyAccessedAPICategoryFileTimestamp",
            "NSPrivacyAccessedAPICategoryDiskSpace",
            "NSPrivacyAccessedAPICategorySystemBootTime"
        ])
    }

    @Test("The app bundle declares the collected data types")
    func collectedDataTypes() throws {
        let entries = try #require(try manifest()["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let declared = Set(entries.compactMap { $0["NSPrivacyCollectedDataType"] as? String })

        #expect(declared == [
            "NSPrivacyCollectedDataTypeOtherUserContent",
            "NSPrivacyCollectedDataTypePhotosorVideos",
            "NSPrivacyCollectedDataTypeUserID",
            "NSPrivacyCollectedDataTypeEmailAddress"
        ])
    }
}
