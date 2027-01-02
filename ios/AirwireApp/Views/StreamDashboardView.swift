import SwiftUI
import UIKit

struct StreamDashboardView: View {
    @EnvironmentObject private var viewModel: StreamViewModel
    @State private var portText: String = ""
    @State private var showingSaveTargetSheet: Bool = false
    @State private var newTargetName: String = ""
    @State private var copiedCommand: Bool = false

    var body: some View {
        Form {
            statusSection
            targetSection
            sourceAndControlSection
            liveVolumeSection
            telemetrySection
            receiverCommandSection
        }
        .navigationTitle("Airwire Sender")
        .onAppear {
            portText = String(viewModel.config.port)
            viewModel.refreshMicInputs()
        }
        .onChange(of: viewModel.config.port) { newPort in
            let s = String(newPort)
            if portText != s {
                portText = s
            }
        }
        .sheet(isPresented: $showingSaveTargetSheet) {
            saveTargetSheet
        }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section {
            HStack(spacing: 12) {
                Circle()
                    .fill(viewModel.isAnyStreamActive ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 12, height: 12)

                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if viewModel.isAnyStreamActive {
                    Text(String(format: "%.0f kbps", viewModel.stats.kbps))
                        .font(.system(.caption, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.15))
                        .cornerRadius(6)
                }
            }
            .padding(.vertical, 4)

            if let error = viewModel.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private var targetSection: some View {
        Section(header: Text("Receiver Target")) {
            HStack {
                Text("Host")
                    .foregroundColor(.secondary)
                    .frame(width: 48, alignment: .leading)
                TextField("192.168.1.100 or pi.local", text: $viewModel.config.host)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .disabled(viewModel.isAnyStreamActive)
            }

            HStack {
                Text("Port")
                    .foregroundColor(.secondary)
                    .frame(width: 48, alignment: .leading)
                TextField("6969", text: $portText)
                    .keyboardType(.numberPad)
                    .disabled(viewModel.isAnyStreamActive)
                    .onChange(of: portText) { newValue in
                        if let parsed = Int(newValue.filter(\.isNumber)), (1...65535).contains(parsed) {
                            viewModel.config.port = parsed
                        }
                    }

                Spacer()

                if !viewModel.savedTargets.isEmpty {
                    Menu {
                        ForEach(viewModel.savedTargets) { target in
                            Button("\(target.name) (\(target.addressString))") {
                                viewModel.selectTarget(target)
                            }
                        }
                    } label: {
                        Label("Saved", systemImage: "bookmark")
                            .font(.subheadline)
                    }
                    .disabled(viewModel.isAnyStreamActive)
                }

                Button {
                    newTargetName = ""
                    showingSaveTargetSheet = true
                } label: {
                    Image(systemName: "plus.circle")
                }
                .accessibilityLabel("Save Target")
            }
        }
    }

    private var sourceAndControlSection: some View {
        Section(
            header: Text("Audio Source"),
            footer: Text(sourceFooterText)
        ) {
            Picker("Input Source", selection: $viewModel.config.inputSource) {
                ForEach(AirwireInputSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .disabled(viewModel.isAnyStreamActive)

            if viewModel.config.inputSource == .systemBroadcast {
                VStack(spacing: 12) {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(viewModel.isBroadcastActive ? Color.red : Color.accentColor)
                                .frame(width: 56, height: 56)
                            BroadcastPickerRepresentable(showsMicrophoneButton: viewModel.config.broadcastMixMic)
                                .frame(width: 56, height: 56)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(viewModel.isBroadcastActive ? "System Broadcast Active" : "Tap to Start System Audio")
                                .font(.headline)
                            Text("Select \"Airwire Audio\" in the system sheet to stream app audio in the background.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }

                    if viewModel.isBroadcastActive {
                        Button(role: .destructive) {
                            viewModel.requestStopBroadcast()
                        } label: {
                            Label("Stop System Broadcast", systemImage: "stop.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 4)
            } else {
                if !viewModel.availableMicInputs.isEmpty {
                    Picker("Input Device", selection: Binding(
                        get: { viewModel.config.preferredMicInputUID ?? "" },
                        set: { viewModel.config.preferredMicInputUID = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("System Default").tag("")
                        ForEach(viewModel.availableMicInputs) { input in
                            Text(input.name).tag(input.id)
                        }
                    }
                    .disabled(viewModel.isMicStreaming)
                }

                Button {
                    viewModel.toggleMicrophoneStream()
                } label: {
                    HStack {
                        Spacer()
                        Label(
                            viewModel.isMicStreaming ? "Stop Mic Stream" : "Start Mic / External Stream",
                            systemImage: viewModel.isMicStreaming ? "stop.circle.fill" : "mic.fill"
                        )
                        .font(.headline)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(viewModel.isMicStreaming ? .red : .accentColor)
            }
        }
    }

    private var liveVolumeSection: some View {
        Section(header: Text("Live Output Gain")) {
            HStack(spacing: 12) {
                Button {
                    viewModel.config.muted.toggle()
                } label: {
                    Image(systemName: viewModel.config.muted || viewModel.config.volume == 0
                          ? "speaker.slash.fill"
                          : "speaker.wave.2.fill")
                        .foregroundColor(viewModel.config.muted ? .red : .accentColor)
                        .frame(width: 28)
                }
                .buttonStyle(.plain)

                Slider(value: $viewModel.config.volume, in: 0.0...1.5, step: 0.01)

                Text("\(Int((viewModel.config.muted ? 0 : viewModel.config.volume) * 100))%")
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 44, alignment: .trailing)
            }

            Toggle("Logarithmic Volume Curve", isOn: $viewModel.config.logarithmicVolume)

            if viewModel.isAnyStreamActive {
                VStack(alignment: .leading, spacing: 6) {
                    AudioLevelBar(label: "L", level: viewModel.stats.levelLeft)
                    if viewModel.config.channels == 2 {
                        AudioLevelBar(label: "R", level: viewModel.stats.levelRight)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var telemetrySection: some View {
        Section(header: Text("Stream Telemetry")) {
            HStack {
                telemetryItem(title: "Codec", value: "\(viewModel.config.codec.rawValue.uppercased()) · \(viewModel.config.sampleRate / 1000)kHz")
                Spacer()
                telemetryItem(title: "Frame", value: String(format: "%d (%.1fms)", viewModel.config.frameSize, viewModel.config.frameDurationMs))
            }

            HStack {
                telemetryItem(title: "Packets", value: "\(viewModel.stats.packetsSent)")
                Spacer()
                telemetryItem(title: "Rate", value: String(format: "%.0f pkt/s", viewModel.stats.packetsPerSecond))
                Spacer()
                telemetryItem(title: "Sent", value: ByteCountFormatter.string(fromByteCount: Int64(viewModel.stats.bytesSent), countStyle: .binary))
            }

            if viewModel.stats.sendErrors > 0 || viewModel.stats.encodeErrors > 0 {
                HStack {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.orange)
                    Text("Errors: \(viewModel.stats.sendErrors) send, \(viewModel.stats.encodeErrors) encode")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            if !viewModel.stats.inputFormatDescription.isEmpty {
                HStack {
                    Text("Captured Input")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(viewModel.stats.inputFormatDescription)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var receiverCommandSection: some View {
        Section(
            header: Text("Matching Receiver Command"),
            footer: Text("Run this on your receiver host so codec, frame size, sample rate, and packet pacing match exactly.")
        ) {
            Text(viewModel.config.matchingReceiverCommand)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)

            Button {
                UIPasteboard.general.string = viewModel.config.matchingReceiverCommand
                copiedCommand = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copiedCommand = false
                }
            } label: {
                Label(copiedCommand ? "Copied!" : "Copy Receiver Command", systemImage: copiedCommand ? "checkmark" : "doc.on.doc")
            }
        }
    }

    private var saveTargetSheet: some View {
        NavigationView {
            Form {
                Section(header: Text("Save Receiver")) {
                    TextField("Label (e.g. Living Room Pi)", text: $newTargetName)
                    HStack {
                        Text("Address")
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(viewModel.config.host):\(String(viewModel.config.port))")
                            .font(.system(.body, design: .monospaced))
                    }
                }
            }
            .navigationTitle("Save Target")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingSaveTargetSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        viewModel.saveCurrentTarget(name: newTargetName)
                        showingSaveTargetSheet = false
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var statusTitle: String {
        if viewModel.isBroadcastActive {
            return "Streaming System Audio"
        } else if viewModel.isMicStreaming {
            return "Streaming Mic / External Input"
        }
        return "Idle"
    }

    private var statusSubtitle: String {
        if viewModel.isAnyStreamActive {
            return "Sending UDP to \(viewModel.config.host):\(viewModel.config.port)"
        }
        return "Ready · \(viewModel.config.codec.displayName) · \(viewModel.config.packetPacing ? "Pacing ON" : "Pacing OFF")"
    }

    private var sourceFooterText: String {
        if viewModel.config.inputSource == .systemBroadcast {
            return "System Audio uses ReplayKit (works on TrollStore and standard installs; DRM-protected apps are muted by iOS). Inside LiveContainer, app extensions are not registered by iOS — use Mic / External Input there."
        }
        return "Streams built-in microphone, headset, or USB-C / Lightning audio interface directly in-app (works in both TrollStore and LiveContainer, including in the background)."
    }

    private func telemetryItem(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
        }
    }
}

private struct AudioLevelBar: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 14)

            GeometryReader { geo in
                let clamped = CGFloat(min(max(level, 0), 1))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(levelColor(level))
                        .frame(width: geo.size.width * clamped)
                }
            }
            .frame(height: 8)
        }
    }

    private func levelColor(_ val: Float) -> Color {
        if val > 0.9 { return .red }
        if val > 0.7 { return .orange }
        return .green
    }
}
