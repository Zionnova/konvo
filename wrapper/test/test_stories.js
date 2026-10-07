// The stories page and inbox pull-to-refresh (personal build). The tray
// reply mirrors the shape of Instagram's /api/v1/feed/reels_tray/ fields
// the page reads: user.username, user.profile_pic_url, seen,
// latest_reel_media, has_besties_media.
//
//   node test/test_stories.js      (from wrapper/, after npm install)
const fs = require('fs');
const assert = require('assert');
const { JSDOM } = require('jsdom');

const CAGE = fs.readFileSync(__dirname + '/../src-tauri/src/cage.js', 'utf8');
const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Safari/604.1';
const TRAY = { tray: [
  { user: { username: 'watched.one', profile_pic_url: 'https://scontent.cdninstagram.com/a.jpg' },
    seen: 200, latest_reel_media: 100 },
  { user: { username: 'new_one', profile_pic_url: 'https://evil.example.com/x.jpg' },
    seen: 0, latest_reel_media: 300 },
  { user: { username: 'close.friend' }, seen: 50, latest_reel_media: 400, has_besties_media: true },
  { user: { username: 'bad name<script>' }, seen: 0, latest_reel_media: 1 },
  { broadcast: {} },
] };

const open = [];
function boot(path, opts = {}) {
  const dom = new JSDOM(`<body>${opts.html || ''}</body>`, {
    url: 'https://www.instagram.com' + path, runScripts: 'outside-only', pretendToBeVisual: true,
  });
  const w = dom.window;
  if (opts.nativeShell) w.__konvoNativeShell = true;
  Object.defineProperty(w.navigator, 'userAgent', { value: IPHONE, configurable: true });
  w.document.cookie = 'ds_user_id=1234567';
  w.document.cookie = 'csrftoken=tok123';
  w.localStorage.setItem('konvoNotifyAsked', '1');
  if (opts.sseed) for (const k in opts.sseed) w.sessionStorage.setItem(k, opts.sseed[k]);
  dom.fetched = [];
  w.fetch = (url, init) => {
    dom.fetched.push({ url, init });
    if (url.indexOf('reels_tray') !== -1) {
      if (opts.trayFails) return Promise.resolve({ ok: false, status: 500, json: () => Promise.resolve({}) });
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(opts.tray || TRAY) });
    }
    return new Promise(() => {});
  };
  dom.sent = [];
  w.webkit = { messageHandlers: { konvoStore: { postMessage: m => dom.sent.push(m) } } };
  dom.went = [];
  const q = path.indexOf('?');
  w.__loc = { hostname: 'www.instagram.com', pathname: q < 0 ? path : path.slice(0, q),
    search: '', hash: '', href: 'https://www.instagram.com' + path,
    replace: t => dom.went.push(t), assign: t => dom.went.push(t), reload: () => dom.went.push('reload') };
  w.eval(`(function (location) {${CAGE}})(window.__loc)`);
  open.push(dom);
  return dom;
}
process.on('exit', () => open.forEach(d => d.window.close()));
const wait = ms => new Promise(r => setTimeout(r, ms));
const tap = (dom, el) => el.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true, cancelable: true }));
function touch(dom, type, el, x, y) {
  const e = new dom.window.Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(e, 'touches', { value: type === 'touchend' ? [] : [{ clientX: x, clientY: y }] });
  el.dispatchEvent(e);
  return e;
}

