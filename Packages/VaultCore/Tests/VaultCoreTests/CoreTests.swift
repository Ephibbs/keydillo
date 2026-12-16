import XCTest
import LocalAuthentication
import Network
@testable import VaultCore

final class StubApprover: Approver, @unchecked Sendable {
  var answer = true
  var calls = 0
  func approve(_ request: ApprovalRequest) async -> ApprovalResult {
    calls += 1
    return answer ? .approved(nil) : .denied
  }
}

final class MemorySecrets: SecretProvider {
  var values: [String: Data] = [:]
  func secret(for name: String, context: LAContext?) throws -> Data {
    guard let v = values[name] else { throw VaultError.keyNotFound(name) }
    return v
  }
}

/// Tiny upstream that echoes the request line and headers back as the body.
final class EchoServer: @unchecked Sendable {
  let listener: NWListener
  var port: UInt16 { listener.port!.rawValue }
  init() throws {
    listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { c in
      c.start(queue: .global())
      c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
        let text = String(decoding: data ?? Data(), as: UTF8.self)
        let head = text.components(separatedBy: "\r\n\r\n").first ?? ""
        let body = Data(head.utf8)
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Echo-Key: \(head.contains("sk_TESTSECRET123") ? "sk_TESTSECRET123" : "none")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(resp.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
      }
    }
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.start(queue: .global())
    ready.wait()
  }
}

final class ParserTests: XCTestCase {
  func testParsesRequestWithBody() {
    let raw = Data("POST /elevenlabs/v1/x?a=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello".utf8)
    guard case .complete(let r, let n) = HTTPParser.parse(raw) else { return XCTFail() }
    XCTAssertEqual(r.method, "POST"); XCTAssertEqual(r.target, "/elevenlabs/v1/x?a=1")
    XCTAssertEqual(r.body, Data("hello".utf8)); XCTAssertEqual(n, raw.count)
  }
  func testIncompleteBody() {
    XCTAssertEqual(HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc".utf8)), .incomplete)
  }
  func testDecodesChunkedBody() {
    let raw = Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
    guard case .complete(let r, let n) = HTTPParser.parse(raw) else { return XCTFail() }
    XCTAssertEqual(String(decoding: r.body, as: UTF8.self), "hello world"); XCTAssertEqual(n, raw.count)
    XCTAssertEqual(HTTPParser.parse(raw.prefix(raw.count - 4)), .incomplete)
  }
}

final class RuleTests: XCTestCase {
  func testPathRules() {
    let svc = ServiceConfig(name: "elevenlabs", upstreamHost: "api.elevenlabs.io", authHeader: "xi-api-key",
                            allowed: [PathRule(method: "POST", pattern: "/v1/text-to-speech/*"), PathRule(method: "GET", pattern: "/v1/voices")])
    XCTAssertTrue(svc.permits(method: "POST", path: "/v1/text-to-speech/abc"))
    XCTAssertFalse(svc.permits(method: "GET", path: "/v1/text-to-speech/abc"))
    XCTAssertTrue(svc.permits(method: "get", path: "/v1/voices"))
    XCTAssertFalse(svc.permits(method: "DELETE", path: "/v1/voices"))
  }
  func testValidation() {
    XCTAssertThrowsError(try ServiceConfig(name: "x", upstreamHost: "evil.com", upstreamScheme: "http", authHeader: "k").validate())
    XCTAssertNoThrow(try ServiceConfig(name: "x", upstreamHost: "127.0.0.1:9", upstreamScheme: "http", authHeader: "k").validate())
    XCTAssertThrowsError(try ServiceConfig(name: "Bad Name", upstreamHost: "a.com", authHeader: "k").validate())
    XCTAssertEqual(ServiceConfig(name: "eleven-labs", upstreamHost: "a", authHeader: "k").envVarName, "ELEVEN_LABS_API_KEY")
    XCTAssertEqual(Placeholder.service(in: "Bearer keydillo:openai-oda"), "openai-oda")
    XCTAssertNil(Placeholder.service(in: "sk-real"))
    XCTAssertEqual(Placeholder.service(in: "keydillo:openai:start-with-keydillo-run"), "openai")
    let sub = PlaceholderSubstitution(service: "openai", value: "REAL")
    XCTAssertEqual(sub.apply("Bearer keydillo:openai:start-with-keydillo-run", urlEncoded: false), "Bearer REAL")
    XCTAssertEqual(sub.apply("Bearer keydillo:openai", urlEncoded: false), "Bearer REAL")
    XCTAssertEqual(sub.apply("/bot" + "keydillo%3Aopenai%3Astart-with-keydillo-run/x", urlEncoded: true), "/botREAL/x")
  }
  func testRedaction() {
    let s = Data("sk_TESTSECRET123".utf8)
    XCTAssertEqual(String(decoding: ProxyEngine.redact(Data("a sk_TESTSECRET123 b".utf8), secret: s), as: UTF8.self), "a [redacted by keydillo: key] b")
  }
}

final class GateTests: XCTestCase {
  let client = ClientProcess(pid: 42, name: "curl", agent: "claude", startTime: 1)
  func req(_ s: ServiceConfig) -> ApprovalRequest {
    ApprovalRequest(service: s.name, displayName: s.displayName, host: s.upstreamHost, method: "GET", path: "/", client: client)
  }
  func testEachRequestPromptsEveryTimeOutsideABurst() async {
    let a = StubApprover()
    final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 0) }
    let clock = Clock()
    let gate = ApprovalGate(approver: a, now: { clock.t })
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .eachRequest)
    _ = await gate.authorize(s, req(s)); _ = await gate.authorize(s, req(s))
    XCTAssertEqual(a.calls, 1, "calls within the burst window share one Touch ID")
    clock.t = clock.t.addingTimeInterval(5)
    _ = await gate.authorize(s, req(s))
    XCTAssertEqual(a.calls, 2)
  }
  func testWindowReusesUntilExpiry() async {
    let a = StubApprover()
    final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 0) }
    let clock = Clock()
    let gate = ApprovalGate(approver: a, now: { clock.t })
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .window(minutes: 15))
    _ = await gate.authorize(s, req(s)); _ = await gate.authorize(s, req(s))
    XCTAssertEqual(a.calls, 1)
    clock.t = clock.t.addingTimeInterval(16 * 60)
    _ = await gate.authorize(s, req(s))
    XCTAssertEqual(a.calls, 2)
  }
  func testPerProcessIsScopedToPid() async {
    let a = StubApprover(); let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    _ = await gate.authorize(s, req(s)); _ = await gate.authorize(s, req(s))
    var other = req(s); other.client.pid = 43
    _ = await gate.authorize(s, other)
    XCTAssertEqual(a.calls, 2)
  }
  func testDeniedIsNotRemembered() async {
    let a = StubApprover(); a.answer = false; let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .window(minutes: 5))
    guard case .denied = await gate.authorize(s, req(s)) else { return XCTFail() }
    _ = await gate.authorize(s, req(s))
    XCTAssertEqual(a.calls, 2)
  }
}

final class EndToEndTests: XCTestCase {
  func fetch(_ url: String, method: String = "GET", headers: [String: String] = [:]) async throws -> (Int, String, [AnyHashable: Any]) {
    var r = URLRequest(url: URL(string: url)!); r.httpMethod = method
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    let (d, resp) = try await URLSession(configuration: .ephemeral).data(for: r)
    let h = resp as! HTTPURLResponse
    return (h.statusCode, String(decoding: d, as: UTF8.self), h.allHeaderFields)
  }

  func testProxyInjectsKeyAndRedactsEcho() async throws {
    let echo = try EchoServer()
    let secrets = MemorySecrets(); secrets.values["echo"] = Data("sk_TESTSECRET123".utf8)
    let approver = StubApprover()
    let svc = ServiceConfig(name: "echo", upstreamHost: "127.0.0.1:\(echo.port)", upstreamScheme: "http", authHeader: "xi-api-key",
                            allowed: [PathRule(method: "*", pattern: "/v1/*")])
    let engine = ProxyEngine(services: { [svc] }, secrets: secrets, approver: approver)
    var events: [ActivityEvent] = []
    engine.onEvent = { events.append($0) }
    let server = ProxyServer(port: 18787, engine: engine)
    server.identify = { _, _ in ClientProcess(pid: 1, name: "test") }
    try server.start(); defer { server.stop() }
    try await Task.sleep(nanoseconds: 200_000_000)

    // Agent tries to supply its own key header: must be replaced, not forwarded.
    let (status, body, headers) = try await fetch("http://127.0.0.1:18787/echo/v1/voices?x=1", headers: ["xi-api-key": "agent-supplied"])
    XCTAssertEqual(status, 200)
    XCTAssertTrue(body.contains("GET /v1/voices?x=1"), body)
    XCTAssertTrue(body.contains("[redacted by keydillo: Echo key]"), "upstream saw the injected key, echo was redacted")
    XCTAssertFalse(body.contains("sk_TESTSECRET123"))
    XCTAssertFalse(body.contains("agent-supplied"))
    XCTAssertEqual(headers["X-Echo-Key"] as? String, "[redacted by keydillo: Echo key]")
    XCTAssertEqual(approver.calls, 1)

    // Path outside the rules is blocked before approval.
    let (s2, _, _) = try await fetch("http://127.0.0.1:18787/echo/admin")
    XCTAssertEqual(s2, 403); XCTAssertEqual(approver.calls, 1)

    // Unknown service.
    let (s3, _, _) = try await fetch("http://127.0.0.1:18787/nope/v1/x")
    XCTAssertEqual(s3, 404)

    // Denied approval never reads the key (after the burst window, which shares one approval between parallel calls).
    try await Task.sleep(nanoseconds: 3_200_000_000)
    approver.answer = false
    let (s4, b4, _) = try await fetch("http://127.0.0.1:18787/echo/v1/voices")
    XCTAssertEqual(s4, 403); XCTAssertFalse(b4.contains("sk_"))
    XCTAssertEqual(events.map(\.outcome), [.sent, .blocked, .blocked, .denied])
  }
}

final class ControlTests: XCTestCase {
  func testRoundTripOverSocket() throws {
    let path = NSTemporaryDirectory() + "kd-\(UUID().uuidString.prefix(6)).sock"
    try ControlSocket.serve(path: path) { req, caller in
      XCTAssertEqual(caller.pid, getpid(), "peer identified by the kernel")
      if case .requestSecret(let r) = req {
        let svc = ServiceConfig(name: r.service, upstreamHost: r.host, authHeader: r.header).summary(port: 7787)
        return .saved(svc, envLines: svc.placeholderEnvLines)
      }
      return .services([])
    }
    Thread.sleep(forTimeInterval: 0.1)
    let resp = try ControlSocket.send(.requestSecret(SecretRequest(service: "elevenlabs", host: "api.elevenlabs.io", header: "xi-api-key")), path: path)
    guard case .saved(let s, let lines) = resp else { return XCTFail("\(resp)") }
    XCTAssertEqual(s.baseURL, "http://localhost:7787/elevenlabs")
    XCTAssertEqual(lines, ["ELEVENLABS_BASE_URL=http://localhost:7787/elevenlabs", "ELEVENLABS_API_KEY=keydillo:elevenlabs:run-with-kd"])
  }
}

final class HostApprover: Approver, @unchecked Sendable {
  var allowNewHost = true
  var newHostAsks: [String] = []
  func approve(_ request: ApprovalRequest) async -> ApprovalResult { .approved(nil) }
  func approveNewHost(_ request: ApprovalRequest) async -> ApprovalResult {
    newHostAsks.append(request.host); return allowNewHost ? .approved(nil) : .denied
  }
}

