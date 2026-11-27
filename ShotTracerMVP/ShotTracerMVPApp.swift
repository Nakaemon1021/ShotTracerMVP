//
//  ShotTracerMVPApp.swift
//  ShotTracerMVP
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import SwiftUI

@main
struct ShotTracerMVPApp: App {
    @StateObject private var entitlementManager = EntitlementManager()

    var body: some Scene {
        WindowGroup {
            MeasurementScreen()
                .environmentObject(entitlementManager)
        }
    }
}
