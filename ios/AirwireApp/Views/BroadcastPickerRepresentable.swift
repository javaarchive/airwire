import SwiftUI
import ReplayKit

/// Wraps `RPSystemBroadcastPickerView` pre-targeted at `AirwireBroadcastExtension`.
struct BroadcastPickerRepresentable: UIViewRepresentable {
    var showsMicrophoneButton: Bool

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = AirwireConstants.broadcastExtensionBundleID
        picker.showsMicrophoneButton = showsMicrophoneButton
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.imageView?.tintColor = .white
                button.contentHorizontalAlignment = .center
                button.contentVerticalAlignment = .center
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = AirwireConstants.broadcastExtensionBundleID
        uiView.showsMicrophoneButton = showsMicrophoneButton
    }
}
