import Foundation

// CantripRemoteAPI and CantripRemoteModel bindings for the Mac host duplex voice endpoints.
// The platform-agnostic wire protocol and status models live in Shared/DuplexVoiceCore.swift
// so CantripIOS, CantripFamiliar, CantripGatewayMac, and CantripWatch share one definition.

extension CantripRemoteAPI {
    func duplexVoiceStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        let path = refresh ? "/api/v1/voice/duplex/status?refresh=1" : "/api/v1/voice/duplex/status"
        return try await request(path: path)
    }

    func updateDuplexVoiceConfig(
        enabled: Bool?,
        workerURL: String?,
        brainModel: String? = nil,
        brainEffort: String? = nil
    ) async throws -> CantripDuplexVoiceStatus {
        var payload: [String: Any] = [:]
        if let enabled { payload["enabled"] = enabled }
        if let workerURL { payload["workerURL"] = workerURL }
        if let brainModel { payload["brainModel"] = brainModel }
        if let brainEffort { payload["brainEffort"] = brainEffort }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/voice/duplex/config", method: "POST", body: body)
    }
}

extension CantripRemoteModel {
    func fetchDuplexVoiceStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        try await performHistoryRead { try await $0.duplexVoiceStatus(refresh: refresh) }
    }

    func updateDuplexVoiceConfig(
        enabled: Bool?,
        workerURL: String?,
        brainModel: String? = nil,
        brainEffort: String? = nil
    ) async throws -> CantripDuplexVoiceStatus {
        try await performIndependentWrite {
            try await $0.updateDuplexVoiceConfig(
                enabled: enabled,
                workerURL: workerURL,
                brainModel: brainModel,
                brainEffort: brainEffort
            )
        }
    }
}