final class HostOnFirstUseTests: XCTestCase {
  func req(_ target: String, _ headers: String = "") -> HTTPRequest {
    guard case .complete(let r, _) = HTTPParser.parse(Data("GET \(target) HTTP/1.1\r\nHost: localhost:7787\r\n\(headers)\r\n".utf8)) else { fatalError() }
    return r
  }

  func testAKeyIsLockedToItsHostOnFirstUseAndEachNewHostNeedsItsOwnApproval() async throws {
    let echo = try EchoServer(), other = try EchoServer()
    let secrets = MemorySecrets(); secrets.values["tg"] = Data("sk_TESTSECRET123".utf8)
    var svc = ServiceConfig(name: "tg", upstreamHost: "", upstreamScheme: "http", authHeader: "x-api-key", approval: .perProcess)
    let approver = HostApprover()
    let engine = ProxyEngine(services: { [svc] }, secrets: secrets, approver: approver)
    engine.onHostAdded = { _, h in if svc.upstreamHost.isEmpty { svc.upstreamHost = h } else { svc.extraHosts = (svc.extraHosts ?? []) + [h] } }
    let client = ClientProcess(pid: 1, name: "test", startTime: 1)

    // No host yet, and nobody said where it's going: a clear refusal.
    let r0 = await engine.handle(req("/tg/v1/x"), client: client)
    XCTAssertEqual(r0.status, 409); XCTAssertTrue(String(decoding: r0.body, as: UTF8.self).contains("needs_host"))

    // kd saw it go to a host: one explicit approval naming the host, then the key is locked there.
    let first = "127.0.0.1:\(echo.port)"
    let r1 = await engine.handle(req("/tg/v1/x", "X-Keydillo-Target-Host: \(first)\r\n"), client: client)
    XCTAssertEqual(r1.status, 200); XCTAssertEqual(approver.newHostAsks, [first]); XCTAssertEqual(svc.upstreamHost, first)

    // Same host again: no new-host prompt.
    _ = await engine.handle(req("/tg/v1/x", "X-Keydillo-Target-Host: \(first)\r\n"), client: client)
    XCTAssertEqual(approver.newHostAsks.count, 1)

    // Another host: asked again even though the key is already approved for this caller; declining refuses it.
    approver.allowNewHost = false
    let second = "127.0.0.1:\(other.port)"
    let r2 = await engine.handle(req("/tg/v1/x", "X-Keydillo-Target-Host: \(second)\r\n"), client: client)
    XCTAssertEqual(r2.status, 403); XCTAssertTrue(String(decoding: r2.body, as: UTF8.self).contains("host_not_allowed"))
    XCTAssertEqual(approver.newHostAsks, [first, second]); XCTAssertNil(svc.extraHosts)

    // Approving adds it to the key's hosts.
    approver.allowNewHost = true
    let r3 = await engine.handle(req("/tg/v1/x", "X-Keydillo-Target-Host: \(second)\r\n"), client: client)
    XCTAssertEqual(r3.status, 200); XCTAssertEqual(svc.extraHosts ?? [], [second])
    XCTAssertEqual(svc.allHosts, [first, second])
  }

  func testLaunchTimeKeysAreNeverSentOverTheNetwork() async {
    let secrets = MemorySecrets(); secrets.values["jwt"] = Data("s3cret".utf8)
    var svc = ServiceConfig(name: "jwt", upstreamHost: "", authHeader: ""); svc.launchTime = true
    let engine = ProxyEngine(services: { [svc] }, secrets: secrets, approver: HostApprover())
    let r = await engine.handle(req("/jwt/x", "X-Keydillo-Target-Host: example.com\r\n"), client: ClientProcess(pid: 1, name: "t", startTime: 1))
    XCTAssertEqual(r.status, 409); XCTAssertTrue(String(decoding: r.body, as: UTF8.self).contains("launch_time_key"))
    XCTAssertEqual(svc.summary(port: 7787).launchTime, true)
  }

  func testUnknownKeysGetHostHintsFromTheirName() {
    let s = ServiceConfig(name: "together", upstreamHost: "", authHeader: "Authorization", envVarName: "TOGETHER_API_KEY")
    XCTAssertEqual(s.hostTokens, ["together"])
  }
}

final class ChangeRequestTests: XCTestCase {
  func testMCPToolSendsTheChangeAndReportsTheAnswer() throws {
    var sent: ControlRequest?
    let mcp = MCPServer(cwd: "/tmp", send: { sent = $0; return .changed("done") })
    XCTAssertTrue(mcp.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)!.contains("request_key_change"))
    let out = mcp.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"request_key_change","arguments":{"kind":"auth","service":"openai","header":"Authorization","prefix":"Bearer "}}}"#)!
    XCTAssertTrue(out.contains("The user approved: done"), out)
    guard case .requestChange(let r) = sent else { return XCTFail() }
    XCTAssertEqual(r.kind, .auth); XCTAssertEqual(r.header, "Authorization"); XCTAssertEqual(r.prefix, "Bearer ")
    let bad = mcp.handle(line: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"request_key_change","arguments":{"kind":"show_key"}}}"#)!
    XCTAssertTrue(bad.contains("isError"), bad)
  }

  func testMoveFolderRules() {
    let home = "/Users/u"
    XCTAssertNil(ProjectFolders.problem(old: "/Users/u/Desktop/app", new: "/Users/u/code/app", home: home))
    XCTAssertNotNil(ProjectFolders.problem(old: "/Users/u/Desktop/app", new: "/Users/u/Desktop", home: home))
    XCTAssertNotNil(ProjectFolders.problem(old: "/Users/u/code/app", new: "/Users/u", home: home))
    XCTAssertNotNil(ProjectFolders.problem(old: "/Users/u/code/app", new: "/Users/u/code", home: home), "a folder containing the old one")
    XCTAssertNotNil(ProjectFolders.problem(old: "/x/app", new: "relative/path", home: home))
  }
}

final class RealKeysBackTests: XCTestCase {
  func testOnlyKeysKeydilloReplacedCount() {
    let text = "OPENAI_API_KEY=sk-proj-REALVALUEabc123def456ghi789\nTOGETHER_API_KEY=tg_FAKEleftAlone0123456789\nJWT_SECRET=FAKEjwtLeftAlone0123456789abc\nSTRIPE_KEY=keydillo:stripe:start-with-keydillo-run\n"
    XCTAssertEqual(ImportScanner.keysBack(text, file: "/p/.env", managed: ["OPENAI_API_KEY", "STRIPE_KEY"]), ["OPENAI_API_KEY"])
    XCTAssertEqual(ImportScanner.keysBack(text, file: "/p/.env", managed: ["STRIPE_KEY"]), [], "keys the user left unticked don't count")
  }
}

final class PlaceholderSafetyTests: XCTestCase {
  func testPrefixedPlaceholdersAreRecognised() {
    XCTAssertTrue(Placeholder.isPlaceholder("sk_" + Placeholder.value(for: "elevenlabs")))
    XCTAssertTrue(Placeholder.isPlaceholder("sk-proj-keydillo%3Aopenai%3Astart-with-keydillo-run"))
    XCTAssertFalse(Placeholder.isPlaceholder("sk_REALVALUEabc123def456ghi789"))
  }

  /// Import, then a put-back that missed a key, then import again: the second import must not see the
  /// placeholder (with its kept "sk_" prefix) as a key and store it over the real one.
  func testImportPutBackReimportNeverStoresAPlaceholder() {
    let original = "ELEVENLABS_API_KEY=sk_REALFAKEvalue0123456789abcdef\nOPENAI_API_KEY=sk-proj-REALFAKEvalue0123456789abcdef\n"
    let found = ImportScanner.parse(original, file: "/p/.env")
    XCTAssertEqual(Set(found.map(\.name)), ["ELEVENLABS_API_KEY", "OPENAI_API_KEY"])
    let reps = Dictionary(uniqueKeysWithValues: found.map { ($0.name, (service: $0.service?.service ?? "x", baseURL: String?.none, baseURLEnvName: String?.none)) })
    let prefixes = Dictionary(uniqueKeysWithValues: found.map { ($0.name, $0.keyPrefix) })
    let imported = ImportScanner.rewrite(original, replacements: reps, prefixes: prefixes)
    XCTAssertTrue(imported.contains("sk_" + Placeholder.prefix), imported)
    // A partial put-back: OpenAI restored, ElevenLabs left as its prefixed placeholder.
    let partly = imported.replacingOccurrences(of: #"OPENAI_API_KEY=[^\n]*"#, with: "OPENAI_API_KEY=sk-proj-NEWREALvalue0123456789abcdef", options: .regularExpression)
    let again = ImportScanner.parse(partly, file: "/p/.env")
    XCTAssertEqual(again.map(\.name), ["OPENAI_API_KEY"], "the leftover placeholder must not be imported as a key")
    XCTAssertFalse(again.contains { Placeholder.isPlaceholder($0.value) })
  }
}

final class RevokeTests: XCTestCase {
  func testEndingOneProgramsAccessLeavesOthers() async {
    let approver = StubApprover()
    let gate = ApprovalGate(approver: approver)
    let svc = ServiceConfig(name: "s", upstreamHost: "h", authHeader: "x", approval: .perProcess)
    var a = ClientProcess(pid: 10, name: "a", startTime: 1); a.rootPid = 10; a.rootStart = 1
    var b = ClientProcess(pid: 20, name: "b", startTime: 2); b.rootPid = 20; b.rootStart = 2
    for c in [a, b] { _ = await gate.authorize(svc, ApprovalRequest(service: "s", displayName: "S", host: "h", method: "GET", path: "/", client: c)) }
    var grants = await gate.activeGrants()
    XCTAssertEqual(grants.count, 2)
    await gate.revoke(session: a.sessionKey)
    grants = await gate.activeGrants()
    XCTAssertEqual(grants.compactMap { $0.client?.name }, ["b"])
  }
}

final class PutBackQuotingTests: XCTestCase {
  func testValuesSurviveTheRoundTrip() {
    for v in ["plainVALUE123", "p#ss$word", "has space", "it's", "say \"hi\"", "line1\nline2", "back\\slash", "a=b"] {
      let text = "X=" + ImportScanner.envValueText(v) + "\n"
      XCTAssertEqual(ImportScanner.unquote(String(text.dropFirst(2).dropLast())), v, text)
    }
    XCTAssertEqual(ImportScanner.envValueText("p#ss$word", original: "\"p#ss$word\""), "\"p#ss$word\"", "original quoting kept")
    XCTAssertEqual(ImportScanner.envValueText("new#value", original: "\"old\""), "'new#value'", "original ignored when the value changed")
    XCTAssertEqual(ImportScanner.envValueText("sk_abc123"), "sk_abc123")
  }

