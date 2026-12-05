"""Unit tests for hc_graphics.py, the aerc PDF preview's Herdr-app helper.

The stream test drives the real helper against a real pty with a fake `hc`
(HC_BIN) whose `read` prints whatever screen text the test writes, so it checks
the bytes that reach the terminal: transmit, a placement under the token row,
a delete when the token leaves, and a free on stdin EOF.
"""

import base64
import json
import os
import pty
import select
import subprocess
import sys
import time
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import hc_graphics as hg  # noqa: E402


def test_fit_height_bound_page_names_rows():
    gc, gr, img_cols, px_w, px_h, bind = hg.fit(17, 43, 188, 35, 612 / 792)
    assert bind == "r"
    assert gr == 34 and img_cols == 188
    assert px_h == 34 * 43
    assert abs(px_w / px_h - 612 / 792) < 0.01
    assert gc * 17 <= px_w


def test_fit_width_bound_page_names_cols():
    *_, bind = hg.fit(17, 43, 20, 60, 612 / 792)
    assert bind == "c"


def test_fit_rejects_tiny_pane():
    assert hg.fit(17, 43, 3, 40, 0.77) is None
    assert hg.fit(17, 43, 80, 4, 0.77) is None


def test_find_token_row_and_column():
    screen = "header\nFrom: x\n" + " " * 7 + "  page 1/3 [123]\nrest"
    assert hg.find_token(screen, "[123]") == (2, 7)
    assert hg.find_token(screen, "[999]") is None


def test_place_seq_is_one_save_move_place_restore():
    seq = hg.place_seq(42, 6, 3, 30, 20, "r")
    assert seq == "\x1b7\x1b[7;4H\x1b_Ga=p,i=42,p=1,r=20,C=1,q=2\x1b\\\x1b8"
    assert ",c=30," in hg.place_seq(42, 6, 3, 30, 20, "c")


def test_delete_keeps_or_frees():
    assert hg.delete_seq(42, free=False) == "\x1b_Ga=d,d=i,i=42,q=2\x1b\\"
    assert hg.delete_seq(42, free=True) == "\x1b_Ga=d,d=I,i=42,q=2\x1b\\"


def test_transmit_chunks_roundtrip():
    data = os.urandom(10000)
    chunks = hg.transmit_chunks(7, data)
    assert chunks[0].startswith("\x1b_Ga=t,f=100,i=7,q=2,m=1;")
    assert chunks[-1].startswith("\x1b_Gq=2,m=0;")
    payload = "".join(c.split(";", 1)[1][:-2] for c in chunks)
    assert base64.b64decode(payload) == data
    assert all(len(c.split(";", 1)[1]) - 2 <= hg.CHUNK for c in chunks)


def test_cell_size_override_and_default():
    assert hg.cell_size({"AERC_CELL_PX": "9x18"}) == (9, 18)
    assert hg.cell_size({"AERC_CELL_PX": "junk"}) == hg.DEFAULT_CELL
    assert hg.cell_size({}) == hg.DEFAULT_CELL


def test_ancestors_and_tty_use_proc(tmp_path):
    for pid, ppid in ((30, 20), (20, 10), (10, 1)):
        d = tmp_path / str(pid)
        (d / "fd").mkdir(parents=True)
        (d / "status").write_text("Name:\tx\nPPid:\t%d\n" % ppid)
    os.symlink("/dev/pts/6", tmp_path / "10/fd/1")
    os.symlink("/dev/null", tmp_path / "20/fd/1")
    assert hg.ancestors(30, proc=str(tmp_path)) == [30, 20, 10]
    assert hg.terminal_tty(10, proc=str(tmp_path)) == "/dev/pts/6"
    assert hg.terminal_tty(20, proc=str(tmp_path)) is None


def test_info_refuses_a_terminal_we_are_not_in(tmp_path):
    fake = tmp_path / "hc"
    fake.write_text("#!/bin/sh\necho '%s'\n" % json.dumps(
        {"state": "live", "pid": 1, "cols": 80, "rows": 24}))
    fake.chmod(0o755)
    out = subprocess.run([sys.executable, str(HERE / "hc_graphics.py"), "info", "t1"],
                         env={**os.environ, "HC_BIN": str(fake)},
                         capture_output=True, text=True)
    assert out.returncode == 1
    assert "not running inside" in out.stderr


