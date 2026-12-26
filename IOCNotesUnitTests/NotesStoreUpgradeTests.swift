// SPDX-FileCopyrightText: 2026 Krateos B.V.
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreData
import Testing
@testable import iOCNotes

///
/// XEN-656: the app crashed on every launch after an upgrade, because the store could not be migrated.
///
/// Each test writes a store with a model bundled in the app, as an earlier build did, and opens it the way the app does.
///
@Suite("Notes Store Upgrade Tests", .serialized)
final class NotesStoreUpgradeTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private var storeURL: URL {
        directory.appendingPathComponent("Notes.sqlite")
    }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test("A store from an earlier model version keeps its notes", arguments: ["Notes", "Notes2", "Notes3"])
    func upgradeFromEarlierVersion(version: String) throws {
        try writeStore(version: version, entityName: "Note", attributes: ["title": "Kept", "category": "Work", "content": "Text"])

        let note = try #require(try upgradedNotes().first)

        #expect(note.value(forKey: "title") as? String == "Kept")
        #expect(note.value(forKey: "category") as? String == "Work")
        #expect(note.value(forKey: "content") as? String == "Text")
    }

    @Test("A store with the original CDNote entity keeps its notes")
    func upgradeFromFirstVersion() throws {
        try writeStore(version: "NotesV1", entityName: "CDNote", attributes: ["cdTitle": "Kept", "cdCategory": "Work", "cdContent": "Text", "cdId": 7])

        let note = try #require(try upgradedNotes().first)

        #expect(note.value(forKey: "title") as? String == "Kept")
        #expect(note.value(forKey: "category") as? String == "Work")
        #expect(note.value(forKey: "content") as? String == "Text")
        #expect(note.value(forKey: "id") as? Int == 7)
    }

    private func writeStore(version: String, entityName: String, attributes: [String: Any]) throws {
        let directoryURL = try #require(Bundle.main.url(forResource: "Notes", withExtension: "momd"))
        let model = try #require(NSManagedObjectModel(contentsOf: directoryURL.appendingPathComponent("\(version).mom")))
        // Earlier builds had no save hooks on these attributes; the current `Note` class must not run on the old model.
        model.entities.forEach { $0.managedObjectClassName = NSStringFromClass(NSManagedObject.self) }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let note = NSEntityDescription.insertNewObject(forEntityName: entityName, into: context)
            note.setValuesForKeys(attributes)
            try context.save()
        }
        try coordinator.remove(store)
    }

    private func upgradedNotes() throws -> [NSManagedObject] {
        let container = NotesData.makePersistentContainer(storeURL: storeURL)
        var failure: Error?
        container.loadPersistentStores { _, error in failure = error }
        if let failure {
            throw failure
        }
        return try container.viewContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "Note"))
    }
}
