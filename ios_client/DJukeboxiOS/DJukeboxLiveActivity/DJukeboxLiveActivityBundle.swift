import SwiftUI
import WidgetKit

@main
struct DJukeboxLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        if #available(iOS 18.0, *) {
            DJukeboxLiveActivitySmall()
        } else {
            DJukeboxLiveActivity()
        }
    }
}
