// Message gestures (personal build): hold for the menu, swipe right to
// reply, double-tap haptic. The fixture mirrors the markup probed in the
// simulator's live thread DOM (Sep 28): an unlabeled role=group row with a
// "Double tap to like" bubble and a hidden "Message actions" bar of three
// role=button controls. Instagram's buttons are stand-ins that record
// clicks; the check is that each gesture presses the right one.
//
//   node test/test_gestures.js      (from wrapper/, after npm install)
const fs = require('fs');
const assert = require('assert');
const { JSDOM } = require('jsdom');

const CAGE = fs.readFileSync(__dirname + '/../src-tauri/src/cage.js', 'utf8');
const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Safari/604.1';
const ROW = (id, text) =>
  `<div role="group" id="${id}">` +
  `<div role="button" aria-label="Double tap to like" id="${id}-b">${text}</div>` +
  `<div role="group" aria-label="Message actions">` +
  `<span><div role="button" aria-label="React to message from pal" id="${id}-react"></div></span>` +
  `<span><div role="button" aria-label="Reply to message from pal" id="${id}-reply"></div></span>` +
  `<span><div role="button" aria-label="See more options for message from pal" id="${id}-more"></div></span>` +
  `</div></div>`;

const open = [];
function boot(path) {
  const dom = new JSDOM(`<body>${ROW('m1', 'see you at 8')}${ROW('m2', 'ok')}` +
    `<div role="textbox" contenteditable="true" id="tb"></div></body>`, {
    url: 'https://www.instagram.com' + path, runScripts: 'outside-only', pretendToBeVisual: true,
  });
  const w = dom.window;
  Object.defineProperty(w.navigator, 'userAgent', { value: IPHONE, configurable: true });
  w.document.cookie = 'ds_user_id=1234567';
  w.fetch = () => new Promise(() => {});
  w.localStorage.setItem('konvoNotifyAsked', '1');
  dom.sent = [];
  w.webkit = { messageHandlers: { konvoStore: { postMessage: m => dom.sent.push(m) } } };
  dom.clicks = [];
  w.document.addEventListener('click', e => { if (e.target.id) dom.clicks.push(e.target.id); }, true);
  dom.copied = null;
  Object.defineProperty(w.navigator, 'clipboard', { configurable: true,
    value: { writeText: s => { dom.copied = s; return Promise.resolve(); } } });
  const q = path.indexOf('?');
  w.__loc = { hostname: 'www.instagram.com', pathname: q < 0 ? path : path.slice(0, q),
    search: '', hash: '', href: 'https://www.instagram.com' + path,
    replace: () => {}, assign: () => {}, reload: () => {} };
  w.eval(`(function (location) {${CAGE}})(window.__loc)`);
  open.push(dom);
  return dom;
}
process.on('exit', () => open.forEach(d => d.window.close()));
const wait = ms => new Promise(r => setTimeout(r, ms));
function touch(dom, type, el, x, y) {
  const e = new dom.window.Event(type, { bubbles: true, cancelable: true });
  const list = type === 'touchend' || type === 'touchcancel' ? [] : [{ clientX: x, clientY: y }];
  Object.defineProperty(e, 'touches', { value: list });
  el.dispatchEvent(e);
  return e;
}
const tap = (dom, el) => el.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true, cancelable: true }));
const haptics = dom => dom.sent.filter(m => m.cmd === 'haptic').length;