(async () => {
  // 1. The inbox carries a Stories button; it opens the page and asks
  //    Instagram for the tray with its web headers.
  const d = boot('/direct/inbox/');
  const doc = d.window.document;
  const btn = doc.getElementById('im-stories');
  assert(btn, 'the inbox has a Stories button');
  tap(d, btn);
  await wait(30);
  const page = doc.getElementById('im-stories-page');
  assert(page, 'the Stories button opens the stories page');
  const call = d.fetched.find(f => f.url.indexOf('/api/v1/feed/reels_tray/') !== -1);
  assert(call, 'the page asks Instagram for the stories tray');
  assert.strictEqual(call.init.headers['X-CSRFToken'], 'tok123', 'with the session CSRF token');
  assert.strictEqual(call.init.credentials, 'include', 'and the session cookies');

  // Unwatched first, in tray order; watched after. Bad names and entries
  // without a user are dropped; only Instagram's CDN pictures load.
  const names = [...page.querySelectorAll('[data-story]')].map(b => b.getAttribute('data-story'));
  assert.deepStrictEqual(names, ['new_one', 'close.friend', 'watched.one'],
    'unwatched stories come first; malformed entries are skipped');
  const byName = n => page.querySelector(`[data-story="${n}"]`);
  assert(byName('new_one').classList.contains('fresh') && !byName('watched.one').classList.contains('fresh'),
    'unwatched stories get the colored ring');
  assert(byName('close.friend').classList.contains('close'), 'close friends stories are marked');
  assert(!/evil\.example/.test(page.innerHTML), 'a picture off Instagram\'s CDN is never loaded');
  assert(/cdninstagram\.com\/a\.jpg/.test(page.innerHTML), 'a CDN picture is shown');

  // 2. A tap opens Instagram's own viewer for that person and remembers
  //    to bring the page back.
  tap(d, byName('close.friend'));
  assert.deepStrictEqual(d.went.slice(-1), ['/stories/close.friend/'], 'a tap opens that story in Instagram\'s viewer');
  assert(parseInt(d.window.sessionStorage.getItem('konvoStoriesBack'), 10) > 0, 'the way back is remembered');

  // Close shuts the page.
  tap(d, page.querySelector("[data-act='close']"));
  assert(!doc.getElementById('im-stories-page'), 'Close shuts the stories page');

  // 3. Back from the viewer (the cage lands on the inbox): the page returns
  //    once; a stale marker does not reopen it.
  const back = boot('/direct/inbox/', { html: '<span id="me">me.main</span>', sseed: { konvoStoriesBack: String(Date.now()) } });
  await wait(2600);
  assert(back.window.document.getElementById('im-stories-page'), 'returning from the viewer reopens the stories page');
  assert.strictEqual(back.window.sessionStorage.getItem('konvoStoriesBack'), null, 'only once');
  const stale = boot('/direct/inbox/', { sseed: { konvoStoriesBack: String(Date.now() - 2 * 3600000) } });
  await wait(2600);
  assert(!stale.window.document.getElementById('im-stories-page'), 'an old marker does not reopen the page');

  // 4. A failed tray shows a retry, which asks again.
  const fail = boot('/direct/inbox/', { trayFails: true });
  tap(fail, fail.window.document.getElementById('im-stories'));
  await wait(30);
  const retry = fail.window.document.querySelector("#im-stories-page [data-act='retry']");
  assert(retry, 'a failed load offers Try again');
  const before = fail.fetched.length;
  tap(fail, retry);
  assert(fail.fetched.length === before + 1, 'Try again asks Instagram again');
  const empty = boot('/direct/inbox/', { tray: { tray: [] } });
  tap(empty, empty.window.document.getElementById('im-stories'));
  await wait(30);
  assert(/No new stories/.test(empty.window.document.getElementById('im-stories-page').textContent),
    'an empty tray says so');

  // 5. In the viewer, an ad is skipped with the viewer's own Next.
  const ad = boot('/stories/someone/123/', { html:
    '<div><span>Sponsored</span></div><div role="button" aria-label="Next" id="next"></div>' });
  let nexts = 0;
  ad.window.document.getElementById('next').addEventListener('click', () => nexts++);
  ad.window.Element.prototype.getClientRects = function () { return [{}]; };
  await wait(900);   // the check runs every 700ms
  assert.strictEqual(nexts, 1, 'a sponsored story is skipped');
  const friend = boot('/stories/someone/456/', { html: '<div><span>2h</span></div><div role="button" aria-label="Next" id="next"></div>' });
  let fnext = 0;
  friend.window.document.getElementById('next').addEventListener('click', () => fnext++);
  await wait(900);   // the check runs every 700ms
  assert.strictEqual(fnext, 0, "a friend's story is never skipped");

  // 6. Pull to refresh: a downward drag from the top of the inbox list
  //    past the threshold reloads, with a vibration at the threshold.
  const p = boot('/direct/inbox/', { html: '<div id="list" style="overflow-y:auto"><div id="row">a chat</div></div>' });
  const list = p.window.document.getElementById('list');
  Object.defineProperty(list, 'scrollHeight', { value: 2000 });
  Object.defineProperty(list, 'clientHeight', { value: 600 });
  const row = p.window.document.getElementById('row');
  touch(p, 'touchstart', row, 100, 200);
  touch(p, 'touchmove', row, 100, 260);
  touch(p, 'touchmove', row, 100, 400);
  assert(p.sent.some(m => m.cmd === 'haptic'), 'crossing the threshold vibrates');
  touch(p, 'touchend', row);
  await wait(400);
  assert(p.went.includes('reload'), 'a full pull reloads the inbox');
  const short = boot('/direct/inbox/', { html: '<div id="row">a chat</div>' });
  const r2 = short.window.document.getElementById('row');
  touch(short, 'touchstart', r2, 100, 200); touch(short, 'touchmove', r2, 100, 240); touch(short, 'touchend', r2);
  await wait(400);
  assert(!short.went.includes('reload'), 'a short pull does not');
  // Scrolled down the list, the same drag is just a scroll.
  const mid = boot('/direct/inbox/', { html: '<div id="list" style="overflow-y:auto"><div id="row">a chat</div></div>' });
  const l3 = mid.window.document.getElementById('list');
  Object.defineProperty(l3, 'scrollHeight', { value: 2000 });
  Object.defineProperty(l3, 'clientHeight', { value: 600 });
  l3.scrollTop = 300;
  const r3 = mid.window.document.getElementById('row');
  touch(mid, 'touchstart', r3, 100, 200); touch(mid, 'touchmove', r3, 100, 450); touch(mid, 'touchend', r3);
  await wait(400);
  assert(!mid.went.includes('reload'), 'mid-list, a downward drag is a scroll');

  // 7. Posting: Instagram's "New post" may show on your own profile only,
  //    and "own" follows the signed-in account, never a previous one.
  const mine = boot('/me.main/', { seed: true });
  mine.window.localStorage.setItem('konvoMe:1234567', 'me.main');
  await wait(900);   // the enforce tick
  assert(mine.window.document.documentElement.classList.contains('im-own-profile'),
    'your own profile allows New post');
  const theirs = boot('/someone.else/');
  theirs.window.localStorage.setItem('konvoMe:1234567', 'me.main');
  await wait(900);
  assert(!theirs.window.document.documentElement.classList.contains('im-own-profile'),
    "someone else's profile does not");
  const switched = boot('/me.main/');
  switched.window.localStorage.setItem('konvoMe:999', 'me.main');   // another account's name
  await wait(900);
  assert(!switched.window.document.documentElement.classList.contains('im-own-profile'),
    "a previous account's name never counts as yours");
  const cssText = [...mine.window.document.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(/html:not\(\.im-own-profile\) a:has\(svg\[aria-label="New post"\]\)/.test(cssText),
    'New post stays hidden everywhere else');

  // 8. Battery: Instagram's inbox animations are paused (they kept WebKit
  //    redrawing ~77 times a second while idle), only on the inbox, and
  //    Konvo's own animated pieces (ids im-*) are exempt.
  const anim = [...mine.window.document.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(anim.includes("html.im-inbox *,html.im-inbox *::before,html.im-inbox *::after{animation-play-state:paused !important}"),
    "Instagram's animations are paused on the inbox");
  assert(anim.includes("html.im-inbox [id^='im-'],html.im-inbox [id^='im-'] *{animation-play-state:running !important}"),
    "Konvo's own spinner and sheets keep animating");
  assert(!/html:not\(\.im-inbox\)[^{]*animation-play-state|^\*\{animation-play-state/.test(anim),
    'nothing is paused outside the inbox');

  // 9. The Stories button sits in Instagram's header, left of New message,
  //    not floating over the chat rows; Instagram re-rendering the header
  //    gets it re-docked, and with no header it still floats.
  const HEADER = '<div role="navigation" id="nav"><div id="slot"><a href="/direct/new/" id="new">+</a></div></div>';
  const hd = boot('/direct/inbox/', { html: HEADER });
  const hdoc = hd.window.document;
  let sb = hdoc.getElementById('im-stories');
  assert.strictEqual(sb.nextSibling, hdoc.getElementById('new'), 'the button sits just left of New message');
  assert(sb.classList.contains('im-docked'), 'styled as a header icon');
  hdoc.getElementById('nav').remove();
  hdoc.body.insertAdjacentHTML('afterbegin', HEADER);   // Instagram re-renders its header
  await wait(1700);   // a sweep (idle callback, 1200ms timeout)
  sb = hdoc.getElementById('im-stories');
  assert(sb && sb.nextSibling === hdoc.getElementById('new'), 'a re-rendered header gets the button back');
  let igSaw = 0;   // Instagram's header handlers never get the tap
  ['pointerup', 'click'].forEach(t => hdoc.getElementById('nav').addEventListener(t, () => igSaw++, true));
  sb.dispatchEvent(new hd.window.Event('pointerup', { bubbles: true, cancelable: true }));
  tap(hd, sb);
  await wait(30);
  assert(hdoc.getElementById('im-stories-page'), 'the docked button still opens the stories page');
  assert.strictEqual(igSaw, 0, "Instagram's header never sees the tap");
  const css = [...hdoc.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(/#im-stories\.im-docked\{position:static/.test(css), 'docked, it is not fixed over the rows');
  const bare = boot('/direct/inbox/');
  const bb = bare.window.document.getElementById('im-stories');
  assert(bb.parentElement === bare.window.document.body && !bb.classList.contains('im-docked'),
    'with no header to sit in, it floats as before');

  // Native chrome owns navigation, with no duplicate floating controls.
  const native = boot('/direct/inbox/', { nativeShell: true });
  assert.strictEqual(typeof native.window.__konvoShellAction, 'function');
  assert.strictEqual(native.window.__konvoShellAction('unknown'), false);
  assert.strictEqual(native.window.__konvoShellAction('stories'), true);
  await wait(30);
  assert(native.window.document.getElementById('im-stories-page'));
  assert.strictEqual(native.window.__konvoShellState().tab, 'stories');
  assert.strictEqual(native.window.__konvoShellAction('unknown'), false);
  assert(native.window.document.getElementById('im-stories-page'), 'invalid action cannot close Stories');
  const stateReports = native.sent.filter(m => m.cmd === 'shellState').map(m => JSON.parse(m.productId));
  assert(stateReports.some(s => s.tab === 'stories' && s.ready), 'opening Stories reports the actual tab');
  assert.strictEqual(native.window.__konvoShellAction('messages'), true);
  assert(!native.window.document.getElementById('im-stories-page'));
  assert.strictEqual(native.window.__konvoShellState().tab, 'messages');
  assert.strictEqual(JSON.parse(native.sent.filter(m => m.cmd === 'shellState').at(-1).productId).tab, 'messages');
  const draft = boot('/direct/t/123/', { nativeShell: true,
    html: '<div role="textbox" contenteditable="true">Unsent hello</div>' });
  assert.strictEqual(draft.window.__konvoShellState().draft, true);
  draft.window.document.querySelector('[role="textbox"]').textContent = '  ';
  assert.strictEqual(draft.window.__konvoShellState().draft, false);
  draft.window.document.body.insertAdjacentHTML('beforeend', '<textarea>Another draft</textarea>');
  assert.strictEqual(draft.window.__konvoShellState().draft, true);
  const profile = boot('/accounts/edit/', { nativeShell: true });
  assert.strictEqual(profile.window.__konvoShellState().tab, 'profile');
  const viewer = boot('/stories/friend/', { nativeShell: true });
  assert.strictEqual(viewer.window.__konvoShellState().tab, 'stories');

  // Native account lists receive current-document metadata, not the previous account's cached handle.
  const named = boot('/direct/inbox/', { nativeShell: true, html: '<h2 id="account-heading">burner.test</h2>' });
  named.window.document.getElementById('account-heading').getBoundingClientRect = () => ({ width: 150, top: 30, bottom: 55 });
  assert.strictEqual(named.window.__konvoShellState().account.username, 'burner.test');
  assert.strictEqual(named.window.__konvoShellState().account.userId, '1234567');
  named.window.__loc.pathname = '/direct/t/22/';
  named.window.document.getElementById('account-heading').remove();
  named.window.localStorage.setItem('konvoMe:1234567', 'burner.test');
  assert.strictEqual(named.window.__konvoShellState().account.username, 'burner.test', 'non-inbox metadata uses per-account handle');
  assert.strictEqual(native.window.__konvoShellAction('instagramSettings'), true);
  assert.strictEqual(native.went.at(-1), '/accounts/settings/');
  assert.strictEqual(native.window.__konvoShellAction('editProfile'), true);
  assert.strictEqual(native.went.at(-1), '/accounts/edit/');

  const nativeCSS = [...native.window.document.querySelectorAll('style')].map(s => s.textContent).join('');
  assert(nativeCSS.includes('#im-stories,#im-me,#im-heart{display:none !important}'));
  assert.strictEqual(bare.window.__konvoShellAction, undefined, 'desktop and fallback retain their existing UI');
  const loggedOut = boot('/accounts/login/', { nativeShell: true });
  loggedOut.window.document.cookie = 'ds_user_id=; Max-Age=0';
  assert.strictEqual(loggedOut.window.__konvoShellAction('stories'), false, 'native actions respect login');

  console.log('ALL STORIES TESTS PASS');
  process.exit(0);
})().catch(e => { console.error(e); process.exit(1); });
