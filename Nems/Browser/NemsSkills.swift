import Foundation
import NemsProtocol

/// The agent skills Nems installs (spec 6.2): how to use the `nems` tool. The same files
/// are in the repository's `skills/` folder, for `npx skills add nemsai/nems`.
enum NemsSkills {
    struct Skill: Identifiable {
        let id: String
        let summary: String
        let content: String
    }

    /// Agents whose skills folder Nems can install into.
    enum Agent: String, CaseIterable, Identifiable {
        case claudeCode
        case codex

        var id: String { rawValue }

        var name: String {
            switch self {
            case .claudeCode: "Claude Code"
            case .codex: "Codex"
            }
        }

        var skillsFolder: URL {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return switch self {
            case .claudeCode: home.appending(path: ".claude/skills", directoryHint: .isDirectory)
            case .codex: home.appending(path: ".codex/skills", directoryHint: .isDirectory)
            }
        }
    }

    static let all = [browser, simulator, core]

    static func file(of skill: Skill, for agent: Agent) -> URL {
        agent.skillsFolder.appending(path: skill.id, directoryHint: .isDirectory).appending(path: "SKILL.md")
    }

    enum InstallState { case missing, outdated, installed }

    static func state(of skill: Skill, for agent: Agent) -> InstallState {
        guard let text = try? String(contentsOf: file(of: skill, for: agent), encoding: .utf8) else { return .missing }
        return text == skill.content ? .installed : .outdated
    }

    static func install(_ skill: Skill, for agent: Agent) throws {
        let url = file(of: skill, for: agent)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(skill.content.utf8).write(to: url, options: .atomic)
    }

    static func remove(_ skill: Skill, for agent: Agent) throws {
        try FileManager.default.removeItem(at: file(of: skill, for: agent).deletingLastPathComponent())
    }

    static let browser = Skill(id: "nems-browser", summary: "Open, read and use web pages in a Nems browser pane: check a dev server, click through a flow, read console errors, take screenshots.", content: #"""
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
    | `find role <role> [--name "<name>"]` | Elements by ARIA role and accessible name, with refs; with no match, lists the names there are. |
    | `hover <target>` | Hover styles and hover scripts (tooltips, menus); undone at the next hover or click. |
    | `wait-for "<text>"` | Wait until the page shows the text. |
    | `wait --selector "<css>"` | Wait until an element matches and is visible. |
    | `screenshot [<file.png>] [<target>] [--full-page] [--width <px>]` | Save a PNG and print its path; read the file to look at it. A target captures one element; `--full-page` the whole page; `--width 768` lays it out that wide for the shot. |
    | `console [--all] [--history]` | Errors and warnings since the page last loaded (`--all` every message, `--history` earlier loads too). |
    | `viewport <w>x<h>` / `phone` / `tablet` / `desktop` / `reset` | Lay the page out at that size (CSS pixels) until reset, to check responsive layouts. |
    | `emulate --color-scheme dark\|light\|auto` / `--reduced-motion reduce\|no-preference\|auto` / `reset` | Check both themes and reduced motion without clicking toggles or eval. |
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
    - Use `screenshot` when layout or visuals matter; the snapshot only has text. Check
      responsive layouts with `viewport phone` / `tablet` (or `screenshot --width 768`),
      and `viewport reset` when done; the user sees a badge while it is set.
    - `console` only shows the current page load, so after a fix `reload` then `console`
      tells you whether the error is really gone.
    - Avoid `eval` unless nothing else works: it interrupts the user for approval.
    - If the user clicks into the page they take control, and your next command waits until
      they hand it back. Don't fight it; tell them what you were about to do.
    - The same tools are available over MCP: `nems mcp` (browser_open, browser_snapshot,
      browser_click, ...).
    """#)

    static let core = Skill(id: "nems-core", summary: "Start helper agents in panes next to yours, send them messages, read their screens and get their reports; read and update Nems tasks.", content: #"""
    ---
    name: nems-core
    description: Work with other agents in Nems with the `nems` command - start a helper agent (claude, codex, gemini...) on a task in a pane next to yours, check its status, read its screen, send it a message, wait for its report, and report back as a helper. Use it to split work into parallel tasks, and to read and update the user's Nems tasks (NEMS-19) as you work on them. Only works inside Nems (NEMS_PANE_ID is set).
    ---

    # Nems agents

    Inside Nems (`NEMS_PANE_ID` is set) every pane is a terminal the user can see. The `nems`
    command lets you start and coordinate other agents there.

    ## Start a helper

        nems run claude "Write tests for src/billing/invoice.ts and make them pass"

    The helper opens in a pane next to yours without taking focus (`--fg` to focus it,
    `--in <folder>` for another folder). It prints a handle like `a3f9c1`. When the helper
    finishes, its report is typed into your input automatically.

    ## Follow it

    | Command | What it does |
    | --- | --- |
    | `nems status [<handle>] [--json]` | State of one pane, or of all your helpers. |
    | `nems read <handle> [--lines <n>]` | The last lines on its screen. |
    | `nems send <handle> "<message>"` | Type a message into it and submit it. |
    | `nems wait <handle> [--timeout <s>]` | Block until it finishes; prints its report. |
    | `nems list [--json]` | Every agent in Nems, with handles. |

    States: `working`, `needs-you` (waiting on the user), `done`, `idle`, `error`, `shell`.

    ## As a helper

    If another agent started you, finish with one short report:

        nems report "Added 14 tests in tests/invoice.test.ts; all pass. Found a rounding bug in totals() and fixed it."

    ## Tasks

    Nems keeps projects of tasks (keys like `NEMS-19`) that the user sees in the Tasks panel
    and board. Agents in Nems panes have the `tasks_` tools of the `nems mcp` server
    (tasks_get, tasks_next, tasks_update, tasks_comment, tasks_create, tasks_link…).

    - When the user's request matches a task (they name a key, or "the next task"), read it
      with `tasks_get` (or `tasks_next` for a project) before you start.
    - Set it to `in_progress` with `tasks_update` when you start, and to `in_review` (or
      `done` when nothing needs checking) when you finish. The answer lists tasks that just
      became ready.
    - Leave a `tasks_comment` with a one-line summary of what you did.
    - Create follow-up tasks with `tasks_create` (with `blocked_by` when they wait on
      something) instead of writing TODOs in code.
    - Tasks can belong to an epic (a named group like a feature or a release; `tasks_get`
      shows it). File follow-ups into the same epic as the task you're on (`epic` on
      `tasks_create`). `tasks_epics` lists a project's epics with their progress;
      `tasks_get_epic` shows one with its tasks.
    - Without MCP, the same with the CLI: `nems task show NEMS-19`, `nems task next --project NEMS`,
      `nems task set NEMS-19 --status in_progress`, `nems task comment NEMS-19 "…"`,
      `nems task add --project NEMS "Title" --blocked-by NEMS-18 --epic "Onboarding"`,
      `nems task epics --project NEMS` (`nems task help`; `--json`).

