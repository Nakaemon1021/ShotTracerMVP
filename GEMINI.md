# ShotTracerMVP（アプリ表示名: MajorMeasure）

ゴルフスイングのライブ撮影およびインポート動画から打球を検出し、弾道トレーサー描画・推定メトリクス表示・動画書き出しを行う iOS アプリ。

## コンテキスト節約・ファイル参照ルール（最優先・厳守）

1. **改修前のルーティング確認（無関係ファイルの読み込み禁止）**
   - コードを読む前に必ず下記の「改修内容別の参照先早見表」と「ファイル構成」を確認し、**今回のタスクに直接関係するファイルのみ** を開くこと。全体把握目的での網羅的なファイル読み込みは行わない。
2. **大規模ファイルの全文読み込み禁止（ピンポイント範囲指定必須）**
   - 以下の大規模ファイルは全文・広範囲を一括で読まないこと。必ず先に `grep` で対象の型名・関数名の行番号を特定し、`read_file` の `StartLine` / `EndLine` で必要な箇所のみ読むこと：
     - `MeasurementViewModel.swift`（約2,600行）
     - `CameraManager.swift`（約2,300行）
     - `VideoAnalyzer.swift`（約1,300行）
     - `MeasurementScreen.swift`（約1,200行）
     - `ShotTracerMVPTests.swift`（約1,150行）
3. **原則読み込み禁止（明示的な指示がない限り開かない）**
   - `ShotTracerMVP/ContentView.swift`（未使用のXcode初期テンプレート）
   - `ShotTracerMVPUITests/` 配下（初期テンプレートのままのUIテスト）
   - `ShotTracerMVP/MyObjectDetector*.mlmodel`、`Assets.xcassets/`、`ShotTracerMVP.xcodeproj/project.pbxproj`（モデル追加・ターゲット設定変更時以外は開かない）

## 改修内容別の参照先早見表

- **メイン画面のボタン・配置・ポップアップ・リカバリ一覧UI**: `MeasurementScreen.swift` のみ（カメラ・動画解析ファイルは読まない）
- **弾道トレーサーの形状・太さ・色グラデーション・発光・アニメーション描画**: `TracerOverlayGlow.swift` のみ
- **ターゲットリング（ロック演出）・タップ座標変換**: `AimRingOverlay.swift`、`TapNormalizer.swift`
- **番手別の初速・打ち出し角・スピン・抗力較正・クラブAuto帯判定**: `ClubCalibration.swift`、`ClubBandTests.swift`（3D弾道計算自体を見る場合のみ `MeasurementViewModel.swift` の `runBallisticSimulation` / `State3D` を検索）
- **インポート動画の解析パラメータ・閾値調整**: `VideoAnalyzer+Config.swift`、`AnalyzerConfigTests.swift`
- **インポート動画の飛球検出・Core ML ROI・動体ブロブ・初期サンプル生成**: `VideoAnalyzer+Detection.swift`（メインループ確認時のみ `VideoAnalyzer.swift`）
- **インポート動画のインパクト判定・ボール消失監視・打球後追跡**: `VideoAnalyzer+ImpactBurstGate.swift`、`VideoAnalyzer+BallCore.swift`、`VideoAnalyzer+Tracking.swift`
- **インポート動画の回帰ベンチマーク・ベースライン判定**: `VideoRegressionTests.swift`、`RegressionBaseline.swift`
- **ライブカメラ制御・オートスキャン・インパクト音・撮影動画合成保存**: `CameraManager.swift`（カメラプレビュー回転なら `CameraPreviewView.swift`、`VideoAnalyzer*.swift` は読まない）
- **Core ML モデルのロード設定**: `GolfBallDetectorService.swift` のみ
- **Pro課金・無料回数制限・購入復元・規約URL**: `EntitlementManager.swift`、`ProPaywallSheet.swift`、`AppLegalLinks.swift`（カメラ・解析系ファイルは読まない）

## ファイル構成

### エントリーポイント・画面UI（`ShotTracerMVP/`）
- `ShotTracerMVPApp.swift`: エントリーポイント（`@main`、`EntitlementManager` の注入）
- `MeasurementScreen.swift`: 【大規模】メイン計測画面UI（主要View: `MeasurementScreen`、`TopOverlayBar`、`BottomControlBar`、`TargetGuideOverlay`、`RecoveredVideosSheet`）
- `CameraPreviewView.swift`: `AVCaptureVideoPreviewLayer` の SwiftUI ラッパー・画面回転追従制御
- `AimRingOverlay.swift`: ボールロック位置のターゲットリング（パルス演出）UI
- `TapNormalizer.swift`: タップ位置を正規化座標（`0...1`）へ変換するヘルパーView
- `ProPaywallSheet.swift`: MajorMeasure Pro 課金・購入復元ペイウォール・設定シートUI
- `ContentView.swift`: 未使用テンプレート（参照不要）

