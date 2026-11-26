import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var viewModel: MirrorViewModel
    @State private var isShowingDiagnostics = false
    @State private var isShowingSpeechLog = false

    var body: some View {
        #if os(iOS)
        // Magic tap: the app's one most important toggle, reachable from anywhere.
        navigationForm
            .magicTapTogglesMute(viewModel)
        #else
        navigationForm
            .frame(minWidth: 440, minHeight: 480)
        #endif
    }

    private var navigationForm: some View {
        NavigationStack {
            Form {
                Section {
                    Text(viewModel.statusSentence)
                        .accessibilityAddTraits(.updatesFrequently)
                    if let problem = viewModel.compatibilityProblem {
                        // Spoken once when it happens; kept here so it can be
                        // read again after the speech has gone by.
                        Text(problem)
                    }
                    if viewModel.isSpeechPaused {
                        Text("Speech paused on the PC.")
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    Button(viewModel.isConnectEnabled ? "Disconnect" : "Connect") {
                        if viewModel.isConnectEnabled {
                            viewModel.disconnect()
                        } else {
                            viewModel.connect()
                        }
                    }
                    .accessibilityHint(
                        viewModel.isConnectEnabled
                            ? "Drops the link to the NVRS add-on on your PC."
                            : "Connects to the NVRS add-on on your PC."
                    )
                    if viewModel.isConnectEnabled {
                        Button("Reconnect") {
                            viewModel.reconnect()
                        }
                        .accessibilityHint("Starts a fresh connection to your PC. Use it when speech has stopped arriving, even if the status says connected.")
                    }
                    #if os(iOS)
                    Toggle("Speak on this iPhone", isOn: speakBinding)
                        .accessibilityHint("Turn off to silence mirrored speech without disconnecting. Two-finger double tap anywhere toggles this too.")
                    #else
                    Toggle("Speak on this Mac", isOn: speakBinding)
                        .accessibilityHint("Turn off to silence mirrored speech without disconnecting.")
                    #endif
                    if viewModel.pcMuteAllowed {
                        Toggle("Mute NVDA Speech Audio on PC", isOn: pcMuteBinding)
                            .accessibilityHint("Silences NVDA's own audio on the PC while you listen here. The PC unmutes itself when you disconnect.")
                    }
                } header: {
                    Text("Status")
                }

                Section {
                    Button("Speech log") {
                        isShowingSpeechLog = true
                    }
                    .accessibilityHint("Opens the last spoken lines, newest first.")
                    Button("Diagnostics") {
                        isShowingDiagnostics = true
                    }
                    .accessibilityHint("Opens the counters for bytes, lines and speech, and the button that copies them.")
                    NavigationLink("Settings") {
                        SettingsView(viewModel: viewModel)
                    }
                }
            }
            .navigationTitle("NVRS")
            // A sheet is outside the root view's accessibility tree, so the
            // magic tap set there does not reach it; each sheet gets its own.
            .sheet(isPresented: $isShowingSpeechLog) {
                SpeechLogView()
                    .magicTapTogglesMute(viewModel)
            }
            .sheet(isPresented: $isShowingDiagnostics) {
                DiagnosticsView()
                    .magicTapTogglesMute(viewModel)
            }
        }
        // Grouped is already the iOS default; on macOS it turns the bare
        // form into the familiar settings-style layout.
        .formStyle(.grouped)
    }

    private var pcMuteBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isPCAudioMuted },
            set: { viewModel.setPCAudioMuted($0) }
        )
    }

    private var speakBinding: Binding<Bool> {
        Binding(
            get: { !viewModel.isLocalSpeechMuted },
            set: { _ in viewModel.toggleLocalMute(announce: false) }
        )
    }
}

private extension View {
    /// Magic tap mutes and unmutes local speech. iOS only: the action does
    /// not exist on macOS.
    @ViewBuilder
    func magicTapTogglesMute(_ viewModel: MirrorViewModel) -> some View {
        #if os(iOS)
        accessibilityAction(.magicTap) {
            viewModel.toggleLocalMute(announce: true)
        }
        #else
        self
        #endif
    }
}
