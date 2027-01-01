import Observation
import SwiftUI
import ParkCore

/// Start the next item when any slot becomes free. A slow endpoint never
/// stalls a whole batch. Only the owning view model receives completions.
enum ErokoWorkers {
    @MainActor
    static func run<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], limit: Int,
        fetch: @escaping @Sendable (Input) async -> Output,
        receive: @MainActor (Input, Output) -> Void
    ) async {
        guard limit > 0, !inputs.isEmpty, !Task.isCancelled else { return }
        await withTaskGroup(of: (Input, Output)?.self) { group in
            var iterator = inputs.makeIterator()
            for _ in 0..<min(limit, inputs.count) {
                guard let input = iterator.next() else { break }
                _ = group.addTaskUnlessCancelled {
                    guard !Task.isCancelled else { return nil }
                    return (input, await fetch(input))
                }
            }
            for await completion in group {
                guard !Task.isCancelled, let (item, result) = completion else {
                    group.cancelAll()
                    return
                }
                receive(item, result)
                if let input = iterator.next() {
                    _ = group.addTaskUnlessCancelled {
                        guard !Task.isCancelled else { return nil }
                        return (input, await fetch(input))
                    }
                }
            }
        }
    }
}

/// ParkCore's AggregateSearch actor owns cursor state and the six network
/// slots. This model only publishes completed sections and one progress row,
/// instead of rendering a list of spinners for every installed source.
@MainActor @Observable final class ErokoSearchModel {
    private(set) var results: [SiteSearchSection] = []
    private(set) var pending = 0
    private(set) var total = 0
    private(set) var cancelled = false
    @ObservationIgnored private var batch: AggregateSearch?
    var running: Bool { pending > 0 }

    func open(_ search: AggregateSearch, expected: Int) async {
        reset()
        batch = search
        total = expected
        pending = expected
        var visible = [String]()
        var inserted = Set<String>()
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return }
            await search.start()
            for await snapshot in search.updates {
                guard !Task.isCancelled, batch === search else { break }
                var byID = [String: SiteSearchSection]()
                var remaining = 0
                for section in snapshot {
                    byID[section.id] = section
                    if section.busy { remaining += 1 }
                    if !section.busy && inserted.insert(section.id).inserted {
                        visible.append(section.id)
                    }
                }
                pending = remaining
                // Keep row identities and order stable while new hosts finish.
                results = visible.compactMap { byID[$0] }
            }
        } onCancel: {
            Task { await search.close() }
        }
        await search.close()
        if batch === search { stop() }
    }

    func more(_ id: String) {
        guard let batch else { return }
        Task { await batch.more(site: id) }
    }

    func stop() {
        if let batch { Task { await batch.close() } }
        batch = nil
        cancelled = true
        pending = 0
    }

    func reset() {
        stop()
        cancelled = false
        total = 0
        results = []
    }
}

@MainActor @Observable final class ErokoReverseModel {
    private(set) var batches = [String: AppleReverseBatch]()
    private(set) var rows = [String: [AppleReverseResult]]()
    private(set) var pendingLens: AppleReverseBatch?
    private(set) var failures = [String: String]()
    var active: String?
    var note: String?
    private(set) var remaining = 0
    private(set) var total = 0
    private(set) var running = false
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        running = false
        remaining = 0
    }

    func reset() {
        cancel()
        active = nil
        batches = [:]
        pendingLens = nil
        rows = [:]
        failures = [:]
        note = nil
    }

    func upload(_ services: [String], image: Data, session: ProgressSession, library: SourceLibrary,
                fresh: Bool, remember: Bool) {
        guard !running, !services.isEmpty else { return }
        if fresh { reset() }
        let token = UUID()
        generation = token
        note = nil
        running = true
        total = services.count
        remaining = total
        job = Task {
            defer { if generation == token { job = nil; running = false } }
            await ErokoWorkers.run(services, limit: 2) { key -> Result<AppleReverseBatch, Error> in
                do { return .success(try await session.submitReverseImage(library, source: key, png: image)) }
                catch { return .failure(error) }
            } receive: { [self] key, value in
                guard generation == token else { return }
                remaining -= 1
                switch value {
                case .success(let batch) where batch.browserURL == nil:
                    batches[key] = batch
                    rows[key] = batch.rows
                    failures[key] = nil
                    if active == nil { active = key }
                case .success(let batch) where batch.lensPlan != nil:
                    pendingLens = batch
                    failures[key] = nil
                case .success: failures[key] = "浏览器反搜参数无效"
                case .failure(let error): failures[key] = siteMessage(error)
                }
            }
            guard fresh, remember, !rows.isEmpty, generation == token, !Task.isCancelled else { return }
            let submitted = services.filter { $0 != pendingLens?.source }
            do { try await session.rememberReverseImage(png: image, sources: submitted) }
            catch { if !Task.isCancelled && generation == token { note = "保存失败，请重试" } }
        }
    }

    func receivedLens(_ result: AppleReverseBatch, image: Data, session: ProgressSession,
                      rememberedServices: [String]?) {
        guard !running, pendingLens?.source == result.source, result.browserURL == nil else { return }
        pendingLens = nil
        batches[result.source] = result
        rows[result.source] = result.rows
        active = result.source
        failures[result.source] = nil
        guard let rememberedServices else { return }
        let token = generation
        job = Task {
            do { try await session.rememberReverseImage(png: image, sources: rememberedServices) }
            catch { if !Task.isCancelled && generation == token { note = "保存失败，请重试" } }
        }
    }

    func expand(_ key: String, session: ProgressSession) {
        guard let batch = batches[key], !running else { return }
        let token = UUID()
        generation = token
        total = 1
        remaining = 1
        running = true
        note = nil
        job = Task {
            defer { if generation == token { job = nil; running = false; remaining = 0 } }
            do {
                let all = try await session.expandReverseImage(batch)
                guard generation == token, !Task.isCancelled else { return }
                rows[key] = all
                batches[key] = nil
            } catch { if !Task.isCancelled && generation == token { note = siteMessage(error) } }
        }
    }
}

extension View {
    @ViewBuilder func parkCompactSheet() -> some View {
        modifier(CompactSheetHeight())
    }
}

private struct CompactSheetHeight: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size
    func body(content: Content) -> some View {
        content.presentationDetents(size >= .xxLarge ? [.large] : [.medium, .large])
    }
}

/// A sheet owns its own navigation context. Native toolbars keep drag-to-dismiss,
/// keyboard avoidance, glass controls and macOS keyboard shortcuts intact.
@MainActor struct ErokoSheet<Content: View, Actions: View>: View {
    let title: String
    let closeTitle: String
    let close: () -> Void
    var closeID: String = "sheet-close"
    var edgeBack: (() -> Void)? = nil
    var edgeBackEnabled = true
    var utilityActions = false
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .nextCanvas().navigationTitle(title)
                .parkEdgeBack(enabled: edgeBackEnabled, edgeBack ?? close)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Label(closeTitle, systemImage: "xmark") }
                            .labelStyle(.iconOnly).tint(Color(uiColor: .label))
                            .keyboardShortcut(.cancelAction).accessibilityIdentifier(closeID)
                    }
                    if utilityActions {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            actions().tint(Color(uiColor: .label))
                        }
                    } else {
                        ToolbarItemGroup(placement: .confirmationAction) { actions() }
                    }
                }
        }
        .presentationDragIndicator(.visible)
    }
}
