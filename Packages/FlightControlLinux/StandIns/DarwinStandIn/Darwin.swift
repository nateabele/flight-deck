@_exported import Glibc

// Linux under macOS's names, for the shared files that `import Darwin`. Each is the same question asked of
// Linux, never a made-up answer: where Linux has nothing like it, the function fails the way macOS's does
// and its caller's own failure path runs.

public extension dirent {
    /// The name's length. Linux has only the NUL at its end.
    var d_namlen: UInt16 {
        withUnsafeBytes(of: d_name) { UInt16($0.firstIndex(of: 0) ?? $0.count) }
    }
}

public extension stat {
    var st_mtimespec: timespec { st_mtim }
    var st_ctimespec: timespec { st_ctim }
    var st_atimespec: timespec { st_atim }
}

public let UTIME_OMIT: Int32 = (1 << 30) - 2

// Glibc's socket constants are an enum and `Int`s in Swift, and macOS's are `Int32`.
public func socket(_ domain: Int32, _ type: __socket_type, _ proto: Int32) -> Int32 { Glibc.socket(domain, Int32(type.rawValue), proto) }
public func socketpair(_ domain: Int32, _ type: __socket_type, _ proto: Int32, _ pair: UnsafeMutablePointer<Int32>) -> Int32 {
    Glibc.socketpair(domain, Int32(type.rawValue), proto, pair)
}
@discardableResult public func shutdown(_ socket: Int32, _ how: Int) -> Int32 { Glibc.shutdown(socket, Int32(how)) }
/// Linux has no such option on a socket, so setting it fails. `fd-factory` ignores SIGPIPE instead.
public let SO_NOSIGPIPE: Int32 = 0x1022

/// There is no per-user temporary folder to ask for: 0, and the caller goes by `$TMPDIR`.
public struct DarwinConfigurationName { fileprivate init() {} }
public let _CS_DARWIN_USER_TEMP_DIR = DarwinConfigurationName()
public func confstr(_ name: DarwinConfigurationName, _ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int { 0 }

public func clock_gettime_nsec_np(_ clock: clockid_t) -> UInt64 {
    var time = timespec()
    guard clock_gettime(clock, &time) == 0 else { return 0 }
    return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
}
/// Time awake since boot, as macOS's clock of that name counts it.
public let CLOCK_UPTIME_RAW = CLOCK_MONOTONIC

// MARK: Mounts

public struct statfs {
    /// Long enough for `PATH_MAX`, as on macOS, where it is a C array.
    public var f_mntonname: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                             UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                             UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                             UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    public init() {}
}
public let MNT_NOWAIT: Int32 = 2, MAXPATHLEN: Int32 = 256
/// None: it is asked about `/Volumes` and `/net`, which are macOS's.
public func getmntinfo(_ list: UnsafeMutablePointer<UnsafeMutablePointer<statfs>?>, _ flags: Int32) -> Int32 { 0 }


// Glibc declares it only for `_GNU_SOURCE`, which the module map does not set.
public let POSIX_SPAWN_SETSID: Int32 = 0x80
/// Fails, as `SO_NOSIGPIPE` does and for the same reason.
public let F_SETNOSIGPIPE: Int32 = 73

/// Linux compares file names byte for byte, whatever the folder.
public struct DarwinPathQuestion { fileprivate init() {} }
public let _PC_CASE_SENSITIVE = DarwinPathQuestion()
public func pathconf(_ path: String, _ name: DarwinPathQuestion) -> Int { 1 }
