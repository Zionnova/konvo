// RevenueCat bridge for the paywall in CAGE_SCRIPT (lib.rs). Rust registers
// an instance of this class on the webview as the script message handler
// "konvoStore" (lib.rs, with_webview); pages post {cmd, id, ...} and the
// reply arrives as window.__konvoStoreReply(id, {...}).
//
// RevenueCat wraps StoreKit 2 underneath (entitlement "Pro" - capital P,
// it must match the dashboard identifier exactly; offering
// "default": $rc_annual / $rc_monthly / $rc_lifetime). No accounts and no
// Konvo backend, on purpose: the subscription is tied to the Apple ID
// through the receipt, which survives app deletion, reinstall, and new
// devices. Restore is restorePurchases(). The bridge protocol is unchanged
// from the pure-StoreKit era, so the paywall JS never knew about the swap.
//
// Analytics: the "track" command posts funnel events to PostHog natively
// (URLSession) because Instagram's CSP would block the page from doing it.
// Lean payloads by decision (Aug 3): event + screen ids, no quiz values.

import BackgroundTasks
import DeviceActivity
import FamilyControls
import Foundation
import ManagedSettings
import Network
import RevenueCat
import RevenueCatUI
import SafariServices
import StoreKit
import SuperwallKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import UserJot

// Superwall's purchase controller, delegating all money movement to
// RevenueCat — the official integration (superwall.com/docs/ios/guides/
// using-revenuecat), same file to spare the hand-maintained pbxproj a
// source entry. Superwall renders the paywall; RevenueCat completes the
// purchase; syncSubscriptionStatus streams RC entitlements into Superwall
// so its gating always agrees with the "Pro" entitlement.
final class RCPurchaseController: PurchaseController {
    func syncSubscriptionStatus() {
        assert(Purchases.isConfigured, "Configure RevenueCat first.")
        Task {
            for await customerInfo in Purchases.shared.customerInfoStream {
                let entitlements = customerInfo.entitlements
                    .activeInCurrentEnvironment.keys.map { Entitlement(id: $0) }
                await MainActor.run { [entitlements] in
                    Superwall.shared.subscriptionStatus = .active(Set(entitlements))
                }
            }
        }
    }

    func purchase(product: SuperwallKit.StoreProduct) async -> PurchaseResult {
        do {
            guard let sk2Product = product.sk2Product else {
                return .failed(NSError(
                    domain: "Konvo", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "no SK2 product"]))
            }
            let storeProduct = RevenueCat.StoreProduct(sk2Product: sk2Product)
            let result = try await Purchases.shared.purchase(product: storeProduct)
            return result.userCancelled ? .cancelled : .purchased
        } catch let error as ErrorCode {
            return error == .paymentPendingError ? .pending : .failed(error)
        } catch {
            return .failed(error)
        }
    }

    func restorePurchases() async -> RestorationResult {
        do {
            _ = try await Purchases.shared.restorePurchases()
            return .restored
        } catch {
            return .failed(error)
        }
    }
}

@objc(KonvoStore)
public class KonvoStore: NSObject, WKScriptMessageHandler {
    private static let purchaseController = RCPurchaseController()
    // Public SDK keys (safe to embed). Lazily configured once, before any
    // use. Superwall rides RevenueCat via the purchase controller above;
    // identify with RC's anonymous id so both dashboards and PostHog join
    // on the same user without Konvo ever having accounts.
    // Personal build: with reporting off, none of the three SDKs is set up,
    // so the app never introduces itself to the original project's
    // RevenueCat, Superwall or UserJot accounts. Everything that needs them
    // is refused in run() and the anonymous id comes from appUserID below.
    private static let configureOnce: Void = {
        guard KonvoShared.reportingEnabled else { return }
        Purchases.logLevel = .warn
        Purchases.configure(withAPIKey: "appl_ghuOElWpSeJyXhbJcOKQpQoRSsQ")
        Superwall.configure(
            apiKey: "pk_qgUOhtAwezkyYCcEJ8kT_",
            purchaseController: purchaseController)
        purchaseController.syncSubscriptionStatus()
        Superwall.shared.identify(userId: Purchases.shared.appUserID)
        // UserJot (Sep 1): the feedback board, presented natively because
        // Instagram's CSP would block their web widget inside the page.
        // Same anonymous id as the two above, so a post joins PostHog.
        DispatchQueue.main.async {
            UserJot.setup(projectId: userJotProject)
            UserJot.identify(userId: Purchases.shared.appUserID)
        }
    }()

    // UserJot dashboard > Settings > Login > Secrets > Project ID.
    private static let userJotProject = "cmthvmiur00u90kmt3vple0uu"

    // iOS pins a form accessory bar (the ^ v Done strip) above every
    // keyboard in a WKWebView. No public API removes it; the accepted
    // App-Store-safe technique is a runtime subclass of the WKContent view
    // whose inputAccessoryView answers nil. Patched once, on the first
    // bridge message - the bundled onboarding tracks s1 at launch, long
    // before any keyboard (earliest: Instagram's login form) can appear.
    // Instagram's mobile web renders everything smaller than their native
    // app - text, avatars, row heights, the compose bar. Page zoom scales
    // the whole layout at once, which is what "match the native app" means;
    // bumping font-size selector by selector only makes text bigger inside
    // boxes that stayed small.
    // Sizing lives in the cage's viewport override, NOT here. pageZoom
    // scales rendered pixels without reflowing the layout, so the page
    // grew wider than the screen and could be panned around. Narrowing the
    // viewport instead makes Instagram lay out in fewer CSS pixels, which
    // the screen then scales up: same "bigger", but it always fits.
    private static func applyZoom(_ webView: WKWebView) {
        if webView.pageZoom != 1 { webView.pageZoom = 1 }
    }

    private static var accessoryKilled = false
    private static func killAccessoryBar(_ webView: WKWebView) {
        guard !accessoryKilled else { return }
        for sub in webView.scrollView.subviews
        where NSStringFromClass(type(of: sub)).hasPrefix("WKContent") {
            let base: AnyClass = type(of: sub)
            let name = "KonvoNoAccessory_\(NSStringFromClass(base))"
            let patched: AnyClass
            if let existing = NSClassFromString(name) {
                patched = existing
            } else if let fresh = objc_allocateClassPair(base, name, 0) {
                let sel = #selector(getter: UIResponder.inputAccessoryView)
                let imp = imp_implementationWithBlock(
                    { (_: Any) -> UIView? in nil } as @convention(block) (Any) -> UIView?)
                class_addMethod(fresh, sel, imp, "@@:")
                objc_registerClassPair(fresh)
                patched = fresh
            } else {
                return
            }
            object_setClass(sub, patched)
        }
        // Set regardless: retrying this walk on every single
        // bridge message bought nothing.
        accessoryKilled = true
    }

