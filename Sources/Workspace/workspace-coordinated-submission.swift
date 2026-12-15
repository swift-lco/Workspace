import Foundation
import Path
import IO
import Writers

public enum WorkspaceCoordinatedSubmissionError: Error, Sendable, LocalizedError {
    case recovery_not_granted

    public var errorDescription: String? {
        switch self {
        case .recovery_not_granted:
            return "This session cannot request mutation recovery."
        }
    }
}

/// A Workspace-authorized participant of the process-owned mutation coordinator.
/// No publication, rollback, journal, or bulk-cancellation authority is exposed.
/// Recovery of a blocked coordinator is exposed only when the owner grants it,
/// and the owner decides how it is approved.
public struct WorkspaceCoordinatedSubmission: Sendable {
    /// Owner-granted recovery: read why the coordinator is blocked, and ask
    /// the owner to unblock it once the filesystem has been reconciled.
    public struct Recovery: Sendable {
        public let cause: @Sendable () async -> StandardMutationRecoveryCause?
        public let recover: @Sendable () async throws -> Bool

        public init(
            cause: @escaping @Sendable () async -> StandardMutationRecoveryCause?,
            recover: @escaping @Sendable () async throws -> Bool
        ) {
            self.cause = cause
            self.recover = recover
        }
    }

    /// Owner-granted publication of this participant's own submissions. The
    /// owner decides who may publish on submit; without a grant, submissions
    /// stay staged under their claims until the owner publishes them.
    public typealias Publication =
        @Sendable (UUID) async throws -> StandardMutationPublication?

    private let participant: StandardMutationParticipant
    private let publication: Publication?
    private let recovery: Recovery?

    public var id: UUID { participant.id }

    /// Whether submissions are published as soon as they are admitted.
    public var publishesOnSubmit: Bool { publication != nil }

    public init(
        participant: StandardMutationParticipant,
        publication: Publication? = nil,
        recovery: Recovery? = nil
    ) {
        self.participant = participant
        self.publication = publication
        self.recovery = recovery
    }

    /// Whether the owner granted recovery to this participant.
    public var canRequestRecovery: Bool { recovery != nil }

    /// Why the coordinator refuses changes; nil when it does not, or when
    /// recovery was not granted.
    public func recoveryCause() async -> StandardMutationRecoveryCause? {
        await recovery?.cause()
    }

    /// Unblocks the coordinator through the owner. Returns whether it was blocked.
    @discardableResult
    public func recover() async throws -> Bool {
        guard let recovery else {
            throw WorkspaceCoordinatedSubmissionError.recovery_not_granted
        }
        return try await recovery.recover()
    }

    /// Accept the *same* prepared plan used by the calling tool. Every source
    /// and destination receives Workspace authorization before Writers admits
    /// any reservations. This matches MutateFiles' existing write/read policy;
    /// more granular .edit grants are a separate authorization-policy migration.
    @discardableResult
    public func submit(
        _ plan: StandardMutationPlan,
        in workspace: WorkspaceContext
    ) async throws -> StandardMutationSubmission {
        for planned in plan.entries {
            for access in planned.workspaceAccesses {
                _ = try workspace.authorize(
                    access.path, capability: access.capability
                )
            }
        }
        return try await participant.submit(plan)
    }

    /// Publishes an admitted submission when the owner granted it; nil when
    /// the submission stays staged.
    public func publish(
        _ submission: StandardMutationSubmission
    ) async throws -> StandardMutationPublication? {
        try await publication?(submission.id)
    }

    /// This participant's own staged state of a resource, so reads see
    /// changes it staged but has not published. nil: no staged change.
    public func stagedState(
        at url: URL
    ) async throws -> StandardResourceState? {
        try await participant.staged_state(at: url)
    }

    public func withdraw(_ submission_id: UUID) async throws {
        try await participant.withdraw(submission_id)
    }

