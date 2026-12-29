import SwiftUI

struct TargetsView: View {
    @EnvironmentObject private var viewModel: StreamViewModel
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        List {
            if viewModel.savedTargets.isEmpty {
                Text("No saved receivers yet. Tap the + icon next to Port on the Stream tab to save your current receiver.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(viewModel.savedTargets) { target in
                    Button {
                        if !viewModel.isAnyStreamActive {
                            viewModel.selectTarget(target)
                            presentationMode.wrappedValue.dismiss()
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.name)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text(target.addressString)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if target.host == viewModel.config.host && target.port == viewModel.config.port {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                    .disabled(viewModel.isAnyStreamActive)
                }
                .onDelete(perform: viewModel.deleteTarget)
            }
        }
        .navigationTitle("Saved Receivers")
        .toolbar {
            EditButton()
        }
    }
}