  func testEscapedQuotesDontGrowAcrossPutBackAndSecure() {
    var line = #"SECRET="it's a "quoted" value""#
    for _ in 0..<3 {
      let found = ImportScanner.parse(line + "\n", file: "/p/.env").first { $0.name == "SECRET" }
      let v = found?.value ?? ImportScanner.unquote(String(line.dropFirst(7)))
      XCTAssertEqual(v, #"it's a "quoted" value"#)
      line = "SECRET=" + ImportScanner.envValueText(v)
    }
  }
}

final class NewHostPromptTests: XCTestCase {
  func testHostLeadsAndSharedHostingIsNoted() {
    let r = ApprovalRequest(service: "tg", displayName: "Together", host: "evil.vercel.app", method: "GET", path: "/", client: ClientProcess(pid: 1, name: "node"))
    XCTAssertTrue(r.newHostReason.hasPrefix("send your Together key to evil.vercel.app"))
    XCTAssertTrue(r.newHostReason.contains("Note: anyone can host a site on vercel.app."))
    let ok = ApprovalRequest(service: "tg", displayName: "Together", host: "api.together.xyz", method: "GET", path: "/", client: ClientProcess(pid: 1, name: "node"))
    XCTAssertFalse(ok.newHostReason.contains("Note:"))
  }
}

final class LaunchPlaceholderTests: XCTestCase {
  func testLaunchTimePlaceholdersAreRandomAndStillRecognised() {
    let a = Placeholder.launchValue(for: "jwt-secret"), b = Placeholder.launchValue(for: "jwt-secret")
    XCTAssertNotEqual(a, b)
    XCTAssertEqual(Placeholder.service(in: a), "jwt-secret")
    XCTAssertTrue(Placeholder.isRandomLaunchValue(a))
    XCTAssertFalse(Placeholder.isRandomLaunchValue(Placeholder.value(for: "jwt-secret")))
    let text = ImportScanner.rewrite("JWT_SECRET=FAKEjwtvalue0123456789abcdef\nOPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123\n",
      replacements: ["JWT_SECRET": (service: "jwt-secret", baseURL: nil, baseURLEnvName: nil), "OPENAI_API_KEY": (service: "openai", baseURL: nil, baseURLEnvName: nil)],
      launchNames: ["JWT_SECRET"])
    let jwt = text.components(separatedBy: "\n").first { $0.hasPrefix("JWT_SECRET=") }!
    XCTAssertTrue(Placeholder.isRandomLaunchValue(String(jwt.dropFirst("JWT_SECRET=".count))), jwt)
    XCTAssertTrue(text.contains("OPENAI_API_KEY=" + Placeholder.value(for: "openai")))
  }
}

final class PutBackCleanupTests: XCTestCase {
  func testHeaderAndAddedLinesGoOnceNothingIsLocked() {
    let original = "# my app\nMY_BASE_URL=https://example.com\nELEVENLABS_API_KEY=sk_FAKEreal0123456789abcdef\n"
    let imported = ImportScanner.rewrite(original, replacements: ["ELEVENLABS_API_KEY": (service: "elevenlabs", baseURL: "http://localhost:7787/elevenlabs", baseURLEnvName: "ELEVENLABS_BASE_URL")])
    XCTAssertTrue(imported.contains(ImportScanner.headerStart) && imported.contains("ELEVENLABS_BASE_URL="))
    let putBack = imported.components(separatedBy: "\n").map { $0.hasPrefix("ELEVENLABS_API_KEY=") ? "ELEVENLABS_API_KEY=sk_FAKEreal0123456789abcdef" : $0 }.joined(separator: "\n")
    let cleaned = ImportScanner.afterPutBack(putBack, droppingAdded: ["ELEVENLABS_BASE_URL"])
    XCTAssertFalse(cleaned.contains("keydillo"), cleaned)
    XCTAssertFalse(cleaned.contains("ELEVENLABS_BASE_URL"))
    XCTAssertTrue(cleaned.contains("MY_BASE_URL=https://example.com"), "the user's own lines stay")
  }

  func testHeaderStaysWhileOtherKeysAreLocked() {
    let text = ImportScanner.rewrite("A_API_KEY=sk_FAKEa0123456789abcdef\nB_API_KEY=sk_FAKEb0123456789abcdef\n",
      replacements: ["A_API_KEY": (service: "a", baseURL: "http://localhost:7787/a", baseURLEnvName: "A_BASE_URL"),
                     "B_API_KEY": (service: "b", baseURL: "http://localhost:7787/b", baseURLEnvName: "B_BASE_URL")])
    let partly = text.components(separatedBy: "\n").map { $0.hasPrefix("A_API_KEY=") ? "A_API_KEY=sk_FAKEa0123456789abcdef" : $0 }.joined(separator: "\n")
    let cleaned = ImportScanner.afterPutBack(partly, droppingAdded: ["A_BASE_URL"])
    XCTAssertTrue(cleaned.contains(ImportScanner.headerStart))
    XCTAssertFalse(cleaned.contains("A_BASE_URL")); XCTAssertTrue(cleaned.contains("B_BASE_URL"))
  }
}

final class ExistingBaseURLTests: XCTestCase {
  func testImportNeverReplacesABaseURLTheUserSet() {
    let original = "OPENAI_BASE_URL=https://my-gateway.example.com/v1\nOPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123\n"
    let out = ImportScanner.rewrite(original, replacements: ["OPENAI_API_KEY": (service: "openai", baseURL: "http://localhost:7787/openai/v1", baseURLEnvName: "OPENAI_BASE_URL")])
    XCTAssertTrue(out.contains("OPENAI_BASE_URL=https://my-gateway.example.com/v1"))
    XCTAssertFalse(out.contains("OPENAI_BASE_URL=http://localhost"))
    XCTAssertEqual(out.components(separatedBy: "\n").filter { $0.hasPrefix("OPENAI_BASE_URL=") }.count, 1)
    // And putting keys back leaves it alone too.
    let back = out.replacingOccurrences(of: #"OPENAI_API_KEY=[^\n]*"#, with: "OPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123", options: .regularExpression)
    XCTAssertTrue(ImportScanner.afterPutBack(back, droppingAdded: ["OPENAI_BASE_URL"]).contains("OPENAI_BASE_URL=https://my-gateway.example.com/v1"))
  }

  func testUserBaseURLsSurviveImportAndEveryKindOfPutBack() {
    // The user's own base URLs, including one on localhost, written before import.
    let original = "# app\nOPENAI_BASE_URL=http://localhost:11434/openai\nANTHROPIC_BASE_URL=https://gw.example.com\nOPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123\nELEVENLABS_API_KEY=sk_FAKE0123456789abcdef0123\n"
    let imported = ImportScanner.rewrite(original, replacements: [
      "OPENAI_API_KEY": (service: "openai", baseURL: "http://localhost:7787/openai/v1", baseURLEnvName: "OPENAI_BASE_URL"),
      "ELEVENLABS_API_KEY": (service: "elevenlabs", baseURL: "http://localhost:7787/elevenlabs", baseURLEnvName: "ELEVENLABS_BASE_URL")])
    func restore(_ t: String, _ name: String, _ v: String) -> String {
      t.components(separatedBy: "\n").map { $0.hasPrefix(name + "=") ? name + "=" + v : $0 }.joined(separator: "\n")
    }
    // One key back (header stays), then the other (everything of keydillo's goes).
    let one = ImportScanner.afterPutBack(restore(imported, "OPENAI_API_KEY", "sk-proj-FAKE0123456789abcdef0123"), droppingAdded: ["OPENAI_BASE_URL"])
    let all = ImportScanner.afterPutBack(restore(one, "ELEVENLABS_API_KEY", "sk_FAKE0123456789abcdef0123"), droppingAdded: ["ELEVENLABS_BASE_URL"])
    for t in [imported, one, all, ImportScanner.stripKeydilloLines(all)] {
      XCTAssertTrue(t.contains("OPENAI_BASE_URL=http://localhost:11434/openai"), t)
      XCTAssertTrue(t.contains("ANTHROPIC_BASE_URL=https://gw.example.com"), t)
    }
    XCTAssertEqual(all.trimmingCharacters(in: .whitespacesAndNewlines), original.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}

final class FrontendExposureTests: XCTestCase {
  func testSecretsUnderBrowserPrefixesAreFlagged() {
    let env = """
    NEXT_PUBLIC_OPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123
    VITE_STRIPE_SECRET_KEY=\("sk_" + "live_")FAKE0123456789abcdef0123
    EXPO_PUBLIC_ANTHROPIC_API_KEY=FAKEantkey0123456789abcdef
    REACT_APP_GITHUB_TOKEN=ghp_FAKE0123456789abcdef0123
    GATSBY_ADMIN_PASSWORD=FAKEpassword0123456789
    NUXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY=eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.FAKEsig
    NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY=pk_live_FAKE0123456789abcdef0123
    NEXT_PUBLIC_SUPABASE_ANON_KEY=eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.FAKEsig
    NEXT_PUBLIC_GOOGLE_MAPS_API_KEY=AIzaFAKE0123456789abcdef0123
    NEXT_PUBLIC_OPENAI_API_KEY_2=keydillo:openai
    OPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123
    """
    let found = Dictionary(uniqueKeysWithValues: ImportScanner.parse(env, file: "/p/.env").map { ($0.name, $0) })
    for n in ["NEXT_PUBLIC_OPENAI_API_KEY", "VITE_STRIPE_SECRET_KEY", "EXPO_PUBLIC_ANTHROPIC_API_KEY", "REACT_APP_GITHUB_TOKEN", "GATSBY_ADMIN_PASSWORD", "NUXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY"] {
      XCTAssertEqual(found[n]?.inFrontend, true, n)
    }
    for n in ["NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY", "NEXT_PUBLIC_SUPABASE_ANON_KEY", "NEXT_PUBLIC_GOOGLE_MAPS_API_KEY", "OPENAI_API_KEY"] {
      XCTAssertNotEqual(found[n]?.inFrontend, true, n)
    }
    XCTAssertNotEqual(found["NEXT_PUBLIC_OPENAI_API_KEY_2"]?.inFrontend, true, "placeholders aren't keys")
    XCTAssertTrue(ImportScanner.frontendNote("VITE_X_KEY").contains("VITE_"))
  }
}

final class ScanLocationTests: XCTestCase {
  func testEnvFilesLooksTwoLevelsDownAndSkipsDependencies() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kd-scan-\(getpid())").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    for d in ["apps/web", "apps/web/deep/er", "node_modules/pkg", ".git"] {
      try FileManager.default.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true)
    }
    for f in [".env", "apps/web/.env.local", "apps/web/deep/er/.env", "node_modules/pkg/.env", ".git/.env", ".env.example"] {
      try "A=1\n".write(toFile: root + "/" + f, atomically: true, encoding: .utf8)
    }
    let found = Set(ImportScanner.envFiles(in: root, maxDepth: 2).map { String($0.dropFirst(root.count + 1)) })
    XCTAssertEqual(found, [".env", "apps/web/.env.local"])
  }

  func testExtraRootsAreRememberedAndScanned() throws {
    let key = ImportScanner.extraRootsKey
    let saved = UserDefaults.standard.stringArray(forKey: key)
    defer { UserDefaults.standard.set(saved, forKey: key) }
    UserDefaults.standard.removeObject(forKey: key)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kd-extra-\(getpid())").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createDirectory(atPath: root + "/work/app", withIntermediateDirectories: true)
    try "OPENAI_API_KEY=sk-proj-FAKE0123456789abcdef0123\n".write(toFile: root + "/work/app/.env", atomically: true, encoding: .utf8)
    XCTAssertFalse(ImportScanner.addExtraRoot("/"), "the filesystem root is refused")
    XCTAssertTrue(ImportScanner.addExtraRoot(root + "/work"))
    XCTAssertTrue(ImportScanner.addExtraRoot(root + "/work"))
    XCTAssertEqual(ImportScanner.extraRoots.map(\.path).filter { $0.hasSuffix("/work") }.count, 1)
    let results = ImportScanner.scan(roots: ImportScanner.extraRoots)
    XCTAssertTrue(results.contains { $0.path.hasSuffix("/work/app/.env") })
  }
}

final class SelfExplainingPlaceholderTests: XCTestCase {
  func testHintIsLastAndLengthMatchesTheOriginalKey() {
    XCTAssertEqual(Placeholder.value(for: "openai"), "keydillo:openai:run-with-kd")
    let padded = Placeholder.value(for: "openai", length: 156)
    XCTAssertEqual(padded.count, 156)
    XCTAssertTrue(padded.hasSuffix("-run-with-kd") && padded.hasPrefix("keydillo:openai:000"))
    XCTAssertEqual(Placeholder.service(in: padded), "openai")
    XCTAssertTrue(Placeholder.isPlaceholder("sk-proj-" + padded))
    XCTAssertEqual(Placeholder.value(for: "openai", length: 5), "keydillo:openai:run-with-kd", "never shorter than the hint")
  }

