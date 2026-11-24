import Foundation

/// Shell integration for zsh, bash and fish: small scripts loaded into interactive
/// shells that mark prompts (OSC 133) and report command lines (OSC 7502, see
/// `ShellPromptState`). The user's own startup files load exactly as before.
///
/// Each shell gets in through the hook it offers for this:
/// - zsh: `ZDOTDIR` points at a `.zshenv` that restores the real `ZDOTDIR`, loads the
///   user's `.zshenv`, then the integration.
/// - bash: started with `--rcfile`; the script loads the login files itself, then
///   the integration. (`--posix` with `ENV` is ignored by macOS's bash 3.2.)
/// - fish: a `vendor_conf.d` script found through `XDG_DATA_DIRS`.
enum ShellIntegration {
    static let supportedShells: Set<String> = ["zsh", "bash", "fish"]

    /// Writes the scripts into `directory`, replacing older versions.
    static func install(in directory: URL) throws {
        let files: [(String, String)] = [
            ("zsh/.zshenv", zshEnv),
            ("zsh/nems-integration.zsh", zshIntegration),
            ("bash/nems.bash", bashIntegration),
            ("fish/fish/vendor_conf.d/nems-integration.fish", fishIntegration),
        ]
        // Left by an earlier version that sent Claude Code's permission prompts to Nems;
        // without it, shells that still have that version's `claude` wrapper run plain claude.
        for leftover in ["claude-settings.json", "claude-approvals-off"] {
            try? FileManager.default.removeItem(at: directory.appending(path: leftover))
        }
        for (path, contents) in files {
            let url = directory.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url, options: .atomic)
        }
    }

    /// Adjusts how an interactive shell is started so it loads the integration.
    /// Returns false (and changes nothing) for other shells.
    @discardableResult
    static func prepare(
        shellName: String,
        arguments: inout [String],
        environment: inout [String: String],
        directory: URL
    ) -> Bool {
        switch shellName {
        case "zsh":
            if let original = environment["ZDOTDIR"] {
                environment["NEMS_ZDOTDIR"] = original
            }
            environment["ZDOTDIR"] = directory.appending(path: "zsh").path
            environment["NEMS_SHELL_INTEGRATION"] = directory.path
        case "bash":
            arguments = ["bash", "--rcfile", directory.appending(path: "bash/nems.bash").path]
        case "fish":
            let ours = directory.appending(path: "fish").path
            if let original = environment["XDG_DATA_DIRS"] {
                environment["NEMS_XDG_DATA_DIRS"] = original
                environment["XDG_DATA_DIRS"] = ours + ":" + original
            } else {
                environment["XDG_DATA_DIRS"] = ours + ":/usr/local/share:/usr/share"
            }
            environment["NEMS_FISH_INTEGRATION"] = "1"
        default:
            return false
        }
        return true
    }

    // MARK: - zsh

    private static let zshEnv = #"""
    # Nems shell integration: put the user's ZDOTDIR back, load their .zshenv, then
    # load the integration. zsh reads the remaining startup files from the real ZDOTDIR.
    if [[ -n "${NEMS_ZDOTDIR+x}" ]]; then
      ZDOTDIR="$NEMS_ZDOTDIR"
      unset NEMS_ZDOTDIR
    else
      unset ZDOTDIR
    fi
    [[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && builtin source "${ZDOTDIR:-$HOME}/.zshenv"
    if [[ -o interactive && -n "$NEMS_SHELL_INTEGRATION" ]]; then
      builtin source "$NEMS_SHELL_INTEGRATION/zsh/nems-integration.zsh"
    fi
    """#

    private static let zshIntegration = #"""
    # Nems shell integration for zsh: prompt marks (OSC 133) and the command line
    # (OSC 7502) for history suggestions. Prints nothing visible.
    [[ -o interactive ]] || return 0
    (( ${+_nems_loaded} )) && return 0
    typeset -g _nems_loaded=1 _nems_running= _nems_last_buffer= _nems_last_cursor=-1 _nems_last_newest=
    # Nems' commands (`nems`, and the `claude` that adds Nems' hooks) first on PATH. The
    # user's startup files run after this and often put their own folders (~/.local/bin)
    # first, so it's done again at every prompt.
    _nems_bin_first() {
      [[ -z "$NEMS_BIN" || "$path[1]" == "$NEMS_BIN" ]] || path=("$NEMS_BIN" ${path:#$NEMS_BIN})
    }
    _nems_bin_first

    # Percent-encodes $1 into REPLY.
    _nems_encode() {
      emulate -L zsh
      local s=${1//\%/%25}
      s=${s//;/%3B}; s=${s//$'\e'/%1B}; s=${s//$'\a'/%07}; s=${s//$'\n'/%0A}; s=${s//$'\r'/%0D}
      REPLY=$s
    }

    # Whether the user already has inline suggestions or their own ⌃R search.
    _nems_capabilities() {
      emulate -L zsh
      local suggest=0 search=0 widget
      (( ${+functions[_zsh_autosuggest_start]} )) && suggest=1
      widget=${${(s: :)"$(builtin bindkey '^R' 2>/dev/null)"}[2]}
      case $widget in
        (history-incremental-search-backward|history-incremental-pattern-search-backward|'') ;;
        (*) search=1 ;;
      esac
      builtin printf '\e]7502;caps;shell=zsh;suggest=%s;search=%s\a' $suggest $search
    }

    _nems_precmd() {
      local nems_status=$?
      _nems_bin_first
      # zle is not ready while .zshenv runs, so its hooks are added at the first prompt.
      if (( ! ${+_nems_zle_ready} )); then
        typeset -g _nems_zle_ready=1
        autoload -Uz add-zle-hook-widget
        add-zle-hook-widget zle-line-init _nems_line_init
        add-zle-hook-widget zle-line-pre-redraw _nems_report_buffer
      fi
      if [[ -n $_nems_running ]]; then
        builtin printf '\e]133;D;%s\a' $nems_status
        _nems_running=
      fi
      _nems_capabilities
      builtin printf '\e]133;A\a'
      _nems_last_cursor=-1
    }

    _nems_preexec() {
      emulate -L zsh
      local REPLY text
      _nems_encode "$1"; text=$REPLY
      _nems_encode "$PWD"
      builtin printf '\e]7502;cmd;cwd=%s;text=%s\a\e]133;C\a' "$REPLY" "$text"
      _nems_running=1
    }

    _nems_report_buffer() {
      # HISTNO equals HISTCMD on the new line, and is lower on a line recalled with ↑.
      local newest=$(( HISTNO == HISTCMD ? 1 : 0 ))
      [[ $CURSOR == $_nems_last_cursor && $BUFFER == $_nems_last_buffer && $newest == $_nems_last_newest ]] && return 0
      _nems_last_buffer=$BUFFER
      _nems_last_cursor=$CURSOR
      _nems_last_newest=$newest
      local REPLY
      _nems_encode "$BUFFER"
      builtin printf '\e]7502;buf;cur=%d;new=%d;text=%s\a' $CURSOR $newest "$REPLY"
    }

    _nems_line_init() {
      builtin printf '\e]133;B\a'
      _nems_report_buffer
    }

    autoload -Uz add-zsh-hook
    # First, so it sees the command's exit status before other hooks run.
    precmd_functions=(_nems_precmd $precmd_functions)
    add-zsh-hook preexec _nems_preexec
    """#

    // MARK: - bash

    private static let bashIntegration = #"""
    # Nems shell integration for bash. Nems starts bash with this file as its rcfile:
    # load the files a login shell loads, then the integration.
    if [ -r /etc/profile ]; then builtin source /etc/profile; fi
    for _nems_file in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
      if [ -r "$_nems_file" ]; then builtin source "$_nems_file"; break; fi
    done
    builtin unset _nems_file
    # Nems' commands (`nems`, and the `claude` that adds Nems' hooks) first on PATH, here
    # and at every prompt: the user's files (.bashrc, tools like nvm) often put their own
    # folders (~/.local/bin) first.
    _nems_bin_first() {
      [ -n "${NEMS_BIN-}" ] || return 0
      case "$PATH" in "$NEMS_BIN"|"$NEMS_BIN":*) return 0 ;; esac
      local rest=":$PATH:"
      while [[ "$rest" == *":$NEMS_BIN:"* ]]; do rest=${rest//":$NEMS_BIN:"/:}; done
      rest=${rest#:}; rest=${rest%:}
      PATH="$NEMS_BIN${rest:+:$rest}"
    }
    _nems_bin_first

    # Prompt marks (OSC 133) and the command line (OSC 7502). Prints nothing visible.
    if [[ $- == *i* && -z "${_nems_loaded-}" ]]; then
      _nems_loaded=1
      _nems_running=
      _nems_at_prompt=
      _nems_history_number=

      # Percent-encodes $1 into _nems_reply.
      _nems_encode() {
        local s=${1//\%/%25}
        s=${s//;/%3B}; s=${s//$'\e'/%1B}; s=${s//$'\a'/%07}; s=${s//$'\n'/%0A}; s=${s//$'\r'/%0D}
        _nems_reply=$s
      }

      # Number of the newest history entry.
      _nems_history_entry() {
        local line
        line=$(HISTTIMEFORMAT= builtin history 1)
        if [[ $line =~ ^[[:space:]]*([0-9]+)[*]?[[:space:]]+(.*)$ ]]; then
          _nems_entry_number=${BASH_REMATCH[1]}
          _nems_entry_text=${BASH_REMATCH[2]}
        else
          _nems_entry_number=
          _nems_entry_text=
        fi
      }

      _nems_capabilities() {
        local suggest=0 search=0
        [ -n "${BLE_VERSION-}" ] && suggest=1
        case "$(builtin bind -q reverse-search-history 2>/dev/null)" in
          *'\C-r'*) ;;
          *) search=1 ;;
        esac
        builtin printf '\e]7502;caps;shell=bash;suggest=%s;search=%s\a' $suggest $search
      }

      _nems_prompt_command() {
        local nems_status=$?
        _nems_bin_first
        if [ -n "$_nems_running" ]; then
          builtin printf '\e]133;D;%s\a' "$nems_status"
          _nems_running=
        fi
        _nems_capabilities
        builtin printf '\e]133;A\a'
        _nems_history_entry
        _nems_history_number=$_nems_entry_number
        _nems_at_prompt=1
        return $nems_status
      }

      # Runs before each command (DEBUG trap); only the first one after a prompt counts.
      _nems_preexec() {
        [ -n "$_nems_at_prompt" ] || return 0
        [ -n "${COMP_LINE-}" ] && return 0
        case "$BASH_COMMAND" in _nems_prompt_command*) return 0 ;; esac
        _nems_at_prompt=
        _nems_history_entry
        # A command left out of history (leading space, ignoredups) is not reported.
        if [ -n "$_nems_entry_number" ] && [ "$_nems_entry_number" != "$_nems_history_number" ]; then
          local text
          _nems_encode "$_nems_entry_text"; text=$_nems_reply
          _nems_encode "$PWD"
          builtin printf '\e]7502;cmd;cwd=%s;text=%s\a' "$_nems_reply" "$text"
        fi
        builtin printf '\e]133;C\a'
        _nems_running=1
      }

      if [[ ";${PROMPT_COMMAND-};" != *";_nems_prompt_command;"* ]]; then
        PROMPT_COMMAND="${PROMPT_COMMAND:+${PROMPT_COMMAND%;};}_nems_prompt_command"
      fi
      # Keep a DEBUG trap the user already has (bash-preexec and the like).
      _nems_previous_trap=$(builtin trap -p DEBUG)
      _nems_previous_trap=${_nems_previous_trap#trap -- }
      _nems_previous_trap=${_nems_previous_trap% DEBUG}
      builtin eval "_nems_previous_trap=${_nems_previous_trap:-''}"
      builtin trap "${_nems_previous_trap:+$_nems_previous_trap; }_nems_preexec" DEBUG
      builtin unset _nems_previous_trap
    fi
    """#

    // MARK: - fish

    private static let fishIntegration = #"""
    # Nems shell integration for fish: prompt marks (OSC 133) and the command line
    # (OSC 7502). fish has its own inline suggestions, so Nems only adds history search.
    status is-interactive; or exit 0
    # Nems' commands (`nems`, and the `claude` that adds Nems' hooks) first on PATH, here
    # and at every prompt: the user's config.fish runs after this and often puts its own
    # folders (~/.local/bin) first.
    function __nems_bin_first
        if set -q NEMS_BIN; and test "$PATH[1]" != "$NEMS_BIN"
            set -gx PATH $NEMS_BIN (string match -v -- $NEMS_BIN $PATH)
        end
    end
    __nems_bin_first
    if set -q NEMS_FISH_INTEGRATION
        if set -q NEMS_XDG_DATA_DIRS
            set -gx XDG_DATA_DIRS $NEMS_XDG_DATA_DIRS
            set -e NEMS_XDG_DATA_DIRS
        else
            set -e XDG_DATA_DIRS
        end
        set -e NEMS_FISH_INTEGRATION
    end
    set -q __nems_loaded; and exit 0
    set -g __nems_loaded 1

    function __nems_encode
        string replace -a '%' '%25' -- $argv[1] | string replace -a ';' '%3B' | string replace -a \e '%1B' | string replace -a \a '%07' | string replace -a \r '%0D' | string join '%0A'
    end

    function __nems_prompt --on-event fish_prompt
        __nems_bin_first
        set -l suggest 1
        if set -q fish_autosuggestion_enabled; and test "$fish_autosuggestion_enabled" = 0
            set suggest 0
        end
        set -l search 1
        set -l binding (bind \cr 2>/dev/null)
        if string match -q -r -- 'history-pager|history-search-backward' "$binding"
            set search 0
        end
        printf '\e]7502;caps;shell=fish;suggest=%s;search=%s\a\e]133;A\a' $suggest $search
    end

    function __nems_preexec --on-event fish_preexec
        printf '\e]7502;cmd;cwd=%s;text=%s\a\e]133;C\a' (__nems_encode "$PWD") (__nems_encode "$argv[1]")
    end

    function __nems_postexec --on-event fish_postexec
        printf '\e]133;D;%s\a' $status
    end
    """#
}