(async () => {
  // 1. Hold a message: after 420ms the menu opens with a vibration, the
  //    six quick reactions, and Reply / Copy / More.
  const d = boot('/direct/t/111/');
  const doc = d.window.document;
  const b1 = doc.getElementById('m1-b');
  touch(d, 'touchstart', b1, 100, 200);
  await wait(250);
  assert(!doc.getElementById('im-msg-menu'), 'no menu before the hold completes');
  await wait(250);
  const menu = doc.getElementById('im-msg-menu');
  assert(menu, 'holding a message opens the menu');
  assert.strictEqual(haptics(d), 1, 'the menu opens with a vibration');
  assert.strictEqual(menu.querySelectorAll('[data-emoji]').length, 6, 'six quick reactions');
  assert(/Reply/.test(menu.textContent) && /Copy/.test(menu.textContent) && /More/.test(menu.textContent),
    'Reply, Copy and More are offered');
  assert(/see you at 8/.test(menu.textContent), 'the message is quoted at the top');
  assert(b1.classList.contains('im-pressed'), 'the held bubble lifts');
  const end = touch(d, 'touchend', b1);
  assert(end.defaultPrevented, 'lifting the finger after a hold is not a tap on the page');

  // Reply presses that message's own Reply button and focuses the composer.
  tap(d, menu.querySelector("[data-act='reply']"));
  assert(!doc.getElementById('im-msg-menu'), 'choosing closes the menu');
  assert(!b1.classList.contains('im-pressed'), 'and the bubble settles');
  assert.deepStrictEqual(d.clicks.filter(c => /-(react|reply|more)$/.test(c)), ['m1-reply'],
    "Reply presses that message's Reply, nothing else");
  assert.strictEqual(doc.activeElement && doc.activeElement.id, 'tb', 'the composer takes focus');

  // Copy puts the message text on the clipboard.
  touch(d, 'touchstart', b1, 100, 200); await wait(480); touch(d, 'touchend', b1);
  tap(d, doc.querySelector("#im-msg-menu [data-act='copy']"));
  await wait(10);
  assert.strictEqual(d.copied, 'see you at 8', 'Copy copies the message text');

  // More opens Instagram's own options for that message.
  touch(d, 'touchstart', b1, 100, 200); await wait(480); touch(d, 'touchend', b1);
  tap(d, doc.querySelector("#im-msg-menu [data-act='more']"));
  assert(d.clicks.includes('m1-more'), "More presses that message's own options button");

  // A quick reaction opens Instagram's picker and presses that emoji in it.
  const b2 = doc.getElementById('m2-b');
  doc.getElementById('m2-react').addEventListener('click', () => {
    const p = doc.createElement('div');
    p.setAttribute('role', 'dialog');
    p.innerHTML = '<div role="button" id="pick-heart">❤</div><div role="button" id="pick-laugh">😂</div>';
    doc.body.appendChild(p);
  });
  touch(d, 'touchstart', b2, 100, 300); await wait(480); touch(d, 'touchend', b2);
  tap(d, doc.querySelectorAll('#im-msg-menu [data-emoji]')[1]);
  await wait(200);
  assert(d.clicks.includes('m2-react'), "the reaction opens that message's picker");
  assert(d.clicks.includes('pick-laugh') && !d.clicks.includes('pick-heart'), 'and presses the chosen emoji');
  // The heart is written with a variation selector in the menu and without
  // one in the picker; they still match.
  d.clicks.length = 0;
  touch(d, 'touchstart', b2, 100, 300); await wait(480); touch(d, 'touchend', b2);
  tap(d, doc.querySelectorAll('#im-msg-menu [data-emoji]')[0]);
  await wait(200);
  assert(d.clicks.includes('pick-heart'), 'the heart matches with or without its variation selector');

  // The backdrop closes the menu without doing anything.
  d.clicks.length = 0;
  touch(d, 'touchstart', b1, 100, 200); await wait(480); touch(d, 'touchend', b1);
  tap(d, doc.getElementById('im-msg-menu'));
  assert(!doc.getElementById('im-msg-menu') && !d.clicks.some(c => /-(react|reply|more)$/.test(c)),
    'the backdrop closes the menu and presses nothing');

  // 2. Moving before the hold completes is a scroll: no menu.
  touch(d, 'touchstart', b1, 100, 200);
  touch(d, 'touchmove', b1, 102, 240);
  await wait(500);
  assert(!doc.getElementById('im-msg-menu'), 'a scroll never opens the menu');
  touch(d, 'touchend', b1);

  // 3. Swipe right past the threshold replies, with a vibration at the
  //    threshold; a short swipe or a leftward one does not.
  d.clicks.length = 0;
  const row1 = doc.getElementById('m1');
  const before = haptics(d);
  touch(d, 'touchstart', b1, 60, 200);
  const mv = touch(d, 'touchmove', b1, 80, 202);
  assert(mv.defaultPrevented, 'a sideways drag is the swipe, not a page pan');
  assert(row1.classList.contains('im-swipe'), 'the row slides with the finger');
  touch(d, 'touchmove', b1, 200, 204);
  assert.strictEqual(haptics(d), before + 1, 'crossing the threshold vibrates once');
  touch(d, 'touchend', b1);
  assert(d.clicks.includes('m1-reply'), 'a full swipe replies to that message');
  await wait(300);
  assert(!row1.classList.contains('im-swipe'), 'the row springs back');
  d.clicks.length = 0;
  touch(d, 'touchstart', b1, 60, 200); touch(d, 'touchmove', b1, 90, 201); touch(d, 'touchend', b1);
  assert(!d.clicks.includes('m1-reply'), 'a short swipe does not reply');
  await wait(300);   // its spring-back
  touch(d, 'touchstart', b1, 200, 200); touch(d, 'touchmove', b1, 60, 201); touch(d, 'touchend', b1);
  assert(!d.clicks.includes('m1-reply') && !row1.classList.contains('im-swipe'), 'a leftward drag is not a swipe');
  await wait(300);

  // 4. Double-tap vibrates (Instagram does the liking itself).
  const h0 = haptics(d);
  touch(d, 'touchstart', b2, 100, 300); touch(d, 'touchend', b2);
  await wait(80);
  touch(d, 'touchstart', b2, 100, 300); touch(d, 'touchend', b2);
  assert.strictEqual(haptics(d), h0 + 1, 'a double-tap vibrates once');
  await wait(400);
  touch(d, 'touchstart', b2, 100, 300); touch(d, 'touchend', b2);
  assert.strictEqual(haptics(d), h0 + 1, 'a lone tap does not');

  // 5. Outside a thread, and in the composer, the gestures stay out of the way.
  const inbox = boot('/direct/inbox/');
  touch(inbox, 'touchstart', inbox.window.document.getElementById('m1-b'), 100, 200);
  await wait(480);
  assert(!inbox.window.document.getElementById('im-msg-menu'), 'no message menu outside a thread');
  touch(d, 'touchstart', doc.getElementById('tb'), 100, 600);
  await wait(480);
  assert(!doc.getElementById('im-msg-menu'), 'holding in the composer is text editing, not the menu');

  // 6. A sent reel plays fullscreen over the thread (URL unchanged). The
  //    thread scale lets go so its Like/Share column fits the screen, the
  //    reel itself cannot be swiped to the next one, Instagram's sheets
  //    over it (Share, comments) still scroll, and the message menu stays
  //    out of the way. Closing it brings the scale back.
  const r = boot('/direct/t/222/');
  const rdoc = r.window.document;
  await wait(900);
  assert.strictEqual(rdoc.documentElement.style.zoom, '1.07', 'threads are drawn at the thread scale');
  const player = rdoc.createElement('div');
  player.innerHTML = '<video id="reel"></video><div role="button" aria-label="Share" id="share"></div>' +
    '<div role="dialog" id="sheet"><div id="person">a friend</div></div>';
  rdoc.body.appendChild(player);
  const vid = rdoc.getElementById('reel');
  vid.getBoundingClientRect = () => ({ height: r.window.innerHeight, width: 390, top: 0, left: 0 });
  vid.dispatchEvent(new r.window.Event('play'));
  assert.strictEqual(rdoc.documentElement.style.zoom, '', 'an open reel is drawn at real size');
  touch(r, 'touchstart', vid, 200, 400);
  const swipe = touch(r, 'touchmove', vid, 200, 200);
  assert(swipe.defaultPrevented, 'the reel cannot be swiped to the next one');
  touch(r, 'touchend', vid);
  const person = rdoc.getElementById('person');
  touch(r, 'touchstart', person, 200, 600);
  const listScroll = touch(r, 'touchmove', person, 200, 450);
  assert(!listScroll.defaultPrevented, "Share's list of people still scrolls");
  touch(r, 'touchend', person);
  touch(r, 'touchstart', rdoc.getElementById('m1-b'), 100, 200);
  await wait(480);
  assert(!rdoc.getElementById('im-msg-menu'), 'no message menu while a reel is playing');
  touch(r, 'touchend', rdoc.getElementById('m1-b'));
  player.remove();
  tap(r, rdoc.body);
  await wait(400);
  assert.strictEqual(rdoc.documentElement.style.zoom, '1.07', 'closing the reel restores the thread scale');

  // 7. Scroll performance (Oct 1): no blocking touchmove listener where
  //    nothing needs one. The inbox gets none; a fullscreen player opening
  //    on any route attaches the reel hold; leaving for the inbox drops it.
  const inb = boot('/direct/inbox/');
  await wait(900);
  const ivid = inb.window.document.createElement('video');
  ivid.getBoundingClientRect = () => ({ height: inb.window.innerHeight, width: 390, top: 0, left: 0 });
  inb.window.document.body.appendChild(ivid);
  touch(inb, 'touchstart', ivid, 200, 400);
  const free = touch(inb, 'touchmove', ivid, 200, 200);
  assert(!free.defaultPrevented, 'the inbox has no blocking touch listener before any player opens');
  touch(inb, 'touchend', ivid);
  ivid.dispatchEvent(new inb.window.Event('play'));
  touch(inb, 'touchstart', ivid, 200, 400);
  const held = touch(inb, 'touchmove', ivid, 200, 200);
  assert(held.defaultPrevented, 'a fullscreen player opening on any route attaches the reel hold');
  touch(inb, 'touchend', ivid);
  ivid.remove();
  inb.window.__loc.pathname = '/someone/';
  await wait(900);
  inb.window.__loc.pathname = '/direct/inbox/';
  await wait(900);
  const after = touch(inb, 'touchmove', inb.window.document.body, 200, 200);
  assert(!after.defaultPrevented, 'back on the inbox, the hold is detached again');

  console.log('ALL GESTURE TESTS PASS');
  process.exit(0);
})().catch(e => { console.error(e); process.exit(1); });
