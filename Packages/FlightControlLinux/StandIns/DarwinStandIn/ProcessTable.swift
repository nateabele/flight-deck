import Glibc

// libproc and `sysctl(KERN_PROC…)`, read from `/proc`.
//
// A zombie counts as gone here. On macOS launchd reaps what an app leaves behind; in a container process 1
// may never do so, and a test run whose wrapper is a zombie for ever would read as one that never ends.

public struct darwin_proc {
    public var p_pid: pid_t = 0
    public var p_stat: CChar = 2
    public var p_starttime = timeval()
    public var p_comm: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}
public struct darwin_eproc {
    public var e_ppid: pid_t = 0
    public var e_pgid: pid_t = 0
    /// A C struct is as long as its place in an array, and callers rely on that: they offer room for one by its
    /// stride. Swift counts no padding at the end, and `sysctl` then wrote 4 bytes past the caller's variable.
    private var padding: Int32 = 0
}
public struct kinfo_proc {
    public var kp_proc = darwin_proc()
    public var kp_eproc = darwin_eproc()
    public init() {}
}

public let CTL_KERN: Int32 = 1, KERN_PROC: Int32 = 14, KERN_PROC_ALL: Int32 = 0, KERN_PROC_PID: Int32 = 1, KERN_PROC_UID: Int32 = 5
public let KERN_PROCARGS2: Int32 = 49, SZOMB: Int32 = 5

/// `/proc` files have no length, so they are read to the end.
private func contents(_ path: String) -> [UInt8]? {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var all: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n < 0, errno == EINTR { continue }
        guard n >= 0 else { return nil }
        if n == 0 { return all }
        all += buffer[0..<n]
    }
}

private func link(_ path: String) -> String? {
    var buffer = [CChar](repeating: 0, count: 4097)
    let n = readlink(path, &buffer, 4096)
    return n > 0 ? String(cString: buffer) : nil
}

/// When this machine started, in microseconds: a process's start is told in clock ticks since then. Read once:
/// `btime` moves with the clock, and a start time is compared for equality as the process's identity.
private let bootTime: Int64 = {
    let text = String(decoding: contents("/proc/stat") ?? [], as: UTF8.self)
    let line = text.split(separator: "\n").first { $0.hasPrefix("btime ") }
    return (line.flatMap { Int64($0.dropFirst(6)) } ?? 0) * 1_000_000
}()
private let ticks = Int64(max(1, sysconf(Int32(_SC_CLK_TCK))))

private func information(_ pid: pid_t) -> kinfo_proc? {
    // "pid (name) state ppid pgrp …": the name may hold spaces and brackets, so from its last bracket.
    guard let bytes = contents("/proc/\(pid)/stat"), let open = bytes.firstIndex(of: 0x28), let close = bytes.lastIndex(of: 0x29) else { return nil }
    let fields = String(decoding: bytes[(close + 1)...], as: UTF8.self).split(separator: " ")
    guard fields.count > 19, let parent = pid_t(fields[1]), let group = pid_t(fields[2]), let start = Int64(fields[19]) else { return nil }
    guard fields[0] != "Z", fields[0] != "X" else { return nil }
    var info = kinfo_proc()
    info.kp_proc.p_pid = pid
    let micros = bootTime + start * 1_000_000 / ticks
    info.kp_proc.p_starttime = timeval(tv_sec: Int(micros / 1_000_000), tv_usec: Int(micros % 1_000_000))
    withUnsafeMutableBytes(of: &info.kp_proc.p_comm) { $0.copyBytes(from: bytes[(open + 1)..<close].prefix(16)) }
    info.kp_eproc.e_ppid = parent
    info.kp_eproc.e_pgid = group
    return info
}

private func pids() -> [pid_t] {
    guard let folder = opendir("/proc") else { return [] }
    defer { closedir(folder) }
    var found: [pid_t] = []
    while let entry = readdir(folder) {
        let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if let pid = pid_t(name) { found.append(pid) }
    }
    return found
}

