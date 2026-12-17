import Foundation

public struct RecordedBroadcast: Decodable, Identifiable, Sendable {
  public let id: String
  public let source: String
  public let work: String
  public let title: String
  public let status: String
  public let volumes: [UInt32]
  public let unavailable: Bool?
  public let startedAt: String?
  public let seconds: Double?
  public let bytes: Int64?
  public var active: Bool { status == "recording" || status == "stopping" }
  public var libraryID: LibraryWorkID { LibraryWorkID(source: source, work: work) }
}

public struct RecordingVolume: Sendable {
  public let recording: RecordedBroadcast
  public let number: UInt32

  public init(_ recording: RecordedBroadcast, number: UInt32) {
    self.recording = recording
    self.number = number
  }
}

extension ProgressSession {
  public func captureBroadcast(_ library: SourceLibrary, work: LibraryWork) async throws {
    let root = directory
    let downloads = try downloadDirectory(configured: nil)
    try await run { store, request in
      let service = try library.service(directory: root, request: request)
      let recording = try service.createRecording(store: store, source: work.source,
        work: work.workId, title: work.title, defaultDirectory: downloads.path, request: request)
      try recording.capture(service: service, request: request)
    }
  }

  public func recordings() async throws -> [RecordedBroadcast] {
    try await run { store, _ in
      let json = try store.liveRecordings()
      return try JSONDecoder().decode([RecordedBroadcast].self, from: Data(json.utf8))
    }
  }

  public func recordingMedia(_ volume: RecordingVolume) async throws -> PlaybackSession {
    try await run { store, request in
      try store.playRecordingVolume(id: volume.recording.id, volume: volume.number, request: request)
    }
  }
}


/// A private, disposable copy. The system document picker must finish copying it before removal.
public struct RecordingExport: Sendable {
  public let file: URL
  private let directory: URL

  public func discard() { try? FileManager.default.removeItem(at: directory) }

  fileprivate init(volume: RecordingVolume) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let title = volume.recording.title.components(separatedBy: CharacterSet(charactersIn: "/:\\")
      .union(.controlCharacters)).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
    let stem = title.isEmpty || title.hasPrefix(".") ? "Recording" : String(title.unicodeScalars.prefix(44))
    let name = "\(stem)-\(volume.recording.id.prefix(8))-\(UInt64(volume.number) + 1)"
    file = directory.appendingPathComponent(name).appendingPathExtension("mp4")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  }
}

extension ProgressSession {
  public func deleteRecording(_ recording: RecordedBroadcast) async throws {
    guard !recording.active else { throw SiteReadError.malformed }
    try await run { store, _ in try store.deleteRecording(id: recording.id) }
  }

  public func deleteVolume(_ volume: RecordingVolume) async throws {
    let row = volume.recording
    guard !row.active, row.volumes.contains(volume.number) else { throw SiteReadError.malformed }
    try await run { store, _ in try store.deleteRecordingVolume(id: row.id, volume: volume.number) }
  }

  public func exportRecording(_ volume: RecordingVolume) async throws -> RecordingExport {
    let row = volume.recording
    guard !row.active, row.unavailable != true, row.volumes.contains(volume.number) else {
      throw SiteReadError.malformed
    }
    let output = try RecordingExport(volume: volume)
    do {
      try await run { store, request in
        try store.exportRecordingMp4(id: row.id, volume: volume.number, destination: output.file.path, request: request)
      }
      return output
    } catch {
      output.discard()
      throw error
    }
  }
}
