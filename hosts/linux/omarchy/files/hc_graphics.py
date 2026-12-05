"""Herdr-app (hc) graphics helper for the aerc PDF preview filter.

Modes:

  info <terminal>
      Print "<cell_w> <cell_h> <cols> <rows> <tty>" and exit 0, or exit 1.
      <tty> is the hc terminal's own pty: aerc's OUTER terminal. This is the
      gate: it fails unless this process really runs inside <terminal>.

  fit <cell_w> <cell_h> <term_cols> <term_rows> <aspect>
      Print "<grid_cols> <grid_rows> <img_cols> <px_w> <px_h> <bind>" for a
      page of width/height <aspect> under a one-row indicator, or exit 1.

  stream <terminal> <tty> <token> <status_file>
      Read frame requests from stdin, one per line:
          <png_path> <grid_cols> <grid_rows> <img_cols> <bind>
      and keep the image placed under the filter's indicator line (found by
      <token> in `hc read`) for as long as stdin is open AND the line is on
      screen. Writes "shown" / "hidden" to <status_file>.

WHY THE OUTER TTY. aerc's embedded terminal drops a child's kitty APC, and in
a Herdr-app terminal aerc's own renderer draws images as half-blocks because
the hc pty reports a zero pixel size (TIOCGWINSZ). So nothing the filter
prints can become a picture. Kitty graphics written to the hc terminal's pty
from outside aerc ARE drawn by the app (measured 2026-11-30).

FACTS (measured 2026-11-30, herdr-app 0.1.13):

1. ONE write(2) PER PLACEMENT. A tty write holds the tty's atomic write lock
   for the whole call, so DECSC + CUP + a=p + DECRC in one write cannot be
   split by aerc's output, and DECRC puts aerc's cursor and SGR back. The
   transmit (a=t) is chunked, but it moves no cursor.
2. DIRECT DATA ONLY. A t=f (file path) transmit renders nothing.
3. THE CELL SIZE CANNOT BE ASKED. Replies to a query would arrive on aerc's
   input. The core answers CSI 16t with 9x18 anyway, while the app draws cells
   at about 17x43 device pixels, so DEFAULT_CELL is that measurement and
   AERC_CELL_PX="WxH" overrides it. The placement names only the binding
   dimension (c= or r=), so the terminal keeps the page's aspect whatever the
   cell size really is.
4. A PART SWITCH DOES NOT KILL THE FILTER, and the placement outlives it, so
   the watcher polls for TOKEN and deletes the placement while it is gone.
5. SIGKILL LEAVES THE IMAGE. Nothing is connection-bound; the filter stops
   the helper with SIGTERM, and the handler deletes the image.
"""
import base64
import json
import os
import signal
import subprocess
import sys
import threading
import time

POLL_SECONDS = 0.4
INDENT = 2              # the indicator line starts with this many spaces
CHUNK = 4096            # kitty's maximum base64 payload per chunk
DEFAULT_CELL = (17, 43)


def hc_bin():
    return os.environ.get("HC_BIN") or "hc"


def cell_size(env=None):
    spec = (env if env is not None else os.environ).get("AERC_CELL_PX", "")
    w, sep, h = spec.partition("x")
    if sep and w.isdigit() and h.isdigit() and int(w) > 0 and int(h) > 0:
        return int(w), int(h)
    return DEFAULT_CELL


def hc_json(*args):
    out = subprocess.run([hc_bin(), *args, "--json"], capture_output=True,
                         text=True, timeout=5)
    if out.returncode != 0:
        raise OSError(out.stderr.strip() or "hc %s failed" % args[0])
    return json.loads(out.stdout)


def ancestors(pid, proc="/proc"):
    """pid and every parent up to init."""
    chain = []
    while pid > 1 and pid not in chain:
        chain.append(pid)
        try:
            with open("%s/%d/status" % (proc, pid)) as fh:
                ppid = next(int(line.split()[1]) for line in fh
                            if line.startswith("PPid:"))
        except (OSError, StopIteration, ValueError):
            break
        pid = ppid
    return chain


def terminal_tty(pid, proc="/proc"):
    for fd in (1, 0, 2):
        try:
            path = os.readlink("%s/%d/fd/%d" % (proc, pid, fd))
        except OSError:
            continue
        if path.startswith("/dev/pts/"):
            return path
    return None