/// The bytes that `sysctl` answers with, copied by its rules: with no buffer only their size, and `ENOMEM`
/// when there is too little room.
private func answer(_ bytes: UnsafeRawBufferPointer, _ buffer: UnsafeMutableRawPointer?, _ size: UnsafeMutablePointer<Int>?) -> Int32 {
    guard let size else { return 0 }
    if let buffer {
        guard bytes.count <= size.pointee else { errno = ENOMEM; return -1 }
        if let from = bytes.baseAddress { buffer.copyMemory(from: from, byteCount: bytes.count) }
    }
    size.pointee = bytes.count
    return 0
}

public func sysctl(_ name: UnsafeMutablePointer<Int32>, _ count: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: UnsafeMutablePointer<Int>?,
                   _ new: UnsafeMutableRawPointer?, _ newSize: Int) -> Int32 {
    guard count >= 3, name[0] == CTL_KERN else { errno = ENOENT; return -1 }
    switch (name[1], name[2]) {
    case (KERN_PROC, KERN_PROC_PID) where count == 4:
        return [information(name[3])].compactMap { $0 }.withUnsafeBytes { answer($0, buffer, size) }
    case (KERN_PROC, KERN_PROC_UID) where count == 4:
        let user = uid_t(bitPattern: name[3])
        return pids().filter { pid in
            var info = stat()
            return lstat("/proc/\(pid)", &info) == 0 && info.st_uid == user
        }.compactMap(information).withUnsafeBytes { answer($0, buffer, size) }
    case (KERN_PROC, KERN_PROC_ALL):
        return pids().compactMap(information).withUnsafeBytes { answer($0, buffer, size) }
    case (KERN_PROCARGS2, let pid):
        // How many arguments, the program's path, and the arguments, each with a NUL at its end.
        guard let arguments = contents("/proc/\(pid)/cmdline"), !arguments.isEmpty else { errno = EINVAL; return -1 }
        var bytes = withUnsafeBytes(of: Int32(arguments.lazy.filter { $0 == 0 }.count)) { [UInt8]($0) }
        bytes += Array((link("/proc/\(pid)/exe") ?? "?").utf8) + [0] + arguments
        return bytes.withUnsafeBytes { answer($0, buffer, size) }
    default:
        errno = ENOENT
        return -1
    }
}

