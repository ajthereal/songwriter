import Foundation

/// Decides which recorded files in a project's audio folder are no longer used. Pure logic; the
/// deleting is done by `ProjectStore.cleanUnusedAudio(projectID:)`.
enum AudioCleanup {
    struct FileInfo: Equatable {
        var name: String
        var modified: Date
    }

    /// File extensions the app writes for recordings. Anything else in the folder is never touched.
    static let audioExtensions: Set<String> = ["caf", "wav", "m4a", "aif", "aiff", "mp3"]

    /// Every file name a take in the song points at.
    static func referencedFileNames(in song: Song) -> Set<String> {
        var out = Set<String>()
        for t in song.tracks {
            for r in t.regions {
                for take in r.takes { out.insert(take.fileName) }
            }
        }
        return out
    }

    /// Names of files that are safe to delete: audio files that no take references and that are at least
    /// `minimumAge` seconds old (so a recording still being written is never removed).
    static func unusedFiles(_ files: [FileInfo], song: Song, now: Date, minimumAge: TimeInterval = 60) -> [String] {
        let used = referencedFileNames(in: song)
        var out: [String] = []
        for f in files {
            if f.name.hasPrefix(".") { continue }
            let ext = (f.name as NSString).pathExtension.lowercased()
            guard audioExtensions.contains(ext) else { continue }
            if used.contains(f.name) { continue }
            if now.timeIntervalSince(f.modified) < minimumAge { continue }
            out.append(f.name)
        }
        return out.sorted()
    }
}
