"""Isolated Linux PipeWire checks. The UI mode also needs a graphical login."""

import array
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager

transport = sys.argv[1:2] == ["--transport"]
if not __debug__ or len(sys.argv) != (3 if transport else 2):
    sys.exit("Run with Python assertions enabled and pass [--transport] BINARY")
BINARY = sys.argv[2 if transport else 1]
assert os.getuid() != 0
assert {name for _, name in socket.if_nameindex()} == {"lo"}
assert not Path("/dev/snd").exists()
assert os.environ.get("DBUS_SESSION_BUS_ADDRESS")
transient_errors = (sp.CalledProcessError, IndexError)
if not transport:
    import gi
    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi, GLib
    assert os.environ["DISPLAY"].startswith(":")
    transient_errors += (GLib.Error,)
    Atspi.init()


def eventually(check, description):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        try:
            if value := check():
                return value
        except transient_errors:
            pass
        time.sleep(0.04)
    raise AssertionError(f"Timed out waiting for {description}")


def xdotool(*args):
    return sp.check_output(["xdotool", *map(str, args)], stderr=sp.DEVNULL).decode().strip()


def accessible(predicate):
    def search(node):
        if predicate(node):
            return node
        for index in range(node.get_child_count()):
            if found := search(node.get_child_at_index(index)):
                return found
        return None

    return search(Atspi.get_desktop(0))


def press(label, process=None):
    button = eventually(
        lambda: accessible(lambda node: node.get_name() == label and
                           (process is None or node.get_process_id() == process.pid) and
                           node.get_state_set().contains(Atspi.StateType.SHOWING)),
        label,
    )
    assert button.get_action_iface().do_action(0)


def nodes(env):
    records = json.loads(sp.check_output(["pw-dump"], env=env, stderr=sp.DEVNULL, timeout=3))
    return [record["info"]["props"] for record in records if record["type"] == "PipeWire:Interface:Node"]


def virtual_source(env, host=None):
    prefix = "quietdesk_session_mic_" if host is None else f"quietdesk_session_mic_{host.pid}_"
    return next((node for node in nodes(env)
                 if node.get("node.name", "").startswith(prefix)
                 and node.get("media.class") == "Audio/Source"), None)


