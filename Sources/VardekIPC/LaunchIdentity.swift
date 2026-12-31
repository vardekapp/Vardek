import Foundation
import LightweightCodeRequirements

extension Process {
    /// The kernel kills whatever this process starts, before it runs, unless this team signed it with
    /// `identifier`. A check after the spawn is not enough on its own (ADR 0004).
    public func requireAtLaunch(identifier: String) throws {
        launchRequirement = try LaunchCodeRequirement.allOf {
            TeamIdentifier(VardekCodeIdentity.teamID)
            SigningIdentifier(identifier)
        }
    }
}
