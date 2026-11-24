---
name: nems-core
description: Work with other agents in Nems with the `nems` command - start a helper agent (claude, codex, gemini...) on a task in a pane next to yours, check its status, read its screen, send it a message, wait for its report, and report back as a helper. Use it to split work into parallel tasks. Only works inside Nems (NEMS_PANE_ID is set).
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

## Good habits

- Give helpers self-contained tasks with clear done criteria; they don't see your context.
- Don't start more helpers than the work needs; each one is a visible pane.
- Use `nems wait` only when you have nothing else to do; reports arrive on their own.
- Use `-` as the text to read a long task or message from standard input.