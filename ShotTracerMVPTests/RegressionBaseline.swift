//
//  RegressionBaseline.swift
//  ShotTracerMVPTests
//
//  動画回帰テストのベースライン（baseline.json）の読み書きと比較ロジック。
//  比較対象は eval split の集計値のみ。判定ロジックは純粋関数にしてあり、動画が無くても単体テストできる。
//

import Foundation
import Testing

/// ベースライン比較の許容値。ここだけを変更すれば判定基準を調整できる。
nonisolated enum RegressionBaselineTolerance {
    /// 検出率の低下がこの値（ポイント。0.05 = 5pt）以上なら失敗。
    static let maxDetectionRateDrop: Double = 0.05
    /// 誤検知率の上昇がこの値（ポイント。0.05 = 5pt）以上なら失敗。
    static let maxFalsePositiveRateIncrease: Double = 0.05
    /// 平均軌跡誤差(px)の悪化率がこの値（0.10 = 10%）以上なら失敗。
    static let maxTrajectoryErrorWorseningRatio: Double = 0.10
    /// 浮動小数点の丸め誤差を吸収するための微小量。
    static let epsilon: Double = 1e-9
}

/// クラブ「Auto」選択時と手動選択（正解クラブ指定）時の推定差分サマリ（baseline.json 記録用）。
nonisolated struct AutoVsManualClubComparison: Codable, Equatable, Sendable {
    var comparedShotCount: Int
    var clubBandMatchRate: Double?
    var fallbackRate: Double?
    var meanClubBandConfidence: Double?
    var meanAbsCarryDiffYards: Double?
    var meanAbsBallSpeedDiffMS: Double?
    var meanAbsLaunchDiffDeg: Double?
    /// 実動画未配置時に合成データで代替算出した場合は true、実動画由来の場合は false。
    var isSyntheticSubstitute: Bool = false
}

/// baseline.json の内容。平均処理時間は記録のみで、判定には使わない。
nonisolated struct RegressionBaseline: Codable, Equatable, Sendable {
    var version: Int = 1
    var generatedAt: String
    var evalVideoCount: Int
    var shotDetectionSuccessRate: Double?
    var falsePositiveRate: Double?
    var meanTrajectoryErrorPx: Double?
    var meanProcessingTimeSeconds: Double
    var autoVsManualClubComparison: AutoVsManualClubComparison? = nil
}

extension VideoRegressionTests {

    static let baselineFileName = "baseline.json"
    static let skippedNoVideosMessage = "評価動画なし（スキップ）"

    // MARK: - 警告出力

    /// 警告を標準出力と Swift Testing の warning として記録する（テストは失敗させない）。
    static func recordWarning(_ message: String) {
        print("⚠️ [VideoRegressionTests] \(message)")
        Issue.record(Comment(rawValue: message), severity: .warning)
    }

    /// 評価動画が無くスキップするときの明示ログ。成功と誤認されないよう「実行していない」旨を残す。
    static func reportSkippedBecauseNoVideos(directoryURL: URL) {
        recordWarning(
            "\(skippedNoVideosMessage): \(directoryURL.path) に動画（mp4/mov/m4v）がありません。"
            + "回帰テストは実行されておらず、このテストの「成功」は検証結果ではありません。"
            + "（環境変数 TEST_VIDEO_DIR で動画フォルダを指定できます）"
        )
    }

    // MARK: - ベースラインの場所と更新指示

