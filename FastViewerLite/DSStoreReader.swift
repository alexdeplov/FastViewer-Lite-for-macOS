//
//  DSStoreReader.swift
//  FastViewer
//
//  Created by Alexander Deplov on 27.01.26.
//

import Foundation

/// Sort orders that Finder can apply to a folder
enum FinderSortOrder {
    case name
    case dateModified
    case dateCreated
    case dateAdded
    case size
    case kind

    /// Finder's default sort direction when the user first clicks a column.
    /// Name and Kind default ascending (A-Z); dates and size default descending (newest/largest first).
    var finderDefaultAscending: Bool {
        switch self {
        case .name, .kind:
            return true
        case .dateModified, .dateCreated, .dateAdded, .size:
            return false
        }
    }
}

/// Result of reading Finder sort settings from .DS_Store
struct FinderSortSettings {
    var order: FinderSortOrder
    var ascending: Bool
}

/// Reads .DS_Store files to extract Finder's sort column and direction for a directory.
///
/// .DS_Store record structure:
///   - 4 bytes: filename length in UTF-16 characters (big-endian UInt32)
///   - N*2 bytes: filename in UTF-16BE
///   - 4 bytes: structure ID (ASCII, e.g. "lsvC", "lsvp")
///   - 4 bytes: data type (ASCII, e.g. "ustr", "bool")
///   - variable: data payload
///
/// Folder-level settings use filename "." (length=1, UTF-16BE 0x002E).
struct DSStoreReader {

    /// Returns the Finder sort settings for a directory, resolving them the way Finder does:
    ///   1. "." records in the directory's own .DS_Store
    ///   2. the directory's named record in its parent's .DS_Store (Finder often stores
    ///      per-folder view settings there, e.g. for subfolders of ~/Downloads)
    ///   3. Finder's global default view settings (com.apple.finder preferences)
    ///   4. name, ascending
    static func sortSettings(forDirectoryAt directoryURL: URL) -> FinderSortSettings {
        let directory = directoryURL.standardizedFileURL

        if let settings = settingsFromDSStore(
            at: directory.appendingPathComponent(".DS_Store"),
            recordName: "."
        ) {
            return settings
        }

        let folderName = directory.lastPathComponent
        let parentURL = directory.deletingLastPathComponent()
        if !folderName.isEmpty, folderName != "/", parentURL.path != directory.path,
           let data = try? Data(contentsOf: parentURL.appendingPathComponent(".DS_Store")) {
            let bytes = [UInt8](data)
            // Record names may be stored precomposed or decomposed (non-ASCII folder names).
            var names = [folderName]
            for variant in [folderName.precomposedStringWithCanonicalMapping,
                            folderName.decomposedStringWithCanonicalMapping] where !names.contains(variant) {
                names.append(variant)
            }
            for name in names {
                if let found = settings(fromDSStoreBytes: bytes, recordName: name) {
                    return found
                }
            }
        }

        if let settings = finderGlobalDefaultSettings() {
            return settings
        }

        return FinderSortSettings(order: .name, ascending: true)
    }

    /// Parses sort settings for `recordName` ("." for the folder itself) from a .DS_Store file.
    /// Returns nil when the file is missing or holds no view settings for that record.
    static func settingsFromDSStore(at dsStoreURL: URL, recordName: String) -> FinderSortSettings? {
        guard let data = try? Data(contentsOf: dsStoreURL) else { return nil }
        return settings(fromDSStoreBytes: [UInt8](data), recordName: recordName)
    }

    /// Parses sort settings for `recordName` from raw .DS_Store bytes.
    static func settings(fromDSStoreBytes bytes: [UInt8], recordName: String) -> FinderSortSettings? {
        let prefix = recordPrefix(for: recordName)

        // Determine the active view mode so we read the correct sort record.
        // "Nlsv" = list view, "icnv" = icon, "clmv" = column, "Flwv" = gallery
        let viewStyle = extractRecord_vstl(from: bytes, prefix: prefix)
        let listColumn = extractRecord_lsvC(from: bytes, prefix: prefix)
        let listAscending = extractRecord_lsvp(from: bytes, prefix: prefix)

        if viewStyle == "Nlsv", let column = listColumn {
            // List view: sort column + direction stored in lsvC / lsvp
            let order = mapSortColumn(column)
            return FinderSortSettings(order: order, ascending: listAscending ?? order.finderDefaultAscending)
        }

        // Icon / column / gallery view: sort stored as arrangeBy inside icvp plist blob
        if let arrangeBy = extractRecord_icvp_arrangeBy(from: bytes, prefix: prefix) {
            let order = mapSortColumn(arrangeBy)
            return FinderSortSettings(order: order, ascending: order.finderDefaultAscending)
        }

        // View mode unknown or icvp unavailable — fall back to list view settings
        if let column = listColumn {
            let order = mapSortColumn(column)
            return FinderSortSettings(order: order, ascending: listAscending ?? order.finderDefaultAscending)
        }

        return nil
    }

