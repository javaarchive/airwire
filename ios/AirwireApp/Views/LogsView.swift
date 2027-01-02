import SwiftUI
import UIKit

struct LogsView: View {
    @EnvironmentObject private var viewModel: StreamViewModel
    @State private var copied = false

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.logs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("No logs yet")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Text("Start streaming to see connection and codec events here.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(viewModel.logs.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.level.rawValue.uppercased())
                                .font(.system(.caption2, design: .monospaced).weight(.bold))
                                .foregroundColor(color(for: entry.level))
                            Spacer()
                            Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: entry.timestamp)))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Logs")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = viewModel.formattedLogsText()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(viewModel.logs.isEmpty)

                Button(role: .destructive) {
                    viewModel.clearLogs()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(viewModel.logs.isEmpty)
            }
        }
    }

    private func color(for level: AirwireLogEntry.Level) -> Color {
        switch level {
        case .info: return .accentColor
        case .warn: return .orange
        case .error: return .red
        }
    }
}
