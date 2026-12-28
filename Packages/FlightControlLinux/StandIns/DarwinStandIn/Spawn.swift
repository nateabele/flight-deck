import Glibc

// `posix_spawn` with macOS's optional handles and its close-on-exec default.
//
// On macOS both types are pointers to something of the system's, declared nil and made by `init`. Glibc's are
// plain structs. The calls below take the optional struct and keep its own value in it.

/// Not a Glibc flag. `posix_spawn` below makes it true with a last file action that closes everything from
/// descriptor 3 up: without it an hour-long test run holds every pipe and lock of this process open.
public let POSIX_SPAWN_CLOEXEC_DEFAULT: Int32 = 0x4000

private func real<T>(_ pointer: UnsafeMutablePointer<T?>) -> UnsafeMutablePointer<T> {
    // An optional struct has its value first, so the address is the same.
    UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: T.self)
}

@discardableResult public func posix_spawn_file_actions_init(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>) -> Int32 {
    actions.pointee = Glibc.posix_spawn_file_actions_t()
    return Glibc.posix_spawn_file_actions_init(real(actions))
}
@discardableResult public func posix_spawn_file_actions_destroy(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>) -> Int32 {
    Glibc.posix_spawn_file_actions_destroy(real(actions))
}
@discardableResult public func posix_spawn_file_actions_addchdir_np(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ path: String) -> Int32 {
    Glibc.posix_spawn_file_actions_addchdir_np(real(actions), path)
}
@discardableResult public func posix_spawn_file_actions_addopen(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ fd: Int32, _ path: String,
                                                                _ flags: Int32, _ mode: mode_t) -> Int32 {
    Glibc.posix_spawn_file_actions_addopen(real(actions), fd, path, flags, mode)
}
@discardableResult public func posix_spawn_file_actions_adddup2(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ from: Int32, _ to: Int32) -> Int32 {
    Glibc.posix_spawn_file_actions_adddup2(real(actions), from, to)
}
@discardableResult public func posix_spawn_file_actions_addclose(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ fd: Int32) -> Int32 {
    Glibc.posix_spawn_file_actions_addclose(real(actions), fd)
}

@discardableResult public func posix_spawnattr_init(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>) -> Int32 {
    attributes.pointee = Glibc.posix_spawnattr_t()
    return Glibc.posix_spawnattr_init(real(attributes))
}
@discardableResult public func posix_spawnattr_destroy(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>) -> Int32 {
    Glibc.posix_spawnattr_destroy(real(attributes))
}
@discardableResult public func posix_spawnattr_setflags(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ flags: Int16) -> Int32 {
    let rc = Glibc.posix_spawnattr_setflags(real(attributes), flags & ~Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    // Kept in the struct's padding, which Glibc neither reads nor writes after `init`.
    real(attributes).pointee.__pad.14 = Int32(flags) & POSIX_SPAWN_CLOEXEC_DEFAULT
    return rc
}
@discardableResult public func posix_spawnattr_setpgroup(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ group: pid_t) -> Int32 {
    Glibc.posix_spawnattr_setpgroup(real(attributes), group)
}
@discardableResult public func posix_spawnattr_setsigdefault(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ set: UnsafePointer<sigset_t>) -> Int32 {
    Glibc.posix_spawnattr_setsigdefault(real(attributes), set)
}
@discardableResult public func posix_spawnattr_setsigmask(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ set: UnsafePointer<sigset_t>) -> Int32 {
    Glibc.posix_spawnattr_setsigmask(real(attributes), set)
}

/// Each spawn's actions are used once (all three callers make them, spawn, and destroy them), so the last one
/// is added here, after every descriptor the caller wanted is in place. `inout`, because it is added to them.
public func posix_spawn(_ pid: UnsafeMutablePointer<pid_t>, _ path: String, _ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>,
                        _ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ argv: UnsafePointer<UnsafeMutablePointer<CChar>?>,
                        _ envp: UnsafePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    if real(attributes).pointee.__pad.14 != 0 {
        let rc = posix_spawn_file_actions_addclosefrom_np(real(actions), 3)
        guard rc == 0 else { return rc }
    }
    return Glibc.posix_spawn(pid, path, real(actions), real(attributes), UnsafeMutablePointer(mutating: argv), UnsafeMutablePointer(mutating: envp))
}
public func posix_spawn(_ pid: UnsafeMutablePointer<pid_t>, _ path: UnsafePointer<CChar>, _ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>,
                        _ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ argv: [UnsafeMutablePointer<CChar>?],
                        _ envp: [UnsafeMutablePointer<CChar>?]) -> Int32 {
    argv.withUnsafeBufferPointer { argv in
        envp.withUnsafeBufferPointer { envp in posix_spawn(pid, String(cString: path), actions, attributes, argv.baseAddress!, envp.baseAddress!) }
    }
}
