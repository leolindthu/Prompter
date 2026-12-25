#!/bin/bash
# Short run: takes in a freshly installed app, with a record of what the main thread does, and pictures in mid-take.
set -uo pipefail
APP=app.libra8269.forest1037; mkdir -p out
ZH=$(say -v '?' | grep -q '^Tingting ' && echo Tingting || say -v '?' | grep -m1 zh_CN | awk '{print $1}')
python3 tests/make_audio.py "$ZH" Samantha stress && mv hard.wav hard.stress.wav && mv hard_timing.json hard_timing.stress.json
curl -fsSL --retry 4 -o 41291.mp4 https://assets.mixkit.co/videos/41291/41291-1080.mp4
avconvert --source 41291.mp4 --output film.mov --preset Preset960x540 --replace > /dev/null
xcrun simctl boot "$1" 2>/dev/null; xcrun simctl bootstatus "$1" -b > /dev/null
fresh() {
  xcrun simctl uninstall booted $APP
  xcrun simctl install booted build/Build/Products/Debug-iphonesimulator/Prompter.app
  xcrun simctl privacy booted grant photos-add $APP
  DOCS="$(xcrun simctl get_app_container booted $APP data)/Documents"; mkdir -p "$DOCS"
  cp hard.stress.wav film.mov tests/hard_script.txt "$DOCS/"
}
take() { # name, arguments
  local name=$1 pid; shift; rm -f "$DOCS/result.txt"
  pid=$(xcrun simctl launch --terminate-running-process booted $APP -test -scriptfile hard_script.txt -sound hard.stress.wav -record "$@" | awk '{print $NF}')
  sample $pid 40 20 -file out/$name.sample > /dev/null 2>&1 &
  if [ $# -gt 0 ]; then for i in 1 2 3 4; do sleep 5; xcrun simctl io booted screenshot out/$name.$i.png 2>/dev/null; done; fi
  for _ in $(seq 1 100); do [ -f "$DOCS/result.txt" ] && break; sleep 1; done
  wait; cp "$DOCS/result.txt" out/$name.txt; cp "$DOCS/last-take.txt" out/$name.log
  python3 tests/score.py out/$name.txt hard_timing.stress.json 11 | grep -E "SC|TAKE"
}
fresh; take fresh1
take again
fresh; take fresh2
take film -video film.mov
take film2 -video film.mov
true
