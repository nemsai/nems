import Foundation
import Testing
@testable import NemsAgents

@Suite struct ScreenDetectorTests {
    let detector = ScreenDetector.shared

    @Test func everyBundledManifestLoadsAndCompiles() {
        // herdr's regexes target Rust's engine; all of them must also compile with ICU.
        #expect(detector.skippedRules.isEmpty, "\(detector.skippedRules)")
        #expect(detector.supportedAgents.count == 22)
        for agent in ["claude", "codex", "copilot", "cursor", "opencode", "pi", "droid", "devin", "kimi", "kilo", "hermes", "qodercli", "qwen", "letta", "grok", "agy", "amp", "kiro", "maki", "gemini", "cline", "muse"] {
            #expect(detector.supportedAgents.contains(agent), "missing \(agent)")
        }
    }

    @Test func claudeQuestionFormIsBlocked() {
        // The multiple-choice form from Claude Code 2.1.317.
        let screen = """
        ❯ ask me to select between three random choices
        ────────────────────────────────────────────────
         ☐ Pick one

        Which of these three random options do you pick?

        ❯ 1. Purple octopus
             A curious eight-armed creature that collects shiny buttons.
          2. Midnight library
          3. Volcano pizza
          4. Type something.
        ────────────────────────────────────────────────
          5. Chat about this

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        let result = detector.detect(agent: "claude", screen: screen)
        #expect(result.state == .blocked)
        #expect(result.visibleBlocker)
    }

    @Test func claudeBashPermissionIsBlocked() {
        let screen = """
        ⏺ Bash(rm -rf .cache/auth)
        ────────────────────────────────────────────────
         Bash command

           rm -rf .cache/auth
           Clear stale cookie cache

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for rm commands in /Users/me/api-server
           3. No, and tell Claude what to do differently (esc)
        """
        #expect(detector.detect(agent: "claude", screen: screen).state == .blocked)
    }

    @Test func claudeWorkingFromStatusLine() {
        let screen = """
        ⏺ Reading src/auth/session.ts

        ✻ Razzmatazzing… (12s · ↓ 1.2k tokens · esc to interrupt)

        ────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────
          ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt
        """
        #expect(detector.detect(agent: "claude", screen: screen).state == .working)
    }

    @Test func claudeIdleAtPromptBox() {
        let screen = """
        ⏺ OK

        ────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────
          ? for shortcuts
        """
        let result = detector.detect(agent: "claude", screen: screen)
        #expect(result.state == .idle)
        #expect(result.visibleIdle)
    }

    @Test func terminalTitleSpinnerMeansWorking() {
        #expect(detector.detect(agent: "claude", screen: "", title: "⠂ Fix auth").state == .working)
        #expect(detector.detect(agent: "codex", screen: "", title: "⠋ codex").state == .working)
        #expect(detector.detect(agent: "codex", screen: "", title: "Action Required").state == .blocked)
    }

    @Test func unknownAgentsAreNotDetected() {
        #expect(detector.detect(agent: "vim", screen: "Do you want to proceed?").state == .unknown)
    }
}

@Suite struct PendingQuestionTests {
    // Screens below captured from Claude Code 2.1.325 asking with AskUserQuestion.

    @Test func openMenuIsWaitingNotFinished() {
        let screen = """

         ▐▛███▛█   Claude Code v2.1.325
        ▝▜██████▀  Haiku 5.5 · Claude Max
         ▝▝   ▝▝   /…/d5a88046-66d9-4162-996e-ac8d8e1f8720/scratchpad/run


        ❯ Use AskUserQuestion exactly once with two questions: (1) 'Pick a fruit' header 'Fruit', options
          Apple, Pear, Plum, multiSelect false; (2) 'Pick toppings' header 'Toppings', options Cream, Nuts,
          Honey, multiSelect true. Then reply only with what I picked.
        ────────────────────────────────────────────────────────────────────────────────────────────────────
        ←  ☐ Fruit  ☐ Toppings  ✔ Submit  →

        Pick a fruit

        ❯ 1. Apple
             Apple
          2. Pear
             Pear
          3. Plum
             Plum
          4. Type something.
        ────────────────────────────────────────────────────────────────────────────────────────────────────
          5. Chat about this

        Enter to select · Tab/Arrow keys to navigate · Esc to cancel
        """
        #expect(PendingQuestion.openMenu(in: screen) == "Pick a fruit")
    }

    @Test func openMenuInAPaneTooShortForTheList() {
        let screen = """
        any typed answer (or that it was cancelled).
        ---
        You were started by another agent through Nems (its handle is 6954fc). When you are done, run
        this once, with a short summary of what you did and anything it needs to know: nems report "<your
        summary>"
        ◐ medium · /effort
        ←  ☐ Features  ☐ First  ✔ Submit  →

        Which features should the app get?

        ❯ 1. [ ] Dark mode
                 Follows the system
        ↓ 2. [ ] Widgets
                 Home screen widgets
             Next
        ────────────────────────────────────────────────────────────────────────────────────────────────────
          6. Chat about this

        Enter to select · Tab/Arrow keys to navigate · Esc to cancel
        """
        #expect(PendingQuestion.openMenu(in: screen) == "Which features should the app get?")
    }

    @Test func reviewOfSeveralAnswersIsAnOpenMenu() {
        let screen = """

         ▐▛███▛█   Claude Code v2.1.325
        ▝▜██████▀  Haiku 5.5 · Claude Max
         ▝▝   ▝▝   /…/d5a88046-66d9-4162-996e-ac8d8e1f8720/scratchpad/run


        ❯ Use AskUserQuestion exactly once with two questions: (1) 'Pick a fruit' header 'Fruit', options
          Apple, Pear, Plum, multiSelect false; (2) 'Pick toppings' header 'Toppings', options Cream, Nuts,
          Honey, multiSelect true. Then reply only with what I picked.

        ────────────────────────────────────────────────────────────────────────────────────────────────────
        ←  ☒ Fruit  ☒ Toppings  ✔ Submit  →

        Review your answers

         ● Pick a fruit
           → Pear
         ● Pick toppings
           → Cream, Honey

        Ready to submit your answers?

        ❯ 1. Submit answers
          2. Cancel
        """
        #expect(PendingQuestion.openMenu(in: screen) == "Ready to submit your answers?")
    }

    @Test func noMenuAfterEscOrAtThePrompt() {
        let screen = """

         ▐▛███▛█   Claude Code v2.1.325
        ▝▜██████▀  Haiku 5.5 · Claude Max
         ▝▝   ▝▝   /…/d5a88046-66d9-4162-996e-ac8d8e1f8720/scratchpad/run


        ❯ Use AskUserQuestion exactly once with two questions: (1) 'Pick a fruit' header 'Fruit', options
          Apple, Pear, Plum, multiSelect false; (2) 'Pick toppings' header 'Toppings', options Cream, Nuts,
          Honey, multiSelect true. Then reply only with what I picked.

        ⏺ User declined to answer questions
          ⎿  · Pick a fruit (Apple / Pear / Plum)
             · Pick toppings (Cream / Nuts / Honey)

        ✻ Worked for 2s · done 2:53 PM
























                                                                                        ◐ medium · /effort
        ────────────────────────────────────────────────────────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────────────────────────────────────────────────────────
          ⚠ Transcript saving is off — inherited CLAUDE_CODE_CHILD_SESSION marker · restart with CLAUDE_C…
          ⏵⏵ auto mode on (shift+tab to cycle)
        """
        #expect(PendingQuestion.openMenu(in: screen) == nil)
        let plain = """
        ⏺ Want me to fix both, or only the Safari path first?

        ✻ Cooked for 4s

        ────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────
          ? for shortcuts
        """
        #expect(PendingQuestion.openMenu(in: plain) == nil)
    }

    @Test func codexChoicesAtTheEndOfATurn() {
        // From Codex: the turn ended with choices and Codex is back at its input.
        let screen = """
        › just let me choose between any 3 random things

        • Pick one:

          1. A pocket-sized telescope
          2. A blueberry muffin
          3. A red balloon

          Worked for 1s • 00:17

        › Ask Codex to do anything

          GPT-6-Luna default · ~ · Generate random choices
          ← for agents · ? for shortcuts
        """
        #expect(PendingQuestion.find(in: screen) == "Pick one:")
    }

    @Test func claudePlainTextQuestion() {
        let screen = """
        ⏺ I found two places that drop the next= parameter. Want me to fix both, or
          only the Safari path first?

        ✻ Cooked for 4s

        ────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────
          ? for shortcuts
        """
        #expect(PendingQuestion.find(in: screen) == "only the Safari path first?")
    }

    @Test func finishedTurnWithoutAQuestion() {
        let screen = """
        • You chose the paper kite.

          Worked for <1s • 00:16

        › Ask Codex to do anything
        """
        #expect(PendingQuestion.find(in: screen) == nil)
        let list = """
        • Changed files:
          1. src/auth/redirect.ts
          2. src/auth/session.ts
          All tests pass.

        › Ask Codex to do anything
        """
        #expect(PendingQuestion.find(in: list) == nil)
    }
}

@Suite struct AgentCatalogTests {
    private func identify(_ name: String, _ arguments: [String]) -> String? {
        AgentCatalog.identify(.init(pid: 1, name: name, arguments: arguments))
    }

    @Test func identifiesNativeBinariesAndAliases() {
        #expect(identify("claude", ["claude"]) == "claude")
        #expect(identify("cursor-agent", ["/Users/me/.local/bin/cursor-agent"]) == "cursor")
        #expect(identify("kiro-cli", ["kiro-cli", "chat"]) == "kiro")
        #expect(identify("muse-1.4.2", ["muse-1.4.2"]) == "muse")
        #expect(identify("vim", ["vim", "notes.md"]) == nil)
    }

    @Test func unwrapsRuntimesAndShells() {
        #expect(identify("node", ["node", "/opt/homebrew/bin/qwen"]) == "qwen")
        #expect(identify("node", ["node", "--no-warnings", "/usr/local/lib/node_modules/@github/copilot/index.js"]) == "copilot")
        #expect(identify("bun", ["bun", "/Users/me/.bun/bin/opencode"]) == "opencode")
        #expect(identify("python3.12", ["python3.12", "/Users/me/.local/bin/hermes"]) == "hermes")
        #expect(identify("node", ["node", "-e", "console.log('claude')"]) == nil)
        #expect(identify("node", ["node", "server.js"]) == nil)
    }

    @Test func prefersTheForegroundGroupLeader() {
        let processes = [
            AgentCatalog.Process(pid: 10, name: "codex", arguments: ["codex"]),
            AgentCatalog.Process(pid: 11, name: "node", arguments: ["node", "/opt/homebrew/bin/qwen"]),
        ]
        #expect(AgentCatalog.identify(foregroundGroup: 10, processes: processes) == "codex")
        #expect(AgentCatalog.identify(foregroundGroup: 99, processes: processes) == "codex")
    }

    @Test func ignoresLettaHelpers() {
        #expect(identify("letta", ["letta"]) == "letta")
        #expect(identify("letta", ["letta", "server"]) == nil)
    }
}


/// Codex CLI 0.167 screens: captured with `nems read` (01–09) or rendered from Codex's own
/// insta snapshots (`snap`, 10–22) under Fixtures/codex-screens.
@Suite struct CodexScreenTests {
    let detector = ScreenDetector.shared

    private func screen(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/codex-screens/\(name)", withExtension: "txt"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func state(_ name: String, title: String = "") throws -> ScreenDetection {
        detector.detect(agent: "codex", screen: try screen(name), title: title)
    }

    /// Every screen that waits for the user, with the title Codex shows then (or none).
    @Test(arguments: [
        "01-trust", "05-approval-command", "06-plan-question", "07-plan-question2", "09-plan-implement",
        "10-snap-network-approval", "11-snap-patch-approval", "12-snap-permissions-request",
        "13-snap-mcp-elicitation-approval", "14-snap-mcp-elicitation-form", "15-snap-unanswered-confirmation",
        "16-snap-question-freeform", "17-snap-async-question", "18-snap-update-prompt", "19-snap-plan-implement",
        "20-snap-exec-approval", "21-snap-user-verification-waiting", "22-mcp-approval-overlay",
    ])
    func blocked(_ name: String) throws {
        let result = try state(name)
        #expect(result.state == .blocked, "\(name): \(result)")
        #expect(result.visibleBlocker)
        // The title's idle text (no spinner) must not hide the prompt.
        #expect(try state(name, title: "project").state == .blocked, "\(name) with an idle title")
    }

    @Test func planImplementationMenuIsBlockedAfterTheTurn() throws {
        // The turn is over (idle title, "Worked for 58s") but Codex waits for a pick.
        let result = try state("09-plan-implement", title: "greeting-script | codex-lab")
        #expect(result.state == .blocked)
        #expect(result.ruleID == "plan_implementation_prompt")
    }

    @Test func workingAfterAnsweringPlanQuestions() throws {
        #expect(try state("08-plan-after-answers").state == .working)
        #expect(try state("08-plan-after-answers", title: "⠙ codex-lab").state == .working)
    }

    @Test func idleAfterATurn() throws {
        for name in ["02-done-idle", "04-approval-edit"] {
            #expect(try state(name).state == .idle, "\(name)")
            #expect(try state(name, title: "codex-lab").state == .idle, "\(name)")
        }
    }

    /// Pickers the user opened (/permissions, /model) don't make Codex wait for anyone:
    /// the user is at the pane already, and a helper's parent must not hear "needs you".
    @Test func userOpenedPickersAreNotBlocked() throws {
        #expect(try state("03-permissions").state != .blocked)
        let model = """
        › Ask Codex to do anything

          Select Model and Effort
          Access legacy models by running codex -m <model_name> or in your config.toml

        › 1. gpt-6-luna (current)  Latest frontier agentic coding model.
          2. gpt-6-luna-mini       Smaller, faster model.

          enter select · esc back
        """
        #expect(detector.detect(agent: "codex", screen: model).state != .blocked)
    }

    @Test func lastMessageSkipsTheWorkingStatus() throws {
        let text = PendingQuestion.lastMessageText(in: try screen("08-plan-after-answers")) ?? ""
        #expect(!text.contains("Working"), "\(text)")
        #expect(!text.contains("Tip:"), "\(text)")
        #expect(!text.contains("esc to interrupt"), "\(text)")
    }
}

extension PendingQuestionTests {
    @Test func lastMessageSkipsStatusFooters() {
        let screen = """
        ⏺ Fixed the redirect.

          ◐ medium · /effort
        ────────────────────────────────────────────────
        ❯
        ────────────────────────────────────────────────
          ? for shortcuts
        """
        #expect(PendingQuestion.lastMessageText(in: screen) == "Fixed the redirect.")
    }
}
