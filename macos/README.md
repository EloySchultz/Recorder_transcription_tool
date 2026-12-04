# Recorder for macOS

A menu bar app that records meetings and transcribes them on this Mac. Nothing leaves the machine, unless you turn on **Live assist** for a meeting (see below).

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

## Live assist (CMS)

Turn on **Live assist** in the start dialog to get help while the meeting is going. Pick a **Notes folder** (any folder or Obsidian vault with `.md`/`.txt` files) whose notes Claude may use.

- Each turn is transcribed as soon as the speaker pauses (~0.7 s of quiet), with a second copy of the speech model, and shown in a floating **Live assist** window. Lines are labelled **Me** (microphone) and **Others** (the call).
- Press **space** in the Live assist window (click it once first), **Help me now**, or **⌃⌥⌘H** from any app for a suggestion. Claude gives 6 options to say, using the meeting so far and your notes: first one that steers to the next step of the plan in your notes, then 5 things you could ask or mention (including your answer when you were just asked something). Click an option for the points behind it.
- When the main part of the meeting starts, click **Start DAT**: Claude drafts the goal, an agenda with minutes and priorities, and the minimum result you need, from your notes and what was said in the opening. The header then shows the current point, the time left on it and in total (← → to change point), and suggestions stay on that point. After 10 seconds without a request, Claude checks in the background which point the meeting is on, adds subjects someone asked for, and adds option **7 ⏭**: a sentence to move on to the next agenda point (or, when time is short, to link, park or extend). Your own requests always go first. Suggestions stack up, newest on top.
- With **Automatic** on, Claude also suggests on its own when someone else finishes speaking (the call, or anyone in the room when there's no call audio), and stays quiet when nothing needs an answer.
- The window shows how long it took after the speaker stopped: when the line was heard, when the first words of the suggestion appeared, and when it was done.
- The live transcript is saved as `live.md` in the meeting folder. The normal transcript is still made afterwards.
- While live assist runs, the transcription queue is paused, and it resumes when you stop recording.

This sends the live transcript and the notes (up to ~400,000 characters, newest files first) to Claude. Under **Live assist** in the Recorder window, set:

- **Endpoint**: the Claude API (`https://api.anthropic.com/v1/messages`, the default) or Claude on Microsoft Foundry (`https://<resource>.services.ai.azure.com/anthropic/v1/messages`)
- **Model or deployment**: a model name, or on Foundry the deployment name (e.g. `claude-sonnet-4-6`)
- **API key**: stored in the keychain

Answers use low effort to keep them fast. The notes are cached for an hour, so later answers don't resend them in full.

Use headphones with live assist: through speakers, the microphone also picks up the call, so the other side's words also show up as **Me**.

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
Recorder.app/Contents/MacOS/Recorder --live-test <audio file> [notes folder] [auto|nl|en]  # play a file through live assist and print timings
```

`--live-test` takes the key from `ANTHROPIC_API_KEY` or `ANTHROPIC_FOUNDRY_API_KEY` (or the keychain), and the endpoint and model from `RECORDER_CMS_ENDPOINT` and `RECORDER_CMS_MODEL` (or the app's settings).