def test_info_accepts_our_own_ancestor(tmp_path):
    master, slave = pty.openpty()
    name = os.ttyname(slave)
    fake = tmp_path / "hc"
    # pid = the shell running the helper's parent chain; use our own pid,
    # which is an ancestor of the helper, with stdout on a real pty.
    fake.write_text("#!/bin/sh\necho '%s'\n" % json.dumps(
        {"state": "live", "pid": os.getpid(), "cols": 120, "rows": 40}))
    fake.chmod(0o755)
    saved = os.dup(1)
    os.dup2(slave, 1)
    try:
        out = subprocess.run([sys.executable, str(HERE / "hc_graphics.py"), "info", "t1"],
                             env={**os.environ, "HC_BIN": str(fake), "AERC_CELL_PX": "9x18"},
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    finally:
        os.dup2(saved, 1)
        os.close(saved)
        os.close(slave)
        os.close(master)
    assert out.returncode == 0, out.stderr
    assert out.stdout.split() == ["9", "18", "120", "40", name]


def _drain(fd, seconds):
    buf = b""
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                buf += os.read(fd, 65536)
            except OSError:
                break
    return buf


def test_stream_places_hides_and_frees(tmp_path):
    master, slave = pty.openpty()
    tty = os.ttyname(slave)
    screen = tmp_path / "screen.txt"
    fake = tmp_path / "hc"
    fake.write_text(
        "#!/usr/bin/env python3\nimport json, sys\n"
        "print(json.dumps({'text': open(%r).read()}))\n" % str(screen))
    fake.chmod(0o755)
    png = tmp_path / "pg-1.png"
    png.write_bytes(b"\x89PNG\r\n\x1a\n" + os.urandom(6000))
    status = tmp_path / "status"
    token = "[4242]"
    screen.write_text("hdr\nhdr\n" + "    " + "  page 1/1 " + token + "\nbody\n")

    proc = subprocess.Popen(
        [sys.executable, str(HERE / "hc_graphics.py"), "stream", "t9", tty, token, str(status)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        env={**os.environ, "HC_BIN": str(fake)})
    try:
        assert proc.stdout.readline().strip() == "ready"
        proc.stdin.write("%s 30 20 60 r\n" % png)
        proc.stdin.flush()
        shown = _drain(master, 1.5)
        image_id = proc.pid & 0x7FFFFFFF
        assert b"\x1b_Ga=t,f=100,i=%d,q=2,m=1;" % image_id in shown
        # token on row 2, filter column 4 -> image row 3, centred in 60 cols
        place = hg.place_seq(image_id, 3, 4 + (60 - 30) // 2, 30, 20, "r").encode()
        assert shown.count(place) == 1
        assert status.read_text().strip() == "shown"

        screen.write_text("hdr\nsome other part\n")
        hidden = _drain(master, 1.5)
        assert hg.delete_seq(image_id, free=False).encode() in hidden
        assert status.read_text().strip() == "hidden"

        screen.write_text("hdr\nhdr\n" + "    " + "  page 1/1 " + token + "\n")
        back = _drain(master, 1.5)
        assert place in back
        assert b"a=t," not in back          # image data is kept, not resent

        proc.stdin.close()
        proc.wait(timeout=5)
        freed = _drain(master, 0.5)
        assert hg.delete_seq(image_id, free=True).encode() in freed
    finally:
        if proc.poll() is None:
            proc.kill()
        os.close(slave)
        os.close(master)


def test_stream_sigterm_frees_image(tmp_path):
    master, slave = pty.openpty()
    tty = os.ttyname(slave)
    fake = tmp_path / "hc"
    fake.write_text("#!/bin/sh\necho '{\"text\": \"\"}'\n")
    fake.chmod(0o755)
    proc = subprocess.Popen(
        [sys.executable, str(HERE / "hc_graphics.py"), "stream", "t9", tty, "[1]", ""],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        env={**os.environ, "HC_BIN": str(fake)})
    try:
        assert proc.stdout.readline().strip() == "ready"
        proc.terminate()
        proc.wait(timeout=5)
        out = _drain(master, 0.5)
        assert hg.delete_seq(proc.pid & 0x7FFFFFFF, free=True).encode() in out
    finally:
        if proc.poll() is None:
            proc.kill()
        os.close(slave)
        os.close(master)


def test_usage_on_bad_args():
    out = subprocess.run([sys.executable, str(HERE / "hc_graphics.py"), "bogus"],
                         capture_output=True, text=True)
    assert out.returncode == 2 and "usage:" in out.stderr


@pytest.mark.parametrize("args", [["fit", "17", "43", "100", "40", "0.77"]])
def test_fit_cli(args):
    out = subprocess.run([sys.executable, str(HERE / "hc_graphics.py"), *args],
                         capture_output=True, text=True)
    assert out.returncode == 0
    gc, gr, cols, w, h, bind = out.stdout.split()
    assert bind == "r" and int(gr) == 39 and int(cols) == 100
