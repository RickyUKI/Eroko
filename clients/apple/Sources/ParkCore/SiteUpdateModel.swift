import Foundation
import Observation

/// One instance per library, shared by all windows. A site check is a patch,
/// never evidence that the rest of the installed catalog is current.
@MainActor @Observable public final class SiteUpdateModel<Item: Identifiable> where Item.ID == String {
  public enum Status: Equatable {
    case checking, current, partial, unavailable(String)
  }
  public enum Outcome {
    case available(Item), current, failed(String)
  }
  public enum InstallError: Error { case changed }

  private let sameOffer: (Item, Item) -> Bool
  public init(sameOffer: @escaping (Item, Item) -> Bool = { $0.id == $1.id }) {
    self.sameOffer = sameOffer
  }
  public private(set) var updates: [Item] = []
  private var fullStatus: Status?
  private var failedInstalls = Set<String>()
  private var failedChecks = Set<String>()
  private var checkingKeys = Set<String>()
  private var checked: [String: ContinuousClock.Instant] = [:]
  private var fullCheck: ContinuousClock.Instant?
  private var revisions = [String: Int]()
  public private(set) var installing = Set<String>()
  public private(set) var progress: (current: Int, total: Int)?
  @ObservationIgnored private var checkTask: Task<Void, Never>?
  @ObservationIgnored private var siteTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var generation = 0

  public var checking: Bool { fullStatus == .checking || !checkingKeys.isEmpty }
  public var status: Status? {
    if checking { return .checking }
    if !failedInstalls.isEmpty || !failedChecks.isEmpty { return .partial }
    if fullStatus == .current && !updates.isEmpty { return nil }
    return fullStatus
  }
  public func checking(_ key: String) -> Bool { fullStatus == .checking || checkingKeys.contains(key) }
  public func failed(_ key: String) -> Bool { failedChecks.contains(key) || failedInstalls.contains(key) }
  public func offer(_ key: String) -> Item? { updates.first { $0.id == key } }
  public func revision(_ key: String) -> Int { revisions[key, default: 0] }
  public func shouldCheck(_ key: String, now: ContinuousClock.Instant = .now) -> Bool {
    guard !checking(key), installing.isEmpty, offer(key) == nil else { return false }
    // Only automatic reads are throttled. A manual check always goes online.
    return [checked[key], fullCheck].compactMap { $0 }.allSatisfy { $0.duration(to: now) >= .seconds(300) }
  }

  public func cancel() {
    checkTask?.cancel()
    checkTask = nil
    for task in siteTasks.values { task.cancel() }
    siteTasks.removeAll()
    checkingKeys.removeAll()
    if fullStatus == .checking { fullStatus = nil }
  }

  public func invalidate() {
    cancel()
    generation &+= 1
    updates.removeAll()
    failedInstalls.removeAll()
    failedChecks.removeAll()
    checked.removeAll()
    fullCheck = nil
    fullStatus = nil
  }

  deinit {
    checkTask?.cancel()
    for task in siteTasks.values { task.cancel() }
  }

  public func waitForCheck() async {
    await checkTask?.value
    for task in siteTasks.values { await task.value }
  }

  public func check(load: @escaping @MainActor () async throws -> ([Item], Bool),
                    message: @escaping @MainActor (Error) -> String) {
    guard !checking, installing.isEmpty else { return }
    fullStatus = .checking
    checkTask = Task { [weak self] in
      do {
        try Task.checkCancellation()
        let (items, incomplete) = try await load()
        try Task.checkCancellation()
        guard let self else { return }
        self.updates = items
        self.failedInstalls.removeAll()
        self.failedChecks.removeAll()
        self.fullStatus = incomplete ? .partial : .current
        self.fullCheck = incomplete ? nil : .now
        self.checked.removeAll()
      } catch {
        guard !Task.isCancelled else { return }
        self?.fullStatus = .unavailable(message(error))
      }
      self?.checkTask = nil
    }
  }

  public func checkSite(_ key: String,
                        load: @escaping @MainActor () async throws -> ([Item], Bool),
                        message: @escaping @MainActor (Error) -> String,
                        completed: @escaping @MainActor (Outcome) -> Void = { _ in }) {
    guard !checking(key), installing.isEmpty else { return }
    checkingKeys.insert(key)
    siteTasks[key] = Task { [weak self] in
      let outcome: Outcome
      do {
        try Task.checkCancellation()
        let (items, incomplete) = try await load()
        try Task.checkCancellation()
        guard let self else { return }
        if incomplete || items.count > 1 || items.contains(where: { $0.id != key }) {
          outcome = .failed("无法检查插件更新，请重试")
        } else {
          self.failedInstalls.remove(key)
          self.updates.removeAll { $0.id == key }
          if let item = items.first {
            self.updates.append(item)
            outcome = .available(item)
          } else {
            outcome = .current
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        outcome = .failed(message(error))
      }
      guard let self else { return }
      if case .failed = outcome {
        self.failedChecks.insert(key)
      } else {
        self.failedChecks.remove(key)
      }
      self.checked[key] = .now
      self.checkingKeys.remove(key)
      self.siteTasks[key] = nil
      completed(outcome)
    }
  }

  private func installedSite(_ key: String) {
    updates.removeAll { $0.id == key }
    failedInstalls.remove(key)
    failedChecks.remove(key)
    checked[key] = .now
    revisions[key, default: 0] &+= 1
  }

  /// Restoring a bundled copy only invalidates this site's online offer.
  /// The restored version may be older than the last successful check.
  public func installBundled(_ key: String, apply: @MainActor () async throws -> Void) async throws {
    guard installing.isEmpty, !checking(key) else { throw InstallError.changed }
    installing = [key]
    defer { installing.removeAll() }
    try Task.checkCancellation()
    try await apply()
    installedSite(key)
    checked[key] = nil
    fullCheck = nil
    if fullStatus == .current { fullStatus = nil }
  }

  @discardableResult
  public func install(_ items: [Item], apply: @MainActor (Item) async throws -> Void,
                      changed: @MainActor ([String]) -> Void) async throws -> Set<String> {
    // Never substitute an offer fetched after the user opened the confirmation.
    guard installing.isEmpty, !items.isEmpty, Set(items.map(\.id)).count == items.count,
          items.allSatisfy({ item in
            !checking(item.id) && offer(item.id).map { sameOffer($0, item) } == true
          }) else { throw InstallError.changed }
    let start = generation
    installing = Set(items.map(\.id))
    var installed = Set<String>()
    defer {
      progress = nil
      installing.removeAll()
      if !installed.isEmpty { changed(installed.sorted()) }
    }
    for (index, item) in items.enumerated() {
      try Task.checkCancellation()
      guard start == generation else { throw InstallError.changed }
      progress = (index + 1, items.count)
      do {
        try await apply(item)
        installed.insert(item.id)
        installedSite(item.id)
      } catch {
        try Task.checkCancellation()
        if start == generation { failedInstalls.insert(item.id) }
      }
    }
    return installed
  }
}
