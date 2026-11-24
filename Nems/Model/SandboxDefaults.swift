import Foundation
import NemsProtocol

/// What a sandboxed pane may reach out of the box (spec 5.1), before the workspace's own
/// additions: package registries and the agents' APIs on the network; the agents' state,
/// caches and shell history on disk, so agents and tools keep working.
enum SandboxDefaults {
    static let network: SandboxPolicy.Network = .open
    static let readAccess: SandboxPolicy.ReadAccess = .everywhere
    static let writeAccess: SandboxPolicy.WriteAccess = .folderOnly

    static let hosts = [
        // Agents
        "anthropic.com", "claude.ai", "claude.com", "openai.com", "chatgpt.com",
        "generativelanguage.googleapis.com", "oauth2.googleapis.com", "accounts.google.com",
        // Code and packages
        "github.com", "githubusercontent.com", "gitlab.com", "bitbucket.org",
        "npmjs.org", "npmjs.com", "yarnpkg.com", "registry.bun.sh",
        "pypi.org", "pythonhosted.org", "crates.io", "rubygems.org",
        "proxy.golang.org", "sum.golang.org", "packagist.org", "repo.maven.apache.org",
        "registry-1.docker.io", "auth.docker.io", "production.cloudflare.docker.com",
    ]

    /// Relative to the home folder.
    static let homePaths = [
        ".claude", ".claude.json", ".codex", ".gemini", ".config/claude", ".config/opencode",
        ".cache", ".npm", ".bun", ".yarn", ".pnpm-store", "Library/pnpm", "Library/Caches",
        ".zsh_history", ".zsh_sessions", ".zcompdump", ".bash_history", ".local/share/fish", ".local/state",
        // The login keychain: agents save their login there (Claude Code). The keychain
        // code works on these files from inside the process; the items in them stay
        // protected by the keychain's password and access rules.
        "Library/Keychains",
    ]

    static var paths: [String] {
        let home = NSHomeDirectory()
        return homePaths.map { (home as NSString).appendingPathComponent($0) }
    }

    /// With reads limited to allowed folders: what shells, git and toolchains load to
    /// start (relative to the home folder). Not `~/.ssh` or other keys: add a rule for
    /// those if a pane needs them.
    static let homeReadablePaths = [
        ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".zsh", ".oh-my-zsh", ".p10k.zsh",
        ".bashrc", ".bash_profile", ".profile", ".inputrc", ".hushlogin",
        ".gitconfig", ".gitignore_global", ".config", ".npmrc", ".yarnrc", ".editorconfig",
        ".nvm", ".bun", ".cargo", ".rustup", ".local", ".pyenv", ".rbenv", ".volta", ".deno",
        ".asdf", ".mise", ".sdkman", ".composer", "go", "Library/pnpm",
        "Library/Application Support/Herd", "Library/Application Support/Nems",
    ]

    static var readablePaths: [String] {
        let home = NSHomeDirectory()
        return homeReadablePaths.map { (home as NSString).appendingPathComponent($0) }
    }
}
