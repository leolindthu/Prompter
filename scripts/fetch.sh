#!/bin/bash
# Gets the two big parts that are not in git: the speech library (Vendor/) and the speech model (speech/).
# Run once before xcodegen. Needs Python 3.10 to 3.13 for the model step.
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

if [ ! -f speech/encoder.onnx ]; then
  # X-ASR zh-en, streaming, 160 ms steps, Apache-2.0. The weights are packed to 8 bit: 614 MB -> 169 MB.
  mkdir -p model
  BASE=https://huggingface.co/GilgameshWind/X-ASR-zh-en/resolve/689ff18c584d29910da37b6fe904db0c1489c9d1/deployment/models/chunk-160ms-model
  for f in encoder-160ms.onnx decoder-160ms.onnx joiner-160ms.onnx tokens.txt; do
    curl -fsSL --retry 4 -o model/$f $BASE/$f &
  done; wait
  shasum -a 256 -c <<'SUMS'
821a1dfb9027915ca014080abfa658346be0e2d0bf8b2027f0b6dd29fffe0c4b  model/encoder-160ms.onnx
3658368d274a5d5fd39a7ac20c46bed0ad9cfea1f0feddef30d5d89797c1f499  model/decoder-160ms.onnx
03781c98165a2385024c9cecdd2b6b13310d81db23a62c7da420782c2915cf81  model/joiner-160ms.onnx
b818a60878b9aae978cbb8ad594acbd403d76d1af2e31ef4197c84e2dbdba27c  model/tokens.txt
SUMS
  python3 -m venv model/venv
  model/venv/bin/pip install -q onnxruntime==1.29.0 onnx==1.24.0
  mkdir -p speech
  model/venv/bin/python - <<'PY'
from onnxruntime.quantization import QuantType, quantize_dynamic
for part in ("encoder", "joiner"):
    quantize_dynamic(f"model/{part}-160ms.onnx", f"speech/{part}.onnx", op_types_to_quantize=["MatMul"], weight_type=QuantType.QInt8)
PY
  cp model/decoder-160ms.onnx speech/decoder.onnx
  cp model/tokens.txt speech/tokens.txt
  rm -rf model
fi
ls -l speech Vendor/*