### 解析・トラッキング・カメラ・描画（`ShotTracerMVP/`）
- `MeasurementViewModel.swift`: 【大規模】計測状態管理・ライブ/動画連携・3D弾道推定・インポート動画書き出し（主要検索キー: `armTracking`、`startAutoMode`、`prepareVideoAnalysis`、`setupCallbacks`、`runBallisticSimulation`、`exportImportedVideo`）
- `VideoAnalyzer.swift`: 【大規模】インポート動画解析コア型（`TimedPoint` / `Input` / `Output`）およびメイン解析ループ `analyze()`
- `VideoAnalyzer+Config.swift`: 全解析閾値を集約した `AnalyzerConfig`（`Codable` 部分上書き対応）
- `VideoAnalyzer+Detection.swift`: 向き変換・色差判定・Core ML 飛球検出・輝度フレーム・動体ブロブ・初期ショットサンプル生成
- `VideoAnalyzer+BallCore.swift`: `BallCoreGrid` / `BallCoreEvaluation` / `BallCoreMonitor`（ワッグル・パンと実インパクトの分離）
- `VideoAnalyzer+Tracking.swift`: 打球後ポイント評価・追跡ボックス拡張ヘルパー
- `VideoAnalyzer+ImpactBurstGate.swift`: `ImpactBurstGate`（バースト中の誤再発火抑制）
- `ClubCalibration.swift`: 番手別の基準初速・打ち出し角・スピン量・抗力係数および Auto モード向けクラブ帯（`ClubBand`）判定
- `GolfBallDetectorService.swift`: Core ML ボール検出モデルのシングルトン共有ロード・リクエスト生成管理
- `CameraManager.swift`: 【大規模】カメラ撮影（1080p/4K 60fps・発熱制御）、インパクト音検出、オートスキャン、録画世代管理、トレーサー動画合成・保存リカバリ（主要検索キー: `configureVideoFormat`、`detectGolfBallForAutoScan`、`runAutoDetectionScan`、`performVisionTracking`、`compositeTracerAndSave`）
- `TracerOverlayGlow.swift`: テーパーリボン＆グラデーション形式の弾道トレーサー描画（`TaperedTracerRibbon`、`TracerOverlayGlow`、Core Animation レイヤー生成）
- `Models.swift`: 共通データモデル（`TrackPhase`、`ShotMetrics`）および平滑化・間引きフィルタ（`OnlineEMAFilter`、`DistanceThinner`）

### 課金・共通ユーティリティ（`ShotTracerMVP/`）
- `EntitlementManager.swift`: StoreKit 2 購入・署名検証・復元および無料プラン日次回数制限管理
- `AppLegalLinks.swift`: プライバシーポリシー・利用規約URL・推定値免責文言
- `AppLogger.swift`: `os.Logger` ベースのカテゴリ別デバッグログ出力

### テスト（`ShotTracerMVPTests/`・`ShotTracerMVPUITests/`）
- `ShotTracerMVPTests.swift`: 【大規模】座標変換・弾道推定・カメラ制御・課金制限等の単体テスト（`@Test func` で検索して対象のみ読む）
- `ShotTracerReviewTests.swift`: 座標変換・ヒント表示・通話/Siri割り込み復帰・較正根拠等のレビューテスト
- `VideoRegressionTests.swift`: `VideoAnalyzer` を用いたインポート動画解析の回帰テスト・CSV出力
- `RegressionBaseline.swift`: 回帰テストのベースライン比較・許容誤差判定・更新処理と検証テスト
- `AnalyzerConfigTests.swift`: `AnalyzerConfig` のデフォルト値・JSONオーバーライド検証テスト
- `ClubBandTests.swift`: クラブ「Auto」時の `ClubBand` 導出・境界・ヒステリシス・フォールバック検証テスト
- `ShotTracerMVPUITests.swift` / `ShotTracerMVPUITestsLaunchTests.swift`: 初期テンプレートUIテスト（参照不要）