    /// Reads Finder's default view settings ("Use as Defaults") from com.apple.finder preferences.
    private static func finderGlobalDefaultSettings() -> FinderSortSettings? {
        let domain = "com.apple.finder" as CFString
        guard let standard = CFPreferencesCopyAppValue("StandardViewSettings" as CFString, domain)
                as? [String: Any] else {
            return nil
        }
        let viewStyle = CFPreferencesCopyAppValue("FXPreferredViewStyle" as CFString, domain) as? String

        func listSettings() -> FinderSortSettings? {
            let list = (standard["ExtendedListViewSettingsV2"] ?? standard["ListViewSettings"]) as? [String: Any]
            guard let column = list?["sortColumn"] as? String else { return nil }
            let order = mapSortColumn(column)
            var ascending = order.finderDefaultAscending
            if let columns = list?["columns"] as? [String: Any],
               let info = columns[column] as? [String: Any],
               let value = info["ascending"] as? Bool {
                ascending = value
            } else if let columns = list?["columns"] as? [[String: Any]],
                      let info = columns.first(where: { $0["identifier"] as? String == column }),
                      let value = info["ascending"] as? Bool {
                ascending = value
            }
            return FinderSortSettings(order: order, ascending: ascending)
        }

        func arranged(_ key: String) -> FinderSortSettings? {
            guard let settings = standard[key] as? [String: Any],
                  let arrangeBy = settings["arrangeBy"] as? String,
                  !arrangeBy.isEmpty, arrangeBy != "none", arrangeBy != "grid" else {
                return nil
            }
            let order = mapSortColumn(arrangeBy)
            return FinderSortSettings(order: order, ascending: order.finderDefaultAscending)
        }

        switch viewStyle {
        case "Nlsv": return listSettings()
        case "Flwv": return arranged("GalleryViewSettings")
        default: return arranged("IconViewSettings")
        }
    }

    // MARK: - Private

