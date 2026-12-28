import Glibc

public typealias copyfile_flags_t = UInt32
/// ACL, mode, extended attributes and data, never over a file, as a clone where the disk can.
public let COPYFILE_CLONE: Int32 = 1 << 24

/// One file or link, as `COPYFILE_CLONE` copies it: never over a file (`EEXIST`), with its mode and its times.
/// `cp`'s way of asking for a clone (`FICLONE`) is tried first; most server disks refuse it and get a copy.
public func copyfile(_ from: String, _ to: String, _ state: OpaquePointer?, _ flags: copyfile_flags_t) -> Int32 {
    var info = stat()
    guard lstat(from, &info) == 0 else { return -1 }
    if info.st_mode & S_IFMT == S_IFLNK {
        var target = [CChar](repeating: 0, count: 4097)
        guard readlink(from, &target, 4096) >= 0 else { return -1 }
        return symlink(target, to)
    }
    // Opening a pipe would wait for its other end.
    guard info.st_mode & S_IFMT == S_IFREG else { errno = ENOTSUP; return -1 }
    let input = open(from, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard input >= 0 else { return -1 }
    defer { close(input) }
    let output = open(to, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard output >= 0 else { return -1 }
    guard fill(output, from: input), fchmod(output, info.st_mode & 0o7777) == 0,
          [info.st_atim, info.st_mtim].withUnsafeBufferPointer({ futimens(output, $0.baseAddress) }) == 0 else {
        let why = errno
        close(output)
        unlink(to)
        errno = why
        return -1
    }
    return close(output)
}

private let FICLONE: UInt = 0x4004_9409

private func fill(_ output: Int32, from input: Int32) -> Bool {
    if ioctl(output, FICLONE, input) == 0 { return true }
    var buffer = [UInt8](repeating: 0, count: 1 << 17)
    while true {
        let count = read(input, &buffer, buffer.count)
        if count == 0 { return true }
        if count < 0 { if errno == EINTR { continue }; return false }
        var done = 0
        while done < count {
            let wrote = buffer.withUnsafeBytes { write(output, $0.baseAddress! + done, count - done) }
            if wrote < 0 { if errno == EINTR { continue }; return false }
            done += wrote
        }
    }
}
