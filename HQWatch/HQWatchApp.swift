// [voice-surfaces] HQ on Apple Watch (WatchVoiceModel.swift says how it works).

import SwiftUI

@main
struct HQWatchApp: App {
    @State private var model = WatchVoiceModel()

    var body: some Scene {
        WindowGroup {
            WatchTalkView(model: model)
                .task { model.activate() }
        }
    }
}
