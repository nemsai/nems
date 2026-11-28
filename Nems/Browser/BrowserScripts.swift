import Foundation

/// JavaScript that browser panes run in their pages.
enum BrowserScripts {
    /// Before a snapshot: WebKit's snapshots don't draw `backdrop-filter` (macOS's
    /// compositor blurs, not the page), so a frosted header would come out see-through,
    /// with the page behind it sharp. This finds those elements and returns where they
    /// are on screen, so a first snapshot can tell what colour each one shows
    /// (`BrowserPane.backdropColors`). Runs in its own content world; the page's scripts
    /// don't see it.
    static let findBackdrops = #"""
    const found = [];
    const rects = [];
    for (const element of document.querySelectorAll('*')) {
      const style = getComputedStyle(element);
      const filter = style.backdropFilter || style.webkitBackdropFilter;
      if (!filter || filter === 'none') continue;
      const rect = element.getBoundingClientRect();
      found.push(element);
      rects.push([rect.left, rect.top, rect.width, rect.height]);
    }
    window.__nemsBackdrops = found;
    return { width: window.innerWidth, rects };
    """#

    /// Gives each element `findBackdrops` found a solid background: `colors[i]`, the
    /// colour it shows on screen, about what the blur looks like. Without one (off
    /// screen), its own colour over the page's. Set without a transition (a header that
    /// fades its background would still be see-through in the snapshot, taken right
    /// away). Undone by `restoreBackdrops`.
    static let flattenBackdrops = #"""
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 1;
    const context = canvas.getContext('2d', { willReadFrequently: true });
    const opaque = (color) => !!color && color !== 'transparent' && !/^rgba\(.*,\s*0\)$/.test(color);
    let page = 'rgb(255, 255, 255)';
    for (const element of [document.body, document.documentElement]) {
      const color = element && getComputedStyle(element).backgroundColor;
      if (opaque(color)) { page = color; break; }
    }
    // Any CSS colour (oklch too) over the page's, read back as one sRGB pixel.
    const blended = (color) => {
      context.globalCompositeOperation = 'copy';
      context.fillStyle = page;
      context.fillRect(0, 0, 1, 1);
      context.globalCompositeOperation = 'source-over';
      context.fillStyle = color;
      context.fillRect(0, 0, 1, 1);
      const [r, g, b] = context.getImageData(0, 0, 1, 1).data;
      return `rgb(${r}, ${g}, ${b})`;
    };
    const saved = [];
    const keep = (element, property) => [property, element.style.getPropertyValue(property), element.style.getPropertyPriority(property)];
    (window.__nemsBackdrops || []).forEach((element, index) => {
      if (!element.isConnected) return;
      const color = (colors && colors[index]) || blended(getComputedStyle(element).backgroundColor);
      saved.push([element, keep(element, 'background-color'), keep(element, 'transition')]);
      element.style.setProperty('transition', 'none', 'important');
      element.style.setProperty('background-color', color, 'important');
    });
    delete window.__nemsBackdrops;
    // Applied now, not at the next style update.
    for (const [element] of saved) getComputedStyle(element).backgroundColor;
    window.__nemsFlattenedBackdrops = saved;
    return saved.length;
    """#

    static let restoreBackdrops = #"""
    const saved = window.__nemsFlattenedBackdrops || [];
    const put = (element, [property, value, priority]) => {
      if (value) element.style.setProperty(property, value, priority);
      else element.style.removeProperty(property);
    };
    // The colour first, while transitions are still off: no fade back.
    for (const [element, background] of saved) put(element, background);
    for (const [element] of saved) getComputedStyle(element).backgroundColor;
    for (const [element, , transition] of saved) put(element, transition);
    delete window.__nemsFlattenedBackdrops;
    return true;
    """#

    /// In the page's world at document start: console messages, errors and failed loads
    /// go to the pane (`nems browser console`).
    static let consoleCapture = #"""
    (() => {
      if (window.__nemsConsole) return;
      window.__nemsConsole = true;
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nemsConsole;
      if (!handler) return;
      const show = (value) => {
        if (typeof value === 'string') return value;
        if (value instanceof Error) return value.stack || String(value);
        try { return JSON.stringify(value); } catch (e) { return String(value); }
      };
      const post = (level, args) => {
        try { handler.postMessage({ level, text: Array.from(args).map(show).join(' ') }); } catch (e) {}
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        console[level] = function (...args) { post(level, args); return original.apply(this, args); };
      }
      addEventListener('error', (event) => {
        const target = event.target;
        if (target && target !== window && (target.src || target.href)) {
          post('error', ['Failed to load ' + (target.src || target.href)]);
        } else if (event.message) {
          post('error', [event.message + (event.filename ? ' (' + event.filename + ':' + event.lineno + ')' : '')]);
        }
      }, true);
      addEventListener('unhandledrejection', (event) => {
        const reason = event.reason;
        post('error', ['Unhandled promise rejection: ' + ((reason && (reason.stack || reason.message)) || String(reason))]);
      });
    })();
    """#

    /// `nems browser emulate --reduced-motion`: WebKit has no switch for it, so in the
    /// page's world the page's own `prefers-reduced-motion` media rules (readable
    /// stylesheets) and `matchMedia` answer as if the user chose `mode` ("reduce",
    /// "no-preference"; null restores them). At document start of every page while set.
    static func motionEmulation(_ mode: String?) -> String {
        let value = mode.map { "'\($0)'" } ?? "null"
        return #"""
        (() => {
          const MODE = \#(value);
          if (window.__nemsMotion) { window.__nemsMotion.set(MODE); return; }
          let mode = MODE;
          const originals = new Map();
          const rewrite = (text) => text.replace(/\(\s*prefers-reduced-motion\s*(?::\s*(reduce|no-preference)\s*)?\)/g,
            (match, value) => ((value || 'reduce') === mode ? '(min-width: 0px)' : '(max-width: 0px)'));
          const visit = (rules) => {
            for (const rule of Array.from(rules)) {
              if (rule instanceof CSSMediaRule) {
                const original = originals.has(rule) ? originals.get(rule) : rule.media.mediaText;
                if (/prefers-reduced-motion/.test(original)) {
                  originals.set(rule, original);
                  try { rule.media.mediaText = mode ? rewrite(original) : original; } catch (e) {}
                }
              }
              let inner = null;
              try { inner = rule.cssRules; } catch (e) {}
              if (inner && inner.length) visit(inner);
            }
          };
          const apply = () => {
            for (const sheet of Array.from(document.styleSheets)) {
              let rules = null;
              try { rules = sheet.cssRules; } catch (e) {}
              if (rules) visit(rules);
            }
          };
          const realMatchMedia = window.matchMedia.bind(window);
          window.matchMedia = function (query) {
            return realMatchMedia(mode && /prefers-reduced-motion/.test(String(query)) ? rewrite(String(query)) : query);
          };
          // Stylesheets added or loaded later (bundlers, hot reload).
          let queued = false;
          const later = () => {
            if (queued || !mode) return;
            queued = true;
            setTimeout(() => { queued = false; apply(); }, 50);
          };
          new MutationObserver((records) => {
            if (records.some((r) => Array.from(r.addedNodes).some((n) => n.nodeName === 'STYLE' || n.nodeName === 'LINK'))) later();
          }).observe(document, { childList: true, subtree: true });
          document.addEventListener('load', later, true);
          document.addEventListener('DOMContentLoaded', later);
          window.__nemsMotion = { set(value) { mode = value; apply(); return true; } };
          apply();
        })();
        """#
    }

    /// The automation library, run in Nems's own content world (pages can't see or
    /// change it); each call ends with `return NemsAuto.<function>(…)`.
    static let automation = #"""
    const NemsAuto = (() => {
      if (window.__nemsAuto) return window.__nemsAuto;
      const refs = new Map();
      let nextRef = 1;
      const INTERACTIVE = new Set(['button', 'link', 'checkbox', 'radio', 'textbox', 'searchbox', 'combobox',
        'listbox', 'option', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'switch', 'slider',
        'spinbutton', 'treeitem']);
      const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK']);
      const LANDMARKS = { NAV: 'navigation', MAIN: 'main', HEADER: 'banner', FOOTER: 'contentinfo', ASIDE: 'complementary', FORM: 'form', DIALOG: 'dialog' };

      const clean = (text, limit = 160) => {
        const value = String(text || '').replace(/\s+/g, ' ').trim();
        return value.length > limit ? value.slice(0, limit - 1) + '…' : value;
      };

      function hidden(el) {
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
        const style = getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') return true;
        if (style.display === 'contents') return false;
        if (el.getClientRects().length === 0 && style.position !== 'fixed') return true;
        return false;
      }

      function role(el) {
        const explicit = el.getAttribute('role');
        if (explicit) return explicit.trim().split(/\s+/)[0].toLowerCase();
        const tag = el.tagName;
        switch (tag) {
          case 'A': case 'AREA': return el.hasAttribute('href') ? 'link' : null;
          case 'BUTTON': case 'SUMMARY': return 'button';
          case 'SELECT': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
          case 'TEXTAREA': return 'textbox';
          case 'OPTION': return 'option';
          case 'IMG': return el.getAttribute('alt') === '' ? null : 'img';
          case 'H1': case 'H2': case 'H3': case 'H4': case 'H5': case 'H6': return 'heading';
          case 'UL': case 'OL': return 'list';
          case 'LI': return 'listitem';
          case 'TABLE': return 'table';
          case 'INPUT': {
            const type = (el.getAttribute('type') || 'text').toLowerCase();
            if (['button', 'submit', 'reset', 'image'].includes(type)) return 'button';
            if (type === 'checkbox') return 'checkbox';
            if (type === 'radio') return 'radio';
            if (type === 'range') return 'slider';
            if (type === 'number') return 'spinbutton';
            if (type === 'search') return 'searchbox';
            if (type === 'hidden') return null;
            return el.hasAttribute('list') ? 'combobox' : 'textbox';
          }
        }
        if (LANDMARKS[tag]) return LANDMARKS[tag];
        if (el.isContentEditable && (el.parentElement == null || !el.parentElement.isContentEditable)) return 'textbox';
        return null;
      }

      function name(el) {
        const aria = el.getAttribute('aria-label');
        if (aria && aria.trim()) return clean(aria);
        const labelledBy = el.getAttribute('aria-labelledby');
        if (labelledBy) {
          const text = labelledBy.split(/\s+/).map((id) => { const l = document.getElementById(id); return l ? l.innerText : ''; }).join(' ');
          if (text.trim()) return clean(text);
        }
        const tag = el.tagName;
        if (el.labels && el.labels.length) {
          const text = Array.from(el.labels).map((l) => l.innerText).join(' ');
          if (text.trim()) return clean(text);
        }
        if (tag === 'INPUT') {
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          if (['button', 'submit', 'reset'].includes(type)) return clean(el.value || type);
          if (type === 'image') return clean(el.alt || el.value || 'submit');
          return clean(el.placeholder || el.title || el.getAttribute('name') || '');
        }
        if (tag === 'TEXTAREA' || tag === 'SELECT') return clean(el.placeholder || el.title || el.getAttribute('name') || '');
        if (tag === 'IMG') return clean(el.alt || el.title || '');
        const text = clean(el.innerText || el.textContent || '');
        if (text) return text;
        const image = el.querySelector && el.querySelector('img[alt], svg title, [aria-label]');
        if (image) return clean(image.getAttribute('alt') || image.getAttribute('aria-label') || image.textContent);
        return clean(el.title || '');
      }

      function isClickable(el) {
        if (el.hasAttribute('onclick')) return true;
        const tabindex = el.getAttribute('tabindex');
        if (tabindex !== null && Number(tabindex) >= 0 && !['BODY', 'HTML'].includes(el.tagName)) {
          return getComputedStyle(el).cursor === 'pointer' || !!el.getAttribute('aria-label');
        }
        return false;
      }

      function refFor(el) {
        let ref = el.getAttribute('data-nems-ref');
        if (ref && refs.get(ref) === el) return ref;
        ref = 'e' + nextRef++;
        el.setAttribute('data-nems-ref', ref);
        refs.set(ref, el);
        return ref;
      }

      function details(el, r) {
        const parts = [];
        const tag = el.tagName;
        if (r === 'heading') parts.push('level=' + (Number(tag.slice(1)) || el.getAttribute('aria-level') || 2));
        if (r === 'checkbox' || r === 'radio' || r === 'switch') {
          const checked = el.checked !== undefined ? el.checked : el.getAttribute('aria-checked') === 'true';
          parts.push(checked ? 'checked' : 'unchecked');
        }
        if (['textbox', 'searchbox', 'combobox', 'spinbutton', 'slider'].includes(r)) {
          const value = tag === 'SELECT' ? (el.selectedOptions[0] ? el.selectedOptions[0].text : '')
            : (el.isContentEditable ? el.innerText : el.value);
          if (value !== undefined && value !== null && String(value).length) {
            parts.push('value="' + clean(el.type === 'password' ? '•'.repeat(String(value).length) : value, 80) + '"');
          }
        }
        if (el.disabled || el.getAttribute('aria-disabled') === 'true') parts.push('disabled');
        if (el.getAttribute('aria-expanded')) parts.push('expanded=' + el.getAttribute('aria-expanded'));
        if (el.getAttribute('aria-selected') === 'true' || (tag === 'OPTION' && el.selected)) parts.push('selected');
        if (document.activeElement === el) parts.push('focused');
        if (r === 'link') {
          const href = el.getAttribute('href') || '';
          if (href && !href.startsWith('javascript:')) parts.push('→ ' + clean(href, 100));
        }
        return parts.length ? ' ' + parts.join(' ') : '';
      }

      function snapshot() {
        const lines = [];
        let chars = 0;
        let truncated = false;
        let text = '';
        const limit = 60000;
        const push = (depth, line) => {
          if (truncated) return;
          if (chars + line.length > limit) { truncated = true; return; }
          chars += line.length;
          lines.push('  '.repeat(Math.min(depth, 8)) + line);
        };
        const flush = (depth) => {
          const value = clean(text, 600);
          text = '';
          if (value) push(depth, 'text: ' + value);
        };
        const isBlock = (el) => {
          const display = getComputedStyle(el).display;
          return !display.startsWith('inline') && display !== 'contents';
        };
        // Inside a label of a control: its text is already the control's name.
        let quiet = 0;
        const walk = (node, depth) => {
          if (truncated) return;
          for (let child = node.firstChild; child; child = child.nextSibling) {
            if (child.nodeType === Node.TEXT_NODE) {
              if (!quiet) text += child.textContent;
              continue;
            }
            if (child.nodeType !== Node.ELEMENT_NODE || SKIP.has(child.tagName)) continue;
            const el = child;
            if (el.id === '__nems_highlight' || hidden(el)) continue;
            if (el.tagName === 'BR') { text += ' '; continue; }
            const r = role(el);
            const interactive = (r && INTERACTIVE.has(r)) || isClickable(el);
            if (interactive || r === 'heading' || r === 'img') {
              flush(depth);
              const label = name(el);
              const ref = interactive ? ' [' + refFor(el) + ']' : '';
              push(depth, (r || 'clickable') + (label ? ' "' + label.replace(/"/g, '\\"') + '"' : '') + ref + details(el, r || ''));
              // Options of a list box are worth showing; other content is its name.
              if (el.tagName === 'SELECT') {
                for (const option of Array.from(el.options).slice(0, 30)) {
                  push(depth + 1, 'option "' + clean(option.text, 80) + '"' + (option.selected ? ' selected' : ''));
                }
              } else if (interactive && !['link', 'button', 'tab', 'menuitem', 'option', 'checkbox', 'radio', 'switch'].includes(r)) {
                walk(el, depth + 1);
              } else if (el.querySelector('a[href], button, input, select, textarea, [role=button], [role=link]')) {
                walk(el, depth + 1);
                text = '';
              }
              continue;
            }
            if (el.tagName === 'LABEL' && el.control && !hidden(el.control)) {
              quiet++;
              walk(el, depth);
              quiet--;
              continue;
            }
            const landmark = r && ['navigation', 'main', 'banner', 'contentinfo', 'complementary', 'form', 'dialog', 'list', 'table'].includes(r) ? r : null;
            const block = isBlock(el);
            if (block) flush(depth);
            if (landmark && (landmark !== 'list' || el.children.length > 0)) {
              const label = el.getAttribute('aria-label');
              push(depth, landmark + (label ? ' "' + clean(label) + '"' : '') + ':');
              walk(el, depth + 1);
              flush(depth + 1);
            } else {
              walk(el, depth);
              if (el.shadowRoot) walk(el.shadowRoot, depth);
              if (el.tagName === 'IFRAME') {
                try { if (el.contentDocument && el.contentDocument.body) walk(el.contentDocument.body, depth + 1); } catch (e) {}
              }
            }
            if (block) flush(depth);
          }
        };
        if (document.body) walk(document.body, 0);
        flush(0);
        const header = ['Page: ' + clean(document.title || '(untitled)', 200), 'URL: ' + location.href];
        const dialog = Array.from(document.querySelectorAll('dialog[open], [role=dialog], [aria-modal=true]')).find((d) => !hidden(d));
        if (dialog) header.push('A dialog is open: ' + clean(name(dialog) || 'untitled', 80));
        if (truncated) lines.push('… (the page is longer; scroll or use find to reach the rest)');
        return header.join('\n') + '\n\n' + (lines.length ? lines.join('\n') : '(the page shows nothing)');
      }

      function* allElements(root) {
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
        for (let node = walker.currentNode; node; node = walker.nextNode()) {
          if (node.nodeType === Node.ELEMENT_NODE) {
            yield node;
            if (node.shadowRoot) yield* allElements(node.shadowRoot);
          }
        }
      }

      function matchRole(wantedRole, wantedName) {
        const wanted = wantedRole.toLowerCase();
        const exact = [];
        const partial = [];
        const query = wantedName == null ? null : clean(wantedName).toLowerCase();
        for (const el of allElements(document.body || document.documentElement)) {
          if (role(el) !== wanted || hidden(el)) continue;
          if (query == null) { exact.push(el); continue; }
          const label = name(el).toLowerCase();
          if (label === query) exact.push(el);
          else if (label.includes(query)) partial.push(el);
        }
        return { exact, partial };
      }

      function byRole(wantedRole, wantedName) {
        const found = matchRole(wantedRole, wantedName);
        return found.exact.concat(found.partial);
      }

      // Nothing has that name: what does the page have? Saves guessing the label again.
      function roleHint(wantedRole, wantedName) {
        const all = byRole(wantedRole, null);
        const what = wantedName ? wantedRole + ' named “' + wantedName + '”' : wantedRole;
        if (!all.length) return 'No ' + what + ' on the page, and no element with role ' + wantedRole + ' at all.';
        const list = all.slice(0, 15).map((el) => '"' + clean(name(el), 60) + '" [' + refFor(el) + ']').join(', ');
        return 'No ' + what + '. Elements with role ' + wantedRole + ' on the page: ' + list + (all.length > 15 ? ', … (' + all.length + ' in all)' : '') + '.';
      }

      function resolve(target) {
        if (target.ref) {
          let el = refs.get(target.ref);
          if (!el || !el.isConnected) el = document.querySelector('[data-nems-ref="' + target.ref + '"]');
          if (!el) throw new Error('there is no element ' + target.ref + ' on the page now. Take a new snapshot.');
          return el;
        }
        if (target.selector) {
          let el;
          try { el = document.querySelector(target.selector); } catch (e) { throw new Error('“' + target.selector + '” isn\'t a valid CSS selector.'); }
          if (!el) throw new Error('nothing matches “' + target.selector + '”.');
          return el;
        }
        if (target.role) {
          const found = byRole(target.role, target.name);
          if (!found.length) throw new Error(roleHint(target.role, target.name));
          return found[0];
        }
        throw new Error('no element given.');
      }

      function describe(el) {
        const r = role(el) || el.tagName.toLowerCase();
        const label = name(el);
        return r + (label ? ' "' + label + '"' : '') + ' [' + refFor(el) + ']';
      }

      function highlight(el, color) {
        const rect = el.getBoundingClientRect();
        const box = document.createElement('div');
        box.id = '__nems_highlight';
        box.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;border-radius:6px;' +
          'border:2px solid ' + color + ';background:' + color + '22;box-shadow:0 0 0 4px ' + color + '33;' +
          'transition:opacity .5s ease-out;left:' + (rect.left - 3) + 'px;top:' + (rect.top - 3) + 'px;' +
          'width:' + (rect.width + 6) + 'px;height:' + (rect.height + 6) + 'px;';
        document.documentElement.appendChild(box);
        setTimeout(() => { box.style.opacity = '0'; }, 450);
        setTimeout(() => box.remove(), 1000);
      }

      function reveal(el) {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      }

      // Clicks `at` (what's under the pointer) or the nearest element above it that can be
      // clicked, up to `el`: an <svg> or <path> inside a button has no click(). Failing
      // that, a click event, which every element takes.
      function activate(at, el, base) {
        let node = at;
        while (node && typeof node.click !== 'function') node = node === el ? null : node.parentElement;
        if (node) node.click();
        else (at || el).dispatchEvent(new MouseEvent('click', base || { bubbles: true, cancelable: true, composed: true, view: window }));
      }

      function click(target) {
        clearHover();
        const el = resolve(target);
        reveal(el);
        if (el.disabled) throw new Error(describe(el) + ' is disabled.');
        highlight(el, '#4f8cff');
        const rect = el.getBoundingClientRect();
        const x = rect.left + rect.width / 2;
        const y = rect.top + rect.height / 2;
        const hit = document.elementFromPoint(x, y);
        const at = hit && (el === hit || el.contains(hit)) ? hit : el;
        const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view: window };
        const pointer = Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, base);
        at.dispatchEvent(new PointerEvent('pointerover', pointer));
        at.dispatchEvent(new MouseEvent('mouseover', base));
        at.dispatchEvent(new PointerEvent('pointerdown', Object.assign({ buttons: 1 }, pointer)));
        at.dispatchEvent(new MouseEvent('mousedown', Object.assign({ buttons: 1 }, base)));
        if (typeof el.focus === 'function') el.focus({ preventScroll: true });
        at.dispatchEvent(new PointerEvent('pointerup', pointer));
        at.dispatchEvent(new MouseEvent('mouseup', base));
        activate(at, el, base);
        let note = 'Clicked ' + describe(el) + '.';
        if (hit && at === el && !el.contains(hit)) {
          note += ' Note: it was covered by ' + (role(hit) || hit.tagName.toLowerCase()) + ' "' + clean(name(hit), 40) + '".';
        }
        return note;
      }

      const valueSetter = (el) => {
        const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype
          : el.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
        return Object.getOwnPropertyDescriptor(proto, 'value').set;
      };

      function setValue(el, value) {
        valueSetter(el).call(el, value);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: value }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }

      function type(target, text) {
        const el = resolve(target);
        reveal(el);
        if (el.disabled || el.readOnly) throw new Error(describe(el) + ' can\'t be edited.');
        highlight(el, '#4f8cff');
        el.focus({ preventScroll: true });
        if (el.tagName === 'SELECT') {
          const option = Array.from(el.options).find((o) => o.value === text || o.text.trim() === text)
            || Array.from(el.options).find((o) => o.text.toLowerCase().includes(text.toLowerCase()));
          if (!option) throw new Error('no option “' + text + '” in ' + describe(el) + '.');
          setValue(el, option.value);
          return 'Selected “' + option.text.trim() + '” in ' + describe(el) + '.';
        }
        if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          if (type === 'checkbox' || type === 'radio') throw new Error(describe(el) + ' is a ' + type + '; click it instead.');
          el.dispatchEvent(new KeyboardEvent('keydown', { key: text.slice(-1) || 'Unidentified', bubbles: true }));
          setValue(el, text);
          el.dispatchEvent(new KeyboardEvent('keyup', { key: text.slice(-1) || 'Unidentified', bubbles: true }));
          return 'Typed into ' + describe(el) + '.';
        }
        if (el.isContentEditable) {
          const selection = getSelection();
          const range = document.createRange();
          range.selectNodeContents(el);
          selection.removeAllRanges();
          selection.addRange(range);
          if (!document.execCommand('insertText', false, text)) el.textContent = text;
          return 'Typed into ' + describe(el) + '.';
        }
        throw new Error(describe(el) + ' isn\'t a text field.');
      }

      const CODES = { Enter: 'Enter', Tab: 'Tab', Escape: 'Escape', Backspace: 'Backspace', Delete: 'Delete', ' ': 'Space',
        ArrowDown: 'ArrowDown', ArrowUp: 'ArrowUp', ArrowLeft: 'ArrowLeft', ArrowRight: 'ArrowRight', Home: 'Home', End: 'End',
        PageDown: 'PageDown', PageUp: 'PageUp' };
      const ALIASES = { enter: 'Enter', return: 'Enter', tab: 'Tab', esc: 'Escape', escape: 'Escape', backspace: 'Backspace',
        delete: 'Delete', space: ' ', down: 'ArrowDown', up: 'ArrowUp', left: 'ArrowLeft', right: 'ArrowRight',
        arrowdown: 'ArrowDown', arrowup: 'ArrowUp', arrowleft: 'ArrowLeft', arrowright: 'ArrowRight', home: 'Home', end: 'End',
        pagedown: 'PageDown', pageup: 'PageUp' };

      function focusable() {
        return Array.from(allElements(document.body)).filter((el) => {
          if (el.disabled || hidden(el)) return false;
          const tabindex = el.getAttribute('tabindex');
          if (tabindex !== null) return Number(tabindex) >= 0;
          return el.matches('a[href], button, input:not([type=hidden]), select, textarea, summary, [contenteditable=""], [contenteditable=true]');
        });
      }

      function press(combo, target) {
        const parts = combo.split('+');
        let key = parts.pop();
        if (key === '' && combo.endsWith('+')) key = '+';
        key = ALIASES[key.toLowerCase()] || key;
        const mods = new Set(parts.map((p) => p.toLowerCase()));
        let el = target ? resolve(target) : (document.activeElement || document.body);
        if (target) { reveal(el); el.focus({ preventScroll: true }); }
        if (el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        const code = CODES[key] || (key.length === 1 ? (/[a-z]/i.test(key) ? 'Key' + key.toUpperCase() : /[0-9]/.test(key) ? 'Digit' + key : '') : key);
        const init = { key, code, bubbles: true, cancelable: true, composed: true,
          shiftKey: mods.has('shift'), ctrlKey: mods.has('control') || mods.has('ctrl'), altKey: mods.has('alt') || mods.has('option'),
          metaKey: mods.has('meta') || mods.has('cmd') || mods.has('command') };
        const down = el.dispatchEvent(new KeyboardEvent('keydown', init));
        let effect = '';
        if (down) {
          const isText = (el.tagName === 'INPUT' && !['checkbox', 'radio', 'button', 'submit', 'reset'].includes(el.type)) || el.tagName === 'TEXTAREA';
          if (key.length === 1 && !init.ctrlKey && !init.metaKey) {
            el.dispatchEvent(new KeyboardEvent('keypress', init));
            if (isText) setValue(el, el.value + key);
            else if (el.isContentEditable) document.execCommand('insertText', false, key);
            else if (key === ' ' && (el.tagName === 'BUTTON' || ['checkbox', 'radio'].includes(el.type) || role(el) === 'button')) activate(el, el);
          } else if (key === 'Enter') {
            el.dispatchEvent(new KeyboardEvent('keypress', init));
            // A one-line search box made of a textarea (Google's, and many like it) submits
            // its form, as its own script would on a real key; other textareas get a line.
            const searchBox = el.tagName === 'TEXTAREA' && el.form && !init.shiftKey
              && (role(el) === 'combobox' || el.getAttribute('aria-autocomplete') || Number(el.getAttribute('rows') || 2) <= 1);
            if (searchBox) {
              const submit = el.form.querySelector('button:not([type=button]):not([type=reset]), input[type=submit], input[type=image]');
              if (el.form.requestSubmit) el.form.requestSubmit(submit || undefined); else el.form.submit();
              effect = ' (submitted the form)';
            }
            else if (el.tagName === 'TEXTAREA') setValue(el, el.value + '\n');
            else if (el.isContentEditable) document.execCommand('insertParagraph');
            else if (el.tagName === 'A' || el.tagName === 'BUTTON' || role(el) === 'button' || role(el) === 'link') { activate(el, el); effect = ' (activated it)'; }
            else if (el.form) {
              const submit = el.form.querySelector('button:not([type=button]):not([type=reset]), input[type=submit], input[type=image]');
              if (el.form.requestSubmit) el.form.requestSubmit(submit || undefined); else el.form.submit();
              effect = ' (submitted the form)';
            }
          } else if (key === 'Backspace' && isText) {
            setValue(el, el.value.slice(0, -1));
          } else if (key === 'Tab') {
            const list = focusable();
            const index = list.indexOf(el);
            const next = list[(index + (init.shiftKey ? -1 : 1) + list.length) % list.length];
            if (next) { next.focus(); effect = ' (focus moved to ' + describe(next) + ')'; }
          } else if ((key === 'ArrowDown' || key === 'ArrowUp') && el.tagName === 'SELECT') {
            const index = Math.max(0, Math.min(el.options.length - 1, el.selectedIndex + (key === 'ArrowDown' ? 1 : -1)));
            setValue(el, el.options[index].value);
          } else if (['ArrowDown', 'ArrowUp', 'PageDown', 'PageUp', 'Home', 'End'].includes(key) && !isText) {
            const step = key === 'ArrowDown' ? 60 : key === 'ArrowUp' ? -60 : key === 'PageDown' ? innerHeight * 0.85 : key === 'PageUp' ? -innerHeight * 0.85 : 0;
            if (key === 'Home') scrollTo(0, 0); else if (key === 'End') scrollTo(0, document.body.scrollHeight); else scrollBy(0, step);
          }
        }
        el.dispatchEvent(new KeyboardEvent('keyup', init));
        return 'Pressed ' + combo + ' on ' + (el === document.body ? 'the page' : describe(el)) + effect + '.';
      }

      function find(wantedRole, wantedName) {
        const matched = matchRole(wantedRole, wantedName);
        const found = matched.exact.concat(matched.partial).slice(0, 50);
        if (!found.length) return roleHint(wantedRole, wantedName);
        const lines = found.map((el) => {
          const r = role(el);
          const label = name(el);
          return r + (label ? ' "' + label + '"' : '') + ' [' + refFor(el) + ']' + details(el, r);
        });
        if (wantedName && !matched.exact.length) lines.unshift('No exact match for “' + wantedName + '”; these contain it:');
        return lines.join('\n');
      }

      // Hover. Synthetic events can't set the browser's own :hover state, so the
      // element and its ancestors are marked, and every readable :hover rule also
      // matches the mark, like a devtools "force :hover". Undone at the next hover or click.
      const HOVER = 'data-nems-hover';
      let hoverRules = [];
      function clearHover() {
        for (const [rule, original] of hoverRules) { try { rule.selectorText = original; } catch (e) {} }
        hoverRules = [];
        for (const el of Array.from(document.querySelectorAll('[' + HOVER + ']'))) el.removeAttribute(HOVER);
      }

      function forceHoverRules() {
        let unreadable = 0;
        const visit = (rules) => {
          for (const rule of Array.from(rules)) {
            const selector = rule.selectorText;
            if (typeof selector === 'string' && selector.includes(':hover') && !selector.includes(HOVER)) {
              const extra = selector.split(',').filter((part) => part.includes(':hover'))
                .map((part) => part.replace(/:hover/g, '[' + HOVER + ']'));
              try {
                rule.selectorText = selector + ', ' + extra.join(', ');
                if (rule.selectorText !== selector) hoverRules.push([rule, selector]);
              } catch (e) {}
            }
            let inner = null;
            try { inner = rule.cssRules; } catch (e) {}
            if (inner && inner.length) visit(inner);
          }
        };
        for (const sheet of Array.from(document.styleSheets)) {
          let rules;
          try { rules = sheet.cssRules; } catch (e) { unreadable++; continue; }
          if (rules) visit(rules);
        }
        return unreadable;
      }

      function hover(target) {
        clearHover();
        const el = resolve(target);
        reveal(el);
        const rect = el.getBoundingClientRect();
        const x = rect.left + rect.width / 2;
        const y = rect.top + rect.height / 2;
        const hit = document.elementFromPoint(x, y);
        const at = hit && (el === hit || el.contains(hit)) ? hit : el;
        const chain = [];
        for (let node = at; node && node.nodeType === Node.ELEMENT_NODE; node = node.parentElement || (node.getRootNode() && node.getRootNode().host)) chain.push(node);
        for (const node of chain) node.setAttribute(HOVER, '');
        const unreadable = forceHoverRules();
        const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window };
        const pointer = Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, base);
        at.dispatchEvent(new PointerEvent('pointerover', pointer));
        at.dispatchEvent(new MouseEvent('mouseover', base));
        // Enter events don't bubble: each element the pointer entered gets one, outermost first.
        for (const node of chain.slice().reverse()) {
          node.dispatchEvent(new PointerEvent('pointerenter', Object.assign({}, pointer, { bubbles: false })));
          node.dispatchEvent(new MouseEvent('mouseenter', Object.assign({}, base, { bubbles: false })));
        }
        at.dispatchEvent(new PointerEvent('pointermove', pointer));
        at.dispatchEvent(new MouseEvent('mousemove', base));
        let note = 'Hovering over ' + describe(el) + '.';
        if (hit && at === el && !el.contains(hit)) note += ' Note: it is covered by ' + (role(hit) || hit.tagName.toLowerCase()) + '.';
        if (unreadable) note += ' Hover styles in ' + unreadable + ' stylesheet' + (unreadable === 1 ? '' : 's') + ' from other sites can\'t be shown.';
        return note;
      }

