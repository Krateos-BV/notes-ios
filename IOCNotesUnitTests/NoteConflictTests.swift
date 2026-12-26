// SPDX-FileCopyrightText: 2026 XeniaCloud
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreData
import CoreData
import Foundation
import Testing
@testable import iOCNotes

///
/// Answers the Notes API in place of a server.
///
private final class StubNotesServer: URLProtocol {
    typealias Reply = (status: Int, note: [String: Any])

    nonisolated(unsafe) static var replies: [Reply] = []
    /// Method, path and `If-Match` of every request.
    nonisolated(unsafe) static var requests: [String] = []
    /// Fields sent with every request.
    nonisolated(unsafe) static var bodies: [[String: String]] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let method = request.httpMethod ?? ""
        let path = request.url?.lastPathComponent ?? ""
        Self.requests.append("\(method) \(path) \(request.value(forHTTPHeaderField: "If-Match") ?? "-")")
        Self.bodies.append(Self.body(of: request))
        let reply: Reply = Self.replies.isEmpty ? (500, [:]) : Self.replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: reply.note)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The fields of the form-encoded body, which a protocol receives as a stream.
    private static func body(of request: URLRequest) -> [String: String] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(contentsOf: buffer[0..<count])
            }
        }
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }
}

@MainActor
@Suite("Note Conflict Tests", .serialized, .enabled(if: TestEnvironment.isSimulator, TestEnvironment.simulatorOnlyReason))
final class NoteConflictTests {
    private let id: Int64 = 876_543_210
    private let originalServer = KeychainHelper.server
    private let originalVersion = KeychainHelper.notesApiVersion
    private let manager: NoteSessionManager

