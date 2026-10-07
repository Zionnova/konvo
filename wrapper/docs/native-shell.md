# iOS native shell

Konvo retains its Tauri/WebKit content engine and existing Instagram cage.
The iOS shell owns a native Messages / Stories / Profile tab bar and native
settings screens and account management. Stories remain a supported social feature.
macOS retains its existing interface.

`KonvoShell` lives in the existing `KonvoStore.swift` compilation unit so
regenerating the Xcode project does not require a new manually registered source.
Rust installs the shell after creating the webview's safe-area constraints and
sets `__konvoNativeShell` before the cage script runs. The shell is a contained UIKit view controller under Tauri's existing controller.
It owns the webview and chrome, recreates the webview's safe-area constraints with
its bottom above the native bar, and presents native sheets from that controller.
It does not replace WebKit's navigation delegate. Keyboard notifications collapse
the bar. Newer floating tab bars reserve enough height for both icons and labels.

The web adapter exposes `__konvoShellAction(action)` and `__konvoShellState()` for messages, stories,
profile and notifications. It rejects actions before login or when their controls
are unavailable. The native caller checks the Instagram host before evaluation
and displays a recoverable error if the adapter is missing. The existing web
profile/notifications handlers remain responsible for their Instagram navigation;
Stories tray and viewer remain web content. Floating web controls are hidden only
when the native shell is installed. This is an incremental native-shell migration,
not a replacement Instagram client or a new unofficial messaging API.

Accounts use the existing protected cookie jars and account commands directly.
Native account removal asks for confirmation. Every saved account has management
options; an unfinished additional sign-in offers a return to the previous account.
Account changes and cookie save/restore share a single queue across awaited WebKit
calls. A session generation and originating account ID reject stale save requests.
Navigation and account changes check the composer and warn before discarding text;
reload always warns, including when an unresponsive renderer cannot report drafts.
Tab selection comes from actual route/Stories state rather than attempted taps.
Native loading progress and a timed recovery panel provide retry and keep-viewing
controls; JavaScript requests also time out so an unresponsive page cannot keep the
shell busy forever. Settings is a grouped native screen with saved accounts,
persisted appearance and haptic preferences, system notification settings,
Instagram settings/edit profile/activity, safe reload, and app information.
Instagram-specific preferences remain on Instagram's own settings page; Konvo
does not invent switches for features the website cannot support.
Tauri's content-process recovery remains in charge of renderer restarts.

Verification:

- Run `npm test` from `wrapper` for bridge, accounts, gestures, Stories, cage,
  onboarding and native adapter coverage. On macOS it also compiles and runs the
  production Swift session queue against 24 concurrent operations; other platforms
  explicitly report that native check as skipped.
- Build through the Tauri iOS CLI, not standalone Xcode's Rust phase.
- Verify small and large simulator layouts, keyboard dismissal, VoiceOver,
  account switching, and story return navigation before device distribution.
- Simulator compilation does not establish that authenticated account switching,
  posting or Instagram's remote UI works on a physical device.

## Verification on 2026-10-06

The final `npm test` completed with exit code 0: bridge, session queue/native tab
contract, accounts, gestures, Stories, cage and onboarding scripts all passed.
The queue test serialized 24 concurrent operations and confirmed reuse. The tab
contract test checks the actual production delegate selector, Settings/Stories
dispatch, selection rollback and busy guard; it does not test UIKit rendering.
The jsdom cage tests print two expected unsupported-document-navigation notices.
`git diff --check` passed.

The final `tauri ios build --target aarch64-sim --debug --ci --no-sign --archive-only`
completed with exit code 0. The archive is
`src-tauri/gen/apple/build/instamessages-wrapper_iOS.xcarchive`.
Existing clipboard deprecation and asynchronous-alternative diagnostics remain
warnings, not build errors.

The app was installed and launched on the SE simulator after the earlier
simulator startup stalls were resolved. Visual/touch checks confirmed that the
native bar fits its icons and labels, Settings and the empty Accounts sheet open,
and Light and Dark appearance affect both the native chrome and web content.
System appearance was restored after testing. Reload displayed its unsent-text
warning; Stay dismissed it without reloading the page.

