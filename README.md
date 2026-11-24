# Nems

A Mac workspace for coding agents. Run Claude Code, Codex, Gemini and other agents side
by side in terminal panes, see at a glance which one is working, which needs you and
which is done, and give them a browser and an iOS Simulator to check their own work.

## Features

- **Workspaces, tabs and panes.** Each workspace is a project folder; split tabs into
  terminals (powered by Ghostty), browser panes and simulator panes.
- **Agent status.** Nems recognizes the agents running in a pane and reads their screen
  to tell whether they're working, waiting on you, or finished, and notifies you.
- **Browser pane.** A real WebKit browser next to the agent, which agents drive with
  `nems browser` (open, read, click, type, screenshot, console errors).
- **iOS Simulator pane.** An iPhone or iPad simulator inside Nems that you can use with the
  mouse and keyboard, and agents drive through Xcode's own tools.
- **Code review.** See what changed in a pane's repository, including images, and commit
  from Nems.
- **Agents working together.** `nems run`, `status`, `read`, `send` and `wait` let one
  agent start helpers in panes next to it and collect their reports. The same commands
  are offered as MCP tools (`nems mcp`) and as skills for Claude Code and Codex.
- **Sandboxing.** Run an agent's pane in a sandbox that keeps it to its project.
- **iPhone and iPad.** Pair the Nems app for iPhone and iPad to follow and answer your
  agents on the same network. Nems Pro adds access from anywhere.

## Requirements

- macOS 26 or later
- Xcode 26 or later, to build. The simulator pane uses the Xcode installed on the Mac.

## Building

```sh
git clone https://github.com/nemsai/nems.git
cd nems
open Nems.xcodeproj
```

Then build and run the **Nems** scheme. No account or setup is needed: a build without
private settings is signed to run locally, with no analytics and no automatic updates,
and phones connect on the same network only.

To sign with your own Apple team or turn on updates and analytics, copy
`Config/Secrets.example.xcconfig` to `Config/Secrets.xcconfig` (it's gitignored) and fill
in the values you need. `scripts/release.sh` builds, signs and notarizes a release; it
reads `Config/release.env` (see `Config/release.env.example`).

The shared package with the server, the `nems` command, the protocol and agent detection
is in `Packages/NemsKit`. Its tests run with:

```sh
cd Packages/NemsKit && swift test
```

## Agent skills

The `skills/` folder teaches agents the `nems` command. Install them with:

```sh
npx skills add nemsai/nems
```

## Third-party code

Nems includes code from herdr and BoringSSL; see [NOTICE.md](NOTICE.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Contributions need a one-time
[Contributor License Agreement](CLA.md), signed by a comment on your first pull request.

## License

Copyright © 2026 Ahmed Mohamed Abdelrahman Swilam.

Nems is free software, licensed under the GNU General Public License v3.0 or later
(GPL-3.0-or-later); see [LICENSE](LICENSE). Bundled third-party code keeps its own
license, listed in [NOTICE.md](NOTICE.md).

The Nems name and icon are not covered by the license: please use a different name and
icon for builds you distribute.