      // Where an element is, scrolled into view, for a screenshot of just it.
      function elementRect(target) {
        const el = resolve(target);
        reveal(el);
        const r = el.getBoundingClientRect();
        return JSON.stringify({ x: r.left, y: r.top, width: r.width, height: r.height, scrollX: scrollX, scrollY: scrollY,
          viewWidth: innerWidth, viewHeight: innerHeight, what: describe(el) });
      }

      function viewport() {
        return JSON.stringify({ width: innerWidth, height: innerHeight, scale: devicePixelRatio });
      }

      function hasText(text) {
        return !!document.body && document.body.innerText.includes(text);
      }

      function hasSelector(selector) {
        let el;
        try { el = document.querySelector(selector); } catch (e) { throw new Error('“' + selector + '” isn\'t a valid CSS selector.'); }
        return !!el && !hidden(el);
      }

      function readLocalStorage() {
        const items = [];
        for (let i = 0; i < localStorage.length; i++) {
          const key = localStorage.key(i);
          items.push({ name: key, value: localStorage.getItem(key) });
        }
        return JSON.stringify({ origin: location.origin, localStorage: items });
      }

      function writeLocalStorage(items) {
        for (const [key, value] of Object.entries(items)) localStorage.setItem(key, value);
        return Object.keys(items).length;
      }

