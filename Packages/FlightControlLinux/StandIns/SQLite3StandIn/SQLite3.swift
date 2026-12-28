import Foundation

/// The one use of SQLite in the shared files is the snapshot of a task database for a planning agent
/// (`AgentSandbox.copyBeads`): a macOS sandbox feature, which a server does not have. It answers as a SQLite
/// that cannot open the file, and the caller then says that the database could not be copied. Linking the real
/// one would make the server binary need a libsqlite3 for a path that never runs.
public let SQLITE_OK: Int32 = 0, SQLITE_CANTOPEN: Int32 = 14
public let SQLITE_OPEN_READONLY: Int32 = 1, SQLITE_OPEN_NOFOLLOW: Int32 = 0x0100_0000
@discardableResult public func sqlite3_close(_ db: OpaquePointer?) -> Int32 { SQLITE_OK }
public func sqlite3_open_v2(_ path: String, _ db: UnsafeMutablePointer<OpaquePointer?>, _ flags: Int32, _ vfs: UnsafePointer<CChar>?) -> Int32 { SQLITE_CANTOPEN }
@discardableResult public func sqlite3_busy_timeout(_ db: OpaquePointer?, _ ms: Int32) -> Int32 { SQLITE_OK }
public func sqlite3_exec(_ db: OpaquePointer?, _ sql: String, _ callback: OpaquePointer?, _ context: OpaquePointer?, _ error: OpaquePointer?) -> Int32 { SQLITE_CANTOPEN }
