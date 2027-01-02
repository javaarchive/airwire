import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var viewModel: StreamViewModel

    private var isLocked: Bool { viewModel.isAnyStreamActive }

    var body: some View {
        Form {
            presetsSection
            audioCodecSection
            if viewModel.config.codec == .opus {
                opusSection
            }
            networkSection
            captureAndAppSection
            savedTargetsSection
        }
        .navigationTitle("Settings")
    }

    // MARK: - Presets

    private var presetsSection: some View {
        Section(
            header: Text("Quick Presets"),
            footer: isLocked ? Text("Stop the active stream to change codec, sample rate, or frame size.") : nil
        ) {
            ForEach(AirwirePreset.allCases) { preset in
                Button {
                    viewModel.applyPreset(preset)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        Text(preset.subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .disabled(isLocked)
            }
        }
    }

    // MARK: - Audio & Codec

    private var audioCodecSection: some View {
        Section(header: Text("Audio & Codec")) {
            Picker("Codec", selection: $viewModel.config.codec) {
                ForEach(AirwireCodec.allCases) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
            .disabled(isLocked)

            Picker("Sample Rate", selection: $viewModel.config.sampleRate) {
                ForEach(availableSampleRates, id: \.self) { rate in
                    Text("\(rate) Hz").tag(rate)
                }
            }
            .disabled(isLocked)

            Picker("Channels", selection: $viewModel.config.channels) {
                Text("Stereo (2)").tag(2)
                Text("Mono (1)").tag(1)
            }
            .disabled(isLocked)

            Picker("Frame Size", selection: $viewModel.config.frameSize) {
                ForEach(availableFrameSizes, id: \.self) { size in
                    let ms = Double(size) * 1000.0 / Double(max(viewModel.config.sampleRate, 1))
                    Text(String(format: "%d samples (%.1f ms)", size, ms)).tag(size)
                }
            }
            .disabled(isLocked)

            Toggle("Stereo Swap (L/R)", isOn: $viewModel.config.stereoSwap)
                .disabled(viewModel.config.channels != 2)
        }
    }

    // MARK: - Opus

    private var opusSection: some View {
        Section(
            header: Text("Opus Encoder"),
            footer: Text("Airwire CLI defaults: 128 kbps, Audio profile, CBR (VBR off), FEC off. Bitrate 0 = Auto, -1 = Max.")
        ) {
            Picker("Profile", selection: $viewModel.config.opusProfile) {
                ForEach(AirwireOpusProfile.allCases) { profile in
                    Text(profile.displayName).tag(profile)
                }
            }
            .disabled(isLocked)

            Picker("Bitrate Mode", selection: bitrateModeBinding) {
                Text("Custom (kbps)").tag(0)
                Text("Auto (0)").tag(1)
                Text("Max (-1)").tag(2)
            }
            .disabled(isLocked)

            if viewModel.config.opusBitrateKbps > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Bitrate")
                        Spacer()
                        Text("\(viewModel.config.opusBitrateKbps) kbps")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.config.opusBitrateKbps) },
                            set: { viewModel.config.opusBitrateKbps = Int($0.rounded()) }
                        ),
                        in: 32...510,
                        step: 16
                    )
                    .disabled(isLocked)
                }
            }

            Toggle("Variable Bitrate (VBR)", isOn: $viewModel.config.opusVBR)
                .disabled(isLocked)

            Toggle("In-Band FEC", isOn: $viewModel.config.opusFEC)
                .disabled(isLocked)

            Toggle("Set Expected Packet Loss %", isOn: Binding(
                get: { viewModel.config.opusPacketLossPerc != nil },
                set: { enabled in
                    viewModel.config.opusPacketLossPerc = enabled ? 5 : nil
                }
            ))
            .disabled(isLocked)

            if let perc = viewModel.config.opusPacketLossPerc {
                Stepper("Packet Loss: \(perc)%", value: Binding(
                    get: { perc },
                    set: { viewModel.config.opusPacketLossPerc = $0 }
                ), in: 0...100, step: 1)
                .disabled(isLocked)
            }

            Stepper("Complexity: \(viewModel.config.opusComplexity)", value: $viewModel.config.opusComplexity, in: 0...10)
                .disabled(isLocked)
        }
    }

    // MARK: - Network & Pacing

    private var networkSection: some View {
        Section(
            header: Text("Network & Reliability"),
            footer: Text(networkFooterText)
        ) {
            Toggle("Packet Pacing (--packet-pacing)", isOn: $viewModel.config.packetPacing)
                .disabled(isLocked)

            Stepper("Repeat Packets: \(viewModel.config.repeatPackets)x", value: $viewModel.config.repeatPackets, in: 1...5)

            if viewModel.config.repeatPackets > 1 && !viewModel.config.packetPacing {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("Repeat Packets > 1 requires Packet Pacing so the receiver deduplicates repeated frames.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            Toggle("Wi-Fi Low-Latency QoS (Voice)", isOn: $viewModel.config.wifiQoSVoicePriority)
                .disabled(isLocked)
        }
    }

    // MARK: - Capture & App

    private var captureAndAppSection: some View {
        Section(header: Text("Capture & App")) {
            Toggle("Mix Microphone into Broadcast", isOn: $viewModel.config.broadcastMixMic)

            if viewModel.config.broadcastMixMic {
                HStack {
                    Text("Mic Mix Level")
                    Slider(value: $viewModel.config.broadcastMicVolume, in: 0.0...1.5, step: 0.05)
                    Text("\(Int(viewModel.config.broadcastMicVolume * 100))%")
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                }
            }

            Toggle("Keep Screen Awake", isOn: $viewModel.config.keepScreenAwake)
            Toggle("Verbose Packet Logging", isOn: $viewModel.config.verboseLogging)
        }
    }

    private var savedTargetsSection: some View {
        Section(header: Text("Receivers")) {
            NavigationLink {
                TargetsView()
            } label: {
                HStack {
                    Text("Saved Receivers")
                    Spacer()
                    Text("\(viewModel.savedTargets.count)")
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private var availableSampleRates: [Int] {
        viewModel.config.codec == .opus
            ? AirwireConfig.opusSupportedSampleRates
            : AirwireConfig.pcmSupportedSampleRates
    }

    private var availableFrameSizes: [Int] {
        AirwireConfig.validOpusFrameSizes(for: viewModel.config.sampleRate)
    }

    private var bitrateModeBinding: Binding<Int> {
        Binding(
            get: {
                if viewModel.config.opusBitrateKbps == 0 { return 1 }
                if viewModel.config.opusBitrateKbps < 0 { return 2 }
                return 0
            },
            set: { mode in
                switch mode {
                case 1: viewModel.config.opusBitrateKbps = 0
                case 2: viewModel.config.opusBitrateKbps = -1
                default:
                    if viewModel.config.opusBitrateKbps <= 0 {
                        viewModel.config.opusBitrateKbps = 128
                    }
                }
            }
        )
    }

    private var networkFooterText: String {
        let payload = viewModel.config.codec == .none ? "\(viewModel.config.pcmPayloadBytes) B PCM" : "variable Opus"
        let header = viewModel.config.packetPacing ? "10 B header (sig + 8B ID)" : "2 B header (sig only)"
        return "Packet layout: \(header) + \(payload). Enable --packet-pacing on the receiver when Packet Pacing is ON."
    }
}
