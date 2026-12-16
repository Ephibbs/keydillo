import Foundation
import Darwin

public struct ClientProcess: Equatable, Hashable, Sendable {
  public var pid: Int32
  public var name: String
  /// Nearest ancestor that looks like an agent (claude, codex, cursor...), if any.
  public var agent: String?
  /// pid of that agent ancestor, used to scope "once per session" approvals.
  public var agentPid: Int32?
  /// Start time of the agent ancestor, so a recycled pid is not mistaken for the same agent.
  public var agentStart: UInt64 = 0
  /// An app that runs several agents and outlives them (T3 Code), when one started the caller: its pid and start.
  /// It only widens the session (one approval covers all its threads until it quits). It is never trusted and
  /// never named: `agent` and `agentVerified` still come from the nearest agent.
  public var hostPid: Int32?
  public var hostStart: UInt64 = 0
  /// Process start time, so a recycled pid is not mistaken for the same process.
  public var startTime: UInt64
  /// Full path of the calling executable.
  public var path: String = ""
  /// The caller's Unix session leader (a terminal tab's login shell, an agent's shell, an app).
  /// Approvals are bound to it, so another terminal or app gets its own prompt.
  public var rootPid: Int32 = -1
  public var rootStart: UInt64 = 0
  public var rootPath: String = ""
  /// Working directory of the caller, when readable (used for per-project rules).
  public var cwd: String?
  /// What the AI says this run uses keys for (`kd --why "…"` or KEYDILLO_WHY), cleaned to one short line.
  /// The AI's own words, never verified. Not part of `sessionKey`, so it never changes which approval applies.
  public var purpose: String?

  public init(pid: Int32, name: String, agent: String? = nil, agentPid: Int32? = nil, startTime: UInt64 = 0) {
    self.pid = pid; self.name = name; self.agent = agent; self.agentPid = agentPid; self.startTime = startTime
  }

  /// False when we couldn't tell who connected. Such callers never get cached approvals.
  public var identified: Bool { pid > 0 && startTime > 0 }

  /// The process tree an approval belongs to. Another terminal, app or session gets its own prompt.
  /// When an AI tool (claude, codex, cursor...) started the caller, that tool's whole tree is the session:
  /// Claude Code runs each command in a fresh Unix session, so keying on that would ask again for every command.
  public var sessionKey: String {
    guard identified else { return "unidentified|\(UUID().uuidString)" }   // never matches a cached grant
    if let s = sessionProcess { return "\(s.pid)|\(s.start)" }
    return "\(pid)|\(startTime)"
  }

  /// The process whose lifetime an approval follows: the app hosting the AI tool (T3 Code), else the AI tool, else the
  /// Unix session leader, else nil (the caller itself).
  public var sessionProcess: (pid: Int32, start: UInt64)? {
    if let h = hostPid, h > 0, hostStart > 0 { return (h, hostStart) }
    if let a = agentPid, a > 0, agentStart > 0 { return (a, agentStart) }
    if rootPid > 0 { return (rootPid, rootStart) }
    return nil
  }

  /// False once the process an approval follows has exited (or its pid was reused).
  public var sessionAlive: Bool {
    guard identified else { return false }
    let s = sessionProcess ?? (pid, startTime)
    return ProcessLookup.startTime(of: s.pid) == s.start
  }

  /// True when the agent's code signature matches its maker (set by `describe`): Claude Code by Anthropic, Cursor by Anysphere,
  /// Codex by OpenAI.
  /// False when it was started in a mode that runs other code, such as `ELECTRON_RUN_AS_NODE=1`.
  public var agentVerified = false

  /// What the approval prompt calls the caller. "Claude Code" only when Anthropic's signature checks out;
  /// anything else is shown by its file name, so a program can't borrow a trusted name by renaming itself.
  public var friendlyName: String {
    if agentVerified { return ProcessLookup.verifiedName(agent) ?? "Claude Code" }
    if let agent { return "\(agent) (unverified)" }
    // A program named like an AI tool (e.g. a file called "Claude Code") is tagged too.
    let squashed = name.lowercased().replacingOccurrences(of: " ", with: "")
    if ProcessLookup.agentNames.contains(where: { squashed.contains($0) }) { return "\(name) (unverified)" }
    return name
  }

  public var displayName: String {
    if let agent, agent != name { return "\(name) via \(agent)" }
    return name
  }

