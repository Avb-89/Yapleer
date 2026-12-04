//
//  YapleerApp.swift
//  Yapleer
//
//  Created by SITIS on 6/25/26.
//

import SwiftUI
import AppKit

@main
struct YapleerApp: App {
    @StateObject private var player = PlayerService(authState: AuthState())

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            RootView()
                .environmentObject(player)
                .environmentObject(player.authState)
        } label: {
            Image(systemName: player.playbackSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}
