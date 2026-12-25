#!/bin/bash
# Runs the built app in the simulator with sound and video files in place of microphone and camera.
# Needs the simulator build in build/. Writes logs, screenshots and a screen recording to out/.
set -uo pipefail
APP=app.libra8269.forest1037
mkdir -p out
ZH=$(say -v '?' | grep -q '^Tingting ' && echo Tingting || say -v '?' | grep -m1 zh_CN | awk '{print $1}')
for v in clean stress; do
  python3 tests/make_audio.py "$ZH" Samantha $v
  mv hard.wav hard.$v.wav; mv hard_timing.json hard_timing.$v.json
done
for id in 41291; do curl -fsSL --retry 4 -o $id.mp4 https://assets.mixkit.co/videos/$id/$id-1080.mp4; done
# The simulator's Mac is slow: a small film, so that it runs at its real speed.
avconvert --source 41291.mp4 --output film.mov --preset Preset960x540 --replace > /dev/null && ls -l film.mov

xcrun simctl boot "$1" 2>/dev/null; xcrun simctl bootstatus "$1" -b > /dev/null
xcrun simctl install booted build/Build/Products/Debug-iphonesimulator/Prompter.app
xcrun simctl privacy booted grant photos-add $APP
DOCS="$(xcrun simctl get_app_container booted $APP data)/Documents"; mkdir -p "$DOCS"
cp hard.*.wav film.mov tests/hard_script.txt "$DOCS/"

take() { # name, arguments
  local name=$1; shift
  rm -f "$DOCS/result.txt"
  xcrun simctl launch --terminate-running-process booted $APP -test -script hard_script.txt "$@" > /dev/null
  for _ in $(seq 1 100); do [ -f "$DOCS/result.txt" ] && break; sleep 2; done
  cp "$DOCS/result.txt" out/$name.txt || echo "no result for $name"
  cp "$DOCS/last-take.txt" out/$name.log
}
shot() { # name, seconds, arguments
  local name=$1 wait=$2; shift 2
  xcrun simctl launch --terminate-running-process booted $APP -test -script hard_script.txt -video film.mov "$@" > /dev/null
  sleep $wait; xcrun simctl io booted screenshot out/$name.png 2>/dev/null
  cp "$DOCS/last-take.txt" out/$name.log
}

xcrun simctl io booted recordVideo --codec=h264 --force out/clean.mp4 & REC=$!
sleep 1
take clean -video film.mov -sound hard.clean.wav -record
kill -INT $REC; wait $REC
cp "$DOCS"/Takes/*.mov out/take.mov
tail -3 out/clean.txt; grep -v heard out/clean.log | tail -12
take stress -sound hard.stress.wav -record
shot idle 6
shot place 6 -place 150
shot blur 8 -blur
shot recording 14 -blur -record -sound hard.clean.wav
shot script 6 -open script
shot inbox 6 -open inbox
shot settings 6 -open settings
shot take 7 -open take

# First start of the real app file, which has no speech model inside: the app gets it by itself.
xcrun simctl uninstall booted $APP
cp -R build/Build/Products/Debug-iphonesimulator/Prompter.app first.app && rm -r first.app/speech
mkdir -p first && rm -rf first/Prompter.app && mv first.app first/Prompter.app
xcrun simctl install booted first/Prompter.app
xcrun simctl privacy booted grant photos-add $APP
DOCS="$(xcrun simctl get_app_container booted $APP data)/Documents"; mkdir -p "$DOCS"
cp hard.*.wav film.mov tests/hard_script.txt "$DOCS/"
shot firststart 5
MODEL="$DOCS/../Library/Application Support/speech-160ms"
for s in $(seq 1 60); do [ -f "$MODEL/encoder.int8.onnx" ] && [ -f "$MODEL/tokens.txt" ] && break; sleep 5; done
ls -l "$MODEL"; echo "speech model after about $((s * 5)) s"
sleep 3
take first -sound hard.stress.wav -record
sleep 2
cat ~/Library/Logs/DiagnosticReports/Prompter*.ips > out/crash.txt 2>/dev/null
xcrun simctl spawn booted log show --last 10m --style compact --predicate 'process == "Prompter" AND messageType == error' 2>/dev/null | tail -200 > out/system.log
true