    static func isBaselineUpdateRequested(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        for key in ["UPDATE_BASELINE", "TEST_RUNNER_UPDATE_BASELINE"] {
            if environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                return true
            }
        }
        return false
    }

    /// 書き込み先: 動画フォルダ（TEST_VIDEO_DIR 指定時はそのフォルダ、未指定なら TestVideos/）。
    static func baselineWriteURL(videoDirectoryURL: URL) -> URL {
        videoDirectoryURL.appendingPathComponent(baselineFileName)
    }

    /// 読み込み候補（優先順）: 動画フォルダ → TestVideos/（TEST_VIDEO_DIR 指定時のフォールバック）。
    static func baselineReadCandidateURLs(videoDirectoryURL: URL) -> [URL] {
        let defaultDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("TestVideos", isDirectory: true)
        var candidates = [baselineWriteURL(videoDirectoryURL: videoDirectoryURL)]
        let fallback = defaultDir.appendingPathComponent(baselineFileName)
        if fallback.standardizedFileURL.path != candidates[0].standardizedFileURL.path {
            candidates.append(fallback)
        }
        return candidates
    }

    static func loadBaseline(videoDirectoryURL: URL) throws -> (baseline: RegressionBaseline, url: URL)? {
        for url in baselineReadCandidateURLs(videoDirectoryURL: videoDirectoryURL)
        where FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            return (try JSONDecoder().decode(RegressionBaseline.self, from: data), url)
        }
        return nil
    }

    static func makeBaseline(
        from evalSummary: AggregateMetrics,
        autoVsManualClubComparison: AutoVsManualClubComparison? = nil,
        now: Date = Date()
    ) -> RegressionBaseline {
        RegressionBaseline(
            generatedAt: ISO8601DateFormatter().string(from: now),
            evalVideoCount: evalSummary.totalVideos,
            shotDetectionSuccessRate: evalSummary.shotDetectionSuccessRate,
            falsePositiveRate: evalSummary.falsePositiveRate,
            meanTrajectoryErrorPx: evalSummary.meanTrajectoryErrorPx,
            meanProcessingTimeSeconds: evalSummary.meanProcessingTimeSeconds,
            autoVsManualClubComparison: autoVsManualClubComparison
        )
    }

    @discardableResult
    static func writeBaseline(_ baseline: RegressionBaseline, to url: URL) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(baseline).write(to: url, options: .atomic)
        return url
    }

    // MARK: - 比較（純粋関数）

    /// eval 集計値をベースラインと比較し、許容値を超えた劣化を日本語メッセージで返す（空なら合格）。
    static func compareToBaseline(
        current: AggregateMetrics,
        baseline: RegressionBaseline
    ) -> [String] {
        typealias Tol = RegressionBaselineTolerance
        var violations: [String] = []

        // 検出率: 5pt 以上の低下で失敗
        if let base = baseline.shotDetectionSuccessRate {
            if let cur = current.shotDetectionSuccessRate {
                let drop = base - cur
                if drop >= Tol.maxDetectionRateDrop - Tol.epsilon {
                    violations.append(String(
                        format: "検出率が低下: baseline %.1f%% → 現在 %.1f%%（-%.1fpt、許容 %.0fpt 未満）",
                        base * 100, cur * 100, drop * 100, Tol.maxDetectionRateDrop * 100
                    ))
                }
            } else {
                violations.append("検出率を算出できません（eval に正例動画がありません）。baseline には値があります。")
            }
        }

        // 誤検知率: 5pt 以上の上昇で失敗
        if let base = baseline.falsePositiveRate {
            if let cur = current.falsePositiveRate {
                let rise = cur - base
                if rise >= Tol.maxFalsePositiveRateIncrease - Tol.epsilon {
                    violations.append(String(
                        format: "誤検知率が上昇: baseline %.1f%% → 現在 %.1f%%（+%.1fpt、許容 %.0fpt 未満）",
                        base * 100, cur * 100, rise * 100, Tol.maxFalsePositiveRateIncrease * 100
                    ))
                }
            } else {
                violations.append("誤検知率を算出できません（eval に負例動画がありません）。baseline には値があります。")
            }
        }

        // 平均軌跡誤差: 10% 以上の悪化で失敗（baseline が 0 のときは 0 より大きければ悪化）
        if let base = baseline.meanTrajectoryErrorPx {
            if let cur = current.meanTrajectoryErrorPx {
                let worsened: Bool
                if base <= Tol.epsilon {
                    worsened = cur > Tol.epsilon
                } else {
                    worsened = cur >= base * (1.0 + Tol.maxTrajectoryErrorWorseningRatio) - Tol.epsilon
                }
                if worsened {
                    violations.append(String(
                        format: "平均軌跡誤差が悪化: baseline %.2fpx → 現在 %.2fpx（許容 +%.0f%% 未満）",
                        base, cur, Tol.maxTrajectoryErrorWorseningRatio * 100
                    ))
                }
            } else {
                violations.append("平均軌跡誤差を算出できません（eval で軌跡が得られていません）。baseline には値があります。")
            }
        }

        // 平均処理時間は記録のみ（判定しない）
        return violations
    }

    // MARK: - ベンチマーク後処理

    /// eval 集計を baseline と比較する。UPDATE_BASELINE=1 のときは現在値を書き出す。
    static func processBaseline(
        evalSummary: AggregateMetrics,
        videoDirectoryURL: URL,
        autoVsManualClubComparison: AutoVsManualClubComparison? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard evalSummary.totalVideos > 0 else {
            recordWarning("eval split の動画がありません。ベースライン比較（更新を含む）をスキップしました。")
            return
        }

        if isBaselineUpdateRequested(environment: environment) {
            let url = baselineWriteURL(videoDirectoryURL: videoDirectoryURL)
            let baseline = makeBaseline(
                from: evalSummary,
                autoVsManualClubComparison: autoVsManualClubComparison
            )
            try writeBaseline(baseline, to: url)
            print("📌 [VideoRegressionTests] UPDATE_BASELINE=1: baseline を更新しました: \(url.path)")
            return
        }

        guard let loaded = try loadBaseline(videoDirectoryURL: videoDirectoryURL) else {
            recordWarning(
                "\(baselineFileName) が見つかりません。ベースライン比較をスキップしました。"
                + "UPDATE_BASELINE=1 で実行すると現在値から生成できます。"
            )
            return
        }

        let violations = compareToBaseline(current: evalSummary, baseline: loaded.baseline)
        if violations.isEmpty {
            print("✅ [VideoRegressionTests] baseline 比較 OK (\(loaded.url.path))")
        } else {
            for message in violations {
                Issue.record(Comment(rawValue: "ベースライン比較に失敗: \(message)"))
            }
        }
    }
}

