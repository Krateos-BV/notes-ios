// SPDX-FileCopyrightText: 2020 Peter Hedlund
// SPDX-License-Identifier: BSD-2-Clause

import Alamofire
import Foundation
import NextcloudKit
import UIKit
import SwiftMessages
import os

typealias SyncCompletionBlock = () -> Void
typealias SyncCompletionBlockWithNote = (_ note: Note?) -> Void

struct ErrorMessage {
    var title: String
    var body: String
}

final class NotesServerTrustPolicyManager: ServerTrustManager {
    override func serverTrustEvaluator(forHost host: String) -> ServerTrustEvaluating? {
        let server = KeychainHelper.server
        if KeychainHelper.allowUntrustedCertificate,
           !host.isEmpty,
           let serverHost = URLComponents(string: server)?.host,
           host == serverHost,
           let certificate = ServerStatus.shared.savedCert(host: host) {
            return PinnedCertificatesTrustEvaluator(certificates: [certificate],
                                                    acceptSelfSignedCertificates: true,
                                                    performDefaultValidation: false,
                                                    validateHost: false)
        } else {
            return DefaultTrustEvaluator()
        }
    }
}

final class LoginRequestInterceptor: RequestInterceptor {

    func adapt(_ urlRequest: URLRequest, for session: Session, completion: @escaping (Result<URLRequest, Error>) -> Void) {
        completion(.success(urlRequest))
    }
    
    func retry(_ request: Request, for session: Session, dueTo error: Error, completion: @escaping (RetryResult) -> Void) {
        guard let _ = request.request?.url else {
            return completion(.doNotRetryWithError(error))
        }
        
        guard request.retryCount <= 1 else {
            return completion(.doNotRetryWithError(error))
        }

        return completion(.doNotRetryWithError(error))
    }

}

final class NoteRequestInterceptor: RequestInterceptor {

    func adapt(_ urlRequest: URLRequest, for session: Session, completion: @escaping (Result<URLRequest, Error>) -> Void) {
        completion(.success(urlRequest))
    }
    
    func retry(_ request: Request, for session: Session, dueTo error: Error, completion: @escaping (RetryResult) -> Void) {
        guard let _ = request.request?.url,
              let afError = error as? AFError else {
            return completion(.doNotRetryWithError(error))
        }

        guard request.retryCount <= 1 else {
            return completion(.doNotRetryWithError(error))
        }

        switch afError.responseCode {
        case 304:
            completion(.doNotRetry)
        case 404:
            completion(.doNotRetryWithError(error))
        case 405:
            completion(.doNotRetryWithError(error))
        case 423: // File lock on server, retry once
            completion(.retryWithDelay(2))
        default:
            completion(.doNotRetryWithError(error))
        }
    }

}

///
/// The parts of a note the user can change, to detect edits made while a request is in flight.
///
struct EditableFields: Equatable {
    let title: String
    let content: String
    let category: String
    let favorite: Bool

    init(_ note: NoteProtocol) {
        title = note.title
        content = note.content
        category = note.category
        favorite = note.favorite
    }

    init(content: String, metadata: NoteMetadata) {
        title = metadata.title
        self.content = content
        category = metadata.category
        favorite = metadata.favorite
    }
}

///
/// What a note has besides its text.
///
struct NoteMetadata: Equatable {
    var title: String
    var category: String
    var favorite: Bool

    init(title: String, category: String, favorite: Bool) {
        self.title = title
        self.category = category
        self.favorite = favorite
    }

    init(_ note: NoteProtocol) {
        self.init(title: note.title, category: note.category, favorite: note.favorite)
    }

    /// Field by field: a value changed here since `base` stays, any other one is the server's.
    /// Without a `base` the local values stay.
    func merging(server: NoteMetadata, base: NoteMetadata?) -> NoteMetadata {
        guard let base else { return self }
        return NoteMetadata(title: title == base.title ? server.title : title,
                            category: category == base.category ? server.category : category,
                            favorite: favorite == base.favorite ? server.favorite : favorite)
    }
}

