import Foundation

// flightdeck-agent-vm: the one Flight Deck executable that holds
// com.apple.security.virtualization (planning v2 wave 2, stream H). Contents/MacOS, beside
// `flightdeck`.
//
//   flightdeck-agent-vm run <spec.json>
//       One planning agent's turn in a fresh micro-VM (`AgentVMTurnSpec`, written by
//       `AgentMicroVM.launch`). The CLI's stdout and stderr are this process's; its exit status
//       is this process's. The VM, its disk and the login proxy go when the turn ends, when
//       this process is signalled, or when its parent (the runner) dies.
//   flightdeck-agent-vm prepare <root> [--image-local <oci layout>] [--kernel-local <vmlinux>]
//       The first-use supply: the kernel, the init filesystem, the agent image and its base
//       ext4, each verified against its pin, written to `status.json` as it goes and to
//       `ready.json` when done. The two local options are honoured by Debug builds alone.

// A server: a peer that hangs up (the guest's relay, an upstream) is an error on that write, never
// the death of the turn (measured: a grok turn died of SIGPIPE in 3 s without this).
signal(SIGPIPE, SIG_IGN)

let arguments = CommandLine.arguments
func usage() -> Never {
    FileHandle.standardError.write(Data("usage: flightdeck-agent-vm run <spec.json> | prepare <root> [--image-local DIR] [--kernel-local FILE]\n".utf8))
    exit(2)
}
guard arguments.count >= 3 else { usage() }
func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

switch arguments[1] {
case "run":
    exit(await Turn.run(specPath: arguments[2]))
case "prepare":
    #if DEBUG
    let local = (option("--image-local"), option("--kernel-local"))
    #else
    let local: (String?, String?) = (nil, nil)
    #endif
    exit(await Supply.prepare(root: URL(fileURLWithPath: arguments[2], isDirectory: true), imageLayout: local.0, kernel: local.1))
default:
    usage()
}
