import SwiftUI

@main
struct AirwireApp: App {
    @StateObject private var viewModel = StreamViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
        }
    }
}