    // WKWebView re-insets the page when the keyboard appears but not when
    // it changes height (text -> emoji swap), which left the taller emoji
    // keyboard covering Instagram's compose bar. Poke the page with resize
    // events on every keyboard frame change so Instagram re-anchors it,
    // and remember where the keyboard's top edge is - the tap-to-dismiss
    // gesture below needs it.
    private static var keyboardNudgeInstalled = false
    private static var keyboardTop: CGFloat = .greatestFiniteMagnitude
    private static var resizeWork: DispatchWorkItem?
    private static func installKeyboardNudge(_ webView: WKWebView) {
        guard !keyboardNudgeInstalled else { return }
        keyboardNudgeInstalled = true
        NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardDidChangeFrameNotification,
            object: nil, queue: .main
        ) { [weak webView] note in
            let was = Self.keyboardTop
            if let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                as? NSValue)?.cgRectValue {
                Self.keyboardTop = frame.minY
            }
            // Coalesced: keyboardDidChangeFrame fires continuously while a
            // finger drags the keyboard away, and each dispatch relayouts
            // the whole thread.
            Self.resizeWork?.cancel()
            let work = DispatchWorkItem { [weak webView] in
                webView?.evaluateJavaScript(
                    "window.visualViewport&&window.visualViewport"
                        + ".dispatchEvent(new Event('resize'));"
                        + "window.dispatchEvent(new Event('resize'))",
                    completionHandler: nil)
            }
            Self.resizeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            // A KEYBOARD THAT GREW (text -> emoji) is not re-inset by
            // WebKit: the page keeps the short keyboard's offset and the
            // compose bar ends up hidden behind the tall one. Scroll by the
            // growth - exactly the flick that fixed it by hand.
            // ponytail: moves the webview's own scroll view; if Instagram
            // ever composes inside an inner scroller this needs the focused
            // element's scroll parent instead.
            // Resizing the PAGE for the keyboard is reverted, deliberately.
            // Growing the bottom safe-area inset did put the compose bar
            // above the emoji keyboard - and it re-laid out the whole thread
            // on every keyboard frame notification, which iOS fires
            // continuously through swipes and interactive dismissals. The
            // result was distortion mid-swipe, a black flash on dismiss, and
            // general lag in chats: a structural bug traded for a cosmetic
            // one. Build 41 was better, and this is build 41's behaviour.
            //
            // The emoji keyboard covering the compose bar is a known,
            // narrow, cosmetic issue. It stays until there is a fix that
            // does not touch layout on every frame.
            let grew = was - Self.keyboardTop
            guard was < UIScreen.main.bounds.height - 1, grew > 1 else { return }
            webView?.evaluateJavaScript(
                "var a=document.activeElement;"
                    + "if(a&&a.scrollIntoView)a.scrollIntoView({block:'nearest'})",
                completionHandler: nil)
        }
    }

    // Native gestures for an app-like feel. Edge-swipe drives Instagram's
    // own back navigation (thread -> inbox only; at the inbox, back would
    // walk into the login chain). Tap-anywhere dismisses the keyboard, but
    // only above the compose row so a tap into the text bar or the emoji
    // panel never kills typing.
    // ponytail: the compose row is a 96pt geometry allowance, not DOM
    // truth; grows a cage-patch selector if Instagram's layout shifts.
    fileprivate static var route = "other"
    // True while the back-swipe owns the screen, so the push animation
    // never fires on the route change the gesture itself caused.
    fileprivate static var swiping = false
    // Set when a swipe commits: the navigation it triggers reports back
    // through JS a few hundred ms later, and that report must not animate.
    fileprivate static var swipeSettleUntil: Date = .distantPast

    // Opening a thread is a push, not a cut: the inbox holds the screen
    // while Instagram renders, then the thread slides in from the right
    // over it with the inbox easing back, the way a navigation controller
    // does it. Without this the tap lands on a blank frame and snaps.
    // ponytail: 1.2s cap if the settled signal never arrives.
    // The screens behind the current one, newest last - a navigation stack
    // of pictures. The back-swipe reveals the top of this stack, which is
    // why going back from a profile lands on the chat that opened it and
    // not on the inbox.
    // ponytail: capped at 5; deeper than that nobody swipes back through.
    fileprivate static var snapStack: [UIView] = []
    // The current screen, captured while it was idle - see pushIntoThread.
    fileprivate static var settledSnap: UIView?
    // When settledSnap was refreshed by a raw tap; fresh beats live pixels.
    fileprivate static var tapSnapAt = Date.distantPast
    private static var firstNavDone = false

    // Five full-screen snapshots is 55-75MB on a modern iPhone, held for
    // the life of the process. That is memory pressure we were creating
    // ourselves - and pressure is what kills the web content process, which
    // is why the reload recovery below exists. Give it all back the moment
    // iOS asks, or when the app leaves the screen.
    private static var purgeInstalled = false
    private static func installSnapshotPurge() {
        guard !purgeInstalled else { return }
        purgeInstalled = true
        for name: NSNotification.Name in [
            UIApplication.didReceiveMemoryWarningNotification,
            UIApplication.didEnterBackgroundNotification,
        ] {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { _ in
                snapStack.forEach { $0.removeFromSuperview() }
                snapStack.removeAll()
                settledSnap = nil
            }
        }
    }

    // Prepared once and reused: a freshly allocated generator spins the
    // Taptic Engine up synchronously, and it was being allocated on the
    // exact frame the swipe animation starts.
    fileprivate static let haptic = UIImpactFeedbackGenerator(style: .light)

    fileprivate static func pushIntoThread(
        _ webView: WKWebView, back: Bool = false
    ) {
        // Prefer the picture taken when the screen last went quiet: the
        // FIRST snapshotView of a session comes back empty (the web
        // content process has not replicated its layer tree yet), which is
        // why the first chat you opened after launch slid in over black.
        // It is also free here - no synchronous capture on the tap frame.
        // The stored idle snapshot is only right for the FIRST navigation
        // of a session, where a live capture comes back empty. After that
        // it is stale the moment the user scrolls, so take live pixels.
        // A tap snapshot under a second old is the screen being left,
        // guaranteed pre-navigation; live pixels by now can already be the
        // destination mid-render. Older than that, live pixels win - a
        // stored picture goes stale the moment the user scrolls.
        let tapFresh = Date().timeIntervalSince(tapSnapAt) < 1.0
        let live = (firstNavDone && !tapFresh)
            ? webView.snapshotView(afterScreenUpdates: false) : nil
        guard let host = webView.superview,
              let current = live ?? settledSnap
                ?? webView.snapshotView(afterScreenUpdates: false)
        else { return }
        firstNavDone = true
        settledSnap = nil
        // Forward: the screen being left goes on the stack. Back: the
        // screen being returned to comes off it.
        if back {
            _ = snapStack.popLast()
            current.frame = webView.frame
            current.isUserInteractionEnabled = false
            host.addSubview(current)
            UIView.animate(
                withDuration: 0.2, delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                current.transform =
                    CGAffineTransform(translationX: webView.bounds.width, y: 0)
            } completion: { _ in
                current.transform = .identity
                current.removeFromSuperview()
            }
            return
        }
        let under: UIView
        if true {
            under = current
            snapStack.append(current)
            if snapStack.count > 5 { snapStack.removeFirst() }
        }
        under.frame = webView.frame
        under.transform = .identity
        under.alpha = 1
        under.isUserInteractionEnabled = false
        host.insertSubview(under, belowSubview: webView)
        let width = webView.bounds.width * (back ? -1 : 1)
        webView.transform = CGAffineTransform(translationX: width, y: 0)
        var started = false
        let slide = {
            if started { return }
            started = true
            UIView.animate(
                withDuration: 0.2, delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                webView.transform = .identity
                under.transform = CGAffineTransform(translationX: -width * 0.3, y: 0)
            } completion: { _ in
                under.transform = .identity
                under.removeFromSuperview()
            }
        }
        // Instantly. Any wait at all - even a quarter second capped on the
        // destination painting - reads as the app hesitating after a tap.
        // An unpainted destination shows the page's own background colour
        // (set from the "bg" command), not black.
        slide()
    }

    private final class KonvoGestures: NSObject, UIGestureRecognizerDelegate {
        weak var webView: WKWebView?
        // The interactive back-swipe, double-buffered like a real
        // navigation controller: a snapshot of the thread rides the
        // finger, and what it reveals is the standing INBOX snapshot -
        // never the live page, which spends ~300ms mid-render after
        // history.back() and looks like a glitch. Everything is decided
        // synchronously from the cage's route reports, so the slide
        // engages the frame the finger moves; navigation fires exactly
        // once, at commit, so a cancelled swipe never touches the thread.
        // ponytail: 0.45s settle grace is a guess by eye; tune on device.
        private var snap: UIView?
        private var under: UIView?
        @objc func edgeBack(_ g: UIScreenEdgePanGestureRecognizer) {
            guard let wv = webView else { return }
            let x = max(0, g.translation(in: wv).x)
            switch g.state {
            case .began:
                // Any screen that is not the inbox can be swiped back -
                // threads, profiles, posts. The inbox is the floor: back
                // from there is Instagram's login chain.
                guard KonvoStore.route != "inbox", snap == nil,
                      let s = wv.snapshotView(afterScreenUpdates: false)
                else { return }
                // What the drag reveals: the screen underneath this one on
                // the stack - the chat that opened this profile, not
                // whatever the inbox happened to look like. Popped only if
                // the swipe commits.
                let u = KonvoStore.snapStack.last ?? {
                    let v = UIView()
                    v.backgroundColor = .systemBackground
                    return v
                }()
                u.frame = wv.frame
                u.alpha = 1
                u.isUserInteractionEnabled = false
                wv.superview?.addSubview(u)
                under = u
                s.frame = wv.frame
                s.layer.shadowColor = UIColor.black.cgColor
                s.layer.shadowOpacity = 0.25
                s.layer.shadowRadius = 8
                s.layer.shadowOffset = CGSize(width: -4, height: 0)
                wv.superview?.addSubview(s)
                snap = s
                KonvoStore.swiping = true
                KonvoStore.haptic.prepare()
                // Keyboard drops as the slide starts, like native; its
                // re-layout happens under the snapshot, invisible.
                wv.endEditing(true)
            case .changed:
                snap?.frame.origin.x = x
            case .ended, .cancelled, .failed:
                // swiping stays true until this gesture's own animation is
                // done: its history.back() fires a popstate, and the nav
                // handler must not animate on top of the slide in flight.
                guard let s = snap else { KonvoStore.swiping = false; return }
                let u = under
                snap = nil
                under = nil
                let commit = x > wv.bounds.width * 0.3
                    || g.velocity(in: wv).x > 600
                if commit {
                    // The small confirmation buzz a native back-swipe has.
                    if !UserDefaults.standard.bool(forKey: "konvoHapticsDisabled") { KonvoStore.haptic.impactOccurred() }
                    KonvoStore.swipeSettleUntil = Date().addingTimeInterval(1.2)
                    // The revealed screen is now the current one.
                    if !KonvoStore.snapStack.isEmpty { KonvoStore.snapStack.removeLast() }
                    // Navigate now, once; the thread slides off and the
                    // inbox picture holds the frame until the live inbox
                    // reports settled, then a quick fade lands on a
                    // FINISHED page - a timer here always guessed wrong.
                    // ponytail: 1.5s cap if the settle signal never comes.
                    wv.evaluateJavaScript(
                        "if(!/^\\/direct\\/(inbox)?\\/?$/.test(location.pathname))"
                            + "history.back()",
                        completionHandler: nil)
                    UIView.animate(
                        withDuration: 0.18, delay: 0, options: .curveEaseOut
                    ) {
                        s.frame.origin.x = wv.bounds.width
                    } completion: { _ in
                        s.removeFromSuperview()
                        KonvoStore.swiping = false
                        // Nothing held. The inbox reorders the instant you
                        // send a message, so any picture we keep differs
                        // from the live page and the swap reads as a jump.
                        // Show the real inbox straight away, mid-render or
                        // not - a page finishing its paint looks like a
                        // page loading; a screen swapping under you looks
                        // like a bug.
                        u?.removeFromSuperview()
                    }
                } else {
                    // Nothing was navigated: pure animation, the thread
                    // underneath never moved.
                    UIView.animate(withDuration: 0.16) {
                        s.frame.origin.x = 0
                    } completion: { _ in
                        s.removeFromSuperview()
                        u?.removeFromSuperview()
                        KonvoStore.swiping = false
                    }
                }
            default: break
            }
        }
        @objc func tapDismiss(_ g: UITapGestureRecognizer) {
            guard let wv = webView else { return }
            // The screen as it stands ON the tap frame, before Instagram's
            // router paints anything. The nav report lands ~80ms after the
            // tap (device log, Aug 7), and a snapshot taken then catches
            // the destination mid-render - headerless, pre-zoom - which
            // the next back-swipe then reveals as a garbled "inbox".
            if let s = wv.snapshotView(afterScreenUpdates: false) {
                s.frame = wv.frame
                KonvoStore.settledSnap = s
                KonvoStore.tapSnapAt = Date()
            }
            guard KonvoStore.keyboardTop < UIScreen.main.bounds.height,
                  g.location(in: nil).y < KonvoStore.keyboardTop - 96
            else { return }
            // A tap ON a text field or a control is not a tap away from the
            // keyboard. Dismissing there ate the second tap iOS uses to show
            // Paste, closed the keyboard on every field above the composer
            // (login, search), and on an iPhone SE's short screen took the
            // note reply's Send button with it: the keyboard dropped, the
            // sheet moved, and the tap never reached Send (Sep 29). Only a
            // tap on plain content dismisses; a message bubble counts as
            // plain content, as in the native app. Ask the page what is
            // under the finger; CSS zoom on threads can shift coordinates,
            // so both readings are checked.
            let p = g.location(in: wv)
            let js = "(function(x,y){var z=parseFloat(document.documentElement.style.zoom)||1;" +
                "function keep(e){var c=e&&e.closest&&e.closest('input,textarea,select,button,a,label," +
                "[contenteditable=\"\"],[contenteditable=\"true\"],[role=\"textbox\"],[role=\"button\"]," +
                "[role=\"link\"],[role=\"menuitem\"],[role=\"switch\"],[role=\"checkbox\"]');" +
                "return !!c&&c.getAttribute('aria-label')!=='Double tap to like'}" +
                "return keep(document.elementFromPoint(x,y))||keep(document.elementFromPoint(x/z,y/z))})" +
                "(\(p.x),\(p.y))"
            wv.evaluateJavaScript(js) { [weak wv] result, _ in
                if (result as? Bool) != true { wv?.endEditing(true) }
            }
        }
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }
    private static let gestures = KonvoGestures()
    private static var gesturesInstalled = false
    private static func installGestures(_ webView: WKWebView) {
        guard !gesturesInstalled else { return }
        gesturesInstalled = true
        gestures.webView = webView
        let edge = UIScreenEdgePanGestureRecognizer(
            target: gestures, action: #selector(KonvoGestures.edgeBack(_:)))
        edge.edges = .left
        edge.delegate = gestures
        webView.addGestureRecognizer(edge)
        let tap = UITapGestureRecognizer(
            target: gestures, action: #selector(KonvoGestures.tapDismiss(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = gestures
        webView.addGestureRecognizer(tap)
    }

    // iOS reclaims the webview's content process under memory pressure and
    // WKWebView then renders a dead white page on foreground. wry's
    // navigation delegate does not implement the termination callback, so
    // add it at runtime: reload immediately and the boot overlay covers
    // the recovery - reopening the app just works. If a future wry ships
    // its own handler, the class_getInstanceMethod guard leaves it alone.
    private static var terminationRecoveryInstalled = false
    private static func installTerminationRecovery(_ webView: WKWebView) {
        guard !terminationRecoveryInstalled,
              let delegate = webView.navigationDelegate else { return }
        terminationRecoveryInstalled = true
        let cls: AnyClass = type(of: delegate)
        let sel = #selector(
            WKNavigationDelegate.webViewWebContentProcessDidTerminate(_:))
        guard class_getInstanceMethod(cls, sel) == nil else { return }
        let imp = imp_implementationWithBlock(
            { (_: Any, wv: WKWebView) in wv.reload() }
                as @convention(block) (Any, WKWebView) -> Void)
        class_addMethod(cls, sel, imp, "v@:@")
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        _ = Self.configureOnce
        guard
            let body = message.body as? [String: Any],
            let cmd = body["cmd"] as? String,
            let id = body["id"] as? Int,
            let webView = message.webView
        else { return }
        Self.installSnapshotPurge()
        Self.applyZoom(webView)
        Self.killAccessoryBar(webView)
        Self.installKeyboardNudge(webView)
        Self.installTerminationRecovery(webView)
        Self.installGestures(webView)
        // Only pages we host may talk to purchases or analytics. The webview
        // shows instagram.com and the bundled onboarding page; Meta's login
        // chain hops to other Meta domains and reCAPTCHA, and none of those
        // get a purchase sheet or an event stream.
        let host = message.frameInfo.securityOrigin.host
        guard message.frameInfo.isMainFrame,
              Self.isInstagram(host) || host == "localhost" || host.isEmpty
        else { return }

        let productId = body["productId"] as? String ?? ""

        if cmd == "shellState" {
            if let data = productId.data(using: .utf8),
               let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                KonvoShell.active?.update(state)
            }
            return
        }
        if cmd == "shellAccounts" {
            KonvoShell.active?.showAccounts()
            return
        }

        // Fire-and-forget appearance switch: the bundled onboarding runs
        // pinned Light (set at startup in Rust); "dark" pins the S5-S7
        // impact stretch; "auto" hands the app to the phone. The value
        // rides in productId.
        if cmd == "appearance" {
            // "light" pins the funnel design, "dark" pins the S5-S7 impact
            // stretch, "blue" is the full-bleed pact screen, "auto" hands
            // the app to the phone. Blue takes the dark style so the status
            // bar draws white over it.
            let blue = productId == "blue"
            // "black" (Sep 1) is the sign-in sheet: the band above
            // Instagram's page is the dark Konvo page the sheet rose over,
            // the clock draws white, and the page itself is held Light so
            // the sheet stays a light sheet whatever the phone prefers.
            let black = productId == "black"
            let style: UIUserInterfaceStyle =
                productId == "light" ? .light
                : (productId == "dark" || blue || black) ? .dark
                : .unspecified
            // Remembered across launches: lib.rs pins Light at startup only
            // while the funnel is unfinished. Only "auto" means done.
            UserDefaults.standard.set(productId == "auto", forKey: "konvoFunnelDone")
            DispatchQueue.main.async {
                let root = webView.window?.rootViewController
                root?.overrideUserInterfaceStyle = style
                webView.overrideUserInterfaceStyle = black ? .light : .unspecified
                if let root, black || Self.sheetBand != nil {
                    Self.band(in: root, over: webView).isHidden = !black
                }
                // The letterbox above and below the safe-area-pinned webview
                // is the root view; CSS cannot reach it, so a screen that
                // must fill the whole phone has to say so through here.
                // Explicit black/white, not .systemBackground: in this
                // hierarchy that resolves to the elevated dark grey
                // (#1C1C1E) and framed the pure-black wall with grey bands
                // above and below (device, Sep 1). The wall and Instagram's
                // dark theme are #000, light is #fff.
                let bg: UIColor = blue
                    ? UIColor(red: 10 / 255, green: 92 / 255, blue: 240 / 255, alpha: 1)
                    : black ? UIColor(white: 0.97, alpha: 1)  // the sheet's toolbar grey, under the home indicator
                    : UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
                root?.view.backgroundColor = bg
                webView.backgroundColor = bg
                webView.scrollView.backgroundColor = bg
            }
            return
        }

        // DM links open in the in-app Safari sheet, like Instagram's own
        // browser: swipe it away and the chat is still there. http(s)
        // only - SFSafariViewController traps on anything else - and only
        // for pages past the host guard above. Fire-and-forget.
        if cmd == "open" {
            if let url = URL(string: productId),
               url.scheme == "http" || url.scheme == "https" {
                DispatchQueue.main.async {
                    let sheet = SFSafariViewController(url: url)
                    webView.window?.rootViewController?
                        .present(sheet, animated: true)
                }
            }
            return
        }

        // Route reports from the cage. "inbox-settled" means the inbox
        // finished rendering (DOM went quiet): refresh the standing
        // snapshot the back-swipe reveals, and release any swipe holding
        // its picture waiting for the crossfade moment.
        if cmd == "route" {
            DispatchQueue.main.async { [weak webView] in
                if productId.hasSuffix("-settled") {
                    // Capture the finished screen now, while nothing is
                    // animating, so the next push has a real picture ready
                    // and never has to snapshot on the tap frame.
                    if let wv = webView,
                       let s = wv.snapshotView(afterScreenUpdates: false) {
                        s.frame = wv.frame
                        Self.settledSnap = s
                    }
                } else {
                    Self.route = productId
                }
            }
            return
        }

        // Navigate from native. The page cannot do this itself: iOS treats a
        // cross-origin navigation to instagram.com as a universal link and
        // opens the installed Instagram app instead, which strands the user
        // outside Konvo having never logged in. Loads issued here are exempt.
        if cmd == "go" {
            if let url = URL(string: productId),
               Self.isInstagram(url.host ?? "") {
                DispatchQueue.main.async { [weak webView] in
                    webView?.load(URLRequest(url: url))
                }
            }
            return
        }

        // The page's own background colour, painted onto the native
        // letterbox the webview cannot reach. Fire-and-forget.
        if cmd == "bg" {
            let nums = productId.components(
                separatedBy: CharacterSet(charactersIn: "rgba(), ")
            ).compactMap(Double.init)
            guard nums.count >= 3 else { return }
            let color = UIColor(
                red: nums[0] / 255, green: nums[1] / 255, blue: nums[2] / 255,
                alpha: nums.count > 3 ? nums[3] : 1)
            guard (nums.count > 3 ? nums[3] : 1) > 0.01 else { return }
            DispatchQueue.main.async { [weak webView] in
                guard let wv = webView else { return }
                wv.window?.rootViewController?.view.backgroundColor = color
                wv.backgroundColor = color
                wv.scrollView.backgroundColor = color
            }
            return
        }

        // Every SPA navigation animates the same way, wherever it goes:
        // forward slides in from the right, back from the left. The
        // back-swipe owns its own animation, so it opts out.

        if cmd == "nav" {
            DispatchQueue.main.async { [weak webView] in
                // After a swipe commits, exactly ONE report - the swipe's
                // own round-trip, whatever navFor calls it - is swallowed,
                // then the window closes. A blanket 1.2s window ate the
                // "push" of every chat tapped within a second of a
                // back-swipe, which is how an inbox is actually used
                // (device log, Aug 7). Checked before the swiping guard:
                // the round-trip usually lands mid-slide, and it must
                // consume the window even then.
                guard let wv = webView else { return }
                if Date() < Self.swipeSettleUntil {
                    Self.swipeSettleUntil = .distantPast
                    return
                }
                guard !Self.swiping else { return }
                if productId == "push-silent" {
                    // Stack it without animating: the back-swipe still
                    // needs a picture of the screen underneath.
                    if let s = wv.snapshotView(afterScreenUpdates: false) {
                        s.frame = wv.frame
                        Self.snapStack.append(s)
                        if Self.snapStack.count > 5 { Self.snapStack.removeFirst() }
                    }
                    return
                }
                Self.pushIntoThread(wv, back: productId == "pop")
            }
            return
        }

        // The native app's little tap when a message sends. Fire-and-forget.
        if cmd == "haptic" {
            DispatchQueue.main.async {
                if !UserDefaults.standard.bool(forKey: "konvoHapticsDisabled") { KonvoStore.haptic.impactOccurred() }
            }
            return
        }

        // Fire-and-forget funnel event. Never blocks, never replies.
        if cmd == "track" {
            if let event = body["event"] as? String {
                Self.track(event, body["props"] as? [String: Any] ?? [:])
            }
            return
        }

        // Session insurance (Aug 17): WebKit writes cookies to disk lazily,
        // and a force-quit soon after signing in can lose the Instagram
        // session before it ever reaches disk. A tester relogged on every
        // launch because of it. The page asks for a snapshot once the
        // inbox settles, and asks for it back when a launch finds the
        // session gone. These need the webView, so they answer here
        // instead of run().
        if cmd == "cookieSave" || cmd == "cookieRestore" {
            let wantsRestore = cmd == "cookieRestore"
            let epoch = Self.sessionEpoch
            Task { @MainActor in
                await Self.acquireSession()
                defer { Self.releaseSession() }
                guard epoch == Self.sessionEpoch else {
                    webView.evaluateJavaScript("window.__konvoStoreReply(\(id), {ok:false,restored:false,n:0})", completionHandler: nil)
                    return
                }
                let store = webView.configuration.websiteDataStore.httpCookieStore
                var reply: [String: Any]
                if wantsRestore {
                    if !Self.cookieRestoreSpent,
                       !UserDefaults.standard.bool(forKey: Self.addingKey),
                       let saved = Self.readCookieSnapshot(), !saved.isEmpty {
                        // Once per launch: a genuine logout would restore
                        // cookies Instagram already killed server-side,
                        // land back on login, and must not loop.
                        Self.cookieRestoreSpent = true
                        for c in saved { await store.setCookie(c) }
                        reply = ["restored": true, "n": saved.count]
                    } else {
                        reply = ["restored": false]
                    }
                } else {
                    let ig = await Self.igCookies(store)
                    // The page sends {username, pic} for the switcher.
                    let meta = productId.data(using: .utf8)
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) }
                        as? [String: Any] ?? [:]
                    if let expected = meta["userId"] as? String,
                       expected != (ig.first(where: { $0.name == "ds_user_id" })?.value ?? "") {
                        webView.evaluateJavaScript("window.__konvoStoreReply(\(id), {ok:false,n:0})", completionHandler: nil)
                        return
                    }
                    Self.writeCookieSnapshot(ig)
                    Self.saveAccount(ig, meta: meta)
                    if ig.contains(where: { $0.name == "sessionid" }) {
                        UserDefaults.standard.removeObject(forKey: Self.addingKey)
                        UserDefaults.standard.removeObject(forKey: "konvoPreviousAccount")
                    }
                    reply = ["ok": true, "n": ig.count]
                }
                let json: String
                if let data = try? JSONSerialization.data(withJSONObject: reply),
                   let text = String(data: data, encoding: .utf8) {
                    json = text
                } else {
                    json = "null"
                }
                webView.evaluateJavaScript(
                    "window.__konvoStoreReply(\(id), \(json))",
                    completionHandler: nil)
            }
            return
        }

        Task { @MainActor in
            let reply: [String: Any]
            if cmd.hasPrefix("account") {
                reply = await Self.accountCommand(cmd, productId, webView)
            } else {
                reply = await Self.run(cmd, productId)
            }
            let json: String
            if let data = try? JSONSerialization.data(withJSONObject: reply),
               let text = String(data: data, encoding: .utf8) {
                json = text
            } else {
                json = "null"
            }
            webView.evaluateJavaScript(
                "window.__konvoStoreReply(\(id), \(json))", completionHandler: nil)
        }
    }

    // The cookie snapshot lives in Application Support, never leaves the
    // device, and never touches analytics. Restored cookies lose their
    // HttpOnly flag (no public property key for it); Instagram reissues
    // proper ones on the next response.
    static var cookieRestoreSpent = false
    static let cookieFile: URL = {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("konvo-session.plist")
    }()

    static func cookieRows(_ cookies: [HTTPCookie]) -> [[String: Any]] {
        cookies.map { c -> [String: Any] in
            var r: [String: Any] = ["n": c.name, "v": c.value,
                                    "d": c.domain, "p": c.path,
                                    "s": c.isSecure, "h": c.isHTTPOnly]
            if let e = c.expiresDate { r["e"] = e }
            return r
        }
    }

    // Session cookies at rest: readable after the first unlock so the
    // background badge check still runs, never before it (Sep 3).
    static func writeProtected(_ plist: Any, to url: URL) {
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0) {
            try? data.write(to: url,
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // Live Instagram sessions stay on this phone: never in an
            // iCloud or computer backup (restoring one means signing in
            // again). Set after every write; an atomic write replaces the
            // file and the flag with it.
            var u = url
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? u.setResourceValues(rv)
        }
    }

    static func writeCookieSnapshot(_ cookies: [HTTPCookie]) {
        writeProtected(cookieRows(cookies), to: cookieFile)
    }

    static func readCookieSnapshot() -> [HTTPCookie]? {
        guard let data = try? Data(contentsOf: cookieFile),
              let rows = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [[String: Any]]
        else { return nil }
        return cookies(fromRows: rows)
    }

    static func cookies(fromRows rows: [[String: Any]]) -> [HTTPCookie] {
        rows.compactMap { r in
            guard let n = r["n"] as? String, let v = r["v"] as? String,
                  let d = r["d"] as? String, let p = r["p"] as? String
            else { return nil }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: n, .value: v, .domain: d, .path: p,
            ]
            if let e = r["e"] as? Date {
                if e < Date() { return nil }
                props[.expires] = e
            }
            if r["s"] as? Bool == true { props[.secure] = "TRUE" }
            // HttpOnly has no public property key, but "HttpOnly" is honored
            // (verified on macOS: isHTTPOnly false without it, true with it).
            // Without it a restored or switched-in sessionid was readable by
            // page JavaScript. Rows saved before the flag was stored keep
            // sessionid HttpOnly, as Instagram always sets it; ds_user_id
            // must stay readable, the page reads it.
            if r["h"] as? Bool ?? (n == "sessionid") {
                props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            }
            return HTTPCookie(properties: props)
        }
    }

    // ── Accounts (personal build) ────────────────────────────────────
    // Instagram's web session is one set of cookies, so an account here is
    // a saved cookie jar, filed under its ds_user_id. Switching swaps the
    // jar in WebKit's store and reloads the inbox. The standing snapshot
    // above always follows the active account, so the session rescue and
    // the background unread check keep working for whichever one is up.
    // Same protection as the snapshot; never leaves the device.
    static let accountsFile: URL = cookieFile.deletingLastPathComponent()
        .appendingPathComponent("konvo-accounts.plist")
    // Set while a new account signs in (or after signing one out): the
    // login page must not rescue the previous session back into place.
    // Cleared by the first settled inbox, or by switching.
    static let addingKey = "konvoAddingAccount"

    static func readAccounts() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: accountsFile),
              let rows = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [[String: Any]]
        else { return [] }
        return rows
    }

    // instagram.com itself or a subdomain of it. A bare suffix test also
    // matched lookalike hosts (notinstagram.com, evil-instagram.com), which
    // would have been handed the bridge and had their cookies filed into
    // account jars. Cookie domains may carry a leading dot.
    static func isInstagram(_ host: String) -> Bool {
        let h = host.lowercased().hasPrefix(".") ? String(host.lowercased().dropFirst()) : host.lowercased()
        return h == "instagram.com" || h.hasSuffix(".instagram.com")
    }

    @MainActor
    static func igCookies(_ store: WKHTTPCookieStore) async -> [HTTPCookie] {
        await store.allCookies().filter { isInstagram($0.domain) }
    }

    // Files the live jar under its Instagram id; a jar without a session is
    // not an account. An empty username or pic keeps what was stored.
    static func saveAccount(_ ig: [HTTPCookie], meta: [String: Any] = [:]) {
        guard let uid = ig.first(where: { $0.name == "ds_user_id" })?.value,
              !uid.isEmpty, ig.contains(where: { $0.name == "sessionid" })
        else { return }
        var rows = readAccounts()
        let i = rows.firstIndex { $0["id"] as? String == uid }
        var row = i.map { rows[$0] } ?? ["id": uid]
        for key in ["username", "pic"] {
            if let v = meta[key] as? String, !v.isEmpty { row[key] = v }
        }
        row["cookies"] = cookieRows(ig)
        if let i { rows[i] = row } else { rows.append(row) }
        writeProtected(rows, to: accountsFile)
    }

    // accounts: list them. accountSwitch <id>: file the live jar, load
    // that one. accountAdd: file the live jar, empty the store, open
    // Instagram's login. accountRemove <id>: forget it; removing the
    // active one signs this device out of it and moves to the next saved
    // account, or to the login page when none is left.
    @MainActor private static var sessionLocked = false
    @MainActor private static var sessionWaiters: [CheckedContinuation<Void, Never>] = []
    @MainActor static var sessionEpoch = 0
    @MainActor static func acquireSession() async {
        if !sessionLocked { sessionLocked = true; return }
        await withCheckedContinuation { sessionWaiters.append($0) }
    }
    @MainActor static func releaseSession() {
        if sessionWaiters.isEmpty { sessionLocked = false }
        else { sessionWaiters.removeFirst().resume() }
    }

    @MainActor
    static func accountCommand(_ cmd: String, _ arg: String,
                               _ webView: WKWebView) async -> [String: Any] {
        await acquireSession()
        defer { releaseSession() }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let live = await igCookies(store)
        let current = live.first(where: { $0.name == "ds_user_id" })?.value ?? ""
        let defaults = UserDefaults.standard
        var target: [String: Any]?
        var toLogin = false
        switch cmd {
        case "accounts":
            if !defaults.bool(forKey: addingKey) {
                let meta = arg.data(using: .utf8)
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
                saveAccount(live, meta: meta["userId"] as? String == current ? meta : [:])
            }
        case "accountSwitch":
            guard (arg != current || defaults.bool(forKey: addingKey)),
                  let row = readAccounts().first(where: { $0["id"] as? String == arg })
            else { return ["ok": false] }
            saveAccount(live)
            target = row
        case "accountAdd":
            if !defaults.bool(forKey: addingKey) {
                saveAccount(live)
                defaults.set(current, forKey: "konvoPreviousAccount")
            }
            toLogin = true
        case "accountRemove":
            let rest = readAccounts().filter { $0["id"] as? String != arg }
            writeProtected(rest, to: accountsFile)
            if arg == current {
                if let next = rest.first { target = next } else { toLogin = true }
            }
        default:
            return ["ok": false]
        }
        if let target {
            sessionEpoch += 1
            let jar = cookies(fromRows: target["cookies"] as? [[String: Any]] ?? [])
            for c in live { await store.deleteCookie(c) }
            for c in jar { await store.setCookie(c) }
            writeCookieSnapshot(jar)
            defaults.removeObject(forKey: addingKey)
            defaults.removeObject(forKey: "konvoPreviousAccount")
            webView.load(URLRequest(url: URL(string: "https://www.instagram.com/direct/inbox/")!))
        } else if toLogin {
            sessionEpoch += 1
            for c in live { await store.deleteCookie(c) }
            try? FileManager.default.removeItem(at: cookieFile)
            defaults.set(true, forKey: addingKey)
            webView.load(URLRequest(url: URL(string: "https://www.instagram.com/accounts/login/")!))
        }
        let list = readAccounts().map { r -> [String: Any] in
            ["id": r["id"] ?? "", "username": r["username"] ?? "", "pic": r["pic"] ?? ""]
        }
        let moved = target != nil || toLogin
        return ["ok": true, "moved": moved, "current": moved ? "" : current,
                "accounts": list, "adding": defaults.bool(forKey: addingKey),
                "previous": defaults.string(forKey: "konvoPreviousAccount") ?? ""]
    }

    // The free trial a product carries, in days, only when THIS user is
    // still eligible for it (RevenueCat asks the store). nil means the
    // paywall must not describe a trial that will not happen.
    private static func trialDays(_ p: RevenueCat.StoreProduct) async -> Int? {
        guard let intro = p.introductoryDiscount,
              intro.paymentMode == .freeTrial,
              await Purchases.shared
                  .checkTrialOrIntroDiscountEligibility(product: p) == .eligible
        else { return nil }
        let v = intro.subscriptionPeriod.value
        switch intro.subscriptionPeriod.unit {
        case .day: return v
        case .week: return v * 7
        case .month: return v * 30
        case .year: return v * 365
        }
    }

    // Flip to true on a paid developer account with the Screen Time
    // extensions and the Family Controls capability in place.
    static let screenTimeEnabled = false

    static func run(_ cmd: String, _ productId: String) async -> [String: Any] {
        if !KonvoShared.reportingEnabled && sdkCommands.contains(cmd) {
            return ["ok": false, "entitled": entitled()]
        }
        switch cmd {
        // ── The Screen Time cage (locked Aug 16) ──────────────────────
        // Shields the native Instagram app so Konvo is the only window to
        // the messages. The JS wall gates these behind Pro/beta access;
        // the bridge stays policy-free like the rest of the protocol.
        // iOS 16 floor: individual FamilyControls authorization does not
        // exist below it, so 15.x answers unsupported and the offer never
        // renders there.
        case "cageStatus":
            // Personal build (free Apple ID): no Family Controls, so the
            // Screen Time lock is off and the inbox never shows its button.
            if !screenTimeEnabled { return ["supported": false] }
            guard #available(iOS 16.0, *) else { return ["supported": false] }
            // Belt and braces for the pass: if a pass is marked active but
            // its window is long over (the monitor extension should have
            // relocked; maybe it did not run), relock here on the next
            // Konvo launch. The window is per pass length, not one
            // constant tuned for the longest pass.
            if cageDefaults.bool(forKey: KonvoShared.keyPassActive) {
                let last = max(Self.passesUsedToday() - 1, 0)
                let length = PassPolicy.lengthsMinutes[
                    min(last, PassPolicy.perDay - 1)]
                if Date().timeIntervalSince1970
                    - cageDefaults.double(forKey: KonvoShared.keyPassStart)
                    > PassPolicy.backstopSeconds(for: length) {
                    _ = cageApply()
                    cageDefaults.set(false, forKey: KonvoShared.keyPassActive)
                }
            }
            return [
                "supported": true,
                "authorized": AuthorizationCenter.shared.authorizationStatus == .approved,
                "picked": (storedCageSelection().map(cageCount) ?? 0) > 0,
                "active": UserDefaults.standard.bool(forKey: cageActiveKey),
                "passAvailable": Self.passesUsedToday() < PassPolicy.perDay,
                "passMins": PassPolicy.minutes(
                    afterUsed: Self.passesUsedToday()) ?? 0,
                "passesLeft": max(PassPolicy.perDay - Self.passesUsedToday(), 0),
            ]
        case "cagePass":
            guard #available(iOS 16.0, *) else { return ["granted": false] }
            return cagePassStart()
        case "cageAuthorize":
            guard #available(iOS 16.0, *) else { return ["authorized": false] }
            do {
                try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
                return ["authorized": true]
            } catch {
                return ["authorized": false]
            }
        case "cagePick":
            guard #available(iOS 16.0, *) else { return ["count": 0] }
            return ["count": await cagePick()]
        case "cageOn":
            guard #available(iOS 16.0, *) else { return ["active": false] }
            return ["active": cageApply()]
        case "cageOff":
            // No user-facing unlock by design; this exists for the one
            // honest reason to lift the shield without deleting Konvo -
            // a lapsed subscription must not hold Instagram hostage.
            guard #available(iOS 16.0, *) else { return ["active": false] }
            cageClear()
            return ["active": false]
        case "feedback":
            // The UserJot board as a sheet over the webview (Sep 1).
            DispatchQueue.main.async { UserJot.showFeedback() }
            return ["ok": true]
        case "entitlements":
            return ["entitled": entitled()]
        case "products":
            // Live localized values (locked decision: never hardcode money).
            // Shapes consumed by pay() in CAGE_SCRIPT. trialDays is present
            // only when this user is actually eligible for the intro trial.
            do {
                let offerings = try await Purchases.shared.offerings()
                guard let current = offerings.current else {
                    return ["ok": false, "error": "no current offering"]
                }
                var out: [String: Any] = ["ok": true]
                let yearly = current.availablePackages.first {
                    $0.storeProduct.productIdentifier == "konvo.pro.yearly" }
                let monthly = current.availablePackages.first {
                    $0.storeProduct.productIdentifier == "konvo.pro.monthly" }
                let lifetime = current.availablePackages.first {
                    $0.storeProduct.productIdentifier == "konvo.pro.lifetime" }
                if let p = yearly?.storeProduct {
                    var d: [String: Any] = ["price": p.localizedPriceString]
                    // Both framings, computed from the live price: the card
                    // shows per-month, other copy can use per-week.
                    if let f = p.priceFormatter {
                        if let s = f.string(from: NSDecimalNumber(decimal: p.price / 52)) {
                            d["perWeek"] = s
                        }
                        if let s = f.string(from: NSDecimalNumber(decimal: p.price / 12)) {
                            d["perMonth"] = s
                        }
                    }
                    // The honest discount vs twelve months of monthly.
                    if let m = monthly?.storeProduct, m.price > 0 {
                        let pct = (1 - p.price / (m.price * 12)) * 100
                        d["savePct"] = Int(
                            NSDecimalNumber(decimal: pct).doubleValue.rounded())
                    }
                    if let days = await trialDays(p) { d["trialDays"] = days }
                    out["yearly"] = d
                }
                if let p = monthly?.storeProduct {
                    var d: [String: Any] = ["price": p.localizedPriceString]
                    if let days = await trialDays(p) { d["trialDays"] = days }
                    out["monthly"] = d
                }
                if let p = lifetime?.storeProduct {
                    out["lifetime"] = ["price": p.localizedPriceString]
                }
                return out
            } catch {
                return ["ok": false, "error": "\(error)"]
            }
        case "purchase":
            do {
                let offerings = try await Purchases.shared.offerings()
                guard let package = offerings.current?.availablePackages.first(
                    where: { $0.storeProduct.productIdentifier == productId })
                else {
                    return ["ok": false, "error": "unknown product"]
                }
                let result = try await Purchases.shared.purchase(package: package)
                if result.userCancelled {
                    return ["ok": false, "cancelled": true]
                }
                let ok = result.customerInfo.entitlements.active["Pro"] != nil
                return ["ok": ok, "entitled": ok]
            } catch {
                if let rcError = error as? RevenueCat.ErrorCode,
                   rcError == .paymentPendingError {
                    // Ask to Buy and the like: the entitlement lands later,
                    // and the launch check in CAGE_SCRIPT picks it up.
                    return ["ok": false, "pending": true]
                }
                return ["ok": false, "error": "\(error)"]
            }
        case "restore":
            let info = try? await Purchases.shared.restorePurchases()
            let ok = info?.entitlements.active["Pro"] != nil
            return ["ok": true, "entitled": ok]
        // ── The invite loop (Sep 1) ──────────────────────────────────
        // Send = the iOS share sheet with the draft and the link, week 1
        // on its completion; claim = the friend's paste sheet at the
        // paywall; inviteStatus = the sender's meter. The site holds
        // handles, RevenueCat ids and counts; the RevenueCat secret key
        // never leaves it.
        case "invite":
            return await inviteShare(productId)
        case "claim":
            return await inviteClaim(mode: productId)
        case "paywall":
            // Superwall placement, raised from CAGE_SCRIPT only when the
            // cage-patch flips {"superwall": true}. Resolves when the sheet
            // is done (bought, closed, skipped, or errored); the JS side
            // reads `entitled` and raises the injected wall as the
            // enforcement floor if the answer is still no.
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                var done = false
                let finish = {
                    if !done { done = true; cont.resume() }
                }
                let handler = PaywallPresentationHandler()
                handler.onDismiss { _, _ in finish() }
                handler.onSkip { _ in finish() }
                handler.onError { _ in finish() }
                Superwall.shared.register(
                    placement: "campaign_trigger", handler: handler
                ) {
                    finish()
                }
            }
            return ["ok": true, "entitled": entitled()]
        case "rcPaywall":
            // RevenueCat's remotely designed paywall for the price step
            // (Sep 1), raised from CAGE_SCRIPT when the cage-patch says
            // {"rcPaywall": true}. No close button: the wall is as hard
            // here as the injected screen. The JS reads `entitled`;
            // anything short of a purchase or restore falls back to the
            // injected price screen, the enforcement floor.
            _ = configureOnce
            guard let offering = try? await Purchases.shared.offerings().current,
                  offering.hasPaywall
            else { return ["ok": false, "result": "no_paywall", "entitled": entitled()] }
            let outcome = await presentRCPaywall(offering)
            var reply: [String: Any] = ["ok": true, "result": outcome.result, "entitled": entitled()]
            if let pid = outcome.productId { reply["productId"] = pid }
            return reply
        case "notify":
            // Asks for notification permission; with a trial length in the
            // argument slot (sent from S14 once the plan is known) it also
            // schedules the "ends in 2 days" reminder two days before the
            // charge. iOS discards requests added without authorization,
            // so the add is gated on the grant. Before Aug 21 the reminder
            // sat at a fixed 12 days, after every trial had already billed.
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(
                options: [.alert, .sound, .badge])) ?? false
            if granted { registerForPush() }
            if granted, let days = Int(productId), days > 2 {
                let content = UNMutableNotificationContent()
                content.title = "Konvo"
                content.body = "Your Konvo trial ends in 2 days. " +
                    "Keep your hours, or cancel anytime in Settings."
                let trigger = UNTimeIntervalNotificationTrigger(
                    timeInterval: TimeInterval(days - 2) * 86400, repeats: false)
                try? await center.add(UNNotificationRequest(
                    identifier: "konvo.trial.reminder",
                    content: content, trigger: trigger))
            }
            return ["ok": true, "granted": granted]
        default:
            return ["ok": false]
        }
    }

    // Personal build: always unlocked. Both the bundled onboarding and the
    // cage ask this one question, so answering yes here skips the quiz and
    // never raises the paywall. RevenueCat is never consulted.
    static func entitled() -> Bool {
        return true
    }

    // The anonymous id events and the pass bookkeeping carry. RevenueCat's
    // when its SDK is set up; otherwise a random id made once on this
    // phone, because Purchases.shared is a fatalError until configured.
    static var appUserID: String {
        if KonvoShared.reportingEnabled { _ = configureOnce; return Purchases.shared.appUserID }
        let d = UserDefaults.standard
        if let id = d.string(forKey: "konvoLocalId") { return id }
        let id = "local:" + UUID().uuidString
        d.set(id, forKey: "konvoLocalId")
        return id
    }

    // Commands that need RevenueCat, Superwall or UserJot. Unreachable in
    // this build (no paywall, invites or feedback board), and refused here
    // so nothing can reach an SDK that was never set up.
    static let sdkCommands: Set<String> = [
        "products", "purchase", "restore", "paywall", "rcPaywall", "invite", "claim", "feedback",
    ]

    // PostHog capture, fire-and-forget. distinct_id is RevenueCat's
    // anonymous app user id so funnels join revenue without any account.
    // Which network carried the event: the stuck-chat reports (Aug 27)
    // were undiagnosable without this one dimension. Kept through the
    // build 74-76 revert - it is detection, not behavior.
    private static var netType = "unknown"
    private static let netMonitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            netType = path.usesInterfaceType(.cellular) ? "cellular"
                : path.usesInterfaceType(.wifi) ? "wifi" : "other"
        }
        m.start(queue: .global(qos: .background))
        return m
    }()
    static func track(_ event: String, _ props: [String: Any]) {
        // distinct_id is RevenueCat's anonymous id, and Purchases.shared is
        // a fatalError until configure() has run. Build 88 tracked from
        // didFinishLaunching (the push hooks) before anything had
        // configured it and died on every open. Configure here, once, so
        // no caller has to remember.
        _ = configureOnce
        _ = netMonitor
        var properties = props
        properties["net"] = netType
        properties["platform"] = "ios"
        // Every event carries the build number: funnels that mixed builds
        // faked drop-offs twice (retired screens, new screens). Filtering
        // by build kills that class; date pins never could.
        properties["build"] =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let payload: [String: Any] = [
            "api_key": KonvoShared.posthogKey,
            "event": event,
            "distinct_id": KonvoStore.appUserID,
            "properties": properties,
        ]
        guard KonvoShared.reportingEnabled,
              let url = URL(string: KonvoShared.posthogCapture),
              let body = try? JSONSerialization.data(withJSONObject: payload)
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        URLSession.shared.dataTask(with: request).resume()
    }

    // ── Unread alerts while closed (Sep 1, option A) ─────────────────
    // iOS wakes the app now and then (Background App Refresh); the check
    // reads the cookie snapshot the settled inbox saved, asks Instagram
    // for the same badge its own web client polls, and posts a local
    // notification when the count rose. Count only, never content, and
    // no server: the only request is the one Instagram's page makes.
    // Cadence is iOS's call (a few times a day, more for daily users);
    // the bg_check events measure it. Option B (a silent-push heartbeat)
    // reuses everything here and only adds the wake-up.
    private static let refreshId = "com.matthewchan.konvo.refresh"
    private static let badgeKey = "konvoUnreadBadge"
    private static var refreshInstalled = false

    // Called from main.mm before UIApplicationMain: BGTaskScheduler wants
    // handlers registered before the launch completes, and Tauri owns
    // the app delegate.
    @objc public static func registerBackgroundRefresh() {
        guard !refreshInstalled else { return }
        refreshInstalled = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: refreshId, using: nil
        ) { task in
            let work = Task {
                await checkUnread(via: "refresh")
                await checkInvites(via: "refresh")
                scheduleRefresh()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
        // Option B (Sep 1): once the app has launched, the push selectors
        // are added to Tauri's delegate and, if notifications were granted
        // before, the device token is refreshed (tokens rotate).
        NotificationCenter.default.addObserver(
            forName: UIApplication.didFinishLaunchingNotification,
            object: nil, queue: .main
        ) { _ in
            installPushHooks()
            Task {
                let status = await UNUserNotificationCenter.current()
                    .notificationSettings().authorizationStatus
                if status == .authorized || status == .provisional { await registerForPush() }
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { _ in
            scheduleRefresh()
            // Leaving the app is when the baseline is right (the inbox was
            // just read) and the one path every build exercises in the
            // field, so these events also prove the fetch works.
            let bg = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
            Task { @MainActor in
                await checkUnread(via: "background")
                await checkInvites(via: "background")
                UIApplication.shared.endBackgroundTask(bg)
            }
        }
    }

    private static func scheduleRefresh() {
        let req = BGAppRefreshTaskRequest(identifier: refreshId)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }

    static func checkUnread(via: String) async {
        _ = configureOnce
        guard let cookies = readCookieSnapshot(),
              cookies.contains(where: { $0.name == "sessionid" })
        else { track("bg_check", ["via": via, "status": "no_session"]); return }
        var req = URLRequest(url: URL(
            string: "https://www.instagram.com/api/v1/direct_v2/get_badge_count/")!)
        req.timeoutInterval = 20
        req.httpShouldHandleCookies = false
        req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                     forHTTPHeaderField: "Cookie")
        req.setValue("936619743392459", forHTTPHeaderField: "X-IG-App-ID")
        if let csrf = cookies.first(where: { $0.name == "csrftoken" })?.value {
            req.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
        }
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("https://www.instagram.com/direct/inbox/", forHTTPHeaderField: "Referer")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) " +
                     "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        guard let result = try? await URLSession.shared.data(for: req) else {
            track("bg_check", ["via": via, "status": "network"]); return
        }
        let (data, resp) = result
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard code == 200, let n = json?["badge_count"] as? Int else {
            track("bg_check", ["via": via, "status": "http_\(code)"]); return
        }
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: badgeKey) as? Int
        defaults.set(n, forKey: badgeKey)
        // The home screen icon carries the unread count, like the native
        // app. Needs the badge permission; without it this does nothing.
        if #available(iOS 16.0, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(n)
        }
        var posted = false
        if via == "refresh" || via == "push", let last, n > last {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            if status == .authorized || status == .provisional {
                let content = UNMutableNotificationContent()
                content.title = "Konvo"
                content.body = n == 1 ? "1 unread conversation" : "\(n) unread conversations"
                content.sound = .default
                try? await center.add(UNNotificationRequest(
                    identifier: "konvo.unread", content: content, trigger: nil))
                posted = true
            }
        }
        track("bg_check", ["via": via, "status": "ok", "badge": n, "posted": posted])
    }

    // ── Option B: the silent-push heartbeat (Sep 1) ──────────────────
    // konvoinstall.com pings every device with an empty push every 15
    // minutes; the phone then runs checkUnread with its own session. The
    // server holds device tokens and nothing else. Tauri (tao) owns the
    // app delegate and implements none of the remote-notification
    // selectors, so they are added to its class at runtime after launch;
    // class_addMethod refuses if a future tao adds them itself, and the
    // push_hooks event says so.
    private static let pushRegisterURL = "https://konvoinstall.com/api/push/register"
    private static var pushHooksInstalled = false

    static func installPushHooks() {
        guard !pushHooksInstalled, let delegate = UIApplication.shared.delegate else { return }
        pushHooksInstalled = true
        let cls: AnyClass = type(of: delegate)
        let onToken: @convention(block) (AnyObject, UIApplication, Data) -> Void = { _, _, data in
            registerPushToken(data.map { String(format: "%02x", $0) }.joined())
        }
        let onFail: @convention(block) (AnyObject, UIApplication, NSError) -> Void = { _, _, err in
            track("push_registered", ["status": "apns_refused", "code": err.code])
        }
        let onPush: @convention(block)
            (AnyObject, UIApplication, NSDictionary, @escaping (UIBackgroundFetchResult) -> Void) -> Void = { _, _, _, done in
            Task { await checkUnread(via: "push"); await checkInvites(via: "push"); done(.newData) }
        }
        let added = [
            class_addMethod(cls, NSSelectorFromString("application:didRegisterForRemoteNotificationsWithDeviceToken:"),
                            imp_implementationWithBlock(onToken), "v@:@@"),
            class_addMethod(cls, NSSelectorFromString("application:didFailToRegisterForRemoteNotificationsWithError:"),
                            imp_implementationWithBlock(onFail), "v@:@@"),
            class_addMethod(cls, NSSelectorFromString("application:didReceiveRemoteNotification:fetchCompletionHandler:"),
                            imp_implementationWithBlock(onPush), "v@:@@@?"),
        ]
        track("push_hooks", ["status": added.allSatisfy { $0 } ? "installed" : "refused"])
    }

    @MainActor static func registerForPush() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    // Development-signed builds (the cable) talk to APNs' sandbox; store
    // and TestFlight builds to production. The embedded profile says which.
    private static var apnsEnvironment: String {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let text = try? String(contentsOfFile: path, encoding: .isoLatin1),
              let range = text.range(of: "aps-environment</key>")
        else { return "production" }
        return text[range.upperBound...].prefix(80).contains("development") ? "sandbox" : "production"
    }

    // Sent when the token changes and at most once a day otherwise: the
    // server only needs to know the token is alive.
    static func registerPushToken(_ hex: String) {
        guard KonvoShared.reportingEnabled else { return }
        let d = UserDefaults.standard
        let same = d.string(forKey: "konvoPushToken") == hex
        let sentAt = d.object(forKey: "konvoPushSent") as? Date ?? .distantPast
        if same && Date().timeIntervalSince(sentAt) < 86400 { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let payload: [String: Any] = ["token": hex, "build": build, "env": apnsEnvironment, "platform": "ios"]
        guard let url = URL(string: pushRegisterURL),
              let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                d.set(hex, forKey: "konvoPushToken"); d.set(Date(), forKey: "konvoPushSent")
            }
            track("push_registered", ["status": err == nil ? "http_\(code)" : "network", "env": apnsEnvironment])
        }.resume()
    }

    // ── RevenueCat Paywalls on the price step (Sep 1) ─────────────────
    @MainActor
    private static func presentRCPaywall(_ offering: RevenueCat.Offering) async -> (result: String, productId: String?) {
        guard let front = frontViewController() else { return ("no_presenter", nil) }
        let bridge = RCPaywallBridge()
        let controller = RevenueCatUI.PaywallViewController(
            offering: offering, displayCloseButton: false,
            dismissRequestedHandler: { controller in
                controller.dismiss(animated: true) { bridge.finish() }
            })
        controller.delegate = bridge
        controller.modalPresentationStyle = .fullScreen
        controller.isModalInPresentation = true
        front.present(controller, animated: true)
        return await withCheckedContinuation { cont in bridge.continuation = cont }
    }

    // Kept alive by the continuation; the controller's delegate is weak.
    private final class RCPaywallBridge: NSObject, RevenueCatUI.PaywallViewControllerDelegate {
        var continuation: CheckedContinuation<(result: String, productId: String?), Never>?
        var result = "dismissed"
        var productId: String?
        func finish() {
            continuation?.resume(returning: (result, productId))
            continuation = nil
        }
        func paywallViewController(_ controller: RevenueCatUI.PaywallViewController,
                                   didFinishPurchasingWith customerInfo: RevenueCat.CustomerInfo) {
            result = "purchased"
            productId = customerInfo.entitlements.active["Pro"]?.productIdentifier
        }
        func paywallViewController(_ controller: RevenueCatUI.PaywallViewController,
                                   didFinishRestoringWith customerInfo: RevenueCat.CustomerInfo) {
            if customerInfo.entitlements.active["Pro"] != nil { result = "restored" }
        }
        func paywallViewController(_ controller: RevenueCatUI.PaywallViewController,
                                   didFailPurchasingWith error: NSError) {
            KonvoStore.track("rc_paywall_error", ["code": error.code])
        }
    }

    // ── The Screen Time cage ──────────────────────────────────────────
    // Apple's picker is the only way to target Instagram - apps cannot
    // name other apps - so the user taps it once and the opaque selection
    // persists here. The shield itself is drawn by the two PlugIns
    // (ShieldConfig / ShieldAction); iOS keeps it up with Konvo closed.
    // Revocation always exists in Settings > Screen Time, so no copy
    // anywhere claims the block is unbreakable.

    private static let cageSelectionKey = KonvoShared.keySelection
    private static let cageActiveKey = "konvoCageActive"
    // App group: the relock extension (KonvoActivityMonitor) reads the
    // selection from here with the app dead. Standard defaults remain the
    // fallback read for installs that stored the selection before the
    // group existed.
    static var cageDefaults: UserDefaults {
        KonvoShared.groupDefaults ?? .standard
    }

    @available(iOS 16.0, *)
    private static var cageStore: ManagedSettingsStore {
        ManagedSettingsStore(named: .init(KonvoShared.cageStoreName))
    }

    @available(iOS 16.0, *)
    private static func storedCageSelection() -> FamilyActivitySelection? {
        guard let data = cageDefaults.data(forKey: cageSelectionKey)
            ?? UserDefaults.standard.data(forKey: cageSelectionKey)
        else { return nil }
        return try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
    }

    @available(iOS 16.0, *)
    private static func cageCount(_ s: FamilyActivitySelection) -> Int {
        s.applicationTokens.count + s.categoryTokens.count + s.webDomainTokens.count
    }

    @available(iOS 16.0, *)
    static func cageApply() -> Bool {
        guard let s = storedCageSelection(), cageCount(s) > 0 else { return false }
        let store = cageStore
        store.shield.applications = s.applicationTokens.isEmpty ? nil : s.applicationTokens
        store.shield.applicationCategories = s.categoryTokens.isEmpty
            ? nil : .specific(s.categoryTokens)
        UserDefaults.standard.set(true, forKey: cageActiveKey)
        return true
    }

    @available(iOS 16.0, *)
    static func cageClear() {
        cageStore.clearAllSettings()
        UserDefaults.standard.set(false, forKey: cageActiveKey)
    }

    private static func dayStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    // The daily passes (reshaped Aug 17 after the relock proved itself):
    // five minutes first, then one spare minute - the user cannot see a
    // countdown inside Instagram, so the spare covers "the relock caught
    // me mid-story". Both relock themselves. Pass length is WALL CLOCK
    // via the schedule warning below; the usage threshold stays
    // registered as a spare but proved unreliable in the field (Aug 17).
    @available(iOS 16.0, *)
    static func passesUsedToday() -> Int {
        let d = cageDefaults
        return d.string(forKey: KonvoShared.keyPassDay) == dayStamp()
            ? d.integer(forKey: KonvoShared.keyPassN) : 0
    }

    @available(iOS 16.0, *)
    @MainActor
    static func cagePassStart() -> [String: Any] {
        let d = cageDefaults
        let used = passesUsedToday()
        guard let mins = PassPolicy.minutes(afterUsed: used) else {
            return ["granted": false, "why": "used"]
        }
        guard let s = storedCageSelection(), cageCount(s) > 0,
              UserDefaults.standard.bool(forKey: cageActiveKey)
        else { return ["granted": false, "why": "nocage"] }
        let store = cageStore
        store.shield.applications = nil
        store.shield.applicationCategories = nil
        d.set(dayStamp(), forKey: KonvoShared.keyPassDay)
        d.set(used + 1, forKey: KonvoShared.keyPassN)
        d.set(true, forKey: KonvoShared.keyPassActive)
        d.set(Date().timeIntervalSince1970, forKey: KonvoShared.keyPassStart)
        let passName = PassPolicy.activityName(afterUsed: used)
        d.set(passName, forKey: KonvoShared.keyPassName)
        // The monitor extension reports its lifecycle to PostHog under the
        // same person; this is how a relock that never fires becomes
        // diagnosable instead of a mystery (first field test, Aug 16).
        d.set(KonvoStore.appUserID, forKey: KonvoShared.keyUid)
        let now = Date()
        let cal = Calendar.current
        // Every number here derives from PassPolicy: the interval keeps a
        // margin over Apple's 15-minute minimum, and warningTime (end
        // minus interval-minus-length) puts intervalWillEndWarning
        // exactly the pass length after start - wall clock, the boundary
        // the field proved reliable while the usage threshold never
        // fired at all (Aug 17).
        let schedule = DeviceActivitySchedule(
            intervalStart: cal.dateComponents(
                [.hour, .minute, .second], from: now),
            intervalEnd: cal.dateComponents(
                [.hour, .minute, .second],
                from: now.addingTimeInterval(
                    Double(PassPolicy.intervalMinutes * 60))),
            repeats: false,
            warningTime: DateComponents(
                minute: PassPolicy.warningMinutes(for: mins)))
        let event = DeviceActivityEvent(
            applications: s.applicationTokens, categories: s.categoryTokens,
            webDomains: [], threshold: DateComponents(minute: mins))
        let center = DeviceActivityCenter()
        center.stopMonitoring(
            PassPolicy.allActivityNames.map { DeviceActivityName($0) })
        do {
            try center.startMonitoring(
                DeviceActivityName(passName), during: schedule,
                events: [DeviceActivityEvent.Name("passUsed"): event])
        } catch {
            track("cage_pass_monitor_error", ["err": String(describing: error)])
        }
        if let url = URL(string: "instagram://app") {
            UIApplication.shared.open(url)
        }
        return ["granted": true]
    }

    // ── The invite loop (Sep 1) ──────────────────────────────────
    // A dev build can point at a preview deploy with the launch argument
    // -konvoInviteHost https://...; store builds always talk to the site.
    // inviteStatus() is the heartbeat's read (checkInvites); the page never
    // asks for it since Sep 2 (the sender gets nothing, so no meter).
    private static var inviteHost: String {
        UserDefaults.standard.string(forKey: "konvoInviteHost") ?? "https://konvoinstall.com"
    }
    static func invitePost(_ path: String, _ body: [String: Any]) async -> (Int, [String: Any]?) {
        guard let url = URL(string: inviteHost + path),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return (0, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (d, resp) = try? await URLSession.shared.data(for: req) else { return (0, nil) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, (try? JSONSerialization.jsonObject(with: d)) as? [String: Any])
    }
    @MainActor
    private static func inviteShare(_ json: String) async -> [String: Any] {
        guard let d = json.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let handle = o["handle"] as? String, let text = o["text"] as? String,
              let link = o["url"] as? String, let url = URL(string: link),
              let front = frontViewController() else { return ["ok": false] }
        let rc = KonvoStore.appUserID
        _ = await invitePost("/api/invite/register", ["handle": handle, "rc": rc])
        let pbBefore = UIPasteboard.general.changeCount
        let completed: Bool = await withCheckedContinuation { cont in
            var done = false
            let sheet = UIActivityViewController(activityItems: [text, url], applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, ok, _, _ in
                guard !done else { return }
                done = true
                cont.resume(returning: ok)
            }
            front.present(sheet, animated: true)
        }
        // Copy from the share sheet puts our own link on the clipboard.
        if UIPasteboard.general.changeCount != pbBefore {
            UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: "konvoClaimSkip")
        }
        guard completed else { return ["ok": true, "sent": false] }
        let (_, r) = await invitePost("/api/invite/sent",
            ["handle": handle, "rc": rc, "draft": o["draft"] ?? 0])
        Purchases.shared.invalidateCustomerInfoCache()
        _ = try? await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent)
        return ["ok": true, "sent": true, "expires": r?["expires"] ?? NSNull()]
    }
    static func inviteStatus() async -> [String: Any] {
        guard var c = URLComponents(string: inviteHost + "/api/invite/status") else { return ["ok": false] }
        c.queryItems = [URLQueryItem(name: "rc", value: KonvoStore.appUserID)]
        guard let u = c.url, let (d, _) = try? await URLSession.shared.data(from: u),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return ["ok": false] }
        return j
    }
    // "auto" asks the pasteboard only whether it holds a web link; nothing
    // is read and no alert shows. The link itself is read when the friend
    // taps the paste button (UIPasteControl reads without the alert).
    // The same clipboard content asks once (Matthew, Sep 6: the sheet kept
    // returning for his own invite link, copied days before). konvoClaimSkip
    // holds the pasteboard changeCount the sheet must ignore: the app's own
    // copy ("own", the copy row; the share sheet when it touched the
    // pasteboard), or a link the sheet already came up for.
    @MainActor
    private static func inviteClaim(mode: String) async -> [String: Any] {
        let pb = UIPasteboard.general, d = UserDefaults.standard
        if mode == "own" {
            d.set(pb.changeCount, forKey: "konvoClaimSkip")
            return ["ok": true, "shown": false, "entitled": false]
        }
        if mode == "auto" {
            if d.object(forKey: "konvoClaimSkip") != nil && d.integer(forKey: "konvoClaimSkip") == pb.changeCount {
                return ["ok": true, "shown": false, "entitled": false]
            }
            let found: Bool = await withCheckedContinuation { cont in
                pb.detectPatterns(for: [.probableWebURL]) { r in
                    cont.resume(returning: ((try? r.get()) ?? []).contains(.probableWebURL))
                }
            }
            if !found { return ["ok": true, "shown": false, "entitled": false] }
            d.set(pb.changeCount, forKey: "konvoClaimSkip")
        }
        // The paste control is iOS 16+; below it there is no sheet, and
        // the paywall stays as it is.
        guard #available(iOS 16.0, *) else { return ["ok": true, "shown": false, "entitled": false] }
        guard let front = frontViewController() else { return ["ok": false] }
        let result: [String: Any] = await withCheckedContinuation { cont in
            var done = false
            let vc = InviteClaimController()
            vc.finish = { r in
                guard !done else { return }
                done = true
                vc.dismiss(animated: true)
                cont.resume(returning: r)
            }
            vc.modalPresentationStyle = .pageSheet
            front.present(vc, animated: true)
        }
        var out = result
        out["ok"] = true
        out["shown"] = true
        return out
    }
    // The heartbeat's second question (Sep 1): any new joins? One local
    // notification per new claim, and only from a real wake, never from
    // the plain backgrounding that primes the baseline.
    static func checkInvites(via: String) async {
        guard KonvoShared.reportingEnabled else { return }
        _ = configureOnce
        let s = await inviteStatus()
        guard s["ok"] as? Bool == true, let claims = s["claims"] as? Int else { return }
        let d = UserDefaults.standard
        let last = d.integer(forKey: "konvoInviteClaims")
        d.set(claims, forKey: "konvoInviteClaims")
        // One notification per new join (three at most per code).
        guard claims > last, via != "background" else { return }
        let joined = (s["joined"] as? [[String: Any]]) ?? []
        let named = (joined.last?["handle"] as? String) ?? ""
        let who = named.isEmpty ? "A friend" : named
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "Konvo"
        content.body = "\(who) joined Konvo through your link."
        content.sound = .default
        try? await center.add(UNNotificationRequest(
            identifier: "konvo.invite.\(claims)", content: content, trigger: nil))
    }

    // The black band above the sign-in sheet (appearance "black"): a view
    // behind the webview from the top of the screen down to the webview's
    // safe-area top, where the letterbox alone would be one flat colour.
    private static var sheetBand: UIView?
    @MainActor
    private static func band(in root: UIViewController, over webView: WKWebView) -> UIView {
        if let b = sheetBand { return b }
        let b = UIView()
        b.backgroundColor = .black
        b.translatesAutoresizingMaskIntoConstraints = false
        root.view.addSubview(b)
        root.view.sendSubviewToBack(b)
        NSLayoutConstraint.activate([
            b.topAnchor.constraint(equalTo: root.view.topAnchor),
            b.leadingAnchor.constraint(equalTo: root.view.leadingAnchor),
            b.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            b.bottomAnchor.constraint(equalTo: webView.topAnchor),
        ])
        sheetBand = b
        return b
    }

    @MainActor
    private static func frontViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var vc = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }

    @available(iOS 16.0, *)
    @MainActor
    static func cagePick() async -> Int {
        guard let front = frontViewController() else { return 0 }
        return await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
            var resumed = false
            // Seeded EMPTY on purpose (Aug 17): Screen Time tokens are
            // opaque and die with their authorization, and app-group data
            // can outlive a reinstall. A stored seed let a stale token
            // pose as a selection - Cancel counted it, cage_enabled
            // fired, and nothing was actually shielded (field report,
            // build 52). A fresh pick mints live tokens every time, and
            // Cancel is zero, never the stored count.
            let host = UIHostingController(rootView: CagePickerSheet(
                selection: FamilyActivitySelection(),
                finish: { sel in
                    guard !resumed else { return }
                    resumed = true
                    if let sel, let data = try? JSONEncoder().encode(sel) {
                        cageDefaults.set(data, forKey: cageSelectionKey)
                    }
                    front.dismiss(animated: true)
                    cont.resume(returning: sel.map(cageCount) ?? 0)
                }))
            // Full screen and undismissable by swipe: the only exits are
            // Cancel and Continue, so the continuation cannot strand.
            host.modalPresentationStyle = .fullScreen
            host.isModalInPresentation = true
            front.present(host, animated: true)
        }
    }
}

