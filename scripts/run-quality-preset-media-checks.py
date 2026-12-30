#!/usr/bin/env python3
"""Generate disposable RWP-90 fixtures and compare independent software decoding."""

import json
import re
import subprocess
import sys
import time
from pathlib import Path


def ffmpeg(args):
    result = subprocess.run(
        ["ffmpeg", "-hide_banner", "-nostdin", "-y", "-filter_threads", "2",
         "-filter_complex_threads", "2", *args],
        text=True, capture_output=True, check=False,
    )
    if result.returncode:
        raise SystemExit(result.stderr)
    return result.stderr


def ffprobe(path):
    result = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
         "-show_entries", "stream=codec_name,pix_fmt,color_primaries,color_transfer,color_space,color_range,nb_read_frames",
         "-of", "json", str(path)],
        text=True,
    )
    return json.loads(result)["streams"][0]


def test(output, name, source, codec, pixel_format, fps, frames, rate, pq=False):
    raw = output / (name + "-source.mkv")
    compressed = output / (name + (".hevc" if pq else ".mkv"))
    if isinstance(source, Path):
        input_args = ["-loop", "1", "-framerate", str(fps), "-i", str(source)]
    else:
        input_args = ["-f", "lavfi", "-i", source + (",setparams=range=full" if pq else "")]
    ffmpeg(["-loglevel", "error", *input_args,
            "-frames:v", str(frames), "-pix_fmt", "yuv444p10le", "-c:v", "ffv1", "-threads", "2", str(raw)])
    x265 = "pools=2:frame-threads=1:log-level=error"
    if pq:
        x265 += ":colorprim=smpte432:transfer=smpte2084:colormatrix=bt709:range=full"
    controls = {
        "libx264": ["-preset", "veryfast", "-tune", "zerolatency"],
        "libx265": ["-preset", "ultrafast", "-tune", "zerolatency", "-x265-params", x265],
        "h264_videotoolbox": ["-allow_sw", "0", "-realtime", "1"],
        "hevc_videotoolbox": ["-allow_sw", "0", "-realtime", "1"],
    }[codec]
    color = ["-color_primaries", "smpte432", "-color_trc", "smpte2084",
             "-colorspace", "bt709", "-color_range", "pc"] if pq else []
    began = time.monotonic()
    ffmpeg(["-loglevel", "error", "-threads", "2", "-i", str(raw), "-an", "-c:v", codec, *controls,
            "-threads", "2", "-bf", "0", "-b:v", str(rate), "-pix_fmt", pixel_format, *color, str(compressed)])
    encode_ms = (time.monotonic() - began) * 1000
    stream = ffprobe(compressed)
    assert int(stream["nb_read_frames"]) == frames, (name, stream)
    if pq:
        assert stream.get("color_primaries") == "smpte432", (name, stream)
        assert stream.get("color_transfer") == "smpte2084", (name, stream)
        assert stream["pix_fmt"] == "yuv420p10le", (name, stream)

    # The native FFmpeg decoder reads the compressed file. Compare both paths
    # in a common 4:4:4, 10-bit reference domain, including chroma conversion loss.
    began = time.monotonic()
    input_clock = ["-r", str(fps)] if pq else []
    report = ffmpeg(["-threads", "2", "-c:v", stream["codec_name"], *input_clock, "-i", str(compressed),
                     "-threads", "2", "-i", str(raw),
                     "-filter_complex", "[0:v]format=yuv444p10le[a];[1:v]format=yuv444p10le[b];[a][b]psnr",
                     "-an", "-f", "null", "-"])
    decode_and_compare_ms = (time.monotonic() - began) * 1000
    scores = re.search(r"PSNR (y:[^\n]+)", report)
    assert scores, report
    size = compressed.stat().st_size
    return {"name": name, "encoder": codec, "file_bytes": size, "frames": frames,
            "source_fps": fps, "frame_budget_ms": round(1000 / fps, 2),
            "effective_file_mbps": round(size * 8 * fps / frames / 1e6, 3),
            "encode_process_ms": round(encode_ms, 1), "decode_compare_process_ms": round(decode_and_compare_ms, 1),
            "psnr": scores.group(1), "stream": stream}


def office_page(output):
    glyphs = {
        "T": ("11111", "00100", "00100", "00100", "00100", "00100", "00100"),
        "E": ("11111", "10000", "10000", "11110", "10000", "10000", "11111"),
        "X": ("10001", "10001", "01010", "00100", "01010", "10001", "10001"),
        "0": ("01110", "10001", "10011", "10101", "11001", "10001", "01110"),
        "1": ("00100", "01100", "00100", "00100", "00100", "00100", "01110"),
        "2": ("01110", "10001", "00001", "00110", "01000", "10000", "11111"),
    }
    width, height = 320, 180
    pixels = bytearray((235, 235, 235) * (width * height))
    inks = [(183, 14, 90), (15, 97, 179), (21, 116, 69)]
    for row in range(14):
        for index, char in enumerate("TEXT 012 " * 5):
            if char == " ":
                continue
            for y, mask in enumerate(glyphs[char]):
                for x, dot in enumerate(mask):
                    if dot == "1":
                        pixel = ((7 + 12 * row + y) * width + 12 + 6 * index + x) * 3
                        pixels[pixel:pixel + 3] = bytes(inks[(row + index) % len(inks)])
    path = output / "office.ppm"
    path.write_bytes(f"P6\n{width} {height}\n255\n".encode() + pixels)
    return path

def main():
    output = Path(sys.argv[1])
    output.mkdir(parents=True, exist_ok=True)
    office = office_page(output)
    gradient = "nullsrc=s=320x180:r=60,format=yuv444p10le,geq=lum='128+2*X+Y/4':cb='400+X/3':cr='620-X/3'"
    motion = "testsrc2=s=320x180:r=120"
    rows = [
        test(output, "office-420", office, "libx265", "yuv420p", 30, 18, 350_000),
        test(output, "office-444", office, "libx265", "yuv444p", 30, 18, 350_000),
        test(output, "motion-h264", motion, "libx264", "yuv420p", 120, 36, 400_000),
        test(output, "motion-hevc", motion, "libx265", "yuv420p", 120, 36, 400_000),
        test(output, "gradient-sdr", gradient, "libx265", "yuv420p", 60, 24, 500_000),
        test(output, "gradient-main10-pq", gradient, "libx265", "yuv420p10le", 60, 24, 500_000, pq=True),
    ]
    if "--videotoolbox" in sys.argv[2:]:
        for width, height, fps, codec, rate in [
            (1920, 1080, 60, "h264_videotoolbox", 12_000_000),
            (3840, 2160, 60, "hevc_videotoolbox", 60_000_000),
            (2560, 1440, 120, "hevc_videotoolbox", 30_000_000),
        ]:
            rows.append(test(output, f"vt-{height}p{fps}", f"testsrc2=s={width}x{height}:r={fps}",
                             codec, "yuv420p", fps, 12, rate))
    print(json.dumps(rows, indent=2))


if __name__ == "__main__":
    main()
