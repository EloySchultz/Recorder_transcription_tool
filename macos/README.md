# Recorder for macOS

A menu bar app that records meetings and transcribes them on this Mac. Nothing leaves the machine.

- **Me**: your microphone
- **Speaker 1, 2, …**: everything the Mac plays (Teams, Zoom, Meet…), captured with a Core Audio process tap and split per voice
- Transcription: [WhisperKit](https://github.com/argmaxinc/WhisperKit) (Whisper large-v3 turbo, ~630 MB, downloaded once to `~/Library/Application Support/Recorder/Models`)
- Telling speakers apart: SpeakerKit (pyannote, ~11 MB). Each word goes to whoever was talking at that moment. Very short turns (a second or two) are sometimes attributed to the wrong speaker. If diarization fails, the lines fall back to **Others**.

Press **⌃⌥⌘R** (Control-Option-Command-R) in any app to start a recording, and again to stop it.

**Start recording** asks for a meeting title (optional) and what to record, all on by default:

- **Online (system)**: what the Mac plays, i.e. the people on the call (`others.m4a`). They are always split per voice (**Speaker 1, 2, …**).
- **Offline (room)**: the Mac's microphone, i.e. you and anyone in the room (`me.m4a`).
  - **Group**: several people share the microphone, so split it per voice too. Lines are then labelled **Room 1, 2, …** (you are one of them) and the call **Remote 1, 2, …**. Off: your lines are labelled **Me**.

While recording, the menu shows a level bar per source (**Online**, **Room**): grey is silence, green a good signal, orange too loud.

Speaker numbers are per meeting: "Speaker 1" in one meeting is not the same person as in the next. Rename them with Find & Replace in the transcript.

Each meeting lands in `~/Documents/Meetings/<date time> <title>/` with `me.m4a` and/or `others.m4a` (whichever was recorded), `meeting.json` and a Markdown transcript.

Audio is kept for 14 days: after that `me.m4a` and `others.m4a` are moved to the Trash (checked at launch and every 6 hours). Transcripts and `meeting.json` stay. Audio of a meeting that is still waiting to be transcribed is never removed. Re-transcribing needs the audio, so do that within the 14 days.

Stopping a recording queues it for transcription, so you can start the next recording right away. Meetings are transcribed one at a time in ~30-second pieces. **Pause** in the menu stops after the current piece and uses no CPU until you resume. A meeting whose `meeting.json` has no `transcript` yet is still waiting; it is picked up again the next time Recorder starts (from the beginning of that meeting).

## Build

Requires macOS 14.4+ and Swift (Command Line Tools are enough). Run these from the `macos` folder.

```bash
scripts/setup-signing.sh        # once: creates a local signing certificate
scripts/build-app.sh            # → build/Recorder.app
scripts/build-app.sh --install  # also copies to ~/Applications
```

On the first recording macOS asks for **Microphone** and **System Audio Recording** permission. The first recording after granting it has silent meeting audio; record again.

`setup-signing.sh` puts a self-signed certificate in its own keychain under `~/Library/Application Support/Recorder/Signing`, so every build has the same identity and keeps those permissions. Without it the app is ad-hoc signed and macOS asks again after every rebuild.

## Tips

- Speakers instead of headphones: your mic then also hears the call. Words on the mic that the call said at the same moment are dropped, so lines don't appear twice. Headphones still give the cleanest result; a few echoed fragments can slip through.
- Tell participants you're recording.

## Command line

```bash
Recorder.app/Contents/MacOS/Recorder --transcribe "<meeting folder>" [auto|nl|en] [--room]   # re-transcribe
Recorder.app/Contents/MacOS/Recorder --capture <seconds> <folder>                  # record without UI
Recorder.app/Contents/MacOS/Recorder --cleanup ~/Documents/Meetings                 # remove audio older than 14 days now
```
