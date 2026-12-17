import Foundation

// The same ordered handoff and bounded restoration run on both platforms.

public protocol DesktopControlling: Sendable {
    func closeDesktop() async throws
    func reopenDesktop() async throws
}

public protocol CodexIdentityReading: Sendable {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity
}

public protocol SwitchServicing: Sendable {
    func switchAccount(to targetID: UUID) async throws
    func prepareNewLogin() async throws
}

public struct SwitchService: SwitchServicing {
    public let desktop: any DesktopControlling
    public let store: any AccountStoring
    public let codex: any CodexIdentityReading

    public init(desktop: any DesktopControlling, store: any AccountStoring, codex: any CodexIdentityReading) {
        self.desktop = desktop; self.store = store; self.codex = codex
    }

    public func switchAccount(to targetID: UUID) async throws {
        let target: AccountProfile
        do {
            target = try await store.profile(id: targetID)
        } catch {
            throw OperationError.stage(.activateTargetCredential, error)
        }

        let (originalActiveID, originalProfile) = try await loadOriginalActiveState()

        do {
            try await desktop.closeDesktop()
        } catch {
            throw OperationError.stage(.closeDesktop, error)
        }

        try await backupCurrentCredentialAfterClose(originalProfile: originalProfile, requireExistingIfActive: true)

        do {
            try await store.activateTargetCredential(id: targetID)
        } catch {
            throw OperationError.stage(.activateTargetCredential, error)
        }

        do {
            let identity = try await codex.readIdentity(profileHome: await store.activeCodexHome())
            guard identity.matches(target) else {
                throw CodexClientError.identityUnavailable
            }
        } catch {
            throw await restoringOriginalCredential(
                originalActiveID: originalActiveID,
                failedStage: .verifyTargetIdentity,
                originalError: error
            )
        }

        do {
            try await store.commitActiveAccountID(targetID)
        } catch {
            throw await restoringOriginalCredential(
                originalActiveID: originalActiveID,
                failedStage: .commitActiveAccountID,
                originalError: error
            )
        }

        do {
            try await desktop.reopenDesktop()
        } catch {
            throw OperationError.stage(.reopenDesktop, error)
        }
    }

    public func prepareNewLogin() async throws {
        let (originalActiveID, originalProfile) = try await loadOriginalActiveState()

        do {
            try await desktop.closeDesktop()
        } catch {
            throw OperationError.stage(.closeDesktop, error)
        }

        try await backupCurrentCredentialAfterClose(originalProfile: originalProfile, requireExistingIfActive: false)

        do {
            try await store.clearActiveCredential()
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }

        do {
            try await store.clearActiveAccountID()
        } catch {
            throw await restoringOriginalCredential(
                originalActiveID: originalActiveID,
                failedStage: .commitActiveAccountID,
                originalError: error
            )
        }

        do {
            try await desktop.reopenDesktop()
        } catch {
            throw OperationError.stage(.reopenDesktop, error)
        }
    }

    private func loadOriginalActiveState() async throws -> (UUID?, AccountProfile?) {
        do {
            let registry = try await store.loadRegistry()
            if let activeID = registry.activeAccountID {
                guard let profile = registry.accounts.first(where: { $0.id == activeID }) else {
                    throw AccountStoreError.activeProfileMissing
                }
                return (activeID, profile)
            }
            guard await !store.activeCredentialExists() else {
                throw AccountStoreError.activeProfileMissing
            }
            return (nil, nil)
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }
    }

    private func backupCurrentCredentialAfterClose(
        originalProfile: AccountProfile?,
        requireExistingIfActive: Bool
    ) async throws {
        do {
            if let originalProfile {
                let hasCredential = if requireExistingIfActive { true } else { await store.activeCredentialExists() }
                if hasCredential {
                    let identity = try await codex.readIdentity(profileHome: await store.activeCodexHome())
                    guard identity.matches(originalProfile) else {
                        throw AccountStoreError.activeCredentialMismatch
                    }
                    try await store.saveCurrentCredential()
                }
            } else if await store.activeCredentialExists() {
                throw AccountStoreError.activeCredentialMismatch
            }
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }
    }

    private func restoringOriginalCredential(
        originalActiveID: UUID?,
        failedStage: SwitchStage,
        originalError: any Error
    ) async -> OperationError {
        do {
            if let originalActiveID {
                try await store.restoreActiveCredential(id: originalActiveID)
            } else {
                try await store.clearActiveCredential()
            }
            return OperationError.stage(failedStage, originalError)
        } catch let restorationError {
            return OperationError(
                stage: failedStage,
                titleKey: "switch_failed",
                messageKey: nil,
                message: """
                \(originalError.localizedDescription) Restoring the previous credential also failed: \
                \(restorationError.localizedDescription)
                """,
                underlyingDescription: """
                \(String(describing: originalError)); restoration: \
                \(String(describing: restorationError))
                """
            )
        }
    }
}
