# TestVideos（動画回帰テスト用データ）

`VideoRegressionTests` が `VideoAnalyzer` で解析する評価動画と、その正解データを置くフォルダです。

## 動画は Git に入れない
- `*.mp4` / `*.mov` / `*.m4v` は `.gitignore` で除外されています（容量と、撮影者の映り込み等のプライバシー対策）。
- Git に残るのは `.gitkeep`、この `README.md`、正解 `*.json`、`baseline.json` です。
- 動画はローカルの任意フォルダに置き、環境変数 `TEST_VIDEO_DIR` で指定してもかまいません。

## 命名規則
動画と正解 JSON は **拡張子を除いて同名** にします。

```
TestVideos/
  7I_portrait_001.mov      ← 評価動画
  7I_portrait_001.json     ← 正解データ
  baseline.json            ← ベースライン（UPDATE_BASELINE=1 で自動生成）
```

- 推奨名: `<クラブ>_<向き(portrait/landscape)>_<連番>`（例: `Driver_landscape_003.mov`）。負例は `neg_` を前置します（例: `neg_practiceSwing_001.mov`）。
- JSON が無い動画は `Issue.record` で警告され、評価から除外されます。

## 正解 JSON のスキーマ
```json
{
  "startPoint": { "x": 0.50, "y": 0.72 },
  "flightPoints": [
    { "frame": 12, "x": 0.52, "y": 0.60 },
    { "timeSeconds": 0.55, "x": 0.55, "y": 0.45 }
  ],
  "hasShot": true,
  "isNegative": false,
  "split": "eval",
  "club": "7I",
  "coordinateSpace": "normalized"
}
```

| キー | 必須 | 説明 |
|---|---|---|
| `hasShot` | 必須 | 動画内に打球があるか |
| `startPoint` | 任意 | 開始点（ボール位置）。省略時は `(0.5, 0.72)` |
| `flightPoints` | 任意 | 数フレームごとの飛球位置。`frame` か `timeSeconds` のどちらかで時刻を指定 |
| `isNegative` | 任意 | 負例フラグ。省略時は `!hasShot` |
| `split` | 任意 | `tune` または `eval`。省略時は `eval` |
| `club` | 任意 | クラブ名。省略時は `7I` |
| `coordinateSpace` | 任意 | `normalized`（0〜1、左上原点）または `pixel`。省略時は `normalized` |

## tune / eval の使い分け
- **tune**: 閾値の調整・原因調査に使う動画。何度見て調整してもよい。
- **eval**: 調整に使わない評価用動画。**ベースライン比較は eval のみ**が対象です。eval を見ながら閾値を調整すると過学習になるため、調整は tune で行い、eval は最終確認にだけ使います。
- 迷ったら `eval`（省略時の既定値）にします。

## ベースライン（baseline.json）
- 置き場所: `TEST_VIDEO_DIR`（指定時）または `TestVideos/`。
- 生成: `UPDATE_BASELINE=1` で実行すると、現在の eval 指標を書き出します。
- 通常実行では、次のいずれかで失敗します（許容値は `RegressionBaseline.swift` の `RegressionBaselineTolerance`）。
  - 検出率が 5 ポイント以上低下
  - 誤検知率が 5 ポイント以上上昇
  - 平均軌跡誤差が 10% 以上悪化
- 平均処理時間は記録のみで、判定には使いません。
- `baseline.json` が無い、または eval 動画が無い場合は、比較をスキップして警告を出します。

## 実行例
```bash
# 通常実行（ベースライン比較あり）
TEST_VIDEO_DIR=/path/to/videos \
xcodebuild test -project ShotTracerMVP.xcodeproj -scheme ShotTracerMVP \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -only-testing:ShotTracerMVPTests/VideoRegressionTests

# ベースライン更新
UPDATE_BASELINE=1 TEST_VIDEO_DIR=/path/to/videos \
xcodebuild test ... -only-testing:ShotTracerMVPTests/VideoRegressionTests

# 閾値の一部を JSON で上書きして検証（インライン JSON または JSON ファイルパスを指定可能）
ANALYZER_CONFIG_JSON='{"flight":{"coreMLMinConfidence":0.30}}' \
TEST_VIDEO_DIR=/path/to/videos \
xcodebuild test ... -only-testing:ShotTracerMVPTests/VideoRegressionTests
```
