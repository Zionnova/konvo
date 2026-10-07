// Exercise production Swift account commands and cookie serialization against
// an asynchronous in-memory WebKit stand-in. No real account/cookie is accessed.
// File protection and WebKit persistence require simulator/device verification.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
if (process.platform !== 'darwin') {
  console.log('NATIVE ACCOUNTS TEST SKIPPED: requires macOS Swift');
  process.exit(0);
}
const source = fs.readFileSync(path.join(__dirname, '../src-tauri/gen/apple/Sources/instamessages-wrapper/KonvoStore.swift'), 'utf8');
const a = source.indexOf('    static func cookieRows(');
const b = source.indexOf('    // The free trial a product carries', a);
if (a < 0 || b < 0) throw new Error('Production account commands not found');
let production = source.slice(a, b);
const writerStart = production.indexOf('    static func writeProtected(');
const writerEnd = production.indexOf('    static func writeCookieSnapshot(', writerStart);
production = production.slice(0, writerStart) + `    static func writeProtected(_ plist: Any, to url: URL) {
    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    try! data.write(to: url, options: .atomic)
  }
` + production.slice(writerEnd);
production = production.replaceAll('UserDefaults.standard', 'testDefaults');
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'konvo-native-accounts-'));
const swift = `import Foundation
@MainActor final class WKHTTPCookieStore {
  var jar: [HTTPCookie] = []
  func allCookies() async -> [HTTPCookie] { await Task.yield(); return jar }
  func deleteCookie(_ cookie: HTTPCookie) async {
    await Task.yield()
    jar.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
  }
  func setCookie(_ cookie: HTTPCookie) async {
    await deleteCookie(cookie)
    jar.append(cookie)
  }
}
@MainActor final class WKWebView {
  @MainActor struct DataStore { let httpCookieStore = WKHTTPCookieStore() }
  @MainActor struct Configuration { let websiteDataStore = DataStore() }
  let configuration = Configuration()
  var destinations: [URL] = []
  func load(_ request: URLRequest) { destinations.append(request.url!) }
}
@MainActor enum Accounts {
  static let cookieFile = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("session.plist")
  static let testDefaults = UserDefaults(suiteName: "konvo.test." + UUID().uuidString)!
${production}
}
@main struct Check {
  @MainActor static func main() async {
    func cookie(_ name: String, _ value: String, domain: String = ".instagram.com") -> HTTPCookie {
      HTTPCookie(properties: [.name:name, .value:value, .domain:domain, .path:"/", .secure:"TRUE", HTTPCookiePropertyKey("HttpOnly"): name == "sessionid" ? "TRUE" : "FALSE"])!
    }
    func jar(_ id: String) -> [HTTPCookie] { [cookie("ds_user_id", id), cookie("sessionid", "synthetic-session-" + id)] }
    let web = WKWebView()
    let store = web.configuration.websiteDataStore.httpCookieStore
    let other = cookie("unrelated", "preserve", domain:"example.com")
    store.jar = jar("111") + [other]
    func uid() -> String? { store.jar.first { $0.name == "ds_user_id" }?.value }
    let staleMeta = "{\\"userId\\":\\"999\\",\\"username\\":\\"wrong.account\\"}"
    _ = await Accounts.accountCommand("accounts", staleMeta, web)
    precondition(Accounts.readAccounts().first?["username"] == nil, "Stale metadata renamed a different account")
    let meta = "{\\"userId\\":\\"111\\",\\"username\\":\\"test.one\\"}"
    let listed = await Accounts.accountCommand("accounts", meta, web)
    precondition((listed["accounts"] as! [[String:Any]]).first?["username"] as? String == "test.one", "Current username not saved")
    let added = await Accounts.accountCommand("accountAdd", "", web)
    precondition(added["adding"] as? Bool == true && added["previous"] as? String == "111", "Previous account not remembered")
    precondition(uid() == nil && store.jar.count == 1, "Add account did not clear only Instagram cookies")
    _ = await Accounts.accountCommand("accountAdd", "", web)
    precondition(Accounts.testDefaults.string(forKey:"konvoPreviousAccount") == "111", "Repeated Add lost previous account")
    let cancelled = await Accounts.accountCommand("accountSwitch", "111", web)
    precondition(cancelled["ok"] as? Bool == true && uid() == "111", "Cancel did not restore original session")
    precondition(cancelled["adding"] as? Bool == false, "Cancel left login-rescue disabled")
    store.jar = jar("222") + [other]
    _ = await Accounts.accountCommand("accounts", "{\\"userId\\":\\"222\\",\\"username\\":\\"test.two\\"}", web)
    _ = await Accounts.accountCommand("accountSwitch", "111", web)
    precondition(uid() == "111", "Switch selected wrong account")
    let session = store.jar.first { $0.name == "sessionid" }!
    precondition(session.value == "synthetic-session-111" && session.isHTTPOnly, "Switch leaked or mixed session cookies")
    precondition(web.destinations.last?.absoluteString == "https://www.instagram.com/direct/inbox/", "Switch did not open inbox")
    let count = web.destinations.count
    let invalid = await Accounts.accountCommand("accountSwitch", "unknown", web)
    precondition(invalid["ok"] as? Bool == false && uid() == "111" && web.destinations.count == count, "Invalid switch changed live session")
    let removed = await Accounts.accountCommand("accountRemove", "222", web)
    precondition(removed["moved"] as? Bool == false && uid() == "111", "Removing inactive account interrupted current account")
    _ = await Accounts.accountCommand("accountRemove", "111", web)
    precondition(uid() == nil && Accounts.readAccounts().isEmpty && store.jar.count == 1, "Removing final account did not clear sign-in")
    precondition(web.destinations.last?.absoluteString == "https://www.instagram.com/accounts/login/", "Final removal did not open login")
    precondition(!FileManager.default.fileExists(atPath: Accounts.cookieFile.path), "Final removal left session rescue snapshot")
    Accounts.testDefaults.removeObject(forKey: Accounts.addingKey)
    Accounts.testDefaults.removeObject(forKey: "konvoPreviousAccount")
    print("NATIVE ACCOUNTS TEST PASS: metadata identity, add/cancel, repeated add, switch, HttpOnly, invalid target, remove and unrelated cookies")
  }
}`;
try {
  const input = path.join(dir, 'check.swift');
  const binary = path.join(dir, 'check');
  fs.writeFileSync(input, swift);
  const build = spawnSync('xcrun', ['swiftc', '-parse-as-library', '-module-cache-path', path.join(dir, 'cache'), input, '-o', binary], { encoding: 'utf8', timeout: 120000 });
  if (build.status !== 0) throw new Error(build.stderr || String(build.error));
  const result = spawnSync(binary, [dir], { encoding: 'utf8', timeout: 20000 });
  if (result.status !== 0) throw new Error(result.stderr || String(result.error));
  process.stdout.write(result.stdout);
} finally { fs.rmSync(dir, {recursive:true, force:true}); }