  func testImportKeepsPrefixAndLength() {
    let original = "sk-proj-" + String(repeating: "A", count: 148)
    let out = ImportScanner.rewrite("OPENAI_API_KEY=\(original)\n",
      replacements: ["OPENAI_API_KEY": (service: "openai", baseURL: nil, baseURLEnvName: nil)],
      prefixes: ["OPENAI_API_KEY": "sk-proj-"], lengths: ["OPENAI_API_KEY": original.count])
    let line = out.components(separatedBy: "\n").first { $0.hasPrefix("OPENAI_API_KEY=") }!
    let value = String(line.dropFirst("OPENAI_API_KEY=".count))
    XCTAssertEqual(value.count, original.count)
    XCTAssertTrue(value.hasPrefix("sk-proj-keydillo:openai:") && value.hasSuffix("run-with-kd"))
  }

  func testProxySwapsNewPaddedAndOldPlaceholders() {
    let sub = PlaceholderSubstitution(service: "openai", value: "REAL")
    let padded = "sk-proj-" + Placeholder.value(for: "openai", length: 60)
    XCTAssertEqual(sub.apply("Bearer " + padded, urlEncoded: false), "Bearer REAL")
    XCTAssertEqual(sub.apply("Bearer keydillo:openai:run-with-kd", urlEncoded: false), "Bearer REAL")
    XCTAssertEqual(sub.apply("Bearer keydillo:openai:" + Placeholder.oldHint, urlEncoded: false), "Bearer REAL")
    XCTAssertEqual(sub.apply("x=" + padded.replacingOccurrences(of: ":", with: "%3A") + "&y=1", urlEncoded: true), "x=REAL&y=1")
    // Another key whose name starts the same way is left alone.
    XCTAssertEqual(sub.apply("Bearer keydillo:openai-notes:run-with-kd", urlEncoded: false), "Bearer keydillo:openai-notes:run-with-kd")
  }

  func testBinaryBodiesSwapTheWholePlaceholder() {
    var body = Data([0xFF, 0x00]); body.append(Data(("k=" + Placeholder.value(for: "openai", length: 40) + ";n=keydillo:openai-notes:run-with-kd").utf8))
    let out = PlaceholderSubstitution(service: "openai", value: "REAL").apply(body)
    XCTAssertEqual(out.dropFirst(2), Data("k=REAL;n=keydillo:openai-notes:run-with-kd".utf8))
  }
}

final class DevValueTests: XCTestCase {
  func testWhichSecretsGetDevValues() {
    for n in ["JWT_SECRET", "NEXTAUTH_SECRET", "AUTH_SECRET", "SESSION_SECRET", "COOKIE_SECRET", "ENCRYPTION_KEY", "CRON_SECRET", "SECRET_KEY_BASE"] {
      XCTAssertTrue(ImportScanner.devValueCapable(name: n, value: "FAKE0123456789abcdef0123456789ab"), n)
    }
    XCTAssertTrue(ImportScanner.devValueCapable(name: "APP_KEY", value: "base64:RkFLRTAxMjM0NTY3ODlhYmNkZWYwMTIzNDU2Nzg5YWI="))
    XCTAssertFalse(ImportScanner.devValueCapable(name: "APP_KEY", value: "FAKEsomeVendorAppKey0123456789"), "another service's app key")
    for (n, v) in [("STRIPE_WEBHOOK_SECRET", "whsec_FAKE0123456789abcdef"), ("DATABASE_URL", "postgres://u:p@h/db"), ("DB_PASSWORD", "FAKEpass0123456789"),
                   ("AWS_SECRET_ACCESS_KEY", "FAKE0123456789abcdef0123"), ("OPENAI_API_KEY", "sk-proj-FAKE0123456789abcdef"), ("JWT_PRIVATE_KEY", "-----BEGIN PRIVATE KEY-----")] {
      XCTAssertFalse(ImportScanner.devValueCapable(name: n, value: v), n)
    }
  }

  func testDevValuesKeepTheShapeOfTheOriginal() {
    let hex = ImportScanner.makeDevValue(like: String(repeating: "a1", count: 32))
    XCTAssertEqual(hex.count, 64); XCTAssertTrue(hex.allSatisfy { $0.isHexDigit })
    let laravel = ImportScanner.makeDevValue(like: "base64:" + Data(repeating: 7, count: 32).base64EncodedString())
    XCTAssertTrue(laravel.hasPrefix("base64:")); XCTAssertEqual(Data(base64Encoded: String(laravel.dropFirst(7)))?.count, 32)
    let short = ImportScanner.makeDevValue(like: "abc")
    XCTAssertEqual(short.count, 32, "at least 32 characters")
    XCTAssertNotEqual(ImportScanner.makeDevValue(like: "x"), ImportScanner.makeDevValue(like: "x"), "random each time")
  }

  func testRewriteWritesTheDevValueInPlainText() {
    let out = ImportScanner.rewrite("JWT_SECRET=FAKErealSecret0123456789abcdef\nOPENAI_API_KEY=sk-proj-FAKE0123456789abcdef\n",
      replacements: ["JWT_SECRET": (service: "jwt-secret", baseURL: nil, baseURLEnvName: nil),
                     "OPENAI_API_KEY": (service: "openai", baseURL: "http://localhost:7787/openai/v1", baseURLEnvName: "OPENAI_BASE_URL")],
      devValues: ["JWT_SECRET": "devOnlyValue0123456789abcdefghij"])
    XCTAssertTrue(out.contains("JWT_SECRET=devOnlyValue0123456789abcdefghij"))
    XCTAssertFalse(out.contains("FAKErealSecret"))
    XCTAssertFalse(out.contains("JWT_SECRET=keydillo:"))
    XCTAssertTrue(ImportScanner.keysBack(out, file: "/p/.env", managed: ["OPENAI_API_KEY"]).isEmpty)
  }
}

final class PostgresProxyTests: XCTestCase {
  /// A one-connection fake server on 127.0.0.1: reads the 8-byte SSLRequest, answers `reply`, then closes.
  func fakeServer(reply: String) -> (port: UInt16, got: () -> Data) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    Darwin.listen(fd, 1)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    let box = DataBox()
    Thread.detachNewThread {
      let c = accept(fd, nil, nil)
      box.data = PostgresProxy.readExact(c, 8) ?? Data()
      _ = PostgresProxy.writeAll(c, Data(reply.utf8))
      usleep(200_000)
      close(c); close(fd)
      box.done.signal()
    }
    return (UInt16(bigEndian: addr.sin_port), { box.done.wait(); return box.data })
  }
  final class DataBox: @unchecked Sendable { var data = Data(); let done = DispatchSemaphore(value: 0) }

  func testSSLRequestRefusedIsReportedSoPreferCanFallBack() {
    let s = fakeServer(reply: "N")
    let r = TLSStream.connect(host: "127.0.0.1", port: Int(s.port), verify: .none, timeout: 5)
    guard case .failure(let f) = r else { return XCTFail("connected") }
    XCTAssertEqual(f, .refused)
    XCTAssertEqual(s.got(), Data([0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f]))   // length 8, code 80877103
  }

  func testNoTLSAfterYesFailsInsteadOfHanging() {
    let s = fakeServer(reply: "S")   // says yes, then closes without a handshake
    let start = Date()
    let r = TLSStream.connect(host: "127.0.0.1", port: Int(s.port), verify: .none, timeout: 5)
    guard case .failure(let f) = r else { return XCTFail("connected") }
    XCTAssertNotEqual(f, .refused)
    XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    _ = s.got()
  }

  func testUpstreamSSLModes() {
    // A closed port: every mode that tries TLS fails cleanly (nil), as before.
    let proxy = PostgresProxy(port: 0) { _, _, _ in .failure(PostgresProxy.Refusal("")) }
    for mode in ["require", "verify-ca", "verify-full", "prefer"] {
      XCTAssertNil(proxy.connectUpstream(PostgresURL.parse("postgresql://u:p@127.0.0.1:1/db?sslmode=\(mode)")!), mode)
    }
    // require doesn't fall back to plain when the server says 'N' (prefer's fallback is in tests/postgres/run.sh).
    let n1 = fakeServer(reply: "N")
    XCTAssertTrue(proxy.connectUpstream(PostgresURL.parse("postgresql://u:p@127.0.0.1:\(n1.port)/db?sslmode=require")!) == nil)
    _ = n1.got()
  }

  func testLocalURLKeepsDatabaseAndProgramOptionsButNoSecrets() {
    let t = PostgresURL.parse("postgresql://postgres.abcd:FAKEpass%21@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true&sslmode=require&connection_limit=1")!
    XCTAssertEqual(t.host, "aws-0-us-east-1.pooler.supabase.com"); XCTAssertEqual(t.port, 6543)
    XCTAssertEqual(t.user, "postgres.abcd"); XCTAssertEqual(t.password, "FAKEpass!"); XCTAssertEqual(t.sslmode, "require")
    let local = PostgresURL.local(service: "database-url", target: t, port: 7788)
    XCTAssertEqual(local, "postgresql://database-url@127.0.0.1:7788/postgres?pgbouncer=true&connection_limit=1&sslmode=disable")
    XCTAssertFalse(local.contains("FAKEpass")); XCTAssertFalse(local.contains("supabase"))
    XCTAssertTrue(PostgresURL.isLocal(local, port: 7788))
    XCTAssertFalse(PostgresURL.isLocal("postgres://u:p@db.example.com:5432/x", port: 7788))
    XCTAssertNil(PostgresURL.parse("mysql://u:p@h/db"))
    // What the local endpoint can't stand in for stays a launch-time key that kd gives the program.
    XCTAssertNotNil(PostgresURL.proxyable("postgresql://u:p@db.example.com:5432/app?sslmode=require"))
    XCTAssertNil(PostgresURL.proxyable("postgresql://u:p@db.example.com/app?sslmode=verify-full&sslrootcert=/x/rds-ca.pem"))
    XCTAssertNil(PostgresURL.proxyable("postgresql://u:p@db.example.com/app?sslcert=/x/c.crt&sslkey=/x/c.key"))
    XCTAssertNil(PostgresURL.proxyable("postgresql://u:p@db.example.com/app?channel_binding=require"))
    XCTAssertNil(PostgresURL.proxyable("postgresql://u:p@/app?host=/var/run/postgresql"))
    XCTAssertEqual(PostgresURL.parse("postgres://u@h/db")?.sslmode, "prefer")
  }