def end(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(4)
        except sp.TimeoutExpired:
            process.kill()
            process.wait(4)


@contextmanager
def fixture_directory():
    with tempfile.TemporaryDirectory(prefix="quietdesk-mic-") as temp:
        root = Path(temp)
        try:
            yield root
        except Exception:
            for log in root.glob("*.log"):
                if log.stat().st_size:
                    print(f"{log.name}\n{log.read_text(errors='replace')[-2400:]}", file=sys.stderr)
            raise


with fixture_directory() as root, ExitStack() as cleanup:
    config = root / "config"
    (config / "wireplumber/main.lua.d").mkdir(parents=True)
    (config / "wireplumber/main.lua.d/89-fixture.lua").write_text(
        "alsa_monitor.enabled = false\nv4l2_monitor.enabled = false\nlibcamera_monitor.enabled = false\n"
    )
    pipewire = root / "pipewire"
    pipewire.mkdir()
    for name in ("pipewire.conf", "client.conf", "client-rt.conf"):
        source = Path("/usr/share/pipewire") / name
        if name == "client-rt.conf" and not source.exists():
            continue
        shutil.copyfile(source, pipewire / name)
    for name in ("sender", "receiver"):
        (root / name).mkdir(mode=0o700)

    def launch(args, label, **kwargs):
        log = cleanup.enter_context((root / f"{label}.log").open("wb"))
        kwargs.setdefault("stdout", log)
        process = sp.Popen(args, stderr=log, **kwargs)
        cleanup.callback(end, process)
        return process

    def graph(name):
        runtime = root / name
        env = dict(os.environ, XDG_CONFIG_HOME=str(config), XDG_RUNTIME_DIR=str(runtime),
                   PIPEWIRE_RUNTIME_DIR=str(runtime), PIPEWIRE_CONFIG_DIR=str(pipewire),
                   PIPEWIRE_REMOTE="pipewire-0", SDL_AUDIODRIVER="dummy", SDL_VIDEO_ALLOW_SCREENSAVER="1",
                   QUIETDESK_SOFTWARE_DECODE="1", LIBGL_ALWAYS_SOFTWARE="1")
        daemon = launch(["pipewire"], f"{name}-pipewire", env=env)
        eventually(lambda: (runtime / "pipewire-0").is_socket(), f"{name} socket")
        return env, daemon, launch(["wireplumber"], f"{name}-wireplumber", env=env)

    sender, _, _ = graph("sender")
    receiver, receiver_daemon, receiver_manager = graph("receiver")
    flags = ["--rate", "48000", "--channels", "1", "--format", "s16"]
    # Recent pw-cat opens stdin through libsndfile unless raw PCM is explicit.
    # Older PipeWire versions select raw I/O for "-" and lack the option.
    if "--raw" in sp.check_output(["pw-cat", "--help"], text=True, stderr=sp.STDOUT):
        flags.append("--raw")
    period = array.array("h", (int(16000 * math.sin(2 * math.pi * 1000 * i / 48000)) for i in range(48)))
    tone = root / "fixture.raw"
    tone.write_bytes(period.tobytes() * 120_000)
    def synthetic(env, name):
        launch(["pw-cat", "--playback", "--target", "0", *flags, "-P",
                json.dumps({"media.class": "Audio/Source", "node.name": name, "node.virtual": True}), "-"],
               name, stdin=cleanup.enter_context(tone.open("rb")), env=env)
        return eventually(lambda: next((node["object.serial"] for node in nodes(env)
                                        if node.get("node.name") == name), None), name)

    serial = synthetic(sender, "rwp75_synthetic")
    assert [node["node.name"] for node in nodes(sender)
            if node.get("media.class") == "Audio/Source"] == ["rwp75_synthetic"]
    assert not any(node.get("media.class") == "Audio/Source" for node in nodes(receiver))

    def pair(source, microphone=True, capture_env=sender):
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        options = ["--session-microphone"] if microphone else []
        host = launch([BINARY, "share", *options, f"127.0.0.1:{port}"],
                      f"host-{port}", env=receiver)
        press("Start sharing", host)
        regex = r"(?:[0-9A-F]{8}-){7}[0-9A-F]{8}"
        code = eventually(
            lambda: accessible(lambda node: re.search(regex, node.get_name() or "") and
                               node.get_process_id() == host.pid),
            "one-time code",
        )
        code = re.search(regex, code.get_name()).group()
        viewer = launch([BINARY, "view", "--microphone-source", str(source),
                         "address", "127.0.0.1", str(port)], f"viewer-{port}",
                        env=capture_env, stdin=sp.PIPE)
        viewer.stdin.write((code + "\n").encode())
        viewer.stdin.close()
        press("Allow view only", host)
        title = "Mic off" if microphone else "QuietDesk X11.*H.264"
        window = eventually(lambda: xdotool("search", "--onlyvisible", "--all", "--pid", viewer.pid,
                                           "--name", title).splitlines()[0],
                            "connected view-only session")
        assert "View only" in xdotool("getwindowname", window)
        assert not virtual_source(receiver, host)
        return host, viewer, window

    def key(window, number):
        xdotool("windowfocus", window, "key", f"ctrl+alt+shift+{number}")

    def record(device, graph_env=receiver):
        output = root / f"recording-{device['object.serial']}.raw"
        consumer = launch(["pw-record", "--target", str(device["object.serial"]), *flags, "-"],
                          f"capture-{device['object.serial']}", env=graph_env,
                          stdout=cleanup.enter_context(output.open("wb")))
        return consumer, output

    def verify_tone(output):
        minimum = max(48000, output.stat().st_size + 19200)

        def measure():
            # Startup and a graph relink can introduce a discontinuity in the first window.
            if output.stat().st_size < minimum:
                return None
            data = output.read_bytes()[-19200:]
            samples = array.array("h", data)
            rms = math.sqrt(sum(x * x for x in samples) / len(samples))
            spectral = abs(sum(x * complex(math.cos(2 * math.pi * i / 48), math.sin(2 * math.pi * i / 48))
                               for i, x in enumerate(samples))) / len(samples)
            return (data, rms, spectral) if rms > 6000 and spectral > 4500 else None

        data, rms, spectral = eventually(measure, "new app-recorded 1 kHz samples")
        print(f"Consumer 1 kHz component {spectral:.1f}, RMS {rms:.1f}, sha256 {hashlib.sha256(data).hexdigest()}")

    if transport:
        # Exercise the real microphone endpoints over TLS independently of
        # the desktop/login service, in the fixture's single synthetic graph.
        directory = Path(sender["PIPEWIRE_RUNTIME_DIR"])
        (directory / "synthetic-only").touch()
        worker = launch([BINARY, "--ignored", "--exact", "session_microphone::checks::isolated_pipewire",
                         "--nocapture"], "isolated-pipewire",
                        env=dict(sender, QUIETDESK_ISOLATED_PIPEWIRE_CHECK="1"))
        device = eventually(lambda: virtual_source(sender, worker), "approved microphone")
        assert device["node.description"] == "QuietDesk Session Microphone"
        consumer, output = record(device, sender)
        verify_tone(output)
        (directory / "mute").touch()
        before = output.stat().st_size
        eventually(lambda: output.stat().st_size >= before + 96000, "muted recording")
        assert not any(output.read_bytes()[-19200:])
        (directory / "resume").touch()
        time.sleep(0.6)
        verify_tone(output)
        (directory / "revoke").touch()
        eventually(lambda: not virtual_source(sender, worker), "removal after host revoke")
        assert worker.poll() is None
        end(consumer)
        (directory / "removed").touch()
        replacement = eventually(lambda: virtual_source(sender, worker), "fresh consent")
        assert replacement["object.serial"] != device["object.serial"]
        (directory / "disconnect").touch()
        assert worker.wait(timeout=10) == 0
        eventually(lambda: not virtual_source(sender), "removal after disconnect")
        print("PASS private PipeWire graph, TLS, stale consent, mute, resume, revoke and disconnect")
        sys.exit(0)

    host, viewer, window = pair(serial)
    key(window, 7)
    eventually(lambda: "awaiting remote approval" in xdotool("getwindowname", window), "pending consent")
    assert not virtual_source(receiver)
    press("Decline microphone")
    eventually(lambda: "Mic stopped" in xdotool("getwindowname", window), "decline")
    assert not virtual_source(receiver)
    key(window, 7)
    press("Allow microphone")
    device = eventually(lambda: virtual_source(receiver), "selectable virtual microphone")
    assert device["node.description"] == "QuietDesk Session Microphone"
    consumer, output = record(device)
    verify_tone(output)

    key(window, 8)
    eventually(lambda: "Mic muted" in xdotool("getwindowname", window), "sender mute")
    before = output.stat().st_size
    eventually(lambda: output.stat().st_size >= before + 96000, "one second of muted recording")
    assert not any(output.read_bytes()[-19200:])
    print("Consumer received digital silence while muted")
    key(window, 8)
    time.sleep(0.6)
    verify_tone(output)

    press("Stop microphone")
    eventually(lambda: not virtual_source(receiver), "node removal after remote revoke")
    time.sleep(0.3)
    size = output.stat().st_size
    time.sleep(0.4)
    assert output.stat().st_size == size
    print("Remote revoke removed node and stopped new app samples")
    end(consumer)
    end(viewer)
    end(host)

    host, viewer, window = pair(serial)
    key(window, 7)
    press("Allow microphone")
    eventually(lambda: virtual_source(receiver), "node after fresh consent")
    end(receiver_daemon)
    eventually(lambda: "Mic stopped" in xdotool("getwindowname", window), "remote PipeWire loss")
    end(receiver_manager)
    receiver, _, _ = graph("receiver")
    assert not virtual_source(receiver)
    key(window, 7)
    press("Allow microphone")
    device = eventually(lambda: virtual_source(receiver), "source after renewed consent")
    consumer, output = record(device)
    verify_tone(output)
    key(window, 7)
    eventually(lambda: not virtual_source(receiver), "node removal after viewer revoke")
    end(consumer)
    key(window, 7)
    press("Allow microphone")
    eventually(lambda: virtual_source(receiver), "source after viewer renewed consent")
    end(viewer)
    eventually(lambda: not virtual_source(receiver), "node removal after viewer exit")
    end(host)
    print("New pairing and daemon restart required fresh consent; viewer revoke and exit removed nodes")

    host, viewer, window = pair(9223372036854775807)
    key(window, 7)
    press("Allow microphone")
    eventually(lambda: "PipeWire mic unavailable" in xdotool("getwindowname", window),
               "unavailable explicit source")
    eventually(lambda: not virtual_source(receiver), "no virtual node after missing source")
    print("Missing source failed closed despite an available synthetic fallback")

    end(viewer)
    end(host)

    host, viewer, window = pair(serial, microphone=False)
    key(window, 7)
    assert "Mic " not in xdotool("getwindowname", window)
    assert not virtual_source(receiver)
    print("Ordinary share kept the video path and did not negotiate a microphone")
    end(viewer)
    end(host)

    def request_mic(host, window):
        key(window, 7)
        press("Allow microphone", host)

    def expect_label(window, label):
        eventually(lambda: label in xdotool("getwindowname", window), label)

    def expect_live(host, window):
        expect_label(window, "Mic sending")
        return eventually(lambda: virtual_source(receiver, host), "active session microphone")

    def expect_busy(host, window):
        request_mic(host, window)
        expect_label(window, "Mic source in use by another QuietDesk session")
        eventually(lambda: not virtual_source(receiver, host), "refused session node removed")

    first_host, first_viewer, first_window = pair(serial)
    second_host, second_viewer, second_window = pair(serial)
    request_mic(first_host, first_window)
    first_device = expect_live(first_host, first_window)
    consumer, output = record(first_device)
    expect_busy(second_host, second_window)
    verify_tone(output)
    key(first_window, 8)
    expect_label(first_window, "Mic muted")
    expect_busy(second_host, second_window)
    assert virtual_source(receiver, first_host)["object.serial"] == first_device["object.serial"]
    key(first_window, 8)
    expect_label(first_window, "Mic sending")
    print("Same-source consent was refused while the owner was live and muted")

    # An ordinary PipeWire app can still record the physical-side source concurrently.
    direct = root / "direct-recording.raw"
    direct_consumer = launch(["pw-record", "--target", str(serial), *flags, "-"],
                             "direct-capture", env=sender,
                             stdout=cleanup.enter_context(direct.open("wb")))
    verify_tone(direct)
    end(direct_consumer)

    other = synthetic(sender, "rwp75_other_source")
    other_host, other_viewer, other_window = pair(other)
    request_mic(other_host, other_window)
    other_consumer, other_output = record(expect_live(other_host, other_window))
    verify_tone(other_output)
    end(other_consumer)
    end(other_viewer)
    end(other_host)

    independent = synthetic(receiver, "rwp75_other_graph")
    graph_host, graph_viewer, graph_window = pair(independent, capture_env=receiver)
    request_mic(graph_host, graph_window)
    graph_consumer, graph_output = record(expect_live(graph_host, graph_window))
    verify_tone(graph_output)
    verify_tone(output)
    end(graph_consumer)
    end(graph_viewer)
    end(graph_host)
    end(consumer)
    print("Distinct sources worked concurrently in the same graph and in a separate graph")

    press("Stop microphone", first_host)
    expect_label(first_window, "Mic stopped")
    request_mic(second_host, second_window)
    expect_live(second_host, second_window)
    second_viewer.kill()
    second_viewer.wait(4)
    eventually(lambda: not virtual_source(receiver, second_host), "crashed viewer node removed")
    end(second_host)
    request_mic(first_host, first_window)
    expect_live(first_host, first_window)
    first_host.kill()
    first_host.wait(4)
    eventually(lambda: not virtual_source(receiver, first_host), "crashed host node removed")
    replacement_host, _, replacement_window = pair(serial)
    request_mic(replacement_host, replacement_window)
    replacement_consumer, replacement_output = record(expect_live(replacement_host, replacement_window))
    verify_tone(replacement_output)
    end(replacement_consumer)
    press("Stop sharing", replacement_host)
    eventually(lambda: not virtual_source(receiver, replacement_host), "node removed at session end")
    print("Fresh consent acquired the same source after revoke and after either endpoint crashed")