  public static let unknown = ClientProcess(pid: -1, name: "unknown process")
}

/// Maps a loopback TCP connection back to the process that opened it, using libproc.
public enum ProcessLookup {
  static let agentNames = ["claude", "codex", "cursor", "aider", "goose", "gemini", "opencode", "windsurf", "copilot"]

  /// `clientPort` is the client's local port (our remote port).
  /// True when the connection from `clientPort` to `serverPort` was opened by this process itself.
  public static func isOwnConnection(from clientPort: UInt16, to serverPort: UInt16) -> Bool {
    owns(pid: getpid(), localPort: clientPort, remotePort: serverPort)
  }

  public static func process(connectedFrom clientPort: UInt16, to serverPort: UInt16) -> ClientProcess {
    let ownPid = getpid()
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return .unknown }
    var pids = [Int32](repeating: 0, count: Int(count) * 2)
    let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
    for pid in pids.prefix(Int(n)) where pid > 0 && pid != ownPid {
      if owns(pid: pid, localPort: clientPort, remotePort: serverPort) { return describe(pid) }
    }
    return .unknown
  }

  static func owns(pid: Int32, localPort: UInt16, remotePort: UInt16) -> Bool {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return false }
    let fdCount = Int(size) / MemoryLayout<proc_fdinfo>.stride
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCount)
    let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
    guard got > 0 else { return false }
    for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
      var info = socket_fdinfo()
      let r = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
      guard r == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_kind == SOCKINFO_TCP else { continue }
      let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
      let lport = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
      let fport = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
      if lport == localPort && fport == remotePort { return true }
    }
    return false
  }

  public static func describe(_ pid: Int32) -> ClientProcess {
    var p = ClientProcess(pid: pid, name: name(of: pid), startTime: startTime(of: pid))
    p.path = path(of: pid)
    p.cwd = cwd(of: pid)
    var cur = pid
    for _ in 0..<16 {
      let exe = path(of: cur)
      // The outermost session host wins: T3 Code's app rather than its server, so the session lasts until T3 quits.
      if isSessionHost(path: exe) { p.hostPid = cur; p.hostStart = startTime(of: cur) }
      let n = name(of: cur).lowercased()
      if p.agent == nil, agentNames.contains(where: { n == $0 || n.hasPrefix($0 + "-") || n.hasPrefix($0 + ".") }) { p.agent = name(of: cur); p.agentPid = cur; p.agentStart = startTime(of: cur) }
      // Claude Code's native installer names its binary after the version (…/claude/versions/2.1.319).
      if p.agent == nil, path(of: cur).contains("/claude/versions/") { p.agent = "claude"; p.agentPid = cur; p.agentStart = startTime(of: cur) }
      if p.agent == nil, isPiProcess(name: n, args: (n == "node" || n == "bun") ? arguments(of: cur) : []) {
        p.agent = "pi"; p.agentPid = cur; p.agentStart = startTime(of: cur)
      }
      let parent = parentPid(of: cur)
      if parent <= 1 || parent == cur { break }
      cur = parent
    }
    if let a = p.agentPid, let team = verifiedTeam(p.agent), let name = verifiedName(p.agent) {
      let line = commandLine(of: a)
      p.agentVerified = signingTeam(a) == team && !runsOtherCode(agent: name, args: line.args, env: line.env)
    }
    // Requests that come through keydillo's own proxy (`kd`, or a Claude Code session's routing) arrive from the
    // keydillo command, not the program that made them. Name the program it serves, after checking it really is
    // keydillo's binary (same signing team as this app). The approval still belongs to that proxy's own session.
    if p.agent == nil, let served = servedBy(pid) {
      if let owner = served.owner {
        let o = describe(owner)
        p.agent = o.agent; p.agentPid = o.agentPid; p.agentStart = o.agentStart; p.agentVerified = o.agentVerified
        if p.hostPid == nil { p.hostPid = o.hostPid; p.hostStart = o.hostStart }
        if p.agent == nil { p.name = o.name }
      } else if let command = served.command {
        p.name = command
      }
    }
    p.purpose = purpose(of: pid)
    // The caller's Unix session (a terminal tab, an agent's shell, an app) is what an approval belongs to.
    let sid = getsid(pid)
    if sid > 1 {
      p.rootPid = sid; p.rootStart = startTime(of: sid); p.rootPath = path(of: sid)
    }
    return p
  }

  /// True for T3 Code's own executable: …/T3 Code….app/Contents/MacOS/T3 Code…, which is both the desktop app and
  /// (with ELECTRON_RUN_AS_NODE=1) its server that starts each thread's agent (Claude Code, Codex, Pi…). Without
  /// this, each T3 thread's agent would be its own session and ask again. Its helper apps (inside Contents/Frameworks)
  /// never start agents and don't count.
  ///
  /// Matched by path, not signature, on purpose: being a session host gives nothing but a session of its own. A
  /// program that copies this layout only groups its own children, which it started anyway; it can't join the real
  /// T3's session (that needs the real T3's pid and start time) and it never makes an agent verified or trusted.
  public static func isSessionHost(path: String) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count >= 4, !path.contains("/Contents/Frameworks/") else { return false }
    let exe = parts[parts.count - 1], macOS = parts[parts.count - 2], contents = parts[parts.count - 3], bundle = parts[parts.count - 4]
    return macOS == "MacOS" && contents == "Contents" && bundle.hasSuffix(".app")
      && bundle.hasPrefix("T3 Code") && exe.hasPrefix("T3 Code")
  }

  /// Identifies Pi when run directly or under node/bun, without substring-matching "pi" against unrelated names like pip.
  public static func isPiProcess(name: String, args: [String]) -> Bool {
    let lower = name.lowercased()
    if lower == "pi" { return true }
    guard lower == "node" || lower == "bun" else { return false }
    if args.first == "pi" { return true }
    guard let script = args.dropFirst().first(where: { !$0.isEmpty && !$0.hasPrefix("-") }) else { return false }
    return (script as NSString).lastPathComponent == "pi" || script.contains("pi-coding-agent")
  }

  public static func path(of pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
  }

  public static func cwd(of pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let r = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
    guard r == Int32(MemoryLayout<proc_vnodepathinfo>.size) else { return nil }
    return withUnsafePointer(to: info.pvi_cdir.vip_path) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
  }

  /// True if `pid` is `ancestor` or one of its descendants.
  public static func isDescendant(_ pid: Int32, of ancestor: Int32) -> Bool {
    var cur = pid
    for _ in 0..<32 {
      if cur == ancestor { return true }
      let parent = parentPid(of: cur)
      if parent <= 1 || parent == cur { return false }
      cur = parent
    }
    return false
  }

  public static func name(of pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
      return URL(fileURLWithPath: String(cString: buf)).lastPathComponent
    }
    var nbuf = [CChar](repeating: 0, count: 256)
    proc_name(pid, &nbuf, UInt32(nbuf.count))
    let s = String(cString: nbuf)
    return s.isEmpty ? "pid \(pid)" : s
  }

  static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
    return r == Int32(MemoryLayout<proc_bsdinfo>.size) ? info : nil
  }

  /// Process group. A background job a shell script starts (`cmd &`, `nohup cmd &`) stays in the script's group even
  /// after the script exits, and other programs can't join a group in another session.
  public static func processGroup(of pid: Int32) -> Int32 { Int32(bsdInfo(pid)?.pbi_pgid ?? 0) }

  public static func parentPid(of pid: Int32) -> Int32 { Int32(bsdInfo(pid)?.pbi_ppid ?? 0) }
  /// Every process id on the Mac.
  public static func allPids() -> [Int32] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var buf = [Int32](repeating: 0, count: Int(n) + 64)
    let got = proc_listallpids(&buf, Int32(buf.count * MemoryLayout<Int32>.size))
    return Array(buf.prefix(Int(max(got, 0)))).filter { $0 > 0 }
  }

  public static func startTime(of pid: Int32) -> UInt64 {
    guard let i = bsdInfo(pid) else { return 0 }
    return i.pbi_start_tvsec * 1_000_000 + i.pbi_start_tvusec
  }
}