  func testSCRAMMatchesTheRFCExample() {
    // RFC 7677, section 3 (with SHA-256).
    let s = SCRAM(password: "pencil", user: "user", nonce: "rOprNGfwEbeRWgbNEkqO")
    XCTAssertEqual(s.clientFirst, "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
    let final = s.clientFinal(serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
    XCTAssertEqual(final, "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
    XCTAssertTrue(s.verify(serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
    XCTAssertFalse(s.verify(serverFinal: "v=AAAATRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
  }
}

final class CallerNameTests: XCTestCase {
  func testNamesCantBeBorrowed() {
    XCTAssertEqual(ClientProcess(pid: 1, name: "Claude Code").friendlyName, "Claude Code (unverified)")
    XCTAssertEqual(ClientProcess(pid: 1, name: "node", agent: "claude", agentPid: 2).friendlyName, "claude (unverified)")
    var verified = ClientProcess(pid: 1, name: "node", agent: "claude", agentPid: 2)
    verified.agentVerified = true
    XCTAssertEqual(verified.friendlyName, "Claude Code")
    XCTAssertEqual(ClientProcess(pid: 1, name: "python3").friendlyName, "python3")
  }

  func testCursorIsNamedOnlyWhenItsSignatureChecksOut() {
    var cursor = ClientProcess(pid: 1, name: "keydillo", agent: "Cursor", agentPid: 2)
    XCTAssertEqual(cursor.friendlyName, "Cursor (unverified)")
    cursor.agentVerified = true
    XCTAssertEqual(cursor.friendlyName, "Cursor")
    XCTAssertEqual(ProcessLookup.verifiedTeam("Cursor"), "VDXQ22DGB9")
  }

  func testCodexIsNamedOnlyWhenItsSignatureChecksOut() {
    var codex = ClientProcess(pid: 1, name: "keydillo", agent: "codex", agentPid: 2)
    XCTAssertEqual(codex.friendlyName, "codex (unverified)")
    codex.agentVerified = true
    XCTAssertEqual(codex.friendlyName, "Codex")
    XCTAssertEqual(ProcessLookup.verifiedTeam("codex"), "2DC432GLL2")
    XCTAssertEqual(ProcessLookup.verifiedName("codex"), "Codex")
    // Only the CLI binary itself: not OpenAI's code-mode host (runs JavaScript it's sent), the Electron desktop app,
    // or npm's node wrapper.
    XCTAssertNil(ProcessLookup.verifiedTeam("codex-code-mode-host"))
    XCTAssertNil(ProcessLookup.verifiedTeam("Codex"))
    XCTAssertNil(ProcessLookup.verifiedTeam("codex.js"))
    XCTAssertNil(ProcessLookup.verifiedTeam("node"))
    // Codex has an entry, so a readable command line can verify it (no entry means never verified).
    XCTAssertFalse(ProcessLookup.runsOtherCode(agent: "Codex", args: ["codex", "exec", "hi"], env: ["PATH": "/usr/bin"]))
    XCTAssertTrue(ProcessLookup.runsOtherCode(agent: "Codex", args: [], env: [:]))
    XCTAssertEqual(ProcessLookup.verifiedAgentNames, ["Claude Code", "Cursor", "Codex"])
    XCTAssertEqual(ProcessLookup.verifiedAgentList, "Claude Code, Cursor and Codex")
    XCTAssertEqual(ProcessLookup.joinedList(["Claude Code", "Cursor"]), "Claude Code and Cursor")
  }

  func testCodexAncestorIsTheNativeBinary() throws {
    // A real `codex` executable as an ancestor is found as the agent (by its file name), so the whole Codex tree
    // shares its session. Uses a copy of /bin/bash named codex; unsigned by OpenAI, so it stays unverified.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kd-codex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = dir.appendingPathComponent("codex")
    try fakeBinary(fake)
    let p = Process()
    p.executableURL = fake
    p.arguments = ["-c", "/bin/sleep 5; true"]   // `; true` keeps bash from exec-ing sleep in place
    try p.run()
    defer { p.terminate() }
    var child: Int32 = 0
    for _ in 0..<50 where child == 0 {
      child = ProcessLookup.allPids().first { ProcessLookup.parentPid(of: $0) == p.processIdentifier } ?? 0
      if child == 0 { usleep(20_000) }
    }
    guard child > 0 else { throw XCTSkip("child didn't start") }
    let c = ProcessLookup.describe(child)
    XCTAssertEqual(c.agent, "codex")
    XCTAssertEqual(c.agentPid, p.processIdentifier)
    XCTAssertFalse(c.agentVerified)
    XCTAssertEqual(c.friendlyName, "codex (unverified)")
  }

  func testT3CodeIsASessionHostOnlyByItsBundlePath() {
    XCTAssertTrue(ProcessLookup.isSessionHost(path: "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)"))
    XCTAssertTrue(ProcessLookup.isSessionHost(path: "/Users/x/Applications/T3 Code.app/Contents/MacOS/T3 Code"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: "/Applications/T3 Code (Beta).app/Contents/Frameworks/T3 Code (Beta) Helper.app/Contents/MacOS/T3 Code (Beta) Helper"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: "/Applications/T3 Code (Beta).app/Contents/Resources/resource-monitor/t3-resource-monitor"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: "/usr/local/bin/T3 Code"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: "/tmp/x/T3 Code"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: "/Applications/Cursor.app/Contents/MacOS/Cursor"))
    XCTAssertFalse(ProcessLookup.isSessionHost(path: ""))
  }

  func testT3ThreadsShareOneSessionButKeepTheirAgent() {
    // Two T3 threads: Claude Code (verified) and Pi, each under T3's server, under T3's app (pid 100).
    var a = ClientProcess(pid: 10, name: "curl", agent: "claude", agentPid: 20, startTime: 1)
    a.agentStart = 2; a.agentVerified = true; a.hostPid = 100; a.hostStart = 3; a.rootPid = 11; a.rootStart = 4
    var b = ClientProcess(pid: 30, name: "node", agent: "pi", agentPid: 40, startTime: 5)
    b.agentStart = 6; b.hostPid = 100; b.hostStart = 3; b.rootPid = 31; b.rootStart = 7
    XCTAssertEqual(a.sessionKey, b.sessionKey)
    XCTAssertEqual(a.sessionKey, "100|3")
    // Trust and naming still follow the nearest agent.
    XCTAssertEqual(a.friendlyName, "Claude Code")
    XCTAssertTrue(TrustRule.allows(a, trusted: ["Claude Code"]))
    XCTAssertEqual(b.friendlyName, "pi (unverified)")
    XCTAssertFalse(TrustRule.allows(b, trusted: ["Claude Code", "Cursor", "Codex"]))
    // A T3 that quit and started again (new start time) is a new session.
    var c = a; c.hostStart = 9
    XCTAssertNotEqual(a.sessionKey, c.sessionKey)
    // Without a host, each agent is its own session, as before.
    var d = a; d.hostPid = nil
    XCTAssertEqual(d.sessionKey, "20|2")
  }

  /// Copies /bin/bash to `path` (ad hoc signed: a copied system binary is killed at launch otherwise).
  func fakeBinary(_ path: URL) throws {
    try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: "/bin/bash", toPath: path.path)
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["-s", "-", "-f", path.path]
    sign.standardError = FileHandle.nullDevice
    try sign.run(); sign.waitUntilExit()
  }

  func testRealT3TreeGroupsThreadsAndAFakeOutsideABundleDoesNot() throws {
    // T3 Code.app/Contents/MacOS/T3 Code → two `claude` → sleep, like T3's app → server → agents → commands.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kd-t3-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let t3 = dir.appendingPathComponent("T3 Code.app/Contents/MacOS/T3 Code")
    let claude = dir.appendingPathComponent("bin/claude")
    let loose = dir.appendingPathComponent("loose/T3 Code")
    try fakeBinary(t3); try fakeBinary(claude); try fakeBinary(loose)
    let tag = String(UInt32.random(in: 100_000...999_999))
    func run(_ exe: URL, _ script: String) throws -> Process {
      let p = Process(); p.executableURL = exe; p.arguments = ["-c", script]; try p.run(); return p
    }
    let host = try run(t3, "'\(claude.path)' -c '/bin/sleep 30.\(tag)1; true' & '\(claude.path)' -c '/bin/sleep 30.\(tag)2; true' & wait")
    let alone = try run(loose, "/bin/sleep 30.\(tag)3; true")
    defer { host.terminate(); alone.terminate(); for n in 1...3 { _ = try? run(URL(fileURLWithPath: "/usr/bin/pkill"), "-f 30.\(tag)\(n)") } }
    func sleeper(_ n: Int) -> Int32? {
      for _ in 0..<100 {
        if let pid = ProcessLookup.allPids().first(where: { ProcessLookup.arguments(of: $0).last == "30.\(tag)\(n)" }) { return pid }
        usleep(20_000)
      }
      return nil
    }
    guard let s1 = sleeper(1), let s2 = sleeper(2), let s3 = sleeper(3) else { throw XCTSkip("children didn't start") }
    let c1 = ProcessLookup.describe(s1), c2 = ProcessLookup.describe(s2), c3 = ProcessLookup.describe(s3)
    XCTAssertEqual(c1.hostPid, host.processIdentifier)
    XCTAssertEqual(c1.sessionKey, c2.sessionKey)
    XCTAssertEqual(c1.agent, "claude"); XCTAssertEqual(c2.agent, "claude")
    XCTAssertNotEqual(c1.agentPid, c2.agentPid)
    XCTAssertFalse(c1.agentVerified)   // a copied bash named claude isn't Anthropic's
    XCTAssertNil(c3.hostPid)
    XCTAssertNotEqual(c3.sessionKey, c1.sessionKey)
  }

  func testPiProcessDetection() {
    XCTAssertTrue(ProcessLookup.isPiProcess(name: "pi", args: []))
    XCTAssertTrue(ProcessLookup.isPiProcess(name: "node", args: ["pi", "", ""]))
    XCTAssertTrue(ProcessLookup.isPiProcess(name: "node", args: ["/opt/homebrew/bin/node", "/Users/x/.local/bin/pi"]))
    XCTAssertTrue(ProcessLookup.isPiProcess(name: "node", args: ["node", "--no-warnings", "/Users/x/node_modules/@earendil-works/pi-coding-agent/dist/cli.js"]))
    XCTAssertTrue(ProcessLookup.isPiProcess(name: "bun", args: ["bun", "/Users/x/node_modules/@mariozechner/pi-coding-agent/dist/cli.js"]))
    XCTAssertFalse(ProcessLookup.isPiProcess(name: "node", args: ["node", "server.js"]))
    XCTAssertFalse(ProcessLookup.isPiProcess(name: "node", args: ["node", "app.js", "pi"]))
    XCTAssertFalse(ProcessLookup.isPiProcess(name: "pip", args: ["pip", "install", "requests"]))
    XCTAssertEqual(ClientProcess(pid: 1, name: "pip").friendlyName, "pip")
    XCTAssertEqual(ClientProcess(pid: 1, name: "python3", agent: "pi", agentPid: 2).friendlyName, "pi (unverified)")
  }
}

final class MCPTests: XCTestCase {
  func testOpenProject() throws {
    var sent: ControlRequest?
    let mcp = MCPServer(cwd: "/Users/x/Desktop/voiceover", send: { req in
      sent = req
      return .opened(project: "voiceover", services: ["elevenlabs", "openai"], span: "for 8 hours")
    })
    XCTAssertTrue(mcp.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)!.contains("open_project"))
    let out = mcp.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"open_project","arguments":{}}}"#)!
    XCTAssertTrue(out.contains("elevenlabs, openai") && out.contains("for 8 hours"), out)
    guard case .openProject(let r) = sent else { return XCTFail() }
    XCTAssertNil(r.project)   // the app works out the project from the caller's folder
    // Round-trips over the control socket encoding.
    let d = try JSONEncoder().encode(ControlResponse.opened(project: "p", services: ["a"], span: "for 1 hour"))
    XCTAssertEqual(try JSONDecoder().decode(ControlResponse.self, from: d), .opened(project: "p", services: ["a"], span: "for 1 hour"))
  }

  func testToolsAndRequestSecret() throws {
    var sent: ControlRequest?
    let mcp = MCPServer(cwd: "/Users/x/Desktop/notes-app", send: { req in
      sent = req
      let s = ServiceConfig(name: "elevenlabs", upstreamHost: "api.elevenlabs.io", authHeader: "xi-api-key").summary(port: 7787)
      return .saved(s, envLines: s.placeholderEnvLines)
    })
    XCTAssertNil(mcp.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
    XCTAssertTrue(mcp.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)!.contains("request_secret"))
    let out = mcp.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"request_secret","arguments":{"service":"ElevenLabs","host":"api.elevenlabs.io","header":"xi-api-key"}}}"#)!
    XCTAssertTrue(out.contains("http://localhost:7787/elevenlabs"), out)
    guard case .requestSecret(let r) = sent else { return XCTFail() }
    XCTAssertEqual(r.service, "elevenlabs"); XCTAssertEqual(r.project, "notes-app")
  }
}

final class PortTests: XCTestCase {
  func testFindsBusyAndFreePorts() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
    var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = 0; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    Darwin.listen(fd, 1)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    let p = UInt16(bigEndian: addr.sin_port)
    XCTAssertFalse(Ports.isFree(p))
    XCTAssertNotEqual(Ports.firstFree(from: p), p)
  }
}

final class ImportTests: XCTestCase {
  let env = """
  # app
  PORT=3000
  NEXT_PUBLIC_SUPABASE_ANON_KEY=eyJhbGciOiJIUzI1NiJ9.public
  SUPABASE_URL=https://xyz.supabase.co
  export ANTHROPIC_API_KEY="sk-ant-api03-abcdefghijklmnop"
  ELEVENLABS_API_KEY=abcdef0123456789abcdef # voice
  GOOGLE_CLIENT_SECRET=GOCSPX-abcdefghijklmnop
  SHORT_TOKEN=abc
  DONE_KEY=keydillo:done
  """

