import Foundation

/// The phone's quick filter over a server's spaces and agents. Words typed
/// narrow the spaces to those that have a matching agent or a matching name;
/// a space that matches by name keeps all its agents. With a single space left
/// the UI lists its agents instead of the spaces.
public enum SpaceAgentFilter {
    public struct Result: Sendable, Equatable {
        /// A non-blank query is in effect.
        public let isFiltering: Bool
        /// The spaces that remain, in their original order.
        public let spaces: [WorkspaceInfo]
        /// The agents that matched, in their original order. Empty when not filtering.
        public let agents: [AgentInfo]

        /// The one remaining space, while filtering: the UI shows its agents.
        public var onlySpace: WorkspaceInfo? {
            isFiltering && spaces.count == 1 ? spaces.first : nil
        }
    }

    /// `title` is the name the list shows for an agent: that is what people type.
    public static func apply(
        query: String,
        spaces: [WorkspaceInfo],
        agents: [AgentInfo],
        title: (AgentInfo) -> String
    ) -> Result {
        guard isActive(query) else {
            return Result(isFiltering: false, spaces: spaces, agents: [])
        }
        var keptSpaces: [WorkspaceInfo] = []
        var keptIDs: Set<String> = []
        var allAgentsOf: Set<String> = []
        for space in spaces {
            let nameMatches = NameMatch.matches(query: query, in: space.label)
            let hasAgent = agents.contains {
                $0.workspaceID == space.workspaceID && NameMatch.matches(query: query, in: title($0))
            }
            guard nameMatches || hasAgent else { continue }
            keptSpaces.append(space)
            keptIDs.insert(space.workspaceID)
            if nameMatches { allAgentsOf.insert(space.workspaceID) }
        }
        let keptAgents = agents.filter {
            keptIDs.contains($0.workspaceID)
                && (allAgentsOf.contains($0.workspaceID) || NameMatch.matches(query: query, in: title($0)))
        }
        return Result(isFiltering: true, spaces: keptSpaces, agents: keptAgents)
    }

    private static func isActive(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
