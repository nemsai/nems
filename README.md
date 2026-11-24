<p align="center">
  <img src=".github/readme/icon.png" width="128" height="128" alt="Nems app icon: a meerkat peeking over a terminal prompt">
</p>

<h1 align="center">Nems</h1>

<p align="center">
  <b>The Mac terminal for coding agents.</b><br>
  See which agent needs you, review what it changed, give it a browser and the iOS Simulator,<br>
  and answer it from your iPhone.
</p>

<p align="center">
  <a href="https://getnems.com/download"><b>Download</b></a>
  &nbsp;·&nbsp;
  <a href="https://getnems.com/docs"><b>Documentation</b></a>
  &nbsp;·&nbsp;
  <a href="https://getnems.com">Website</a>
</p>

<p align="center">
  <a href="https://getnems.com/download"><img src="https://img.shields.io/badge/macOS-26%2B-black?logo=apple&logoColor=white" alt="macOS 26 or later"></a>
  <a href="https://github.com/nemsai/nems/releases/latest"><img src="https://img.shields.io/github/v/release/nemsai/nems?label=release&color=D9692F" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="License: GPL-3.0-or-later"></a>
</p>

<p align="center">
  <img src=".github/readme/agents-at-work.webp" width="880" alt="Nems with three agents in the brewline workspace: Claude Code asks to approve an edit, while the site it is changing is open in a browser pane next to it">
</p>

