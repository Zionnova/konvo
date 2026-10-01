// Exercises the cage's logic against fake Instagram markup. This is the only
// automated check the wrapper has: everything else lives in Instagram's own
// page, which cannot be tested without a device.
//
//   npm install               (once, in wrapper/)
//   npm test                  (from wrapper/: syntax check + both suites)
const fs = require('fs');
const assert = require('assert');
const { JSDOM } = require('jsdom');

// The SOURCE file, the same bytes include_str! ships: no extraction step,
// no committed copy, no way for a green suite to describe a stale cage.
const CAGE = fs.readFileSync(__dirname + '/../src-tauri/src/cage.js', 'utf8');
const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Safari/604.1';
const DESKTOP = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15';

const open = [];
function boot(path, html, opts = {}) {
  const dom = new JSDOM(`<body>${html}</body>`, {
    url: 'https://www.instagram.com' + path,
    runScripts: 'outside-only',
    pretendToBeVisual: true,
  });
  // jsdom ignores the userAgent option here, and the cage branches on it.
  Object.defineProperty(dom.window.navigator, 'userAgent',
    { value: opts.ua || IPHONE, configurable: true });
  // The phone's language, as WebKit reports it (fr-FR, ko-KR).
  if (opts.lang) {
    Object.defineProperty(dom.window.navigator, 'language',
      { value: opts.lang, configurable: true });
    Object.defineProperty(dom.window.navigator, 'languages',
      { value: [opts.lang], configurable: true });
  }
  // The paywall's auth gate is the ds_user_id cookie: present for a
  // signed-in user unless the case is explicitly loggedOut. The fetch
  // (the badge poll) never resolves, as before.
  if (!opts.loggedOut) dom.window.document.cookie = 'ds_user_id=1234567';
  // Beta builds prepend window.__konvoBeta=true before the cage runs.
  if (opts.beta) dom.window.__konvoBeta = true;
  dom.window.fetch = () => new Promise(() => {});
  // Paywall state, seeded before the cage runs: `paid` is the offline cache a
  // paying user relies on; `bridge` stands in for KonvoStore.swift and gets
  // every postMessage the wall sends, replying via __konvoStoreReply.
  if (opts.paid) dom.window.localStorage.setItem('konvoPaid', '1');
  // Free builds prepend window.__konvoFree=true. welcomed/betaFree are the
  // two markers that mean "this person has already seen the sequence".
  if (opts.free) dom.window.__konvoFree = true;
  if (opts.welcomed) dom.window.localStorage.setItem('konvoWelcomed', '1');
  if (opts.betaFree) dom.window.localStorage.setItem('konvoBetaFree', '1');
  if (opts.seed) for (const k in opts.seed) dom.window.localStorage.setItem(k, opts.seed[k]);
  // The notifications page (Sep 2) shows once per install; walks that are
  // not about it model an install already asked. askNotify: true asks.
  if (!opts.askNotify) dom.window.localStorage.setItem('konvoNotifyAsked', '1');
  if (opts.sseed) for (const k in opts.sseed) dom.window.sessionStorage.setItem(k, opts.sseed[k]);
  if (opts.patch) dom.window.localStorage.setItem('konvoPatch', JSON.stringify(opts.patch));
  if (opts.bridge) dom.window.webkit = { messageHandlers: { konvoStore: {
    postMessage: m => opts.bridge(m, dom) } } };
  // jsdom refuses to navigate and locks window.location, so shadow `location`
  // with a recorder. dom.went holds every place the cage tried to send us.
  dom.went = [];
  const q = path.indexOf('?');
  dom.window.__loc = {
    hostname: 'www.instagram.com',
    pathname: q < 0 ? path : path.slice(0, q),
    search: q < 0 ? '' : path.slice(q),
    hash: opts.hash || '',
    href: 'https://www.instagram.com' + path,
    replace: t => dom.went.push(t),
    assign: t => dom.went.push(t),
    reload: () => dom.went.push('reload'),
  };
  dom.window.eval(`(function (location) {${CAGE}})(window.__loc)`);
  open.push(dom);
  return dom;
}
const settle = ms => new Promise(r => setTimeout(r, ms || 1000));
// The cage installs setIntervals; without this node never exits.
process.on('exit', () => open.forEach(d => d.window.close()));