// The selection screen, modeled on the pattern Opal proved: Apple's
// FamilyActivityPicker is a plain SwiftUI View, so it embeds inside a
// branded scaffold - our header, our pinned Continue - while the list
// itself stays the system's, rendered out of process and following
// light/dark automatically. SwiftUI because the picker has no UIKit form.
@available(iOS 16.0, *)
private struct CagePickerSheet: View {
    @State var selection: FamilyActivitySelection
    let finish: (FamilyActivitySelection?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            VStack(alignment: .leading, spacing: 6) {
                Text("Select Instagram")
                    .font(.largeTitle.bold())
                Text("Tick it in the list. Add anything else you want blocked too.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 2)
            FamilyActivityPicker(selection: $selection)
                .frame(maxHeight: .infinity)
            // Dead until something is ticked: Continue on an empty (or
            // blank-rendering) picker was one of the ways a user could
            // "finish" with nothing blocked.
            Button { finish(selection) } label: {
                Text("Continue")
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color(red: 0.10, green: 0.42, blue: 0.95))
                    .clipShape(Capsule())
            }
            .disabled(selection.applicationTokens.isEmpty
                && selection.categoryTokens.isEmpty)
            .opacity(selection.applicationTokens.isEmpty
                && selection.categoryTokens.isEmpty ? 0.4 : 1)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 6)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}

// The friend's claim sheet (Sep 1), presented over the paywall. The paste
// button is Apple's UIPasteControl: it reads the clipboard without the
// paste alert, only when tapped. The handle field is the fallback for a
// friend who arrived without the link on their clipboard.
@available(iOS 16.0, *)
final class InviteClaimController: UIViewController {
    var finish: (([String: Any]) -> Void)?
    private let status = UILabel()
    private let field = UITextField()
    private var busy = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        pasteConfiguration = UIPasteConfiguration(
            acceptableTypeIdentifiers: [UTType.url.identifier, UTType.plainText.identifier])
        let title = UILabel()
        title.text = "Did a friend send you Konvo?"
        title.font = .systemFont(ofSize: 26, weight: .bold)
        title.numberOfLines = 0
        let sub = UILabel()
        sub.text = "Paste their link and your 3 free days start. No card needed."
        sub.font = .systemFont(ofSize: 16)
        sub.textColor = .secondaryLabel
        sub.numberOfLines = 0
        let cfg = UIPasteControl.Configuration()
        cfg.displayMode = .iconAndLabel
        cfg.baseBackgroundColor = .systemBlue
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .large
        let paste = UIPasteControl(configuration: cfg)
        paste.target = self
        paste.heightAnchor.constraint(equalToConstant: 54).isActive = true
        field.placeholder = "Their Instagram handle"
        field.borderStyle = .roundedRect
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.font = .systemFont(ofSize: 17)
        field.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let claim = UIButton(type: .system)
        claim.setTitle("Claim", for: .normal)
        claim.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        claim.addTarget(self, action: #selector(claimTyped), for: .touchUpInside)
        let skip = UIButton(type: .system)
        skip.setTitle("Skip", for: .normal)
        skip.titleLabel?.font = .systemFont(ofSize: 17)
        skip.addTarget(self, action: #selector(skipTapped), for: .touchUpInside)
        status.font = .systemFont(ofSize: 15)
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center
        let row = UIStackView(arrangedSubviews: [field, claim])
        row.spacing = 12
        row.alignment = .center
        let stack = UIStackView(arrangedSubviews: [title, sub, paste, row, status, skip])
        stack.axis = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
        ])
    }

