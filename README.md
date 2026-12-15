# Cachai

A macOS menu bar dictation app. Hold a shortcut, talk, let go: your words are pasted where you were typing.

- **Speech to text on your Mac** with Whisper (whisper.cpp, large-v3-turbo), English and Spanish.
- **Cleanup** of the transcript by a local vision model (Ollama, Qwen3-VL) or Claude, using a screenshot and the text box as context.
- **Glossary** of your terms, plus **learning from your edits** after a paste.
- **Live words** while you talk (Apple's on-device recognizer), noise reduction, Liquid Glass bar.

Shortcuts: 🌐 (last language), ⌃⌥E (English), ⌃⌥S (Spanish). Hold to talk, or tap to start and tap again. Enter pastes, Esc cancels, a tap of Right ⇧ switches between English and Spanish while recording.

## Build

Needs the Xcode command line tools, `brew install whisper-cpp ollama`, and the Whisper model:

```
mkdir -p models && curl -L -o models/ggml-large-v3-turbo.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
./build.sh   # builds and installs ~/Applications/Cachai.app
```

The cleanup model downloads itself through Ollama on first run.

© 2026 Clavel Industrial. All Rights Reserved.