import Security

public extension ProcessLookup {
  /// Anthropic's Apple team ID, which signs Claude Code.
  static let anthropicTeam = "Q6L2SF6YDW"
  /// OpenAI's Apple team ID ("Developer ID Application: OpenAI OpCo, LLC"), which signs the Codex CLI.
  static let openAITeam = "2DC432GLL2"
  /// Apple developer teams that sign each agent we name without "(unverified)". `exact`: only an executable with exactly
  /// this file name matches. Codex needs it: the Codex CLI binary is named `codex` (npm's
  /// …/vendor/<target>/bin/codex, ChatGPT's CodexCLI.app/Contents/MacOS/codex), but OpenAI signs other binaries too,
  /// such as `codex-code-mode-host`, which runs JavaScript it is sent, and the Codex desktop app is Electron ("Codex").
  /// npm's `codex` command is a node script that starts the native binary; that node process is never matched.
  static let agentTeams: [(prefix: String, team: String, name: String, exact: Bool)] = [
    ("claude", anthropicTeam, "Claude Code", false),
    ("cursor", "VDXQ22DGB9", "Cursor", false),   // Anysphere, Inc.
    ("codex", openAITeam, "Codex", true),
  ]
  static func agentTeam(_ agent: String?) -> (prefix: String, team: String, name: String, exact: Bool)? {
    guard let agent else { return nil }
    let a = agent.lowercased()
    return agentTeams.first { $0.exact ? agent == $0.prefix : a.hasPrefix($0.prefix) }
  }
  static func verifiedTeam(_ agent: String?) -> String? { agentTeam(agent)?.team }
  /// Switches that make an agent's signed binary run code its maker didn't ship. Claude Code is a Bun executable:
  /// `BUN_OPTIONS="--preload x.js" claude` runs x.js. Cursor is Electron: `ELECTRON_RUN_AS_NODE=1 Cursor x.js`,
  /// `NODE_OPTIONS="--require x.js"` and `--inspect` do the same. The signature still checks out, so these are refused.
  static let otherCodeSwitches: [String: (env: [String], args: [String])] = [
    "Claude Code": (env: ["BUN_OPTIONS", "BUN_BE_BUN", "BUN_INSPECT", "BUN_INSPECT_CONNECT_TO"], args: []),
    "Cursor": (env: ["ELECTRON_RUN_AS_NODE", "NODE_OPTIONS"], args: ["--inspect", "--remote-debugging"]),
    // Codex is a native Rust binary: no embedded script runtime, preload or inspector switch to turn off. It runs
    // commands for its model, as every agent here does; code-mode JavaScript runs in `codex-code-mode-host`,
    // which is never verified (see `agentTeams`).
    "Codex": (env: [], args: []),
  ]