    override func paste(itemProviders: [NSItemProvider]) {
        for p in itemProviders {
            if p.canLoadObject(ofClass: NSURL.self) {
                p.loadObject(ofClass: NSURL.self) { obj, _ in
                    DispatchQueue.main.async { self.take((obj as? NSURL)?.absoluteString ?? "", method: "clipboard") }
                }
                return
            }
            if p.canLoadObject(ofClass: NSString.self) {
                p.loadObject(ofClass: NSString.self) { obj, _ in
                    DispatchQueue.main.async { self.take((obj as? NSString) as String? ?? "", method: "clipboard") }
                }
                return
            }
        }
        status.text = "No invite link on your clipboard. Type the handle instead."
    }

    @objc private func claimTyped() { take(field.text ?? "", method: "handle") }
    @objc private func skipTapped() { finish?(["entitled": false, "method": "skip"]) }

    private func take(_ raw: String, method: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle: String
        if let r = text.range(of: #"/i/([A-Za-z0-9._]{1,30})"#, options: .regularExpression) {
            handle = String(text[r]).replacingOccurrences(of: "/i/", with: "")
        } else if method == "handle", text.range(of: #"^@?[A-Za-z0-9._]{1,30}$"#, options: .regularExpression) != nil {
            handle = text.replacingOccurrences(of: "@", with: "")
        } else {
            status.text = method == "handle" ? "That does not look like an Instagram handle."
                : "No invite link on your clipboard. Type the handle instead."
            return
        }
        guard !busy else { return }
        busy = true
        status.text = "Checking\u{2026}"
        Task { @MainActor in
            let (code, r) = await KonvoStore.invitePost("/api/invite/claim",
                ["handle": handle, "rc": KonvoStore.appUserID, "method": method])
            if code == 200, r?["ok"] as? Bool == true {
                Purchases.shared.invalidateCustomerInfoCache()
                _ = try? await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent)
                finish?(["entitled": true, "method": method, "expires": r?["expires"] ?? NSNull()])
                return
            }
            busy = false
            let why: [String: String] = [
                "cap": "That link has been used three times already.",
                "own_code": "That is your own link.",
                "already": "You already used an invite.",
                "no_code": "No invite under that handle.",
            ]
            status.text = why[(r?["reason"] as? String) ?? ""]
                ?? (code == 0 ? "No connection. Try again." : "Could not claim right now. Try again.")
        }
    }
}


