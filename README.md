# Hey UC

Voice typing and a voice assistant for **Mac** and **Android**, made for people who speak **Hinglish**.

Speak in Hindi, English or a mix of both. Hey UC types it wherever your cursor is, in clean Roman Hinglish or polished English. Say **"Hey UC"** and give a command: open apps, play a song on YouTube, write a WhatsApp message, read the screen aloud, and more.

It uses **your own** free Gemini API key, which is stored only on your device.

---

## Download

Go to **[Releases](../../releases/latest)** and download:

| Device | File |
|---|---|
| Mac (Apple Silicon M1/M2/M3/M4, macOS 26 or newer) | `HeyUC-Mac.zip` |
| Android phone (Android 8 or newer) | `HeyUC.apk` |

---

## Get your free API key (needed for both)

1. Open **[aistudio.google.com/apikey](https://aistudio.google.com/apikey)** and sign in with Google.
2. Click **Create API key** and copy it.
3. Paste it into the app (steps below).

The free tier has a daily limit. If you use it a lot, either turn on billing in AI Studio (light use costs very little) or add a free **Groq** key from [console.groq.com](https://console.groq.com/keys) as a backup.

**Keep your key private.** Don't share it, and don't post it anywhere.

---

## Install on Mac

1. Unzip `HeyUC-Mac.zip` and drag **HeyUC.app** into **Applications**.
2. Open it. macOS will say it "can't be opened" because the app isn't from the App Store.
   Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**. You only need to do this once.
   If you don't see that button, run this in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/HeyUC.app
   ```
3. Allow **Microphone**, **Speech Recognition** and **Accessibility** when asked. Accessibility is what lets it type for you.
4. Click the Hey UC icon in the menu bar, open **Settings → AI**, and paste your **Gemini API key**.

### How to use (Mac)

| Do this | What happens |
|---|---|
| **Hold Fn**, speak, release | Your words are typed where the cursor is |
| **Double-tap Fn** | Hands-free: speak as long as you like, press Fn to finish |
| **Say "Hey UC …"** | Voice command, e.g. "Hey UC YouTube pe Arijit Singh chalao" |
| **Control + Option + E** | Switch between Hinglish and polished English |
| **Esc** | Cancel |

---

## Install on Android

1. Download `HeyUC.apk` on your phone (Telegram or Google Drive is safer than WhatsApp for `.apk` files).
2. Open it. If asked, allow **Install unknown apps** for that app.
3. If Play Protect shows a warning, tap **More details → Install anyway**.
4. Open Hey UC, tap **Gemini API key**, paste your key, and tap **Save**.
5. Allow what it asks for: **microphone**, **notifications**, **contacts** (for "call Rahul") and **phone**. Then turn on **Hey UC** under **Settings → Accessibility**, which is what lets the floating mic type into other apps.

If an older Hey UC is already installed and the new one won't install, uninstall the old one first.

---

## Privacy

- Your API keys stay on your device. On Mac they're in `~/Library/Application Support/HeyUC/keys.json`, readable only by you. On Android they're in the app's private storage.
- Your voice is sent to Google Gemini (or Groq, if you added a backup key) to turn it into text. Nothing goes anywhere else.
- Messages are only drafted. Hey UC sends a WhatsApp message or email only when you clearly tell it to send.

---

## Build from source

**Mac** (needs the Xcode Command Line Tools and macOS 26):
```bash
./build.sh
```
```bash
cp -R build/HeyUC.app /Applications/ && open /Applications/HeyUC.app
```

**Android** (needs the Android SDK; set `ANDROID_HOME` to its folder, or put `sdk.dir=...` in `android/local.properties`):
```bash
cd android && ./gradlew assembleDebug
```
The APK will be in `android/app/build/outputs/apk/debug/`. For a release build, create your own keystore and an `android/keystore.properties` file (`storeFile`, `storePassword`, `keyAlias`, `keyPassword`), then run `./gradlew assembleRelease`.

### Code map

| Folder | What's inside |
|---|---|
| `Sources/` | Mac app (Swift): recording, Gemini/Groq clients, the "Hey UC" wake word, actions, floating pill, settings |
| `Resources/` | Mac app icon and Info.plist |
| `android/` | Android app (Kotlin): floating mic bubble, assistant panel, wake word service, actions |

Hey UC is an original project, written from scratch.
