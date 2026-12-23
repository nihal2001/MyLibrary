import Foundation

/// The JavaScript that paginates a document inside the reader's web view.
///
/// It reads its configuration from `window.__mlConfig`, which Swift injects
/// immediately before this script, then reports position changes and taps back
/// over the `reader` message handler.
enum ReaderEngine {

    static let script = #"""
    (function () {
      "use strict";
      var config = window.__mlConfig || { css: "", mode: "paged", focus: false };
      var S = window.__ml = {
        mode: config.mode,
        page: 0,
        pageCount: 1,
        stride: 1,
        anchorPages: [],
        // A requested fraction, kept until the reader moves so relayouts (late
        // images, rotation) round it once at the final page count.
        targetFraction: null,
        // Likewise a requested anchor, re-found after each relayout.
        targetFragment: null,
        // And a requested mark (handwriting or note).
        targetMark: null,
        ready: false,
        // Swift owns horizontal drags while the curl is running, but Sentence
        // Focus takes the gestures back to step sentences instead of pages.
        curlEnabled: config.curl === true,
        focus: {
          enabled: config.focus === true,
          index: -1,
          count: 0,
          prepared: false,
          held: false,    // the page was asked for, not the lit sentence
          groups: []
        }
      };

      function post(message) {
        try { window.webkit.messageHandlers.reader.postMessage(message); } catch (e) {}
      }

      // --- Styling -----------------------------------------------------------
      function injectStyle() {
        // EPUB XHTML rarely declares a viewport, and without one WebKit lays the
        // page out 980px wide and scales it down, leaving the text tiny.
        var head = document.head || document.documentElement;
        var viewport = document.querySelector("meta[name='viewport']");
        if (!viewport) {
          viewport = document.createElement("meta");
          viewport.setAttribute("name", "viewport");
          head.insertBefore(viewport, head.firstChild);
        }
        viewport.setAttribute("content", "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no");

        var existing = document.getElementById("ml-style");
        if (existing) { existing.parentNode.removeChild(existing); }
        var style = document.createElement("style");
        style.id = "ml-style";
        style.textContent = config.css;
        (document.head || document.documentElement).appendChild(style);
      }

      // --- Measurement -------------------------------------------------------
      function contentRight() {
        // A range over the body reports one rect per column, so the last rect's
        // right edge is the true end of the content.
        try {
          var range = document.createRange();
          range.selectNodeContents(document.body);
          var rects = range.getClientRects();
          if (rects && rects.length) {
            var max = 0;
            for (var i = 0; i < rects.length; i++) {
              if (rects[i].width > 0 || rects[i].height > 0) {
                max = Math.max(max, rects[i].right);
              }
            }
            if (max > 0) { return max; }
          }
        } catch (e) {}
        return document.body.scrollWidth;
      }

      function findTarget(fragment) {
        try {
          return document.getElementById(fragment) ||
                 document.querySelector("[name='" + fragment + "']");
        } catch (e) {
          return null;
        }
      }

      /// Where each table-of-contents anchor in this document starts: a page in
      /// paged mode, a document offset when scrolling.
      function locateAnchors() {
        S.anchorPages = [];
        var anchors = config.anchors || [];
        for (var i = 0; i < anchors.length; i++) {
          var target = findTarget(anchors[i].id);
          if (!target) { continue; }
          var rect = target.getBoundingClientRect();
          var at = S.mode === "scrolling"
            ? rect.top + window.scrollY
            : Math.floor(rect.left / S.stride);
          S.anchorPages.push({ toc: anchors[i].toc, at: at });
        }
      }

      function currentTOC() {
        var here = S.mode === "scrolling" ? window.scrollY + window.innerHeight * 0.3 : S.page;
        var found = -1;
        for (var i = 0; i < S.anchorPages.length; i++) {
          if (S.anchorPages[i].at <= here) { found = S.anchorPages[i].toc; }
        }
        return Math.max(found, targetTOC());
      }

      /// The contents entry just gone to, or -1. A short last section can't be
      /// scrolled up to where its position alone would show it is being read.
      function targetTOC() {
        if (S.mode !== "scrolling" || !S.targetFragment) { return -1; }
        var anchors = config.anchors || [];
        for (var i = 0; i < anchors.length; i++) {
          if (anchors[i].id === S.targetFragment) { return anchors[i].toc; }
        }
        return -1;
      }

      /// The first contents entry that starts on the part now showing, or -1.
      function firstTOCStart() {
        var target = targetTOC();
        if (target >= 0) { return target; }
        for (var i = 0; i < S.anchorPages.length; i++) {
          var at = S.anchorPages[i].at;
          if (S.mode === "scrolling"
            ? at >= window.scrollY - 2 && at <= window.scrollY + window.innerHeight * 0.3
            : at === S.page) { return S.anchorPages[i].toc; }
        }
        return -1;
      }

      function measure() {
        if (S.mode === "scrolling") {
          S.pageCount = 1;
          locateAnchors();
          placeMarks();
          return;
        }
        S.stride = Math.max(1, window.innerWidth);
        var previous = document.body.style.transform;
        document.body.style.transform = "translateX(0px)";
        var right = contentRight();
        locateAnchors();
        document.body.style.transform = previous;
        S.pageCount = Math.max(1, Math.ceil((right - 1) / S.stride));
        placeMarks();
      }

      function moveColumns(page) {
        var transform = "translateX(" + (-page * S.stride) + "px)";
        document.body.style.transform = transform;
        if (marks.layer) {
          marks.layer.style.transform = transform;
          marks.pins.style.transform = transform;
        }
      }


      // --- Sentence focus ----------------------------------------------------
      // Apple Books' Line Focus dims the page and lights a single line. This is
      // the same effect with sentences as the unit: every text node is rewritten
      // into spans tagged with a sentence index, so a sentence running through
      // <em> or <a> still lights up as one piece.

      // Titles and abbreviations that end in a period without ending a sentence.
      var ABBREVIATIONS = /(^|[\s("'\u201C\u2018\u00AB\[])(mr|mrs|ms|dr|prof|st|jr|sr|rev|hon|gen|col|capt|lt|sgt|maj|adm|gov|sen|rep|pres|messrs|mt|ft|ave|blvd|rd|vs|etc|al|fig|no|vol|ch|pp|ed|eds|dept|est|approx|inc|ltd|co|corp|univ|e\.g|i\.e|cf|ibid|viz)\.$/i;

      // A single letter and a period is an initial: "J. R. R. Tolkien".
      var INITIAL = /(^|[\s("'\u201C\u2018\u00AB\[])[A-Za-z]\.$/;

      var INLINE_TAGS = {
        a: 1, abbr: 1, b: 1, bdi: 1, bdo: 1, big: 1, br: 1, cite: 1, code: 1,
        data: 1, del: 1, dfn: 1, em: 1, font: 1, i: 1, img: 1, ins: 1, kbd: 1,
        label: 1, mark: 1, q: 1, rp: 1, rt: 1, ruby: 1, s: 1, samp: 1, small: 1,
        span: 1, strike: 1, strong: 1, sub: 1, sup: 1, time: 1, tt: 1, u: 1,
        "var": 1, wbr: 1
      };

      var segmenterCache = null, segmenterLang = null;

      function segmenterFor(lang) {
        if (segmenterLang === lang) { return segmenterCache; }
        segmenterLang = lang;
        segmenterCache = null;
        if (window.Intl && Intl.Segmenter) {
          try { segmenterCache = new Intl.Segmenter(lang, { granularity: "sentence" }); } catch (e) {}
        }
        return segmenterCache;
      }

      function rawSentenceStarts(text, lang) {
        var segmenter = segmenterFor(lang);
        if (segmenter) {
          try {
            var iterator = segmenter.segment(text)[Symbol.iterator]();
            var starts = [], step = iterator.next();
            while (!step.done) { starts.push(step.value.index); step = iterator.next(); }
            if (starts.length) { return starts; }
          } catch (e) {}
        }
        var pattern = /[.!?\u2026\u3002\uFF01\uFF1F]+["'\u201D\u2019)\]]*(\s+|$)/g;
        var result = [0], match;
        while ((match = pattern.exec(text)) !== null) {
          var next = match.index + match[0].length;
          if (next < text.length) { result.push(next); }
          if (pattern.lastIndex <= match.index) { pattern.lastIndex = match.index + 1; }
        }
        return result;
      }

      // Unicode sentence breaking knows nothing about abbreviations, so it splits
      // "Mr. Smith" in two and cuts '"Stop!" she cried.' after the quote. Both
      // read badly one sentence at a time, so those breaks are merged back.
      function continuesSentence(before, after) {
        var head = after.replace(/^[\s"'\u201C\u2018(\[]+/, "").charAt(0);
        if (head && head === head.toLowerCase() && head !== head.toUpperCase()) { return true; }
        var tail = before.replace(/\s+$/, "");
        return INITIAL.test(tail) || ABBREVIATIONS.test(tail);
      }

      function sentenceStarts(text, lang) {
        var raw = rawSentenceStarts(text, lang);
        if (raw.length <= 1) { return raw; }

        var kept = [raw[0]];
        for (var i = 1; i < raw.length; i++) {
          var at = raw[i];
          if (continuesSentence(text.slice(kept[kept.length - 1], at), text.slice(at))) { continue; }
          kept.push(at);
        }

        var merged = [];
        for (var k = 0; k < kept.length; k++) {
          var end = (k + 1 < kept.length) ? kept[k + 1] : text.length;
          // Never drop the first start: the wrapper assumes offset 0 is covered.
          if (merged.length && !text.slice(kept[k], end).trim()) { continue; }
          merged.push(kept[k]);
        }
        return merged;
      }

      function blockAncestor(node) {
        var element = node.parentNode;
        while (element && element !== document.body && element.nodeType === 1 &&
               INLINE_TAGS[element.nodeName.toLowerCase()]) {
          element = element.parentNode;
        }
        return element || document.body;
      }

      // Rewrites one block's text nodes into sentence spans. Both the node ranges
      // and the sentence ranges ascend, so the segment cursor only moves forward.
      function wrapBlock(nodes, startIndex, lang) {
        var combined = "", offsets = [], i;
        for (i = 0; i < nodes.length; i++) {
          offsets.push(combined.length);
          combined += nodes[i].nodeValue;
        }
        if (!combined.trim()) { return startIndex; }

        var starts = sentenceStarts(combined, lang), cursor = 0;

        for (var n = 0; n < nodes.length; n++) {
          var text = nodes[n].nodeValue, from = offsets[n], to = from + text.length;
          var parent = nodes[n].parentNode;
          if (!parent) { continue; }

          var fragment = document.createDocumentFragment(), made = 0;
          while (cursor + 1 < starts.length && starts[cursor + 1] <= from) { cursor++; }

          for (var k = cursor; k < starts.length; k++) {
            var segStart = starts[k];
            var segEnd = (k + 1 < starts.length) ? starts[k + 1] : combined.length;
            if (segStart >= to) { break; }
            if (segEnd <= from) { continue; }
            var slice = text.slice(Math.max(segStart, from) - from, Math.min(segEnd, to) - from);
            if (!slice) { continue; }

            var id = startIndex + k;
            var span = document.createElement("span");
            span.className = "ml-s";
            span.setAttribute("data-ml-s", String(id));
            span.appendChild(document.createTextNode(slice));
            fragment.appendChild(span);
            (S.focus.groups[id] = S.focus.groups[id] || []).push(span);
            made++;
          }
          if (made) { parent.replaceChild(fragment, nodes[n]); }
        }
        return startIndex + starts.length;
      }

      function prepareSentences() {
        if (S.focus.prepared) { return; }
        S.focus.prepared = true;

        var lang = document.documentElement.getAttribute("lang") ||
                   document.body.getAttribute("lang") || config.lang || "en";

        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
          acceptNode: function (node) {
            var parent = node.parentNode;
            if (!parent) { return NodeFilter.FILTER_REJECT; }
            var tag = parent.nodeName.toLowerCase();
            if (tag === "script" || tag === "style" || tag === "noscript") {
              return NodeFilter.FILTER_REJECT;
            }
            return NodeFilter.FILTER_ACCEPT;
          }
        });

        // Collect every text node first: the walk has to finish before the DOM
        // is rewritten underneath it.
        var blocks = [], current = null, lastBlock = null, node;
        while ((node = walker.nextNode())) {
          var block = blockAncestor(node);
          if (block !== lastBlock) { current = []; blocks.push(current); lastBlock = block; }
          current.push(node);
        }

        var index = 0;
        for (var b = 0; b < blocks.length; b++) { index = wrapBlock(blocks[b], index, lang); }

        // A segment can come out whitespace-only and produce no spans; drop those
        // so the index space has no holes to get stuck on.
        var compact = [];
        for (var g = 0; g < S.focus.groups.length; g++) {
          var spans = S.focus.groups[g];
          if (!spans || !spans.length) { continue; }
          var visible = "";
          for (var v = 0; v < spans.length; v++) { visible += spans[v].textContent; }
          if (!visible.trim()) { continue; }
          for (var j = 0; j < spans.length; j++) {
            spans[j].setAttribute("data-ml-s", String(compact.length));
          }
          compact.push(spans);
        }
        S.focus.groups = compact;
        S.focus.count = compact.length;
      }

      function firstRect(element) {
        var rects = element.getClientRects();
        for (var i = 0; i < rects.length; i++) {
          if (rects[i].width > 0 || rects[i].height > 0) { return rects[i]; }
        }
        return element.getBoundingClientRect();
      }

      function revealSpan(span) {
        var rect = firstRect(span);
        if (S.mode === "scrolling") {
          if (rect.top < 0 || rect.bottom > window.innerHeight) {
            window.scrollTo(0, Math.max(0, rect.top + window.scrollY - window.innerHeight * 0.3));
          }
        } else {
          // The rect is post-transform, so add the current offset back to recover
          // the sentence's absolute x, and from that the page holding it.
          var target = Math.floor((rect.left + S.page * S.stride) / S.stride);
          if (target !== S.page) { S.goToPage(target, true); }
        }
      }

      function lightSentence(index) {
        var previous = S.focus.groups[S.focus.index];
        if (previous) {
          for (var i = 0; i < previous.length; i++) { previous[i].classList.remove("ml-on"); }
        }
        S.focus.index = index;
        var spans = S.focus.groups[index];
        for (var j = 0; spans && j < spans.length; j++) { spans[j].classList.add("ml-on"); }
        return spans;
      }

      S.focusSentence = function (index, silent) {
        if (!S.focus.count) { return; }
        index = Math.min(Math.max(0, Math.round(index)), S.focus.count - 1);
        S.focus.held = false;
        var spans = lightSentence(index);
        if (!spans) { return; }
        revealSpan(spans[0]);
        if (!silent) { report(); }
      };

      // Lights a sentence for a page the reader asked for by name, without ever
      // leaving it: the first to start there, else one passing through. A page
      // of pictures keeps the sentence before it, so stepping on still works.
      function focusHere() {
        if (!S.focus.enabled || !S.focus.count) { return; }
        var paged = S.mode === "paged", passing = -1, before = 0;
        for (var i = 0; i < S.focus.count; i++) {
          var spans = S.focus.groups[i];
          if (!spans || !spans.length) { continue; }
          var first = firstRect(spans[0]);
          var start = paged ? first.left : first.top;
          var end = paged ? window.innerWidth : window.innerHeight;
          if (start >= end) { break; }
          if (start >= -2) { passing = i; break; }
          before = i;
          for (var j = 0; j < spans.length; j++) {
            var rects = spans[j].getClientRects();
            for (var k = 0; k < rects.length; k++) {
              if (rects[k].width > 0 && (paged ? rects[k].left >= -2 && rects[k].left < end
                                               : rects[k].bottom > 0 && rects[k].top < end)) { passing = i; }
            }
          }
        }
        lightSentence(passing >= 0 ? passing : before);
        S.focus.held = true;
      }

      // Picks the sentence to light after a page jump: the first one that starts
      // on the page now showing.
      S.syncFocusToPage = function (preferLast) {
        if (!S.focus.enabled || !S.focus.count) { return; }
        if (preferLast) { S.focusSentence(S.focus.count - 1, true); return; }
        for (var i = 0; i < S.focus.count; i++) {
          var spans = S.focus.groups[i];
          if (!spans || !spans.length) { continue; }
          var rect = firstRect(spans[0]);
          if (S.mode === "scrolling" ? rect.bottom >= 0 : rect.left >= -2) {
            S.focusSentence(i, true);
            return;
          }
        }
        S.focusSentence(0, true);
      };

      S.setFocusMode = function (enabled) {
        S.focus.enabled = enabled === true;
        if (S.focus.enabled) {
          prepareSentences();
          measure();      // wrapping text in spans can nudge the column count
          document.documentElement.classList.add("ml-focus-mode");
          if (S.focus.index >= 0) { S.focusSentence(S.focus.index, true); }
          else { S.syncFocusToPage(false); }
          scrolledBy = "jump";
        } else {
          document.documentElement.classList.remove("ml-focus-mode");
        }
        report();
      };

      // The last page any part of the lit sentence sits on, so a sentence that
      // runs past the page can be read to its end before focus moves on.
      function lastPageOfFocus() {
        var spans = S.focus.groups[S.focus.index];
        var last = S.page;
        if (!spans) { return last; }
        for (var i = 0; i < spans.length; i++) {
          var rects = spans[i].getClientRects();
          for (var j = 0; j < rects.length; j++) {
            if (rects[j].width <= 0 && rects[j].height <= 0) { continue; }
            // Post-transform rects, as in revealSpan.
            var page = Math.floor((rects[j].left + S.page * S.stride) / S.stride);
            if (page > last) { last = page; }
          }
        }
        return Math.min(last, S.pageCount - 1);
      }

      S.nextSentence = function () {
        if (S.mode === "paged" && S.focus.index >= 0 && lastPageOfFocus() > S.page) {
          S.goToPage(S.page + 1);
          return;
        }
        if (S.focus.index >= S.focus.count - 1) { post({ type: "edge", direction: "next" }); return; }
        S.focusSentence(S.focus.index + 1);
      };

      S.previousSentence = function () {
        if (S.focus.index <= 0) { post({ type: "edge", direction: "previous" }); return; }
        S.focusSentence(S.focus.index - 1);
      };

      // --- Position ----------------------------------------------------------
      function scrollExtent() {
        return Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
      }

      S.fraction = function () {
        if (S.mode === "scrolling") {
          return Math.min(1, Math.max(0, window.scrollY / scrollExtent()));
        }
        return S.pageCount > 1 ? S.page / (S.pageCount - 1) : 0;
      };

      // Whether the reader is turning pages, as opposed to a jump or a relayout
      // moving them; only then has what came before been read. Scrolls are heard
      // of late, so what caused the last one is kept: "read", "jump" or "relayout".
      var turning = false, relaying = false, scrolledBy = "jump";
      // Until everything has loaded and the page asked for is showing, a chapter
      // with pictures looks shorter than it is.
      var loaded = document.readyState === "complete", arrived = false;
      function byReader(move) {
        return function (argument) {
          var outer = turning;
          turning = true;
          scrolledBy = "read";
          try { return move(argument); } finally { turning = outer; }
        };
      }

      function report(type) {
        post({
          type: type || "position",
          doc: config.doc,
          read: turning,
          relayout: relaying,
          settled: loaded && arrived,
          page: S.page,
          pageCount: S.pageCount,
          fraction: S.fraction(),
          toc: currentTOC(),
          tocStart: firstTOCStart(),
          spread: isSpread(),
          atStart: S.mode === "scrolling" ? window.scrollY <= 1 : S.page <= 0,
          atEnd: S.mode === "scrolling"
            ? window.scrollY >= scrollExtent() - 1
            : S.page >= S.pageCount - 1,
          focus: S.focus.enabled,
          sentence: S.focus.index,
          sentenceCount: S.focus.count
        });
      }

      /// Moves the columns without changing the reader's page; the page curl uses
      /// this to render a neighbouring page, then restores `S.page`.
      S.showPage = function (page) {
        if (S.mode !== "paged") { return; }
        moveColumns(page);
      };

      function isSpread() {
        if (S.mode !== "paged") { return false; }
        return parseInt(window.getComputedStyle(document.body).columnCount, 10) === 2;
      }

      S.goToPage = function (page, silent) {
        if (S.mode === "scrolling") { return; }
        S.page = Math.min(Math.max(0, Math.round(page)), S.pageCount - 1);
        moveColumns(S.page);
        if (!silent) { report(); }
      };

      S.goToFraction = function (fraction, silent) {
        var f = Math.min(1, Math.max(0, fraction || 0));
        S.targetFraction = f;
        S.targetFragment = null;
        S.targetMark = null;
        if (S.mode === "scrolling") {
          scrolledBy = "jump";
          window.scrollTo(0, f * scrollExtent());
        } else {
          S.goToPage(f * (S.pageCount - 1), true);
        }
        // Entering a document backwards lands on its last sentence.
        S.syncFocusToPage(f >= 0.999);
        if (!silent) { report(); }
      };

      S.goToFragment = function (fragment, silent) {
        var target = findTarget(fragment);
        if (!target) { return false; }
        S.targetFraction = null;
        S.targetFragment = fragment;
        S.targetMark = null;
        if (S.mode === "scrolling") {
          scrolledBy = "jump";
          window.scrollTo(0, target.getBoundingClientRect().top + window.scrollY);
        } else {
          document.body.style.transform = "translateX(0px)";
          var left = target.getBoundingClientRect().left;
          S.goToPage(Math.floor(left / S.stride), true);
        }
        S.syncFocusToPage(false);
        if (!silent) { report(); }
        return true;
      };

      /// Goes to where a document that just loaded was asked to open.
      S.arrive = function (fraction, fragment) {
        arrived = true;
        if (!(fragment && S.goToFragment(fragment, true))) { S.goToFraction(fraction, true); }
        report();
      };

      S.next = byReader(function () {
        S.targetFraction = null;
        S.targetFragment = null;
        S.targetMark = null;
        if (S.focus.enabled && S.focus.count) { S.nextSentence(); return; }
        if (S.mode === "scrolling") {
          if (window.scrollY >= scrollExtent() - 1) { post({ type: "edge", direction: "next" }); return; }
          window.scrollBy({ top: window.innerHeight * 0.92, behavior: "instant" });
          report();
        } else {
          // Layout can still grow after the first measurement (fonts, late
          // images), so confirm the last page before leaving the document.
          if (S.page >= S.pageCount - 1) { measure(); }
          if (S.page < S.pageCount - 1) {
            S.goToPage(S.page + 1);
          } else {
            post({ type: "edge", direction: "next" });
          }
        }
      });

      S.previous = byReader(function () {
        S.targetFraction = null;
        S.targetFragment = null;
        S.targetMark = null;
        if (S.focus.enabled && S.focus.count) { S.previousSentence(); return; }
        if (S.mode === "scrolling") {
          if (window.scrollY <= 1) { post({ type: "edge", direction: "previous" }); return; }
          window.scrollBy({ top: -window.innerHeight * 0.92, behavior: "instant" });
          report();
        } else if (S.page > 0) {
          S.goToPage(S.page - 1);
        } else {
          post({ type: "edge", direction: "previous" });
        }
      });

      /// Text for a bookmark preview: the focused sentence when there is one,
      /// otherwise whatever sits near the top of the page.
      S.snippet = function () {
        if (S.focus.enabled) {
          var spans = S.focus.groups[S.focus.index];
          if (spans && spans.length) {
            var sentence = "";
            for (var i = 0; i < spans.length; i++) { sentence += spans[i].textContent; }
            sentence = sentence.replace(/\s+/g, " ").trim();
            if (sentence) {
              return sentence.length > 180 ? sentence.slice(0, 180) + "\u2026" : sentence;
            }
          }
        }
        try {
          // Left of center, so a two-page spread samples the left page, not the gutter.
          var x = window.innerWidth * 0.25;
          var y = window.innerHeight * 0.12;
          var range = document.caretRangeFromPoint(x, y);
          var node = range ? range.startContainer : null;
          var element = node ? (node.nodeType === 3 ? node.parentElement : node) : document.body;
          var text = (element && element.textContent) ? element.textContent : "";
          text = text.replace(/\s+/g, " ").trim();
          return text.length > 180 ? text.slice(0, 180) + "…" : text;
        } catch (e) {
          return "";
        }
      };

      // --- Marks ---------------------------------------------------------------
      // Handwriting and note pins. They sit in a layer beside the body, so they
      // never take part in the text's layout, and move with the same transform,
      // so page curl snapshots include them. Each one is tied to a character (or
      // an image) and is placed again whenever the text is laid out.
      var marks = { layer: null, pins: null, list: [], drawing: false, epoch: 0 };

      function markLayer() {
        if (marks.layer) { return marks.layer; }
        // Ink blends into the page, so text stays readable under a highlighter;
        // pins sit on top of it.
        marks.layer = makeLayer("ml-ink", config.dark === true ? "screen" : "multiply");
        marks.pins = makeLayer("ml-pins", "normal");
        if (S.mode === "paged") { moveColumns(S.page); }
        return marks.layer;
      }

      function makeLayer(id, blend) {
        var layer = document.createElement("div");
        layer.id = id;
        layer.setAttribute("aria-hidden", "true");
        styleMark(layer, { position: "absolute", left: "0", top: "0", margin: "0", padding: "0",
                           border: "0", "pointer-events": "none", "z-index": "1", "mix-blend-mode": blend });
        document.documentElement.appendChild(layer);
        return layer;
      }

      // Books style bare elements freely, so everything here is !important.
      function styleMark(element, values) {
        for (var key in values) { element.style.setProperty(key, values[key], "important"); }
      }

      /// The chapter's text nodes with the offset each one starts at. Sentence
      /// Focus splits nodes but never changes the text, so offsets stay valid.
      function textIndex() {
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        var nodes = [], starts = [], total = 0, node;
        while ((node = walker.nextNode())) {
          var tag = node.parentNode.nodeName.toLowerCase();
          if (tag === "script" || tag === "style" || tag === "noscript") { continue; }
          nodes.push(node);
          starts.push(total);
          total += node.nodeValue.length;
        }
        return { nodes: nodes, starts: starts, total: total };
      }

      function pictures() { return document.body.querySelectorAll("img, svg"); }

      function visibleRect(rects) {
        for (var i = 0; i < rects.length; i++) {
          if (rects[i].width > 0 && rects[i].height > 0) { return rects[i]; }
        }
        return null;
      }

      function characterRect(node, offset) {
        var range = document.createRange();
        range.setStart(node, offset);
        range.setEnd(node, offset + 1);
        return visibleRect(range.getClientRects());
      }

      function anchorRect(anchor, index) {
        var at = parseInt(String(anchor).slice(2), 10);
        if (isNaN(at) || at < 0) { return null; }
        if (String(anchor).charAt(0) === "i") {
          var picture = pictures()[at];
          return picture ? visibleRect(picture.getClientRects()) : null;
        }
        // The last node starting at or before the offset.
        var low = 0, high = index.nodes.length - 1;
        while (low < high) {
          var middle = (low + high + 1) >> 1;
          if (index.starts[middle] <= at) { low = middle; } else { high = middle - 1; }
        }
        // Collapsed whitespace has no box; the next character stands in for it.
        var offset = at - index.starts[low];
        for (var n = low, tries = 0; n < index.nodes.length && tries < 200; n++, offset = 0) {
          for (; offset < index.nodes[n].nodeValue.length && tries < 200; offset++, tries++) {
            var rect = characterRect(index.nodes[n], offset);
            if (rect) { return rect; }
          }
        }
        return null;
      }

      function bodyFontSize() {
        return parseFloat(window.getComputedStyle(document.body).fontSize) || 16;
      }

      function layoutKey() {
        return window.innerWidth + "x" + window.innerHeight + "|" + (config.layout || "");
      }

      function columnWidth() { return isSpread() ? S.stride / 2 : window.innerWidth; }

      function placeMarks() {
        if (!marks.list.length) { return; }
        var paged = S.mode === "paged";
        var layer = markLayer();
        var origin = layer.getBoundingClientRect();
        var index = textIndex(), font = bodyFontSize(), key = layoutKey();
        var column = columnWidth();

        for (var i = 0; i < marks.list.length; i++) {
          var mark = marks.list[i], item = mark.item;
          var rect = anchorRect(item.anchor, index);
          var scale = 1, x, y;
          if (!rect) {
            var page = Math.round(item.fraction * (S.pageCount - 1));
            x = item.x + (paged ? page * S.stride : 0);
            y = item.y + (paged ? 0 : item.fraction * scrollExtent());
          } else {
            var left = rect.left - origin.left, top = rect.top - origin.top;
            var same = item.key === key;
            var columnLeft = paged ? Math.floor((left + 0.5) / column) * column : 0;
            // Ink on a picture grows with the picture, ink on text with the text.
            var onPicture = String(item.anchor).charAt(0) === "i";
            var grown = item.font > 0 ? (onPicture ? rect.width : font) / item.font : 1;
            if (item.kind === "ink" && !same) { scale = Math.min(grown, column / item.width); }
            var spread = onPicture && !same ? grown : scale;
            y = top + item.dy * spread;
            if (item.align === "left") { x = columnLeft + item.dx; }
            else if (item.align === "right") { x = columnLeft + column - item.dx - item.width * scale; }
            else { x = left + item.dx * spread; }
            // In another layout the same offset can fall off the page.
            if (!same) {
              x = Math.max(columnLeft, Math.min(x, columnLeft + column - item.width * scale));
              if (paged) { y = Math.max(0, Math.min(y, window.innerHeight - item.height * scale)); }
              else { y = Math.max(0, y); }
            }
            page = paged ? Math.floor((left + 0.5) / S.stride) : 0;
          }
          mark.page = page;
          mark.scale = scale;
          styleMark(mark.element, { left: x + "px", top: y + "px",
                                    width: item.width * scale + "px", height: item.height * scale + "px" });
        }

        if (!paged) {
          // Clipped to the text's own height, so ink never lengthens the page.
          var extent = { width: "100%", overflow: "hidden",
                         height: document.body.getBoundingClientRect().height + "px" };
          styleMark(marks.layer, extent);
          styleMark(marks.pins, extent);
        }
      }

      /// Replaces the chapter's marks; resolves once their images can be painted.
      S.setMarks = function (items) {
        markLayer();
        marks.layer.textContent = "";
        marks.pins.textContent = "";
        var pending = [];
        marks.list = items.map(function (item) {
          var element = document.createElement("img");
          element.setAttribute("alt", "");
          styleMark(element, { position: "absolute", display: "block", margin: "0", padding: "0", border: "0",
                               "max-width": "none", "max-height": "none", "min-width": "0", "min-height": "0",
                               "float": "none", transform: "none", background: "none", "box-shadow": "none",
                               "object-fit": "fill", opacity: "1", transition: "none",
                               "pointer-events": item.kind === "note" ? "auto" : "none" });
          if (item.src) {
            element.src = item.src;
            if (element.decode) { pending.push(element.decode().catch(function () {})); }
          }
          if (item.kind === "note") {
            element.addEventListener("click", function (event) {
              event.stopPropagation();
              event.preventDefault();
              post({ type: "mark", id: item.id });
            }, false);
          }
          (item.kind === "note" ? marks.pins : marks.layer).appendChild(element);
          return { item: item, element: element, page: 0, scale: 1 };
        });
        placeMarks();
        showMarks();
        return Promise.all(pending).then(function () { return true; });
      };

      // While drawing, the ink is on the native canvas instead.
      function showMarks() {
        for (var i = 0; i < marks.list.length; i++) {
          var hidden = marks.drawing && marks.list[i].item.kind === "ink";
          styleMark(marks.list[i].element, { visibility: hidden ? "hidden" : "visible" });
        }
      }

      S.setDrawing = function (drawing) {
        marks.drawing = drawing === true;
        showMarks();
      };

      function frameKey() {
        return [marks.epoch, S.page, Math.round(window.scrollY),
                window.innerWidth, window.innerHeight].join("/");
      }

      /// The ink on the page now showing, in viewport coordinates, and a key that
      /// changes whenever those coordinates stop being valid.
      S.inkOnPage = function () {
        if (S.mode === "paged") { moveColumns(S.page); }
        noteLayout();
        var places = [];
        for (var i = 0; i < marks.list.length; i++) {
          var mark = marks.list[i];
          if (mark.item.kind !== "ink") { continue; }
          var rect = mark.element.getBoundingClientRect();
          var here = S.mode === "paged" ? mark.page === S.page
                                        : rect.bottom > 0 && rect.top < window.innerHeight;
          if (here) { places.push({ id: mark.item.id, x: rect.left, y: rect.top, scale: mark.scale }); }
        }
        return { key: frameKey(), places: places };
      };

      function distanceTo(rect, x, y) {
        var dx = Math.max(rect.left - x, 0, x - rect.right);
        var dy = Math.max(rect.top - y, 0, y - rect.bottom);
        // Beside a line counts as closer than above or below it.
        return dx * dx + dy * dy * 4;
      }

      /// The offset in `node` of the character nearest a point.
      function nearestCharacter(node, line, x) {
        var y = (line.top + line.bottom) / 2;
        var inside = Math.max(line.left + 1, Math.min(x, line.right - 1));
        var caret = document.caretRangeFromPoint ? document.caretRangeFromPoint(inside, y) : null;
        if (caret && caret.startContainer === node && node.nodeValue.length) {
          // Past the end of a line the caret belongs to the character that starts
          // the next one, which can be on another page.
          var guess = Math.min(caret.startOffset, node.nodeValue.length - 1);
          for (var back = 0; back < 2 && guess - back >= 0; back++) {
            var box = characterRect(node, guess - back);
            if (box && box.top < y && box.bottom > y && box.left < line.right + 1 && box.right > line.left - 1) {
              return guess - back;
            }
          }
        }
        var best = 0, bestDistance = Infinity;
        for (var i = 0; i < node.nodeValue.length; i++) {
          var rect = characterRect(node, i);
          if (!rect) { continue; }
          var distance = distanceTo(rect, inside, y);
          if (distance < bestDistance) { best = i; bestDistance = distance; }
        }
        return best;
      }

      /// Ties each viewport rectangle to the text or picture nearest its center.
      /// Returns null if the page moved since `key` was handed out.
      S.anchorRects = function (rects, key) {
        if (key && key !== frameKey()) { return null; }
        if (S.mode === "paged") { moveColumns(S.page); }
        var paged = S.mode === "paged";
        var index = textIndex(), lines = [], i, j;

        function onScreen(rect) {
          return rect.width > 0 && rect.height > 0 && rect.right > 0 && rect.bottom > 0 &&
                 rect.left < window.innerWidth && rect.top < window.innerHeight;
        }
        for (i = 0; i < index.nodes.length; i++) {
          if (!index.nodes[i].nodeValue.trim()) { continue; }
          var range = document.createRange();
          range.selectNodeContents(index.nodes[i]);
          var found = range.getClientRects();
          for (j = 0; j < found.length; j++) {
            if (onScreen(found[j])) { lines.push({ text: i, rect: found[j] }); }
          }
        }
        var images = pictures();
        for (i = 0; i < images.length; i++) {
          var box = images[i].getBoundingClientRect();
          if (onScreen(box)) { lines.push({ picture: i, rect: box }); }
        }

        // Pins and ink would otherwise be what caretRangeFromPoint finds.
        markLayer();
        styleMark(marks.layer, { display: "none" });
        styleMark(marks.pins, { display: "none" });
        var column = columnWidth();
        var result = rects.map(function (rect) {
          var cx = rect.x + rect.width / 2, cy = rect.y + rect.height / 2;
          var place = { anchor: "", align: "left", dx: rect.x, dy: 0, font: bodyFontSize(), key: layoutKey(),
                        x: rect.x, y: rect.y, fraction: S.fraction(), snippet: "" };
          var nearest = null, nearestDistance = Infinity;
          for (var n = 0; n < lines.length; n++) {
            var distance = distanceTo(lines[n].rect, cx, cy);
            if (distance < nearestDistance) { nearest = lines[n]; nearestDistance = distance; }
          }
          if (!nearest) { return place; }

          var at;
          if (nearest.picture !== undefined) {
            place.anchor = "i:" + nearest.picture;
            at = nearest.rect;
            place.font = at.width;
          } else {
            var node = index.nodes[nearest.text];
            var offset = nearestCharacter(node, nearest.rect, cx);
            place.anchor = "t:" + (index.starts[nearest.text] + offset);
            at = characterRect(node, offset) || nearest.rect;
            var around = (node.nodeValue.length < 40 ? blockAncestor(node).textContent : node.nodeValue);
            var clean = around.replace(/\s+/g, " ").trim();
            place.snippet = clean.length > 140 ? clean.slice(0, 140) + "\u2026" : clean;
          }
          place.dy = rect.y - at.top;

          // Ink on a word follows the word. Ink in a margin, or across the column,
          // keeps its side of the page instead.
          var line = nearest.rect, slack = line.height * 0.8;
          var onText = cx > line.left - 8 && cx < line.right + 8 && cy > line.top - slack && cy < line.bottom + slack;
          if (onText && (nearest.picture !== undefined || rect.width < column * 0.6)) {
            place.align = "char";
            place.dx = rect.x - at.left;
          } else {
            var columnLeft = paged ? Math.floor((at.left + 0.5) / column) * column : 0;
            var left = rect.x - columnLeft, right = columnLeft + column - (rect.x + rect.width);
            place.align = left <= right ? "left" : "right";
            place.dx = Math.min(left, right);
          }
          return place;
        });
        marks.layer.style.removeProperty("display");
        marks.pins.style.removeProperty("display");
        return result;
      };

      /// Fingers moved the page, so nothing asked for earlier holds any more.
      function releaseTarget() {
        S.targetFraction = null;
        S.targetFragment = null;
        S.targetMark = null;
      }

      /// The reader scrolls, by touch or from over the drawing canvas.
      S.willScroll = function () {
        releaseTarget();
        scrolledBy = "read";
      };

      /// Where a scroll made over the drawing canvas came to rest.
      S.scrolledTo = function (y) {
        S.willScroll();
        window.scrollTo(0, y);
      };

      S.goToMark = function (id, silent) {
        for (var i = 0; i < marks.list.length; i++) {
          if (marks.list[i].item.id !== id) { continue; }
          S.targetFraction = null;
          S.targetFragment = null;
          S.targetMark = id;
          if (S.mode === "scrolling") {
            var top = marks.list[i].element.getBoundingClientRect().top + window.scrollY;
            scrolledBy = "jump";
            window.scrollTo(0, Math.max(0, top - window.innerHeight * 0.3));
          } else {
            S.goToPage(marks.list[i].page, true);
          }
          focusHere();
          if (!silent) { report(); }
          return true;
        }
        return false;
      };

      /// Turns a whole page even in Sentence Focus, which otherwise steps by
      /// sentence; used by the markup bar.
      S.turnPage = byReader(function (forward) {
        var focused = S.focus.enabled;
        S.focus.enabled = false;
        if (forward) { S.next(); } else { S.previous(); }
        S.focus.enabled = focused;
        focusHere();
        if (focused) { report(); }
      });

      // --- Input -------------------------------------------------------------
      function hasSelection() {
        var selection = window.getSelection();
        return selection && selection.toString().length > 0;
      }

      document.addEventListener("click", function (event) {
        if (hasSelection()) { return; }
        var node = event.target;
        while (node) {
          if (node.localName === "a") {
            // Links inside the book are handed to Swift, which moves the reader
            // there. Letting WebKit follow them would load the file behind the
            // reader's back and scroll the viewport against the page transform.
            var raw = node.getAttribute("href") ||
                      node.getAttributeNS("http://www.w3.org/1999/xlink", "href");
            var url = null;
            try { url = raw ? new URL(raw, document.baseURI) : null; } catch (e) {}
            if (url && url.protocol === "file:") {
              event.preventDefault();
              post({ type: "link", href: url.href });
            }
            return;
          }
          node = node.parentElement;
        }
        var third = window.innerWidth / 3;
        var zone = event.clientX < third ? "left" : (event.clientX > third * 2 ? "right" : "center");
        post({ type: "tap", zone: zone });
      }, false);

      var touchStartX = 0, touchStartY = 0, touchTime = 0;
      document.addEventListener("touchstart", function (event) {
        if (event.touches.length !== 1) { return; }
        touchStartX = event.touches[0].clientX;
        touchStartY = event.touches[0].clientY;
        touchTime = Date.now();
      }, { passive: true });

      document.addEventListener("touchend", function (event) {
        // With the page curl on, Swift owns horizontal drags — unless Sentence
        // Focus is on, when a drag steps a sentence instead of turning a page.
        if (S.mode !== "paged" || hasSelection()) { return; }
        if (S.curlEnabled && !S.focus.enabled) { return; }
        var touch = event.changedTouches[0];
        if (!touch) { return; }
        var dx = touch.clientX - touchStartX;
        var dy = touch.clientY - touchStartY;
        if (Date.now() - touchTime > 700) { return; }
        if (Math.abs(dx) > 45 && Math.abs(dx) > Math.abs(dy) * 1.5) {
          if (dx < 0) { S.next(); } else { S.previous(); }
        }
      }, { passive: true });

      if (S.mode === "paged") {
        // Pages move by transform alone; any scroll (focus, find, a stray
        // fragment jump) would offset the columns and jumble the page.
        window.addEventListener("scroll", function () {
          if (window.scrollX !== 0 || window.scrollY !== 0) { window.scrollTo(0, 0); }
        }, { passive: true });
      }

      if (S.mode === "scrolling") {
        document.addEventListener("touchmove", S.willScroll, { passive: true });
        document.addEventListener("wheel", S.willScroll, { passive: true });
        var scrollTimer = null;
        window.addEventListener("scroll", function () {
          if (scrollTimer) { clearTimeout(scrollTimer); }
          scrollTimer = setTimeout(function () {
            if (scrolledBy === "read") { byReader(report)(); return; }
            relaying = scrolledBy === "relayout";
            report();
            relaying = false;
          }, 120);
        }, { passive: true });
      }

      // Most late relayouts, such as the load event's, move nothing. Only a real
      // change may take the page away from ink being drawn on it.
      var lastLayout = null;
      function noteLayout() {
        var origin = document.body.getBoundingClientRect();
        var nodes = textIndex().nodes, step = Math.max(1, Math.floor(nodes.length / 60));
        var key = [layoutKey(), S.pageCount, nodes.length].join(), parts = [S.stride];
        function add(rect) {
          parts.push(rect.left - origin.left, rect.top - origin.top, rect.width, rect.height);
        }
        for (var i = 0; i < nodes.length; i += step) {
          var rect = nodes[i].nodeValue.trim() ? characterRect(nodes[i], nodes[i].nodeValue.search(/\S/)) : null;
          if (rect) { add(rect); }
        }
        var images = pictures();
        for (i = 0; i < images.length; i++) { add(images[i].getBoundingClientRect()); }
        // Scrolling by part of a pixel changes the fractions; that isn't a move.
        var same = lastLayout !== null && lastLayout.key === key && lastLayout.parts.length === parts.length &&
                   parts.every(function (part, n) { return Math.abs(part - lastLayout.parts[n]) < 0.75; });
        if (!same) {
          marks.epoch++;
          lastLayout = { key: key, parts: parts };
        }
      }

      // Until ink has been asked for there is nothing to compare, or to protect.
      function checkLayout() {
        if (lastLayout === null) { marks.epoch++; } else { noteLayout(); }
      }

      // Re-measure on rotation, split-view resize, and late-loading images.
      var resizeTimer = null;
      function relayout() {
        relaying = true;
        try { layOutAgain(); } finally { relaying = false; }
        scrolledBy = "relayout";
      }
      function layOutAgain() {
        if (S.focus.enabled && S.focus.index >= 0) {
          // While focused, the lit sentence is the anchor worth keeping, not the
          // page fraction, unless the page itself was what was asked for.
          var held = S.focus.held, at = S.fraction();
          measure();
          checkLayout();
          if (!held) {
            S.focusSentence(S.focus.index, true);
          } else if (!(S.targetMark && S.goToMark(S.targetMark, true))) {
            if (S.mode === "paged") { S.goToPage(Math.round(at * (S.pageCount - 1)), true); }
            focusHere();
          }
          report();
          return;
        }
        var fraction = S.targetFraction !== null ? S.targetFraction : S.fraction();
        measure();
        checkLayout();
        if (!(S.targetFragment && S.goToFragment(S.targetFragment, true)) &&
            !(S.targetMark && S.goToMark(S.targetMark, true))) {
          S.goToFraction(fraction, true);
        }
        report();
      }
      window.addEventListener("resize", function () {
        scrolledBy = "relayout";
        if (resizeTimer) { clearTimeout(resizeTimer); }
        resizeTimer = setTimeout(relayout, 120);
      });
      window.addEventListener("load", function () {
        setTimeout(function () { loaded = true; relayout(); }, 0);
      });
      if (document.fonts && document.fonts.ready) {
        document.fonts.ready.then(function () { setTimeout(relayout, 0); });
      }

      // --- Start -------------------------------------------------------------
      injectStyle();
      measure();
      if (S.focus.enabled) {
        prepareSentences();
        measure();
        document.documentElement.classList.add("ml-focus-mode");
        S.focusSentence(0, true);
      }
      S.ready = true;
      report("ready");
    })();
    """#
}
