import Foundation
import VaultCore
import Security

// Test-only: kd-pgproxy-test <port> <service> <real postgres URL>. Approves every connection for <service>.
let args = CommandLine.arguments
guard args.count == 4, let port = UInt16(args[1]), let target = PostgresURL.parse(args[3]) else {
  FileHandle.standardError.write(Data("usage: kd-pgproxy-test <port> <service> <postgres URL>\n".utf8)); exit(2)
}
let service = args[2]
let proxy = PostgresProxy(port: port) { s, _, _ in
  s == service ? .success(target) : .failure(PostgresProxy.Refusal("no database key named \(s)"))
}
// The TLS version each upstream connection negotiated, on stderr (the suite checks it).
PostgresProxy.tlsObserver = { host, v in
  let name = v.map { $0 == .TLSv13 ? "TLSv1.3" : $0 == .TLSv12 ? "TLSv1.2" : "TLS \($0.rawValue)" } ?? "unknown"
  FileHandle.standardError.write(Data("upstream \(host): \(name)\n".utf8))
}
try proxy.start()
print(PostgresURL.local(service: service, target: target, port: port))
fflush(stdout)
dispatchMain()
