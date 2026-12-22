"""Exercise the production Swift/Rust QDP1 peers against one shared virtual clock.

Each line carries milliseconds, announced peer port (0 = no new candidates),
a network change bit, and zero or more sourcePort:base64 packets. Replies
contain the selected port, payload count and destinationPort:base64 packets.
Port 0 carries authenticated relay checks. A tick is 50 ms one-way latency.
"""

import base64
import itertools
import select
import subprocess
import sys


def launch(binary, side, scenario, generation):
    disabled = scenario == ("viewer-off" if side == 0 else "host-off")
    return subprocess.Popen([binary, str(side), "off" if disabled else "on", str(generation)],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def stop(process):
    process.stdin.close()
    try:
        if process.wait(timeout=3):
            raise RuntimeError("peer exited with an error")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        process.stdout.close()


def tick(process, ms, candidate, changed, incoming):
    process.stdin.write(" ".join([str(ms), str(candidate), str(int(changed)), *incoming]) + "\n")
    process.stdin.flush()
    if not select.select([process.stdout], [], [], 5)[0]:
        raise TimeoutError(f"peer hung at {ms} ms")
    selected, frames, *packets = process.stdout.readline().split()
    return int(selected), int(frames), packets


def simulate(pair, scenario):
    ports = [51000, 52000]
    peers = []
    incoming = [[], []]
    expected = scenario not in ("viewer-off", "host-off", "blocked")
    first = [0, 500 if scenario == "late-host" else 0]
    before = after = dropped = suppressed = replies = 0
    stays_direct = expected and scenario != "recurring-loss"
    # Failure detected by the viewer uses a 30 s hold-down without a new candidate.
    stable_at = {"host-gap": 36000, "legacy-gap": 40000, "recurring-loss": 20000}.get(scenario, 6000)
    try:
        # An isolated outage can still bias the loss history several seconds
        # after re-nomination. Watch past the full five-second downgrade timer.
        tail = 10000 if scenario.startswith("gap-") else 3000
        for ms in range(0, stable_at + tail, 50):
            reconnect = scenario == "reconnect" and ms == 3000
            if not peers or reconnect:
                while peers:
                    stop(peers.pop())
                # Keep in-flight packets. Both new agents must ignore stale traffic.
                for side, binary in enumerate(pair):
                    peers.append(launch(binary, side, scenario, 2 if reconnect else 1))
            moved = scenario == "rebind" and ms == 3000
            if moved:
                ports[1] += 101
            outgoing = [[], []]
            for side, peer in enumerate(peers):
                if ms < first[side]:
                    continue
                other = 1 - side
                announced = ms == first[side] or reconnect or (scenario == "rebind" and ms == 3450)
                selected, frames, packets = tick(peer, ms, ports[other] if announced else 0,
                                                  moved and side == 1, incoming[side])
                if frames > 1 or (side == 1 and frames) or (reconnect and frames):
                    raise AssertionError(f"unexpected delivery at {ms} ms")
                if not expected and (selected or frames):
                    raise AssertionError(f"unavailable path selected at {ms} ms")
                if scenario == "legacy-gap" and ms == 7000 and selected:
                    raise AssertionError(f"side {side} retained a stale nomination")
                if ms >= stable_at and selected != (ports[other] if stays_direct else 0):
                    raise AssertionError(f"side {side} selected the wrong path at {ms} ms")
                if 1500 <= ms < 3000:
                    before += frames
                if ms >= stable_at:
                    after += frames
                for packet in packets:
                    port, payload = packet.split(":")
                    if int(port):
                        if int(port) != ports[other] or scenario == "blocked":
                            continue
                        if scenario == "first-loss" and ms == 0:
                            dropped += 1
                            continue
                        if side == 0 and scenario.startswith("gap-") and 3000 <= ms < 3000 + int(scenario[4:]):
                            dropped += 1
                            continue
                        if side == 1 and scenario == "host-gap" and 3000 <= ms < 4050:
                            dropped += 1
                            continue
                        if side == 1 and scenario == "recurring-loss" and ms >= 3000 and base64.b64decode(payload, validate=True)[5] == 2:
                            # Drop bursts of CheckAck, keeping video and nominations live.
                            replies += 1
                            if (replies - 1) % 18 < 5:
                                dropped += 1
                                continue
                        if side == 0 and scenario == "legacy-gap" and ms >= 3000:
                            # Legacy viewers kept checking, but never repeated a confirmed
                            # nomination (QDP1 kind 3). Allow nominations in the next round.
                            if ms < 30000 and base64.b64decode(payload, validate=True)[5] == 3:
                                suppressed += 1
                                continue
                            if ms < 4050:
                                dropped += 1
                                continue
                    copy = f"{ports[side] if int(port) else 0}:{payload}"
                    outgoing[other].append(copy)
                    if scenario == "duplicates":
                        outgoing[other].append(copy)
            incoming = outgoing
        if scenario.startswith(("gap-", "first-loss", "host-gap")) and dropped == 0:
            raise AssertionError("loss injection missed every packet")
        if scenario == "legacy-gap" and not (dropped and suppressed):
            raise AssertionError("did not exercise both the outage and missing re-nomination")
        if scenario == "recurring-loss" and dropped <= 5:
            raise AssertionError("did not exercise a second loss burst")
        counts = (30 if expected else 0, tail // 50 if stays_direct else 0)
        if (before, after) != counts:
            raise AssertionError(f"wrong direct payload counts {before}, {after} (expected {counts})")
    finally:
        for peer in peers:
            stop(peer)


def main(swift, rust):
    cases = ("normal", "first-loss", "late-host", "gap-850", "gap-1050", "recurring-loss",
             "host-gap", "legacy-gap", "rebind", "reconnect", "duplicates", "blocked", "viewer-off", "host-off")
    binaries = {"Swift": swift, "Rust": rust}
    for viewer, host in itertools.product(binaries, repeat=2):
        for case in cases:
            try:
                simulate((binaries[viewer], binaries[host]), case)
            except Exception as error:
                raise RuntimeError(f"viewer={viewer} host={host} case={case}") from error
            print(f"PASS QDP1 {viewer} -> {host} {case}", flush=True)


if __name__ == "__main__":
    main(*sys.argv[1:])
