// SPDX-FileCopyrightText: Nextcloud GmbH
// SPDX-FileCopyrightText: 2019 Peter Hedlund
// SPDX-FileCopyrightText: 2026 Milen Pivchev
// SPDX-License-Identifier: BSD-2-Clause AND GPL-3.0-or-later

import CoreData
import Foundation

extension Note {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<Note> {
        NSFetchRequest<Note>(entityName: "Note")
    }

    @NSManaged public var addNeeded: Bool
    @NSManaged public var category: String
    @NSManaged public var content: String
    @NSManaged public var deleteNeeded: Bool
    @NSManaged public var error: Bool
    @NSManaged public var errorMessage: String?
    @NSManaged public var etag: String
    @NSManaged public var favorite: Bool
    @NSManaged public var guid: String?
    @NSManaged public var id: Int64
    @NSManaged public var modified: Double
    @NSManaged public var readOnly: Bool
    /// Values sent without a reply yet, see ``Note/rememberSent(_:)``. Title and category can hold several.
    @NSManaged public var sentCategory: String?
    @NSManaged public var sentFavorite: NSNumber?
    @NSManaged public var sentTitle: String?
    /// The title, category and favorite the server last had, see ``Note/syncedMetadata``.
    @NSManaged public var syncedCategory: String?
    @NSManaged public var syncedFavorite: Bool
    @NSManaged public var syncedTitle: String?
    @NSManaged public var title: String
    @NSManaged public var updateNeeded: Bool
}

extension Note: NoteProtocol {}