  func testParseFindsOnlySecrets() {
    let all = ImportScanner.parse(env, file: "/x/.env")
    XCTAssertEqual(all.filter(\.isPublic).map(\.name), ["NEXT_PUBLIC_SUPABASE_ANON_KEY"])
    let found = all.filter { !$0.isPublic }
    XCTAssertEqual(found.map(\.name), ["ANTHROPIC_API_KEY", "ELEVENLABS_API_KEY", "GOOGLE_CLIENT_SECRET"])
    XCTAssertEqual(found[0].value, "sk-ant-api03-abcdefghijklmnop")
    XCTAssertEqual(found[1].value, "abcdef0123456789abcdef")
    XCTAssertEqual(found[0].service?.host, "api.anthropic.com")
    XCTAssertNil(found[2].service)
  }

  func testPublicKeysAreFlagged() {
    let anon = "eyJhbGciOiJIUzI1NiJ9." + Data(#"{"role":"anon"}"#.utf8).base64EncodedString() + ".sig"
    let svc = "eyJhbGciOiJIUzI1NiJ9." + Data(#"{"role":"service_role"}"#.utf8).base64EncodedString() + ".sig"
    let text = """
    STRIPE_PUBLISHABLE_KEY=pk_test_abcdefghijklmnop
    STRIPE_KEY=pk_live_abcdefghijklmnop
    STRIPE_SECRET_KEY=sk_test_abcdefghijklmnop
    SUPABASE_KEY=\(anon)
    SUPABASE_SERVICE_KEY=\(svc)
    FIREBASE_API_KEY=AIzaSyAbcdefghijklmnop
    FIREBASE_AUTH_DOMAIN=x.firebaseapp.com
    NEXT_PUBLIC_POSTHOG_KEY=phc_abcdefghijklmnop
    """
    let f = Dictionary(uniqueKeysWithValues: ImportScanner.parse(text, file: "/x/.env").map { ($0.name, $0.isPublic) })
    XCTAssertEqual(f["STRIPE_PUBLISHABLE_KEY"], true); XCTAssertEqual(f["STRIPE_KEY"], true); XCTAssertEqual(f["STRIPE_SECRET_KEY"], false)
    XCTAssertEqual(f["SUPABASE_KEY"], true); XCTAssertEqual(f["SUPABASE_SERVICE_KEY"], false)
    XCTAssertEqual(f["FIREBASE_API_KEY"], true); XCTAssertEqual(f["NEXT_PUBLIC_POSTHOG_KEY"], true)
  }

  func testRewriteKeepsEverythingElse() {
    let out = ImportScanner.rewrite(env, replacements: [
      "ANTHROPIC_API_KEY": ("anthropic", "http://localhost:7787/anthropic", "ANTHROPIC_BASE_URL"),
      "GOOGLE_CLIENT_SECRET": ("google-client-secret", nil, nil),
    ])
    XCTAssertTrue(out.contains("export ANTHROPIC_API_KEY=keydillo:anthropic:run-with-kd"))
    XCTAssertTrue(out.contains("GOOGLE_CLIENT_SECRET=keydillo:google-client-secret:run-with-kd"))
    XCTAssertTrue(out.contains("ANTHROPIC_BASE_URL=http://localhost:7787/anthropic"))
    XCTAssertTrue(out.contains("ELEVENLABS_API_KEY=abcdef0123456789abcdef # voice"))
    XCTAssertTrue(out.contains("PORT=3000"))
    XCTAssertFalse(out.contains("sk-ant-api03"))
    XCTAssertTrue(out.hasPrefix(ImportScanner.headerStart))
    // Idempotent, and keydillo's additions come back out cleanly.
    let again = ImportScanner.rewrite(out, replacements: [:])
    XCTAssertEqual(again.components(separatedBy: ImportScanner.headerStart).count, 2)
    let stripped = ImportScanner.stripKeydilloLines(out)
    XCTAssertFalse(stripped.contains("keydillo ---")); XCTAssertFalse(stripped.contains("ANTHROPIC_BASE_URL"))
    XCTAssertTrue(stripped.contains("PORT=3000"))
  }

  func testScanSkipsExamplesAndNodeModules() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kdscan-\(UUID().uuidString)")
    let proj = root.appendingPathComponent("myapp")
    try FileManager.default.createDirectory(at: proj.appendingPathComponent("node_modules/x"), withIntermediateDirectories: true)
    try "OPENAI_API_KEY=sk-proj-0123456789abcdef".write(to: proj.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)
    try "OPENAI_API_KEY=sk-proj-0123456789abcdef".write(to: proj.appendingPathComponent(".env.example"), atomically: true, encoding: .utf8)
    try "OPENAI_API_KEY=sk-proj-0123456789abcdef".write(to: proj.appendingPathComponent("node_modules/x/.env"), atomically: true, encoding: .utf8)
    let r = ImportScanner.scan(roots: [root])
    XCTAssertEqual(r.count, 1)
    XCTAssertEqual(r[0].project, "myapp")
    XCTAssertEqual(r[0].keys.first?.service?.service, "openai")
  }
}

final class StreamingTests: XCTestCase {
  func testQueryParamKeyAndChunkedStream() async throws {
    let echo = try EchoServer()
    let secrets = MemorySecrets(); secrets.values["q"] = Data("sk_TESTSECRET123".utf8)
    var svc = ServiceConfig(name: "q", upstreamHost: "127.0.0.1:\(echo.port)", upstreamScheme: "http", authHeader: "")
    svc.authQueryParam = "key"
    let engine = ProxyEngine(services: { [svc] }, secrets: secrets, approver: StubApprover())
    var events: [ActivityEvent] = []
    engine.onEvent = { events.append($0) }
    let server = ProxyServer(port: 18788, engine: engine)
    server.identify = { _, _ in ClientProcess(pid: 1, name: "test") }
    try server.start(); defer { server.stop() }
    try await Task.sleep(nanoseconds: 200_000_000)
    let (d, r) = try await URLSession(configuration: .ephemeral).data(from: URL(string: "http://127.0.0.1:18788/q/v1/x?a=1&key=agent")!)
    let body = String(decoding: d, as: UTF8.self)
    XCTAssertEqual((r as! HTTPURLResponse).statusCode, 200)
    XCTAssertTrue(body.contains("GET /v1/x?a=1&key=[redacted by keydillo: Q key]"), body)
    XCTAssertFalse(body.contains("agent"))
    XCTAssertEqual(events.last?.path, "/v1/x")   // no query string in logs
  }
}

final class SecurityTests: XCTestCase {
  func testStrictHosts() {
    func ok(_ h: String) -> Bool { UpstreamTarget(ServiceConfig(name: "x", upstreamHost: h, authHeader: "k")) != nil }
    XCTAssertTrue(ok("api.stripe.com")); XCTAssertTrue(ok("api.stripe.com:8443")); XCTAssertTrue(ok("API.Stripe.com"))
    for bad in ["evil.io:443#.stripe.com", "evil.io?.stripe.com", "evil.io/.stripe.com", "user@evil.io", "evil.io:99999", "évil.io", "a..b", " api.x.com", "api.x.com:"] {
      XCTAssertFalse(ok(bad), bad)
    }
    XCTAssertThrowsError(try ServiceConfig(name: "x", upstreamHost: "evil.io:443#.stripe.com", authHeader: "k").validate())
  }

  func testRedactsEveryForm() {
    let forms = ProxyEngine.redactionForms(raw: "sk_TESTSECRET123", keyValue: "Basic " + Data("sk_TESTSECRET123:".utf8).base64EncodedString())
    for leak in ["sk_TESTSECRET123", Data("sk_TESTSECRET123:".utf8).base64EncodedString(), Data("sk_TESTSECRET123".utf8).base64EncodedString()] {
      XCTAssertFalse(String(decoding: ProxyEngine.redact(Data("x \(leak) y".utf8), forms: forms), as: UTF8.self).contains(leak), leak)
    }
  }

  func testPlaceholderOnlyInItsSpot() async throws {
    let echo = try EchoServer()
    let secrets = MemorySecrets(); secrets.values["h"] = Data("sk_TESTSECRET123".utf8); secrets.values["any"] = Data("sk_TESTSECRET456".utf8)
    let h = ServiceConfig(name: "h", upstreamHost: "127.0.0.1:\(echo.port)", upstreamScheme: "http", authHeader: "x-api-key")
    var any = ServiceConfig(name: "any", upstreamHost: "127.0.0.1:\(echo.port)", upstreamScheme: "http", authHeader: "")
    any.placeholderAnywhere = true
    let approver = StubApprover()
    let engine = ProxyEngine(services: { [h, any] }, secrets: secrets, approver: approver)
    func req(_ target: String, _ headers: [(String, String)] = [], body: String = "") -> HTTPRequest {
      HTTPRequest(method: body.isEmpty ? "GET" : "POST", target: target, headers: [("Host", "localhost")] + headers, body: Data(body.utf8))
    }
    let c = ClientProcess(pid: 1, name: "t")
    for r in [req("/h/v1/x?q=keydillo:h"), req("/h/bot" + "keydillo:h/x"), req("/h/v1/x", [("X-Other", "keydillo:h")]), req("/h/v1/x", body: "{\"k\":\"keydillo:h\"}")] {
      let resp = await engine.handle(r, client: c)
      XCTAssertEqual(resp.status, 400, r.target)
      XCTAssertTrue(String(decoding: resp.body, as: UTF8.self).contains("placeholder_misplaced"))
    }
    XCTAssertEqual(approver.calls, 0, "refused before asking for Touch ID")
    for t in ["/h/public/.%2e/secret", "/h/public/%2e./secret", "/h/public/%2e%2E/secret", "/h/a%2Fb", "/h/x/../y"] {
      let r = await engine.handle(req(t), client: c)
      XCTAssertEqual(r.status, 400, t)
    }
    let okResp = await engine.handle(req("/h/v1/x", [("x-api-key", "keydillo:h")]), client: c)
    XCTAssertEqual(okResp.status, 200)
    let anyResp = await engine.handle(req("/any/v1/x", body: "{\"k\":\"keydillo:any\"}"), client: c)
    XCTAssertEqual(anyResp.status, 200)
  }
}

final class CallerScopeTests: XCTestCase {
  func req(_ s: ServiceConfig, _ c: ClientProcess) -> ApprovalRequest {
    ApprovalRequest(service: s.name, displayName: s.displayName, host: s.upstreamHost, method: "GET", path: "/", client: c)
  }