// Native settings rows use system fonts, colors, and self-sizing cells.
@MainActor
private final class KonvoSettingsList: UITableViewController {
    struct Row {
        let title: String
        var detail: String = ""
        var icon: String = ""
        var checked = false
        var destructive = false
        var action: (() -> Void)?
    }
    struct Section {
        let title: String
        var footer: String = ""
        var rows: [Row]
    }
    var sections: [Section] = [] { didSet { if isViewLoaded { tableView.reloadData() } } }
    var refresh: (() -> Void)?
    var onClose: (() -> Void)?
    init(_ title: String) {
        super.init(style: .insetGrouped)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.cellLayoutMarginsFollowReadableWidth = true
        if navigationController?.viewControllers.first === self {
            navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        }
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); refresh?() }
    @objc private func done() { dismiss(animated: true, completion: onClose) }
    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        let text = sections[section].footer
        return text.isEmpty ? nil : text
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        content.secondaryText = row.detail.isEmpty ? nil : row.detail
        content.image = row.icon.isEmpty ? nil : UIImage(systemName: row.icon)
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if row.destructive { content.textProperties.color = .systemRed }
        cell.contentConfiguration = content
        cell.accessoryType = row.checked ? .checkmark : row.action == nil ? .none : .disclosureIndicator
        cell.selectionStyle = row.action == nil ? .none : .default
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title + (row.detail.isEmpty ? "" : ", " + row.detail)
        cell.accessibilityTraits = row.action == nil ? .staticText : .button
        if row.checked { cell.accessibilityTraits.insert(.selected) }
        return cell
    }
    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat { UITableView.automaticDimension }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        sections[indexPath.section].rows[indexPath.row].action?()
    }
}