/// How many processes there are, and with a buffer their pids.
public func proc_listallpids(_ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 { fill(pids(), buffer, size) }
/// The same for one parent's.
public func proc_listchildpids(_ parent: pid_t, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
    fill(pids().filter { information($0)?.kp_eproc.e_ppid == parent }, buffer, size)
}
private func fill(_ pids: [pid_t], _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
    guard let buffer else { return Int32(pids.count) }
    let fitting = pids.prefix(Int(size) / MemoryLayout<pid_t>.stride)
    for (i, pid) in fitting.enumerated() { buffer.storeBytes(of: pid, toByteOffset: i * MemoryLayout<pid_t>.stride, as: pid_t.self) }
    return Int32(fitting.count)
}

// MARK: One process's files

public struct proc_fdinfo {
    public var proc_fd: Int32 = 0
    public var proc_fdtype: UInt32 = 0
    public init() {}
}
public struct vnode_info_path {
    /// `PATH_MAX` bytes, in words so that the tuple can be written down.
    public var vip_path: (Block, Block, Block, Block, Block, Block, Block, Block) = (.init(), .init(), .init(), .init(), .init(), .init(), .init(), .init())
    public struct Block {
        var words: (SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>, SIMD64<UInt8>)
            = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
    }
}
public struct proc_vnodepathinfo {
    public var pvi_cdir = vnode_info_path()
    public init() {}
}
/// A pipe's two ends have one inode here, and handles of their own on macOS. So a handle is the inode with a
/// last bit that says which end, and the peer is the other.
public struct pipe_info {
    public var pipe_handle: UInt64 = 0
    public var pipe_peerhandle: UInt64 = 0
    public var pipe_status: Int32 = 0
    private var padding: Int32 = 0
}
public struct pipe_fdinfo {
    public var pipeinfo = pipe_info()
    public init() {}
}
public let PROC_PIDLISTFDS: Int32 = 1, PROC_PIDVNODEPATHINFO: Int32 = 9, PROC_PIDFDPIPEINFO: Int32 = 6, PROC_PIDTBSDINFO: Int32 = 3
/// Only the parent, which is what is read of it.
public struct proc_bsdinfo { public var pbi_ppid: UInt32 = 0; public init() {} }
public let PROX_FDTYPE_VNODE: Int32 = 1, PROX_FDTYPE_PIPE: Int32 = 6

public func proc_pidinfo(_ pid: pid_t, _ what: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
    switch what {
    case PROC_PIDLISTFDS:
        guard let folder = opendir("/proc/\(pid)/fd") else { return 0 }
        defer { closedir(folder) }
        var found: [proc_fdinfo] = []
        while let entry = readdir(folder) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard let fd = Int32(name) else { continue }
            var info = proc_fdinfo()
            info.proc_fd = fd
            info.proc_fdtype = UInt32(link("/proc/\(pid)/fd/\(fd)")?.hasPrefix("pipe:") == true ? PROX_FDTYPE_PIPE : PROX_FDTYPE_VNODE)
            found.append(info)
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard let buffer else { return Int32(found.count * stride) }
        let fitting = found.prefix(Int(size) / stride)
        for (i, info) in fitting.enumerated() { buffer.storeBytes(of: info, toByteOffset: i * stride, as: proc_fdinfo.self) }
        return Int32(fitting.count * stride)
    case PROC_PIDTBSDINFO:
        guard let buffer, Int(size) >= MemoryLayout<proc_bsdinfo>.size, let found = information(pid) else { return 0 }
        var info = proc_bsdinfo()
        info.pbi_ppid = UInt32(bitPattern: found.kp_eproc.e_ppid)
        buffer.copyMemory(from: &info, byteCount: MemoryLayout<proc_bsdinfo>.size)
        return size
    case PROC_PIDVNODEPATHINFO:
        guard let buffer, Int(size) >= MemoryLayout<proc_vnodepathinfo>.size, let folder = link("/proc/\(pid)/cwd") else { return 0 }
        var info = proc_vnodepathinfo()
        withUnsafeMutableBytes(of: &info.pvi_cdir.vip_path) { $0.copyBytes(from: Array(folder.utf8).prefix($0.count - 1)) }
        buffer.copyMemory(from: &info, byteCount: MemoryLayout<proc_vnodepathinfo>.size)
        return size
    default:
        return 0
    }
}

public func proc_pidfdinfo(_ pid: pid_t, _ fd: Int32, _ what: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
    guard what == PROC_PIDFDPIPEINFO, let buffer, Int(size) >= MemoryLayout<pipe_fdinfo>.size,
          let name = link("/proc/\(pid)/fd/\(fd)"), name.hasPrefix("pipe:["), let inode = UInt64(name.dropFirst(6).dropLast()),
          let flags = String(decoding: contents("/proc/\(pid)/fdinfo/\(fd)") ?? [], as: UTF8.self).split(separator: "\n")
              .first(where: { $0.hasPrefix("flags:") }).flatMap({ Int32($0.dropFirst(6).filter { $0 != "\t" && $0 != " " }, radix: 8) })
    else { return 0 }
    var info = pipe_fdinfo()
    let isWriteEnd = flags & O_ACCMODE != O_RDONLY
    info.pipeinfo.pipe_handle = inode << 1 | (isWriteEnd ? 1 : 0)
    info.pipeinfo.pipe_peerhandle = info.pipeinfo.pipe_handle ^ 1
    // `PIPE_EOF`: the last write end has closed, also with bytes still to read. Linux says that with POLLHUP,
    // and only about one's own descriptor.
    if !isWriteEnd, pid == getpid() {
        var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&request, 1, 0) >= 0, request.revents & Int16(POLLHUP) != 0 { info.pipeinfo.pipe_status = 0x80 }
    }
    buffer.copyMemory(from: &info, byteCount: MemoryLayout<pipe_fdinfo>.size)
    return size
}
