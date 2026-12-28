import Foundation
import HerdrKit

/// When each agent last really did something, read from the device in one
/// short command. herdr reports no activity time, but Claude and Codex stamp
/// every transcript entry, so the last timestamp near the end of an agent's
/// session file is its real last activity.
///
/// The file's modification time would be wrong: Claude Code appends untimed
/// bookkeeping lines (title, mode, owner...) whenever a session is loaded or
/// resumed, so an idle agent's file looks freshly touched.
enum MobileActivityScan {
    /// Prints `<ISO timestamp> <path>` for the given agents' session files.
    /// Only validated session ids go into the script.
    static func command(for agents: [AgentInfo]) -> String {
        let ids = Set(agents.compactMap { agent -> String? in
            guard let kind = AgentChatKind(agentKind: agent.agentKindRaw),
                  let id = kind.sessionID(from: agent.agentSession),
                  AgentChatRemoteSource.isValidSessionID(id) else { return nil }
            return id
        }).sorted()
        guard !ids.isEmpty else { return "exec /bin/sh -c true" }
        let names = ids.map { "-name '*\($0).jsonl'" }.joined(separator: " -o ")
        let script = """
        last() {
          t=$(tail -c 200000 "$0" 2>/dev/null | grep -a -o '"timestamp":"[0-9T:.Z-]*"' | tail -1)
          t=${t#*:\\"}; t=${t%\\"}
          [ -n "$t" ] && echo "$t $0"
          return 0
        }
        export -f last
        {
          c="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
          [ -d "$c/projects" ] && find "$c/projects" -maxdepth 2 -type f \\( \(names) \\) -print0
          [ "$c" != "$HOME/.claude" ] && [ -d "$HOME/.claude/projects" ] && find "$HOME/.claude/projects" -maxdepth 2 -type f \\( \(names) \\) -print0
          x="${CODEX_HOME:-$HOME/.codex}"
          [ -d "$x/sessions" ] && find "$x/sessions" -maxdepth 4 -type f \\( \(names) \\) -print0
          [ "$x" != "$HOME/.codex" ] && [ -d "$HOME/.codex/sessions" ] && find "$HOME/.codex/sessions" -maxdepth 4 -type f \\( \(names) \\) -print0
        } 2>/dev/null | xargs -0 -n1 bash -c 'last "$0"' 2>/dev/null
        true
        """
        return "exec /bin/bash -c \(ShellQuoting.quoted(script))"
    }

    /// pane id → last real activity, for the agents whose session file showed up.
    static func lastWrites(output: Data, agents: [AgentInfo]) -> [String: Date] {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var files: [(name: String, date: Date)] = []
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2,
                  let date = precise.date(from: String(parts[0])) ?? plain.date(from: String(parts[0]))
            else { continue }
            files.append(((String(parts[1]) as NSString).lastPathComponent, date))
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
