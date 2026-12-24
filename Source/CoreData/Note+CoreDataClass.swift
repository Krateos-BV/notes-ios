// SPDX-FileCopyrightText: 2018 Peter Hedlund
// SPDX-License-Identifier: BSD-2-Clause

import Foundation
import CoreData

@objc(Note)
public class Note: NSManagedObject {

    static private let entityName = "Note"

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        self.id = -1
        self.guid = UUID().uuidString
        self.content = ""
        self.category = ""
        self.addNeeded = true
        self.updateNeeded = false
        self.deleteNeeded = false
        self.modified = Date().timeIntervalSince1970
    }

    public override func willSave() {
        super.willSave()
        guard !isDeleted else { return }

        if !addNeeded && !updateNeeded {
            // No local change: this is what the server has.
            syncedMetadata = NoteMetadata(title: title, category: category, favorite: favorite)
            forgetSent()
        } else if syncedMetadata == nil {
            // Synced before these values were stored and now changed for the first time: the last saved ones.
            let saved = committedValues(forKeys: ["title", "category", "favorite", "addNeeded", "updateNeeded"])
            if saved["addNeeded"] as? Bool == false, saved["updateNeeded"] as? Bool == false,
               let title = saved["title"] as? String, let category = saved["category"] as? String,
               let favorite = saved["favorite"] as? Bool {
                syncedMetadata = NoteMetadata(title: title, category: category, favorite: favorite)
            }
        }
    }

    ///
    /// The title, category and favorite the server last had, to tell which of them were changed here.
    /// `nil` if unknown.
    ///
    var syncedMetadata: NoteMetadata? {
        get {
            guard let syncedTitle, let syncedCategory else { return nil }
            return NoteMetadata(title: syncedTitle, category: syncedCategory, favorite: syncedFavorite)
        }
        set {
            // Only real changes: assigning inside `willSave()` would otherwise call it again without end.
            guard newValue != syncedMetadata else { return }
            syncedTitle = newValue?.title
            syncedCategory = newValue?.category
            syncedFavorite = newValue?.favorite ?? false
        }
    }

    ///
    /// Take over the title, category and favorite changed elsewhere, keeping those changed here since `base`.
    ///
    func takeMetadata(of server: NoteProtocol, base: NoteMetadata?) {
        let merged = NoteMetadata(self).merging(server: NoteMetadata(server), base: base)
        title = merged.title
        category = merged.category
        favorite = merged.favorite
        syncedMetadata = NoteMetadata(server)
        forgetSent()
    }

    ///
    /// Note the changes about to be sent: the server can apply them and the reply still get lost. Every title and
    /// category sent stays noted until the server confirms one, as any of them can be what it applied (XEN-629).
    /// A value equal to the synced one adds nothing, which is what taking a change back looks like (XEN-626).
    ///
    func rememberSent(_ metadata: NoteMetadata) {
        guard let base = syncedMetadata else { return }
        if metadata.title != base.title {
            sentTitle = Self.adding(metadata.title, to: sentTitle)
        }
        if metadata.category != base.category {
            sentCategory = Self.adding(metadata.category, to: sentCategory)
        }
        // Only two values, and one of them is the synced one.
        if metadata.favorite != base.favorite {
            sentFavorite = NSNumber(value: metadata.favorite)
        }
    }

    ///
    /// The base to merge with `server`. A value the server has because this device sent it was not changed elsewhere.
    ///
    func syncedMetadata(matching server: NoteProtocol) -> NoteMetadata? {
        guard var base = syncedMetadata else { return nil }
        if Self.values(in: sentTitle).contains(server.title) {
            base.title = server.title
        }
        if Self.values(in: sentCategory).contains(server.category) {
            base.category = server.category
        }
        if server.favorite == sentFavorite?.boolValue {
            base.favorite = server.favorite
        }
        return base
    }

    /// Separates the values in `sentTitle` and `sentCategory`: a control character, which no file or folder name has.
    private static let sentSeparator = "\u{1F}"

    private static func values(in sent: String?) -> [String] {
        sent?.components(separatedBy: sentSeparator) ?? []
    }

    private static func adding(_ value: String, to sent: String?) -> String {
        var list = values(in: sent)
        if !list.contains(value) {
            list.append(value)
        }
        return list.joined(separator: sentSeparator)
    }

    private func forgetSent() {
        // Only real changes, for the same reason as in the `syncedMetadata` setter.
        if sentTitle != nil { sentTitle = nil }
        if sentCategory != nil { sentCategory = nil }
        if sentFavorite != nil { sentFavorite = nil }
    }

    @objc var sectionName: String {
        if self.category.isEmpty {
            return Constants.noCategory
        } else {
            return self.category
        }
    }

    static func all() -> [Note]? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        let property = "deleteNeeded"
        request.predicate = NSPredicate(format: "%K == %@", property, NSNumber(value: false))
        var noteList = [Note]()
        do {
            let results  = try NotesData.mainThreadContext.fetch(request)
            for record in results {
                noteList.append(record)
            }
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return noteList
    }

    static func starred() -> [Note]? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        let predicate1 = NSPredicate(format: "favorite == %@", NSNumber(value: true))
        let property = "deleteNeeded"
        let predicate2 = NSPredicate(format: "%K == %@", property, NSNumber(value: false))
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate1, predicate2])
        do {
            return try NotesData.mainThreadContext.fetch(request)
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return nil
    }

    static func categories() -> [String]? {
        if let notes = Note.all() {
            let rawCategories = notes.compactMap({ (note) -> String? in
                return note.category
            })
            return Array(Set(rawCategories)).sorted()
        }
        return nil
    }
        
    static func notes(property: String) -> [Note]? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        request.predicate = NSPredicate(format: "%K == %@", property, NSNumber(value: true))
        do {
            return try NotesData.mainThreadContext.fetch(request)
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return nil
    }

    static func notes(category: String) -> [Note]? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        let predicate1 = NSPredicate(format: "category == %@", category)
        let property = "deleteNeeded"
        let predicate2 = NSPredicate(format: "%K == %@", property, NSNumber(value: false))
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate1, predicate2])
        do {
            return try NotesData.mainThreadContext.fetch(request)
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return nil
    }

    static func note(id: Int32) -> Note? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        let predicate = NSPredicate(format: "id == %d", id)
        request.predicate = predicate
        request.fetchLimit = 1
        do {
            let results  = try NotesData.mainThreadContext.fetch(request)
            return results.first
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return nil
    }
    
    static func note(guid: String) -> Note? {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        let predicate = NSPredicate(format: "guid == %@", guid)
        request.predicate = predicate
        request.fetchLimit = 1
        do {
            let results  = try NotesData.mainThreadContext.fetch(request)
            return results.first
        } catch let error as NSError {
            print("Could not fetch \(error), \(error.userInfo)")
        }
        return nil
    }

    static func update(notes: [NoteProtocol]) {
        NotesData.mainThreadContext.performAndWait {
            let request: NSFetchRequest<Note> = Note.fetchRequest()
            do {
                for note in notes {
                    let predicate: NSPredicate
                    if note.id >= 0 {
                        predicate = NSPredicate(format: "id == %d", note.id)
                    } else {
                        predicate = NSPredicate(format: "guid == %@", note.guid ?? "")
                    }
                    request.predicate = predicate
                    let records = try NotesData.mainThreadContext.fetch(request)
                    if let existingRecord = records.first {
                        existingRecord.guid = note.guid
                        existingRecord.category = note.category
                        existingRecord.content = note.content
                        existingRecord.title = note.title
                        existingRecord.favorite = note.favorite
                        existingRecord.readOnly = note.readOnly
                        existingRecord.modified = note.modified
                        existingRecord.etag = note.etag
                        existingRecord.addNeeded = note.addNeeded
                        existingRecord.updateNeeded = note.updateNeeded
                        existingRecord.deleteNeeded = note.deleteNeeded
                    } else {
                        let newRecord = NSEntityDescription.insertNewObject(forEntityName: Note.entityName, into: NotesData.mainThreadContext) as! Note
                        newRecord.guid = note.guid
                        newRecord.category = note.category
                        newRecord.content = note.content
                        if note.id > 0 {
                            newRecord.id = note.id
                            newRecord.addNeeded = false
                        } else {
                            newRecord.addNeeded = true
                        }
                        newRecord.title = note.title
                        newRecord.favorite = note.favorite
                        newRecord.readOnly = note.readOnly
                        newRecord.modified = note.modified
                        newRecord.etag = note.etag
                        newRecord.updateNeeded = note.updateNeeded
                        newRecord.deleteNeeded = note.deleteNeeded
                    }
                }
                try NotesData.mainThreadContext.save()
            } catch let error as NSError {
                print("Could not fetch \(error), \(error.userInfo)")
            }
        }
    }

    static func update(note: NoteProtocol) -> Note? {
        var result: Note?
        NotesData.mainThreadContext.performAndWait {
            let request: NSFetchRequest<Note> = Note.fetchRequest()
            do {
                let predicate: NSPredicate
                if note.id >= 0 {
                    predicate = NSPredicate(format: "id == %d", note.id)
                } else {
                    predicate = NSPredicate(format: "guid == %@", note.guid ?? "")
                }
                request.predicate = predicate
                let records = try NotesData.mainThreadContext.fetch(request)
                if let existingRecord = records.first {
                    existingRecord.guid = note.guid
                    existingRecord.category = note.category
                    existingRecord.content = note.content
                    existingRecord.title = note.title
                    existingRecord.favorite = note.favorite
                    existingRecord.readOnly = note.readOnly
                    existingRecord.modified = note.modified
                    existingRecord.etag = note.etag
                    existingRecord.addNeeded = note.addNeeded
                    existingRecord.updateNeeded = note.updateNeeded
                    existingRecord.deleteNeeded = note.deleteNeeded
                    result = existingRecord
                } else {
                    let newRecord = NSEntityDescription.insertNewObject(forEntityName: Note.entityName, into: NotesData.mainThreadContext) as! Note
                    newRecord.guid = note.guid
                    newRecord.category = note.category
                    newRecord.content = note.content
                    if note.id > 0 {
                        newRecord.id = note.id
                        newRecord.addNeeded = false
                    } else {
                        newRecord.addNeeded = true
                    }
                    newRecord.title = note.title
                    newRecord.favorite = note.favorite
                    newRecord.readOnly = note.readOnly
                    newRecord.modified = note.modified
                    newRecord.etag = note.etag
                    newRecord.updateNeeded = note.updateNeeded
                    newRecord.deleteNeeded = note.deleteNeeded
                    result = newRecord
                }
                try NotesData.mainThreadContext.save()
            } catch let error as NSError {
                print("Could not fetch \(error), \(error.userInfo)")
            }
        }
        return result
    }

    ///
    /// Server ids of the notes with local changes which have not reached the server yet.
    ///
    static func pendingIds() -> Set<Int64> {
        let request: NSFetchRequest<Note> = self.fetchRequest()
        request.predicate = NSPredicate(format: "addNeeded == YES OR updateNeeded == YES OR deleteNeeded == YES")
        let results = (try? NotesData.mainThreadContext.fetch(request)) ?? []
        return Set(results.map({ $0.id }).filter({ $0 > 0 }))
    }

    ///
    /// Apply notes fetched from the server. Notes with unpushed local changes keep them until they are pushed (XEN-213).
    ///
    static func merge(remote notes: [NoteProtocol]) {
        NotesData.mainThreadContext.performAndWait {
            let pending = pendingIds()
            update(notes: notes.filter { !pending.contains($0.id) })
        }
    }

    ///
    /// Keep both sides of a conflict: `content`, the local text, goes into a new note which still has to be added
    /// to the server. With `server`, the existing note takes the server's version. Saved in one step.
    ///
    static func copy(of note: Note, content: String, replacingWith server: NoteStruct? = nil) -> Note? {
        var result: Note?
        NotesData.mainThreadContext.performAndWait {
            let copy = NSEntityDescription.insertNewObject(forEntityName: entityName, into: NotesData.mainThreadContext) as! Note
            copy.title = conflictTitle(note.title, date: Date())
            copy.content = content
            copy.category = note.category
            copy.favorite = note.favorite

            if let server {
                note.title = server.title
                note.content = server.content
                note.category = server.category
                note.favorite = server.favorite
                note.readOnly = server.readOnly
                note.modified = server.modified
                note.etag = server.etag
                note.updateNeeded = false
            }

            do {
                try NotesData.mainThreadContext.save()
                result = copy
            } catch let error as NSError {
                print("Could not save conflict copy \(error), \(error.userInfo)")
            }
        }
        return result
    }

    /// The title is the file name on the server, so the date has no colons or slashes.
    static func conflictTitle(_ title: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let format = NSLocalizedString("%@ (conflict %@)", comment: "Title of the second note kept after a conflict: original title, date and time")
        return String(format: format, title, formatter.string(from: date))
    }

    static func delete(note: NoteProtocol) {
        NotesData.mainThreadContext.performAndWait {
            let request: NSFetchRequest<Note> = Note.fetchRequest()
            do {
                let predicate: NSPredicate
                if note.id >= 0 {
                    predicate = NSPredicate(format: "id == %d", note.id)
                } else {
                    predicate = NSPredicate(format: "guid == %@", note.guid ?? "")
                }
                request.predicate = predicate
                let records = try NotesData.mainThreadContext.fetch(request)
                if let existingRecord = records.first {
                    NotesData.mainThreadContext.delete(existingRecord)
                    try NotesData.mainThreadContext.save()
                }
            } catch let error as NSError {
                print("Could not perform deletion \(error), \(error.userInfo)")
            }
        }
    }

    static func delete(ids: [Int64]) {
        NotesData.mainThreadContext.performAndWait {
            let request = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
            let predicate = NSPredicate(format: "id IN %@", ids)
            request.predicate = predicate
            let deleteRequest = NSBatchDeleteRequest(fetchRequest: request )
            do {
                try NotesData.mainThreadContext.executeAndMergeChanges(using: deleteRequest)
            } catch let error as NSError {
                print("Could not perform deletion \(error), \(error.userInfo)")
            }
        }
    }

    static func reset() {
        NotesData.mainThreadContext.performAndWait {
            let request = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
            let deleteRequest = NSBatchDeleteRequest(fetchRequest: request )
            do {
                try NotesData.mainThreadContext.executeAndMergeChanges(using: deleteRequest)
            } catch {
                let updateError = error as NSError
                print("\(updateError), \(updateError.userInfo)")
            }
        }
    }

}