    init() {
        KeychainHelper.server = "http://localhost:8080"
        KeychainHelper.notesApiVersion = "1.3"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubNotesServer.self]
        manager = NoteSessionManager(configuration: configuration)
        StubNotesServer.replies = []
        StubNotesServer.requests = []
        StubNotesServer.bodies = []
    }

    deinit {
        KeychainHelper.server = originalServer
        KeychainHelper.notesApiVersion = originalVersion
    }

    private func json(_ content: String, etag: String, id: Int64? = nil, modified: Int = 100) -> [String: Any] {
        ["id": id ?? self.id, "content": content, "title": "Conflict test", "category": "", "favorite": false,
         "modified": modified, "etag": etag]
    }

    private func json(title: String, category: String, favorite: Bool, etag: String) -> [String: Any] {
        var note = json("base", etag: etag)
        note["title"] = title
        note["category"] = category
        note["favorite"] = favorite
        return note
    }

    private func storedNote(_ content: String, etag: String) throws -> Note {
        try #require(Note.update(note: NoteStruct(dictionary: json(content, etag: etag))))
    }

    private func push(_ note: Note) async {
        await withCheckedContinuation { continuation in
            manager.update(note: note) { continuation.resume() }
        }
    }

    private func cleanUp(_ notes: [Note]) {
        for note in notes where note.managedObjectContext != nil {
            Note.delete(note: note)
        }
    }

    @Test("A sync keeps the server's ETag")
    func listedNoteHasETag() {
        #expect(NoteStruct(dictionary: json("text", etag: "abc")).etag == "abc")
    }

    @Test("A change on both sides keeps both texts")
    func bothTextsKept() async throws {
        let note = try storedNote("base", etag: "v1")
        note.content = "typed on the phone"
        StubNotesServer.replies = [(412, json("typed in the browser", etag: "v2", modified: 200)),
                                   (200, json("typed on the phone", etag: "c1", id: id + 1))]
        var copy: Note?
        let observer = NotificationCenter.default.addObserver(forName: .noteConflictCopied, object: note, queue: nil) {
            copy = $0.userInfo?["copy"] as? Note
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            cleanUp([note] + [copy].compactMap({ $0 }))
        }

        await push(note)

        #expect(StubNotesServer.requests.first == "PUT \(id) \"v1\"")
        #expect(note.content == "typed in the browser")
        #expect(!note.updateNeeded)
        #expect(copy?.content == "typed on the phone")
        // The copy's upload runs on its own; it must be over before the note is removed.
        for _ in 0..<100 where copy?.addNeeded == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(copy?.addNeeded == false)
        #expect(StubNotesServer.requests.allSatisfy({ !$0.hasPrefix("PUT") || $0.hasSuffix("\"v1\"") }))
    }

    @Test("A note deleted elsewhere is added again once")
    func deletedElsewhere() async throws {
        let note = try storedNote("base", etag: "v1")
        note.guid = nil
        note.content = "edit"
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(404, [:]), (200, json("edit", etag: "n1", id: id + 2))]

        await push(note)

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "POST notes -"])
        #expect(note.id == id + 2)
        #expect(!note.updateNeeded)
    }

    @Test("An edit made while a deleted note is added again does not add it twice")
    func editedWhileAddedAgain() async throws {
        let note = try storedNote("base", etag: "v1")
        note.content = "first"
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(404, [:]), (200, json("second", etag: "n1", id: id + 2))]

        await withCheckedContinuation { continuation in
            let group = DispatchGroup()
            for text in ["first", "second"] {
                note.content = text
                group.enter()
                manager.update(note: note) { group.leave() }
            }
            group.notify(queue: .main) { continuation.resume() }
        }

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "POST notes -"])
        #expect(note.content == "second")
    }

    @Test("A failed re-add stays pending without trying again at once")
    func failedReAdd() async throws {
        let note = try storedNote("base", etag: "v1")
        note.content = "edit"
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(404, [:]), (500, [:])]

        await push(note)

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "POST notes -"])
        #expect(note.updateNeeded)
        #expect(note.content == "edit")
    }

    @Test("A second edit waits for the first and builds on its ETag")
    func updatesAreNotOverlapped() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(200, json("first", etag: "v2")), (200, json("second", etag: "v3"))]

        await withCheckedContinuation { continuation in
            let group = DispatchGroup()
            for text in ["first", "second"] {
                note.content = text
                group.enter()
                manager.update(note: note) { group.leave() }
            }
            group.notify(queue: .main) { continuation.resume() }
        }

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "PUT \(id) \"v2\""])
        #expect(note.content == "second")
        #expect(note.etag == "v3")
        #expect(!note.updateNeeded)
    }

    @Test("A note synced without an ETag is sent when the server copy is not newer")
    func missingETag() async throws {
        let note = try storedNote("base", etag: "")
        defer { cleanUp([note]) }
        note.content = "edit"
        StubNotesServer.replies = [(412, json("base", etag: "v1")), (200, json("edit", etag: "v2"))]

        await push(note)

        #expect(StubNotesServer.requests == ["PUT \(id) \"\"", "PUT \(id) \"v1\""])
        #expect(note.content == "edit")
        #expect(!note.updateNeeded)
    }

    @Test("Favoriting an outdated note keeps a rename and category change made elsewhere")
    func favoriteKeepsWebRename() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        note.favorite = true
        StubNotesServer.replies = [(412, json(title: "Renamed on the web", category: "Web", favorite: false, etag: "v2")),
                                   (200, json(title: "Renamed on the web", category: "Web", favorite: true, etag: "v3"))]

        await push(note)

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "PUT \(id) \"v2\""])
        #expect(StubNotesServer.bodies.last?["title"] == "Renamed on the web")
        #expect(StubNotesServer.bodies.last?["category"] == "Web")
        #expect(StubNotesServer.bodies.last?["favorite"] == "1")
        #expect(note.title == "Renamed on the web")
        #expect(note.category == "Web")
        #expect(note.favorite)
        #expect(!note.updateNeeded)
    }

    @Test("A rename made here keeps a favorite and category change made elsewhere")
    func renameKeepsWebFavorite() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        note.title = "Renamed on the phone"
        StubNotesServer.replies = [(412, json(title: "Conflict test", category: "Web", favorite: true, etag: "v2")),
                                   (200, json(title: "Renamed on the phone", category: "Web", favorite: true, etag: "v3"))]

        await push(note)

        #expect(StubNotesServer.bodies.last?["title"] == "Renamed on the phone")
        #expect(StubNotesServer.bodies.last?["category"] == "Web")
        #expect(StubNotesServer.bodies.last?["favorite"] == "1")
        #expect(note.category == "Web")
        #expect(note.favorite)
    }

    @Test("Only the fields changed here win over the server's")
    func metadataMerge() {
        let base = NoteMetadata(title: "old", category: "old", favorite: false)
        let local = NoteMetadata(title: "old", category: "phone", favorite: false)
        let server = NoteMetadata(title: "web", category: "web", favorite: true)
        #expect(local.merging(server: server, base: base) == NoteMetadata(title: "web", category: "phone", favorite: true))
        #expect(local.merging(server: server, base: nil) == local)
    }

    @Test("A favorite taken back while the first one is sent stays taken back")
    func changedBackWhileSending() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(200, json(title: "Conflict test", category: "", favorite: true, etag: "v2")),
                                   (412, json(title: "Renamed on the web", category: "", favorite: true, etag: "v3")),
                                   (200, json(title: "Renamed on the web", category: "", favorite: false, etag: "v4"))]

        await withCheckedContinuation { continuation in
            let group = DispatchGroup()
            for favorite in [true, false] {
                note.favorite = favorite
                group.enter()
                manager.update(note: note) { group.leave() }
            }
            group.notify(queue: .main) { continuation.resume() }
        }

        #expect(StubNotesServer.bodies.last?["favorite"] == "0")
        #expect(StubNotesServer.bodies.last?["title"] == "Renamed on the web")
        #expect(!note.favorite)
    }

    @Test("A favorite taken back after the reply was lost stays taken back")
    func changedBackAfterLostReply() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        // The server applies the first change, but the reply does not arrive.
        StubNotesServer.replies = [(500, [:]),
                                   (412, json(title: "Conflict test", category: "", favorite: true, etag: "v2")),
                                   (200, json(title: "Conflict test", category: "", favorite: false, etag: "v3"))]
        note.favorite = true
        await push(note)
        note.favorite = false

        await push(note)

        #expect(StubNotesServer.requests == ["PUT \(id) \"v1\"", "PUT \(id) \"v1\"", "PUT \(id) \"v2\""])
        #expect(StubNotesServer.bodies.last?["favorite"] == "0")
        #expect(!note.favorite)
        #expect(!note.updateNeeded)
    }

    @Test("A rename and category change taken back after the reply was lost stay taken back")
    func renamedBackAfterLostReply() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(500, [:]),
                                   (412, json(title: "Renamed on the phone", category: "Phone", favorite: false, etag: "v2")),
                                   (200, json(title: "Conflict test", category: "", favorite: false, etag: "v3"))]
        note.title = "Renamed on the phone"
        note.category = "Phone"
        await push(note)
        note.title = "Conflict test"
        note.category = ""

        await push(note)

        #expect(StubNotesServer.bodies.last?["title"] == "Conflict test")
        #expect(StubNotesServer.bodies.last?["category"] == "")
        #expect(note.title == "Conflict test")
        #expect(note.category == "")
    }

    @Test("A rename and category change taken back after two lost replies stay taken back")
    func renamedBackAfterTwoLostReplies() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        // The server applies the first change. Neither its reply nor the one to the second change arrives.
        StubNotesServer.replies = [(500, [:]),
                                   (500, [:]),
                                   (412, json(title: "Renamed once", category: "First", favorite: false, etag: "v2")),
                                   (200, json(title: "Conflict test", category: "", favorite: false, etag: "v3"))]
        note.title = "Renamed once"
        note.category = "First"
        await push(note)
        note.title = "Renamed twice"
        note.category = "Second"
        await push(note)
        note.title = "Conflict test"
        note.category = ""

        await push(note)

        #expect(StubNotesServer.bodies.last?["title"] == "Conflict test")
        #expect(StubNotesServer.bodies.last?["category"] == "")
        #expect(note.title == "Conflict test")
        #expect(note.category == "")
        #expect(!note.updateNeeded)
    }

    @Test("A rename made elsewhere still wins when the change taken back never arrived")
    func webRenameAfterFailedSend() async throws {
        let note = try storedNote("base", etag: "v1")
        defer { cleanUp([note]) }
        StubNotesServer.replies = [(500, [:]),
                                   (412, json(title: "Renamed on the web", category: "", favorite: false, etag: "v2"))]
        note.title = "Renamed on the phone"
        await push(note)
        note.title = "Conflict test"

        await push(note)

        // Nothing is left to send, so the server's note is taken as it is.
        #expect(StubNotesServer.requests.count == 2)
        #expect(note.title == "Renamed on the web")
        #expect(!note.updateNeeded)
    }

    @Test("Notes stored by earlier versions open with the new model", arguments: ["Notes", "Notes2"])
    func modelMigration(from version: String) throws {
        let momd = try #require(Bundle.main.url(forResource: "Notes", withExtension: "momd"))
        // Copies: the loaded models can be the ones the app already uses, which can no longer be changed.
        let old = try #require(NSManagedObjectModel(contentsOf: momd.appendingPathComponent("\(version).mom"))?.copy() as? NSManagedObjectModel)
        let new = try #require(NSManagedObjectModel(contentsOf: momd)?.copy() as? NSManagedObjectModel)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storeURL = folder.appendingPathComponent("Notes.sqlite")
        let options: [AnyHashable: Any] = [NSMigratePersistentStoresAutomaticallyOption: true,
                                           NSInferMappingModelAutomaticallyOption: true]

        // Without the `Note` class, whose new properties the old model does not have. Set before the models are used.
        old.entitiesByName["Note"]?.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        new.entitiesByName["Note"]?.managedObjectClassName = NSStringFromClass(NSManagedObject.self)

        let writer = NSPersistentStoreCoordinator(managedObjectModel: old)
        let written = try writer.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: options)
        let writing = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        writing.persistentStoreCoordinator = writer
        let record = NSEntityDescription.insertNewObject(forEntityName: "Note", into: writing)
        record.setValue("kept", forKey: "content")
        record.setValue("", forKey: "category")
        record.setValue("title", forKey: "title")
        record.setValue(false, forKey: "error")
        try writing.save()
        try writer.remove(written)

        let reader = NSPersistentStoreCoordinator(managedObjectModel: new)
        try reader.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: options)
        let reading = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        reading.persistentStoreCoordinator = reader
        let records = try reading.fetch(NSFetchRequest<NSManagedObject>(entityName: "Note"))

        #expect(records.first?.value(forKey: "content") as? String == "kept")
        #expect(records.first?.value(forKey: "syncedTitle") == nil)
        #expect(records.first?.value(forKey: "sentFavorite") == nil)
    }

    @Test("Conflict choices")
    func choices() {
        func fields(_ content: String, favorite: Bool = false) -> EditableFields {
            var note = NoteStruct(dictionary: json(content, etag: ""))
            note.favorite = favorite
            return EditableFields(note)
        }
        #expect(UpdateConflict.resolve(local: fields("a"), server: fields("a"), baseEtag: "v1", baseModified: 1, serverModified: 2) == .adoptServer)
        #expect(UpdateConflict.resolve(local: fields("a", favorite: true), server: fields("a"), baseEtag: "v1", baseModified: 1, serverModified: 2) == .sendAgain)
        #expect(UpdateConflict.resolve(local: fields("a"), server: fields("b"), baseEtag: "v1", baseModified: 2, serverModified: 2) == .keepBoth)
        #expect(UpdateConflict.resolve(local: fields("a"), server: fields("b"), baseEtag: "", baseModified: 1, serverModified: 2) == .keepBoth)
    }

    @Test("The editor never writes its old text over a newer one")
    func editorChanges() {
        #expect(EditorChange.between(shown: "old", loaded: "old", stored: "new") == .reload)
        #expect(EditorChange.between(shown: "typed", loaded: "old", stored: "old") == .save)
        #expect(EditorChange.between(shown: "typed", loaded: "old", stored: "new") == .keepBoth)
        #expect(EditorChange.between(shown: "same", loaded: "old", stored: "same") == .unchanged)

        // The screen already shows the server's text when the editor moves to the copy.
        #expect(EditorChange.textAfterAdopting(shown: "server", loaded: "server", copy: "mine") == "mine")
        #expect(EditorChange.textAfterAdopting(shown: "mine, more", loaded: "mine", copy: "mine") == "mine, more")
    }
}