def fit(cell_w, cell_h, term_cols, term_rows, aspect):
    """Largest page box under the indicator row, in whole cells.

    bind is the dimension that limits the page: the placement names only that
    one, so the terminal derives the other from the image's own aspect.
    """
    img_cols, img_rows = term_cols, term_rows - 1
    if img_cols < 4 or img_rows < 4 or aspect <= 0:
        return None
    avail_w, avail_h = img_cols * cell_w, img_rows * cell_h
    h, w, bind = avail_h, avail_h * aspect, "r"
    if w > avail_w:
        w, h, bind = avail_w, avail_w / aspect, "c"
    gc = max(1, min(img_cols, int(w // cell_w)))
    gr = max(1, min(img_rows, int(h // cell_h)))
    return gc, gr, img_cols, int(w), int(h), bind


def find_token(text, token):
    """(row, col) of the indicator line on screen, or None.

    col is the screen column the filter's column 0 maps to, recovered from the
    indicator's leading spaces.
    """
    for row, line in enumerate(text.split("\n")):
        if token in line:
            return row, max(0, len(line) - len(line.lstrip(" ")) - INDENT)
    return None


def transmit_chunks(image_id, data):
    payload = base64.b64encode(data).decode("ascii")
    pieces = [payload[i:i + CHUNK] for i in range(0, len(payload), CHUNK)] or [""]
    out = []
    for n, piece in enumerate(pieces):
        more = 1 if n < len(pieces) - 1 else 0
        head = "a=t,f=100,i=%d,q=2," % image_id if n == 0 else "q=2,"
        out.append("\x1b_G%sm=%d;%s\x1b\\" % (head, more, piece))
    return out


def place_seq(image_id, row, col, gc, gr, bind):
    size = "r=%d" % gr if bind == "r" else "c=%d" % gc
    return ("\x1b7\x1b[%d;%dH\x1b_Ga=p,i=%d,p=1,%s,C=1,q=2\x1b\\\x1b8"
            % (row + 1, col + 1, image_id, size))


def delete_seq(image_id, free):
    return "\x1b_Ga=d,d=%s,i=%d,q=2\x1b\\" % ("I" if free else "i", image_id)


def mode_info(terminal):
    term = hc_json("get", terminal)
    if term.get("state") != "live":
        sys.stderr.write("hc terminal %s is not live\n" % terminal)
        return 1
    pid = int(term["pid"])
    if pid not in ancestors(os.getpid()):
        sys.stderr.write("not running inside hc terminal %s\n" % terminal)
        return 1
    tty = terminal_tty(pid)
    if not tty or not os.access(tty, os.W_OK):
        sys.stderr.write("hc terminal %s has no writable pty\n" % terminal)
        return 1
    cw, ch = cell_size()
    print(cw, ch, int(term["cols"]), int(term["rows"]), tty)
    return 0


def mode_fit(argv):
    cw, ch, cols, rows = (int(v) for v in argv[:4])
    box = fit(cw, ch, cols, rows, float(argv[4]))
    if box is None:
        return 1
    print(*box)
    return 0


def mode_stream(terminal, tty, token, status_file):
    fd = os.open(tty, os.O_WRONLY | os.O_NOCTTY)
    image_id = os.getpid() & 0x7FFFFFFF
    lock = threading.Lock()
    want: dict = {"frame": None}
    sent: dict = {"path": None, "key": None}
    status: list = [None]

    def write(seq):
        os.write(fd, seq.encode("ascii"))

    def write_status(value):
        if status_file and value != status[0]:
            try:
                with open(status_file, "w") as fh:
                    fh.write(value + "\n")
            except OSError:
                pass
            status[0] = value

    def finish(*_):
        with lock:
            try:
                write(delete_seq(image_id, free=True))
            except OSError:
                pass
        os._exit(0)

    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, finish)

    def screen():
        return hc_json("read", terminal).get("text", "")

    def watcher():
        while True:
            time.sleep(POLL_SECONDS)
            frame = want["frame"]
            if frame is None:
                continue
            try:
                pos = find_token(screen(), token)
            except (OSError, ValueError, subprocess.TimeoutExpired):
                continue
            with lock:
                try:
                    if pos is None:
                        if sent["key"] is not None:
                            write(delete_seq(image_id, free=False))
                            sent["key"] = None
                        write_status("hidden")
                        continue
                    row, col = pos
                    path, gc, gr, img_cols, bind = frame
                    gc, gr, img_cols = int(gc), int(gr), int(img_cols)
                    place_col = col + max(0, (img_cols - gc) // 2)
                    key = (path, place_col, row + 1, gc, gr, bind)
                    if sent["path"] != path:
                        with open(path, "rb") as fh:
                            data = fh.read()
                        for chunk in transmit_chunks(image_id, data):
                            write(chunk)
                        sent["path"], sent["key"] = path, None
                    if key != sent["key"]:
                        write(place_seq(image_id, row + 1, place_col, gc, gr, bind))
                        sent["key"] = key
                    write_status("shown")
                except OSError:
                    os._exit(1)

    threading.Thread(target=watcher, daemon=True).start()
    sys.stdout.write("ready\n")
    sys.stdout.flush()
    for line in sys.stdin:
        parts = line.split()
        if len(parts) == 5:
            want["frame"] = tuple(parts)
    finish()
    return 0


USAGE = ("usage: hc_graphics.py info <terminal>\n"
         "       hc_graphics.py fit <cell_w> <cell_h> <cols> <rows> <aspect>\n"
         "       hc_graphics.py stream <terminal> <tty> <token> <status_file>\n")


def main(argv):
    mode, args = (argv[1], argv[2:]) if len(argv) > 1 else (None, [])
    try:
        if mode == "info" and len(args) == 1:
            return mode_info(args[0])
        if mode == "fit" and len(args) == 5:
            return mode_fit(args)
        if mode == "stream" and len(args) == 4:
            return mode_stream(*args)
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as exc:
        sys.stderr.write("hc graphics error: %s\n" % exc)
        return 1
    sys.stderr.write(USAGE)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