// Native chrome owns presentation, while WebKit/Tauri retain their delegates.
@objc(KonvoShell)
@MainActor
final class KonvoShell: UIViewController, UITabBarDelegate {
    static var active: KonvoShell?
    private weak var webView: WKWebView?
    private let bar = UITabBar()
    private let progress = UIProgressView(progressViewStyle: .bar)
    private let recovery = UIView()
    private let recoveryText = UILabel()
    private var height: NSLayoutConstraint?
    // iOS 26+ floating tab bars need room for their outer margins and labels.
    private var barHeight: CGFloat { if #available(iOS 26.0, *) { return 88 }; return 50 }
    private var observations: [NSKeyValueObservation] = []
    private var keyboardToken: NSObjectProtocol?
    private var loadTimeout: DispatchWorkItem?
    private var loadGeneration = 0
    private var actionInFlight = false
    private var accountBusy = false
    private var currentTab: UITabBarItem?

    @objc static func install(_ webView: WKWebView, controller: UIViewController) {
        guard active == nil else { return }
        let shell = KonvoShell()
        active = shell
        shell.webView = webView
        // UIKit containment gives sheets a presenter that owns the visible
        // content. Keep Tauri's controller and WebKit delegates intact.
        controller.addChild(shell)
        let root = shell.view!
        root.backgroundColor = .systemBackground
        root.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: controller.view.topAnchor),
            root.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor)
        ])
        webView.removeFromSuperview()
        root.addSubview(webView)
        shell.didMove(toParent: controller)
        let titles = ["Messages", "Stories", "Profile", "Settings"]
        let icons = ["bubble.left.and.bubble.right", "circle.dashed", "person.crop.circle", "gearshape"]
        shell.bar.items = titles.enumerated().map {
            UITabBarItem(title: $0.element, image: UIImage(systemName: icons[$0.offset]), tag: $0.offset)
        }
        shell.bar.delegate = shell
        shell.bar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(shell.bar)
        shell.height = shell.bar.heightAnchor.constraint(equalToConstant: shell.barHeight)
        NSLayoutConstraint.activate([
            shell.bar.leadingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.leadingAnchor),
            shell.bar.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            shell.bar.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor),
            shell.height!, webView.bottomAnchor.constraint(equalTo: shell.bar.topAnchor),
            webView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor)
        ])
        shell.installRecovery(in: root, above: webView)
        shell.keyboardToken = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak shell] note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            Task { @MainActor in
                guard let shell, let window = shell.webView?.window else { return }
                let keyboard = window.convert(frame, from: nil)
                let visible = keyboard.intersects(window.bounds) && keyboard.minY < window.bounds.maxY
                shell.bar.isHidden = visible
                shell.height?.constant = visible ? 0 : shell.barHeight
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : duration) {
                    shell.webView?.superview?.layoutIfNeeded()
                }
            }
        }
        shell.observations.append(webView.observe(\.url, options: [.new]) { [weak shell] _, _ in
            Task { @MainActor in shell?.applyAppearance(); shell?.readState() }
        })
        shell.observations.append(webView.observe(\.isLoading, options: [.initial, .new]) { [weak shell] view, _ in
            let loading = view.isLoading
            Task { @MainActor in shell?.loadingChanged(loading) }
        })
        shell.observations.append(webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak shell] view, _ in
            let value = Float(view.estimatedProgress)
            Task { @MainActor in shell?.progress.setProgress(value, animated: false) }
        })
        DispatchQueue.main.async { [weak shell] in shell?.applyAppearance(); shell?.readState() }
    }

    private func installRecovery(in root: UIView, above webView: WKWebView) {
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.isHidden = true
        progress.accessibilityLabel = "Loading Instagram"
        root.addSubview(progress)
        recovery.translatesAutoresizingMaskIntoConstraints = false
        recovery.backgroundColor = .systemBackground
        recovery.isHidden = true
        root.addSubview(recovery)
        recoveryText.numberOfLines = 0
        recoveryText.textAlignment = .center
        recoveryText.font = .preferredFont(forTextStyle: .body)
        recoveryText.adjustsFontForContentSizeCategory = true
        let retry = UIButton(type: .system)
        retry.setTitle("Try again", for: .normal)
        retry.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        retry.titleLabel?.adjustsFontForContentSizeCategory = true
        retry.addTarget(self, action: #selector(retryPage), for: .touchUpInside)
        retry.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let keep = UIButton(type: .system)
        keep.setTitle("Keep viewing page", for: .normal)
        keep.titleLabel?.font = .preferredFont(forTextStyle: .body)
        keep.titleLabel?.adjustsFontForContentSizeCategory = true
        keep.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        keep.addTarget(self, action: #selector(keepViewing), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [recoveryText, retry, keep])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        recovery.addSubview(stack)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: webView.topAnchor),
            progress.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            recovery.topAnchor.constraint(equalTo: webView.topAnchor),
            recovery.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            recovery.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            recovery.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: recovery.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: recovery.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: recovery.trailingAnchor, constant: -24)
        ])
    }

    private func evaluate(_ script: String, completion: @escaping (Any?, Error?) -> Void) {
        guard let webView else {
            completion(nil, NSError(domain: "KonvoShell", code: 2, userInfo: nil))
            return
        }
        var answered = false
        let timeout = DispatchWorkItem {
            guard !answered else { return }
            answered = true
            completion(nil, NSError(domain: "KonvoShell", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Page did not respond"]))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        webView.evaluateJavaScript(script) { value, error in
            guard !answered else { return }
            answered = true
            timeout.cancel()
            completion(value, error)
        }
    }

    private func loadingChanged(_ loading: Bool) {
        loadGeneration += 1
        loadTimeout?.cancel()
        progress.isHidden = !loading
        if !loading { readState(); return }
        recovery.isHidden = true
        let generation = loadGeneration
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            self.showFailure("Instagram is taking longer than expected to load. Check your connection or try again.")
        }
        loadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: timeout)
    }

    private func readState() {
        guard let webView, !webView.isLoading else { return }
        let generation = loadGeneration
        evaluate("window.__konvoShellState ? window.__konvoShellState() : ({content:!!(document.body && document.body.textContent.trim())})") { [weak self] value, error in
            guard let self, generation == self.loadGeneration else { return }
            if let state = value as? [String: Any], error == nil {
                if state["ready"] != nil { self.update(state) }
                else if state["content"] as? Bool == true { self.recovery.isHidden = true; self.currentTab = nil; self.bar.selectedItem = nil }
                else { self.showFailure("Instagram couldn't finish loading. Try again.") }
            } else { self.showFailure("The page is unavailable. Try again.") }
        }
    }

    func update(_ state: [String: Any]) {
        let tab = state["tab"] as? String ?? "other"
        let index = ["messages", "stories", "profile"].firstIndex(of: tab)
        currentTab = state["ready"] as? Bool == true ? index.flatMap { bar.items?[$0] } : nil
        bar.selectedItem = currentTab
        recovery.isHidden = true
    }

    private func showFailure(_ text: String) {
        progress.isHidden = true
        recoveryText.text = text
        recovery.isHidden = false
        UIAccessibility.post(notification: .layoutChanged, argument: recoveryText)
    }

    private func presentSheet(_ controller: UIViewController) {
        guard shellWindow != nil else {
            showFailure("The app isn't ready to show this screen. Try again.")
            return
        }
        let show = { [weak self] in self?.present(controller, animated: true) }
        if let nav = presentedViewController as? UINavigationController,
           let top = nav.topViewController, controller is UIAlertController {
            if let alert = top.presentedViewController {
                alert.dismiss(animated: true) { top.present(controller, animated: true) }
            } else { top.present(controller, animated: true) }
        } else if let current = presentedViewController {
            if current.isBeingDismissed, let transition = current.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { _ in show() }
            } else { current.dismiss(animated: true) { show() } }
        } else { show() }
    }

    private func notice(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presentSheet(alert)
    }

    // Check the actual composer, and never silently continue when WebKit
    // cannot answer. Keep the old tab selected until content reports a move.
    private func protectDraft(alwaysAsk: Bool = false, then operation: @escaping () -> Void) {
        guard !actionInFlight, !accountBusy, webView != nil else { return }
        actionInFlight = true
        evaluate("window.__konvoShellState ? window.__konvoShellState().draft : null") { [weak self] value, error in
            guard let self else { return }
            self.actionInFlight = false
            let unknown = error != nil || !(value is Bool)
            if alwaysAsk || unknown || value as? Bool == true {
                let alert = UIAlertController(title: "Leave this page?", message: "Unsent text may be lost. Stay here to finish it, or continue.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Stay", style: .cancel))
                alert.addAction(UIAlertAction(title: "Continue", style: .default) { _ in operation() })
                self.presentSheet(alert)
            } else { operation() }
        }
    }

    private func adapter(_ action: String) {
        guard let host = webView?.url?.host, KonvoStore.isInstagram(host) else {
            notice("Finish signing in", "Complete Instagram's sign-in screen first."); return
        }
        protectDraft { [weak self] in
            guard let self, self.webView != nil else { return }
            self.actionInFlight = true
            evaluate("window.__konvoShellAction && window.__konvoShellAction('\(action)')") { [weak self] result, error in
                guard let self else { return }
                self.actionInFlight = false
                if error != nil || (result as? Bool) != true {
                    self.notice("Page isn't ready", "Wait for Instagram to finish loading, or use Try again.")
                    self.readState()
                } else { self.readState() }
            }
        }
    }

    private func sheet(_ title: String) -> UIAlertController {
        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = bar; popover.sourceRect = bar.bounds
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        return sheet
    }

    private func showList(_ list: KonvoSettingsList) {
        list.onClose = { [weak self] in
            guard let self else { return }
            self.bar.selectedItem = self.currentTab
            self.readState()
        }
        if let nav = presentedViewController as? UINavigationController {
            nav.pushViewController(list, animated: true)
        } else {
            let nav = UINavigationController(rootViewController: list)
            nav.modalPresentationStyle = .fullScreen
            presentSheet(nav)
        }
    }

    func showAccounts() {
        guard !accountBusy, !actionInFlight, webView != nil else { return }
        let list = KonvoSettingsList("Accounts")
        list.sections = [.init(title: "Saved accounts", rows: [.init(title: "Loading accounts…")])]
        list.refresh = { [weak self, weak list] in
            guard let self, let list else { return }
            self.loadAccounts(into: list)
        }
        showList(list)
    }

    private func loadAccounts(into list: KonvoSettingsList) {
        guard !accountBusy, let webView else { return }
        accountBusy = true
        // Metadata comes from this document and is bound to its account ID.
        evaluate("window.__konvoShellState ? JSON.stringify(window.__konvoShellState().account) : ''") { [weak self, weak list] value, _ in
            guard let self else { return }
            Task { @MainActor in
                let result = await KonvoStore.accountCommand("accounts", value as? String ?? "", webView)
                self.accountBusy = false
                guard let list else { return }
                let current = result["current"] as? String ?? ""
                let previous = result["previous"] as? String ?? ""
                let rows = result["accounts"] as? [[String: Any]] ?? []
                var accounts: [KonvoSettingsList.Row] = rows.compactMap { row in
                    guard let id = row["id"] as? String else { return nil }
                    let username = row["username"] as? String ?? ""
                    let label = username.isEmpty ? "Saved account \(id.suffix(4))" : username
                    return .init(title: label, detail: id == current ? "Active account" : "Tap to switch or remove", icon: "person.crop.circle", checked: id == current, action: { [weak self] in
                        self?.manageAccount(id, label: label, current: current)
                    })
                }
                if accounts.isEmpty { accounts = [.init(title: "No saved accounts", detail: "Sign in to save an account on this device.")] }
                var actions: [KonvoSettingsList.Row] = []
                if result["adding"] as? Bool == true, rows.contains(where: { $0["id"] as? String == previous }) {
                    actions.append(.init(title: "Cancel sign-in and return", icon: "arrow.uturn.backward", action: { [weak self] in self?.account("accountSwitch", previous) }))
                }
                actions.append(.init(title: "Add account", icon: "person.badge.plus", action: { [weak self] in self?.account("accountAdd", "") }))
                list.sections = [
                    .init(title: "Saved accounts", footer: "Sign-ins stay on this device. Removing an account from Konvo does not delete the Instagram account.", rows: accounts),
                    .init(title: "Sign in", rows: actions)
                ]
            }
        }
    }

    private func manageAccount(_ id: String, label: String, current: String) {
        let choices = sheet(label)
        if id != current {
            choices.addAction(UIAlertAction(title: "Switch to account", style: .default) { [weak self] _ in self?.account("accountSwitch", id) })
        }
        choices.addAction(UIAlertAction(title: "Remove from Konvo…", style: .destructive) { [weak self] _ in
            guard let self else { return }
            let confirm = UIAlertController(title: "Remove \(label)?", message: "Its saved sign-in will be removed from this app.", preferredStyle: .alert)
            confirm.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            confirm.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
                self?.account("accountRemove", id, leavesPage: id == current)
            })
            self.presentSheet(confirm)
        })
        presentSheet(choices)
    }

    private func account(_ command: String, _ id: String, leavesPage: Bool = true) {
        let operation = { [weak self] in
            guard let self, !self.accountBusy, let webView = self.webView else { return }
            self.accountBusy = true
            self.bar.isUserInteractionEnabled = false
            Task { @MainActor in
                let result = await KonvoStore.accountCommand(command, id, webView)
                self.accountBusy = false
                self.bar.isUserInteractionEnabled = true
                if result["ok"] as? Bool != true { self.notice("Couldn't update account", "Try again after the page finishes loading.") }
            }
        }
        let run = { [weak self] in
            guard let self else { return }
            if let nav = self.presentedViewController as? UINavigationController {
                nav.dismiss(animated: true, completion: operation)
            } else { operation() }
        }
        if leavesPage { protectDraft(then: run) } else { run() }
    }

    // A full-screen settings presentation detaches the underlying web view.
    // Prefer the visible controller's window when applying its color scheme.
    private var shellWindow: UIWindow? {
        presentedViewController?.viewIfLoaded?.window ?? viewIfLoaded?.window
            ?? webView?.window ?? parent?.viewIfLoaded?.window
    }

    private func applyAppearance() {
        guard let window = shellWindow else { return }
        window.overrideUserInterfaceStyle = UIUserInterfaceStyle(rawValue: UserDefaults.standard.integer(forKey: "konvoShellAppearance")) ?? .unspecified
    }

    @objc private func keepViewing() {
        recovery.isHidden = true
        loadTimeout?.cancel()
    }

    @objc private func retryPage() {
        protectDraft(alwaysAsk: true) { [weak self] in self?.webView?.reload() }
    }

    private func settings() {
        guard !accountBusy, !actionInFlight else { return }
        let list = KonvoSettingsList("Settings")
        list.refresh = { [weak self, weak list] in
            guard let self, let list else { return }
            let appearance = ["System", "Light", "Dark"]
            let raw = UserDefaults.standard.integer(forKey: "konvoShellAppearance")
            let name = appearance.indices.contains(raw) ? appearance[raw] : "System"
            list.sections = [
                .init(title: "Accounts", rows: [
                    .init(title: "Manage accounts", detail: "Switch accounts, add a sign-in, or remove a saved account", icon: "person.2", action: { [weak self] in self?.showAccounts() })
                ]),
                .init(title: "App", rows: [
                    .init(title: "Appearance", detail: name, icon: "circle.lefthalf.filled", action: { [weak self] in self?.appearanceSettings() }),
                    .init(title: "Haptic feedback", detail: UserDefaults.standard.bool(forKey: "konvoHapticsDisabled") ? "Off" : "On", icon: "hand.tap", action: { [weak self] in self?.hapticSettings() }),
                    .init(title: "iPhone notification settings", detail: "Manage Konvo's system permissions", icon: "bell.badge", action: { [weak self] in self?.openSystemSettings() })
                ]),
                .init(title: "Instagram", footer: "These screens are provided by Instagram. Options can vary by account and Instagram's web support.", rows: [
                    .init(title: "Instagram settings", detail: "Privacy, messages, notifications, and account options", icon: "gearshape", action: { [weak self] in self?.settingsDestination("instagramSettings") }),
                    .init(title: "Edit profile", icon: "person.crop.circle", action: { [weak self] in self?.settingsDestination("editProfile") }),
                    .init(title: "Instagram activity", detail: "Likes, replies, and other activity", icon: "heart", action: { [weak self] in self?.settingsDestination("notifications") })
                ]),
                .init(title: "Troubleshooting", rows: [
                    .init(title: "Reload Instagram…", detail: "You'll be warned before leaving unsent text", icon: "arrow.clockwise", action: { [weak self] in self?.settingsReload() })
                ]),
                .init(title: "About", rows: [
                    .init(title: "About Konvo", detail: "Features, privacy, and app version", icon: "info.circle", action: { [weak self] in self?.aboutSettings() })
                ])
            ]
        }
        showList(list)
    }

    private func appearanceSettings() {
        let list = KonvoSettingsList("Appearance")
        list.refresh = { [weak self, weak list] in
            guard let self, let list else { return }
            let value = UserDefaults.standard.integer(forKey: "konvoShellAppearance")
            list.sections = [.init(title: "Color scheme", rows: [("System", 0), ("Light", 1), ("Dark", 2)].map { label, setting in
                .init(title: label, checked: setting == value, action: { [weak self, weak list] in
                    UserDefaults.standard.set(setting, forKey: "konvoShellAppearance")
                    self?.webView?.overrideUserInterfaceStyle = .unspecified
                    self?.shellWindow?.rootViewController?.overrideUserInterfaceStyle = .unspecified
                    self?.applyAppearance()
                    list?.refresh?()
                })
            })]
        }
        showList(list)
    }

    private func hapticSettings() {
        let list = KonvoSettingsList("Haptic feedback")
        list.refresh = { [weak list] in
            let disabled = UserDefaults.standard.bool(forKey: "konvoHapticsDisabled")
            list?.sections = [.init(title: "App feedback", footer: "Controls Konvo's taps and navigation feedback. System keyboard feedback is managed in iPhone Settings.", rows: [("On", false), ("Off", true)].map { label, value in
                .init(title: label, checked: disabled == value, action: { [weak list] in
                    UserDefaults.standard.set(value, forKey: "konvoHapticsDisabled")
                    list?.refresh?()
                })
            })]
        }
        showList(list)
    }

    private func aboutSettings() {
        let list = KonvoSettingsList("About Konvo")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        list.sections = [
            .init(title: "Konvo", rows: [.init(title: "Version", detail: "\(version) (\(build))")]),
            .init(title: "Your social space", rows: [.init(title: "Messages and Stories", detail: "Messages, friends' Stories, your profile, and shared media. Home feed, Explore, and endless Reels browsing are blocked.")]),
            .init(title: "Sign-ins", rows: [.init(title: "Saved on this device", detail: "Konvo keeps protected session cookies to restore and switch accounts. Password entry is handled by Instagram's page. Remove saved sign-ins in Manage accounts.")]),
            .init(title: "Web features", rows: [.init(title: "Powered by Instagram's website", detail: "Features depend on Instagram's current web interface. This personal build does not add native calling or a story camera.")])
        ]
        showList(list)
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            if !opened { Task { @MainActor in self?.notice("Couldn't open Settings", "Open iPhone Settings and select Konvo.") } }
        }
    }

    private func settingsDestination(_ action: String) {
        if let nav = presentedViewController as? UINavigationController {
            nav.dismiss(animated: true) { [weak self] in self?.adapter(action) }
        } else { adapter(action) }
    }

    private func settingsReload() {
        protectDraft(alwaysAsk: true) { [weak self] in
            guard let self else { return }
            if let nav = self.presentedViewController as? UINavigationController {
                nav.dismiss(animated: true) { [weak self] in self?.webView?.reload() }
            } else { self.webView?.reload() }
        }
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        // UITabBarDelegate has didSelect; shouldSelect belongs to the
        // controller delegate. Undo the optimistic selection until the
        // actual web state confirms navigation (Settings is a sheet).
        tabBar.selectedItem = currentTab
        guard !accountBusy, !actionInFlight else { return }
        if item.tag == 3 { settings() }
        else if (0..<3).contains(item.tag) { adapter(["messages", "stories", "profile"][item.tag]) }
    }
}
