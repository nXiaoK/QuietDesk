"""Check signed, opt-in reports at the disposable account server after mobile interop."""

import json
from pathlib import Path
import sqlite3
import sys


def check(database, platform):
    with sqlite3.connect(Path(database).resolve().as_uri() + "?mode=ro", uri=True) as db:
        snapshots = db.execute(
            """SELECT payload FROM connection_reports r JOIN devices d ON d.uuid=r.device_uuid
               WHERE d.platform=? AND r.role='viewer' AND r.account_id=d.account_id ORDER BY r.id""",
            (platform,),
        ).fetchall()
    reports = [json.loads(row[0]) for row in snapshots]
    states = [(report["result"], report.get("entry"), report.get("mediaRoute")) for report in reports]
    print(f"{platform} signed reports {states}")
    assert reports and len({report["reportID"] for report in reports}) == len(reports)
    assert any("connectedMs" in report and report.get("controlRoute") == "direct" for report in reports)
    assert any(report["result"] in {"denied", "failed"} for report in reports)
    if platform == "ios":
        # Directory devices and an explicitly entered ID can have the same qd: address.
        assert any(report["entry"] == "account" and report["result"] == "ended"
                   and "firstFrameMs" in report for report in reports)
        assert any(report["entry"] == "id" and "connectedMs" in report for report in reports)
    if platform == "android":
        completed = [report for report in reports if report["result"] == "ended"]
        assert len(completed) == 1
        local = completed[0]
        assert local["reason"] == "local" and local["entry"] == "account"
        assert local["connectedMs"] <= local["firstFrameMs"] <= local["durationMs"]
        assert local["mediaRoute"] == "directCompatibleTCP"
    for report in reports:
        assert report["role"] == "viewer"
        assert report.get("connectedMs", 0) <= report["durationMs"]
        assert not {"username", "host", "address", "uuid", "secret", "pin", "password", "rawLog"} & report.keys()
    print(f"PASS {platform} automatic connection reporting against the disposable server")


if __name__ == "__main__":
    check(*sys.argv[1:])