    ## Good habits

    - Give helpers self-contained tasks with clear done criteria; they don't see your context.
    - Don't start more helpers than the work needs; each one is a visible pane.
    - Use `nems wait` only when you have nothing else to do; reports arrive on their own.
    - Use `-` as the text to read a long task or message from standard input.
    """#)

    static let simulator = Skill(id: "nems-simulator", summary: "Test iOS apps in a Nems simulator pane: open a simulator beside you, then tap, type and read its screen with Xcode's tools.", content: #"""
    ---
    name: nems-simulator
    description: Test iOS and iPadOS apps in the iOS Simulator pane of your Nems tab - put a simulator next to your terminal with `nems sim open`, get its UDID with `nems sim device`, then tap, type, swipe and read the screen's UI hierarchy with Xcode's MCP tools (xcrun mcpbridge, DeviceInteraction...). Use it to check that iOS work actually runs and behaves, instead of asking the user to look. Only works inside Nems (NEMS_PANE_ID is set).
    ---

    # Nems iOS Simulator

    When you run inside Nems (the `NEMS_PANE_ID` environment variable is set), your tab can
    have a simulator pane: a live iPhone or iPad screen the user sees next to your terminal.
    Nems shows it; you drive it with Xcode's own MCP tools (server `xcrun mcpbridge`; the
    user connects them in Nems › Settings › Agents › Xcode tools). Everything you do shows
    live in the pane, and the user can click and type in it too.

    ## The loop

    1. `nems sim open` - shows a simulator beside you (the newest iPhone; or name one:
       `nems sim open "iPad Air 11-inch (M4)"`), boots it, and prints its UDID.
    2. Start a session on that device with Xcode's tools:
       - Any app: `DeviceInteractionStartSession` with `deviceIdentifier` = the UDID.
       - The project open in Xcode: `DeviceInteractionStartWorkspaceSession`, then
         `DeviceInteractionInstallAndRun` (Xcode builds, installs and launches it). Make the
         simulator the run destination first (`XcodeListRunDestinations`,
         `XcodeSwitchRunDestination`).
    3. `DeviceInteractionSynthesize` with an `interactionCommand` (taps like `t 100 200`,
       typing, swipes, buttons). Each call returns a screenshot, the UI hierarchy and the
       app's logs: read the hierarchy and tap by its positions, never by guessing.
    4. `DeviceInteractionEndSession` when you're done: a live session is expensive and
       changes what the user sees.

    If a tool answers that this agent isn't approved to use Xcode's tools yet, call
    `XcodeOpenWorkspace` with the project you're working on: Xcode opens it and asks the
    user to approve you. Tell the user to look at Xcode, then try again.

    ## Commands

    | Command | What it does |
    | --- | --- |
    | `nems sim open [<device>]` | Show a simulator in your tab (a UDID or a name), booting it if needed. Switches the pane if it shows another one. |
    | `nems sim device` | The UDID and name of the simulator in your tab. |
    | `nems sim list` | Every installed simulator, with UDIDs and states. |

    Add `--json` for machine-readable output. Over MCP (`nems mcp`): `sim_open`,
    `sim_device`, `sim_list`.

    ## Without Xcode's project

    Build and run with the UDID from `nems sim device`:

        xcodebuild -scheme MyApp -destination id=<udid> -derivedDataPath build build
        xcrun simctl install <udid> build/Build/Products/Debug-iphonesimulator/MyApp.app
        xcrun simctl launch <udid> com.example.MyApp

    ## Good habits

    - Use the simulator in your tab (`nems sim device`), not a device you pick yourself: it's
      the one the user is watching.
    - Read the latest hierarchy before each tap; positions change when the screen changes.
    - Check both appearances when it matters: `xcrun simctl ui <udid> appearance dark|light`.
    - Check landscape when it matters: `xcrun devicectl device orientation set --device <udid> landscapeLeft`
      (or `portrait`, `landscapeRight`, `portraitUpsideDown`). The pane turns with the device.
    - Closing the pane leaves the simulator running; shutting it down is the user's call.
    """#)
}
