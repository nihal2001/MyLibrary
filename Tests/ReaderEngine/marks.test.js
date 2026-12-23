// Handwriting and note anchors, run in jsdom with a small stand-in for layout:
// a monospaced grid where each character is a box, wrapped at a chosen width.
const fs = require('fs');
const path = require('path');
const { JSDOM } = require('jsdom');

const swift = fs.readFileSync(path.join(__dirname, '..', '..', 'MyLibrary', 'Reader', 'ReaderEngine.swift'), 'utf8');
const script = swift.match(/static let script = #"""\n([\s\S]*?)\n    """#/)[1];

let failures = 0;
function check(ok, label, detail) {
  if (ok) console.log('  ok   ' + label);
  else { console.log('  FAIL ' + label + (detail !== undefined ? '  ' + JSON.stringify(detail) : '')); failures++; }
}

const WIDTH = 400, HEIGHT = 300, MARGIN = 40;

function boot(body, { mode = 'paged', focus = false } = {}) {
  const dom = new JSDOM(`<!DOCTYPE html><html><head></head><body>${body}</body></html>`,
                        { runScripts: 'outside-only', pretendToBeVisual: true });
  const win = dom.window, doc = win.document;
  const messages = [];
  const layout = { size: 10, spread: false, picture: 1 };
  win.innerWidth = WIDTH; win.innerHeight = HEIGHT;
  win.scrollTo = (x, y) => { win.scrollY = y; };
  win.webkit = { messageHandlers: { reader: { postMessage: m => messages.push(m) } } };

  const shift = el => {
    const m = /translateX\((-?[\d.]+)px\)/.exec(el.style.transform || '');
    return m ? parseFloat(m[1]) : 0;
  };
  const rect = (left, top, width, height) =>
    ({ left, top, width, height, right: left + width, bottom: top + height, x: left, y: top });

  // Every character's box, in reading order, before the page transform.
  function boxes() {
    const w = layout.size, h = layout.size * 2, map = new Map();
    const column = layout.spread ? WIDTH / 2 : WIDTH;
    const perLine = Math.floor((column - MARGIN * 2) / w), perPage = Math.floor((HEIGHT - 20) / h);
    const walker = doc.createTreeWalker(doc.body, win.NodeFilter.SHOW_TEXT);
    let line = 0, col = 0, block = null, node;
    while ((node = walker.nextNode())) {
      const owner = node.parentElement.closest('p');
      if (owner !== block) { if (block) { line++; } col = 0; block = owner; }
      const list = [];
      for (let i = 0; i < node.nodeValue.length; i++) {
        if (col === perLine) { col = 0; line++; }
        const x = MARGIN + col * w, y = 10 + line * h;
        list.push(mode === 'paged'
          ? rect(Math.floor(line / perPage) * column + x, 10 + (line % perPage) * h, w, h)
          : rect(x, y, w, h));
        col++;
      }
      map.set(node, list);
    }
    return map;
  }
  const move = r => rect(r.left + shift(doc.body), r.top - (mode === 'scrolling' ? win.scrollY : 0), r.width, r.height);

  win.Range.prototype.getClientRects = function () {
    const map = boxes(), node = this.startContainer;
    if (node === doc.body) { return [...map.values()].flat().map(move); }
    if (node.nodeType !== 3) {
      const inner = node.childNodes[this.startOffset];
      return (map.get(inner) || []).map(move);
    }
    return map.get(node).slice(this.startOffset, this.endOffset).map(move);
  };
  win.Element.prototype.getBoundingClientRect = function () {
    const y = mode === 'scrolling' ? -win.scrollY : 0;
    if (this.dataset.box) {
      // A picture in the book: page, left, top, width, height.
      const [page, left, top, w, h] = this.dataset.box.split(',').map(Number);
      return move(rect(page * WIDTH + left, top, w * layout.picture, h * layout.picture));
    }
    if (this.tagName === 'IMG') {
      const s = this.style;
      return rect(parseFloat(s.left) + shift(this.parentNode), parseFloat(s.top) + y,
                  parseFloat(s.width), parseFloat(s.height));
    }
    return rect(shift(this), y, WIDTH, HEIGHT);
  };
  win.Element.prototype.getClientRects = function () {
    if (this.dataset.box) { return [this.getBoundingClientRect()]; }
    const map = boxes();
    return [...map].filter(([node]) => this.contains(node)).flatMap(([, list]) => list).map(move);
  };
  // The page count comes from the text's right-hand end.
  Object.defineProperty(win.Element.prototype, 'scrollWidth', { configurable: true, get() {
    const rights = [...boxes().values()].flat().map(b => b.right);
    const pictures = [...doc.querySelectorAll('[data-box]')].map(e => (Number(e.dataset.box.split(',')[0]) + 1) * WIDTH);
    return Math.ceil(Math.max(WIDTH, ...rights, ...pictures) / WIDTH) * WIDTH;
  } });
  win.getComputedStyle = () => ({ fontSize: layout.size + 'px', columnCount: layout.spread ? '2' : 'auto' });

  win.__mlConfig = { css: '', mode, focus, anchors: [], layout: 'a' };
  win.eval(script);
  return { win, doc, S: win.__ml, messages, layout, config: win.__mlConfig };
}

const relayout = async env => {
  env.win.dispatchEvent(new env.win.Event('resize'));
  await new Promise(resolve => setTimeout(resolve, 160));
};

// Where a word sits on screen now, by its characters.
function whereIs(env, word) {
  const walker = env.doc.createTreeWalker(env.doc.body, env.win.NodeFilter.SHOW_TEXT);
  let node;
  while ((node = walker.nextNode())) {
    const at = node.nodeValue.indexOf(word);
    if (at < 0) { continue; }
    const range = env.doc.createRange();
    range.setStart(node, at); range.setEnd(node, at + 1);
    return range.getClientRects()[0];
  }
}

function item(id, rect, place, kind = 'ink') {
  return { id, kind, anchor: place.anchor, align: place.align, dx: place.dx, dy: place.dy, x: rect.x, y: rect.y,
           width: rect.width, height: rect.height, font: place.font, key: place.key, fraction: place.fraction };
}

const TEXT = '<p>The morning was cold and the river ran high over the stones.</p>' +
             '<p>Nobody had expected the <em>letter</em> to arrive so soon. She read it twice.</p>' +
             '<p>' + 'Later pages follow here. '.repeat(40) + '</p>';

(async () => {
  console.log('== ink on a word ==');
  let env = boot(TEXT);
  let word = whereIs(env, 'river');
  let ink = { x: word.left - 4, y: word.top - 3, width: 58, height: 26 };
  let key = env.S.inkOnPage().key;
  let [place] = env.S.anchorRects([ink], key);
  check(place.align === 'char', 'follows the character', place);
  check(env.S.anchorRects([ink], 'stale') === null, 'refuses a page that has moved');

  await env.S.setMarks([item('a', ink, place)]);
  let [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.x - ink.x) < 0.01 && Math.abs(shown.y - ink.y) < 0.01 && shown.scale === 1,
        'returns to exactly where it was drawn', shown);
  check(!env.doc.body.querySelector('img'), 'marks stay out of the text');

  env.layout.size = 15; env.config.layout = 'b';
  await relayout(env);
  word = whereIs(env, 'river');
  // The anchor is the character under the ink's middle, so allow that much drift.
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.scale - 1.5) < 0.01, 'grows with the text', shown);
  check(shown && Math.abs(shown.y - (word.top - 4.5)) < 1 && Math.abs(shown.x - (word.left - 6)) < 16,
        'is on the word after it rewraps', { shown, word });

  env.layout.size = 10; env.config.layout = 'a';
  await relayout(env);
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.x - ink.x) < 0.01 && Math.abs(shown.y - ink.y) < 0.01, 'and exact again afterwards', shown);

  console.log('\n== sentence focus ==');
  const before = env.doc.body.textContent;
  env.S.setFocusMode(true);
  check(env.doc.querySelectorAll('.ml-s').length > 0 && env.doc.body.textContent === before, 'text was split, not changed');
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.x - ink.x) < 0.01 && Math.abs(shown.y - ink.y) < 0.01, 'ink did not move', shown);
  const [focused] = env.S.anchorRects([ink], null);
  check(focused.anchor === place.anchor, 'same anchor with focus on', [focused.anchor, place.anchor]);

  console.log('\n== margins, pages, and columns ==');
  env = boot(TEXT);
  const left = { x: 8, y: 60, width: 10, height: 40 }, right = { x: WIDTH - 20, y: 60, width: 10, height: 40 };
  let places = env.S.anchorRects([left, right], null);
  check(places[0].align === 'left' && places[1].align === 'right', 'margin ink keeps its side', places.map(p => p.align));
  await env.S.setMarks([item('l', left, places[0]), item('r', right, places[1])]);
  env.layout.spread = true; env.config.layout = 'c';
  await relayout(env);
  let shownAll = env.S.inkOnPage().places;
  check(shownAll.length > 0 && shownAll.every(p => p.x >= 0 && p.x + 10 <= WIDTH), 'stays on the page in a spread', shownAll);
  const l = shownAll.find(p => p.id === 'l'), r = shownAll.find(p => p.id === 'r');
  check(l && l.x % (WIDTH / 2) === 8, 'left margin of its own column', l);
  check(r && Math.abs(r.x % (WIDTH / 2) - (WIDTH / 2 - 20)) < 0.01, 'right margin of its own column', r);

  env = boot(TEXT);
  env.S.goToPage(1);
  const second = { x: 100, y: 100, width: 40, height: 12 };
  [place] = env.S.anchorRects([second], null);
  await env.S.setMarks([item('p2', second, place)]);
  check(env.S.inkOnPage().places.length === 1, 'shown on its own page');
  env.S.goToPage(0);
  check(env.S.inkOnPage().places.length === 0, 'and on no other');
  check(env.S.goToMark('p2') === true && env.S.page === 1, 'a mark can be jumped to', env.S.page);
  check(env.S.goToMark('missing') === false, 'an unknown mark is not');

  console.log('\n== scrolling ==');
  env = boot(TEXT, { mode: 'scrolling' });
  env.win.scrollY = 50;
  const scrolled = { x: 100, y: 80, width: 40, height: 12 };
  [place] = env.S.anchorRects([scrolled], null);
  await env.S.setMarks([item('s', scrolled, place)]);
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.y - 80) < 0.01, 'placed where it was drawn', shown);
  env.win.scrollY = 90;
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.y - 40) < 0.01, 'moves with the text', shown);

  console.log('\n== notes and drawing ==');
  env = boot(TEXT);
  const pin = { x: 100, y: 60, width: 32, height: 32 };
  [place] = env.S.anchorRects([pin], null);
  await env.S.setMarks([item('n', pin, place, 'note'), item('i', pin, place)]);
  check(env.S.inkOnPage().places.length === 1, 'pins are never lifted onto the canvas');
  env.messages.length = 0;
  const [inkImage] = env.doc.querySelectorAll('#ml-ink img'), [pinImage] = env.doc.querySelectorAll('#ml-pins img');
  pinImage.dispatchEvent(new env.win.MouseEvent('click', { bubbles: true, cancelable: true }));
  check(env.messages.length === 1 && env.messages[0].type === 'mark' && env.messages[0].id === 'n',
        'a tap on a pin opens the note and turns no page', env.messages);
  env.S.setDrawing(true);
  check(inkImage.style.visibility === 'hidden' && pinImage.style.visibility === 'visible', 'drawing hides ink, not pins');
  env.S.setDrawing(false);
  check(inkImage.style.visibility === 'visible', 'and shows it again');

  console.log('\n== pictures ==');
  env = boot('<p>Some words first.</p><img data-box="0,60,100,200,150">');
  const town = { x: 180, y: 160, width: 20, height: 20 };
  [place] = env.S.anchorRects([town], null);
  check(place.anchor === 'i:0' && place.font === 200, 'ink on a picture is tied to it', place);
  await env.S.setMarks([item('town', town, place)]);
  env.layout.size = 16; env.config.layout = 'big';
  await relayout(env);
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.x - 180) < 0.01 && shown.scale === 1, 'larger text leaves it alone', shown);
  env.layout.picture = 0.5; env.config.layout = 'small';
  await relayout(env);
  [shown] = env.S.inkOnPage().places;
  check(shown && Math.abs(shown.x - 120) < 0.01 && Math.abs(shown.y - 130) < 0.01 && shown.scale === 0.5,
        'a smaller picture takes its ink along', shown);

  console.log('\n== relayouts while drawing ==');
  env = boot(TEXT);
  key = env.S.inkOnPage().key;
  await relayout(env);
  check(env.S.inkOnPage().key === key, 'one that moves nothing keeps the page');
  env.layout.size = 12;
  await relayout(env);
  check(env.S.inkOnPage().key !== key, 'one that moves the text does not');

  console.log('\n== staying put after a scroll ==');
  env = boot(TEXT, { mode: 'scrolling' });
  Object.defineProperty(env.doc.documentElement, 'scrollHeight', { value: 2000 });
  env.S.goToFraction(0.1);
  await relayout(env);
  check(Math.abs(env.win.scrollY - 170) < 1, 'a relayout keeps the position asked for', env.win.scrollY);
  env.S.scrolledTo(600);
  await relayout(env);
  check(Math.abs(env.win.scrollY - 600) < 1, 'but not once scrolled over the canvas', env.win.scrollY);
  env.S.goToFraction(0.1);
  env.doc.dispatchEvent(new env.win.Event('touchmove'));
  env.win.scrollY = 800;
  await relayout(env);
  check(Math.abs(env.win.scrollY - 800) < 1, 'or by a finger on the page', env.win.scrollY);

  console.log('\n== whole pages in sentence focus ==');
  // The last pages hold only the middle and end of one long sentence.
  env = boot('<p>' + 'One short line. '.repeat(20) + '</p><p>' + 'and on it runs '.repeat(90) + '.</p>', { focus: true });
  const last = env.S.pageCount - 1;
  check(last >= 3, 'the chapter has several pages', last);
  const visited = [env.S.page];
  for (let i = 0; i < last; i++) { env.S.turnPage(true); visited.push(env.S.page); }
  check(visited.every((page, i) => page === i), 'forward stops on every page', visited);
  env.messages.length = 0;
  env.S.turnPage(true);
  check(env.messages.some(m => m.type === 'edge' && m.direction === 'next'), 'and goes on to the next chapter');
  env.S.turnPage(false); env.S.turnPage(false);
  check(env.S.page === last - 2, 'back passes pages where no sentence starts', env.S.page);
  env.S.goToPage(last, true);
  const tail = { x: 60, y: 20, width: 30, height: 12 };
  [place] = env.S.anchorRects([tail], null);
  await env.S.setMarks([item('tail', tail, place)]);
  env.S.goToPage(0, true);
  env.S.goToMark('tail');
  check(env.S.page === last, 'a mark there can be jumped to', env.S.page);
  await relayout(env);
  check(env.S.page === last, 'and a relayout stays on it', env.S.page);
  const style = env.doc.querySelector('#ml-ink img').style;
  check(style.opacity === '1' && style.getPropertyPriority('opacity') === 'important', 'ink is not dimmed');

  console.log(failures ? `\n${failures} FAILED` : '\nALL CHECKS PASSED');
  process.exit(failures ? 1 : 0);
})();