    /// Byte prefix of a record: filename length in UTF-16 units (UInt32 BE) + filename in UTF-16BE.
    /// Folder-level settings use the filename ".".
    private static func recordPrefix(for name: String) -> [UInt8] {
        let utf16 = Array(name.utf16)
        let count = UInt32(utf16.count)
        var prefix: [UInt8] = [
            UInt8((count >> 24) & 0xFF), UInt8((count >> 16) & 0xFF),
            UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF),
        ]
        for unit in utf16 {
            prefix.append(UInt8(unit >> 8))
            prefix.append(UInt8(unit & 0xFF))
        }
        return prefix
    }

    /// Finds the record with structure ID "vstl" (view style)
    /// and reads the 4-byte FourCC value: "icnv", "Nlsv", "clmv", or "Flwv".
    private static func extractRecord_vstl(from bytes: [UInt8], prefix: [UInt8]) -> String? {
        let tag: [UInt8] = [0x76, 0x73, 0x74, 0x6C] // "vstl"
        let pattern = prefix + tag
        let typeMarker: [UInt8] = [0x74, 0x79, 0x70, 0x65] // "type"

        guard let i = findPattern(pattern, in: bytes) else { return nil }

        let typeOffset = i + pattern.count
        guard typeOffset + 4 <= bytes.count else { return nil }

        let typeBytes = Array(bytes[typeOffset..<typeOffset + 4])
        guard typeBytes == typeMarker else { return nil }

        let valueOffset = typeOffset + 4
        guard valueOffset + 4 <= bytes.count else { return nil }
        let valueData = Data(bytes[valueOffset..<valueOffset + 4])
        return String(data: valueData, encoding: .ascii)
    }

    /// Finds the record with structure ID "icvp" (icon view properties),
    /// parses the blob as a binary plist, and returns the `arrangeBy` value.
    /// Returns nil if the record is missing, unparseable, or arrangeBy is "none".
    private static func extractRecord_icvp_arrangeBy(from bytes: [UInt8], prefix: [UInt8]) -> String? {
        let tag: [UInt8] = [0x69, 0x63, 0x76, 0x70] // "icvp"
        let pattern = prefix + tag
        let blobMarker: [UInt8] = [0x62, 0x6C, 0x6F, 0x62] // "blob"

        guard let i = findPattern(pattern, in: bytes) else { return nil }

        let typeOffset = i + pattern.count
        guard typeOffset + 4 <= bytes.count else { return nil }

        let typeBytes = Array(bytes[typeOffset..<typeOffset + 4])
        guard typeBytes == blobMarker else { return nil }

        let lenOffset = typeOffset + 4
        guard lenOffset + 4 <= bytes.count else { return nil }
        let blobLen = Int(readUInt32BE(bytes, at: lenOffset))
        let dataOffset = lenOffset + 4
        let endOffset = min(dataOffset + blobLen, bytes.count)
        guard dataOffset < endOffset else { return nil }

        let blobData = Data(bytes[dataOffset..<endOffset])

        // Parse the blob as a binary property list
        guard let plist = try? PropertyListSerialization.propertyList(
            from: blobData, options: [], format: nil
        ) as? [String: Any] else {
            return nil
        }

        guard let arrangeBy = plist["arrangeBy"] as? String,
              !arrangeBy.isEmpty,
              arrangeBy != "none" else {
            return nil
        }

        return arrangeBy
    }

    /// Finds the record with structure ID "lsvC" (list view sort column)
    /// and reads the ustr payload as a UTF-16BE string.
    private static func extractRecord_lsvC(from bytes: [UInt8], prefix: [UInt8]) -> String? {
        // Full pattern: record prefix + "lsvC"
        let tag: [UInt8] = [0x6C, 0x73, 0x76, 0x43] // "lsvC"
        let pattern = prefix + tag
        let ustrMarker: [UInt8] = [0x75, 0x73, 0x74, 0x72] // "ustr"

        guard let i = findPattern(pattern, in: bytes) else { return nil }

        // After the pattern (record prefix + 4-byte tag), expect data type
        let typeOffset = i + pattern.count
        guard typeOffset + 4 <= bytes.count else { return nil }

        let typeBytes = Array(bytes[typeOffset..<typeOffset + 4])

        if typeBytes == ustrMarker {
            // ustr: 4-byte length (UTF-16 char count) + UTF-16BE data
            let lenOffset = typeOffset + 4
            guard lenOffset + 4 <= bytes.count else { return nil }
            let charCount = Int(readUInt32BE(bytes, at: lenOffset))
            let dataOffset = lenOffset + 4
            let byteCount = charCount * 2
            guard dataOffset + byteCount <= bytes.count else { return nil }
            let strData = Data(bytes[dataOffset..<dataOffset + byteCount])
            return String(data: strData, encoding: .utf16BigEndian)
        }

        // blob type: contains a binary plist; scan for known column names inside it
        let blobMarker: [UInt8] = [0x62, 0x6C, 0x6F, 0x62] // "blob"
        if typeBytes == blobMarker {
            let lenOffset = typeOffset + 4
            guard lenOffset + 4 <= bytes.count else { return nil }
            let blobLen = Int(readUInt32BE(bytes, at: lenOffset))
            let dataOffset = lenOffset + 4
            let endOffset = min(dataOffset + blobLen, bytes.count)
            guard dataOffset < endOffset else { return nil }
            let region = Data(bytes[dataOffset..<endOffset])
            return scanForKnownColumn(in: region)
        }

        return nil
    }

    /// Finds the record with structure ID "lsvp" (list view sort ascending)
    /// and reads the bool payload.
    private static func extractRecord_lsvp(from bytes: [UInt8], prefix: [UInt8]) -> Bool? {
        let tag: [UInt8] = [0x6C, 0x73, 0x76, 0x70] // "lsvp"
        let pattern = prefix + tag
        let boolMarker: [UInt8] = [0x62, 0x6F, 0x6F, 0x6C] // "bool"

        guard let i = findPattern(pattern, in: bytes) else { return nil }

        let typeOffset = i + pattern.count
        guard typeOffset + 4 <= bytes.count else { return nil }

        let typeBytes = Array(bytes[typeOffset..<typeOffset + 4])
        guard typeBytes == boolMarker else { return nil }

        // bool: single byte value
        let valueOffset = typeOffset + 4
        guard valueOffset < bytes.count else { return nil }
        return bytes[valueOffset] != 0
    }

    /// Finds the first occurrence of a byte pattern in the data.
    private static func findPattern(_ pattern: [UInt8], in bytes: [UInt8]) -> Int? {
        guard pattern.count <= bytes.count else { return nil }
        let limit = bytes.count - pattern.count
        outer: for i in 0...limit {
            for j in 0..<pattern.count {
                if bytes[i + j] != pattern[j] { continue outer }
            }
            return i
        }
        return nil
    }

    /// Reads a big-endian UInt32 from a byte array.
    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        return (UInt32(bytes[offset]) << 24)
             | (UInt32(bytes[offset + 1]) << 16)
             | (UInt32(bytes[offset + 2]) << 8)
             | UInt32(bytes[offset + 3])
    }

    /// Scans a data region for known Finder sort column names (UTF-8 encoded).
    /// Used as fallback when the data type is a binary plist blob.
    private static func scanForKnownColumn(in data: Data) -> String? {
        let knownColumns = [
            "dateLastOpened",
            "dateModified",
            "dateCreated",
            "dateAdded",
            "size",
            "kind",
            "name",
        ]
        for name in knownColumns {
            if let encoded = name.data(using: .utf8), data.range(of: encoded) != nil {
                return name
            }
        }
        return nil
    }

    /// Maps a Finder sort column string to our enum
    private static func mapSortColumn(_ column: String) -> FinderSortOrder {
        switch column {
        case "dateModified", "dateLastOpened":
            return .dateModified
        case "dateCreated":
            return .dateCreated
        case "dateAdded":
            return .dateAdded
        case "size":
            return .size
        case "kind":
            return .kind
        default:
            return .name
        }
    }
}
