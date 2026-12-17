import SwiftUI
import ParkCore

private struct AutomaticContentTranslation: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var autoTranslateContent: Bool {
        get { self[AutomaticContentTranslation.self] }
        set { self[AutomaticContentTranslation.self] = newValue }
    }
}

/// A page can show the same author or label dozens of times. Share only
/// overlapping requests, with no disk cache and no cross-session sharing.
private actor VisibleTranslations {
    struct Key: Hashable, Sendable {
        let text: String
        let locale: String
        let session: ObjectIdentifier
    }
    private struct Flight {
        let id = UUID()
        let fetch: @Sendable () async throws -> String
        var clients: [UUID: CheckedContinuation<String, Error>]
        var task: Task<Void, Never>?
    }
    private var flights: [Key: Flight] = [:]
    private var pending = [Key]()
    private var running = 0

    func text(_ source: String, locale: String, session: ProgressSession, library: SourceLibrary) async throws -> String {
        let key = Key(text: source, locale: locale, session: ObjectIdentifier(session))
        let client = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.clients[client] = continuation
                } else {
                    flights[key] = Flight(fetch: {
                        try await session.translateVisibleText(source, locale: locale, library: library)
                    }, clients: [client: continuation])
                    pending.append(key)
                    schedule()
                }
            }
        } onCancel: { Task { await self.remove(client, from: key) } }
    }

    private func remove(_ client: UUID, from key: Key) {
        guard let continuation = flights[key]?.clients.removeValue(forKey: client) else { return }
        continuation.resume(throwing: CancellationError())
        if flights[key]?.clients.isEmpty == true {
            let old = flights.removeValue(forKey: key)
            pending.removeAll { $0 == key }
            old?.task?.cancel()
        }
    }

    private func schedule() {
        while running < 4, !pending.isEmpty {
            let key = pending.removeFirst()
            guard let flight = flights[key] else { continue }
            let id = flight.id, fetch = flight.fetch
            running += 1
            flights[key]?.task = Task {
                let result: Result<String, Error>
                do { try Task.checkCancellation(); result = .success(try await fetch()) }
                catch { result = .failure(error) }
                running -= 1
                if flights[key]?.id == id, let current = flights.removeValue(forKey: key) {
                    for waiter in current.clients.values { waiter.resume(with: result) }
                }
                schedule()
            }
        }
    }
}

// Retain ObservableObject for existing ownership via @StateObject; SwiftUI
// observes the individual fields read by each new view through Observation.
@MainActor @Observable final class TranslationPage: ObservableObject {
    fileprivate let translations = VisibleTranslations()
    var override: Bool?
    private(set) var revision = 0
    private(set) var failed = false
    func retry() { failed = false; revision += 1 }
    func reportFailure() { failed = true }
    func toggle(automatic: Bool) {
        failed = false
        override = !(override ?? automatic)
    }
}

@MainActor struct TranslationControls: View {
    let page: TranslationPage
    let tr: (String) -> String
    var compact = false
    @Environment(\.autoTranslateContent) private var automatic
    var body: some View {
        Menu {
            Button { page.toggle(automatic: automatic) } label: {
                Label(tr((page.override ?? automatic) ? "显示原文（仅当前页面）" : "翻译当前页面"),
                      systemImage: (page.override ?? automatic) ? "text.alignleft" : "character.bubble")
            }
            if page.failed { Button(tr("翻译失败，请重试")) { page.retry() } }
        } label: {
            if compact { ParkControlIcon(symbol: "character.bubble").accessibilityLabel(tr("内容翻译")) }
            else { Label(tr("内容翻译"), systemImage: "character.bubble") }
        }
    }
}

@MainActor struct RemoteText: View {
    let original: String
    let dictionary: String?
    let session: ProgressSession
    let library: SourceLibrary
    let locale: String
    let page: TranslationPage
    @Environment(\.autoTranslateContent) private var automatic
    @Environment(\.privacyObscured) private var obscured
    @State private var result: String?
    @State private var received: TranslationKey?
    private struct TranslationKey: Hashable {
        let source, locale: String
    }
    private struct TranslationRequest: Hashable {
        let key: TranslationKey
        let active: Bool
        let revision: Int
    }
    private var request: TranslationRequest {
        TranslationRequest(key: TranslationKey(source: original, locale: locale),
                           active: (page.override ?? automatic) && !obscured && dictionary == nil, revision: page.revision)
    }
    var body: some View {
        let showing = page.override == false ? original : dictionary ?? (request.active && received == request.key ? result : nil) ?? original
        Text(showing).task(id: request) {
            let target = request
            guard target.active, received != target.key else { return }
            do {
                try await Task.sleep(for: .milliseconds(100))
                let translated = try await page.translations.text(target.key.source, locale: target.key.locale,
                                                              session: session, library: library)
                try Task.checkCancellation()
                guard request == target else { return }
                result = translated; received = target.key
            } catch { if !Task.isCancelled, request == target { page.reportFailure() } }
        }
    }
}
