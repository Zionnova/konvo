// Exercise production window selection/appearance with Foundation stand-ins.
// This regression covers detached web views during full-screen settings;
// it does not claim to render UIKit or test trait propagation visually.
const fs = require('fs');
const os = require('os');
const path = require('path');
const {spawnSync} = require('child_process');
if (process.platform !== 'darwin') {
  console.log('NATIVE APPEARANCE TEST SKIPPED: requires macOS Swift');
  process.exit(0);
}
const source = fs.readFileSync(path.join(__dirname, '../src-tauri/gen/apple/Sources/instamessages-wrapper/KonvoStore.swift'), 'utf8');
const start = source.indexOf('    private var shellWindow: UIWindow?');
const end = source.indexOf('    @objc private func keepViewing()', start);
if (start < 0 || end < 0) throw new Error('Production appearance methods not found');
const production = source.slice(start, end).replaceAll('UserDefaults.standard', 'Self.defaults');
const presentationStart = source.indexOf('    private func presentSheet(');
const presentationEnd = source.indexOf('    private func notice(', presentationStart);
if (presentationStart < 0 || presentationEnd < 0) throw new Error('Production dialog presenter not found');
const presenter = source.slice(presentationStart, presentationEnd);
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'konvo-appearance-'));
const swift = `import Foundation
enum UIUserInterfaceStyle: Int { case unspecified = 0, light = 1, dark = 2 }
final class UIWindow { var overrideUserInterfaceStyle: UIUserInterfaceStyle = .unspecified }
class UIView { var window: UIWindow? }
class Coordinator {
  func animate(alongsideTransition: ((Any) -> Void)?, completion: (Any) -> Void) { completion(()) }
}
class UIViewController {
  var viewIfLoaded: UIView?
  var parent: UIViewController?
  var presentedViewController: UIViewController?
  var isBeingDismissed = false
  var transitionCoordinator: Coordinator?
  func present(_ controller: UIViewController, animated: Bool) { presentedViewController = controller }
  func dismiss(animated: Bool, completion: (() -> Void)? = nil) { presentedViewController = nil; completion?() }
}
class UINavigationController: UIViewController { var topViewController: UIViewController? }
class UIAlertController: UIViewController {}
@MainActor final class Theme: UIViewController {
  static let defaults = UserDefaults(suiteName: "konvo.theme.test." + UUID().uuidString)!
  var webView: UIView?
  var failures: [String] = []
${production}
${presenter}
  func showFailure(_ message: String) { failures.append(message) }
  func show(_ controller: UIViewController) { presentSheet(controller) }
  func apply() { applyAppearance() }
}
@main struct Check {
  @MainActor static func main() {
    let theme = Theme()
    let visible = UIWindow()
    let old = UIWindow()
    let modal = UIViewController()
    let modalView = UIView()
    modalView.window = visible
    modal.viewIfLoaded = modalView
    theme.presentedViewController = modal
    theme.webView = UIView() // detached by full-screen presentation
    Theme.defaults.set(2, forKey:"konvoShellAppearance")
    theme.apply()
    precondition(visible.overrideUserInterfaceStyle == .dark, "Detached web view prevented Dark in Settings")
    theme.webView!.window = old
    Theme.defaults.set(1, forKey:"konvoShellAppearance")
    theme.apply()
    precondition(visible.overrideUserInterfaceStyle == .light && old.overrideUserInterfaceStyle == .unspecified, "Appearance used the hidden web view's window")
    Theme.defaults.removeObject(forKey:"konvoShellAppearance")
    theme.apply()
    precondition(visible.overrideUserInterfaceStyle == .unspecified, "System appearance was not restored")
    theme.presentedViewController = nil
    Theme.defaults.set(2, forKey:"konvoShellAppearance")
    theme.apply()
    precondition(old.overrideUserInterfaceStyle == .dark, "Window selection failed outside Settings")
    Theme.defaults.removeObject(forKey:"konvoShellAppearance")
    let nav = UINavigationController()
    nav.viewIfLoaded = modalView
    let top = UIViewController()
    top.viewIfLoaded = modalView
    nav.topViewController = top
    theme.presentedViewController = nav
    theme.webView!.window = nil
    theme.viewIfLoaded = nil
    let alert = UIAlertController()
    theme.show(alert)
    precondition(top.presentedViewController === alert && theme.failures.isEmpty, "Detached presenter blocked an account/reload dialog")
    print("NATIVE PRESENTATION TEST PASS: confirmation dialog uses visible Settings controller")
    print("NATIVE APPEARANCE TEST PASS: detached web view, visible-window priority, System and normal navigation")
  }
}`;
try {
  const input = path.join(dir, 'check.swift');
  const binary = path.join(dir, 'check');
  fs.writeFileSync(input, swift);
  const build = spawnSync('xcrun', ['swiftc','-parse-as-library','-module-cache-path',path.join(dir,'cache'),input,'-o',binary], {encoding:'utf8',timeout:120000});
  if (build.status !== 0) throw new Error(build.stderr || String(build.error));
  const result = spawnSync(binary, [], {encoding:'utf8',timeout:15000});
  if (result.status !== 0) throw new Error(result.stderr || String(result.error));
  process.stdout.write(result.stdout);
} finally { fs.rmSync(dir,{recursive:true,force:true}); }