// MARK: - 単体テスト（動画不要）

struct RegressionBaselineTests {

    private static func metrics(
        detection: Double? = 0.80,
        falsePositive: Double? = 0.10,
        errorPx: Double? = 20.0,
        timeSec: Double = 1.0,
        total: Int = 10
    ) -> VideoRegressionTests.AggregateMetrics {
        VideoRegressionTests.AggregateMetrics(
            label: "EVAL",
            totalVideos: total,
            positiveVideos: total / 2,
            negativeVideos: total - total / 2,
            shotDetectionSuccessRate: detection,
            falsePositiveRate: falsePositive,
            meanTrajectoryErrorPx: errorPx,
            meanTrackedFrameCount: 12,
            meanProcessingTimeSeconds: timeSec,
            totalProcessingTimeSeconds: timeSec * Double(total)
        )
    }

    private static let baseline = RegressionBaseline(
        generatedAt: "2026-11-30T00:00:00Z",
        evalVideoCount: 10,
        shotDetectionSuccessRate: 0.80,
        falsePositiveRate: 0.10,
        meanTrajectoryErrorPx: 20.0,
        meanProcessingTimeSeconds: 1.0
    )

    @Test func toleranceConstantsMatchSpecification() {
        #expect(RegressionBaselineTolerance.maxDetectionRateDrop == 0.05)
        #expect(RegressionBaselineTolerance.maxFalsePositiveRateIncrease == 0.05)
        #expect(RegressionBaselineTolerance.maxTrajectoryErrorWorseningRatio == 0.10)
    }

    @Test func identicalMetricsPass() {
        #expect(VideoRegressionTests.compareToBaseline(current: Self.metrics(), baseline: Self.baseline).isEmpty)
    }

