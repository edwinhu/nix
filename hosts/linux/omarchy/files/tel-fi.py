"""Open a tel: link as a Google Fi web call with the number filled in.

Registered as the x-scheme-handler/tel handler via "Google Fi Calls.desktop".
Fi's web dialer (messages.google.com/fiwebcalls/calls/new) takes no URL
parameter for the number, so this opens the page as a webapp and types the
number into its search box over Chromium's CDP port (9222, always on here).
It never presses Enter: the call starts only when you do, which is the
desired behaviour for a link you may have clicked by accident. If CDP is not
reachable, the number goes to the clipboard and a notification says so.
"""

import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

import websocket

CDP = "http://127.0.0.1:9222"
DIALER = "https://messages.google.com/fiwebcalls/calls/new"
PROFILE = os.environ.get("TEL_FI_PROFILE", "Default")


def e164(url: str) -> str | None:
    if not url.startswith("tel:"):
        return None
    raw = urllib.parse.unquote(url[4:].split(";", 1)[0])
    digits = re.sub(r"\D", "", raw)
    if not digits:
        return None
    if raw.startswith("+"):
        return "+" + digits
    # A bare 10-digit number is NANP; anything else passes through with a +
    # rather than a guessed country code.
    return "+1" + digits if len(digits) == 10 else "+" + digits


def launcher() -> str:
    for cand in (
        "/usr/bin/omarchy-launch-webapp",
        os.path.expanduser("~/.local/share/omarchy/bin/omarchy-launch-webapp"),
    ):
        if os.access(cand, os.X_OK):
            return cand
    return "omarchy-launch-webapp"


def targets() -> list[dict]:
    with urllib.request.urlopen(f"{CDP}/json/list", timeout=2) as r:
        return json.load(r)


def fill(ws_url: str, number: str) -> bool:
    ws = websocket.create_connection(ws_url, timeout=10, suppress_origin=True)
    expr = (
        "(()=>{const i=[...document.querySelectorAll('input')].find(e=>"
        "/phone number/i.test(e.getAttribute('aria-label')||''))"
        "||document.querySelector('input');"
        "if(!i)return false;i.focus();i.select();"
        f"document.execCommand('insertText',false,{json.dumps(number)});"
        f"return i.value==={json.dumps(number)}}})()"
    )
    ws.send(json.dumps({"id": 1, "method": "Runtime.evaluate",
                        "params": {"expression": expr, "returnByValue": True}}))
    while True:
        msg = json.loads(ws.recv())
        if msg.get("id") == 1:
            ws.close()
            return bool(msg.get("result", {}).get("result", {}).get("value"))


def fallback(number: str, why: str) -> None:
    subprocess.run(["wl-copy", number], check=False)
    subprocess.run(["notify-send", "Google Fi call",
                    f"{number} copied: paste it into the dialer ({why})"], check=False)


def main() -> None:
    number = e164(sys.argv[1] if len(sys.argv) > 1 else "")
    before = set()
    try:
        before = {t["id"] for t in targets()}
    except OSError:
        pass
    subprocess.Popen([launcher(), DIALER, f"--profile-directory={PROFILE}"])
    if not number:
        return
    deadline = time.time() + 20
    while time.time() < deadline:
        time.sleep(0.5)
        try:
            new = [t for t in targets() if t.get("type") == "page"
                   and "fiwebcalls/calls/new" in t.get("url", "")
                   and t["id"] not in before]
        except OSError:
            continue
        if not new:
            continue
        # The page renders its input a moment after the target appears.
        for _ in range(20):
            try:
                if fill(new[0]["webSocketDebuggerUrl"], number):
                    return
            except Exception:
                pass
            time.sleep(0.5)
        break
    fallback(number, "could not fill the dialer")


if __name__ == "__main__":
    main()
