#!/bin/bash
# Gets the two big parts that are not in git: the speech library (Vendor/) and the speech model (speech/).
# Run once before xcodegen.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f Vendor/iphoneos/libsherpa-onnx.a ]; then
  # sherpa-onnx 1.13.4 with onnxruntime 1.27.0, static, Apache-2.0 and MIT
  curl -fsSL --retry 4 -o sherpa.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.13.4/sherpa-onnx-v1.13.4-ios-no-tts.tar.bz2
  echo "dcc5f1748144e88bdb17dfb7b9e5d06d194f478cdb6047adc133f9480c473b1a  sherpa.tar.bz2" | shasum -a 256 -c
  rm -rf Vendor && mkdir -p Vendor/iphoneos Vendor/iphonesimulator Vendor/x
  tar xjf sherpa.tar.bz2 -C Vendor/x
  X=Vendor/x/build-ios-no-tts
  cp -L $X/sherpa-onnx.xcframework/ios-arm64/sherpa-onnx.a Vendor/iphoneos/libsherpa-onnx.a
  cp -L $X/sherpa-onnx.xcframework/ios-arm64_x86_64-simulator/sherpa-onnx.a Vendor/iphonesimulator/libsherpa-onnx.a
  cp $X/ios-onnxruntime/1.27.0/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime Vendor/iphoneos/libonnxruntime.a
  cp $X/ios-onnxruntime/1.27.0/onnxruntime.xcframework/ios-arm64_x86_64-simulator/onnxruntime.framework/onnxruntime Vendor/iphonesimulator/libonnxruntime.a
  cp -R $X/sherpa-onnx.xcframework/Headers Vendor/include
  rm -rf Vendor/x sherpa.tar.bz2
fi

if [ ! -f speech/encoder.int8.onnx ]; then
  # X-ASR zh-en, streaming, 160 ms steps, 8 bit, Apache-2.0. The same files that Prompter/SpeechModel.swift gets on a phone.
  N=sherpa-onnx-x-asr-160ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05
  curl -fsSL --retry 4 https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$N.tar.bz2 | tar xj
  mkdir -p speech
  mv $N/encoder.int8.onnx $N/decoder.onnx $N/joiner.int8.onnx $N/tokens.txt speech/
  rm -rf $N
  grep -oE 'name: "[^"]+", size: [0-9_]+, sha256: "[0-9a-f]+"' Prompter/SpeechModel.swift \
    | sed -E 's/name: "([^"]+)".*sha256: "([0-9a-f]+)"/\2  speech\/\1/' | shasum -a 256 -c
fi
ls -l speech Vendor/*
