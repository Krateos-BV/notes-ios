// SPDX-FileCopyrightText: 2026 XeniaCloud
// SPDX-License-Identifier: GPL-3.0-or-later

import Testing
@testable import iOCNotes

@MainActor
@Suite("Note Merge Tests", .serialized, .enabled(if: TestEnvironment.isSimulator, TestEnvironment.simulatorOnlyReason))
final class NoteMergeTests {
    private let id: Int64 = 987_654_321

    private func serverNote(content: String) -> NoteStruct {
        NoteStruct(dictionary: ["id": id, "content": content, "title": "Merge test"])
    }

    private func localNote() -> Note? {
        Note.all()?.first(where: { $0.id == id })
    }

    deinit {
        Note.delete(ids: [987_654_321])
    }

    ///
    /// XEN-213: a sync or opening a note replaced an edit which had not been pushed yet with the older server copy.
    ///
    @Test("A server copy does not replace an unpushed edit")
    func pendingEditSurvivesMerge() {
        var edited = serverNote(content: "local edit")
        edited.updateNeeded = true
        Note.update(notes: [edited])

        Note.merge(remote: [serverNote(content: "old server copy")])

        #expect(localNote()?.content == "local edit")
        #expect(localNote()?.updateNeeded == true)
    }

    @Test("Only a read-only note gives up a change rejected with 403")
    func rejectedChangeIsKeptUnlessReadOnly() {
        #expect(!NoteSessionManager.discardsRejectedChange(statusCode: 403, readOnly: false))
        #expect(NoteSessionManager.discardsRejectedChange(statusCode: 403, readOnly: true))
        #expect(!NoteSessionManager.discardsRejectedChange(statusCode: 423, readOnly: true))
    }

    @Test("A locked note gets a plain message instead of the error chain")
    func lockedNoteMessage() {
        let chain = "Request retry failed with retry error: status code 423"

        let locked = NoteSessionManager.updateFailureMessage(statusCode: 423, error: chain)
        #expect(!locked.body.contains("423"))
        #expect(locked.body != chain)

        #expect(NoteSessionManager.updateFailureMessage(statusCode: 500, error: chain).body == chain)
        #expect(NoteSessionManager.updateFailureMessage(statusCode: nil, error: chain).body == chain)
    }

    @Test("A server copy updates a note without local changes")
    func cleanNoteTakesServerCopy() {
        Note.update(notes: [serverNote(content: "before")])

        Note.merge(remote: [serverNote(content: "after")])

        #expect(localNote()?.content == "after")
    }
}
