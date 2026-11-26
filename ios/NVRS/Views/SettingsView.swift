import AVFoundation
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    /// Held, not observed. The view model changes with the connection, and
    /// Settings only needs it for the test phrase; observing it redrew the
    /// form under an open menu and moved VoiceOver focus out of it.
    let viewModel: MirrorViewModel
    @State private var newConnectionName = ""

    var body: some View {
        Form {
            Section {
                FieldRow("PC address") {
                    TextField("IP address or hostname", text: $settings.host)
                        .hostFieldTraits()
                        .autocorrectionDisabled()
                        .accessibilityLabel("PC address")
                        .accessibilityHint("The PC's address on your network or on Tailscale: an IP address, a hostname or a MagicDNS name.")
                }
                FieldRow("Port") {
                    TextField("Port", value: $settings.port, format: .number.grouping(.never))
                        .numberFieldTraits()
                        .accessibilityHint("Must match the port in NVDA's NVRS settings. Default 6877.")
                }
                FieldRow("Shared secret") {
                    SecureField("Shared secret", text: $settings.secret)
                        .accessibilityHint("Must match the shared secret set in NVDA's NVRS settings panel.")
                }
                if let error = settings.secretSaveError {
                    Text(error)
                }
                TextField("Name (optional)", text: $newConnectionName)
                    .accessibilityHint("A friendly name for the saved connection, such as PC. Leave empty to list it by address.")
                Button("Add to saved connections") {
                    guard let connection = settings.saveCurrentConnection(name: newConnectionName) else { return }
                    newConnectionName = ""
                    Announce.post(String(localized: "Saved \(connection.displayName)"))
                }
                .disabled(settings.connectionToSave == nil)
                .accessibilityHint("Saves the address, port and shared secret to the list below.")
                ForEach(settings.savedConnections) { connection in
                    savedConnectionRow(connection)
                }
                .onDelete { settings.deleteSavedConnections(atOffsets: $0) }
                Toggle("Connect automatically", isOn: $settings.autoConnect)
                #if os(iOS)
                Toggle("Stay awake in background", isOn: $settings.keepAliveInBackground)
                    .accessibilityHint("Keeps the connection alive while the phone is locked or the app is in the background, at some battery cost. Takes full effect on reconnect.")
                #endif
            } header: {
                Text("Connection")
            }

            Section {
                NavigationLink {
                    VoicePickerView(selection: $settings.voiceIdentifier)
                } label: {
                    LabeledContent("Voice", value: settings.voiceDisplayName)
                }
                Toggle("Follow PC voice", isOn: $settings.followPCVoice)
                    .accessibilityHint("Switches the phone voice when NVDA's synth or voice changes, using the mapping below or the same language automatically.")
                Toggle("Follow PC rate", isOn: $settings.followPCRate)
                    .accessibilityHint("Scales the rate slider by NVDA's own speech rate, so changing the rate on the PC changes it here too. The slider still sets the baseline.")
                NavigationLink("PC voice mapping") {
                    PCVoiceMappingView()
                }
                rateSlider
                rateField
                pitchSlider
                volumeSlider
                Button("Reset rate, pitch and volume") {
                    settings.resetSpeechBaselines()
                    Announce.post(String(localized: "Rate, pitch and volume reset"))
                }
                .accessibilityHint("Puts the three sliders above back to their default values.")
                Button("Speak test phrase") {
                    viewModel.speakTest()
                }
                .accessibilityHint("Speaks locally through the same audio path as mirrored speech, without the PC.")
            } header: {
                Text("Speech")
            } footer: {
                Text("NVDA's pitch, rate and volume changes are applied relative to these baselines.")
            }

            Section {
                Picker("Shorten pauses", selection: $settings.pauseMode) {
                    ForEach(PauseMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .accessibilityHint("Shortens the silence in speech the way the IBMTTS driver does on the PC. Speech is rendered and played by NVRS instead of by the system.")
                if settings.pauseMode != .off {
                    pauseFactorSlider
                    pauseLimitSlider
                }
                NavigationLink("Pause probe") {
                    RenderProbeView()
                }
                .accessibilityHint("Measures the pauses in this voice and compares shortened against unshortened playback.")
            } header: {
                Text("Pauses")
            } footer: {
                Text("Shortening only changes the length of the silence — words, intonation and punctuation are untouched. If a voice cannot be rendered this way, or the text is longer than the limit, speech falls back to the system path automatically.")
            }

            Section {
                logLimitSlider
            } header: {
                Text("Speech log")
            } footer: {
                Text("How many spoken lines the main screen keeps. The oldest fall off the end.")
            }
        }
        .navigationTitle("Settings")
    }

    /// One saved address. Activating it fills the host and port fields; the
    /// one matching them carries the selected trait. Delete comes from
    /// `.onDelete` on iOS (swipe, and VoiceOver's own Delete action); macOS
    /// has no swipe in a Form, so it gets a named action and a context menu.
    private func savedConnectionRow(_ connection: SavedConnection) -> some View {
        let isCurrent = settings.isCurrent(connection)
        return Button {
            settings.select(connection)
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(connection.displayName)
                    if connection.name != nil {
                        Text(connection.id)
                            .font(.footnote)
                    }
                }
                .foregroundStyle(.primary)
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityHint("Uses this address, port and shared secret for the connection.")
        #if os(macOS)
        .accessibilityAction(named: "Delete") { delete(connection) }
        .contextMenu {
            Button("Delete", role: .destructive) { delete(connection) }
        }
        #endif
    }

    private func delete(_ connection: SavedConnection) {
        settings.deleteSavedConnection(connection)
    }

    /// In steps of five percent, so the arrow keys and VoiceOver's
    /// adjustments land on round numbers.
    private var rateSlider: some View {
        LabeledSlider(
            "Speech rate",
            value: $settings.baseRate,
            in: 0.1...1.0,
            step: 0.05,
            valueText: String(localized: "\(ratePercent) percent"),
            adjust: stepRate(up:)
        )
    }

    /// The same rate, typed instead of stepped.
    private var rateField: some View {
        FieldRow("Rate in percent") {
            TextField("Rate in percent", value: ratePercentBinding, format: .number.grouping(.never))
                .numberFieldTraits()
                .accessibilityHint("Speech rate from 10 to 100 percent. The default is 50.")
        }
    }

    private var ratePercent: Int {
        Int((settings.baseRate * 100).rounded())
    }

    private var ratePercentBinding: Binding<Int> {
        Binding(
            get: { ratePercent },
            set: { setRatePercent($0) }
        )
    }

    private func setRatePercent(_ percent: Int) {
        settings.baseRate = Double(min(max(percent, 10), 100)) / 100
    }

    private func stepRate(up: Bool) {
        setRatePercent(Self.steppedRatePercent(from: ratePercent, up: up))
    }

    /// Snaps to the five-percent grid on the way, so a value typed or left
    /// over from the old free slider (say 53) goes to 55 or 50, not 58 or 48.
    /// Not clamped; the setter does that.
    static func steppedRatePercent(from current: Int, up: Bool) -> Int {
        up ? (current / 5 + 1) * 5 : ((current + 4) / 5 - 1) * 5
    }

    private var pitchSlider: some View {
        LabeledSlider(
            "Pitch",
            value: $settings.basePitch,
            in: 0.5...2.0,
            adjustStep: 0.05,
            valueText: String(localized: "\(Int((settings.basePitch * 100).rounded())) percent")
        )
    }

    /// How much of each pause survives. Tunable in the field on purpose:
    /// the right value is a matter of taste, and a TestFlight round trip
    /// costs ten minutes.
    private var pauseFactorSlider: some View {
        LabeledSlider(
            "Pause length",
            value: $settings.pauseFactor,
            in: 0.1...1.0,
            step: 0.05,
            valueText: String(localized: "\(Int((settings.pauseFactor * 100).rounded())) percent of the original")
        )
    }

    /// How long a text may be and still be shortened. Rendering is batch —
    /// nothing plays until the whole utterance has been rendered — so there
    /// is a length beyond which the delay costs more than the shortening is
    /// worth. Where that lies depends on the device and the voice, so it is
    /// here rather than baked in.
    private var pauseLimitSlider: some View {
        LabeledSlider(
            "Longest text to shorten",
            value: pauseLimitBinding,
            in: 200...6000,
            step: 200,
            valueText: String(localized: "\(settings.pauseCharacterLimit) characters")
        )
    }

    private var pauseLimitBinding: Binding<Double> {
        Binding(
            get: { Double(settings.pauseCharacterLimit) },
            set: { settings.pauseCharacterLimit = Int($0) }
        )
    }

    private var logLimitSlider: some View {
        LabeledSlider(
            "Lines to keep",
            value: logLimitBinding,
            in: 10...500,
            step: 10,
            valueText: String(localized: "\(settings.speechLogLimit) lines")
        )
    }

    private var logLimitBinding: Binding<Double> {
        Binding(
            get: { Double(settings.speechLogLimit) },
            set: { settings.speechLogLimit = Int($0) }
        )
    }

    private var volumeSlider: some View {
        LabeledSlider(
            "Volume",
            value: $settings.baseVolume,
            in: 0.0...1.0,
            adjustStep: 0.05,
            valueText: String(localized: "\(Int((settings.baseVolume * 100).rounded())) percent")
        )
    }
}

/// A slider with its name and current value drawn above it. iOS never draws
/// a Slider's own label, and without this a low-vision user saw six
/// anonymous sliders.
///
/// The row is one VoiceOver element that carries the label, the value and
/// the adjustment itself. Captioning a slider that also has its own
/// accessibility label gets it announced twice (KeyBridge, 2026-08), and
/// hiding the caption does not reliably stop that.
private struct LabeledSlider: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// Snaps the slider for touch. Nil leaves it continuous.
    let step: Double?
    /// One VoiceOver swipe, and one arrow-key press.
    let adjustStep: Double
    let valueText: String
    /// Replaces the plain step, for a row with its own stepping rule.
    let adjust: ((Bool) -> Void)?

    init(
        _ title: LocalizedStringKey,
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        step: Double? = nil,
        adjustStep: Double? = nil,
        valueText: String,
        adjust: ((Bool) -> Void)? = nil
    ) {
        self.title = title
        _value = value
        self.range = range
        self.step = step
        self.adjustStep = adjustStep ?? step ?? (range.upperBound - range.lowerBound) / 20
        self.valueText = valueText
        self.adjust = adjust
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .foregroundStyle(.secondary)
            }
            slider
                .labelsHidden()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                move(up: true)
            case .decrement:
                move(up: false)
            @unknown default:
                break
            }
        }
    }

    @ViewBuilder
    private var slider: some View {
        if let step {
            Slider(value: $value, in: range, step: step) { Text(title) }
        } else {
            Slider(value: $value, in: range) { Text(title) }
        }
    }

    /// Rounded back onto the step grid, or repeated steps drift (0.7000000001)
    /// and the spoken value stops matching the stored one.
    private func move(up: Bool) {
        if let adjust {
            adjust(up)
            return
        }
        let next = value + (up ? adjustStep : -adjustStep)
        let snapped = (next / adjustStep).rounded() * adjustStep
        value = min(max(snapped, range.lowerBound), range.upperBound)
    }
}

/// A text field with its name kept visible once it has a value: on iOS a
/// placeholder disappears as soon as something is typed, leaving a bare
/// number. The field keeps its own accessibility label, so the caption is
/// hidden from VoiceOver and the row stays one swipe stop. macOS forms draw
/// a field's title already.
private struct FieldRow<Field: View>: View {
    let title: LocalizedStringKey
    let field: Field

    init(_ title: LocalizedStringKey, @ViewBuilder field: () -> Field) {
        self.title = title
        self.field = field()
    }

    var body: some View {
        #if os(iOS)
        HStack {
            Text(title)
                .accessibilityHidden(true)
            Spacer()
            field
                .multilineTextAlignment(.trailing)
        }
        #else
        field
        #endif
    }
}

/// Soft-keyboard traits exist only on iOS; macOS text fields take the
/// string as typed.
private extension View {
    func hostFieldTraits() -> some View {
        #if os(iOS)
        return self.keyboardType(.URL).textInputAutocapitalization(.never)
        #else
        return self
        #endif
    }

    func numberFieldTraits() -> some View {
        #if os(iOS)
        return self.keyboardType(.numberPad)
        #else
        return self
        #endif
    }
}
