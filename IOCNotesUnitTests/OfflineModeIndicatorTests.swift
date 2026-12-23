// SPDX-FileCopyrightText: 2026 Krateos B.V.
// SPDX-License-Identifier: GPL-3.0-or-later

import Testing
@testable import iOCNotes

///
/// XEN-392: Offline Mode stopped all synchronization without any visible sign.
///
@MainActor
@Suite("Offline Mode Indicator Tests", .serialized, .enabled(if: TestEnvironment.isSimulator, TestEnvironment.simulatorOnlyReason))
final class OfflineModeIndicatorTests {
    private let originalOfflineMode = KeychainHelper.offlineMode

    deinit {
        KeychainHelper.offlineMode = originalOfflineMode
    }

    @Test("With Offline Mode on, the list shows the indicator and a refresh explains it instead of synchronizing")
    func offlineModeOn() async {
        KeychainHelper.offlineMode = true
        let model = NotesListModel()
        var synchronized = false

        await model.refresh { synchronized = true }

        #expect(model.isOfflineModeOn)
        #expect(model.isShowingOfflineRefreshNotice)
        #expect(!synchronized)
    }

    @Test("With Offline Mode off, there is no indicator and a refresh synchronizes")
    func offlineModeOff() async {
        KeychainHelper.offlineMode = false
        let model = NotesListModel()
        var synchronized = false

        await model.refresh { synchronized = true }

        #expect(!model.isOfflineModeOn)
        #expect(!model.isShowingOfflineRefreshNotice)
        #expect(synchronized)
    }

    @Test("The indicator follows the setting while the list is on screen")
    func offlineModeToggled() {
        KeychainHelper.offlineMode = false
        let model = NotesListModel()

        KeychainHelper.offlineMode = true
        #expect(model.isOfflineModeOn)

        KeychainHelper.offlineMode = false
        #expect(!model.isOfflineModeOn)
    }
}
