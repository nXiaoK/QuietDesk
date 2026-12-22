#!/usr/bin/env python3
import atexit
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from urllib.parse import urlparse

cfg = json.loads(sys.stdin.readline())
adb = shutil.which("adb")
serial = os.environ.get("QUIETDESK_ASSIST_ANDROID_SERIAL", "emulator-5584")
if not adb or not re.fullmatch(r"emulator-\d+", serial):
    raise SystemExit("This UI fixture requires adb and its isolated Android emulator")
package = "local.quietdesk.mobile.rwp28"

def call(*args):
    return subprocess.check_output([adb, "-s", serial, *args], stderr=subprocess.STDOUT).decode()

def shell(*args):
    return call("shell", shlex.join(map(str, args)))

if call("emu", "avd", "name").splitlines()[0].strip() != "QuietDesk_RWP28":
    raise SystemExit("The fixture requires a disposable AVD named QuietDesk_RWP28")

def cleanup():
    shell("am", "force-stop", package)
    for port in forwarded:
        call("reverse", "--remove", f"tcp:{port}")

forwarded = []
atexit.register(cleanup)

def emit(event):
    print(json.dumps(event), flush=True)

def nodes():
    try:
        path = "/data/local/tmp/rwp28-ui.xml"
        result = shell("uiautomator", "dump", path)
        if "dumped to" not in result:
            return []
        data = call("exec-out", "cat", path)
        return list(ET.fromstring(data).iter("node"))
    except (ET.ParseError, subprocess.CalledProcessError):
        time.sleep(1)
        return []

def locate(predicate, label, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        for node in nodes():
            if predicate(node):
                return node
    raise RuntimeError("Missing UI element " + label)

def text_matches(node, label):
    return node.get("text") == label or node.get("content-desc") == label

def tap(node):
    l, t, r, b = map(int, re.findall(r"\d+", node.get("bounds")))
    shell("input", "tap", (l+r)//2, (t+b)//2)

def hit(label, *alternatives):
    print("UI step: " + label, file=sys.stderr, flush=True)
    tap(locate(lambda node: any(text_matches(node, s) for s in (label, *alternatives)), label))

def rotate(rotation):
    # A previous case can leave the next activity in landscape until relayout.
    shell("cmd", "window", "user-rotation", "free")
    shell("cmd", "window", "user-rotation", "lock", rotation)

def viewport(landscape):
    def matches(node):
        if node.get("class") != "android.widget.FrameLayout" or not node.get("bounds", "").startswith("[0,0]"):
            return False
        _, _, width, height = map(int, re.findall(r"\d+", node.get("bounds")))
        return width != height and (width > height) == landscape
    return locate(matches, "landscape viewport" if landscape else "portrait viewport")

def type_into(label, value):
    hit(label)
    shell("input", "text", value.replace(" ", "%s"))
    shell("input", "keyevent", "KEYCODE_BACK")

def wait_prefix(prefix):
    print("UI state: " + prefix, file=sys.stderr, flush=True)
    return locate(lambda node: node.get("text", "").startswith(prefix), prefix)

for port in [urlparse(cfg["url"]).port, int(cfg["relay"].rsplit(":", 1)[1])]:
    call("reverse", f"tcp:{port}", f"tcp:{port}")
    forwarded.append(port)
if "Success" not in shell("pm", "clear", package):
    raise RuntimeError("Install the isolated local.quietdesk.mobile.rwp28 APK first")
if int(shell("getprop", "ro.build.version.sdk").strip()) >= 33:
    # Keep adb's synthetic ASCII URL and login input out of composing IMEs.
    shell("cmd", "locale", "set-app-locales", package, "--locales", "en-US")
shell("am", "start", "-W", "-n", package + "/local.quietdesk.mobile.MainActivity")
rotate("0")
viewport(landscape=False)
hit("设置", "Settings")
hit("账号", "Account")
type_into("https://", cfg["url"])
hit("连接服务器")
locate(lambda n: cfg["pin"] in n.get("text", "").replace(":", "").lower(), "fixture certificate pin")
hit("信任")
wait_prefix(cfg["url"])
type_into("用户名或邮箱", cfg["user"])
type_into("密码", cfg["password"])
hit("登录")
hit("临时协助")
if cfg["mode"] == "denial":
    type_into("求助者提供的协助码", cfg["code"])
    hit("领取邀请")
else:
    hit("生成邀请")
    assigned = wait_prefix("发给求助者的协助码").get("text")
    emit(assigned.split()[-1])
wait_prefix("等待求助者在现场同意观看")
if cfg["mode"] == "viewing":
    rotate("1")
    viewport(landscape=True)
    wait_prefix("等待求助者在现场同意观看")
    print("UI retained the approval state after rotation", file=sys.stderr, flush=True)
emit("waiting")
if cfg["mode"] == "denial":
    wait_prefix("求助者拒绝了邀请")
    emit("denial")
    sys.exit()
wait_prefix("仅观看。")
screen = nodes()[0]
tap(screen)
shell("input", "keyevent", "KEYCODE_A")
emit("viewing")
if cfg["mode"] == "background":
    shell("input", "keyevent", "KEYCODE_HOME")
    time.sleep(2)
    emit("background")
    sys.exit()
button = locate(lambda n: text_matches(n, "键盘"), "keyboard after grant")
tap(button)
shell("input", "text", "a")
emit("control")
wait_prefix("仅观看。")
tap(screen)
emit("withdrawn")
locate(lambda n: text_matches(n, "生成邀请"), "returned to invite form")
rotate("0")
viewport(landscape=False)
emit("ended")
