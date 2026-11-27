import Foundation

nonisolated enum AppLegalLinks {
    // App Store 提出前に公開済みのプライバシーポリシーURLへ差し替えてください
    static let privacyPolicyURL = URL(string: "https://example.com/shottracer/privacy")!

    // Apple 標準 EULA（独自の利用規約ページを公開する場合はそのURLへ差し替え可能）
    static let termsOfUseURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    static let estimationDisclaimerTitle = "計測値（推定値）に関するご注意"
    static let estimationDisclaimerBody =
        "本アプリで表示されるボール初速（SPEED）・打ち出し角（LAUNCH）・最高到達点（APEX）・飛距離（CARRY）および弾道ラインは、単眼カメラ映像と選択クラブ番手の物理モデルに基づく推定値であり、専用弾道測定器による実測値ではありません。\n\n練習場やゴルフ場でのご使用時は、周囲の安全を十分に確認した上で撮影してください。"
}
