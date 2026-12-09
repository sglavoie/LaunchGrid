import Foundation

extension KeyedDecodingContainer {
    /// The array's elements that decode; the others are skipped and logged, so one bad entry
    /// (an app without a path) doesn't make the whole layout unreadable.
    func decodeLossily<T: Decodable>(_ type: T.Type, forKey key: Key,
                                    countingLayoutEntries: Bool = true, restoration: Bool = false,
                                    allowNull: Bool = false) throws -> [T]? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            // A missing list can use an older format's default; an explicit null layout
            // list is damaged, not empty. Let its containing entry be counted as skipped
            // so loading preserves the original file or recovers the backup.
            guard allowNull || !countingLayoutEntries else {
                throw DecodingError.valueNotFound([T].self, .init(
                    codingPath: codingPath + [key], debugDescription: "Null layout list"))
            }
            return nil
        }
        var c = try nestedUnkeyedContainer(forKey: key)
        let decoder = try superDecoder(forKey: key)
        var out: [T] = []
        while !c.isAtEnd {
            do {
                out.append(try c.decode(T.self))
            } catch {
                NSLog("LaunchGrid: skipped an unreadable \(T.self) in the layout: \(error)")
                if let skipped = decoder.userInfo[SkippedEntries.key] as? SkippedEntries {
                    skipped.count += 1
                    if restoration {
                        skipped.restorationCount += 1
                    } else if countingLayoutEntries {
                        skipped.layoutCount += 1
                    }
                }
                _ = try c.decode(SkippedEntry.self) // a failed decode doesn't move past the entry
            }
        }
        return out
    }
}

/// Decodes any value without reading it, to move past an entry that failed.
private struct SkippedEntry: Decodable {
    init(from decoder: Decoder) {}
}

/// Counts the entries `decodeLossily` skipped, when passed in the decoder's `userInfo`.
final class SkippedEntries: @unchecked Sendable {
    static let key = CodingUserInfoKey(rawValue: "skippedEntries")!
    var count = 0
    /// Excludes malformed exclusions: an exclusions-only file has no app entries to recover.
    /// Excludes restoration records and search-only actions too, counted apart.
    var layoutCount = 0
    /// Unreadable `recentlyPruned` and `hiddenActions` entries. Only with nothing else readable
    /// in the file do they make it broken: an empty layout with exclusions still loads.
    var restorationCount = 0
}