(async () => {
  // 1. Everything feed-shaped stays caged. Home is in the list: in-app posting
  //    is gone, so nothing needs "/" to be reachable, and the feed can no
  //    longer render even behind CSS. The two exemptions — a sent reel (7) and
  //    stories (8) — are each asserted in both directions below.
  const leaks = ['/', '/?variant=following', '/reels/', '/explore/',
    '/someuser/reels/', '/someuser/tagged/'].map(p => [p, boot(p, '')]);
  await settle();
  for (const [p, d] of leaks) {
    assert(d.went.includes('/direct/inbox/'), `${p} must be caged`);
  }

  // 2. What the injected CSS does and does not shut. jsdom will not evaluate
  //    :has(), so assert on the rules themselves.
  const sheets = [...boot('/direct/inbox/', '')
    .window.document.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(!/aria-label="Notifications"/.test(sheets),
    'the notifications heart must stay visible on the phone');
  const deskSheets = [...boot('/direct/inbox/', '', { ua: DESKTOP })
    .window.document.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(!/aria-label="Notifications"/.test(deskSheets),
    'the desktop heart stays - flip-flopped twice, re-added by request 2026-07-31');
  // Avatars used to be inert (pointer-events:none) because profiles were
  // unreachable. Profiles are a deliberate doorway now, and that rule also
  // killed taps on the notes tray - which is built out of avatars - so
  // liking a friend's note did nothing. Avatars must stay TAPPABLE.
  assert(!/pointer-events:\s*none/.test(sheets),
    'avatars must stay tappable - notes are avatars, and profiles are open now');
  assert(!/a:has\(svg\[aria-label="Messages"\]\)/.test(sheets),
    'Messages must stay: it is the only way back to the inbox from a profile');
  assert(/aria-label="New post"/.test(sheets),
    'the + stays hidden: builds 28-29 proved web posting routes through "/" (settled 2026-07-31)');
  //     Doors keyed on English labels stay open on a French phone (live
  //     DOM, Aug 31: "Options", an unlabelled Threads link, "Précédent").
  //     These are their language-proof twins, verified on that DOM.
  assert(/a\[href\^="\/accounts\/settings"\]/.test(sheets), 'the Settings gear by href');
  assert(/a\[href\*="threads\.com"\]/.test(sheets), 'the Threads link by href');
  assert(/html\.im-inbox a:has\(polyline\[points="9\.276 4\.726 2\.001 12\.004 9\.276 19\.274"\]\):not\(\.im-keep-back\)/.test(sheets),
    'the inbox back chevron by its geometry, the same in every locale');
  assert(/a\[href="\/direct\/requests\/"\]/.test(sheets),
    'the Requests tab by href - the English text scan is gone');
  assert(!/hideRequests/.test(CAGE), 'no English text scan for the Requests tab');

  // 3. The nav's Profile entry is an avatar link with no nav ancestor and no
  //     aria-label - only its position outside <main> tells it apart from the
  //     faces that must stay visible.
  const avatar = '<a href="/me/"><img alt="me\'s profile picture"><span>Profile</span></a>';
  const rail = boot('/direct/inbox/', avatar + '<main>' + avatar + '</main>');
  await settle();
  const links = [...rail.window.document.querySelectorAll('a[href="/me/"]')];
  assert(links[0].style.display === 'none', "the nav's Profile entry must be hidden");
  assert(links[1].style.display !== 'none',
    'avatars inside main are content - hiding them leaves a hole in the profile header');

  // 4. Profiles themselves are open now: you cannot message someone you just
  //     met without first reaching their profile.
  const profiles = ['/someuser/', '/some.user_1', '/accounts/edit/',
    '/p/abc/', '/tv/xyz/'].map(p => [p, boot(p, '')]);
  await settle();
  for (const [p, d] of profiles) {
    assert(!d.went.includes('/direct/inbox/'), `${p} must not be caged`);
  }

  // 5. Tapping media in a thread must now REACH Instagram, so the reel someone
  //    sent actually plays. This assertion is the exact inverse of what it used
  //    to be: the swallower that blocked these taps has been deleted. Covers all
  //    three shapes the tap really lands on: the <video>, a poster <img>
  //    thumbnail (what a sent reel renders as), and a transparent overlay
  //    sitting on top of the thumbnail.
  const shapes = {
    video: '<div id="bubble"><video src="r.mp4"></video></div>',
    thumbnail: '<div id="bubble"><img src="poster.jpg"></div>',
    overlay: '<div id="bubble"><div id="hit"><img src="poster.jpg"></div></div>',
  };
  for (const [name, html] of Object.entries(shapes)) {
    const d = boot('/direct/t/123/', html);
    let viewerOpened = false;
    d.window.document.getElementById('bubble')      // Instagram's own handler
      .addEventListener('click', () => { viewerOpened = true; });
    const target = name === 'overlay' ? '#hit' : (name === 'video' ? 'video' : 'img');
    const ev = new d.window.MouseEvent('click', { bubbles: true, cancelable: true });
    d.window.document.querySelector(target).dispatchEvent(ev);
    assert(viewerOpened, `${name}: tap must reach Instagram so the reel plays`);
    assert(!ev.defaultPrevented, `${name}: tap must not be swallowed any more`);
  }

  // ...and ordinary taps in a thread must still work, as they always did.
  const composer = boot('/direct/t/123/', '<div id="send"><span>Send</span></div>');
  let sent = false;
  composer.window.document.getElementById('send').addEventListener('click', () => { sent = true; });
  composer.window.document.querySelector('span').dispatchEvent(
    new composer.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  assert(sent, 'non-media taps in a thread must still work');

  // 5b. A link someone sent goes to the real browser, not nowhere and not
  //     into the cage. Instagram's own links must be left alone, or every
  //     in-app navigation would be handed to Safari.
  const link = boot('/direct/t/123/',
    '<a href="https://canva.link/u471" target="_blank">Untitled design</a>' +
    '<a href="https://www.instagram.com/direct/t/9/" id="own">thread</a>');
  const opened = [];
  link.window.__TAURI_INTERNALS__ = { invoke: (cmd, args) => { opened.push([cmd, args.url]); return Promise.resolve(); } };
  const ext = new link.window.MouseEvent('click', { bubbles: true, cancelable: true });
  link.window.document.querySelector('a[target="_blank"]').dispatchEvent(ext);
  assert(ext.defaultPrevented, 'an external link must not be left to window.open');
  assert.deepStrictEqual(opened, [['plugin:opener|open_url', 'https://canva.link/u471']],
    'the link should have been handed to the real browser');
  const own = new link.window.MouseEvent('click', { bubbles: true, cancelable: true });
  link.window.document.getElementById('own').dispatchEvent(own);
  assert(!own.defaultPrevented, "Instagram's own links must stay in the app");
  assert.strictEqual(opened.length, 1, 'only external links go to the browser');

  // 5c. Mobile DM bubbles and story link stickers use window.open, a silent
  //     no-op in a webview - the tap died there, on device, twice. It must
  //     route out like a click, with Meta's l.instagram.com linkshim
  //     unwrapped so the browser gets the real destination, and identical
  //     back-to-back opens (anchor handler + Instagram's own window.open on
  //     one tap) must collapse into one Safari tab.
  const sticker = boot('/stories/bob/314/', '');
  const stickerOpened = [];
  sticker.window.__TAURI_INTERNALS__ =
    { invoke: (cmd, args) => { stickerOpened.push(args.url); return Promise.resolve(); } };
  sticker.window.open('https://l.instagram.com/?u=https%3A%2F%2Fshop.example%2Fx&e=ATO');
  assert.deepStrictEqual(stickerOpened, ['https://shop.example/x'],
    'a story link sticker must reach the real browser, unwrapped');
  sticker.window.open('https://l.instagram.com/?u=https%3A%2F%2Fshop.example%2Fx&e=ATO');
  assert.strictEqual(stickerOpened.length, 1, 'one tap must not open Safari twice');
  sticker.window.open('https://www.instagram.com/p/abc/');
  assert.strictEqual(stickerOpened.length, 1, "Instagram's own new-tab opens stay in the app");
  assert.strictEqual(sticker.window.__loc.href, 'https://www.instagram.com/p/abc/',
    'an in-app new-tab open must navigate in place instead');

  //     ...and a linkshim-wrapped <a> in a DM goes out unwrapped, not into
  //     the cage as an instagram.com navigation.
  const shim = boot('/direct/t/123/',
    '<a href="https://l.instagram.com/?u=https%3A%2F%2Fnews.example%2Fa" target="_blank">news</a>');
  const shimOpened = [];
  shim.window.__TAURI_INTERNALS__ =
    { invoke: (cmd, args) => { shimOpened.push(args.url); return Promise.resolve(); } };
  const sev = new shim.window.MouseEvent('click', { bubbles: true, cancelable: true });
  shim.window.document.querySelector('a').dispatchEvent(sev);
  assert(sev.defaultPrevented, 'a linkshim anchor must not navigate the webview');
  assert.deepStrictEqual(shimOpened, ['https://news.example/a'],
    'the linkshim must unwrap to the real URL');

  // 6. Regression guard: inbox rows use avatar images as their tap target, so
  //    the media blocker must not reach the conversation list.
  const list = boot('/direct/inbox/', '<div id="row"><img src="avatar.jpg"><span>aliisa</span></div>');
  let openedChat = false;
  list.window.document.getElementById('row').addEventListener('click', () => { openedChat = true; });
  list.window.document.querySelector('img').dispatchEvent(
    new list.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  assert(openedChat, 'tapping a conversation avatar must still open the chat');

  // 7. A reel someone sent is watchable, but only that one. The permalink and
  //    the feed differ by a single letter, so both directions are asserted:
  //    tightening the pattern back to /reels?/ re-cages what a friend sent,
  //    loosening it to /reel/ opens the infinite feed.
  const reel = boot('/reel/Cabc123/', '', { ua: DESKTOP });
  await settle();
  assert(!reel.went.includes('/direct/inbox/'), 'a sent reel must be watchable');
  const feed = boot('/reels/', '', { ua: DESKTOP });
  await settle();
  assert(feed.went.includes('/direct/inbox/'), 'the reels feed must stay caged');

  // ...and there must be no way to swipe, scroll, or arrow out of it into the
  // next one. wheel is the Mac, touchmove is the phone, and neither handler is
  // UA-gated - so the phone gets its own boot rather than a second dispatch
  // against the desktop one.
  const wheel = new reel.window.Event('wheel', { bubbles: true, cancelable: true });
  reel.window.document.body.dispatchEvent(wheel);
  assert(wheel.defaultPrevented, 'scrolling out of a reel must be blocked');

  const phone = boot('/reel/Cabc123/', '', { ua: IPHONE });
  await settle();
  assert(!phone.went.includes('/direct/inbox/'), 'a sent reel must be watchable on the phone too');
  const swipe = new phone.window.Event('touchmove', { bubbles: true, cancelable: true });
  phone.window.document.body.dispatchEvent(swipe);
  assert(swipe.defaultPrevented, 'swiping out of a reel must be blocked');

  // ...and the phone's viewer, which never changes the URL, so it is recognised
  // by a <video> that fills the viewport instead. Confirmed on device: without
  // this, swiping in the phone's player walks into suggested reels. jsdom has no
  // layout, so the rect is stubbed - the height ratio is the whole assertion.
  const player = boot('/direct/t/123/', '<video src="r.mp4"></video>', { ua: IPHONE });
  const vid = player.window.document.querySelector('video');
  vid.getBoundingClientRect = () => ({ height: player.window.innerHeight });
  const flick = new player.window.Event('touchmove', { bubbles: true, cancelable: true });
  let instagramSaw = false;
  player.window.document.body.addEventListener('touchmove', () => { instagramSaw = true; });
  player.window.document.body.dispatchEvent(flick);
  assert(flick.defaultPrevented, 'swiping in the phone player must be blocked');
  assert(!instagramSaw, "the swipe must never reach Instagram's own handler");

  // ...but a small video bubble in a thread is not the player, so the
  // conversation still scrolls past it.
  const bubble = boot('/direct/t/123/', '<video src="r.mp4"></video>', { ua: IPHONE });
  bubble.window.document.querySelector('video').getBoundingClientRect =
    () => ({ height: 120 });
  const past = new bubble.window.Event('touchmove', { bubbles: true, cancelable: true });
  bubble.window.document.body.dispatchEvent(past);
  assert(!past.defaultPrevented, 'a thread with a video clip must still scroll');

  // ...and /reel/ with no code after it is the feed by another name.
  const bare = boot('/reel/', '', { ua: DESKTOP });
  await settle();
  assert(bare.went.includes('/direct/inbox/'), 'bare /reel/ must stay caged');

  // ...and the player must not be silent. Instagram ships it muted; a reel a
  // friend sent is meant to be heard. Small video bubbles in a thread keep
  // Instagram's own muted autoplay, which is what you want scrolling a chat.
  const sound = boot('/direct/t/123/',
    '<video id="big"></video><video id="small"></video><audio id="track"></audio>',
    { ua: IPHONE });
  const big = sound.window.document.getElementById('big');
  const small = sound.window.document.getElementById('small');
  const track = sound.window.document.getElementById('track');
  for (const e of [big, small, track]) e.muted = true;
  big.getBoundingClientRect = () => ({ height: sound.window.innerHeight });
  small.getBoundingClientRect = () => ({ height: 100 });
  track.getBoundingClientRect = () => ({ height: 0 });
  big.dispatchEvent(new sound.window.Event('playing'));
  assert(!big.muted, 'the reel player must be unmuted');
  assert(!track.muted, 'a separate audio stream must be unmuted too');
  assert(small.muted, 'a clip in the thread behind the player must stay muted');

  // ...and muting it by hand must stick, which is why this is driven by media
  // events rather than by sweep.
  big.muted = true;
  sound.window.document.body.appendChild(sound.window.document.createElement('div'));
  await settle(50);
  assert(big.muted, 'unmute must not fight the user muting it back');

  const down = new reel.window.KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true, cancelable: true });
  reel.window.document.body.dispatchEvent(down);
  assert(down.defaultPrevented, 'arrowing to the next reel must be blocked');
  const space = new reel.window.KeyboardEvent('keydown', { key: ' ', bubbles: true, cancelable: true });
  reel.window.document.body.dispatchEvent(space);
  assert(!space.defaultPrevented, 'space must still pause the video');

  // ...and none of that may leak into a thread, where scrolling back through
  // the conversation is the whole point.
  const thread = boot('/direct/t/123/', '', { ua: IPHONE });
  const scroll = new thread.window.Event('touchmove', { bubbles: true, cancelable: true });
  thread.window.document.body.dispatchEvent(scroll);
  assert(!scroll.defaultPrevented, 'a thread must still scroll');

  // 8. Stories are watchable: viewer and highlights URLs survive on both
  //    platforms. The way out needs no lock of its own — the viewer only walks
  //    people you follow, and its exit lands on "/", which test 1 cages.
  const stories = ['/stories/bob/3141/', '/stories/highlights/17/'].flatMap(p =>
    [[p, boot(p, '', { ua: DESKTOP })], [p, boot(p, '')]]);
  await settle();
  for (const [p, d] of stories) {
    assert(!d.went.includes('/direct/inbox/'), `${p} must be watchable`);
  }

  // 8b. A post page is not the reel player: a tall video post must not trip
  //     the gesture lock, or comments stop scrolling and the desktop's
  //     next/prev arrows through a profile's grid die.
  const post = boot('/p/abc123/', '<video src="v.mp4"></video>', { ua: DESKTOP });
  post.window.document.querySelector('video').getBoundingClientRect =
    () => ({ height: post.window.innerHeight });
  const postWheel = new post.window.Event('wheel', { bubbles: true, cancelable: true });
  post.window.document.body.dispatchEvent(postWheel);
  assert(!postWheel.defaultPrevented, 'a post page must scroll even with a tall video');

  // 9. The phone's notifications doorway. The mobile inbox renders no tab bar
  //    (confirmed by screenshot on device), so the cage injects its own heart
  //    linking to Instagram's activity page - phone-only.
  const heartPhone = boot('/direct/inbox/', '');
  const h = heartPhone.window.document.getElementById('im-heart');
  // /notifications/ on the phone, /accounts/activity/ on the Mac: measured
  // on device - pushing the desktop path made Instagram render
  // /notifications/ anyway, which is what the full page load was for.
  assert(h && h.getAttribute('href') === '/notifications/',
    'the phone inbox must carry the injected heart, pointed at the phone route');
  assert(!boot('/direct/inbox/', '', { ua: DESKTOP }).window.document.getElementById('im-heart'),
    'no heart on the Mac - tried in build 25, reverted same-day');
  const activity = boot('/accounts/activity/', '');
  await settle();
  assert(!activity.went.includes('/direct/inbox/'), 'the activity page must stay reachable');

  // The build-29 /create/story/ probe is gone: tested on device 2026-07-31,
  // Instagram redirected it through "/", so no posting doorway may exist.
  assert(!heartPhone.window.document.getElementById('im-create'),
    'the story probe must stay deleted - the experiment is settled');

  // Personal build: the paywall, welcome sequence, invites, trial reminder,
  // rating ask and Screen Time sections that stood here tested features this
  // build turns off (cached() is always true, entitled() always yes,
  // screenTimeEnabled false). Their replacements are test_accounts.js,
  // test_gestures.js and test_stories.js. What follows still applies.

  //     The login count is a fact about the session, not the wall (Aug
  //     31): an entitled restorer is dismissed before the wall mounts,
  //     and the old wall-mount tracking missed every one - six silent
  //     sign-ins on build 60 alone. Once per install, wall or no wall.
  const restLog = [];
  const restorer = boot('/direct/inbox/', '', { bridge: (m, d) => {
    if (m.cmd === 'track') restLog.push(m.event);
    if (m.cmd === 'entitlements') d.window.__konvoStoreReply(m.id, { entitled: true });
  } });
  await settle(3400);   // boot verify + several enforce sweeps
  assert(!restorer.window.document.getElementById('im-pay'),
    'an entitled session must never see the wall');
  assert.strictEqual(restLog.filter(e => e === 'login_succeeded').length, 1,
    'the dismissed-wall restorer still counts as a login, exactly once');

  //     Opening a conversation is the only signal that the app was USED
  //     rather than merely launched, so it must fire once per crossing
  //     into a thread and never on the inbox or on a repeat sweep.
  //     enforce() runs on an 800ms interval, so every wait clears one tick.
  const seen = [];
  const threads = boot('/direct/inbox/', '', {
    bridge: m => { if (m.cmd === 'track') seen.push(m.event); } });
  const opens = () => seen.filter(e => e === 'thread_opened').length;
  await settle(900);
  assert(opens() === 0, 'sitting on the inbox must not count as opening a conversation');
  threads.window.__loc.pathname = '/direct/t/12345/';
  await settle(900);
  assert(opens() === 1, 'entering a thread must report exactly one thread_opened');
  await settle(900);
  assert(opens() === 1, 'staying in the same thread must not report again');
  threads.window.__loc.pathname = '/direct/inbox/';
  await settle(900);
  threads.window.__loc.pathname = '/direct/t/98765/';
  await settle(900);
  assert(opens() === 2, 'a second conversation must report again');
  //     The event carries nothing identifying - no thread id, ever.
  assert(!JSON.stringify(seen).includes('12345'),
    'thread_opened must never carry a thread id');

  //     The #konvo fragment from the onboarding persists into this origin.
  //     Since the motive screen was removed it carries the weekly hours
  //     alone, and what consumes them is the pre-paywall impact screen.
  const quiz = boot('/direct/inbox/', '', { hash: '#konvo=9' });
  await settle(8400);
  assert.strictEqual(quiz.window.localStorage.getItem('konvoQuiz'), '9',
    'the fragment must persist into instagram.com-origin storage');

  //     Login friction: the stages are Instagram's own routes. Each must
  //     report once per document, never on the interval sweep, and never
  //     for a signed-in visit - that is navigation, not friction.
  const stages = [];
  const stageBridge = m => {
    if (m.cmd === 'track' && m.event === 'login_step') stages.push(m.props.stage);
  };
  const chal = boot('/challenge/', '', { loggedOut: true, bridge: stageBridge });
  await settle(900);
  assert.deepStrictEqual(stages, ['challenge'],
    'a logged-out challenge page must report login_step:challenge once');
  await settle(900);
  assert.deepStrictEqual(stages, ['challenge'],
    'the interval sweep must not repeat the stage');
  const twofa = boot('/accounts/login/two_factor/', '',
    { loggedOut: true, bridge: stageBridge });
  await settle(900);
  assert.deepStrictEqual(stages, ['challenge', 'two_factor'],
    'two_factor must win over its /accounts/login prefix');
  const plainLogin = boot('/accounts/login/', '',
    { loggedOut: true, bridge: stageBridge });
  await settle(900);
  assert.deepStrictEqual(stages, ['challenge', 'two_factor', 'login'],
    'the plain login page must report as its own stage');
  const signedChal = boot('/challenge/', '', { bridge: stageBridge });
  await settle(900);
  assert.deepStrictEqual(stages, ['challenge', 'two_factor', 'login'],
    'a signed-in challenge visit must not report');

  //     The search-mode back arrow (Aug 24): hidden by the cage's CSS, its
  //     rect is zeros, so it is found by structure - same subtree as the
  //     search input - and tagged .im-keep-back on the sweep.
  const searchHtml = `<header><a href="/"><svg aria-label="Back"></svg></a></header>
    <div><div><a href="#back"><svg aria-label="Back"></svg></a><input type="text" placeholder="Search"></div></div>`;
  const searchPage = boot('/direct/inbox/', searchHtml, { bridge: () => {} });
  await settle(1000);
  const sdoc2 = searchPage.window.document;
  assert(sdoc2.querySelector("a[href='#back']").classList.contains('im-keep-back'),
    'the arrow beside the search input must be tagged to survive the hiding');
  assert(!sdoc2.querySelector("header a").classList.contains('im-keep-back'),
    'the header escape arrow must stay hidden');
  //     The same two arrows on a French phone: no "Back" label anywhere,
  //     only the chevron geometry. Tagging must still find the search one.
  const PL = '<polyline points="9.276 4.726 2.001 12.004 9.276 19.274"></polyline>';
  const searchFr = `<header><div role="button"><svg aria-label="Précédent">${PL}</svg></div></header>
    <div><div><a href="#back"><svg aria-label="Précédent">${PL}</svg></a><input type="text" placeholder="Rechercher"></div></div>`;
  const searchPageFr = boot('/direct/inbox/', searchFr, { bridge: () => {} });
  await settle(1000);
  const sdocFr = searchPageFr.window.document;
  assert(sdocFr.querySelector("a[href='#back']").classList.contains('im-keep-back'),
    'the French search arrow must be tagged by geometry, not by an English label');
  assert(!sdocFr.querySelector("header div").classList.contains('im-keep-back'),
    'the French header escape arrow must stay hidden');
  //     Message Requests (user report, Sep 5): the page is pushed over the
  //     inbox like a thread and its arrow goes BACK to the inbox, so no
  //     inbox rule may hide it. Counting the route as the inbox did.
  const reqHtml = `<header><a href="/direct/inbox/"><svg aria-label="Back">${PL}</svg></a><h1>Message requests</h1></header>`;
  const reqPage = boot('/direct/requests/', reqHtml, { bridge: () => {} });
  await settle(600);
  const rqdoc = reqPage.window.document;
  const rSheets = [...rqdoc.querySelectorAll('style')].map(x => x.textContent).join('\n');
  const backRules = rSheets.match(/html\.im-inbox[^{,]*?(Back|9\.276)[^{,]*/g) || [];
  assert(backRules.length >= 6, 'the inbox back-arrow rules are still there for the inbox itself');
  assert(!rqdoc.documentElement.classList.contains('im-inbox') &&
    !backRules.some(r => rqdoc.querySelector('header a').matches(r.trim())),
    'the Message Requests page is not the inbox: its back-to-inbox arrow stays visible');

  //     Login drop-off detail (Aug 23): taps by label, submits, the error
  //     Instagram shows (as an enum, never its text), and going to the
  //     background with the page up. Nothing typed ever leaves the page.
  const detail = [];
  const loginHtml = `<form id="f"><input name="username" value="alex.chen"><input name="password" type="password" value="hunter2">
    <button type="submit">Log in</button></form><a href="/accounts/password/reset/">Forgot password?</a>
    <button>Continue as alex.chen</button><div id="errbox"></div>`;
  const lp = boot('/accounts/login/', loginHtml, { loggedOut: true, bridge: m => {
    if (m.cmd === 'track') detail.push([m.event, m.props]);
  } });
  await settle(900);
  const ldoc2 = lp.window.document;
  const lclick = el => el.dispatchEvent(new lp.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  lclick(ldoc2.querySelector('a'));
  lclick(ldoc2.querySelectorAll('button')[1]);
  //     The Passwords-key hint: shown once on the first login field focus,
  //     gone on submit.
  //     Named before focus is read: a freshly inserted field is hinted by
  //     the observer, without waiting for the sweep.
  const late = ldoc2.createElement('input'); late.name = 'username'; late.type = 'text';
  ldoc2.getElementById('f').appendChild(late);
  await settle(50);
  assert.strictEqual(late.getAttribute('autocomplete'), 'username',
    'a field that appears late must be named at once, not on the next sweep');
  //     The hint waits for Instagram's logo to lay out; with none in this
  //     fixture it appears after the retry cap, still untapped.
  assert(!ldoc2.getElementById('im-keytip'),
    'no hint while the logo could still appear');
  await settle(4200);
  assert(/Press \u201CPasswords\u201D above your keyboard and search Instagram to find your account\./.test(
    (ldoc2.getElementById('im-keytip') || {}).textContent || ''),
    'landing on the sign-in form must show the Passwords-key hint, untapped');
  ldoc2.querySelector('input[name=username]').dispatchEvent(new lp.window.Event('focusin', { bubbles: true }));
  ldoc2.querySelector('input[name=password]').dispatchEvent(new lp.window.Event('focusin', { bubbles: true }));
  assert.strictEqual(ldoc2.querySelectorAll('#im-keytip').length, 1, 'the hint shows once, not per field');
  //     Instagram's Log in is a React button, not a form submit (Sep 1):
  //     the tap with a filled password is the submit, and the native
  //     submit right after it is the same attempt, counted once.
  ldoc2.querySelector('input[name=password]').value = 'hunter2';
  ldoc2.getElementById('f').insertAdjacentHTML('beforeend', '<button type="button" id="loginbtn">Log in</button>');
  ldoc2.getElementById('loginbtn').dispatchEvent(new lp.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  ldoc2.getElementById('f').dispatchEvent(new lp.window.Event('submit', { bubbles: true, cancelable: true }));
  assert(!ldoc2.getElementById('im-keytip'), 'submit takes the hint down');
  ldoc2.getElementById('errbox').innerHTML =
    '<p role="alert" id="slfErrorAlert">Sorry, your password was incorrect. Please double-check your password.</p>' +
    '<div role="dialog"><h3>Something went wrong</h3><p>Please try again.</p><button>Try again</button></div>';
  await settle(900);
  Object.defineProperty(ldoc2, 'visibilityState', { value: 'hidden', configurable: true });
  ldoc2.dispatchEvent(new lp.window.Event('visibilitychange'));
  const names = detail.map(d => d[0]);
  assert(names.includes('login_step'), 'the stage still reports');
  const taps = detail.filter(d => d[0] === 'login_tap').map(d => d[1].label);
  assert.deepStrictEqual(taps, ['forgot password?', 'continue as', 'log in'],
    'taps report their label, and a saved-login button loses the name');
  const sub = detail.find(d => d[0] === 'login_submitted');
  assert(sub && sub[1].stage === 'login' && sub[1].attempt === 1, 'a submit reports the stage and attempt');
  const err = detail.find(d => d[0] === 'login_error');
  //     Two attempts by now: the saved-login "Continue as" tap with a
  //     filled password counts (it IS a login attempt), then the Log in tap.
  assert(err && err[1].error === 'wrong_password' && err[1].submits === 2,
    'an Instagram error reports as an enum with the submit count');
  assert.strictEqual(detail.filter(d => d[0] === 'login_error').length, 2,
    'each distinct error reports once, not on every sweep');
  assert(detail.some(d => d[0] === 'login_error' && d[1].error === 'generic'),
    'the phone page\'s error dialog (role=dialog) is seen and classified');
  assert.strictEqual(detail.filter(d => d[0] === 'login_submitted').length, 2,
    'the Log in tap and the native submit that follows it are one attempt (two with the earlier Continue as)');
  const left = detail.find(d => d[0] === 'login_left');
  assert(left && left[1].stage === 'login' && left[1].submits === 2 && typeof left[1].seconds === 'number',
    'backgrounding with the page up reports where and after how many tries');
  const blob = JSON.stringify(detail);
  assert(!/alex\.chen|hunter2|double-check/.test(blob),
    'nothing typed and no error text may ever reach the bridge');
  //     Build 91 behavior, kept on purpose (Sep 1): NO ServiceWorker*
  //     stubs of any kind. Builds 92/93 defined the class globals and
  //     navigator.serviceWorker to "fix" a boot crash; on device, build
  //     91's cage.js boots fine WITHOUT them, and defining them made
  //     Instagram feature-detect service-worker support and route every
  //     chat's message load through a worker that never runs (chats hung,
  //     zero network). Matthew pinned it; the differential run proved it.
  const swBoot = boot('/direct/inbox/', '');
  await settle(300);
  assert.strictEqual(typeof swBoot.window.ServiceWorkerRegistration, 'undefined',
    'no ServiceWorkerRegistration stub: defining it broke chat loading (build 92/93 regression)');
  assert.strictEqual(typeof swBoot.window.navigator.serviceWorker, 'undefined',
    'no navigator.serviceWorker stub: its presence made Instagram take the broken SW path');

  //     A dialog that greets the page (cookie consent) with nothing
  //     submitted is not an error: it fired login_error {other, submits: 0}
  //     within 4s on the very first build 90 device (Sep 1).
  const cookieEvents = [];
  const cookiePage = boot('/accounts/login/', '<div id="cb"></div><input name="username"><input name="password" type="password">',
    { loggedOut: true, bridge: m => { if (m.cmd === 'track') cookieEvents.push(m.event); } });
  await settle(1500);
  cookiePage.window.document.getElementById('cb').innerHTML =
    '<div role="dialog"><p>Allow the use of cookies in this browser?</p><button>Allow all cookies</button></div>';
  await settle(1200);
  assert(!cookieEvents.includes('login_error'),
    'a dialog on an untouched login page (cookie consent) must not report as a login error');
  //     The sign-in sheet (Sep 1): Safari's in-app sheet, drawn by Konvo
  //     around Instagram's own page so the session stays in this webview.
  //     Strip bound to the live URL, footer says whose page it is, Done
  //     reveals Konvo's own page, the reset route has a way back, and the
  //     black band above is native (appearance "black"). Nothing typed
  //     leaves the page through any of it.
  const sheetMsgs = [];
  const sheetPage = boot('/accounts/login/', loginHtml, { loggedOut: true,
    bridge: m => sheetMsgs.push(m) });
  const sdoc = sheetPage.window.document;
  //     The rise is a class for the first 700ms of the document.
  await settle(100);
  assert(sdoc.documentElement.classList.contains('im-rise'), 'the first arrival rises like a presented sheet');
  await settle(800);
  assert(!sdoc.documentElement.classList.contains('im-rise'), 'the rise class leaves once the animation is over');
  const sclick = sel => sdoc.querySelector(sel).dispatchEvent(
    new sheetPage.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  const acts = () => sheetMsgs.filter(m => m.cmd === 'track' && m.event === 'login_sheet').map(m => m.props.act);
  const looks = () => sheetMsgs.filter(m => m.cmd === 'appearance').map(m => m.productId);
  assert(sdoc.getElementById('im-sheet'), 'a signed-out login page gets the sheet');
  assert(sdoc.documentElement.classList.contains('im-sheet'), 'the page is pushed down under the strip');
  assert.strictEqual(sdoc.querySelector('#im-sheet .ims-host').textContent, 'instagram.com',
    'the strip shows the real host');
  assert.strictEqual(sdoc.querySelector('#im-sheet .ims-path').textContent, '/accounts/login/',
    'the strip shows the real path');
  assert(/Instagram's own page/.test(sdoc.getElementById('im-sheet-foot').textContent) &&
    /Konvo never reads your password/.test(sdoc.getElementById('im-sheet-foot').textContent),
    'the footer says whose page it is');
  // Personal build: everyone counts as paid, so the boot asks for "auto"
  // (the phone's look) before the sheet exists; the sheet's black lands last.
  assert(looks().filter(l => l === 'black').length === 1 && looks()[looks().length - 1] === 'black',
    'the sheet asks native for the black band once, and it is the look that stands');
  //     No Done and no Konvo page behind the sheet (Matthew, build 99 on
  //     device: "no idea why this is here"); Instagram's own Forgot
  //     password is the reset route.
  assert(!sdoc.querySelector('#im-sheet [data-act="done"]') && !sdoc.getElementById('im-connect'),
    'no Done button and nothing behind the sheet');
  assert(sdoc.body.contains(sdoc.getElementById('im-sheet')) && sdoc.body.contains(sdoc.getElementById('im-sheet-foot')),
    'the strip and footer live inside the body');
  assert(/@keyframes ims-rise/.test([...sdoc.querySelectorAll('style')].map(s => s.textContent).join('')) &&
    /prefers-reduced-motion:reduce/.test([...sdoc.querySelectorAll('style')].map(s => s.textContent).join('')),
    'the rise is a CSS animation, gated on the motion preference');
  sclick('[data-act="reload"]');
  assert(sheetPage.went.includes('reload'), 'the reload button reloads Instagram\'s page');
  assert.deepStrictEqual(acts(), ['reload'], 'every sheet action reports as one event with an enum');
  assert(!/alex\.chen|hunter2/.test(JSON.stringify(sheetMsgs)),
    'the sheet never sends what is typed');
  //     The key tip is anchored to the page, not the viewport (build 99
  //     on device: the keyboard scrolled the form up under a fixed tip).
  await settle(4300);
  assert(/position:absolute/.test((sdoc.getElementById('im-keytip') || {}).getAttribute('style') || ''),
    'the key tip scrolls with Instagram\'s page');
  //     The session appearing mid-page (Instagram logs in without a full
  //     load) takes the sheet down and hands the look to the phone.
  sdoc.cookie = 'ds_user_id=1234567';
  await settle(900);
  assert(!sdoc.getElementById('im-sheet') && !sdoc.documentElement.classList.contains('im-sheet'),
    'a session cookie takes the sheet down');
  assert.deepStrictEqual(looks().slice(-2), ['black', 'auto'], 'the band goes with the sheet');
  //     The reset page: the footer changes its line, and coming back to
  //     the app (from the email) offers the way back to sign in.
  const resetMsgs = [];
  const resetPage = boot('/accounts/password/reset/', '<input name="email_or_username">',
    { loggedOut: true, bridge: m => resetMsgs.push(m) });
  await settle(900);
  const rsdoc = resetPage.window.document;
  assert(/Reset it here, then come back and sign in\./.test(rsdoc.getElementById('im-sheet-foot').textContent),
    'the reset page footer says what to do');
  assert(resetMsgs.some(m => m.event === 'login_step' && m.props.stage === 'reset'),
    'arriving on the reset page is a login step');
  assert(!rsdoc.getElementById('im-reset-bar'), 'no way-back bar until the app comes back');
  Object.defineProperty(rsdoc, 'visibilityState', { value: 'hidden', configurable: true });
  rsdoc.dispatchEvent(new resetPage.window.Event('visibilitychange'));
  Object.defineProperty(rsdoc, 'visibilityState', { value: 'visible', configurable: true });
  rsdoc.dispatchEvent(new resetPage.window.Event('visibilitychange'));
  assert(rsdoc.getElementById('im-reset-bar') && /Reset done\?/.test(rsdoc.getElementById('im-reset-bar').textContent),
    'coming back to the reset page offers the way back');
  rsdoc.querySelector('#im-reset-bar [data-act="reset_return"]').dispatchEvent(
    new resetPage.window.MouseEvent('click', { bubbles: true, cancelable: true }));
  assert(resetPage.went.includes('/accounts/login/'), 'Sign in goes back to the login');
  assert(resetMsgs.some(m => m.event === 'login_sheet' && m.props.act === 'reset_return'),
    'the way back reports');
  //     Not for a signed-in visit, not on a Mac, not on the inbox; and a
  //     new document with a session clears the band the last one asked for.
  const signedSheet = boot('/accounts/login/', loginHtml, { bridge: () => {} });
  const macSheet = boot('/accounts/login/', loginHtml, { loggedOut: true, ua: DESKTOP, bridge: () => {} });
  const inboxSheet = boot('/direct/inbox/', '', { bridge: () => {} });
  const afterMsgs = [];
  const afterSheet = boot('/direct/inbox/', '', { sseed: { konvoSheet: '1' }, bridge: m => afterMsgs.push(m) });
  //     The pages after the first (reset, challenge) are the same sheet,
  //     already up: no second rise.
  const secondPage = boot('/accounts/password/reset/', '<input name="email_or_username">',
    { loggedOut: true, sseed: { konvoSheet: '1' }, bridge: () => {} });
  await settle(900);
  assert(secondPage.window.document.getElementById('im-sheet') &&
    !secondPage.window.document.documentElement.classList.contains('im-rise'),
    'the second page of the chain keeps the sheet up without rising again');
  assert(!signedSheet.window.document.getElementById('im-sheet'), 'no sheet over a signed-in visit');
  assert(!macSheet.window.document.getElementById('im-sheet'), 'no sheet on the Mac');
  assert(!inboxSheet.window.document.getElementById('im-sheet'), 'no sheet on the inbox');
  assert(afterMsgs.some(m => m.cmd === 'appearance' && m.productId === 'auto') &&
    !afterSheet.window.sessionStorage.getItem('konvoSheet'),
    'the document after the login clears the band');

  //     Keychain AutoFill (Aug 23): the sweep names the fields for iOS.
  //     Instagram ships them as autocomplete="on", which the keyboard
  //     ignores; username / current-password is what surfaces the saved
  //     password. The two-factor code field gets one-time-code.
  assert.strictEqual(ldoc2.querySelector('input[name=username]').getAttribute('autocomplete'), 'username',
    'the username field must be named for AutoFill');
  assert.strictEqual(ldoc2.querySelector('input[name=password]').getAttribute('autocomplete'), 'current-password',
    'the password field must be named for AutoFill');
  ldoc2.querySelector('input[name=username]').setAttribute('autocomplete', 'on');
  await settle(900);
  assert.strictEqual(ldoc2.querySelector('input[name=username]').getAttribute('autocomplete'), 'username',
    'a re-render that puts "on" back is corrected on the next sweep');
  const tfa = boot('/accounts/login/two_factor/', '<input name="verificationCode" inputmode="numeric" autocomplete="on">',
    { loggedOut: true, bridge: () => {} });
  await settle(900);
  assert.strictEqual(tfa.window.document.querySelector('input').getAttribute('autocomplete'), 'one-time-code',
    'the two-factor code field must offer the SMS code');
  //     The Passwords-key hint is an iOS keyboard affordance: a Mac build
  //     must never show it over the login form (1.3.0).
  const macLogin = boot('/accounts/login/', loginHtml, { loggedOut: true, ua: DESKTOP, bridge: () => {} });
  await settle(4600);
  assert(!macLogin.window.document.getElementById('im-keytip'),
    'the Passwords hint must not appear on macOS');
  const signedLoginDetail = boot('/accounts/login/', loginHtml, { bridge: m => {
    if (m.cmd === 'track' && /^login_(tap|submitted|error|left)$/.test(m.event)) detail.push(['SIGNED', m.event]);
  } });
  await settle(900);
  signedLoginDetail.window.document.getElementById('f').dispatchEvent(
    new signedLoginDetail.window.Event('submit', { bubbles: true, cancelable: true }));
  assert(!detail.some(d => d[0] === 'SIGNED'), 'a signed-in visit to the login route reports no detail');

  //     Session rescue: a logged-out login page asks native for the
  //     cookie snapshot ONCE, and a restored snapshot goes back to the
  //     inbox. WebKit loses cookies on a force-quit soon after login
  //     (a tester relogged every launch, Aug 17); this is the healer.
  const rescueLog = [];
  const rescued = boot('/accounts/login/', '', { loggedOut: true,
    bridge: (m, d) => {
      rescueLog.push(m.cmd === 'track' ? 'track:' + m.event : m.cmd);
      if (m.cmd === 'cookieRestore')
        d.window.__konvoStoreReply(m.id, { restored: true, n: 7 });
    } });
  await settle(1900);
  assert(rescued.went.includes('/direct/inbox/'),
    'a restored session must return to the inbox');
  assert(rescueLog.includes('track:session_restored'),
    'the rescue must be visible in analytics');
  assert.strictEqual(
    rescueLog.filter(c => c === 'cookieRestore').length, 1,
    'the interval sweep must not re-ask for the snapshot');
  const noSnap = boot('/accounts/login/', '', { loggedOut: true,
    bridge: (m, d) => {
      if (m.cmd === 'cookieRestore')
        d.window.__konvoStoreReply(m.id, { restored: false });
    } });
  await settle(900);
  assert(!noSnap.went.includes('/direct/inbox/'),
    'no snapshot means the login page is genuine; stay put');
  const signedLogin = boot('/accounts/login/', '', {
    bridge: m => { if (m.cmd === 'cookieRestore')
      assert.fail('a signed-in login visit must not trigger the rescue'); } });
  await settle(900);

  //     inbox_ready reports what a fresh sign-in actually finds: the
  //     thread count once the inbox settles, and how long that took.
  const ready = [];
  const tready = [];
  const inboxed = boot('/direct/inbox/',
    '<a href="/direct/t/111/">a</a><a href="/direct/t/222/">b</a>' +
    '<a href="/someone/">profile</a><span id="me">matthew_c</span>' +
    '<div role="group">a message</div><div role="textbox"></div>',
    { bridge: m => {
        if (m.cmd === 'track' && m.event === 'inbox_ready') ready.push(m.props);
        if (m.cmd === 'track' && m.event === 'thread_ready') tready.push(m.props);
        if (m.cmd === 'cookieSave') ready.saves = (ready.saves || 0) + 1;
        if (m.cmd === 'review') ready.reviews = (ready.reviews || 0) + 1;
      } });
  // jsdom rects are all zero; give the username element a real one so the
  // title finder (and the identity capture riding on it) can see it.
  inboxed.window.document.getElementById('me').getBoundingClientRect =
    () => ({ width: 100, top: 40 });
  await settle(2600);   // the settle detector caps at 2s before reporting
  assert.strictEqual(ready.length, 1, 'the settled inbox must report once');
  assert.strictEqual(ready[0].threads, 2,
    'only conversation rows count as threads');
  assert(typeof ready[0].ms === 'number' && ready[0].ms >= 0,
    'the time to settle must ride along');
  assert(!JSON.stringify(ready).includes('111'),
    'inbox_ready must never carry a thread id');
  //     Identity rides the first settle: the cookie id plus the handle the
  //     title finder located. Captured once per install, never again.
  assert(ready.saves >= 1,
    'a settled inbox must hand the cookies to native for safekeeping');
  assert.strictEqual(ready[0].$set.ig_user_id, '1234567',
    'the first settle must set the Instagram id');
  assert.strictEqual(ready[0].$set.ig_username, undefined,
    'the handle never goes to PostHog (Sep 3): the id is the only identity');
  assert(!ready.reviews && inboxed.window.localStorage.konvoUseDays === '1'
    && !inboxed.window.localStorage.konvoReviewAsked,
    'a first-day inbox never asks for a rating (5.6.3): it only counts the day');

  //     Page errors report with their message, capped at three a session.
  //     (The stall detector that lived here was removed Aug 31: its
  //     message-row probe never matched Instagram's real markup, so it
  //     reloaded and flagged healthy chats.)
  const errLog = [];
  const errFix = boot('/direct/t/9/', '', { bridge: m => {
    if (m.cmd === 'track') errLog.push(m.event); } });
  await settle(900);
  for (let i = 0; i < 5; i++) {
    errFix.window.dispatchEvent(
      new errFix.window.ErrorEvent('error', { message: 'boom ' + i }));
  }
  assert.strictEqual(errLog.filter(e => e === 'cage_error').length, 3,
    'page errors report with their message, capped at three a session');

  inboxed.window.__loc.pathname = '/direct/t/111/';
  // The 800ms route tick plus the 180ms quiet window: the crossing can
  // take up to ~1.1s to report, so the wait is generous on purpose.
  await settle(1600);
  //     Opening a chat reports how long the switch took to settle - the
  //     "way slower to text" complaint needs a number before any fix.
  assert.strictEqual(tready.length, 1, 'a settled thread must report once');
  assert(typeof tready[0].ms === 'number' && tready[0].ms >= 0,
    'the switch time must ride along');
  assert.strictEqual(tready[0].rows, 1,
    'thread_ready must wait for real message rows, not a quiet skeleton');
  assert.strictEqual(tready[0].composer, true,
    'thread_ready says whether the message box rendered (Sep 7): rows 0 alone cannot tell empty from stuck');
  inboxed.window.__loc.pathname = '/direct/inbox/';
  await settle(2600);
  assert.strictEqual(ready.length, 2, 'returning to the inbox must report again');
  assert(!ready[1].$set, 'identity is captured once per install, not per settle');

  //     A crossing mid-settle abandons the old page's report: settle()
  //     cancels its predecessor, so an inbox the user bounced off never
  //     reports, and only the thread actually reached does.
  const cx = [];
  const crossing = boot('/direct/inbox/', '<div role="group">m</div>',
    { bridge: m => { if (m.cmd === 'track') cx.push(m.event); } });
  // Cross synchronously, the same tick the inbox settle started: a settle
  // needs 180ms of quiet to complete, so this is always mid-settle, with
  // no timer race for a loaded machine to lose.
  crossing.window.__loc.pathname = '/direct/t/77/';
  crossing.window.dispatchEvent(new crossing.window.Event('popstate'));
  await settle(1500);
  assert(!cx.includes('inbox_ready'),
    'a crossing mid-settle must abandon the inbox report');
  assert.strictEqual(cx.filter(e => e === 'thread_ready').length, 1,
    'the thread the user actually reached must report exactly once');

  //     The DM composer must autocorrect: Instagram ships it off, the
  //     cage flips it on, and only in a thread - the inbox search box is
  //     not ours to retrait.
  const dmbox = boot('/direct/t/123/',
    '<div id="cmp" role="textbox" contenteditable="true"' +
    " autocorrect='off' autocapitalize='off' spellcheck='false'></div>");
  await settle(900);
  const cmp = dmbox.window.document.getElementById('cmp');
  assert.strictEqual(cmp.getAttribute('autocorrect'), 'on',
    'the composer must get autocorrect back');
  assert.strictEqual(cmp.getAttribute('autocapitalize'), 'sentences',
    'sentence capitalization comes with it');
  assert.strictEqual(cmp.getAttribute('spellcheck'), 'true',
    'spellcheck comes with it');
  const searchbox = boot('/direct/inbox/',
    '<div id="q" role="textbox" autocorrect="off"></div>');
  await settle(900);
  assert.strictEqual(
    searchbox.window.document.getElementById('q').getAttribute('autocorrect'),
    'off', 'outside a thread the cage must leave textboxes alone');

  console.log('ALL CAGE TESTS PASS');
  process.exit(0);
})();