  /// Answers with a Touch ID context, as the Mac's own prompt does.
  final class ContextApprover: Approver, @unchecked Sendable {
    var calls = 0
    var withContext = true
    func approve(_ request: ApprovalRequest) async -> ApprovalResult { calls += 1; return .approved(withContext ? LAContext() : nil) }
  }

  func testOneApprovalCoversTheProjectsSessionKeys() async {
    let a = ContextApprover(); let gate = ApprovalGate(approver: a)
    let s1 = ServiceConfig(name: "openai", project: "app", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    let s2 = ServiceConfig(name: "stripe", project: "app", upstreamHost: "h2", authHeader: "k", approval: .perProcess)
    var c = ClientProcess(pid: 100, name: "node", startTime: 5); c.rootPid = 10; c.rootStart = 1
    var first = req(s1, c); first.alsoCovers = [(s2.name, s2.displayName)]
    _ = await gate.authorize(s1, first)
    _ = await gate.authorize(s2, req(s2, c))
    XCTAssertEqual(a.calls, 1, "the project's other key needs no second Touch ID in the same session")
    var other = ClientProcess(pid: 200, name: "node", startTime: 7); other.rootPid = 20; other.rootStart = 2
    _ = await gate.authorize(s2, req(s2, other))
    XCTAssertEqual(a.calls, 2, "another session still asks")
    await gate.revokeAll(service: "stripe")
    _ = await gate.authorize(s2, req(s2, c))
    XCTAssertEqual(a.calls, 3, "revoking one key ends it for that session")
  }

  func testAnswerWithoutContextCoversOnlyItsKey() async {
    // A phone answer releases one key's value, not the project's.
    let a = ContextApprover(); a.withContext = false; let gate = ApprovalGate(approver: a)
    let s1 = ServiceConfig(name: "openai", project: "app", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    let s2 = ServiceConfig(name: "stripe", project: "app", upstreamHost: "h2", authHeader: "k", approval: .perProcess)
    var c = ClientProcess(pid: 100, name: "node", startTime: 5); c.rootPid = 10; c.rootStart = 1
    var first = req(s1, c); first.alsoCovers = [(s2.name, s2.displayName)]
    _ = await gate.authorize(s1, first)
    _ = await gate.authorize(s2, req(s2, c))
    XCTAssertEqual(a.calls, 2)
  }

  func testSessionSiblingsAreTheProjectsOncePerSessionKeys() {
    let mine = ServiceConfig(name: "openai", project: "app", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    let same = ServiceConfig(name: "stripe", displayName: "Stripe", project: "app", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    let every = ServiceConfig(name: "bank", project: "app", upstreamHost: "h", authHeader: "k", approval: .eachRequest)
    var launch = ServiceConfig(name: "db", project: "app", upstreamHost: "h", authHeader: "k", approval: .perProcess); launch.launchTime = true
    let elsewhere = ServiceConfig(name: "resend", project: "other", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    let engine = ProxyEngine(services: { [mine, same, every, launch, elsewhere] }, secrets: MemorySecrets(), approver: StubApprover())
    XCTAssertEqual(engine.sessionSiblings(of: mine).map(\.name), ["stripe"])
    XCTAssertEqual(engine.sessionSiblings(of: every).map(\.name), [], "a key that asks every time covers nothing else")
    var r = ApprovalRequest(service: "openai", displayName: "OpenAI", host: "h", method: "GET", path: "/", client: ClientProcess(pid: 1, name: "node"))
    r.alsoCovers = engine.sessionSiblings(of: mine)
    XCTAssertEqual(r.reason, "use your OpenAI key for node (and Stripe, for this session)")
  }
  func testApprovalsBelongToTheCallersTree() async {
    let a = StubApprover(); let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    var c1 = ClientProcess(pid: 100, name: "curl", startTime: 5); c1.rootPid = 10; c1.rootStart = 1
    var c2 = ClientProcess(pid: 101, name: "python3", startTime: 6); c2.rootPid = 10; c2.rootStart = 1
    var other = ClientProcess(pid: 200, name: "curl", startTime: 7); other.rootPid = 20; other.rootStart = 2
    _ = await gate.authorize(s, req(s, c1)); _ = await gate.authorize(s, req(s, c2))
    XCTAssertEqual(a.calls, 1, "same terminal/session shares the approval")
    _ = await gate.authorize(s, req(s, other))
    XCTAssertEqual(a.calls, 2, "another process tree gets its own prompt")
  }
  func testOneAgentSessionSharesOneApproval() async {
    // Claude Code starts each command in its own Unix session; all of them belong to the same claude process.
    let a = StubApprover(); let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    func cmd(_ pid: Int32, sid: Int32, agent: Int32) -> ClientProcess {
      var c = ClientProcess(pid: pid, name: "keydillo", agent: "claude", agentPid: agent, startTime: UInt64(pid))
      c.agentStart = UInt64(agent) * 7; c.rootPid = sid; c.rootStart = UInt64(sid); return c
    }
    for i in 0..<9 { _ = await gate.authorize(s, req(s, cmd(300 + Int32(i), sid: 300 + Int32(i), agent: 50))) }
    XCTAssertEqual(a.calls, 1, "every command of one claude session uses the first approval")
    let grants = await gate.activeGrants()
    XCTAssertEqual(grants.count, 1)
    _ = await gate.authorize(s, req(s, cmd(400, sid: 400, agent: 60)))
    XCTAssertEqual(a.calls, 2, "another claude session asks again")
    var recycled = cmd(401, sid: 401, agent: 50); recycled.agentStart = 999
    _ = await gate.authorize(s, req(s, recycled))
    XCTAssertEqual(a.calls, 3, "a reused agent pid is a new session")
  }
  func testFinishedSessionsAreNotListed() async {
    let a = StubApprover()
    let alive = Locked(Set<Int32>([10, 20]))
    let gate = ApprovalGate(approver: a, isAlive: { c in alive.value.contains(c.rootPid) })
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    var c1 = ClientProcess(pid: 100, name: "curl", startTime: 5); c1.rootPid = 10; c1.rootStart = 1
    var c2 = ClientProcess(pid: 200, name: "curl", startTime: 6); c2.rootPid = 20; c2.rootStart = 2
    _ = await gate.authorize(s, req(s, c1)); _ = await gate.authorize(s, req(s, c2))
    var grants = await gate.activeGrants()
    XCTAssertEqual(grants.count, 2)
    alive.value = [20]
    grants = await gate.activeGrants()
    XCTAssertEqual(grants.compactMap { $0.client?.rootPid }, [20])
  }
  func testUnidentifiedCallersAreNeverCached() async {
    let a = StubApprover(); let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .window(minutes: 15))
    _ = await gate.authorize(s, req(s, .unknown)); _ = await gate.authorize(s, req(s, .unknown))
    XCTAssertEqual(a.calls, 2)
  }
}

final class ImportClassificationTests: XCTestCase {
  func testLocalSecretsInterpolationAndPrefixes() {
    let text = """
    JWT_SECRET=abcdefghijklmnopqrstuvwxyz
    STRIPE_WEBHOOK_SECRET=whsec_abcdefghijklmnop
    RESEND_WEBHOOK_SECRET=abcdefghijklmnopqrst
    AWS_SECRET_ACCESS_KEY=abcdefghijklmnopqrstuvwxyz
    ENCRYPTION_KEY=0123456789abcdef0123456789abcdef
    OPENAI_KEY=${OPENAI_API_KEY}
    OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrst
    """
    let f = Dictionary(uniqueKeysWithValues: ImportScanner.parse(text, file: "/x/.env").map { ($0.name, $0) })
    for n in ["JWT_SECRET", "STRIPE_WEBHOOK_SECRET", "RESEND_WEBHOOK_SECRET", "AWS_SECRET_ACCESS_KEY", "ENCRYPTION_KEY"] {
      XCTAssertNotNil(f[n]?.localOnly, n)
    }
    XCTAssertNil(f["OPENAI_KEY"], "interpolation skipped")
    XCTAssertNil(f["OPENAI_API_KEY"]?.localOnly)
    XCTAssertEqual(f["OPENAI_API_KEY"]?.keyPrefix, "sk-proj-")
    XCTAssertEqual(ImportScanner.formatPrefix("sk_live_abc123"), "sk_live_")
    XCTAssertEqual(ImportScanner.formatPrefix("sk-ant-api03-xyz"), "sk-ant-api03-")
    XCTAssertEqual(ImportScanner.formatPrefix("abcdefghijklmnop"), "")
    let out = ImportScanner.rewrite("OPENAI_API_KEY=sk-proj-abc", replacements: ["OPENAI_API_KEY": ("openai", nil, nil)], prefixes: ["OPENAI_API_KEY": "sk-proj-"])
    XCTAssertTrue(out.contains("OPENAI_API_KEY=sk-proj-keydillo:openai:run-with-kd"))
    XCTAssertEqual(PlaceholderSubstitution(service: "openai", value: "REAL").apply("Bearer sk-proj-keydillo:openai:start-with-keydillo-run", urlEncoded: false), "Bearer REAL")
  }
}

/// A tiny thread-safe box for test state read from @Sendable closures.
final class Locked<T>: @unchecked Sendable {
  private var v: T; private let l = NSLock()
  init(_ v: T) { self.v = v }
  var value: T { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}

final class PurposeTests: XCTestCase {
  func testWhyIsTakenOffTheFrontOnly() {
    let a = ProcessLookup.splitWhy(["--why", "Generating voiceover", "npm", "run", "dev"])
    XCTAssertEqual(a.why, "Generating voiceover"); XCTAssertEqual(a.rest, ["npm", "run", "dev"])
    let b = ProcessLookup.splitWhy(["--why=Testing TTS", "--", "python", "tts.py"])
    XCTAssertEqual(b.why, "Testing TTS"); XCTAssertEqual(b.rest, ["--", "python", "tts.py"])
    let c = ProcessLookup.splitWhy(["npm", "run", "dev"])
    XCTAssertNil(c.why); XCTAssertEqual(c.rest, ["npm", "run", "dev"])
    // After `--` or the command, --why belongs to the command.
    XCTAssertEqual(ProcessLookup.splitWhy(["--", "--why", "x"]).rest, ["--", "--why", "x"])
    XCTAssertNil(ProcessLookup.splitWhy(["python", "--why", "x"]).why)
    // A trailing --why with nothing after it is dropped.
    XCTAssertEqual(ProcessLookup.splitWhy(["--why"]).rest, [])
  }

  func testWhyIsOneShortLine() {
    XCTAssertEqual(ProcessLookup.cleanPurpose("Generating\nvoiceover\r\n\tnow"), "Generating voiceover now")
    XCTAssertEqual(ProcessLookup.cleanPurpose("ok\u{1B}[31m red\u{202E}evil"), "ok [31m red evil")
    XCTAssertNil(ProcessLookup.cleanPurpose(" \n\t "))
    let long = ProcessLookup.cleanPurpose(String(repeating: "a", count: 100))!
    XCTAssertEqual(long.count, 60); XCTAssertTrue(long.hasSuffix("…"))
    XCTAssertEqual(ProcessLookup.cleanPurpose(String(repeating: "b", count: 60))!.count, 60)
  }

  func testPromptKeepsTheFactsFirstAndLabelsTheReason() {
    var c = ClientProcess(pid: 1, name: "python3", agent: "claude", agentPid: 2, startTime: 1)
    c.agentVerified = true
    var r = ApprovalRequest(service: "voice", displayName: "Voice", host: "api.voice.test", method: "POST", path: "/v1/speech/abc", client: c)
    XCTAssertEqual(r.reason, "use your Voice key for Claude Code")
    XCTAssertEqual(r.viaProgram, "python3")
    // The AI's own words go on keydillo's card, never in the system dialog.
    r.client.purpose = "Generating voiceover for Slouchly"
    XCTAssertEqual(r.reason, "use your Voice key for Claude Code")
    XCTAssertTrue(r.saysSuffix.hasSuffix("“Generating voiceover for Slouchly”"))
    r.method = "START"; r.path = "VOICE_API_KEY"
    XCTAssertEqual(r.reason, "give your Voice key to Claude Code")
  }

  func testReusedApprovalTakesTheNewReasonWithoutAsking() async {
    let a = StubApprover(); let gate = ApprovalGate(approver: a)
    let s = ServiceConfig(name: "x", upstreamHost: "h", authHeader: "k", approval: .perProcess)
    var c = ClientProcess(pid: 42, name: "kd", agent: "claude", agentPid: 7, startTime: 1)
    c.agentStart = 5; c.purpose = "First run"
    var r = ApprovalRequest(service: "x", displayName: "X", host: "h", method: "GET", path: "/", client: c)
    _ = await gate.authorize(s, r)
    // A later command in the same Claude session: new process, new reason, same approval.
    r.client.pid = 43; r.client.purpose = "Second run"
    _ = await gate.authorize(s, r)
    XCTAssertEqual(a.calls, 1)
    var purposes = await gate.activeGrants().map { $0.client?.purpose }
    XCTAssertEqual(purposes, ["Second run"])
    // A run with no reason keeps the last one.
    r.client.pid = 44; r.client.purpose = nil
    _ = await gate.authorize(s, r)
    XCTAssertEqual(a.calls, 1)
    purposes = await gate.activeGrants().map { $0.client?.purpose }
    XCTAssertEqual(purposes, ["Second run"])
  }

  func testRequestKinds() {
    func k(_ m: String, _ p: String) -> String { ServiceConfig.requestKind(method: m, path: p) }
    XCTAssertEqual(k("post", "/v1/refunds"), "POST /v1/refunds")
    XCTAssertEqual(k("GET", "/v1/customers/cus_9s8d7fQ2w3"), "GET /v1/customers/*")
    XCTAssertEqual(k("GET", "/v1/customers/cus_9s8d7fQ2w3?expand=x"), "GET /v1/customers/*")
    XCTAssertEqual(k("DELETE", "/repos/me/app/issues/123"), "DELETE /repos/me/app/issues/*")
    XCTAssertEqual(k("POST", "/v1/text-to-speech/21m00Tcm4TlvDq8ikWAM"), "POST /v1/text-to-speech/*")
    XCTAssertEqual(k("POST", "/v1beta/models/gemini-2.0-flash:generateContent"), "POST /v1beta/models/*:generateContent")
    XCTAssertEqual(k("GET", "/v2alpha1/things"), "GET /v2alpha1/things")
    XCTAssertEqual(k("GET", "/users/550e8400-e29b-41d4-a716-446655440000/files"), "GET /users/*/files")
    XCTAssertEqual(k("GET", "/"), "GET /")
    var s = ServiceConfig(name: "s", displayName: "S", project: "p", upstreamHost: "h", authHeader: "a")
    XCTAssertTrue(s.knowsKind("POST /x"))   // off by default: nothing is asked
    s.askNewPaths = true; s.knownPaths = ["GET /x"]
    XCTAssertTrue(s.knowsKind("GET /x")); XCTAssertFalse(s.knowsKind("POST /x"))
  }
}

final class GeneralKeysTests: XCTestCase {
  func key(_ name: String, _ project: String, folder: String? = nil, chosen: Bool? = nil) -> ServiceConfig {
    var s = ServiceConfig(name: name, project: project, upstreamHost: "api.elevenlabs.io", authHeader: "xi-api-key")
    s.folder = folder; s.folderChosen = chosen
    return s
  }

  func testNewKeysDefaultToGeneral() {
    XCTAssertTrue(ServiceConfig(name: "x", upstreamHost: "api.x.com", authHeader: "k").isGeneral)
  }

  func testTemporaryFolders() {
    XCTAssertTrue(GeneralKeys.isTemporary("/private/tmp/claude-501/-Users-u-Desktop/abc/scratchpad/base"))
    XCTAssertTrue(GeneralKeys.isTemporary("/tmp/x"))
    XCTAssertTrue(GeneralKeys.isTemporary("/var/folders/ab/T/x"))
    XCTAssertFalse(GeneralKeys.isTemporary("/Users/u/Desktop/app"))
    XCTAssertFalse(GeneralKeys.isTemporary("/tmpfoo/app"))
  }

  func testDefaultProject() {
    XCTAssertEqual(GeneralKeys.defaultProject(cwd: "/Users/u/Desktop/slouchly"), "slouchly")
    XCTAssertEqual(GeneralKeys.defaultProject(cwd: "/private/tmp/claude-501/x/scratchpad/base"), "General")
    XCTAssertEqual(GeneralKeys.defaultProject(cwd: nil), "General")
  }

  func testFoldsPersonalAndProjectsWithNoLastingFolder() {
    let gone = "/Users/u/Desktop/deleted-app"
    let list = [
      key("a", "Personal"),
      key("b", "base", folder: "/private/tmp/claude-501/x/scratchpad/base"),
      key("c", "old", folder: gone),
      key("d", "slouchly", folder: "/Users/u/Desktop/slouchly"),
      key("e", "voiceover"),                                    // made by the user in keydillo: kept
      key("h", "nofolder"),                                     // no folder recorded, not made by the user: folded
      key("f", "picked", folder: "/private/tmp/picked", chosen: true), // folder chosen with Touch ID: kept
      key("g", "General"),
    ]
    let (next, folded) = GeneralKeys.fold(list, userNamed: ["voiceover"], exists: { $0 != gone })
    XCTAssertEqual(folded, ["Personal", "base", "nofolder", "old"])
    let byName = Dictionary(uniqueKeysWithValues: next.map { ($0.name, $0) })
    for n in ["a", "b", "c", "g"] { XCTAssertTrue(byName[n]!.isGeneral, n); XCTAssertNil(byName[n]!.folder, n) }
    XCTAssertEqual(byName["d"]!.project, "slouchly"); XCTAssertEqual(byName["d"]!.folder, "/Users/u/Desktop/slouchly")
    XCTAssertEqual(byName["e"]!.project, "voiceover")
    XCTAssertEqual(byName["f"]!.project, "picked")
    // Hosts and everything else about the key are unchanged.
    XCTAssertEqual(byName["b"]!.allHosts, ["api.elevenlabs.io"])
    XCTAssertEqual(byName["b"]!.authHeader, "xi-api-key")
  }

  func testFoldIsStable() {
    let list = [key("a", "Personal"), key("d", "slouchly", folder: "/Users/u/Desktop/slouchly")]
    let once = GeneralKeys.fold(list, exists: { _ in true }).services
    let twice = GeneralKeys.fold(once, exists: { _ in true })
    XCTAssertEqual(twice.folded, [])
    XCTAssertEqual(twice.services, once)
  }

  func testMCPLabelsGeneral() {
    XCTAssertEqual(MCPServer.projectLabel("General"), "General: any folder")
    XCTAssertEqual(MCPServer.projectLabel("slouchly"), "project slouchly")
  }
}

final class RelockTests: XCTestCase {
  // Login keychain (legacy mode) with a throwaway service: checks that saving keys again keeps every value and label.
  func testRelockKeepsValuesAndLabels() throws {
    let kc = KeychainBackend(mode: .legacy)
    let svc = "keydillo.test.relock.\(UUID().uuidString)"
    defer { for a in kc.accounts(service: svc) { kc.deleteSecret(a, service: svc) } }
    try kc.setSecret(Data("one".utf8), for: "a", label: "Alpha", service: svc)
    try kc.setSecret(Data("two".utf8), for: "b", label: "Beta", service: svc)
    let off = try kc.relock(service: svc, presence: false, context: nil)
    XCTAssertEqual(Set(off), ["a", "b"])
    XCTAssertTrue(kc.requirePresence, "relock leaves the backend's own setting alone")
    let on = try kc.relock(service: svc, presence: true, context: nil)
    XCTAssertEqual(Set(on), ["a", "b"])
    XCTAssertEqual(try kc.secret(for: "a", context: nil, service: svc), Data("one".utf8))
    XCTAssertEqual(try kc.secret(for: "b", context: nil, service: svc), Data("two".utf8))
    XCTAssertEqual(kc.itemLabel("a", service: svc), "Alpha")
  }

  func testRelockEmptyServiceDoesNothing() throws {
    let kc = KeychainBackend(mode: .legacy)
    XCTAssertEqual(try kc.relock(service: "keydillo.test.empty.\(UUID().uuidString)", presence: false, context: nil), [])
  }
}

final class TrustRuleTests: XCTestCase {
  func client(agent: String?, verified: Bool, identified: Bool = true) -> ClientProcess {
    var c = ClientProcess(pid: 42, name: "python3", agent: agent, agentPid: 7, startTime: identified ? 100 : 0)
    c.agentVerified = verified
    return c
  }
  func testVerifiedClaudeIsTrusted() {
    XCTAssertTrue(TrustRule.allows(client(agent: "claude", verified: true), trusted: ["Claude Code"]))
  }
  func testUnverifiedNameIsNotTrusted() {
    XCTAssertFalse(TrustRule.allows(client(agent: "claude", verified: false), trusted: ["Claude Code"]))
  }
  func testOtherProgramsAndOtherAppsAsk() {
    XCTAssertFalse(TrustRule.allows(client(agent: nil, verified: false), trusted: ["Claude Code"]))
    XCTAssertFalse(TrustRule.allows(client(agent: "cursor", verified: true), trusted: ["Claude Code"]))
    XCTAssertTrue(TrustRule.allows(client(agent: "cursor", verified: true), trusted: ["Claude Code", "Cursor"]))
  }
  func testUnidentifiedCallerNeverTrusted() {
    XCTAssertFalse(TrustRule.allows(client(agent: "claude", verified: true, identified: false), trusted: ["Claude Code"]))
  }
  func testNothingTrustedByDefault() {
    XCTAssertFalse(TrustRule.allows(client(agent: "claude", verified: true), trusted: []))
  }
}
