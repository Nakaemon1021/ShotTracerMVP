//
//  VideoRegressionTests.swift
//  ShotTracerMVPTests
//

import Foundation
import Testing
import CoreGraphics
import CoreMedia
@testable import ShotTracerMVP

struct VideoRegressionTests {

    enum DatasetSplit: String, Codable, CaseIterable, Sendable {
        case tune
        case eval
    }

    enum CoordinateSpace: String, Codable, Sendable {
        case normalized
        case pixel
    }

    struct GroundTruthPoint: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
    }

    struct GroundTruthFlightSample: Codable, Equatable, Sendable {
        let frame: Int?
        let timeSeconds: Double?
        let x: Double
        let y: Double

        init(frame: Int? = nil, timeSeconds: Double? = nil, x: Double, y: Double) {
            self.frame = frame
            self.timeSeconds = timeSeconds
            self.x = x
            self.y = y
        }
    }

    struct VideoGroundTruth: Codable, Equatable, Sendable {
        let startPoint: GroundTruthPoint
        let flightPoints: [GroundTruthFlightSample]
        let hasShot: Bool
        let isNegative: Bool
        let split: DatasetSplit
        let club: String
        let coordinateSpace: CoordinateSpace

        enum CodingKeys: String, CodingKey {
            case startPoint
            case flightPoints
            case hasShot
            case isNegative
            case split
            case club
            case coordinateSpace
        }

        init(
            startPoint: GroundTruthPoint,
            flightPoints: [GroundTruthFlightSample] = [],
            hasShot: Bool,
            isNegative: Bool? = nil,
            split: DatasetSplit,
            club: String = "7I",
            coordinateSpace: CoordinateSpace = .normalized
        ) {
            self.startPoint = startPoint
            self.flightPoints = flightPoints
            self.hasShot = hasShot
            self.isNegative = isNegative ?? (!hasShot)
            self.split = split
            self.club = club
            self.coordinateSpace = coordinateSpace
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.startPoint = try container.decodeIfPresent(GroundTruthPoint.self, forKey: .startPoint)
                ?? GroundTruthPoint(x: 0.5, y: 0.72)
            self.flightPoints = try container.decodeIfPresent([GroundTruthFlightSample].self, forKey: .flightPoints) ?? []
            let decodedHasShot = try container.decode(Bool.self, forKey: .hasShot)
            self.hasShot = decodedHasShot
            self.isNegative = try container.decodeIfPresent(Bool.self, forKey: .isNegative) ?? (!decodedHasShot)
            self.split = try container.decodeIfPresent(DatasetSplit.self, forKey: .split) ?? .eval
            self.club = try container.decodeIfPresent(String.self, forKey: .club) ?? "7I"
            self.coordinateSpace = try container.decodeIfPresent(CoordinateSpace.self, forKey: .coordinateSpace) ?? .normalized
        }

        var isPositiveShotCase: Bool {
            hasShot && !isNegative
        }
    }

    struct VideoCaseEvaluation: Equatable, Sendable {
        let videoName: String
        let split: DatasetSplit
        let hasShot: Bool
        let isNegative: Bool
        let isShotDetected: Bool
        let trajectoryErrorPx: Double?
        let trackedFrameCount: Int
        let processingTimeSeconds: Double
        let detectionRoute: String
    }

    struct AggregateMetrics: Equatable, Sendable {
        let label: String
        let totalVideos: Int
        let positiveVideos: Int
        let negativeVideos: Int
        let shotDetectionSuccessRate: Double?
        let falsePositiveRate: Double?
        let meanTrajectoryErrorPx: Double?
        let meanTrackedFrameCount: Double
        let meanProcessingTimeSeconds: Double
        let totalProcessingTimeSeconds: Double
    }

    private static let supportedVideoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    static func resolveVideoDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        for key in ["TEST_VIDEO_DIR", "TEST_RUNNER_TEST_VIDEO_DIR"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            }
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("TestVideos", isDirectory: true)
    }

    static func discoverVideoURLs(in directoryURL: URL) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path),
              let contents = try? fm.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return contents
            .filter { supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func hasConfiguredTestVideos() -> Bool {
        let dir = resolveVideoDirectoryURL()
        return !discoverVideoURLs(in: dir).isEmpty
    }

    static func evaluateSingleCase(
        videoName: String,
        groundTruth: VideoGroundTruth,
        output: VideoAnalyzer.Output
    ) -> VideoCaseEvaluation {
        // インパクト起点(index 0)および合成補間点(isSynthetic)を除いた実測追跡フレーム数
        let measuredFlightPoints = output.trajectory.dropFirst().filter { !$0.isSynthetic }
        let trackedFrames = measuredFlightPoints.count

        let errorPx: Double?
        if groundTruth.isPositiveShotCase,
           output.isShotDetected,
           !groundTruth.flightPoints.isEmpty,
           !measuredFlightPoints.isEmpty,
           output.orientedVideoSize.width > 0,
           output.orientedVideoSize.height > 0 {
            errorPx = computeTrajectoryMeanErrorPx(
                groundTruthSamples: groundTruth.flightPoints,
                coordinateSpace: groundTruth.coordinateSpace,
                predictedTrajectory: output.trajectory.filter { !$0.isSynthetic },
                nominalFPS: max(1.0, output.nominalFPS),
                videoSize: output.orientedVideoSize
            )
        } else {
            errorPx = nil
        }

        return VideoCaseEvaluation(
            videoName: videoName,
            split: groundTruth.split,
            hasShot: groundTruth.hasShot,
            isNegative: groundTruth.isNegative,
            isShotDetected: output.isShotDetected,
            trajectoryErrorPx: errorPx,
            trackedFrameCount: trackedFrames,
            processingTimeSeconds: output.processingTimeSeconds,
            detectionRoute: output.detectionRoute ?? "none"
        )
    }

    static func computeTrajectoryMeanErrorPx(
        groundTruthSamples: [GroundTruthFlightSample],
        coordinateSpace: CoordinateSpace,
        predictedTrajectory: [VideoAnalyzer.TimedPoint],
        nominalFPS: Double,
        videoSize: CGSize
    ) -> Double? {
        guard !groundTruthSamples.isEmpty,
              !predictedTrajectory.isEmpty,
              videoSize.width > 0,
              videoSize.height > 0 else {
            return nil
        }

        let sortedPred = predictedTrajectory.sorted {
            $0.presentationTimeSeconds < $1.presentationTimeSeconds
        }

        func interpolatedNormalizedPoint(at targetTime: Double?) -> CGPoint {
            guard let targetTime, sortedPred.count >= 2 else {
                return sortedPred.last!.point
            }
            if targetTime <= sortedPred.first!.presentationTimeSeconds {
                return sortedPred.first!.point
            }
            if targetTime >= sortedPred.last!.presentationTimeSeconds {
                return sortedPred.last!.point
            }
            for i in 0..<(sortedPred.count - 1) {
                let a = sortedPred[i]
                let b = sortedPred[i + 1]
                let tA = a.presentationTimeSeconds
                let tB = b.presentationTimeSeconds
                if targetTime >= tA && targetTime <= tB {
                    let span = max(tB - tA, 1e-6)
                    let frac = CGFloat((targetTime - tA) / span)
                    return CGPoint(
                        x: a.point.x + (b.point.x - a.point.x) * frac,
                        y: a.point.y + (b.point.y - a.point.y) * frac
                    )
                }
            }
            return sortedPred.last!.point
        }

        var pixelErrors: [Double] = []
        pixelErrors.reserveCapacity(groundTruthSamples.count)

        for gt in groundTruthSamples {
            let gtTime: Double?
            if let explicitSecs = gt.timeSeconds {
                gtTime = explicitSecs
            } else if let frame = gt.frame {
                gtTime = Double(frame) / max(nominalFPS, 1.0)
            } else {
                gtTime = nil
            }

            let gtPixelX: Double
            let gtPixelY: Double
            let usesPixel = (coordinateSpace == .pixel) || gt.x > 1.05 || gt.y > 1.05
            if usesPixel {
                gtPixelX = gt.x
                gtPixelY = gt.y
            } else {
                gtPixelX = gt.x * Double(videoSize.width)
                gtPixelY = gt.y * Double(videoSize.height)
            }

            if let gtTime {
                let predNorm = interpolatedNormalizedPoint(at: gtTime)
                let predPixelX = Double(predNorm.x * videoSize.width)
                let predPixelY = Double(predNorm.y * videoSize.height)
                pixelErrors.append(hypot(predPixelX - gtPixelX, predPixelY - gtPixelY))
            } else {
                let nearestErr = sortedPred.map { sample -> Double in
                    let px = Double(sample.point.x * videoSize.width)
                    let py = Double(sample.point.y * videoSize.height)
                    return hypot(px - gtPixelX, py - gtPixelY)
                }.min() ?? 0.0
                pixelErrors.append(nearestErr)
            }
        }

        guard !pixelErrors.isEmpty else { return nil }
        return pixelErrors.reduce(0.0, +) / Double(pixelErrors.count)
    }

    static func aggregate(
        label: String,
        cases: [VideoCaseEvaluation]
    ) -> AggregateMetrics {
        let positives = cases.filter { $0.hasShot && !$0.isNegative }
        let negatives = cases.filter { $0.isNegative || !$0.hasShot }

        let detectionRate: Double? = positives.isEmpty
            ? nil
            : Double(positives.filter(\.isShotDetected).count) / Double(positives.count)

        let fpRate: Double? = negatives.isEmpty
            ? nil
            : Double(negatives.filter(\.isShotDetected).count) / Double(negatives.count)

        let validErrors = cases.compactMap(\.trajectoryErrorPx)
        let meanErrorPx: Double? = validErrors.isEmpty
            ? nil
            : validErrors.reduce(0.0, +) / Double(validErrors.count)

        let detectedPositives = positives.filter(\.isShotDetected)
        let meanTracked: Double = detectedPositives.isEmpty
            ? (cases.isEmpty ? 0.0 : Double(cases.map(\.trackedFrameCount).reduce(0, +)) / Double(cases.count))
            : Double(detectedPositives.map(\.trackedFrameCount).reduce(0, +)) / Double(detectedPositives.count)

        let totalTime = cases.map(\.processingTimeSeconds).reduce(0.0, +)
        let meanTime = cases.isEmpty ? 0.0 : totalTime / Double(cases.count)

        return AggregateMetrics(
            label: label,
            totalVideos: cases.count,
            positiveVideos: positives.count,
            negativeVideos: negatives.count,
            shotDetectionSuccessRate: detectionRate,
            falsePositiveRate: fpRate,
            meanTrajectoryErrorPx: meanErrorPx,
            meanTrackedFrameCount: meanTracked,
            meanProcessingTimeSeconds: meanTime,
            totalProcessingTimeSeconds: totalTime
        )
    }

    static func buildCSVString(
        cases: [VideoCaseEvaluation],
        summaries: [AggregateMetrics]
    ) -> String {
        func fmtOpt(_ value: Double?, digits: Int = 4) -> String {
            guard let value else { return "" }
            return String(format: "%.\(digits)f", value)
        }
        func csvEscape(_ raw: String) -> String {
            if raw.contains(",") || raw.contains("\"") || raw.contains("\n") {
                return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return raw
        }

        var lines: [String] = [
            "record_type,name,split,has_shot,is_negative,detected,shot_detection_rate,false_positive_rate,trajectory_error_px,tracked_frame_count,processing_time_sec,route"
        ]

        for item in cases {
            lines.append([
                "CASE",
                csvEscape(item.videoName),
                item.split.rawValue,
                item.hasShot ? "true" : "false",
                item.isNegative ? "true" : "false",
                item.isShotDetected ? "true" : "false",
                "",
                "",
                fmtOpt(item.trajectoryErrorPx, digits: 2),
                "\(item.trackedFrameCount)",
                String(format: "%.4f", item.processingTimeSeconds),
                csvEscape(item.detectionRoute)
            ].joined(separator: ","))
        }

        for summary in summaries {
            lines.append([
                "SUMMARY",
                csvEscape(summary.label),
                summary.label.lowercased(),
                "",
                "",
                "",
                fmtOpt(summary.shotDetectionSuccessRate, digits: 4),
                fmtOpt(summary.falsePositiveRate, digits: 4),
                fmtOpt(summary.meanTrajectoryErrorPx, digits: 2),
                String(format: "%.2f", summary.meanTrackedFrameCount),
                String(format: "%.4f", summary.meanProcessingTimeSeconds),
                ""
            ].joined(separator: ","))
        }

        return lines.joined(separator: "\n") + "\n"
    }

    @discardableResult
    static func writeCSVReport(
        csvContent: String,
        preferredDirectoryURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        for key in ["TEST_VIDEO_CSV_PATH", "TEST_RUNNER_TEST_VIDEO_CSV_PATH"] {
            if let explicitPath = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitPath.isEmpty {
                let explicitURL = URL(fileURLWithPath: (explicitPath as NSString).expandingTildeInPath)
                try FileManager.default.createDirectory(
                    at: explicitURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try csvContent.write(to: explicitURL, atomically: true, encoding: .utf8)
                return explicitURL
            }
        }

        let candidateInVideoDir = preferredDirectoryURL.appendingPathComponent("video_regression_results.csv")
        do {
            try FileManager.default.createDirectory(at: preferredDirectoryURL, withIntermediateDirectories: true)
            try csvContent.write(to: candidateInVideoDir, atomically: true, encoding: .utf8)
            return candidateInVideoDir
        } catch {
            let fallbackDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShotTracerRegression", isDirectory: true)
            try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
            let fallbackURL = fallbackDir.appendingPathComponent("video_regression_results.csv")
            try csvContent.write(to: fallbackURL, atomically: true, encoding: .utf8)
            return fallbackURL
        }
    }

    static func resolveAnalyzerConfig(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        override: AnalyzerConfig? = nil
    ) throws -> AnalyzerConfig {
        if let override {
            return override
        }
        for key in ["ANALYZER_CONFIG_JSON", "TEST_RUNNER_ANALYZER_CONFIG_JSON"] {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            let data: Data
            if raw.hasPrefix("{") {
                data = Data(raw.utf8)
            } else {
                let fileURL = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
                data = try Data(contentsOf: fileURL)
            }
            return try AnalyzerConfig.decodeJSON(from: data)
        }
        return .default
    }

    static func makeAnalyzerInput(
        videoURL: URL,
        groundTruth: VideoGroundTruth,
        config: AnalyzerConfig = .default
    ) -> VideoAnalyzer.Input {
        VideoAnalyzer.Input(
            videoURL: videoURL,
            startPointNormalized: CGPoint(x: groundTruth.startPoint.x, y: groundTruth.startPoint.y),
            club: groundTruth.club,
            interFrameYieldNanoseconds: 0,
            config: config
        )
    }

    struct AutoVsManualShotSample: Sendable {
        let club: String
        let trajectory: [VideoAnalyzer.TimedPoint]
        let nominalFPS: Double
        let isPortraitSpace: Bool
    }

    /// 検出された軌跡サンプル群に対して手動クラブ指定と「Auto」の双方で3D弾道推定を実行し、差分を集計する。
    static func evaluateAutoVsManualClubComparison(
        samples: [AutoVsManualShotSample],
        clubBandConfig: AnalyzerConfig.ClubBandClassification = .default,
        isSyntheticSubstitute: Bool = false
    ) -> AutoVsManualClubComparison? {
        guard !samples.isEmpty else { return nil }

        var bandMatches = 0
        var bandComparableCount = 0
        var fallbackCount = 0
        var confidences: [Double] = []
        var carryDiffs: [Double] = []
        var speedDiffs: [Double] = []
        var launchDiffs: [Double] = []
        var evaluatedCount = 0

        for sample in samples {
            guard sample.trajectory.count >= 2 else { continue }
            let points = sample.trajectory.map(\.point)
            let rawTimes = sample.trajectory.map(\.presentationTimeSeconds)
            let t0 = rawTimes.first ?? 0.0
            let relTimes = rawTimes.map { max(0.0, $0 - t0) }
            let duration = max(
                1.0 / max(1.0, sample.nominalFPS),
                relTimes.last ?? (Double(points.count - 1) / max(1.0, sample.nominalFPS))
            )
            let usesSynthetic = sample.trajectory.contains(where: \.isSynthetic)

            let manualSim = MeasurementViewModel.simulate3DLaserTrajectory(
                .init(
                    measuredPoints: points,
                    measuredDurationSeconds: duration,
                    club: sample.club,
                    isPortraitSpace: sample.isPortraitSpace,
                    sampleTimesSeconds: relTimes,
                    isSyntheticFallback: usesSynthetic,
                    clubBandConfig: clubBandConfig
                )
            )
            let autoSim = MeasurementViewModel.simulate3DLaserTrajectory(
                .init(
                    measuredPoints: points,
                    measuredDurationSeconds: duration,
                    club: MeasurementViewModel.autoClubOption,
                    isPortraitSpace: sample.isPortraitSpace,
                    sampleTimesSeconds: relTimes,
                    isSyntheticFallback: usesSynthetic,
                    clubBandConfig: clubBandConfig
                )
            )

            evaluatedCount += 1
            carryDiffs.append(abs(autoSim.metrics.carryYards - manualSim.metrics.carryYards))
            speedDiffs.append(abs(autoSim.metrics.ballSpeedMS - manualSim.metrics.ballSpeedMS))
            launchDiffs.append(abs(autoSim.metrics.launchDeg - manualSim.metrics.launchDeg))

            if let resolution = autoSim.clubBandResolution {
                confidences.append(resolution.confidence)
                if resolution.usedWideFallback {
                    fallbackCount += 1
                }
                if let expectedBand = ClubBand.expectedBand(forClub: sample.club) {
                    bandComparableCount += 1
                    if resolution.resolvedBand == expectedBand {
                        bandMatches += 1
                    }
                }
            }
        }

        guard evaluatedCount > 0 else { return nil }
        let denom = Double(evaluatedCount)
        return AutoVsManualClubComparison(
            comparedShotCount: evaluatedCount,
            clubBandMatchRate: bandComparableCount > 0
                ? Double(bandMatches) / Double(bandComparableCount)
                : nil,
            fallbackRate: Double(fallbackCount) / denom,
            meanClubBandConfidence: confidences.isEmpty
                ? nil
                : confidences.reduce(0.0, +) / Double(confidences.count),
            meanAbsCarryDiffYards: carryDiffs.reduce(0.0, +) / denom,
            meanAbsBallSpeedDiffMS: speedDiffs.reduce(0.0, +) / denom,
            meanAbsLaunchDiffDeg: launchDiffs.reduce(0.0, +) / denom,
            isSyntheticSubstitute: isSyntheticSubstitute
        )
    }

    static func runVideoRegressionBenchmark(
        videoDirectoryURL: URL? = nil,
        configOverride: AnalyzerConfig? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        let videoDir = videoDirectoryURL ?? Self.resolveVideoDirectoryURL(environment: environment)
        let videoURLs = Self.discoverVideoURLs(in: videoDir)
        // 動画が無い場合は「評価動画なし（スキップ）」を明示して終了する（成功と誤認させない）
        guard !videoURLs.isEmpty else {
            Self.reportSkippedBecauseNoVideos(directoryURL: videoDir)
            return
        }

        let config = try Self.resolveAnalyzerConfig(environment: environment, override: configOverride)
        if config != .default {
            print("⚙️ [VideoRegressionTests] Using overridden AnalyzerConfig")
        }

        let analyzer = VideoAnalyzer()
        let decoder = JSONDecoder()
        var evaluations: [VideoCaseEvaluation] = []
        var evalAutoVsManualSamples: [AutoVsManualShotSample] = []

        for videoURL in videoURLs {
            let jsonURL = videoURL.deletingPathExtension().appendingPathExtension("json")
            guard FileManager.default.fileExists(atPath: jsonURL.path) else {
                Issue.record("正解JSONが見つかりません: \(jsonURL.path)")
                continue
            }
            let jsonData = try Data(contentsOf: jsonURL)
            let gt = try decoder.decode(VideoGroundTruth.self, from: jsonData)

            let input = Self.makeAnalyzerInput(videoURL: videoURL, groundTruth: gt, config: config)
            let output = try await analyzer.analyze(input)
            let eval = Self.evaluateSingleCase(
                videoName: videoURL.lastPathComponent,
                groundTruth: gt,
                output: output
            )
            evaluations.append(eval)

            let trajSummary = output.trajectory.map {
                String(
                    format: "(t=%.4f,x=%.4f,y=%.4f%@)",
                    $0.presentationTimeSeconds,
                    $0.point.x,
                    $0.point.y,
                    $0.isSynthetic ? ",syn" : ""
                )
            }.joined(separator: " -> ")
            print(
                String(
                    format: "🎬 [VideoRegressionTests] %@ detected=%@ route=%@ shotTime=%.4fs tracked=%d errPx=%@ proc=%.3fs traj=[%@]",
                    videoURL.lastPathComponent,
                    output.isShotDetected ? "true" : "false",
                    output.detectionRoute ?? "none",
                    output.shotTimeSeconds,
                    eval.trackedFrameCount,
                    eval.trajectoryErrorPx.map { String(format: "%.2f", $0) } ?? "nil",
                    output.processingTimeSeconds,
                    trajSummary
                )
            )

            if gt.split == .eval,
               gt.isPositiveShotCase,
               output.isShotDetected,
               output.trajectory.count >= 2 {
                let isPortrait = output.orientedVideoSize.height > output.orientedVideoSize.width
                let shotSample = AutoVsManualShotSample(
                    club: gt.club,
                    trajectory: output.trajectory,
                    nominalFPS: max(1.0, output.nominalFPS),
                    isPortraitSpace: isPortrait
                )
                evalAutoVsManualSamples.append(shotSample)

                if let singleComp = Self.evaluateAutoVsManualClubComparison(
                    samples: [shotSample],
                    clubBandConfig: config.clubBand,
                    isSyntheticSubstitute: false
                ) {
                    print(
                        String(
                            format: "🏌️ [ClubBand AutoVsManual] %@ club=%@ bandMatch=%@ fallbackRate=%.2f conf=%@ |Δcarry|=%.2fyd |Δspeed|=%.2fm/s |Δlaunch|=%.2f°",
                            videoURL.lastPathComponent,
                            gt.club,
                            singleComp.clubBandMatchRate.map { String(format: "%.2f", $0) } ?? "N/A(unmapped-club)",
                            singleComp.fallbackRate ?? 0.0,
                            singleComp.meanClubBandConfidence.map { String(format: "%.3f", $0) } ?? "nil",
                            singleComp.meanAbsCarryDiffYards ?? 0.0,
                            singleComp.meanAbsBallSpeedDiffMS ?? 0.0,
                            singleComp.meanAbsLaunchDiffDeg ?? 0.0
                        )
                    )
                }
            }
        }

        let allSummary = Self.aggregate(label: "ALL", cases: evaluations)
        let tuneSummary = Self.aggregate(
            label: "TUNE",
            cases: evaluations.filter { $0.split == .tune }
        )
        let evalSummary = Self.aggregate(
            label: "EVAL",
            cases: evaluations.filter { $0.split == .eval }
        )

        let csv = Self.buildCSVString(
            cases: evaluations,
            summaries: [allSummary, tuneSummary, evalSummary]
        )
        let csvURL = try Self.writeCSVReport(
            csvContent: csv,
            preferredDirectoryURL: videoDir,
            environment: environment
        )
        print("📊 [VideoRegressionTests] CSV report written to: \(csvURL.path)")
        #expect(FileManager.default.fileExists(atPath: csvURL.path))

        let autoVsManual = Self.evaluateAutoVsManualClubComparison(
            samples: evalAutoVsManualSamples,
            clubBandConfig: config.clubBand,
            isSyntheticSubstitute: false
        )

        // eval split のみをベースラインと比較する（UPDATE_BASELINE=1 なら更新）
        try Self.processBaseline(
            evalSummary: evalSummary,
            videoDirectoryURL: videoDir,
            autoVsManualClubComparison: autoVsManual,
            environment: environment
        )
    }

    @Test func runVideoRegressionBenchmark() async throws {
        try await Self.runVideoRegressionBenchmark()
    }

    @Test func groundTruthDecodingMetricsCalculationAndCSVExport() throws {
        let sampleJSON = """
        {
          "startPoint": { "x": 0.6438, "y": 0.8600 },
          "flightPoints": [
            { "frame": 3, "x": 0.6414, "y": 0.5900 },
            { "frame": 5, "x": 0.6400, "y": 0.5200 }
          ],
          "hasShot": true,
          "isNegative": false,
          "split": "eval",
          "club": "7I"
        }
        """
        let gtPos = try JSONDecoder().decode(VideoGroundTruth.self, from: Data(sampleJSON.utf8))
        #expect(gtPos.isPositiveShotCase == true)
        #expect(gtPos.split == .eval)
        #expect(gtPos.club == "7I")
        #expect(gtPos.flightPoints.count == 2)

        let posOutput = VideoAnalyzer.Output(
            trajectory: [
                .init(point: CGPoint(x: 0.6438, y: 0.8600), presentationTime: CMTime(seconds: 0.0, preferredTimescale: 600)),
                .init(point: CGPoint(x: 0.6414, y: 0.5900), presentationTime: CMTime(seconds: 3.0 / 60.0, preferredTimescale: 600)),
                .init(point: CGPoint(x: 0.6420, y: 0.5200), presentationTime: CMTime(seconds: 5.0 / 60.0, preferredTimescale: 600))
            ],
            isShotDetected: true,
            diagnosticLogs: ["test-log"],
            processingTimeSeconds: 0.42,
            shotTimeSeconds: 0.0,
            nominalFPS: 60.0,
            orientedVideoSize: CGSize(width: 1000, height: 2000),
            detectionRoute: "imported-flight-confirmed(DIFF)"
        )
        let evalPos = Self.evaluateSingleCase(videoName: "shot_eval_01.mp4", groundTruth: gtPos, output: posOutput)
        #expect(evalPos.isShotDetected == true)
        #expect(evalPos.trackedFrameCount == 2)
        // frame 3: 0px誤差, frame 5: dx=0.002 * 1000px = 2.0px -> 平均 1.0px
        #expect(evalPos.trajectoryErrorPx != nil)
        if let err = evalPos.trajectoryErrorPx {
            #expect(abs(err - 1.0) < 0.01)
        }

        let gtNeg = VideoGroundTruth(
            startPoint: .init(x: 0.5, y: 0.8),
            hasShot: false,
            isNegative: true,
            split: .tune
        )
        let negOutput = VideoAnalyzer.Output(
            trajectory: [],
            isShotDetected: false,
            diagnosticLogs: [],
            processingTimeSeconds: 0.18,
            shotTimeSeconds: 0.0,
            nominalFPS: 60.0,
            orientedVideoSize: CGSize(width: 1080, height: 1920),
            detectionRoute: nil
        )
        let evalNeg = Self.evaluateSingleCase(videoName: "waggle_neg_01.mp4", groundTruth: gtNeg, output: negOutput)

        let summaryAll = Self.aggregate(label: "ALL", cases: [evalPos, evalNeg])
        #expect(summaryAll.shotDetectionSuccessRate == 1.0)
        #expect(summaryAll.falsePositiveRate == 0.0)
        #expect(summaryAll.meanTrackedFrameCount == 2.0)
        #expect(abs(summaryAll.totalProcessingTimeSeconds - 0.60) < 0.0001)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reg_csv_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let csv = Self.buildCSVString(cases: [evalPos, evalNeg], summaries: [summaryAll])
        let writtenURL = try Self.writeCSVReport(csvContent: csv, preferredDirectoryURL: tempDir)
        let readBack = try String(contentsOf: writtenURL, encoding: .utf8)
        #expect(readBack.contains("CASE,shot_eval_01.mp4,eval,true,false,true"))
        #expect(readBack.contains("SUMMARY,ALL,all,,,,1.0000,0.0000,1.00,2.00"))
    }
}
