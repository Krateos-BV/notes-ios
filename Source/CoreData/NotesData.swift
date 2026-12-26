// SPDX-FileCopyrightText: 2019 Peter Hedlund
// SPDX-License-Identifier: BSD-2-Clause

import Foundation
import CoreData

class NotesData {
    private enum MigrationMapping {
        // 2.0 migration: CDNote/cd* -> Note/*
        static let v2EntityRenamingIdentifier = "CDNote"
        static let v2AttributeRenames = [
            "addNeeded": "cdAddNeeded",
            "category": "cdCategory",
            "content": "cdContent",
            "deleteNeeded": "cdDeleteNeeded",
            "error": "cdError",
            "errorMessage": "cdErrorMessage",
            "etag": "cdEtag",
            "favorite": "cdFavorite",
            "guid": "cdGuid",
            "id": "cdId",
            "modified": "cdModified",
            "readOnly": "cdReadOnly",
            "title": "cdTitle",
            "updateNeeded": "cdUpdateNeeded"
        ]
    }

    ///
    /// - Parameters:
    ///     - renamingFromCDNote: Whether the store to open still has the `CDNote` entity.
    ///
    private static func makeManagedObjectModel(renamingFromCDNote: Bool) -> NSManagedObjectModel {
        guard let modelURL = Bundle.main.url(forResource: "Notes", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: modelURL) else {
            fatalError("Unable to load Notes.momd")
        }

        // Only for those stores. Against a later store the identifiers match nothing, so the migration
        // drops `Note` and creates it again, which fails with "table ZNOTE already exists" (XEN-656).
        if renamingFromCDNote, let noteEntity = model.entitiesByName["Note"] {
            noteEntity.renamingIdentifier = MigrationMapping.v2EntityRenamingIdentifier
            for (newName, oldName) in MigrationMapping.v2AttributeRenames {
                noteEntity.propertiesByName[newName]?.renamingIdentifier = oldName
            }
        }

        return model
    }

    
    ///
    /// The container for the notes store, not yet loaded.
    ///
    /// - Parameters:
    ///     - storeURL: Location of the store. `nil` for the default location.
    ///
    private static func hasCDNoteEntity(storeURL: URL) -> Bool {
        // No store yet, or one that cannot be read. Loading it reports the latter.
        let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)
        let hashes = metadata?[NSStoreModelVersionHashesKey] as? [String: Data]

        return hashes?[MigrationMapping.v2EntityRenamingIdentifier] != nil
    }

    static func makePersistentContainer(storeURL: URL? = nil) -> NSPersistentContainer {
        let url = storeURL ?? NSPersistentContainer.defaultDirectoryURL().appendingPathComponent("Notes.sqlite")
        let model = makeManagedObjectModel(renamingFromCDNote: hasCDNoteEntity(storeURL: url))
        let persistentContainer = NSPersistentContainer(name: "Notes", managedObjectModel: model)
        if let storeDescription = persistentContainer.persistentStoreDescriptions.first {
            storeDescription.url = url
            storeDescription.setOption(true as NSNumber, forKey: NSMigratePersistentStoresAutomaticallyOption)
            storeDescription.setOption(true as NSNumber, forKey: NSInferMappingModelAutomaticallyOption)
        }
        return persistentContainer
    }

    static var mainThreadContext: NSManagedObjectContext = {
        let persistentContainer = makePersistentContainer()
        persistentContainer.loadPersistentStores(completionHandler: { store, error in
            print(store.url as Any)
            if let error = error as NSError? {
                // Replace this implementation with code to handle the error appropriately.
                // fatalError() causes the application to generate a crash log and terminate. You should not use this function in a shipping application, although it may be useful during development.
                
                /*
                 Typical reasons for an error here include:
                 * The parent directory does not exist, cannot be created, or disallows writing.
                 * The persistent store is not accessible, due to permissions or data protection when the device is locked.
                 * The device is out of space.
                 * The store could not be migrated to the current model version.
                 Check the error message to determine what the actual problem was.
                 */
                fatalError("Unresolved error \(error), \(error.userInfo)")
            }
        })
        persistentContainer.viewContext.automaticallyMergesChangesFromParent = true
        return persistentContainer.viewContext
    }()
    
}

extension NSManagedObjectContext {
    
    /// Executes the given `NSBatchDeleteRequest` and directly merges the changes to bring the given managed object context up to date.
    ///
    /// - Parameter batchDeleteRequest: The `NSBatchDeleteRequest` to execute.
    /// - Throws: An error if anything went wrong executing the batch deletion.
    public func executeAndMergeChanges(using batchDeleteRequest: NSBatchDeleteRequest) throws {
        batchDeleteRequest.resultType = .resultTypeObjectIDs
        let result = try execute(batchDeleteRequest) as? NSBatchDeleteResult
        let changes: [AnyHashable: Any] = [NSDeletedObjectsKey: result?.result as? [NSManagedObjectID] ?? []]
        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: changes, into: [self])
    }
}
