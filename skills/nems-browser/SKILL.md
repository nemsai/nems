---
name: nems-browser
description: Drive the browser pane of your Nems tab with the `nems browser` command - open a URL (like a local dev server), read the page as text with element refs, click, type, press keys, wait for text, read console errors, and take screenshots. Use it to check that web work actually renders and behaves, instead of asking the user to look. Only works inside Nems (NEMS_PANE_ID is set).
---

# Nems browser

When you run inside Nems (the `NEMS_PANE_ID` environment variable is set), your tab can
have a browser pane: a real WebKit page the user sees next to your terminal. Drive it
with `nems browser <command>`. Cookies and logins are separate per Nems workspace.

## The loop

1. `nems browser open http://localhost:3000` - loads the page (opens the browser pane
   beside you if there is none) and waits for it to load.
2. `nems browser snapshot` - the page as text. Every interactive element gets a ref:
   `button "Continue" [e7]`, `textbox "Email" [e3] value="..."`, `link "Docs" [e9] → /docs`.
3. Act with refs: `nems browser click e7`, `nems browser type e3 "me@example.com"`,
   `nems browser press Enter`.
4. Add `--snapshot-after` to open, click, type or press to get the new page in the
   same call. Refs change when the page changes: use the latest snapshot.

## Commands

| Command | What it does |
| --- | --- |
| `open <url>` | Load a URL (`localhost:5173` works). |
| `snapshot` | Readable page text with refs e1, e2... |
| `click <target>` | Click (the user sees a highlight). |
| `type <target> "<text>"` | Replace an input's text (or pick a `<select>` option). |
| `press <key> [--on <target>]` | Enter, Tab, Escape, ArrowDown, Backspace, a, Shift+Tab... |
| `find role <role> [--name "<name>"]` | Elements by ARIA role and accessible name, with refs. |
| `wait-for "<text>"` | Wait until the page shows the text. |
| `wait --selector "<css>"` | Wait until an element matches and is visible. |
| `screenshot [<file.png>]` | Save a PNG and print its path; read the file to look at it. |
| `console [--all]` | Recent console errors and warnings (`--all` for every message). |
| `eval "<js>"` | Run JavaScript in the page; the user must approve it in Nems. |
| `state save <file>` / `state load <file>` | Cookies and localStorage, as JSON. |
| `back`, `forward`, `reload`, `url` | Navigation, and the current address and title. |

A `<target>` is a ref (`e12`), a CSS selector (`"#checkout"`, `"form button"`), or
`--role button --name "Continue"`.

Options: `--timeout-ms <n>` for waits and page loads (default 30000), `--pane <handle>`
for a browser pane other than the one in your tab.

## Good habits

- Prefer refs from a fresh snapshot over guessing selectors.
- After a change to the app, `reload` and check `console` for errors before saying it works.
- Use `screenshot` when layout or visuals matter; the snapshot only has text.
- Avoid `eval` unless nothing else works: it interrupts the user for approval.
- If the user clicks into the page they take control, and your next command waits until
  they hand it back. Don't fight it; tell them what you were about to do.
- The same tools are available over MCP: `nems mcp` (browser_open, browser_snapshot,
  browser_click, ...).