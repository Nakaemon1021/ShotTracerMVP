//
//  TracerOverlayGlow.swift
//  ShotTracerMVP
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

nonisolated enum TaperedTracerRibbon {
    static let broadcastScarletUIColor = UIColor(red: 0.92, green: 0.08, blue: 0.07, alpha: 0.96)
    static let broadcastGlowUIColor = UIColor(red: 1.0, green: 0.24, blue: 0.08, alpha: 1.0)

    /// 手本動画（放送品質 Shot Tracer）準拠のグラデーション色（根元の半透明アンバー → 中盤レッドオレンジ → 先端クリムゾンレッド）
    static let gradientStartUIColor = UIColor(red: 1.00, green: 0.56, blue: 0.12, alpha: 0.42)
    static let gradientEarlyUIColor = UIColor(red: 0.99, green: 0.36, blue: 0.08, alpha: 0.78)
    static let gradientMidUIColor = UIColor(red: 0.97, green: 0.18, blue: 0.06, alpha: 0.92)
    static let gradientEndUIColor = UIColor(red: 0.92, green: 0.08, blue: 0.07, alpha: 0.96)

    static let gradientLocations: [NSNumber] = [0.0, 0.18, 0.48, 1.0]

    static var gradientCGColors: [CGColor] {
        [
            gradientStartUIColor.cgColor,
            gradientEarlyUIColor.cgColor,
            gradientMidUIColor.cgColor,
            gradientEndUIColor.cgColor
        ]
    }

    static var swiftUIGradientStops: [Gradient.Stop] {
        [
            .init(color: Color(uiColor: gradientStartUIColor), location: 0.0),
            .init(color: Color(uiColor: gradientEarlyUIColor), location: 0.18),
            .init(color: Color(uiColor: gradientMidUIColor), location: 0.48),
            .init(color: Color(uiColor: gradientEndUIColor), location: 1.0)
        ]
    }

    static func startWidth(for viewportSize: CGSize) -> CGFloat {
        let minDim = min(viewportSize.width, viewportSize.height)
        guard minDim > 0 else { return 15.0 }
        return max(12.0, minDim * 0.038)
    }

    static func apexIndex(in normalizedPoints: [CGPoint]) -> Int {
        guard !normalizedPoints.isEmpty else { return 0 }
        var bestIdx = 0
        var minY = normalizedPoints[0].y
        for (idx, p) in normalizedPoints.enumerated() {
            if p.y < minY {
                minY = p.y
                bestIdx = idx
            }
        }
        return bestIdx
    }

    /// レンダーピクセル座標系（または画面ポイント座標系）の点列から近接重複点を間引く。
    /// - Important: `pixelPoints` には正規化座標(0...1)ではなく、描画サイズ掛け算後のピクセル／ポイント座標を渡すこと。
    /// - Parameters:
    ///   - pixelPoints: ピクセル／ポイント単位の2D座標列
    ///   - apexIndex: 元の点列における最高到達点インデックス
    ///   - minDistancePx: 隣接点として採用する最小距離（ピクセル／ポイント単位）
    static func deduplicatedPointsAndApex(
        pixelPoints: [CGPoint],
        apexIndex: Int,
        minDistancePx: CGFloat = 0.35
    ) -> (points: [CGPoint], apexIndex: Int) {
        guard let first = pixelPoints.first else { return ([], 0) }
        var filtered: [CGPoint] = [first]
        var mappedApex = 0
        let minNonZeroSegmentPx: CGFloat = 0.05

        for i in 1..<pixelPoints.count {
            let p = pixelPoints[i]
            let prev = filtered.last!
            let isLast = (i == pixelPoints.count - 1)
            let isApex = (i == apexIndex)
            let distPx = hypot(p.x - prev.x, p.y - prev.y)
            if distPx >= minDistancePx || isApex || isLast {
                if distPx >= minNonZeroSegmentPx {
                    filtered.append(p)
                }
            }
            if isApex {
                mappedApex = filtered.count - 1
            }
        }
        return (filtered, min(mappedApex, max(0, filtered.count - 1)))
    }

    static func cumulativeLengths(for points: [CGPoint]) -> [CGFloat] {
        guard !points.isEmpty else { return [] }
        var lengths: [CGFloat] = [0.0]
        lengths.reserveCapacity(points.count)
        var total: CGFloat = 0.0
        for i in 1..<points.count {
            total += hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
            lengths.append(total)
        }
        return lengths
    }

    static func widthFactors(
        for points: [CGPoint],
        apexIndex: Int,
        isSimulated: Bool = true,
        apexRatio: CGFloat = 0.19,
        endRatio: CGFloat = 0.10
    ) -> [CGFloat] {
        guard points.count >= 2 else { return Array(repeating: 1.0, count: points.count) }
        let cum = cumulativeLengths(for: points)
        let totalLen = max(cum.last ?? 1.0, 0.001)

        if !isSimulated {
            return cum.map { len in
                let t = min(1.0, max(0.0, len / totalLen))
                return 1.0 - 0.35 * t
            }
        }

        let clampedApex = min(max(1, apexIndex), points.count - 1)
        let apexLen = max(cum[clampedApex], 0.001)
        let descentLen = max(totalLen - apexLen, 0.001)

        return (0..<points.count).map { i in
            if i <= clampedApex {
                // ピンホール透視投影：手前は存在感を保ちつつ遠方へ滑らかに絞り込む（端点は 1.0 -> apexRatio を維持）
                let t = min(1.0, max(0.0, cum[i] / apexLen))
                let shapedT = pow(t, 0.85)
                return 1.0 - (1.0 - apexRatio) * shapedT
            } else {
                // 頂点〜遠方フェアウェイ落下区間：さらに奥行き方向へ細く収束
                let t = min(1.0, max(0.0, (cum[i] - apexLen) / descentLen))
                return apexRatio - (apexRatio - endRatio) * t
            }
        }
    }

    static func slicedPointsAndFactors(
        points: [CGPoint],
        widthFactors: [CGFloat],
        progress: CGFloat
    ) -> (points: [CGPoint], factors: [CGFloat]) {
        guard points.count >= 2, widthFactors.count == points.count else {
            return (points, widthFactors)
        }
        let clamped = min(1.0, max(0.0, progress))
        if clamped >= 0.9995 {
            return (points, widthFactors)
        }

        let cum = cumulativeLengths(for: points)
        let totalLen = cum.last ?? 0.0
        guard totalLen > 0.001 else { return ([], []) }

        let targetLen = totalLen * clamped
        if targetLen <= 0.05 {
            return ([], [])
        }

        var outPts: [CGPoint] = [points[0]]
        var outFactors: [CGFloat] = [widthFactors[0]]

        for i in 1..<points.count {
            let prevLen = cum[i - 1]
            let currLen = cum[i]
            if currLen <= targetLen {
                outPts.append(points[i])
                outFactors.append(widthFactors[i])
            } else {
                let segLen = max(currLen - prevLen, 0.0001)
                let alpha = min(1.0, max(0.0, (targetLen - prevLen) / segLen))
                let interpPt = CGPoint(
                    x: points[i - 1].x + (points[i].x - points[i - 1].x) * alpha,
                    y: points[i - 1].y + (points[i].y - points[i - 1].y) * alpha
                )
                let interpFactor = widthFactors[i - 1] + (widthFactors[i] - widthFactors[i - 1]) * alpha
                if hypot(interpPt.x - outPts.last!.x, interpPt.y - outPts.last!.y) > 0.05 || outPts.count == 1 {
                    outPts.append(interpPt)
                    outFactors.append(interpFactor)
                }
                break
            }
        }

        return (outPts, outFactors)
    }

    static func cgPath(
        points: [CGPoint],
        widthFactors: [CGFloat],
        baseWidth: CGFloat
    ) -> CGPath? {
        guard points.count >= 2, widthFactors.count == points.count else { return nil }
        let n = points.count

        var tangents: [CGPoint] = []
        tangents.reserveCapacity(n)

        for i in 0..<n {
            let tVec: CGPoint
            if i == 0 {
                tVec = unitVector(from: points[0], to: points[1])
            } else if i == n - 1 {
                tVec = unitVector(from: points[n - 2], to: points[n - 1])
            } else {
                let v1 = unitVector(from: points[i - 1], to: points[i])
                let v2 = unitVector(from: points[i], to: points[i + 1])
                let sum = CGPoint(x: v1.x + v2.x, y: v1.y + v2.y)
                let len = hypot(sum.x, sum.y)
                tVec = len > 0.0001 ? CGPoint(x: sum.x / len, y: sum.y / len) : v2
            }
            tangents.append(tVec)
        }

        var leftEdge: [CGPoint] = []
        var rightEdge: [CGPoint] = []
        leftEdge.reserveCapacity(n)
        rightEdge.reserveCapacity(n)

        let minHalfWidth: CGFloat = 0.65

        for i in 0..<n {
            let r = max(minHalfWidth, 0.5 * baseWidth * widthFactors[i])
            let t = tangents[i]
            let normal = CGPoint(x: -t.y, y: t.x)
            leftEdge.append(CGPoint(x: points[i].x + normal.x * r, y: points[i].y + normal.y * r))
            rightEdge.append(CGPoint(x: points[i].x - normal.x * r, y: points[i].y - normal.y * r))
        }

        let path = CGMutablePath()
        let capSteps = 8

        // 始点ラウンドキャップ（R_0 -> -T_0 -> L_0）
        let r0 = max(minHalfWidth, 0.5 * baseWidth * widthFactors[0])
        let t0 = tangents[0]
        let n0 = CGPoint(x: -t0.y, y: t0.x)
        path.move(to: rightEdge[0])
        for step in 1...capSteps {
            let theta = CGFloat(step) / CGFloat(capSteps) * .pi
            let c = -cos(theta)
            let s = -sin(theta)
            let pt = CGPoint(
                x: points[0].x + r0 * (c * n0.x + s * t0.x),
                y: points[0].y + r0 * (c * n0.y + s * t0.y)
            )
            path.addLine(to: pt)
        }

        // 左エッジ（手前 -> 奥）
        for i in 1..<n {
            path.addLine(to: leftEdge[i])
        }

        // 先端シャープラウンドキャップ（L_{n-1} -> +T_{n-1} -> R_{n-1}）
        let rEnd = max(minHalfWidth, 0.5 * baseWidth * widthFactors[n - 1])
        let tEnd = tangents[n - 1]
        let nEnd = CGPoint(x: -tEnd.y, y: tEnd.x)
        for step in 1...capSteps {
            let theta = CGFloat(step) / CGFloat(capSteps) * .pi
            let c = cos(theta)
            let s = sin(theta)
            let pt = CGPoint(
                x: points[n - 1].x + rEnd * (c * nEnd.x + s * tEnd.x),
                y: points[n - 1].y + rEnd * (c * nEnd.y + s * tEnd.y)
            )
            path.addLine(to: pt)
        }

        // 右エッジ（奥 -> 手前）
        for i in stride(from: n - 2, through: 0, by: -1) {
            path.addLine(to: rightEdge[i])
        }

        path.closeSubpath()
        return path
    }

    static func buildCoreAnimationLayers(
        normalizedPoints: [CGPoint],
        renderSize: CGSize,
        beginTime: CFTimeInterval,
        totalDuration: CFTimeInterval
    ) -> (layer: CALayer, climbDuration: Double, dropBubbleTimeFraction: Double) {
        let container = CALayer()
        container.frame = CGRect(origin: .zero, size: renderSize)
        container.shadowColor = broadcastGlowUIColor.cgColor
        container.shadowOpacity = 0.20
        container.shadowRadius = max(3.0, min(renderSize.width, renderSize.height) * 0.0038)
        container.shadowOffset = .zero

        guard normalizedPoints.count >= 2 else {
            return (container, 0.2, 0.7)
        }

        let rawApexIdx = apexIndex(in: normalizedPoints)
        // mappedRaw は renderSize を掛けたレンダーピクセル座標系
        let mappedRaw = normalizedPoints.map {
            CGPoint(x: $0.x * renderSize.width, y: (1.0 - $0.y) * renderSize.height)
        }
        let dedup = deduplicatedPointsAndApex(
            pixelPoints: mappedRaw,
            apexIndex: rawApexIdx,
            minDistancePx: 0.5
        )
        let pts = dedup.points
        let apexIdx = min(max(1, dedup.apexIndex), max(1, pts.count - 1))
        guard pts.count >= 2 else {
            return (container, 0.2, 0.7)
        }

        let baseWidth = startWidth(for: renderSize)
        let factors = widthFactors(for: pts, apexIndex: apexIdx, isSimulated: true)

        // 上昇フェーズ（インパクト直後の鋭いレーザー直進：全体の36%の時間で一気に頂点へ到達）
        let climbFraction = 0.36
        let climbDuration = max(0.22, totalDuration * climbFraction)
        let descentDuration = max(0.25, totalDuration * (1.0 - climbFraction))

        // 1. 上昇レーザー円錐レイヤー（0 ... apexIdx）：根元の半透明オレンジ -> 頂点の濃いクリムゾンレッド
        let climbPts = Array(pts[0...apexIdx])
        let climbFactors = Array(factors[0...apexIdx])
        if climbPts.count >= 2,
           let climbRibbonPath = cgPath(points: climbPts, widthFactors: climbFactors, baseWidth: baseWidth) {
            let climbRibbonShape = CAShapeLayer()
            climbRibbonShape.frame = container.bounds
            climbRibbonShape.path = climbRibbonPath
            climbRibbonShape.fillColor = UIColor.white.cgColor

            let climbGradient = CAGradientLayer()
            climbGradient.frame = container.bounds
            climbGradient.colors = gradientCGColors
            climbGradient.locations = gradientLocations
            let safeW = max(1.0, renderSize.width)
            let safeH = max(1.0, renderSize.height)
            let startUnit = CGPoint(
                x: min(1.0, max(0.0, climbPts[0].x / safeW)),
                y: min(1.0, max(0.0, climbPts[0].y / safeH))
            )
            let endUnit = CGPoint(
                x: min(1.0, max(0.0, climbPts[climbPts.count - 1].x / safeW)),
                y: min(1.0, max(0.0, climbPts[climbPts.count - 1].y / safeH))
            )
            climbGradient.startPoint = startUnit
            climbGradient.endPoint = endUnit
            climbGradient.mask = climbRibbonShape

            let climbRevealWrapper = CALayer()
            climbRevealWrapper.frame = container.bounds
            climbRevealWrapper.addSublayer(climbGradient)

            let climbCenterPath = UIBezierPath()
            climbCenterPath.move(to: climbPts[0])
            for p in climbPts.dropFirst() { climbCenterPath.addLine(to: p) }

            let climbMask = CAShapeLayer()
            climbMask.frame = container.bounds
            climbMask.path = climbCenterPath.cgPath
            climbMask.fillColor = UIColor.clear.cgColor
            climbMask.strokeColor = UIColor.white.cgColor
            climbMask.lineWidth = baseWidth * 1.45
            climbMask.lineCap = .round
            climbMask.lineJoin = .round
            climbMask.strokeEnd = 0.0

            let climbAnim = CAKeyframeAnimation(keyPath: "strokeEnd")
            climbAnim.values = [0.0, 1.0]
            climbAnim.keyTimes = [0.0, 1.0]
            climbAnim.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.08, 0.88, 0.25, 1.0)]
            climbAnim.duration = climbDuration
            climbAnim.beginTime = AVCoreAnimationBeginTimeAtZero + max(0.001, beginTime)
            climbAnim.isRemovedOnCompletion = false
            climbAnim.fillMode = .both
            climbMask.add(climbAnim, forKey: "revealClimb")

            climbRevealWrapper.mask = climbMask
            container.addSublayer(climbRevealWrapper)
        }

        // 2. 頂点ヘアピン〜遠方フェアウェイ落下レイヤー（apexIdx ... end）
        // 上昇レイヤーと分離することで、頂点付近のタイトな折り返しでもマスク干渉（先回り表示）を完全に防ぐ
        if apexIdx < pts.count - 1 {
            let descentPts = Array(pts[apexIdx..<pts.count])
            let descentFactors = Array(factors[apexIdx..<factors.count])
            if descentPts.count >= 2,
               let descentRibbonPath = cgPath(points: descentPts, widthFactors: descentFactors, baseWidth: baseWidth) {
                let descentRibbon = CAShapeLayer()
                descentRibbon.frame = container.bounds
                descentRibbon.path = descentRibbonPath
                descentRibbon.fillColor = broadcastScarletUIColor.cgColor

                let descentCenterPath = UIBezierPath()
                descentCenterPath.move(to: descentPts[0])
                for p in descentPts.dropFirst() { descentCenterPath.addLine(to: p) }

                let descentMask = CAShapeLayer()
                descentMask.frame = container.bounds
                descentMask.path = descentCenterPath.cgPath
                descentMask.fillColor = UIColor.clear.cgColor
                descentMask.strokeColor = UIColor.white.cgColor
                descentMask.lineWidth = max(6.0, baseWidth * 0.42)
                descentMask.lineCap = .round
                descentMask.lineJoin = .round
                descentMask.strokeEnd = 0.0

                let descentAnim = CAKeyframeAnimation(keyPath: "strokeEnd")
                descentAnim.values = [0.0, 1.0]
                descentAnim.keyTimes = [0.0, 1.0]
                descentAnim.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.22, 0.08, 0.35, 1.0)]
                descentAnim.duration = descentDuration
                descentAnim.beginTime = AVCoreAnimationBeginTimeAtZero + max(0.001, beginTime) + climbDuration
                descentAnim.isRemovedOnCompletion = false
                descentAnim.fillMode = .both
                descentMask.add(descentAnim, forKey: "revealDescent")

                descentRibbon.mask = descentMask
                container.addSublayer(descentRibbon)
            }
        }

        return (container, climbDuration, 0.78)
    }

    private static func unitVector(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 0.0001 else { return CGPoint(x: 0.0, y: -1.0) }
        return CGPoint(x: dx / len, y: dy / len)
    }
}

