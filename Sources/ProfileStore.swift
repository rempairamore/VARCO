import Foundation

// Foundation only, and no fixed path: Tests/ProfileCheck.swift runs it on scratch files.

/// What a list file held.
struct StoredProfiles {
    var profiles: [Profile] = []
    /// The records that are not a profile this version can read, each as the JSON it
    /// was found as. They are written back with every save, so nothing is lost when a
    /// record comes from a newer version or was damaged by hand.
    var unreadable: [Data] = []
}

/// The file is there but is not a list of records.
struct DamagedProfileList: Error {}

enum ProfileList {
    /// Reads the list record by record: one that cannot be read does not take the
    /// others with it. Throws `DamagedProfileList` when the data is not a list at all.
    static func decode(_ data: Data) throws -> StoredProfiles {
        guard let records = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            throw DamagedProfileList()
        }
        var stored = StoredProfiles()
        var seen: Set<UUID> = []
        for record in records {
            guard let raw = try? JSONSerialization.data(withJSONObject: record, options: [.fragmentsAllowed, .sortedKeys]) else {
                continue
            }
            // Two records with one identifier cannot both be shown; the first one wins.
            if let profile = try? JSONDecoder().decode(Profile.self, from: raw), seen.insert(profile.id).inserted {
                stored.profiles.append(profile)
            } else {
                stored.unreadable.append(raw)
            }
        }
        return stored
    }

    /// The list as it is written: the profiles in their order, then the records that
    /// could not be read, unchanged.
    static func encode(_ profiles: [Profile], keeping unreadable: [Data] = []) throws -> Data {
        var records = try profiles.map { try JSONEncoder().encode($0) }
        records.append(contentsOf: unreadable)
        var list = Data("[".utf8)
        for (index, record) in records.enumerated() {
            if index > 0 { list.append(Data(",".utf8)) }
            list.append(record)
        }
        list.append(Data("]".utf8))
        return list
    }
}

/// The list file of the app. It never loses what it could not read: unreadable records
/// stay in the file, and a file that is not a list is set aside under another name
/// before the first save replaces it.
struct ProfileFile {
    let url: URL
    private(set) var unreadable: [Data] = []
    /// The file is not a list. It is kept as it is until `save` sets it aside.
    private(set) var damaged = false

    init(url: URL) {
        self.url = url
    }

    /// The profiles in the file; none when there is no file yet or when it is damaged.
    /// Throws only when an existing file cannot be read at all, which may pass: in that
    /// case nothing must be written over it.
    mutating func load() throws -> [Profile] {
        unreadable = []
        damaged = false
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        do {
            let stored = try ProfileList.decode(data)
            unreadable = stored.unreadable
            return stored.profiles
        } catch {
            damaged = true
            return []
        }
    }

    /// What the user should be told after `load`, or nil when the whole list was read.
    var remark: String? {
        let folder = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        let file = url.lastPathComponent
        if damaged {
            return "The profile list (" + file + " in " + folder + ") is damaged and could not be read, so VARCO starts without profiles. "
                + "The damaged file is not lost: it is kept under a new name in the same folder when you add a profile."
        }
        switch unreadable.count {
        case 0:
            return nil
        case 1:
            return "1 profile in the list could not be read and is not shown. It stays in " + file + " (" + folder + ") as it is."
        default:
            return String(unreadable.count) + " profiles in the list could not be read and are not shown. They stay in " + file + " (" + folder + ") as they are."
        }
    }

    /// Replaces the file in one step. Returns where a damaged file was set aside, when
    /// this save was the one that did it.
    @discardableResult
    mutating func save(_ profiles: [Profile], now: Date = Date()) throws -> URL? {
        let data = try ProfileList.encode(profiles, keeping: unreadable)
        var keptAs: URL?
        if damaged {
            let copy = freeName(for: now)
            try FileManager.default.copyItem(at: url, to: copy)
            // The copy exists from here on, whatever becomes of the write below.
            damaged = false
            keptAs = copy
        }
        try data.write(to: url, options: .atomic)
        return keptAs
    }

    /// `profiles.damaged-20261129-101500.json` next to the file, or the same with a
    /// counter when that name is taken.
    private func freeName(for date: Date) -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let base = url.deletingPathExtension().lastPathComponent + ".damaged-" + format.string(from: date)
        let folder = url.deletingLastPathComponent()
        var candidate = folder.appendingPathComponent(base).appendingPathExtension("json")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(base + "-" + String(counter)).appendingPathExtension("json")
            counter += 1
        }
        return candidate
    }
}