  /// True when the agent process was started with a switch from `otherCodeSwitches`, or its command line can't be
  /// read (then keydillo can't tell, so it doesn't verify the agent).
  static func runsOtherCode(agent: String, args: [String], env: [String: String]) -> Bool {
    guard !args.isEmpty, let switches = otherCodeSwitches[agent] else { return true }
    if switches.env.contains(where: { env[$0] != nil }) { return true }
    return args.dropFirst().contains { arg in switches.args.contains { arg.hasPrefix($0) } }
  }

  /// Names of the AI apps keydillo can verify by code signature.
  public static var verifiedAgentNames: [String] { agentTeams.map(\.name) }
  /// "Claude Code, Cursor and Codex", for prompts and settings text.
  static var verifiedAgentList: String { joinedList(verifiedAgentNames) }
  static func joinedList(_ names: [String]) -> String {
    names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
  }
  public static func verifiedName(_ agent: String?) -> String? { agentTeam(agent)?.name }

  /// The command line of `pid`.
  static func arguments(of pid: Int32) -> [String] { commandLine(of: pid).args }

  /// The command line and starting environment of `pid`.
  static func commandLine(of pid: Int32) -> (args: [String], env: [String: String]) {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return ([], [:]) }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return ([], [:]) }
    let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    var i = 4
    while i < size && buf[i] != 0 { i += 1 }   // executable path
    while i < size && buf[i] == 0 { i += 1 }   // padding
    var args: [String] = []
    while args.count < argc && i < size {
      let start = i
      while i < size && buf[i] != 0 { i += 1 }
      args.append(String(decoding: buf[start..<i], as: UTF8.self))
      i += 1
    }
    var env: [String: String] = [:]
    while i < size && buf[i] != 0 {
      let start = i
      while i < size && buf[i] != 0 { i += 1 }
      let entry = String(decoding: buf[start..<i], as: UTF8.self)
      if let eq = entry.firstIndex(of: "=") { env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...]) }
      i += 1
    }
    return (args, env)
  }

  /// Apple team that signed `pid` (nil for the current process when `pid` is nil), or nil if unsigned.
  static func signingTeam(_ pid: Int32?) -> String? {
    var code: SecCode?
    if let pid {
      guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code) == errSecSuccess else { return nil }
    } else {
      guard SecCodeCopySelf([], &code) == errSecSuccess else { return nil }
    }
    guard let code, SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return dict[kSecCodeInfoTeamIdentifier as String] as? String
  }

  /// True when `pid` runs keydillo's own command-line binary, signed by the same team as this process.
  public static func isKeydilloBinary(_ pid: Int32) -> Bool {
    guard pid > 0, path(of: pid).hasSuffix("/bin/keydillo") else { return false }
    guard let mine = signingTeam(nil) else { return false }
    return signingTeam(pid) == mine
  }

  /// When `pid` is keydillo's own command running `kd`/`keydillo run` or a Claude Code session's proxy, who it serves.
  static func servedBy(_ pid: Int32) -> (owner: Int32?, command: String?)? {
    guard path(of: pid).hasSuffix("/bin/keydillo") || name(of: pid) == "keydillo" || name(of: pid) == "kd" else { return nil }
    guard let mine = signingTeam(nil), signingTeam(pid) == mine else { return nil }
    let args = Array(arguments(of: pid).dropFirst())
    // kd [--why "…"] <command> / keydillo run [--why "…"] [--] <command>
    var rest = args
    if rest.first == "run" { rest.removeFirst() }
    if rest.first == "__run-core" { rest.removeFirst(min(2, rest.count)) }   // kd's proxy process: __run-core <fd> -- <command>
    rest = splitWhy(rest).rest
    if rest.first == "--" { rest.removeFirst() }
    guard let cmd = rest.first, !cmd.hasPrefix("-") else { return nil }
    return (nil, (cmd as NSString).lastPathComponent)
  }

  /// The nearest `kd`/`keydillo run` at or above `pid` that was given a reason (`--why`, else KEYDILLO_WHY).
  static func purpose(of pid: Int32) -> String? {
    var cur = pid
    for _ in 0..<12 {
      let n = name(of: cur)
      if n == "keydillo" || n == "kd" || path(of: cur).hasSuffix("/bin/keydillo") {
        let cl = commandLine(of: cur)
        var rest = Array(cl.args.dropFirst())
        let viaKd = ((cl.args.first ?? "") as NSString).lastPathComponent == "kd"
        if !viaKd, rest.first == "run" { rest.removeFirst() }
        if let why = splitWhy(rest).why ?? cl.env["KEYDILLO_WHY"].flatMap(cleanPurpose) { return why }
      }
      let parent = parentPid(of: cur)
      if parent <= 1 || parent == cur { break }
      cur = parent
    }
    return nil
  }
}