    public func close() async throws {
        try await participant.close()
    }
}

public extension StandardPlannedMutation {
    /// Every path this mutation touches, with the capability it needs. A copy
    /// reads its source; everything else writes.
    var workspaceAccesses: [(path: String, capability: WorkspaceCapability)] {
        switch entry {
        case .copy(let operation):
            return [
                (operation.source.path, .read),
                (operation.destination.path, .write),
            ]
        case .move(let operation):
            return [
                (operation.source.path, .write),
                (operation.destination.path, .write),
            ]
        case .create_text, .replace_text, .edit_text, .delete:
            return [
                (target.path, .write),
            ]
        }
    }
}

public extension Workspace {
    /// Authorizes a planned mutation against this workspace as it is now. For
    /// `WriteExecutionContext.admission` at publication: submission checked
    /// every path against the tree as it was, and an earlier entry of the same
    /// publication can put a symlink on a later one's path.
    func requirePublishable(
        _ planned: StandardPlannedMutation
    ) throws {
        for access in planned.workspaceAccesses {
            _ = try authorize(
                URL(fileURLWithPath: access.path),
                capability: access.capability
            )
        }
    }

    /// Confines filesystem operations to this workspace's roots. Each physical
    /// path is authorized for what the operation does there: metadata and
    /// listings against the roots' policy, contents with the `.read` grant,
    /// changes with the `.write` grant. So a raced link can neither leave the
    /// roots nor turn a write into one on a read-only root.
    ///
    /// Nil under `symlinks: .anywhere`, which opts out of link checks.
    var confinement: FileSystemConfinement? {
        guard symlinks != .anywhere else {
            return nil
        }

        let workspace = self

        return FileSystemConfinement(
            roots: paths.roots.values.map {
                $0.scope.rootURL
            },
            followsLinks: symlinks != .never
        ) { _, logical, access in
            do {
                switch access {
                case .inspect:
                    _ = try workspace.paths.authorize(
                        logical,
                        rootIdentifier: workspace.containingRoot(of: logical)
                    )
                case .read:
                    _ = try workspace.authorize(logical, capability: .read)
                case .write:
                    _ = try workspace.authorize(logical, capability: .write)
                }
            } catch let error as PathSandboxError {
                // Each hop is checked as it is taken.
                switch error {
                case .symlinkEscapesRoots, .symlinkNotFollowed, .symlinkLoop:
                    return
                default:
                    throw error
                }
            }
        }
    }
}

public extension WriteExecutionContext {
    /// Publication in `workspace`: each entry is authorized again right before
    /// it applies (`requirePublishable`), and every filesystem operation is
    /// confined to the workspace's roots by capability, so a symlink planted
    /// after admission cannot redirect it. Without a workspace, a plain context.
    static func publishing(
        in workspace: Workspace?
    ) -> Self {
        guard let workspace else {
            return .init()
        }

        return .init(
            admission: { planned in
                try workspace.requirePublishable(planned)
            },
            confinement: workspace.confinement
        )
    }
}

public extension Workspace {
    /// The innermost root containing the absolute `url`, if any.
    func containingRoot(
        of url: URL
    ) -> PathAccessRootIdentifier? {
        roots
            .filter { WorkspaceContext.contains($0.scope.rootURL, url) }
            .max { $0.scope.rootURL.pathComponents.count < $1.scope.rootURL.pathComponents.count }?
            .id
    }

    /// Authorizes an absolute `url` under the innermost root that contains it.
    /// (`authorize(_: String, …)` reads its path relative to a root.)
    func authorize(
        _ url: URL,
        capability: WorkspaceCapability
    ) throws -> WorkspaceAuthorization {
        let root = containingRoot(of: url)
        let path = try paths.scope(
            url.standardizedFileURL,
            rootIdentifier: root
        )

        return try authorize(
            rootIdentifier: root,
            path: path,
            capability: capability
        )
    }
}
