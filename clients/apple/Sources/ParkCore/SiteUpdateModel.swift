import Observation

/// A single check can be shared by automatic, toolbar and pull-to-refresh callers.
/// The host owns confirmation and provides site operations for its current library.
@MainActor @Observable public final class SiteUpdateModel<Item: Identifiable> where Item.ID == String {
  public init() {}

  public enum Status: Equatable {
    case checking, current, partial, unavailable(String)
  }

  public private(set) var updates: [Item] = []
  public private(set) var status: Status?
  @ObservationIgnored private var checkTask: Task<Void, Never>?
  public var checking: Bool {
    if case .checking = status { return true }
    return false
  }

  public func cancel() {
    checkTask?.cancel()
    checkTask = nil
    if checking { status = nil }
  }

  public func invalidate() {
    cancel()
    updates.removeAll()
    status = nil
  }

  deinit { checkTask?.cancel() }

  public func waitForCheck() async {
    await checkTask?.value
  }

  public func check(load: @escaping @MainActor () async throws -> ([Item], Bool),
                    message: @escaping @MainActor (Error) -> String) {
    guard checkTask == nil else { return }
    status = .checking
    checkTask = Task { [weak self] in
      do {
        try Task.checkCancellation()
        let (items, incomplete) = try await load()
        try Task.checkCancellation()
        guard let self else { return }
        self.updates = items
        self.status = incomplete ? .partial : (items.isEmpty ? .current : nil)
      } catch {
        guard !Task.isCancelled else { return }
        self?.status = .unavailable(message(error))
      }
      self?.checkTask = nil
    }
  }

  public func install(_ items: [Item], apply: @MainActor (Item) async throws -> Void,
                      changed: @MainActor ([String]) -> Void) async throws {
    cancel()
    status = nil
    var installed = Set<String>()
    // A partial installation is still a real change. Refresh once, even on cancellation.
    defer {
      if !installed.isEmpty {
        updates.removeAll { installed.contains($0.id) }
        changed(installed.sorted())
      }
    }
    for item in items {
      try Task.checkCancellation()
      do {
        try await apply(item)
        installed.insert(item.id)
      } catch {
        try Task.checkCancellation()
        status = .partial
      }
    }
  }
}
