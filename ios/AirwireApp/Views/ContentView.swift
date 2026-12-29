import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var viewModel: StreamViewModel

    var body: some View {
        TabView {
            NavigationView {
                StreamDashboardView()
            }
            .navigationViewStyle(.stack)
            .tabItem {
                Label("Stream", systemImage: "dot.radiowaves.left.and.right")
            }

            NavigationView {
                SettingsView()
            }
            .navigationViewStyle(.stack)
            .tabItem {
                Label("Settings", systemImage: "slider.horizontal.3")
            }

            NavigationView {
                LogsView()
            }
            .navigationViewStyle(.stack)
            .tabItem {
                Label("Logs", systemImage: "terminal")
            }
        }
    }
}
