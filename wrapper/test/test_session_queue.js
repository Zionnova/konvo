// Execute the production Swift queue in isolation, without Instagram or cookies.
// UIKit is not required. Non-macOS environments explicitly skip this native check.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
if (process.platform !== 'darwin') {
  console.log('SESSION QUEUE TEST SKIPPED: requires the macOS Swift toolchain');
  process.exit(0);
}
const source = fs.readFileSync(path.join(__dirname, '../src-tauri/gen/apple/Sources/instamessages-wrapper/KonvoStore.swift'), 'utf8');
const start = source.indexOf('    @MainActor private static var sessionLocked');
const end = source.indexOf('    @MainActor\n    static func accountCommand', start);
if (start < 0 || end < 0) throw new Error('Production session queue not found');
const selectionStart = source.lastIndexOf('    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem)');
if (selectionStart < 0) throw new Error('Native UITabBar didSelect callback missing');
const selection = source.slice(selectionStart, source.lastIndexOf('\n}'));

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'konvo-session-test-'));
const swift = `import Foundation
@MainActor enum Queue {
${source.slice(start, end)}
}
// Minimal Foundation stand-ins exercise the real dispatch method and its
// Objective-C selector; this does not claim to render UIKit sheets.
@objc protocol SelectionDelegate: NSObjectProtocol {
  @objc(tabBar:didSelectItem:) optional func tabBar(_ bar: UITabBar, didSelect item: UITabBarItem)
}
class UITabBarItem: NSObject {
  let tag: Int
  init(_ tag: Int) { self.tag = tag }
}
class UITabBar: NSObject { var selectedItem: UITabBarItem? }
@MainActor final class Selection: NSObject, SelectionDelegate {
  var currentTab: UITabBarItem? = UITabBarItem(0)
  var accountBusy = false
  var actionInFlight = false
  var settingsCount = 0
  var actions: [String] = []
  func settings() { settingsCount += 1 }
  func adapter(_ action: String) { actions.append(action) }
${selection}
}
@main struct Check {
  @MainActor static func main() async {
    var active = 0
    var maxActive = 0
    var finished = 0
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<24 {
        group.addTask { @MainActor in
          await Queue.acquireSession()
          active += 1
          maxActive = max(maxActive, active)
          try? await Task.sleep(nanoseconds: 1_000_000)
          active -= 1
          finished += 1
          Queue.releaseSession()
        }
      }
    }
    precondition(maxActive == 1, "Session operations overlapped across awaits")
    precondition(finished == 24 && active == 0, "A queued operation was stranded")
    await Queue.acquireSession()
    Queue.releaseSession()
    print("SESSION QUEUE TEST PASS: 24 concurrent operations serialized; queue reusable")
    let handler = Selection()
    let bar = UITabBar()
    precondition(handler.responds(to: NSSelectorFromString("tabBar:didSelectItem:")), "UIKit's delegate selector is not implemented")
    bar.selectedItem = UITabBarItem(3)
    handler.tabBar(bar, didSelect: bar.selectedItem!)
    precondition(handler.settingsCount == 1 && bar.selectedItem === handler.currentTab, "Settings did not open or incorrectly changed the content tab")
    handler.tabBar(bar, didSelect: UITabBarItem(1))
    precondition(handler.actions == ["stories"], "Stories did not reach the adapter")
    handler.accountBusy = true
    handler.tabBar(bar, didSelect: UITabBarItem(2))
    precondition(handler.actions == ["stories"], "Navigation raced an account change")
    print("NATIVE TAB CONTRACT TEST PASS: UIKit selector, Settings, Stories, selection rollback and busy guard")
  }
}`;
try {
  const input = path.join(dir, 'check.swift');
  const binary = path.join(dir, 'check');
  fs.writeFileSync(input, swift);
  const build = spawnSync('xcrun', ['swiftc', '-parse-as-library', '-module-cache-path', path.join(dir, 'cache'), input, '-o', binary], { encoding: 'utf8', timeout: 120000 });
  if (build.status !== 0) throw new Error(build.stderr || String(build.error));
  const result = spawnSync(binary, [], { encoding: 'utf8', timeout: 15000 });
  if (result.status !== 0) throw new Error(result.stderr || String(result.error));
  process.stdout.write(result.stdout);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
