import CoreGraphics

/// UI zoom with the same meaning as Claude.app's Chromium zoom (Cmd +/-, persisted
/// `windowControlsZoomFactor`): every CSS px becomes `px * factor` points and the layout is
/// computed at that size, so text, SF Symbols and shapes are drawn natively at full sharpness.
///
/// Why not `.scaleEffect(zoom)` on the window (the previous approach): SwiftUI draws text and
/// symbol layers at the screen's backing scale (2.0) and a transform then stretches those
/// bitmaps. Measured 2026-12-03: every CGDrawingLayer had contentsScale 2.0 under a 1.2
/// transform, i.e. 2.0 px per point shown over 2.4 device px - the "soapy" look. Setting
/// `\.displayScale` or scaling NSView bounds leaves contentsScale at 2.0 as well.
///
/// Rules (enforced by tools/re/zoomlint.py):
///   - lengths in views are written as `12.z`, or come from `DT.L` / `ClaudeType`, which are
///     already zoomed;
///   - hairlines (<= 1 px) stay unscaled, like Chromium which snaps 1 px borders to the device;
///   - the window root carries `.id(zoom)`, so a zoom change rebuilds views with new sizes.
enum UIZoom {
    /// Set only on the main thread by AppState (init and every zoom change).
    nonisolated(unsafe) static var factor: CGFloat = 1
}

extension BinaryInteger {
    /// CSS px -> points at the current UI zoom.
    var z: CGFloat { CGFloat(Int(self)) * UIZoom.factor }
}

extension BinaryFloatingPoint {
    /// CSS px -> points at the current UI zoom.
    var z: CGFloat { CGFloat(Double(self)) * UIZoom.factor }
}
