# ShotTracerMVP

ゴルフスイングのライブ撮影およびインポート動画から打球を検出し、弾道トレーサー描画・推定メトリクス表示・動画書き出しを行う iOS アプリ。

## コンテキスト節約・ファイル参照ルール（最優先・厳守）

1. **改修前のルーティング確認（無関係ファイルの読み込み禁止）**
   - コードを読む前に必ず下記の「改修内容別の参照先早見表」と「ファイル構成」を確認し、**今回のタスクに直接関係するファイルのみ** を開くこと。全体把握目的での網羅的なファイル読み込みは行わない。
2. **大規模ファイルの全文読み込み禁止（ピンポイント範囲指定必須）**
   - 以下の大規模ファイルは全文・広範囲を一括で読まないこと。必ず先に `grep` で対象の型名・関数名の行番号を特定し、`read_file` の `StartLine` / `EndLine` で必要な箇所のみ読むこと：
     - `MeasurementViewModel.swift`（約4,700行）
     - `CameraManager.swift`（約2,300行）
     - `VideoAnalyzer.swift`（約2,000行）
     - `MeasurementScreen.swift`（約1,200行）
     - `ShotTracerMVPTests.swift`（約1,150行）
3. **原則読み込み禁止（明示的な指示がない限り開かない）**
   - `ShotTracerMVP/ContentView.swift`（未使用のXcode初期テンプレート）
   - `ShotTracerMVPUITests/` 配下（初期テンプレートのままのUIテスト）
   - `ShotTracerMVP/MyObjectDetector 5.mlmodel`、`Assets.xcassets/`、`ShotTracerMVP.xcodeproj/project.pbxproj`（モデル追加・ターゲット設定変更時以外は開かない）

## 改修内容別の参照先早見表

- **メイン画面のボタン・配置・ポップアップ・リカバリ一覧UI**: `MeasurementScreen.swift` のみ（カメラ・動画解析ファイルは読まない）
- **弾道トレーサーの形状・太さ・発光・アニメーション描画**: `TracerOverlayGlow.swift` のみ
- **ターゲットリング（ロック演出）・タップ座標変換**: `AimRingOverlay.swift`、`TapNormalizer.swift`
- **番手別の初速・打ち出し角・スピン・抗力パラメータ較正**: `ClubCalibration.swift`（3D弾道計算自体を見る場合のみ `MeasurementViewModel.swift` の `runBallisticSimulation` / `State3D` を検索）
- **インポート動画のオフライン解析・打球追跡・回帰検証**: `VideoAnalyzer.swift`、`VideoRegressionTests.swift`（`CameraManager.swift` は読まない）
- **ライブカメラ制御・オートスキャン・インパクト音・撮影動画合成保存**: `CameraManager.swift`（カメラプレビュー回転なら `CameraPreviewView.swift`、`VideoAnalyzer.swift` は読まない）
- **Core ML モデルのロード設定**: `GolfBallDetectorService.swift` のみ
- **Pro課金・無料回数制限・購入復元・規約URL**: `EntitlementManager.swift`、`ProPaywallSheet.swift`、`AppLegalLinks.swift`（カメラ・解析系ファイルは読まない）

## ファイル構成

### エントリーポイント・画面UI（`ShotTracerMVP/`）
- `ShotTracerMVPApp.swift`: エントリーポイント（`@main`、`EntitlementManager` の注入）
- `MeasurementScreen.swift`: 【大規模】メイン計測画面UI（主要View: `MeasurementScreen`、`TopOverlayBar`、`BottomControlBar`、`TargetGuideOverlay`、`RecoveredVideosSheet`）
- `CameraPreviewView.swift`: `AVCaptureVideoPreviewLayer` の SwiftUI ラッパー・画面回転追従制御
- `AimRingOverlay.swift`: ボールロック位置のターゲットリング（パルス演出）UI
- `TapNormalizer.swift`: タップ位置を正規化座標（`0...1`）へ変換するヘルパーView
- `ProPaywallSheet.swift`: ShotTracer Pro 課金・購入復元ペイウォール画面UI
- `ContentView.swift`: 未使用テンプレート（参照不要）

### 解析・トラッキング・カメラ・描画（`ShotTracerMVP/`）
- `MeasurementViewModel.swift`: 【最大規模】計測状態管理・ライブ/動画連携・3D弾道推定（主要検索キー: `armTracking`、`startAutoMode`、`prepareVideoAnalysis`、`runVideoAnalysisLoop`、`setupCallbacks`、`runBallisticSimulation`、`exportImportedVideo`）
- `VideoAnalyzer.swift`: 【大規模】インポート動画のオフライン解析・追跡・インパクト判定エンジン（主要検索キー: `VideoAnalyzer`、`ImpactBurstGate`、`BallCoreMonitor`、`analyze`）
- `ClubCalibration.swift`: 番手別の基準初速・打ち出し角・スピン量・抗力係数（`ClubCalibrationSpec` / `ClubCalibration`）
- `GolfBallDetectorService.swift`: Core ML モデル（`MyObjectDetector 5`）のシングルトン共有ロード管理
- `CameraManager.swift`: 【大規模】カメラ撮影（1080p/4K 60fps・発熱制御）、インパクト音検出、オートスキャン、録画世代管理、トレーサー動画合成・保存リカバリ（主要検索キー: `configureVideoFormat`、`runAutoDetectionScan`、`performVisionTracking`、`compositeTracerAndSave`）
- `TracerOverlayGlow.swift`: テーパーリボン形式の弾道トレーサー描画（`TaperedTracerRibbon`、`TracerOverlayGlow`、Core Animation レイヤー生成）
- `Models.swift`: 共通データモデル（`TrackPhase`、`ShotMetrics`）および平滑化・間引きフィルタ（`OnlineEMAFilter`、`DistanceThinner`）

### 課金・共通ユーティリティ（`ShotTracerMVP/`）
- `EntitlementManager.swift`: StoreKit 2 購入・署名検証・復元および無料プラン日次回数制限管理
- `AppLegalLinks.swift`: プライバシーポリシー・利用規約URL・推定値免責文言
- `AppLogger.swift`: `os.Logger` ベースのカテゴリ別デバッグログ出力

### テスト（`ShotTracerMVPTests/`・`ShotTracerMVPUITests/`）
- `ShotTracerMVPTests.swift`: 【大規模】座標変換・弾道推定・カメラ制御・課金制限等の単体テスト（`@Test func` で検索して対象のみ読む）
- `VideoRegressionTests.swift`: `VideoAnalyzer` を用いたインポート動画解析の回帰テスト
- `ShotTracerMVPUITests.swift` / `ShotTracerMVPUITestsLaunchTests.swift`: 初期テンプレートUIテスト（参照不要）
