import Foundation
import HerdrKit

/// When each agent last wrote to its transcript, read from the device in one
/// short command. herdr reports no activity time, but Claude and Codex append
/// to their session file on every message, so its modification time is the
/// agent's real last activity, even for agents the phone never opened.
enum MobileActivityScan {
    /// Prints `<unix mtime> <path>` for session files touched in the last 14
    /// days. `stat` differs between macOS and Linux; both are handled.
    private static let script = """
    if stat -f %m / >/dev/null 2>&1; then st() { xargs -0 stat -f '%m %N'; }; else st() { xargs -0 stat -c '%Y %n'; }; fi
    {
      for d in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$HOME/.claude"; do
        [ -d "$d/projects" ] && find "$d/projects" -type f -name '*.jsonl' -mtime -14 -print0
      done
      for d in "${CODEX_HOME:-$HOME/.codex}" "$HOME/.codex"; do
        [ -d "$d/sessions" ] && find "$d/sessions" -type f -name 'rollout-*.jsonl' -mtime -14 -print0
      done
    } 2>/dev/null | st 2>/dev/null
    true
    """

    static var command: String { "exec /bin/sh -c \(ShellQuoting.quoted(script))" }

    /// pane id → last transcript write, for the agents whose session file showed up.
    static func lastWrites(output: Data, agents: [AgentInfo]) -> [String: Date] {
        var files: [(name: String, date: Date)] = []
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let seconds = TimeInterval(parts[0]) else { continue }
            let name = (String(parts[1]) as NSString).lastPathComponent
            files.append((name, Date(timeIntervalSince1970: seconds)))
        }
        var result: [String: Date] = [:]
        for agent in agents {
            guard let kind = AgentChatKind(agentKind: agent.agentKindRaw),
                  let id = kind.sessionID(from: agent.agentSession),
                  AgentChatRemoteSource.isValidSessionID(id) else { continue }
            let newest = files
                .filter { kind == .claude ? $0.name == "\(id).jsonl" : $0.name.hasSuffix("\(id).jsonl") }
                .map(\.date).max()
            if let newest { result[agent.paneID] = newest }
        }
        return result
    }
}
