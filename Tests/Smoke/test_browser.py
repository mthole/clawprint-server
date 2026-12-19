"""Optional Chromium integration test. Requires Node and playwright-core on NODE_PATH."""
from pathlib import Path
import json
import os
import subprocess

import test_multiple as twin
import test_stack as t


def check(devices, mixed=False):
    a, b, _, editor, viewer, _, _, principals, _ = devices
    twin.update("fixture", "RUNNING", subtask_name="Garden hose clip", mc_percent=63)
    if mixed:
        twin.update("fixture-b", "RUNNING", subtask_name="Window planter", mc_percent=24,
                    mapping=[0], lights_report=[], layer_num=37)
    else:
        twin.update("fixture-b", "PAUSE", subtask_name="Window planter", mc_percent=24,
                    stg_cur=6, hms=[dict(attr=402691840, code=196609)])
    twin.until(lambda: twin.get(f"{twin.BROWSER}/{b}/status", editor),
               lambda s: s.get("printer", {}).get("state") == ("RUNNING" if mixed else "PAUSE"), "second ready")
    assert t.HOST == "127.0.0.1" and t.PROJECT.startswith("clawprint-test-")
    script = Path(__file__).with_name("browser.cjs")
    with subprocess.Popen(["node", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        try:
            json.dump(dict(url=t.BASE, a=a, b=b, mixed=mixed, editor=editor["Cookie"], viewer=viewer["Cookie"],
                           editorID=principals[1], viewerID=principals[2]), proc.stdin)
            proc.stdin.write("\n")
            proc.stdin.flush()
            for line in proc.stdout:
                if line.strip() == "REVOKE":
                    t.operator("printers", "revoke", b, principals[1])
                    proc.stdin.write("REVOKED\n")
                    proc.stdin.flush()
                elif line.strip() == "SHARE":
                    t.operator("printers", "share", b, principals[1])
                    proc.stdin.write("SHARED\n")
                    proc.stdin.flush()
                elif line.startswith("PASS"):
                    print(line.strip(), flush=True)
            assert proc.wait(timeout=90) == 0
            assert twin.deliveries("fixture") == ([] if mixed else ["pause"])
            assert not twin.deliveries("fixture-b")
        finally:
            if proc.poll() is None:
                proc.terminate()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    if os.getenv("CLAWPRINT_MIXED") == "1":
        import test_models
        with test_models.mixed() as devices:
            check(devices, mixed=True)
    else:
        try:
            check(twin.boot())
        finally:
            t.compose("down", "--volumes", "--timeout", "5")
