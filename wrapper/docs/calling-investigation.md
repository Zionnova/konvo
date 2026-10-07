# Calling feasibility investigation

## Confirmed in this checkout

- Konvo serves Instagram's mobile web interface on iOS, using an iPhone Safari
  user agent (`src-tauri/src/lib.rs`, `user_agent`). It does not implement
  Instagram's native calling protocol.
- The injected script replaces `window.open` and always returns `null`
  (`src-tauri/src/cage.js`, popup routing). Instagram URLs navigate the existing
  web view, while external URLs go to the browser. This cannot provide a real
  child window, its `WindowProxy`, or an opener relationship. Any call flow that
  requires those facilities is incompatible with this implementation.
- The pinned Wry 0.57.0 implementation of
  `webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:`
  is compiled only for macOS. Konvo has no iOS child-web-view implementation.
- Camera and microphone purpose strings already exist in `Info.ios.plist` for
  photos and voice messages. Wry implements media capture permission handling.
  These facts do not establish that Instagram calling works.
- Apple's WebKit APIs provide a child-web-view creation callback and a media
  capture permission callback. They are building blocks for investigating
  foreground web calling, not an Instagram calling integration.

Apple references:

- [Child web view creation](https://developer.apple.com/documentation/webkit/wkuidelegate/webview(_:createwebviewwith:for:windowfeatures:))
- [Camera and microphone permission decisions](https://developer.apple.com/documentation/webkit/wkuidelegate/webview(_:requestmediacapturepermissionfor:initiatedbyframe:type:decisionhandler:))

## Live checks and limitations

The burner account's inbox and new-message screen were inspected on the SE
simulator. A self-account search did not accept input through the simulator
automation, so this did not reach a self-chat or establish whether a call button
is exposed. No existing conversation was opened and no call, message, or reaction
was sent. The simulator was returned to the inbox.

No end-to-end calling test has been completed. Availability of web calling for
this account and mobile layout, WebRTC negotiation, real microphone/camera
behavior, incoming calls, and audio routing are unverified. The popup issue is a
confirmed limitation of the wrapper; its involvement in Instagram's current
calling flow remains a hypothesis.

## Next implementation experiment

First inspect an explicitly designated test conversation for Instagram's actual
calling control and popup behavior. If available, preserve normal popup semantics
for that verified call flow and present a dedicated native child WKWebView using
the supplied WebKit configuration and authenticated data store. Preserve the
opener/message relationship and forward unrelated delegate callbacks; do not
replace Tauri's entire UI delegate without forwarding. Limit the experiment to
foreground calls and retain normal OS permission prompts.

Verify with two accounts controlled by the tester on real hardware: outgoing and
incoming calls, answer/decline, mute, camera toggling, speaker/Bluetooth routing,
hangup, reconnect, and switching accounts while a call window exists. Do not
advertise calling support until those checks pass. Calling while locked or
terminated would need a separate supported signaling/push integration; this
checkout has no such integration. No speculative calling feature was shipped.