The SE is signed out. Authenticated account switching/removal, returning from an
additional sign-in, actual message drafts and Stories return navigation still
need signed-in testing. Keyboard layout, VoiceOver, attachment-only drafts,
large-screen layout and physical-device behavior were not interactively verified.
Timeout/recovery coverage is limited to code review and successful compilation;
no renderer outage was induced. No password was entered or social action taken.

## Expanded settings and burner-account verification

Settings and Accounts now use native self-sizing grouped lists with navigation
and a Done button. Account metadata is read when opening the list and accepted
only when its originating account ID matches the live cookie jar. Inbox header
detection includes h2/h3 headings; per-account cached names provide a fallback.
The current-user metadata refresh also includes its originating account ID.

The native account-command harness executes the production Swift implementation
against an asynchronous in-memory cookie store and temporary files. It verifies
metadata identity, add/cancel, repeated add, switching, HttpOnly preservation,
invalid targets, active/inactive removal, and preservation of unrelated cookies.
It does not establish WebKit disk persistence or iOS file protection.

Before installing the expanded-settings build, the live burner account successfully
opened Add account and returned to the same inbox through Cancel sign-in and return.
Stories opened with the matching native selection and returned to Messages. Only
one live account was saved; two-account live switching is not yet verified.

The expanded-settings build compiled, installed, and launched successfully on the
SE. After Instagram finished loading, tapping the inbox username opened Accounts
with the correct username and active indicator. Add account opened login; the
login Cancel control opened Accounts, and Cancel sign-in and return restored the
same burner inbox. The native Instagram settings row loaded Instagram's Settings
and privacy page, including Accounts Center, Edit profile, activity, and
Notifications. No Instagram preference, password, post, reaction, or message was
changed. Eight automated scripts passed with exit code 0; the jsdom cage's two
unsupported-document-navigation notices remain expected.

Loading and progress observers now deliver their initial values as well as
changes, covering loads that begin before the shell is installed. Native account
metadata and session-queue/tab-contract tests passed after this adjustment.
Some simulator UI input attempts returned accessibility errors; successful flows
were confirmed from visible final screens. Two-account live switching, hardware
haptic feedback, notification delivery, keyboard draft workflows, and
physical-device behavior remain outside this verification.

The final build with initial loading/progress observation completed with exit
code 0, was installed, and launched on the SE. Existing Swift clipboard and
async-alternative warnings remain; new nested-capture warnings are also emitted
by the compiler. They did not fail compilation. No physical iPhone build was
performed. Changes remain local and uncommitted.

Final native smoke testing caught two full-screen presentation regressions:
selecting Dark changed the checkmark but not the visible Settings appearance,
and the active-account options dialog did not appear. Full-screen UIKit
presentation detaches the underlying views. Both appearance and dialog readiness
now use the visible controller's window, falling back to the shell/web view.
The new native appearance/presentation test executes those production methods
with Foundation stand-ins, including a detached web view and visible Settings
window; both contracts pass. It does not substitute for UIKit rendering checks.
The haptic On/Off selection was exercised and restored to On. System appearance
was restored after the pre-fix check.

The final presentation-fix build completed with exit code 0, installed, and
launched on the SE with the burner account still signed in. All nine automated
test scripts passed with exit code 0. Live UIKit checks confirmed that selecting
Dark visibly changes the Settings screen, and selecting System restores its
light appearance. The saved-account options sheet and removal confirmation now
appear; Cancel retained the active account. The table's accessibility Scroll Down
action reached the lower Settings sections. Reload Instagram displayed its
warning, and Stay returned to Settings without reloading. Done returned to the
inbox. No account was removed or signed out, and no social action was taken.

Two-live-account switching remains unverified because only one live account is
saved. The synthetic production-command harness covers two-account switching;
it does not establish real Instagram authentication behavior. Notification
delivery, physical haptics, iPad presentation, keyboard/draft workflows, and
physical-device behavior remain unverified. Changes are local and uncommitted.

The last smoke check also found Settings staying highlighted after Done returned
to the inbox. Native lists now restore the current content selection and request
fresh web state after dismissal completes. All nine scripts passed again, and
the subsequent simulator build, installation, and launch completed with exit
code 0. Live verification confirmed Messages is selected after the Settings
dismissal animation completes, with the burner inbox still signed in.
