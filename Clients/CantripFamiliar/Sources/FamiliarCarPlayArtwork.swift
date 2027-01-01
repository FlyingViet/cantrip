import CarPlay
import SwiftUI
import UIKit

/// Renders display-ready light and dark `UIImage` assets for Familiar's CarPlay templates,
/// sized to CarPlay's limits and scaled to `CPInterfaceController.carTraitCollection`.
@MainActor
enum FamiliarCarPlayArtwork {
    /// Apple's documented maximum point size for `CPVoiceControlState` images.
    static let maxVoiceStateImageSize = CGSize(width: 150, height: 150)
    /// Slightly inset from 150pt for clean breathing room on varied CarPlay head units.
    static let voiceStateRenderSize = CGSize(width: 136, height: 136)

    enum ActionTint {
        case primary
        case destructive
        case neutral

        func color(for scheme: ColorScheme) -> UIColor {
            switch self {
            case .primary:
                return scheme == .dark
                    ? UIColor(red: 1.0, green: 0.773, blue: 0.541, alpha: 1)
                    : UIColor(red: 0.2, green: 0.263, blue: 0.745, alpha: 1)
            case .destructive:
                return scheme == .dark
                    ? UIColor(red: 1.0, green: 0.45, blue: 0.42, alpha: 1)
                    : UIColor(red: 0.702, green: 0.149, blue: 0.118, alpha: 1)
            case .neutral:
                return scheme == .dark ? .white : UIColor(red: 0.086, green: 0.129, blue: 0.227, alpha: 1)
            }
        }
    }

    static func effectiveScale(from traits: UITraitCollection) -> CGFloat {
        let scale = traits.displayScale
        return scale >= 1 ? min(scale, 3) : 2
    }

    /// Combines light and dark images into one trait-adaptive `UIImage` via `UIImageAsset`.
    static func dynamicImage(light: UIImage, dark: UIImage, scale: CGFloat) -> UIImage {
        let asset = UIImageAsset()
        let lightTraits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .light),
            UITraitCollection(displayScale: scale),
        ])
        let darkTraits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .dark),
            UITraitCollection(displayScale: scale),
        ])
        asset.register(light, with: lightTraits)
        asset.register(dark, with: darkTraits)
        return asset.image(with: lightTraits)
    }

    /// Renders Familiar's mascot in the pose matching `state` for both light and dark CarPlay modes.
    static func voiceStateImage(
        for state: FamiliarCarPlayCopy.VoiceState,
        traits: UITraitCollection
    ) -> UIImage {
        let scale = effectiveScale(from: traits)
        let light = renderMascot(for: state, scheme: .light, scale: scale)
        let dark = renderMascot(for: state, scheme: .dark, scale: scale)
        return dynamicImage(light: light, dark: dark, scale: scale)
    }

    /// Renders a display-ready `CPButton` icon constrained to `CPButtonMaximumImageSize`.
    static func actionButtonImage(
        symbol: String,
        tint: ActionTint,
        traits: UITraitCollection
    ) -> UIImage {
        let scale = effectiveScale(from: traits)
        let maxSide = min(CPButtonMaximumImageSize.width, CPButtonMaximumImageSize.height)
        let side = max(20, min(maxSide, 36))
        let size = CGSize(width: side, height: side)
        let light = renderSymbolIcon(symbol, tint: tint.color(for: .light), size: size, scale: scale)
        let dark = renderSymbolIcon(symbol, tint: tint.color(for: .dark), size: size, scale: scale)
        return dynamicImage(light: light, dark: dark, scale: scale)
    }

    /// Renders a crisp SF Symbol image for `CPBarButton` or `CPListItem`.
    static func barButtonImage(symbol: String, traits: UITraitCollection) -> UIImage {
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            .applying(UIImage.SymbolConfiguration(scale: .medium))
        return UIImage(systemName: symbol, withConfiguration: config)
            ?? renderSymbolIcon(symbol, tint: .label, size: CGSize(width: 24, height: 24), scale: effectiveScale(from: traits))
    }

    /// Subtle Daylight gradient background for `CPVoiceControlState` on iOS 27+.
    @available(iOS 27.0, *)
    static func voiceBackgroundImage(
        traits: UITraitCollection,
        now: Date = Date()
    ) -> UIImage {
        let scale = effectiveScale(from: traits)
        let hour = Calendar.current.component(.hour, from: now)
        let size = CGSize(width: 320, height: 200)
        let light = renderSkyBackground(hour: hour, dark: false, size: size, scale: scale)
        let dark = renderSkyBackground(hour: hour, dark: true, size: size, scale: scale)
        return dynamicImage(light: light, dark: dark, scale: scale)
    }

    // MARK: - Private renderers

    private static func renderMascot(
        for state: FamiliarCarPlayCopy.VoiceState,
        scheme: ColorScheme,
        scale: CGFloat
    ) -> UIImage {
        let side = min(voiceStateRenderSize.width, maxVoiceStateImageSize.width)
        let palette = FamiliarPalette.of(scheme)
        let view = DuplexVoiceMascot(
            presence: state.presence,
            level: state == .listening || state == .speaking ? 0.25 : 0,
            size: side,
            tint: palette.accent,
            frameTime: 1.0
        )
        .frame(width: side, height: side)
        .environment(\.colorScheme, scheme)

        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        if let rendered = renderer.uiImage {
            return rendered
        }
        return renderSymbolIcon(
            state.presence.systemImage,
            tint: ActionTint.primary.color(for: scheme),
            size: CGSize(width: side, height: side),
            scale: scale
        )
    }

    private static func renderSymbolIcon(
        _ symbol: String,
        tint: UIColor,
        size: CGSize,
        scale: CGFloat
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            let pointSize = min(size.width, size.height) * 0.62
            let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            guard let base = UIImage(systemName: symbol, withConfiguration: config) else { return }
            let tinted = base.withTintColor(tint, renderingMode: .alwaysOriginal)
            let target = fittedRect(for: tinted.size, in: CGRect(origin: .zero, size: size))
            tinted.draw(in: target)
        }
    }

    private static func renderSkyBackground(
        hour: Int,
        dark: Bool,
        size: CGSize,
        scale: CGFloat
    ) -> UIImage {
        let stops = FamiliarDaylightSky.stops(hour: hour, dark: dark)
        let view = LinearGradient(colors: stops, startPoint: .top, endPoint: .bottom)
            .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        if let rendered = renderer.uiImage {
            return rendered
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            (dark ? UIColor.black : UIColor.systemBackground).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func fittedRect(for imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let ratio = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * ratio
        let h = imageSize.height * ratio
        return CGRect(
            x: bounds.midX - w / 2,
            y: bounds.midY - h / 2,
            width: w,
            height: h
        )
    }
}
