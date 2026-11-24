import Foundation
import WebKit

/// The find bar of a browser pane: what's searched for, and where in the matches it is.
struct BrowserFind: Equatable {
    var text = ""
    /// Matches on the page; nil before the first search.
    var total: Int?
    /// The current match, from 0.
    var index: Int?
    /// Changes each time ⌘F is pressed, so an open bar takes the keyboard again.
    var focusRequest = 0
}

/// Find in the page (⌘F): every match is highlighted, the current one more strongly, and
/// scrolled to. The search runs in Nems's own script world, out of the page's reach.
extension BrowserPane {
    func startFind() {
        if find == nil {
            find = BrowserFind()
        } else {
            find?.focusRequest += 1
        }
    }

    func updateFind(_ text: String) {
        guard find != nil else { return }
        find?.text = text
        searchPage(step: 0, after: .milliseconds(120))
    }

    func findNext() { searchPage(step: 1) }
    func findPrevious() { searchPage(step: -1) }

    func endFind() {
        guard find != nil else { return }
        find = nil
        findTask?.cancel()
        findTask = Task { [webView] in
            _ = try? await webView.callAsyncJavaScript(Self.clearFindScript, arguments: [:], in: nil, contentWorld: .defaultClient)
        }
        focus()
    }

    /// Searches again (`step` 0) or moves to the next (1) or previous (-1) match.
    /// Typing waits `after` a moment, so a long page isn't searched on every key.
    func searchPage(step: Int, after delay: Duration? = nil) {
        guard let text = find?.text else { return }
        findTask?.cancel()
        findTask = Task { [weak self, webView] in
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let result = try? await webView.callAsyncJavaScript(Self.findScript, arguments: ["text": text, "step": step], in: nil, contentWorld: .defaultClient) as? [String: Any]
            guard !Task.isCancelled, let self, self.find?.text == text else { return }
            let total = (result?["total"] as? NSNumber)?.intValue ?? 0
            let index = (result?["index"] as? NSNumber)?.intValue ?? -1
            self.find?.total = text.isEmpty ? nil : total
            self.find?.index = index >= 0 ? index : nil
        }
    }

    /// Arguments: `text`, and `step` (0: search again, 1: next, -1: previous). Returns
    /// `{total, index}`. Matches may span elements ("<b>foo</b>bar"), ignore case, and
    /// skip what isn't shown; at most 1,000.
    static let findScript = #"""
    const state = window.__nemsFind || (window.__nemsFind = { text: null, ranges: [], index: -1 });
    const canHighlight = typeof CSS !== 'undefined' && CSS.highlights && typeof Highlight !== 'undefined';

    function collect(needle) {
      if (!needle) return [];
      const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'TEXTAREA', 'INPUT', 'SELECT', 'OPTION']);
      const shown = new Map();
      const nodes = [], starts = [];
      let text = '';
      const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const parent = node.parentElement;
        if (!parent || !node.nodeValue || skip.has(parent.tagName)) continue;
        let visible = shown.get(parent);
        if (visible === undefined) {
          visible = parent.checkVisibility ? parent.checkVisibility({ visibilityProperty: true }) : parent.getClientRects().length > 0;
          shown.set(parent, visible);
        }
        if (!visible) continue;
        nodes.push(node);
        starts.push(text.length);
        text += node.nodeValue;
      }
      // Lowercasing can change a string's length (rare letters); then case counts.
      const lower = text.toLowerCase(), lowerNeedle = needle.toLowerCase();
      const sameLength = lower.length === text.length && lowerNeedle.length === needle.length;
      const haystack = sameLength ? lower : text, wanted = sameLength ? lowerNeedle : needle;
      // The node holding `offset`: the last one starting at or before it (before it, for
      // the end of a match, which is exclusive).
      function nodeAt(offset, isEnd) {
        let low = 0, high = starts.length - 1;
        while (low < high) {
          const middle = (low + high + 1) >> 1;
          if (isEnd ? starts[middle] < offset : starts[middle] <= offset) low = middle; else high = middle - 1;
        }
        return low;
      }
      const ranges = [];
      for (let at = haystack.indexOf(wanted); at !== -1 && ranges.length < 1000; at = haystack.indexOf(wanted, at + wanted.length)) {
        const first = nodeAt(at, false), last = nodeAt(at + wanted.length, true);
        const range = document.createRange();
        range.setStart(nodes[first], at - starts[first]);
        range.setEnd(nodes[last], at + wanted.length - starts[last]);
        ranges.push(range);
      }
      return ranges;
    }

    if (step === 0 || text !== state.text || state.ranges.some((range) => range.collapsed)) {
      state.text = text;
      state.ranges = collect(text);
      // Start at the first match on screen or below it, as browsers do.
      const below = state.ranges.findIndex((range) => range.getBoundingClientRect().bottom >= 0);
      state.index = state.ranges.length ? Math.max(below, 0) : -1;
    } else if (state.ranges.length) {
      state.index = (state.index + step + state.ranges.length) % state.ranges.length;
    }

    const current = state.ranges[state.index];
    if (canHighlight) {
      if (!document.getElementById('nems-find-style')) {
        const style = document.createElement('style');
        style.id = 'nems-find-style';
        style.textContent = '::highlight(nems-find){background-color:rgba(255,204,0,.45);color:inherit}::highlight(nems-find-current){background-color:#ff9500;color:#000}';
        (document.head || document.documentElement).appendChild(style);
      }
      CSS.highlights.set('nems-find', new Highlight(...state.ranges));
      if (current) {
        const highlight = new Highlight(current);
        highlight.priority = 1;
        CSS.highlights.set('nems-find-current', highlight);
      } else {
        CSS.highlights.delete('nems-find-current');
      }
    }
    if (current) {
      const rect = current.getBoundingClientRect();
      if (rect.top < 0 || rect.bottom > innerHeight || rect.left < 0 || rect.right > innerWidth) {
        const element = current.startContainer.parentElement;
        if (element) element.scrollIntoView({ block: 'center', inline: 'nearest' });
      }
    }
    return { total: state.ranges.length, index: state.index };
    """#

    static let clearFindScript = #"""
    if (typeof CSS !== 'undefined' && CSS.highlights) {
      CSS.highlights.delete('nems-find');
      CSS.highlights.delete('nems-find-current');
    }
    const style = document.getElementById('nems-find-style');
    if (style) style.remove();
    window.__nemsFind = null;
    """#
}
