#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

work="${QUIETDESK_RECORDING_BUILD_DIR:-$PWD/work/windows-recording-checks}"
mkdir -p "$work"
fixture="$(mktemp -d "$work/fixture.XXXXXX")"
export QUIETDESK_RECORDING_FIXTURE="$(cd "$fixture" && pwd)"
export PATH="$(bash scripts/windows-cmake.sh):$PATH"

# These packets contain a test pattern and locally generated audio. No screen or audio device is opened.
ffmpeg -nostdin -hide_banner -loglevel error -f lavfi -i testsrc2=size=320x180:rate=30 -frames:v 45     -pix_fmt yuv420p -c:v libx264 -x264-params aud=1:keyint=30:scenecut=0:bframes=0:threads=1 -f h264 "$fixture/intro.h264"
ffmpeg -nostdin -hide_banner -loglevel error -f lavfi -i testsrc2=size=640x360:rate=30 -frames:v 45     -pix_fmt yuv420p -c:v libx265 -x265-params aud=1:keyint=30:scenecut=0:bframes=0:pools=1:frame-threads=1 -f hevc "$fixture/repeat.hevc"

test_bin="$(cd windows && cargo test --locked -j 2 -p quietdesk-desktop-native --lib --no-run --message-format=json | python3 -c '
import json, sys
for line in sys.stdin:
    row = json.loads(line)
    if row.get("executable") and row["profile"]["test"]:
        print(row["executable"])
    elif row.get("reason") == "compiler-message":
        sys.stderr.write(row["message"].get("rendered", ""))
')"
"$test_bin" --ignored --exact recording::tests::writes_playable_audio_video_segments_across_codec_and_resolution_changes

"$test_bin" --exact recording::tests::records_main10_pq_with_the_correct_configuration_box
"$test_bin" --exact recording::tests::records_surround_with_an_explicit_opus_decoder_mapping

# Let one fragment fit and make a later flush fail through the real file API.
packet_cut="$(ffprobe -v error -show_entries packet=size -of csv=p=0 "$fixture/intro.h264" | python3 -c '
import sys
sizes = [int(line.strip()) for line in sys.stdin if line.strip()]
print((sum(sizes) + sum(sizes[:31])) // 2)
')"
python3 - "$packet_cut" "$test_bin" <<'PYLIMIT'
import os, resource, signal, sys
limit, binary = sys.argv[1:]
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
resource.setrlimit(resource.RLIMIT_FSIZE, (int(limit), int(limit)))
os.execv(binary, [binary, "--ignored", "--exact", "recording::tests::filesystem_write_failure_is_reported_and_retains_completed_fragments"])
PYLIMIT
for file in "$fixture"/*.mp4; do
    echo "Independent decode: $file"
    ffprobe -v error -show_entries stream=codec_name,width,height,channels,start_time,duration,nb_read_frames -count_frames "$file"
    ffmpeg -nostdin -v error -xerror -i "$file" -f null -
done

python3 - "$fixture" <<'PYPROBE'
import cmath, json, math, pathlib, struct, subprocess, sys
root = pathlib.Path(sys.argv[1])
for filename, codec, size, frames in (
    ("synthetic.mp4", "h264", (320, 180), 45),
    ("synthetic-002.mp4", "hevc", (640, 360), 45),
    ("limited.mp4", "h264", (320, 180), 31),
):
    result = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_frames", "-show_streams", "-of", "json", str(root / filename)]
    )
    video, *audio = json.loads(result)["streams"]
    assert (video["codec_name"], (video["width"], video["height"]), int(video["nb_read_frames"])) == (codec, size, frames)
    if audio:
        track, = audio
        assert track["codec_name"] == "opus" and track["channels"] == 2 and int(track["nb_read_frames"]) == 69
        assert abs(float(track["start_time"]) - 0.100) <= 0.001, track
    assert bool(audio) == (filename != "limited.mp4")

hdr = subprocess.check_output(
    ["ffprobe", "-v", "error", "-show_streams", "-of", "json", str(root / "main10-pq.mp4")]
)
video, = json.loads(hdr)["streams"]
assert (video["profile"], video["pix_fmt"], video["color_range"]) == ("Main 10", "yuv420p10le", "pc")
assert (video["color_primaries"], video["color_transfer"], video["color_space"]) == ("smpte432", "smpte2084", "bt709")

frequencies = (400, 550, 700, 100, 850, 1000, 1150, 1300)
for channels, layout in ((6, "5.1"), (8, "7.1")):
    path = str(root / f"surround-{channels}.mp4")
    stream, = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_streams", "-of", "json", path]
    ))["streams"]
    assert (stream["codec_name"], stream["channels"], stream["channel_layout"]) == ("opus", channels, layout), stream
    raw = subprocess.check_output(
        ["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", path, "-map", "0:a:0", "-f", "f32le", "-"]
    )
    frames = list(struct.iter_unpack("<" + "f" * channels, raw))[4800:24000]
    assert len(frames) == 19200, (layout, len(frames))
    for channel, expected in enumerate(frequencies[:channels]):
        levels = {}
        for frequency in frequencies[:channels]:
            angle = 2 * math.pi * frequency / 48000
            levels[frequency] = abs(sum(frame[channel] * cmath.exp(-1j * angle * t) for t, frame in enumerate(frames))) * 2 / len(frames)
        assert levels[expected] > 0.04 and levels[expected] > 4 * max(value for hz, value in levels.items() if hz != expected), (layout, channel, levels)
    print(f"Opus {layout}: all WAVE-order speaker markers verified by independent FFmpeg decode")
PYPROBE
