import SwiftUI

/// A single place for user-facing problems. Every catch block ends up here with a plain English sentence.
final class ErrorCenter: ObservableObject {
    static let shared = ErrorCenter()

    struct Banner: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var isWarning: Bool
    }

    /// The banner on screen. Further messages wait in a small queue and show one at a time.
    @Published var banner: Banner?
    private var dismissItem: DispatchWorkItem?
    private var pending: [Banner] = []
    /// A banner about to be shown after the previous one has animated away.
    private var upcoming: Banner?
    private static let maxPending = 6

    /// Safe to call from any thread.
    static func post(_ message: String, warning: Bool = false) {
        DispatchQueue.main.async {
            ErrorCenter.shared.show(message, warning: warning)
        }
    }

    /// Reports a thrown error as "Could not <action>. <reason>".
    static func report(_ error: Error, while action: String) {
        post("Could not \(action). \(describe(error))")
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription, !d.isEmpty { return d }
        let text = (error as NSError).localizedDescription
        return text.isEmpty ? "An unknown problem occurred." : text
    }

    func show(_ message: String, warning: Bool) {
        // The same message is never shown twice in a row or queued twice.
        if let current = banner, current.message == message {
            scheduleDismiss(current)
            return
        }
        if upcoming?.message == message || pending.contains(where: { $0.message == message }) { return }
        let b = Banner(message: message, isWarning: warning)
        if banner == nil && upcoming == nil {
            present(b)
        } else {
            pending.append(b)
            if pending.count > ErrorCenter.maxPending { pending.removeFirst(pending.count - ErrorCenter.maxPending) }
        }
    }

    private func present(_ b: Banner) {
        banner = b
        scheduleDismiss(b)
    }

    private func scheduleDismiss(_ b: Banner) {
        dismissItem?.cancel()
        let id = b.id
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.banner?.id == id else { return }
            self.dismiss()
        }
        dismissItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (b.isWarning ? 8 : 10), execute: item)
    }

    /// Hides the current banner; the next queued one follows after a short pause.
    func dismiss() {
        dismissItem?.cancel()
        dismissItem = nil
        banner = nil
        guard upcoming == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        upcoming = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.upcoming = nil
            if self.banner == nil {
                self.present(next)
            } else {
                self.pending.insert(next, at: 0)
            }
        }
    }
}

struct AppMessage: LocalizedError {
    var text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}
