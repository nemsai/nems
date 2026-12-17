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