///
/// What to do when the server refuses a change because the note was changed elsewhere (`412`).
///
enum UpdateConflict: Equatable {
    /// Both sides already agree.
    case adoptServer
    /// Nothing of the server's text would be lost by sending the local change over the server's current version.
    case sendAgain
    /// Both texts differ: the server's stays on the note, the local one is saved as a second note.
    case keepBoth

    static func resolve(local: EditableFields, server: EditableFields, baseEtag: String, baseModified: TimeInterval, serverModified: TimeInterval) -> UpdateConflict {
        if local == server {
            return .adoptServer
        }
        // Notes synced by earlier versions of the app have no `ETag`. They are unchanged on the server if it is not newer.
        if local.content == server.content || (baseEtag.isEmpty && serverModified <= baseModified) {
            return .sendAgain
        }
        return .keepBoth
    }
}

extension Notification.Name {
    /// The object is the note which took the server's version, `userInfo["copy"]` the note holding the local one.
    static let noteConflictCopied = Notification.Name("noteConflictCopied")
}

class NoteSessionManager {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "NoteSessionManager")

    struct NoteError: Error {
        var message: ErrorMessage
    }
    
    enum Result<Note, NoteError> {
        case success(Note?)
        case failure(NoteError)
    }

    typealias SyncHandler = (Result<Note, NoteError>) -> Void

    static let shared = NoteSessionManager()

    private var notesBeingAdded = Set<String>()

    /// An update asked for while another one of the same note was on its way.
    private struct QueuedUpdate {
        var isRequested = false
        var updateModified = false
        var completions: [SyncCompletionBlock] = []
    }

    /// Notes with an update on its way, by id. A second request would carry an outdated `ETag`.
    private var updatesInFlight: [Int64: QueuedUpdate] = [:]
    
    private var session: Session

    class var isConnectedToServer: Bool {
        guard let url = URL(string: KeychainHelper.server),
            let host = url.host else {
            return false
        }
        return NetworkReachabilityManager(host: host)?.isReachable ?? false
    }

    class var isOnline: Bool {
        return NoteSessionManager.isConnectedToServer && !Store.shared.offlineMode
    }
    
    init(configuration: URLSessionConfiguration = .af.default) {
        configuration.timeoutIntervalForResource = 30
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = true
        session = Session(configuration: configuration, serverTrustManager: NotesServerTrustPolicyManager(allHostsMustBeEvaluated: true, evaluators: [:]))
    }

    /// Fetch the server status from `/status.php`.
    func status() async {
        logger.notice("Fetching status...")

        guard let serverUrl = canonicalServerComponents(from: KeychainHelper.server)?.url?.absoluteString else {
            logger.error("Cannot fetch status: server URL is empty or invalid.")
            return
        }

        let (_, result) = await NextcloudKit.shared.getServerStatusAsync(serverUrl: serverUrl)

        switch result {
            case let .success(info):
                KeychainHelper.productVersion = info.version
                KeychainHelper.productName = info.productName
            case let .failure(error):
                logger.error("Error fetching status: \(error.errorDescription, privacy: .public)")
        }
    }

    ///
    /// Fetch the user settings for Nextcloud Notes from the server.
    ///
    /// - Parameters:
    ///     - completion: Optional completion handler to call afterwards.
    ///
    func settings(completion: SyncCompletionBlock? = nil) {
        logger.debug("Fetching notes user settings from server...")

        let router = Router.settings

        session
        .request(router, interceptor: LoginRequestInterceptor())
        .validate(statusCode: 200..<300)
        .validate(contentType: [Router.applicationJson])
        .responseDecodable(of: SettingsStruct.self) { [self] response in
            switch response.result {
                case let .success(result):
                    logger.debug("Successfully received settings from the server (notes path: \"\(result.notesPath)\", file suffix: \"\(result.fileSuffix)\").")

                    switch result.fileSuffix {
                        case FileSuffix.md.suffix:
                            Store.shared.fileExtension = FileSuffix.md
                        case FileSuffix.txt.suffix:
                            Store.shared.fileExtension = FileSuffix.txt
                        default:
                            logger.error("Unexpected file suffix \"\(result.fileSuffix, privacy: .public)\" received in settings, falling back to plain text extension.")
                            Store.shared.fileExtension = FileSuffix.txt
                    }

                    Store.shared.notesPath = result.notesPath
                case let .failure(error):
                    logger.error("Error during settings retrieval: \(error, privacy: .public)")

                    if let urlResponse = response.response {
                        switch urlResponse.statusCode {
                            case 400: // Bad request, endpoint not supported
                                print(error)
                            case 401:
                                let title = NSLocalizedString("Unauthorized", comment: "An error message title")
                                let body = NSLocalizedString("Check username and password.", comment: "An error message")
                                NoteSessionManager.shared.showErrorMessage(message: ErrorMessage(title: title, body: body))
                            default:
                                let message = ErrorMessage(title: NSLocalizedString("Error Getting Settings", comment: "The title of an error message"),
                                                           body: error.localizedDescription)
                                self.showErrorMessage(message: message)
                        }
                    }
            }

            completion?()
        }
    }

    ///
    /// Asynchronous wrapper for ``settings(completion:)``.
    ///
    func settings() async {
        await withCheckedContinuation { continuation in
            settings {
                continuation.resume()
            }
        }
    }

    func updateSettings(completion: SyncCompletionBlock? = nil) {
        logger.debug("Updating notes user settings on server...")

        let router = Router.updateSettings(notesPath: Store.shared.notesPath, fileSuffix: Store.shared.fileExtension.suffix)

        session
        .request(router)
        .validate(statusCode: 200..<300)
        .validate(contentType: [Router.applicationJson])
        .responseData { [self] response in
            switch response.result {
                case .success( _):
                    logger.debug("Successfully updated notes user settings on server.")
                    completion?()
                case let .failure(error):
                    logger.debug("Error while updating notes user settings on server: \(error.localizedDescription, privacy: .public)")

                    if let urlResponse = response.response {
                        switch urlResponse.statusCode {
                            case 400: // Bad request, endpoint not supported
                                print(error)
                            case 401:
                                let title = NSLocalizedString("Unauthorized", comment: "An error message title")
                                let body = NSLocalizedString("Check username and password.", comment: "An error message")
                                NoteSessionManager.shared.showErrorMessage(message: ErrorMessage(title: title, body: body))
                            default:
                                let message = ErrorMessage(title: NSLocalizedString("Error Updating Settings", comment: "The title of an error message"),
                                                           body: error.localizedDescription)
                                self.showErrorMessage(message: message)
                        }
                    }

                    completion?()
            }
        }
    }

    ///
    /// Actually synchronize the notes.
    ///
    func sync(completion: SyncCompletionBlock? = nil) {
        logger.notice("Synchronizing...")

        func deleteOnServer(completion: @escaping SyncCompletionBlock) {
            if let notesToDelete = Note.notes(property: "deleteNeeded"),
                !notesToDelete.isEmpty {
                let group = DispatchGroup()
                
                for note in notesToDelete {
                    group.enter()
                    NoteSessionManager.shared.delete(note: note, completion: {
                        group.leave()
                    })
                }
                
                group.notify(queue: .main) {
                    print("Finished all requests.")
                    completion()
                }
            } else {
                completion()
            }
        }

        func addOnServer(completion: @escaping SyncCompletionBlock) {
            if let notesToAdd = Note.notes(property: "addNeeded"),
                !notesToAdd.isEmpty {
                let group = DispatchGroup()
                
                for note in notesToAdd {
                    if let guid = note.guid,
                        notesBeingAdded.contains(guid) {
                        continue
                    }
                    
                    group.enter()
                    self.addToServer(note: note) { _ in
                        group.leave()
                    }
                }
                
                group.notify(queue: .main) {
                    print("Finished all requests.")
                    completion()
                }
            } else {
                completion()
            }
        }

        func updateOnServer(completion: @escaping SyncCompletionBlock) {
            if let notesToUpdate = Note.notes(property: "updateNeeded"),
                !notesToUpdate.isEmpty {
                let group = DispatchGroup()

                for note in notesToUpdate {
                    group.enter()
                    NoteSessionManager.shared.update(note: note, completion: {
                        group.leave()
                    })
                }

                group.notify(queue: .main) {
                    print("Finished all requests.")
                    completion()
                }
            } else {
                completion()
            }
        }

        deleteOnServer {
            addOnServer {
                updateOnServer {
                    let router = Router.allNotes(exclude: "")
                    // A note uploaded while the list is in flight is missing from the response but not deleted.
                    let idsBeforeRequest = Set((Note.all() ?? []).map({ $0.id }).filter({ $0 > 0 }))
                    self.session
                        .request(router, interceptor: NoteRequestInterceptor())
                        .validate(statusCode: 200..<300)
                        .validate(contentType: [Router.applicationJson])
                        .responseJSON(completionHandler: { response in
                            switch response.result {
                            case let .success(json):
                                if let allHeaders = response.response?.allHeaderFields {
                                    if let lmIndex = allHeaders.index(forKey: "Last-Modified"),
                                        let lastModifiedString = allHeaders[lmIndex].value as? String {
                                        let dateFormatter = DateFormatter()
                                        dateFormatter.dateFormat = "EEEE, dd LLL yyyy HH:mm:ss zzz"
                                        let lastModifiedDate = dateFormatter.date(from: lastModifiedString) ?? Date.distantPast
                                        KeychainHelper.lastModified = Int(lastModifiedDate.timeIntervalSince1970)
                                    }
                                    if let etagIndex = allHeaders.index(forKey: "Etag"),
                                        let etag = allHeaders[etagIndex].value as? String {
                                        KeychainHelper.eTag = etag
                                    }
                                }
                                if let jsonArray = json as? Array<[String: Any]> {
                                    print(jsonArray)
                                    if let serverIds = jsonArray.map( { $0["id"] }) as? [Int64] {
                                        let deletedOnServer = idsBeforeRequest.subtracting(Set(serverIds))
                                        if !deletedOnServer.isEmpty {
                                            // A note with an unsent edit stays: sending it adds it to the server again.
                                        Note.delete(ids: Array(deletedOnServer.subtracting(Note.pendingIds())))
                                        }
                                    }
                                    let filteredDicts = jsonArray.filter({ $0.keys.count > 1 })
                                    if !filteredDicts.isEmpty {
                                        var notes = [NoteStruct]()
                                        for noteDict in filteredDicts {
                                            notes.append(NoteStruct(dictionary: noteDict))
                                        }
                                        Note.merge(remote: notes)
                                    }
                                }
                            case let .failure(error):
                                if error.isResponseValidationError {
                                    switch error.responseCode {
                                    case 304:
                                        self.logger.notice("Remote notes did not change.")
                                        break
                                    default:
                                        let message = ErrorMessage(title: NSLocalizedString("Error Syncing Notes", comment: "The title of an error message"),
                                                                   body: error.localizedDescription)
                                        self.showErrorMessage(message: message)
                                    }
                                } else if error.isRequestRetryError {
                                    let message = ErrorMessage(title: NSLocalizedString("Error Syncing Notes", comment: "The title of an error message"),
                                                               body: NSLocalizedString("The server request timed out", comment: "An error message"))
                                    self.showErrorMessage(message: message)
                                } else {
                                    let message = ErrorMessage(title: NSLocalizedString("Error Syncing Notes", comment: "The title of an error message"),
                                                               body: error.localizedDescription)
                                    self.showErrorMessage(message: message)
                                }
                            }
                            completion?()
                        })
                }
            }
        }
    }

    ///
    /// Asynchronous wrapper for ``sync(completion:)``
    ///
    func sync() async {
        await withCheckedContinuation { continuation in
            sync {
                continuation.resume()
            }
        }
    }

    func add(content: String, category: String, favorite: Bool? = false, completion: SyncCompletionBlockWithNote? = nil) {
        logger.notice("Adding note...")

        let note = NoteStruct(content: content, category: category, favorite: favorite ?? false)
        if  let incoming = Note.update(note: note) { //addNeeded defaults to true
            self.add(note: incoming, completion: completion)
        }
    }

    func add(note: Note, completion: SyncCompletionBlockWithNote? = nil) {
        if NoteSessionManager.isOnline {
            addToServer(note: note) { [weak self] result in
                switch result {
                case .success(let newNote):
                    completion?(newNote)
                case .failure(let error):
                    Task { @MainActor in
                        self?.showErrorMessage(message: error.message)
                    }
                    completion?(note)
                }
            }
        } else {
            completion?(note)
        }
    }

    func addToServer(note: Note, handler: @escaping SyncHandler) {
        let newNote = note
        // Notes taken from the note list have none. It marks the note as being added.
        if newNote.guid == nil {
            newNote.guid = UUID().uuidString
        }
        var result: Note?
        let parameters: Parameters = ["title": note.title as Any,
                                      "content": note.content as Any,
                                      "category": note.category as Any,
                                      "modified": note.modified,
                                      "favorite": note.favorite]
        let router = Router.createNote(parameters: parameters)
        if let guid = newNote.guid {
            notesBeingAdded.insert(guid)
        }
        let sent = EditableFields(note)
        session
            .request(router, interceptor: NoteRequestInterceptor())
            .validate(statusCode: 200..<300)
            .validate(contentType: [Router.applicationJson])
            .responseDecodable(of: NoteStruct.self) { response in
                if let guid = newNote.guid {
                    self.notesBeingAdded.remove(guid)
                }
                switch response.result {
                case let .success(note):
                    newNote.id = note.id
                    newNote.addNeeded = false
                    newNote.etag = note.etag
                    if EditableFields(newNote) == sent {
                        newNote.modified = note.modified
                        newNote.title = note.title
                        newNote.content = note.content
                        newNote.category = note.category
                        newNote.updateNeeded = false
                    } else {
                        newNote.updateNeeded = true
                        newNote.takeMetadata(of: note, base: NoteMetadata(title: sent.title, category: sent.category, favorite: sent.favorite))
                    }
                    result = Note.update(note: newNote)
                    handler(.success(result))
                case let .failure(error):
                    let message = ErrorMessage(title: NSLocalizedString("Error Adding Note", comment: "The title of an error message"),
                                               body: error.localizedDescription)
                    handler(.failure(NoteError(message: message)))
                }
        }
    }

    func get(note: NoteProtocol, completion: SyncCompletionBlock? = nil) {
        logger.notice("Getting note...")

        guard !note.addNeeded, !note.updateNeeded, !note.deleteNeeded, NoteSessionManager.isOnline else {
            completion?()
            return
        }
        let router = Router.getNote(id: Int(note.id), exclude: "", etag: note.etag)
        let validStatusCode = KeychainHelper.notesApiVersion == Router.defaultApiVersion ? 200..<300 : 200..<201
        session
            .request(router)
            .validate(statusCode: validStatusCode)
            .validate(contentType: [Router.applicationJson])
            .responseDecodable(of: NoteStruct.self) { response in
                switch response.result {
                case let .success(note):
                    Note.merge(remote: [note])
                case let .failure(error):
                    if let urlResponse = response.response {
                        switch urlResponse.statusCode {
                        case 304:
                            // Not modified. Do nothing.
                            break
                        case 400:
                            print(error)
                        case 404:
                            if let guid = note.guid,
                                let dbNote = Note.note(guid: guid) {
                                self.add(note: dbNote, completion: nil)
                            }
                        default:
                            let message = ErrorMessage(title: NSLocalizedString("Error Getting Note", comment: "The title of an error message"),
                                                       body: error.localizedDescription)
                            self.showErrorMessage(message: message)
                        }
                    }
                }
                completion?()
        }
    }

    func update(note: NoteProtocol, updateModified: Bool = true, completion: SyncCompletionBlock? = nil) {
        logger.notice("Updating note...")

        var incoming = note
        incoming.updateNeeded = true
        // Saved before sending, so the edit is not lost if the app is closed while the request is in flight.
        guard let stored = Note.update(note: incoming), NoteSessionManager.isOnline else {
            completion?()
            return
        }

        // An addition already on its way notices the change itself.
        let isBeingAdded = stored.guid.map({ notesBeingAdded.contains($0) }) ?? false
        let id = stored.id

        if stored.addNeeded {
            // Not on the server yet, so there is nothing to update.
            if isBeingAdded {
                completion?()
            } else {
                add(note: stored) { _ in completion?() }
            }
            return
        }

        if var queued = updatesInFlight[id] {
            queued.isRequested = true
            queued.updateModified = queued.updateModified || updateModified
            if let completion {
                queued.completions.append(completion)
            }
            updatesInFlight[id] = queued
            return
        }

        // Deleted elsewhere and on its way back to the server: its old id is gone.
        if isBeingAdded {
            completion?()
            return
        }

        updatesInFlight[id] = QueuedUpdate()
        updateOnServer(stored, updateModified: updateModified) { [weak self] result in
            let queued = self?.updatesInFlight.removeValue(forKey: id)
            let completions = [completion].compactMap({ $0 }) + (queued?.completions ?? [])

            switch result {
            case .success( _):
                if let self, let queued, queued.isRequested, stored.managedObjectContext != nil, !stored.isDeleted, stored.updateNeeded {
                    self.update(note: stored, updateModified: queued.updateModified) {
                        completions.forEach({ $0() })
                    }
                    return
                }
            case .failure(let error):
                Task { @MainActor in
                    self?.showErrorMessage(message: error.message)
                }
            }
            completions.forEach({ $0() })
        }
    }
    
    ///
    /// What to tell the user when the server rejects a change. A locked note (`423`) is open somewhere else: the
    /// change stays pending and a later sync pushes it, so say that instead of the retry error chain (XEN-605).
    ///
    nonisolated static func updateFailureMessage(statusCode: Int?, error: String) -> ErrorMessage {
        if statusCode == 423 {
            return ErrorMessage(title: NSLocalizedString("Note Is Open Elsewhere", comment: "The title of an error message"),
                                body: NSLocalizedString("Your changes are kept on this device and will be saved later.", comment: "An error message"))
        }
        return ErrorMessage(title: NSLocalizedString("Error Updating Note", comment: "The title of an error message"),
                            body: error)
    }

    ///
    /// Whether a change the server rejected is given up. Only a read-only note's is: a `403` can also come
    /// from a temporary block in front of the server, and then the edit must stay pending (XEN-213).
    ///
    nonisolated static func discardsRejectedChange(statusCode: Int, readOnly: Bool) -> Bool {
        statusCode == 403 && readOnly
    }

    fileprivate func updateOnServer(_ local: Note, updateModified: Bool, isRetry: Bool = false, handler: @escaping SyncHandler) {
        // Metadata-only changes (e.g. toggling favorite) keep the existing modification date so the note does
        // not jump to the top of a date-sorted list and the row is not re-sorted a second time after the sync.
        let modified = updateModified ? Date().timeIntervalSince1970 : local.modified
        let parameters: Parameters = ["title": local.title as Any,
                                      "content": local.content as Any,
                                      "category": local.category as Any,
                                      "modified": modified as Any,
                                      "favorite": local.favorite]
        let router = Router.updateNote(id: Int(local.id), etag: local.etag, paramters: parameters)
        let sent = EditableFields(local)
        // Saved before sending, so it is still known if the app is closed before the reply arrives.
        local.rememberSent(NoteMetadata(local))
        Note.update(notes: [local])
        session
            .request(router, interceptor: NoteRequestInterceptor())
            .validate(statusCode: 200..<300)
            .validate(contentType: [Router.applicationJson])
            .responseDecodable(of: NoteStruct.self) { response in
                // Logged out or deleted while the request was on its way.
                guard local.managedObjectContext != nil, !local.isDeleted else {
                    handler(.success(nil))
                    return
                }

                switch response.result {
                case let .success(note):
                    if EditableFields(local) == sent {
                        var server = note
                        server.guid = local.guid
                        Note.update(notes: [server])
                    } else {
                        // Edited again in the meantime: the next update builds on what the server has now.
                        local.etag = note.etag
                        local.modified = note.modified
                        local.takeMetadata(of: note, base: NoteMetadata(title: sent.title, category: sent.category, favorite: sent.favorite))
                        Note.update(notes: [local])
                    }
                    handler(.success(nil))
                case let .failure(error):
                    Note.update(notes: [local])
                    let message = NoteSessionManager.updateFailureMessage(statusCode: response.response?.statusCode,
                                                                          error: error.localizedDescription)
                    switch response.response?.statusCode {
                    case 404?, 405?:
                        // Done when the note is back on the server, so nothing is sent to the old id meanwhile.
                        self.add(note: local) { _ in handler(.success(nil)) }
                    case 412?:
                        guard let data = response.data,
                              let server = try? JSONDecoder().decode(NoteStruct.self, from: data) else {
                            handler(.failure(NoteError(message: message)))
                            return
                        }
                        // What the phone did not change is the server's, so it is not sent back over it.
                        let base = local.syncedMetadata(matching: server)
                        let merged = NoteMetadata(local).merging(server: NoteMetadata(server), base: base)
                        switch UpdateConflict.resolve(local: EditableFields(content: local.content, metadata: merged), server: EditableFields(server),
                                                      baseEtag: local.etag, baseModified: local.modified, serverModified: server.modified) {
                        case .adoptServer:
                            var server = server
                            server.guid = local.guid
                            Note.update(notes: [server])
                            handler(.success(nil))
                        case .sendAgain:
                            // Changed yet again in between: stays pending for the next sync.
                            guard !isRetry else {
                                handler(.failure(NoteError(message: message)))
                                return
                            }
                            local.takeMetadata(of: server, base: base)
                            local.etag = server.etag
                            Note.update(notes: [local])
                            self.updateOnServer(local, updateModified: updateModified, isRetry: true, handler: handler)
                        case .keepBoth:
                            let copy = Note.copy(of: local, content: local.content, replacingWith: server)
                            self.announce(conflictCopy: copy, of: local)
                            handler(.success(nil))
                        }
                    case 403? where NoteSessionManager.discardsRejectedChange(statusCode: 403, readOnly: local.readOnly):
                        local.updateNeeded = false
                        local.etag = ""
                        Note.update(notes: [local])
                        handler(.failure(NoteError(message: message)))
                    default:
                        handler(.failure(NoteError(message: message)))
                    }
                }
        }
    }

    ///
    /// Upload the second note made for a conflict and tell the user and the editor about it.
    ///
    func announce(conflictCopy copy: Note?, of note: Note) {
        guard let copy else { return }

        NotificationCenter.default.post(name: .noteConflictCopied, object: note, userInfo: ["copy": copy])
        let title = NSLocalizedString("Note Changed Elsewhere", comment: "The title of an error message")
        let format = NSLocalizedString("Both versions are kept. Yours was saved as \"%@\".", comment: "An error message, the parameter is a note title")
        let message = ErrorMessage(title: title, body: String(format: format, copy.title))
        Task { @MainActor in
            self.showErrorMessage(message: message)
        }
        add(note: copy, completion: nil)
    }
    
    func delete(note: NoteProtocol, completion: SyncCompletionBlock? = nil) {
        logger.notice("Deleting note...")

        var incoming = note
        incoming.deleteNeeded = true
        if incoming.addNeeded {
            Note.delete(note: incoming)
            completion?()
        } else if NoteSessionManager.isOnline {
            deleteOnServer(incoming) { [weak self] result in
                switch result {
                case .success( _):
                    completion?()
                case .failure(let error):
                    Task { @MainActor in
                        self?.showErrorMessage(message: error.message)
                    }
                    completion?()
                }
            }
        } else {
            Note.update(notes: [incoming])
            completion?()
        }
    }

    fileprivate func deleteOnServer(_ note: NoteProtocol, handler: @escaping SyncHandler) {
        let router = Router.deleteNote(id: Int(note.id))
        session
            .request(router, interceptor: NoteRequestInterceptor())
            .validate(statusCode: 200..<300)
            .responseData { (response) in
                switch response.result {
                case .success:
                    Note.delete(note: note)
                    handler(.success(nil))
                case .failure(let error):
                    var message = ErrorMessage(title: NSLocalizedString("Error Deleting Note", comment: "The title of an error message"),
                                               body: error.localizedDescription)
                    if let urlResponse = response.response {
                        switch urlResponse.statusCode {
                        case 404:
                            //Note doesn't exist on the server but we are obviously
                            //trying to delete it, so let's do that.
                            Note.delete(note: note)
                            handler(.success(nil))
                        case 423:
                            message.body = NSLocalizedString("Unable to delete locked file on server", comment: "")
                            Note.delete(note: note)
                            handler(.failure(NoteError(message: message)))
                        default:
                            Note.update(notes: [note])
                            handler(.failure(NoteError(message: message)))
                        }
                    }
                    if !message.body.isEmpty {
                        self.showErrorMessage(message: message)
                    }
                }
        }
    }

    @MainActor
    func showSyncMessage() {
        #if os(iOS)
        var config = SwiftMessages.defaultConfig
        config.duration = .forever
        config.preferredStatusBarStyle = .default
        config.presentationContext = .viewController(UIApplication.topViewController()!)
        SwiftMessages.show(config: config, viewProvider: {
            let view = MessageView.viewFromNib(layout: .cardView)
            view.configureTheme(.success, iconStyle: .default)
            view.configureDropShadow()
            view.configureContent(title: NSLocalizedString("Success", comment: "A message title"),
                                  body: NSLocalizedString("You are now connected to Notes on your server", comment: "A message"),
                                  iconImage: Icon.success.image,
                                  iconText: nil,
                                  buttonImage: nil,
                                  buttonTitle: NSLocalizedString("Close & Sync", comment: "Title of a button allowing the user to close the login screen and sync with the server"),
                                  buttonTapHandler: { _ in
                                    SwiftMessages.hide()
                                    UIApplication.topViewController()?.dismiss(animated: true, completion: nil)
                                    NotificationCenter.default.post(name: .syncNotes, object: nil)
            })
            return view
        })
        #endif
    }

    @MainActor
    func showErrorMessage(message: ErrorMessage) {
        #if !os(OSX)
        var config = SwiftMessages.defaultConfig
        config.interactiveHide = true
        config.duration = .forever
        config.preferredStatusBarStyle = .default
        SwiftMessages.show(config: config, viewProvider: {
            let view = MessageView.viewFromNib(layout: .cardView)
            view.configureTheme(.error, iconStyle: .default)
            view.configureDropShadow()
            view.button?.isHidden = true
            view.configureContent(title: message.title,
                                  body: message.body,
                                  iconImage: Icon.error.image
            )
            return view
        })
        #endif
    }

}
