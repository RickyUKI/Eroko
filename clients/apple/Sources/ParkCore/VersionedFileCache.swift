import Darwin
import Foundation

/// Keeps one derived value. Check file identity and timestamps so an atomic
/// restore or another window's settings change invalidates the old value.
/// Missing files decode as an empty object, just like a new preferences file.
final class VersionedFileCache<Value: Sendable>: @unchecked Sendable {
  private struct Version: Equatable {
    let device: dev_t
    let inode: ino_t
    let bytes: off_t
    let modified, changed: Int
    let modifiedNS, changedNS: Int

    static func read(_ file: URL) throws -> Self? {
      var info = stat()
      guard stat(file.path, &info) == 0 else {
        let code = errno
        if code == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
      }
      return Self(device: info.st_dev, inode: info.st_ino, bytes: info.st_size,
                  modified: info.st_mtimespec.tv_sec, changed: info.st_ctimespec.tv_sec,
                  modifiedNS: info.st_mtimespec.tv_nsec, changedNS: info.st_ctimespec.tv_nsec)
    }
  }
  private let lock = NSLock()
  private var last: (file: URL, version: Version?, value: Value)?
  private let decode: @Sendable (Data) throws -> Value

  init(decode: @escaping @Sendable (Data) throws -> Value) { self.decode = decode }

  func read(_ file: URL) throws -> Value {
    let version = try Version.read(file)
    if let cached = lock.withLock({ last }), cached.file == file, cached.version == version {
      return cached.value
    }
    let data = version == nil ? Data("{}".utf8) : try Data(contentsOf: file)
    let value = try decode(data)
    if try Version.read(file) == version {
      lock.withLock { last = (file, version, value) }
    }
    return value
  }
}
