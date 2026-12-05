import Foundation

/// Familiar delegates its offline Space runtime directly to the shared CantripSpaceKit
/// in `Clients/CantripIOS/Sources/CantripSpaceKit.swift` so Cantrip and Familiar share one runtime.
typealias FamiliarSpaceKit = CantripSpaceKit
typealias FamiliarSpaceSchemeHandler = CantripSpaceSchemeHandler
typealias FamiliarHingeStatus = CantripHingeStatus
typealias FamiliarDuoPosture = CantripSpacePosture
typealias FamiliarSpaceViewport = CantripSpaceViewport
typealias SpaceBridgeCoordinator = CantripSpaceBridgeCoordinator
