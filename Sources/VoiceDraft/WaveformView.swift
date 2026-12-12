// Portions adapted from opennookorg/betterwispr (Sources/BetterWispr/Features/Recording/CapsuleView.swift @ 1fe15a50a296dee2cc6d35a8c1dc070680859723)
// Copyright 2026 Kartik Labhshetwar
// Licensed under Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary for BetterWispr CapsuleView:
//   Resized waveform geometry to 20 bars across 97.5pt width (2.5pt bar, 2.5pt spacing, 4..26pt height),
//   capped RMS meter updates at <=30Hz, and added 5-step static bar fallback when Reduce Motion is enabled.

import Foundation
import SwiftUI

public struct WaveformMeterModel: Equatable, Sendable {
    public static let barCount = 20
    public static let barWidth: CGFloat = 2.5
    public static let barSpacing: CGFloat = 2.5
    public static let totalWidth: CGFloat = 97.5 // 20 * 2.5 + 19 * 2.5
    public static let minBarHeight: CGFloat = 4.0
    public static let maxBarHeight: CGFloat = 26.0
    public static let maxUpdateHz: Double = 30.0
    public static let minimumIntervalSeconds: TimeInterval = 1.0 / maxUpdateHz
    public static let decayFactor: Double = 0.88

    public private(set) var barHeights: [CGFloat]
    public private(set) var currentLevel: Float = 0
    public private(set) var lastSampleHostNs: UInt64 = 0
    private var phase: Double = 0

    public init() {
        self.barHeights = Array(repeating: Self.minBarHeight, count: Self.barCount)
    }

    public mutating func shouldAcceptSample(atHostNs hostNs: UInt64) -> Bool {
        let minNs = UInt64(Self.minimumIntervalSeconds * 1_000_000_000)
        if lastSampleHostNs > 0 && hostNs >= lastSampleHostNs && (hostNs - lastSampleHostNs) < minNs {
            return false
        }
        lastSampleHostNs = hostNs
        return true
    }

    public mutating func ingest(rawLevel: Float, atHostNs hostNs: UInt64, isActive: Bool, reduceMotion: Bool = false) {
        guard isActive else {
            snapToIdle()
            return
        }
        guard shouldAcceptSample(atHostNs: hostNs) else { return }

        let clamped = max(0.0, min(1.0, rawLevel))
        currentLevel = clamped
        if reduceMotion {
            barHeights = Self.staticReduceMotionHeights(normLevel: clamped)
            return
        }

        phase += 0.8
        let center = Double(Self.barCount - 1) / 2.0
        for index in 0..<Self.barCount {
            let distance = abs(Double(index) - center) / max(1.0, center)
            let mountainWeight = 1.0 - 0.75 * distance // center 1.0, edge 0.25
            let ripple = 0.72 + 0.28 * sin(phase + Double(index) * 0.8)
            let target = Self.minBarHeight
                + CGFloat(Double(clamped) * mountainWeight * ripple) * (Self.maxBarHeight - Self.minBarHeight)
            let decayed = barHeights[index] * CGFloat(Self.decayFactor)
            barHeights[index] = min(Self.maxBarHeight, max(Self.minBarHeight, max(target, decayed)))
        }
    }

    public mutating func snapToIdle() {
        currentLevel = 0
        barHeights = Array(repeating: Self.minBarHeight, count: Self.barCount)
    }

    public static func staticReduceMotionHeights(normLevel: Float) -> [CGFloat] {
        let step = min(4, max(0, Int((max(0, min(1, normLevel)) * 4.99).rounded(.down))))
        let activeBars = (step + 1) * 4
        let heightStep = Self.minBarHeight + CGFloat(step) * ((Self.maxBarHeight - Self.minBarHeight) / 4.0)
        return (0..<barCount).map { index in
            index < activeBars ? heightStep : Self.minBarHeight
        }
    }
}

struct WaveformView: View {
    let heights: [CGFloat]
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: WaveformMeterModel.minimumIntervalSeconds, paused: !isActive || reduceMotion)) { _ in
            Canvas { context, size in
                let count = min(WaveformMeterModel.barCount, heights.count)
                let midY = size.height / 2.0
                for index in 0..<count {
                    let barHeight = max(WaveformMeterModel.minBarHeight, min(WaveformMeterModel.maxBarHeight, heights[index]))
                    let x = CGFloat(index) * (WaveformMeterModel.barWidth + WaveformMeterModel.barSpacing)
                    let rect = CGRect(
                        x: x,
                        y: midY - barHeight / 2.0,
                        width: WaveformMeterModel.barWidth,
                        height: barHeight
                    )
                    let path = Path(roundedRect: rect, cornerRadius: WaveformMeterModel.barWidth / 2.0)
                    let opacity: Double = (index % 2 == 0) ? 1.0 : 0.72
                    context.fill(path, with: .color(Theme.textOnNavy.opacity(opacity)))
                }
            }
            .frame(width: WaveformMeterModel.totalWidth, height: WaveformMeterModel.maxBarHeight)
        }
        .accessibilityHidden(true)
    }
}
