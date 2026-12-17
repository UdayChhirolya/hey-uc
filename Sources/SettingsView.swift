import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: Settings
    private let permissions = PermissionsModel()

    var body: some View {
        TabView(selection: $settings.settingsTab) {
            PermissionsTab(model: permissions).tabItem { Label("Setup", systemImage: "checklist") }.tag("setup")
            GeneralTab(settings: settings).tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            TranscriptionTab(settings: settings).tabItem { Label("Voice", systemImage: "waveform") }.tag("voice")
            AITab(settings: settings).tabItem { Label("AI", systemImage: "sparkles") }.tag("ai")
        }
        .frame(width: 560, height: 500)
    }
}

private struct GeneralTab: View {
    @ObservedObject var settings: Settings
    var body: some View {
        Form {
            Section("Hotkey") {
                Picker("Hold to talk", selection: $settings.hotkey) {
                    ForEach(HotkeyChoice.allCases) { Text($0.title).tag($0) }
                }
                Text("Hold the key, speak, release to paste. Double-tap it for hands-free mode, then press it once more to finish. Hold Shift + the key to save a voice note. Hold Control + the key for a command. Esc cancels.")
                    .font(.caption).foregroundStyle(.secondary)
                if settings.hotkey == .fn {
                    Text("Tip: set System Settings → Keyboard → “Press 🌐 key to” → Do Nothing, so the emoji picker doesn't pop up.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Personal dictionary") {
                TextEditor(text: $settings.dictionary)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 90)
                Text("Names and terms to spell exactly, one per line (e.g. Priya, Supabase, Next.js).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Voice shortcuts") {
                TextEditor(text: $settings.snippets)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 80)
                Text("One per line: trigger = text. Example: mera email = you@example.com. Say “mera email” and the full text is typed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("People") {
                TextEditor(text: $settings.contactNames)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 70)
                Text("How you say a name = how it's saved in WhatsApp / Contacts, one per line. e.g.  Rahul = Rahul 2   or   Mummy = Maa ❤️")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Wait 3 seconds before sending a message (click the pill or press Esc to cancel)", isOn: $settings.confirmSend)
            }
            Section("Read aloud") {
                Toggle("Natural voice (Gemini). Off = the Mac's own voice, instant and offline", isOn: $settings.naturalVoice)
                Picker("Voice", selection: $settings.voiceName) {
                    Text("My own voice (Apple Personal Voice)").tag(ReadAloud.personalVoiceID)
                    Text("Charon · professional, male (recommended)").tag("Charon")
                    Text("Iapetus · clear, male").tag("Iapetus")
                    Text("Orus · firm, male").tag("Orus")
                    Text("Rasalgethi · informative, male").tag("Rasalgethi")
                    Text("Kore · firm, female").tag("Kore")
                    Text("Erinome · clear, female").tag("Erinome")
                }
                if settings.voiceName == ReadAloud.personalVoiceID {
                    Text("Make your voice once: System Settings → Accessibility → Personal Voice → Create Personal Voice (read ~150 short phrases, ~15 min; the Mac then prepares it, best overnight while charging). The first time Hey UC reads, macOS asks to let it use your voice: click Allow. It reads English best; Hinglish works, Devanagari doesn't.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Personal Voice settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?PersonalVoice")!)
                    }
                }
                SecureField("Azure Speech key (optional, free 5 lakh characters/month)", text: $settings.azureSpeechKey)
                TextField("Azure region", text: $settings.azureRegion)
                Text(settings.azureSpeechKey.isEmpty
                     ? "With an Azure key, reading uses Microsoft's Indian voices (Prabhat for English/Hinglish, Madhur for Hindi) and never runs into Gemini's small voice limit. Gemini is then used only as a backup."
                     : "✓ Azure voice on: Prabhat (English/Hinglish) and Madhur (Hindi). Gemini is the backup.")
                    .font(.caption).foregroundStyle(settings.azureSpeechKey.isEmpty ? Color.secondary : Color.green)
                Toggle("Speak Hey UC's answers out loud", isOn: $settings.speakAnswers)
                Text("Select any text and press Control + Option + R (or say “Hey UC, ye padh ke sunao”). “Hey UC, screen pe jo likha hai padh do” reads the front window. Press Esc, click the pill, or say “Hey UC” to stop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Memory") {
                TextEditor(text: $settings.memory)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 90)
                Text("What Hey UC has learned, one fact per line. Teach it by voice: “Hey UC, yaad rakho Mummy ki WhatsApp chat ka naam ‘Maa ❤️’ hai”, or “Hey UC, galat chat thi”. Say “Hey UC, … bhool jao” to remove. You can also edit this list.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Voice commands") {
                Toggle("Listen for “Hey UC”", isOn: $settings.wakeWord)
                Toggle("Lower the Mac's volume while I'm speaking (so music doesn't drown me out)", isOn: $settings.duckAudio)
                Toggle("Cancel the Mac's own sound from the mic (experimental: can make Fn dictation worse)", isOn: $settings.echoCancel)
                Toggle("Let Hey UC see the screen (“ye wala gaana chalao”, “neeche scroll karo”)", isOn: $settings.screenAware)
                if settings.screenAware && !CGPreflightScreenCaptureAccess() {
                    Button("Also let it see pictures (Screen Recording)…") { CGRequestScreenCaptureAccess() }
                    Text("Optional. Without it, Hey UC still reads the buttons, links and text of the front window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Say “Hey UC” and then a command, e.g. “Hey UC, Chrome kholo aur YouTube pe Arijit Singh search karo”. You can also hold Control + \(settings.hotkey.shortName) and speak a command. Listening happens on this Mac; only the command after “Hey UC” is sent to Gemini. macOS shows the orange mic dot while this is on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show floating button (drag it anywhere, right-click for options)", isOn: $settings.showBar)
                Toggle("Play start / stop sounds", isOn: $settings.sounds)
            }
        }
        .formStyle(.grouped)
    }
}

private struct TranscriptionTab: View {
    @ObservedObject var settings: Settings
    private let languages = [("", "Auto-detect (Whisper only)"), ("en-IN", "English (India)"), ("en-US", "English (US)"),
                             ("en-GB", "English (UK)"), ("hi-IN", "Hindi")]
    var body: some View {
        Form {
            Section("Engine") {
                Picker("Speech to text", selection: $settings.engine) {
                    ForEach(EngineChoice.allCases) { Text($0.title).tag($0) }
                }
                if settings.engine == .gemini {
                    Text("Gemini listens to your voice directly and understands English, Hindi and Hinglish. Add your Gemini key in the AI tab. If the internet or Gemini is down, Hey UC switches to the offline engine by itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if settings.engine != .gemini || settings.liveText {
                    Picker(settings.engine == .gemini ? "Live text language" : "Language", selection: $settings.language) {
                        ForEach(languages.filter { settings.engine == .whisperAPI || !$0.0.isEmpty }, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
                if settings.engine == .offline {
                    Text(OfflineCleaner.isAvailable
                         ? "Everything stays on this Mac. Apple's speech engine writes the words and Apple Intelligence removes fillers and applies corrections. Hinglish is weaker than Gemini."
                         : "Apple Intelligence is off, so only basic cleanup is done. Turn it on in System Settings → Apple Intelligence & Siri.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Live text") {
                Toggle("Show words above the pill while I speak", isOn: $settings.liveText)
                Text("Uses Apple's on-device speech, so it works offline. The final text still comes from your engine above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Hindi / Hinglish output") {
                Picker("Write as", selection: $settings.scriptStyle) {
                    ForEach(ScriptStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
            }
            if settings.engine == .whisperAPI {
                Section("Whisper API") {
                    TextField("Base URL", text: $settings.whisperBaseURL)
                    TextField("Model", text: $settings.whisperModel)
                    SecureField("API key", text: $settings.whisperKey)
                    Text("Groq: https://api.groq.com/openai/v1 + whisper-large-v3-turbo (fast, cheap). OpenAI: https://api.openai.com/v1 + whisper-1. Auto-detect handles Hinglish best.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AITab: View {
    @ObservedObject var settings: Settings
    var body: some View {
        Form {
            Section("Gemini") {
                SecureField("Gemini API key", text: $settings.geminiKey)
                TextField("Model", text: $settings.geminiModel)
                Text(settings.geminiKey.isEmpty ? "Paste your key from aistudio.google.com → Get API key. It is stored privately on this Mac." : "✓ Key saved.")
                    .font(.caption).foregroundStyle(settings.geminiKey.isEmpty ? Color.secondary : Color.green)
            }
            Section("Backup when Gemini is down (recommended)") {
                SecureField("Groq API key (free, console.groq.com → API Keys)", text: $settings.whisperKey)
                Text(settings.whisperKey.isEmpty
                     ? "If Gemini doesn't answer within a few seconds, Hey UC uses Groq's Whisper (fast, accurate, free tier), then Gemini text to clean it up. Without it, the Mac's own recognizer is the backup (weaker for Hinglish)."
                     : "✓ Groq backup on.")
                    .font(.caption).foregroundStyle(settings.whisperKey.isEmpty ? Color.secondary : Color.green)
            }
            Section("Cleanup for Apple / Whisper engines") {
                Picker("Polish text with", selection: $settings.aiProvider) {
                    ForEach(AIProvider.allCases) { Text($0.title).tag($0) }
                }
                if settings.aiProvider == .claude {
                    TextField("Claude model", text: $settings.claudeModel)
                    SecureField("Anthropic API key", text: $settings.anthropicKey)
                }
                Text("Removes “um / matlab”, applies “no wait, actually…” corrections, fixes punctuation and matches the app you're typing in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private final class PermissionsModel: ObservableObject {
    @Published var status = Permissions.status()
    private var timer: Timer?
    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.status = Permissions.status()
        }
    }
    deinit { timer?.invalidate() }
}

private struct PermissionsTab: View {
    @ObservedObject var model: PermissionsModel
    private var status: Permissions.Status { model.status }

    var body: some View {
        Form {
            Section {
                Text(allGranted ? "✅ All set. Hold Fn anywhere and speak." : "Turn on these 3 permissions once. Hey UC cannot type for you without them.")
                    .font(.headline)
            }
            Section("Permissions") {
                row("1. Microphone", "To hear your voice", status.microphone, "Privacy_Microphone")
                row("2. Accessibility", "To detect the Fn key and paste text. In the list, turn ON the switch next to Hey UC. If it's missing, click + and choose /Applications/HeyUC.app.", status.accessibility, "Privacy_Accessibility")
                row("3. Speech Recognition", "Only for the Apple on-device engine", status.speech, "Privacy_SpeechRecognition")
            }
            Section {
                Button("Ask for all permissions again") { Permissions.requestAll() }
                Text("This screen updates by itself. No restart is needed once a switch turns on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var allGranted: Bool { status.microphone && status.accessibility }

    private func row(_ title: String, _ detail: String, _ granted: Bool, _ anchor: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(granted ? .green : .red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted { Button("Open Settings") { Permissions.openPane(anchor) } }
        }
    }
}
