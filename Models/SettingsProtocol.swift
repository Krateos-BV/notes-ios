// SPDX-FileCopyrightText: 2021 Peter Hedlund
// SPDX-License-Identifier: BSD-2-Clause

import Foundation

enum FileSuffix: Int, CustomStringConvertible, Equatable {
    case txt = 0
    case md = 1

    var description: String {
        switch self {
        case .txt:
            return String(format: NSLocalizedString("Plain Text (%@)", comment: "Plain text file format, the parameter is the file extension"), "*\(suffix)")
        case .md:
            return String(format: NSLocalizedString("Markdown (%@)", comment: "Markdown file format, the parameter is the file extension"), "*\(suffix)")
        }
    }

    var suffix: String {
        switch self {
        case .txt:
            return ".txt"
        case .md:
            return ".md"
        }
    }

}

protocol SettingsProtocol {
    var notesPath: String {get set}
    var fileSuffix: String {get set}
}

struct SettingsStruct: Codable, SettingsProtocol {

    var notesPath: String
    var fileSuffix: String

    enum CodingKeys: String, CodingKey {
        case notesPath
        case fileSuffix
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        notesPath = try values.decodeIfPresent(String.self, forKey: .notesPath) ?? Constants.notesPath
        fileSuffix = try values.decodeIfPresent(String.self, forKey: .fileSuffix) ?? FileSuffix.txt.suffix
    }

    init(notesPath: String, fileSuffix: String) {
        self.notesPath = notesPath
        self.fileSuffix = fileSuffix
    }
}
