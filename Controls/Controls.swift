import AppIntents
import SwiftUI
import WidgetKit

@main
struct RemoteControls: WidgetBundle {
    var body: some Widget {
        OpenRemoteControl()
        PlayPauseControl()
    }
}

struct OpenRemoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.github.trthomps.tv-remote.open") {
            ControlWidgetButton(action: OpenRemoteIntent()) {
                Label("TV Remote", systemImage: "appletvremote.gen4.fill")
            }
        }
        .displayName("TV Remote")
        .description("Opens the Apple TV remote.")
    }
}

struct PlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.github.trthomps.tv-remote.playpause") {
            ControlWidgetButton(action: PlayPauseIntent()) {
                Label("Apple TV Play/Pause", systemImage: "playpause.fill")
            }
        }
        .displayName("Apple TV Play/Pause")
        .description("Plays or pauses the Apple TV you last controlled.")
    }
}