struct TracerOverlayGlow: View {
    let pointsNormalized: [CGPoint]
    let color: Color
    let opacity: Double
    let width: Double

    let glowWidth: Double
    let glowOpacity: Double
    let glowBlur: Double

    var revealProgress: CGFloat = 1.0
    var isSimulatedTrajectory: Bool = true

    var body: some View {
        GeometryReader { _ in
            Canvas { context, size in
                guard pointsNormalized.count >= 2, revealProgress > 0.001 else { return }

                let rawApexIdx = TaperedTracerRibbon.apexIndex(in: pointsNormalized)
                // mappedRaw は Canvas の描画サイズを掛けたポイント（ピクセル）座標系
                let mappedRaw = pointsNormalized.map {
                    CGPoint(x: $0.x * size.width, y: $0.y * size.height)
                }
                let dedup = TaperedTracerRibbon.deduplicatedPointsAndApex(
                    pixelPoints: mappedRaw,
                    apexIndex: rawApexIdx,
                    minDistancePx: 0.4
                )
                guard dedup.points.count >= 2 else { return }

                let baseWidth = TaperedTracerRibbon.startWidth(for: size)
                let fullFactors = TaperedTracerRibbon.widthFactors(
                    for: dedup.points,
                    apexIndex: dedup.apexIndex,
                    isSimulated: isSimulatedTrajectory
                )
                let sliced = TaperedTracerRibbon.slicedPointsAndFactors(
                    points: dedup.points,
                    widthFactors: fullFactors,
                    progress: revealProgress
                )
                guard sliced.points.count >= 2,
                      let cgRibbon = TaperedTracerRibbon.cgPath(
                          points: sliced.points,
                          widthFactors: sliced.factors,
                          baseWidth: baseWidth
                      ) else {
                    return
                }

                let ribbonPath = Path(cgRibbon)
                let startPt = dedup.points[0]
                let apexPt = dedup.points[min(max(0, dedup.apexIndex), dedup.points.count - 1)]
                let gradientEndPt = hypot(apexPt.x - startPt.x, apexPt.y - startPt.y) > 4.0
                    ? apexPt
                    : (sliced.points.last ?? startPt)

                let broadcastGradient = Gradient(stops: TaperedTracerRibbon.swiftUIGradientStops)
                let ribbonShading = GraphicsContext.Shading.linearGradient(
                    broadcastGradient,
                    startPoint: startPt,
                    endPoint: gradientEndPt
                )

                // 外側の控えめなグロー（手本動画のように実写へ自然に馴染む輪郭）
                let subtleGlowOpacity = min(glowOpacity, 0.24)
                if subtleGlowOpacity > 0.01 && glowBlur > 0.1 {
                    context.drawLayer { layer in
                        layer.opacity = opacity * subtleGlowOpacity
                        layer.addFilter(.blur(radius: max(2.0, glowBlur * 0.72)))
                        layer.fill(ribbonPath, with: ribbonShading)
                    }
                }

                // 遠近テーパー付き3Dレーザーリボン本体（根元の半透明オレンジ -> 頂点・着弾の濃いクリムゾンレッド）
                context.drawLayer { layer in
                    layer.opacity = opacity
                    layer.fill(ribbonPath, with: ribbonShading)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
