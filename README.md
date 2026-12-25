# Prompter

iPhone teleprompter and recorder. The script follows your voice in Chinese, English or both mixed. Speech recognition runs on the phone. The background can be blurred on every iPhone. Works with a Bluetooth or USB mic. iOS 17 or newer.

Build: `brew install xcodegen && scripts/fetch.sh && xcodegen generate && open Prompter.xcodeproj`. The fetch script gets the speech library and the speech model (they are too big for git). CI builds an unsigned IPA on every push.

- `Prompter/Follow`: finds the speaker's place in the script. No Apple frameworks, so `swift test` runs it on Linux too.
- `Prompter/SpeechEngine.swift`: microphone sound to text, [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) with the [X-ASR zh-en](https://huggingface.co/GilgameshWind/X-ASR-zh-en) model (both Apache-2.0). The model is 169 MB; `SpeechModel.swift` gets it on the first start, so the app file stays small.
- `Prompter/PortraitBlur.swift`: background blur. `PersonMatte.swift` finds the person with a video matting model from [Alibaba DAMO](https://modelscope.cn/models/iic/cv_effnetv2_video-human-matting) (Apache-2.0, made into Core ML with `scripts/matte/convert.py`). Apple's own search is the lighter way for a phone that is too slow.
- `tests/simulator.sh`: the real app in the simulator, with sound and video files in place of microphone and camera.