      // From the phone: it sees the page as a picture, so it acts at points.
      function isTextField(el) {
        if (!el) return false;
        if (el.isContentEditable) return true;
        if (el.tagName === 'TEXTAREA') return !el.readOnly && !el.disabled;
        if (el.tagName !== 'INPUT') return false;
        const type = (el.getAttribute('type') || 'text').toLowerCase();
        return !el.readOnly && !el.disabled && !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'range', 'color', 'hidden'].includes(type);
      }

      function deepActive() {
        let el = document.activeElement;
        while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        return el;
      }

      function deepPoint(x, y) {
        let el = document.elementFromPoint(x, y);
        while (el && el.shadowRoot) {
          const inner = el.shadowRoot.elementFromPoint(x, y);
          if (!inner || inner === el) break;
          el = inner;
        }
        return el;
      }

      function isEditing() { return isTextField(deepActive()); }

      function tapAt(fx, fy) {
        const x = fx * innerWidth, y = fy * innerHeight;
        const at = deepPoint(x, y);
        if (!at) return false;
        const dot = document.createElement('div');
        dot.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;width:28px;height:28px;border-radius:50%;' +
          'background:#4f8cff44;border:2px solid #4f8cff;transition:opacity .4s ease-out,transform .4s ease-out;' +
          'left:' + (x - 16) + 'px;top:' + (y - 16) + 'px;';
        document.documentElement.appendChild(dot);
        setTimeout(() => { dot.style.opacity = '0'; dot.style.transform = 'scale(1.6)'; }, 200);
        setTimeout(() => dot.remove(), 700);
        const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view: window };
        const pointer = Object.assign({ pointerId: 1, pointerType: 'touch', isPrimary: true }, base);
        at.dispatchEvent(new PointerEvent('pointerdown', Object.assign({ buttons: 1 }, pointer)));
        at.dispatchEvent(new MouseEvent('mousedown', Object.assign({ buttons: 1 }, base)));
        const focus = at.closest('input, textarea, select, button, a[href], [tabindex], [contenteditable=""], [contenteditable=true]');
        if (focus && typeof focus.focus === 'function') focus.focus({ preventScroll: true });
        else if (document.activeElement && document.activeElement !== document.body) document.activeElement.blur();
        at.dispatchEvent(new PointerEvent('pointerup', pointer));
        at.dispatchEvent(new MouseEvent('mouseup', base));
        activate(at, at, base);
        return isEditing();
      }

      // Scrolls whatever scrolls under the point, nearest first; then the page; then,
      // under a fixed header or overlay, the biggest scroller in view; last, a wheel
      // event for pages that scroll themselves. Returns whether something moved.
      function scrollAt(fx, fy, dx, dy) {
        const x = fx * innerWidth, y = fy * innerHeight;
        function canScroll(el) {
          if (!el || el.nodeType !== 1) return false;
          const style = getComputedStyle(el);
          return (dy !== 0 && /(auto|scroll|overlay)/.test(style.overflowY) && el.scrollHeight > el.clientHeight) ||
            (dx !== 0 && /(auto|scroll|overlay)/.test(style.overflowX) && el.scrollWidth > el.clientWidth);
        }
        function tryScroll(el) {
          const left = el.scrollLeft, top = el.scrollTop;
          el.scrollBy({ left: dx, top: dy, behavior: 'instant' });
          return el.scrollLeft !== left || el.scrollTop !== top;
        }
        let el = deepPoint(x, y);
        while (el && el !== document.body && el !== document.documentElement) {
          if (canScroll(el) && tryScroll(el)) return true;
          el = el.parentElement || (el.getRootNode() && el.getRootNode().host);
        }
        const left = scrollX, top = scrollY;
        scrollBy({ left: dx, top: dy, behavior: 'instant' });
        if (scrollX !== left || scrollY !== top) return true;
        for (const root of [document.scrollingElement, document.body, document.documentElement]) {
          if (root && tryScroll(root)) return true;
        }
        let best = null, bestArea = 0;
        for (const candidate of document.querySelectorAll('*')) {
          const r = candidate.getBoundingClientRect();
          const area = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0)) *
            Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
          if (area > bestArea && canScroll(candidate)) { best = candidate; bestArea = area; }
        }
        if (best && tryScroll(best)) return true;
        const target = deepPoint(x, y) || document.body;
        target.dispatchEvent(new WheelEvent('wheel', {
          deltaX: dx, deltaY: dy, deltaMode: 0, clientX: x, clientY: y,
          bubbles: true, cancelable: true, composed: true,
        }));
        return false;
      }

      function insertText(text) {
        const el = deepActive();
        if (!isTextField(el)) throw new Error('Tap a text field in the page first.');
        if (el.isContentEditable) {
          if (!document.execCommand('insertText', false, text)) el.textContent += text;
          return true;
        }
        const start = el.selectionStart ?? el.value.length, end = el.selectionEnd ?? el.value.length;
        el.dispatchEvent(new KeyboardEvent('keydown', { key: text.slice(-1) || 'Unidentified', bubbles: true }));
        try {
          el.setRangeText(text, start, end, 'end');
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
        } catch (e) {
          // Inputs like type=email have no selection.
          setValue(el, el.value + text);
        }
        el.dispatchEvent(new KeyboardEvent('keyup', { key: text.slice(-1) || 'Unidentified', bubbles: true }));
        return true;
      }

      window.__nemsAuto = { snapshot, click, type, press, find, hover, clearHover, elementRect, viewport, hasText, hasSelector, readLocalStorage, writeLocalStorage, isEditing, tapAt, scrollAt, insertText };
      return window.__nemsAuto;
    })();
    """#
}
