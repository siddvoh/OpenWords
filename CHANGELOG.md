# Changelog

All notable changes to OpenWords will be documented here.

The project follows semantic versioning once public releases begin.

## 0.1.0 - Unreleased

- Added Fn-key dictation for macOS.
- Added local batch transcription with Parakeet TDT 0.6B v3 through FluidAudio/Core ML.
- Added optional Apple Speech and WhisperKit fallback backends.
- Added compact recording and transcribing overlay.
- Added install, update, start, stop, and uninstall scripts.
- Added open-source project documentation and privacy-safe defaults.
- Made audio and raw transcript debug artifacts opt-in.
- Renamed the project to OpenWords.
- Added model preset CLI commands and battery-conscious model guidance.
- Added native SwiftUI desktop controller and DMG packaging script.
- Added local smart formatting for filler words, spoken punctuation, and line breaks.
- Added first-run setup wizard for permissions and opening at login.
- Relaxed Parakeet compatibility so 8GB Macs can select Parakeet while still blocking heavy Whisper presets.
