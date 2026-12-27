import SwiftUI

/// App-wide state: the project list and the open project.
final class AppState: ObservableObject {
    @Published var projects: [ProjectInfo] = []
    @Published var session: ProjectSession?
    @Published var loading = false

    private let store = ProjectStore.shared
    private var pendingOpen: UUID?

    init() {
        FontRegistrar.registerAll()
        do {
            try AudioSessionManager.shared.activate()
        } catch {
            ErrorCenter.report(error, while: "set up audio")
        }
        let audio = AudioSessionManager.shared
        audio.onInterruptionBegan = { [weak self] in self?.session?.interrupted() }
        audio.onInterruptionEnded = { [weak self] in self?.session?.interruptionEnded() }
        audio.onRouteChanged = { [weak self] in self?.session?.audioRouteChanged() }
        audio.onMediaServicesReset = { [weak self] in self?.session?.audioSystemWasReset() }
        do {
            _ = try store.seedIfEmpty()
        } catch {
            ErrorCenter.report(error, while: "create the demo song")
        }
        refresh()
    }

    func refresh() {
        let result = store.list()
        projects = result.projects
        if result.unreadable > 0 {
            ErrorCenter.post("\(result.unreadable) project\(result.unreadable == 1 ? "" : "s") could not be read and \(result.unreadable == 1 ? "is" : "are") hidden. They are still in the Projects folder.", warning: true)
        }
    }

    func open(_ id: UUID) {
        if loading {
            // The previous song is still closing (a take may be being written): open this one right after.
            pendingOpen = id
            return
        }
        guard let current = session else {
            load(id)
            return
        }
        // Closing waits until a running take is written and saved, then the new song opens.
        session = nil
        loading = true
        current.close { [weak self] in
            guard let self = self else { return }
            self.loading = false
            let target = self.pendingOpen ?? id
            self.pendingOpen = nil
            self.load(target)
        }
    }

    private func load(_ id: UUID) {
        do {
            let song = try store.load(id)
            session = ProjectSession(song: song)
        } catch {
            ErrorCenter.report(error, while: "open the project")
        }
    }

    func closeProject() {
        guard let current = session else {
            refresh()
            return
        }
        session = nil
        loading = true
        current.close { [weak self] in
            guard let self = self else { return }
            self.loading = false
            self.refresh()
            if let target = self.pendingOpen {
                self.pendingOpen = nil
                self.load(target)
            }
        }
    }

    func create() {
        var song = Song(title: "Untitled Song", tempo: 90, key: SongKey(root: 0), timeSignature: .fourFour)
        song.sections = Song.normalized([SongSection(name: "Verse", letter: "A", lengthBars: 8)])
        song.tracks = [Track(name: "Lead Vocal", kind: .audio, colorKey: .vocal),
                       Track(name: "Grand Piano", kind: .instrument, instrument: .grandPiano)]
        song.cycle = CycleRange(startBar: 0, endBar: 4)
        do {
            try store.save(song)
            refresh()
            open(song.id)
        } catch {
            ErrorCenter.report(error, while: "create the project")
        }
    }

    func rename(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            ErrorCenter.post("A song needs a name.", warning: true)
            return
        }
        do {
            try store.rename(id, to: t)
            refresh()
        } catch {
            ErrorCenter.report(error, while: "rename the project")
        }
    }

    func duplicate(_ id: UUID) {
        do {
            _ = try store.duplicate(id)
            refresh()
        } catch {
            ErrorCenter.report(error, while: "duplicate the project")
        }
    }

    func delete(_ id: UUID) {
        do {
            try store.delete(id)
            refresh()
        } catch {
            ErrorCenter.report(error, while: "delete the project")
        }
    }

    func importProject(result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            ErrorCenter.report(error, while: "open that folder")
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let id = try store.importProject(from: url)
                refresh()
                open(id)
            } catch {
                ErrorCenter.report(error, while: "import the project")
            }
        }
    }
}