    @Test func detectionRateDropOfFivePointsFailsButFourPointsPasses() {
        let fails = VideoRegressionTests.compareToBaseline(
            current: Self.metrics(detection: 0.75), baseline: Self.baseline
        )
        #expect(fails.count == 1)
        #expect(fails.first?.contains("検出率") == true)

        let passes = VideoRegressionTests.compareToBaseline(
            current: Self.metrics(detection: 0.76), baseline: Self.baseline
        )
        #expect(passes.isEmpty)

        // 向上は問題なし
        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(detection: 0.95), baseline: Self.baseline
        ).isEmpty)
    }

    @Test func falsePositiveRateRiseOfFivePointsFailsButFourPointsPasses() {
        let fails = VideoRegressionTests.compareToBaseline(
            current: Self.metrics(falsePositive: 0.15), baseline: Self.baseline
        )
        #expect(fails.count == 1)
        #expect(fails.first?.contains("誤検知率") == true)

        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(falsePositive: 0.14), baseline: Self.baseline
        ).isEmpty)

        // 低下（改善）は問題なし
        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(falsePositive: 0.0), baseline: Self.baseline
        ).isEmpty)
    }

    @Test func trajectoryErrorWorseningOfTenPercentFailsButNinePercentPasses() {
        let fails = VideoRegressionTests.compareToBaseline(
            current: Self.metrics(errorPx: 22.0), baseline: Self.baseline
        )
        #expect(fails.count == 1)
        #expect(fails.first?.contains("軌跡誤差") == true)

        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(errorPx: 21.8), baseline: Self.baseline
        ).isEmpty)

        // 改善は問題なし
        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(errorPx: 10.0), baseline: Self.baseline
        ).isEmpty)
    }

    @Test func processingTimeIsRecordedButNotJudged() {
        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(timeSec: 50.0), baseline: Self.baseline
        ).isEmpty)
    }

    @Test func missingCurrentMetricAgainstExistingBaselineIsReported() {
        let result = VideoRegressionTests.compareToBaseline(
            current: Self.metrics(detection: nil, falsePositive: nil, errorPx: nil),
            baseline: Self.baseline
        )
        #expect(result.count == 3)
    }

    @Test func nilBaselineMetricsAreNotCompared() {
        let emptyBaseline = RegressionBaseline(
            generatedAt: "2026-11-30T00:00:00Z",
            evalVideoCount: 0,
            shotDetectionSuccessRate: nil,
            falsePositiveRate: nil,
            meanTrajectoryErrorPx: nil,
            meanProcessingTimeSeconds: 0
        )
        #expect(VideoRegressionTests.compareToBaseline(
            current: Self.metrics(detection: 0.0, falsePositive: 1.0, errorPx: 999), baseline: emptyBaseline
        ).isEmpty)
    }

    @Test func baselineJSONRoundTripAndUpdateFlag() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RegressionBaselineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let written = VideoRegressionTests.makeBaseline(from: Self.metrics(), now: Date(timeIntervalSince1970: 0))
        let url = VideoRegressionTests.baselineWriteURL(videoDirectoryURL: dir)
        try VideoRegressionTests.writeBaseline(written, to: url)

        let loaded = try #require(try VideoRegressionTests.loadBaseline(videoDirectoryURL: dir))
        #expect(loaded.baseline == written)
        #expect(loaded.baseline.evalVideoCount == 10)
        #expect(loaded.url.lastPathComponent == "baseline.json")

        #expect(VideoRegressionTests.isBaselineUpdateRequested(environment: ["UPDATE_BASELINE": "1"]))
        #expect(!VideoRegressionTests.isBaselineUpdateRequested(environment: ["UPDATE_BASELINE": "0"]))
        #expect(!VideoRegressionTests.isBaselineUpdateRequested(environment: [:]))
    }

    @Test func processBaselineUpdatesThenPassesAndDetectsRegression() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RegressionBaselineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // UPDATE_BASELINE=1 で書き出し
        try VideoRegressionTests.processBaseline(
            evalSummary: Self.metrics(),
            videoDirectoryURL: dir,
            environment: ["UPDATE_BASELINE": "1"]
        )
        let url = VideoRegressionTests.baselineWriteURL(videoDirectoryURL: dir)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // 劣化が無ければ通常実行は合格
        try VideoRegressionTests.processBaseline(
            evalSummary: Self.metrics(), videoDirectoryURL: dir, environment: [:]
        )

        // 劣化を検出（Issue.record を期待する）
        withKnownIssue {
            try VideoRegressionTests.processBaseline(
                evalSummary: Self.metrics(detection: 0.5), videoDirectoryURL: dir, environment: [:]
            )
        }
    }
}