public extension ProcessLookup {
  static let maxPurposeLength = 60

  /// Takes a leading `--why "…"` (or `--why=…`) off `kd`'s arguments. Anything after the command, or after `--`, is left alone.
  static func splitWhy(_ args: [String]) -> (why: String?, rest: [String]) {
    var why: String?
    var i = 0
    while i < args.count {
      if args[i] == "--why" {
        if i + 1 < args.count { why = cleanPurpose(args[i + 1]) }
        i += 2
      } else if args[i].hasPrefix("--why=") {
        why = cleanPurpose(String(args[i].dropFirst(6)))
        i += 1
      } else { break }
    }
    return (why, Array(args[min(i, args.count)...]))
  }

  /// One line, no control characters, at most 60 characters (cut with …). Nil when nothing is left.
  static func cleanPurpose(_ raw: String) -> String? {
    let scalars = raw.unicodeScalars.map { s -> Character in
      CharacterSet.controlCharacters.contains(s) || CharacterSet.newlines.contains(s)
        || s.properties.generalCategory == .format ? " " : Character(s)
    }
    let line = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard !line.isEmpty else { return nil }
    return line.count > maxPurposeLength ? String(line.prefix(maxPurposeLength - 1)) + "…" : line
  }
}

/// Which callers a trusted AI app covers: only ones whose agent ancestor passed the code-signature check,
/// matched by its verified name. Unverified or unidentified callers never match.
public enum TrustRule {
  public static func allows(_ c: ClientProcess, trusted: [String]) -> Bool {
    guard c.identified, c.agentVerified, let name = ProcessLookup.verifiedName(c.agent) else { return false }
    return trusted.contains(name)
  }
}
