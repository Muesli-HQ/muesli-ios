import SwiftUI
import WidgetKit

@main
struct MuesliLiveActivityBundle {
    static func main() {
        if #available(iOS 18.0, *) {
            MuesliWatchMirroredLiveActivityBundle.main()
        } else {
            MuesliLegacyLiveActivityBundle.main()
        }
    }
}

@available(iOS 18.0, *)
struct MuesliWatchMirroredLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        MuesliWatchMirroredRecordingLiveActivity()
        KeyboardMicLiveActivity()
    }
}

struct MuesliLegacyLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        MuesliRecordingLiveActivity()
        KeyboardMicLiveActivity()
    }
}
