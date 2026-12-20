import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// Daylight's colours stay readable on every sky, and the unfolded Duo's halves match.
final class FamiliarDaylightTests: XCTestCase {
    private func rgba(_ color: Color, _ scheme: ColorScheme) -> (r: Double, g: Double, b: Double, a: Double) {
        let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
        let resolved = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
    }

    /// Composites `top` over an opaque `bottom`, then returns WCAG relative luminance.
    private func luminance(_ top: (r: Double, g: Double, b: Double, a: Double),
                           over bottom: (r: Double, g: Double, b: Double, a: Double)) -> Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let r = top.r * top.a + bottom.r * (1 - top.a)
        let g = top.g * top.a + bottom.g * (1 - top.a)
        let b = top.b * top.a + bottom.b * (1 - top.a)
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    private func contrast(_ a: Double, _ b: Double) -> Double { (max(a, b) + 0.05) / (min(a, b) + 0.05) }

    func testTextMeetsWCAGOnEverySkyStop() {
        for scheme in [ColorScheme.light, .dark] {
            let p = FamiliarPalette.of(scheme)
            for hour in 0..<24 {
                for stop in FamiliarDaylightSky.stops(hour: hour, dark: scheme == .dark) {
                    let sky = rgba(stop, scheme)
                    let skyL = luminance(sky, over: sky)
                    for (name, ink) in [("ink", p.ink), ("secondary", p.secondary)] {
                        let ratio = contrast(luminance(rgba(ink, scheme), over: sky), skyL)
                        XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) on the \(scheme) sky at \(hour):00 is \(ratio)")
                    }
                    // Status colours used as text on the sky.
                    for (name, tone) in [("attention", p.attention), ("good", p.good), ("calm", p.calm), ("accent", p.accent)] {
                        let ratio = contrast(luminance(rgba(tone, scheme), over: sky), skyL)
                        XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) on the \(scheme) sky at \(hour):00 is \(ratio)")
                    }
                }
            }
            let accent = rgba(p.accent, scheme)
            let onAccent = contrast(luminance(rgba(p.onAccent, scheme), over: accent), luminance(accent, over: accent))
            XCTAssertGreaterThanOrEqual(onAccent, 4.5, "button text on the \(scheme) accent is \(onAccent)")
        }
    }

    func testUnfoldedHalvesAreEven() {
        // No fold reported (simulator, unknown hinge): split in half.
        let plain = FamiliarTwoPane.columns(width: 867, fold: nil)
        XCTAssertEqual(plain.gap, 0)
        XCTAssertLessThanOrEqual(abs(plain.left - plain.right), 1)
        // A centred hardware fold: the halves either side of it match.
        let fold = CGRect(x: 425, y: 0, width: 17, height: 635)
        let split = FamiliarTwoPane.columns(width: 867, fold: fold)
        XCTAssertEqual(split.gap, 17)
        XCTAssertEqual(split.left, split.right)
        XCTAssertEqual(split.left + split.gap + split.right, 867)
    }
}