Nems is a native macOS terminal, built on [libghostty](https://ghostty.org), for running Claude Code, Codex, Gemini CLI and other agents side by side. Run them as you always do: Nems recognizes them, tells you which one is working, which is done and which needs you, and gives them the tools to check their own work.

## Know which agent needs you

Every agent you run shows up in the sidebar as working, done or waiting for you, with a notification when one needs an answer. There's nothing to set up for the 24 agents Nems knows, and your own scripts can report their status with one line.

Amp · Antigravity · Claude Code · Cline · Codex · Cursor Agent · Devin · Droid · Gemini CLI · GitHub Copilot · Grok · Hermes · Kilo Code · Kimi Code · Kiro · Letta Code · Maki · MastraCode · Muse · OMP · OpenCode · Pi · Qoder · Qwen Code

[Supported agents →](https://getnems.com/docs/agents)

## A browser for your agents

A real WebKit browser opens in a pane next to the terminal, and the localhost chip opens your dev server in one click. Agents open pages, click, type, read the console and take screenshots with the `nems browser` command or MCP. Click into the page to take over; the agent waits until you hand it back. Something off? Draw on the page and send the picture to the agent.

<p align="center">
  <img src=".github/readme/browser-pane.webp" width="880" alt="Claude Code checked the new FAQ in the browser pane next to it, which shows a Driven by Claude Code badge">
</p>

Building for iPhone or iPad? Open the **iOS Simulator** in a pane instead. Agents build the app, run it and tap through it with Xcode's own tools, and you watch every tap live.

[The browser pane →](https://getnems.com/docs/browser) &nbsp;·&nbsp; [The iOS Simulator pane →](https://getnems.com/docs/simulator)

## Agents running agents

An agent can split work with `nems run`: helpers start in panes next to it, and their reports are typed back into its input when they finish. You see every helper, and can step into any of them.

<p align="center">
  <img src=".github/readme/helper-agents.webp" width="880" alt="Claude Code waiting for a Codex helper it started in a pane below it; the sidebar shows the helper under its parent">
</p>

[Agents running agents →](https://getnems.com/docs/helper-agents) &nbsp;·&nbsp; [Connect agents with MCP →](https://getnems.com/docs/mcp)

## Review what changed

The Code panel shows what changed in the repository, file by file, images included. Stage or revert a file, then commit and push without leaving Nems.

<p align="center">
  <img src=".github/readme/code-changes.webp" width="520" alt="The Code panel with four changed files and the diff of app.js, with Accept, Revert and a commit box">
</p>

[Code changes →](https://getnems.com/docs/code-changes)

## A sandbox you control

Turn on the sandbox for a pane, and what runs in it only reaches the folders and hosts you allow. When something is blocked, Nems tells you and lets you allow it with one click.

<p align="center">
  <img src=".github/readme/sandbox.webp" width="880" alt="A sandboxed pane where writing to Desktop and reading Documents are refused, npm is reachable and example.com is blocked, with a banner offering to allow it">
</p>

[The sandbox →](https://getnems.com/docs/sandbox)

## Your agents on your iPhone

Pair the Nems app for iPhone and iPad to see your agents, approve an edit, read a diff or type into the terminal from the couch. It's free on your own network, end-to-end encrypted, and Nems Pro adds every other network.

<p align="center">
  <img src=".github/readme/iphone-agents.webp" width="720" alt="Three iPhone screens: the Agents list with one agent that needs you, Claude Code asking to approve an edit with Yes and No buttons, and the full terminal with Esc, Tab and Ctrl keys">
</p>

[Connect your iPhone or iPad →](https://getnems.com/docs/iphone) &nbsp;·&nbsp; [Nems Pro →](https://getnems.com/docs/pro)

## And more

<table>
  <tr>
    <td width="50%" valign="top">
      <img src=".github/readme/search-history.webp" alt="The search window, with filters for commands, output and notes"><br>
      <b><a href="https://getnems.com/docs/search-and-history">Search everything</a></b><br>
      Find any command, output or note across every workspace with ⇧⌘F.
    </td>
    <td width="50%" valign="top">
      <img src=".github/readme/notes.webp" alt="The Notes panel next to a dev server, with a launch checklist and some ideas"><br>
      <b><a href="https://getnems.com/docs/notes">Notes</a></b><br>
      A note for every tab: your plan, a to-do list, and what to check once the agent is done.
    </td>
  </tr>
</table>

- **[Workspaces, tabs and panes](https://getnems.com/docs/tabs-and-panes)** for each project, with sessions that keep running in the background.
- **[Keep awake](https://getnems.com/docs/keep-awake-and-alerts)**, even with the lid closed, while agents work.
- **[Skills](https://getnems.com/docs/skills)** that teach Claude Code and Codex the `nems` command: `npx skills add nemsai/nems`.
- **[Themes](https://getnems.com/docs/themes)**, light and dark, and a full list of **[keyboard shortcuts](https://getnems.com/docs/shortcuts)**.

## Install

[Download Nems](https://getnems.com/download), open the DMG and drag Nems to Applications. It's signed and notarized, needs macOS 26 or later, and updates itself.

Read the [documentation](https://getnems.com/docs) to get started.

## Build from source

You need macOS 26 and Xcode 26 or later. The simulator pane uses the Xcode installed on the Mac.

```sh
git clone https://github.com/nemsai/nems.git
cd nems
open Nems.xcodeproj
```

Build and run the **Nems** scheme. No account or setup is needed: a build without private settings is signed to run locally, with no analytics and no automatic updates, and phones connect on the same network only.

To sign with your own Apple team or turn on updates and analytics, copy `Config/Secrets.example.xcconfig` to `Config/Secrets.xcconfig` (it's gitignored) and fill in the values you need. `scripts/release.sh` builds, signs and notarizes a release; it reads `Config/release.env` (see `Config/release.env.example`).

The server, the `nems` command, the protocol and agent detection live in the `Packages/NemsKit` package. Its tests run with:

```sh
cd Packages/NemsKit && swift test
```

## Contributing

Bug reports, ideas and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md); contributions need a one-time [Contributor License Agreement](CLA.md), signed by a comment on your first pull request.

## License

Copyright © 2026 Ahmed Mohamed Abdelrahman Swilam.

Nems is free software, licensed under the GNU General Public License v3.0 or later (GPL-3.0-or-later); see [LICENSE](LICENSE). Bundled third-party code, from herdr and BoringSSL, keeps its own license, listed in [NOTICE.md](NOTICE.md).

The Nems name and icon are not covered by the license: please use a different name and icon for builds you distribute.
