# Omarchy (Arch Linux) on Framework Desktop (AMD Ryzen AI Max, x86_64)
# Minimal nix config - dotfiles managed separately.
# Modeled on hosts/linux/alarm (the aarch64/Asahi Omarchy host); the two share
# the same Omarchy desktop-entry + package set and differ only by architecture,
# which is handled in flake.nix (userHosts + the doublecmd/beeper overlays).
{ config, pkgs, lib, user, userInfo, self, agenix, ... }:

let
  iconDir = ../../../modules/linux/desktop-icons;

  # carillon's only hook. carillon cannot filter, so this decides which arrivals
  # notify: a sender Eddy has written to (local notmuch Sent history), Gmail
  # IMPORTANT/STARRED, or a Graph flag / high importance. Everything else stays
  # silent. One journal line per arrival (sender + id, no subject) records the
  # decision; a failed lookup counts as no match.
  # Popup click target: bring up aerc in its own Ghostty window. It does not
  # open the specific message: aerc has no open-by-id command (2026-11-24).
  aercOpenMessage = pkgs.writeShellApplication {
    name = "aerc-open-message";
    runtimeInputs = [ pkgs.jq pkgs.coreutils pkgs.procps pkgs.util-linux ];
    text = ''
      # aerc lives in its own Ghostty window (class org.omarchy.aerc). An aerc
      # running with no such window (2026-11-24: Ghostty windows that never
      # mapped) still owns the IPC socket and swallows every command, so when no
      # window exists, stop any stray aerc before launching a fresh one.
      sock="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/aerc.sock"
      # Act only on a successful hyprctl read: a failed one must never kill a
      # visible aerc.
      clients=$(hyprctl clients -j 2>/dev/null || true)
      if [ -n "$clients" ] && ! printf '%s' "$clients" | jq -e 'any(.[]; .class == "org.omarchy.aerc")' >/dev/null 2>&1; then
        # Stop only an aerc whose parent terminal owns no window: never one a
        # visible window (and maybe an open composer) belongs to.
        wins=$(printf '%s' "$clients" | jq -r '.[].pid')
        for a in $(pgrep -x .aerc-wrapped || true); do
          pp=$(ps -o ppid= -p "$a" | tr -d ' ')
          if ! printf '%s\n' "$wins" | grep -qx "$pp"; then
            logger -t aerc-open-message -- "stopping windowless aerc $a (parent $pp)"
            kill "$a" 2>/dev/null || true
          fi
        done
        for _ in $(seq 1 10); do pgrep -x .aerc-wrapped >/dev/null || break; sleep 0.5; done
        pgrep -x .aerc-wrapped >/dev/null || rm -f "$sock"
      fi
      omarchy-launch-or-focus-tui aerc >/dev/null 2>&1 || true
    '';
  };
  carillonArrival = pkgs.writeShellApplication {
    name = "carillon-arrival";
    runtimeInputs = [ pkgs.notmuch pkgs.himalaya pkgs.jq pkgs.libnotify pkgs.gnugrep pkgs.coreutils ];
    text = ''
      acct=$1
      addr=''${senderAddress:-''${sender_address:-}}
      if [ -z "$addr" ]; then
        addr=$(printf '%s' "''${sender:-}" | grep -oE '[^<> "]+@[^<> "]+' | tail -n1 || true)
      fi
      addr=$(printf '%s' "$addr" | tr '[:upper:]' '[:lower:]')
      reason=""
      case "$addr" in
        ""|ehu@law.virginia.edu|eddyhu@gmail.com|vwh7mb@virginia.edu) reason="" ;;
        *)
          me='(from:ehu@law.virginia.edu or from:eddyhu@gmail.com or from:vwh7mb@virginia.edu)'
          # Role mailboxes (a store's help@, GitHub's notifications@) are not
          # people, even if Eddy once wrote to them.
          if ! printf '%s' "''${addr%%@*}" | grep -qiE '^(help|support|customer(service|care)?|care|info|hello|hi|team|contact|news(letter)?|notifications?|notify|alerts?|updates?|marketing|sales|billing|orders?|receipts?|accounts?|service|mailer(-daemon)?|bounces?|do-?not-?reply|no-?reply)([-_.+].*)?$'; then
            n=$(notmuch count "$me and (to:\"$addr\" or cc:\"$addr\")" 2>/dev/null || echo 0)
            [ "''${n:-0}" -gt 0 ] && reason="known"
          fi
          if [ -z "$reason" ] && [ -n "''${id:-}" ]; then
            if [ "$acct" = personal ]; then
              labels=$(himalaya gmail messages get -a personal --format minimal --json "$id" 2>/dev/null \
                | jq -r '(.labelIds // .["label-ids"] // []) | join(",")' || true)
              case ",$labels," in *,IMPORTANT,*) reason="important" ;; *,STARRED,*) reason="starred" ;; esac
            else
              meta=$(himalaya msgraph message get -a work --json "$id" 2>/dev/null \
                | jq -r '"\(.importance // "")/\(.flag.flagStatus // "")"' || true)
              case "$meta" in high/*) reason="high-importance" ;; */flagged) reason="flagged" ;; esac
            fi
          fi
          ;;
      esac
      printf 'arrival [%s] from %s id=%s notify=%s\n' "$acct" "''${sender:-?}" "''${id:-?}" "''${reason:-no}"
      if [ -n "$reason" ]; then
        label=Work; [ "$acct" = personal ] && label=Personal
        # Click opens the message in aerc (aerc-open-message). Backgrounded:
        # --wait blocks until the popup is clicked, dismissed or expires.
        (
          act=$(notify-send -a carillon --action=default=Open --wait "$label: ''${sender:-?}" "''${subject:-}" 2>/dev/null || true)
          if [ "$act" = default ]; then ${lib.getExe aercOpenMessage} "$acct" "''${id:-}" >/dev/null 2>&1 || true; fi
        ) </dev/null >/dev/null 2>&1 &
      fi
    '';
  };

  # neverest-mail-sync.service: one incremental two-way neverest pass per
  # account into the mail store the mail-bridge-pimdir-* listeners serve, then
  # a classify refresh of that account's views. Never --init.
  # `neverest-mail-sync [work|personal]`: no argument syncs both (the timer);
  # neverest-mail-sync@<acct> is the push paths' per-account run.
  neverestMailStore = "${config.home.homeDirectory}/.local/state/neverest-mail";
  mailBridgePimdirDb = acct: "${config.home.homeDirectory}/.local/state/mail-bridge-pimdir/uidmap-${acct}.db";
  neverestMailSync = pkgs.writeShellScript "neverest-mail-sync" ''
    set -u
    # classify brokers its tokens through these (work: Graph, personal: Gmail).
    export MAIL_BRIDGE_TOKEN_CMD="${lib.getExe pkgs.ortie} -a msgraph token show"
    export MAIL_BRIDGE_GMAIL_TOKEN_CMD="${lib.getExe pkgs.ortie} -a google token show"
    cfg=${config.xdg.configHome}/neverest/mail.toml
    rt=''${XDG_RUNTIME_DIR:?}
    flock=${pkgs.util-linux}/bin/flock

    # A request is a want-<acct> marker, written BEFORE trying the lock. The
    # holder releases the lock and only then looks for markers, so a request
    # that lost the race is either seen by the holder or takes the lock itself.
    for a in ''${1:-work personal}; do
      case "$a" in work|personal) : > "$rt/neverest-mail-sync.want-$a" ;; *) echo "unknown account: $a" >&2; exit 2 ;; esac
    done
    exec 9>"$rt/neverest-mail-sync.lock"
    if ! $flock -n 9; then echo "skip: lock held; ''${1:-work personal} queued for the holder"; exit 0; fi

    failed=0
    for round in 1 2 3; do
      # Skips leave the markers, so the next run serves them.
      # The weekday morning briefing (duet-inputs-morning.timer, Mon-Fri 07:45,
      # runs 1.5-4.5 min; Persistent, so it can also start late) reads both inboxes.
      dow=$(${pkgs.coreutils}/bin/date +%u); hm=$(${pkgs.coreutils}/bin/date +%H%M)
      if (( dow <= 5 && 10#$hm >= 740 && 10#$hm < 755 )); then echo "skip: 07:40-07:55 weekday morning-briefing window"; exit "$failed"; fi
      st=$(/usr/bin/systemctl --user show -p ActiveState --value duet-inputs-morning.service 2>/dev/null || true)
      if [[ $st == activating || $st == active ]]; then echo "skip: morning briefing (duet-inputs-morning) is running"; exit "$failed"; fi
      # -o cat drops the timestamp and [pid], which would otherwise match 403/429.
      n=$(/usr/bin/journalctl --user -u carillon --since -15min --no-pager -o cat 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -ciE 'rate.?limit|403|quota|429' || true)
      if (( ''${n:-0} > 0 )); then echo "skip: carillon logged $n quota/rate-limit lines in the last 15 min"; exit "$failed"; fi

      accts=""
      for a in work personal; do
        if [[ -e $rt/neverest-mail-sync.want-$a ]]; then rm -f "$rt/neverest-mail-sync.want-$a"; accts="$accts $a"; fi
      done
      [[ -n $accts ]] || break
      (( round == 1 )) || echo "round $round for$accts: requested while the lock was held"
      for acct in $accts; do
        ${pkgs.coreutils}/bin/timeout 1200 ${lib.getExe pkgs.neverest} -c "$cfg" sync -a "$acct"
        rc=$?
        if (( rc != 0 )); then echo "neverest sync $acct failed rc=$rc" >&2; failed=1; fi
        # A classify failure never fails the run or skips the other account.
        ${pkgs.coreutils}/bin/timeout 300 ${pkgs.mail-bridge-pimdir}/bin/mail-bridge classify \
          --account "$acct" --pimdir ${neverestMailStore} --db "${config.home.homeDirectory}/.local/state/mail-bridge-pimdir/uidmap-$acct.db"
        echo "classify $acct rc=$?"
      done
      $flock -u 9
      # Not compgen: the store's non-interactive bash lacks it.
      wants=("$rt"/neverest-mail-sync.want-*); [[ -e ''${wants[0]} ]] || break
      $flock -n 9 || { echo "another run took the lock; it serves the queued requests"; break; }
    done
    exit "$failed"
  '';

  # The push paths' refresh commands. mail-bridge splits a --refresh-command
  # on whitespace and spawns it without a shell, so the pimdir kick lives in a
  # wrapper script: the mbsync pull runs exactly as before and its exit code is
  # what the receiver sees; the pimdir sync is queued (marker) and started
  # without waiting.
  mbsyncPushRefresh = {
    work =
      "${pkgs.python3}/bin/python3 ${./files/mbsync-guarded.py} "
      + "${pkgs.isync}/bin/mbsync /home/eh/.mbsyncrc ${pkgs.notmuch}/bin/notmuch work:INBOX --wait 360 "
      # --tagger takes all remaining argv: this string is whitespace-split with no shell, so no quotes.
      + "--tagger ${pkgs.python3}/bin/python3 ${./files/notmuch-tag-bridge.py}";
    personal =
      "${pkgs.python3}/bin/python3 ${./files/mbsync-guarded.py} "
      + "${pkgs.isync}/bin/mbsync /home/eh/.mbsyncrc ${pkgs.notmuch}/bin/notmuch personal --wait 360";
  };
  # The pimdir sync is started FIRST: the mbsync pull can wait minutes on its
  # lock or a Gmail socket timeout, and the aerc tabs read the pimdir store.
  pushRefreshWithPimdir = acct: pkgs.writeShellScript "push-refresh-${acct}" ''
    rt=''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}
    # The marker covers a push landing while neverest-mail-sync@${acct} is
    # already running, when `start` is a no-op.
    : > "$rt/neverest-mail-sync.want-${acct}"
    if /usr/bin/systemctl --user start --no-block neverest-mail-sync@${acct}.service; then
      echo "push: started neverest-mail-sync@${acct}" | /usr/bin/systemd-cat -t neverest-push-${acct}
    else
      echo "push: could not start neverest-mail-sync@${acct}" | /usr/bin/systemd-cat -t neverest-push-${acct} -p warning
    fi
    ${mbsyncPushRefresh.${acct}}
  '';

  # carillon's pimdir.hooks.on-alarm-trigger: an Outlook reminder (a VALARM in
  # the neverest store) reaching its trigger. Critical from app "notify-send"
  # is the one combination omarchy-shell shows through Do Not Disturb, and a
  # critical toast stays up until dismissed.
  carillonMeetingAlarm = pkgs.writeShellApplication {
    name = "carillon-meeting-alarm";
    runtimeInputs = [ pkgs.libnotify pkgs.coreutils ];
    text = ''
      when=$(date -d "''${at:-}" '+%-I:%M %p' 2>/dev/null || printf '%s' "''${at:-}")
      notify-send -u critical "''${summary:-Meeting} at $when" "Reminder (''${kind:-event})"
      printf 'alarm %s at %s uid=%s\n' "''${summary:-?}" "''${at:-?}" "''${uid:-?}"
    '';
  };

  # Network-isolated Chawan text renderer for `mail-preview --text`. Shared with
  # packages.<system>.mail-preview in flake.nix; the rationale for every flag
  # lives next to the derivation.
  aercChawanHtml = pkgs.callPackage ../../../modules/shared/chawan-html.nix { };

  # Python helper for the PDF preview filter: speaks herdr's socket API.
  aercPdfHelper = pkgs.writeText "herdr-graphics.py" ''
"""herdr pane-graphics helper for the aerc PDF preview filter.

Modes:

  info <sock> <pane_id>
      Print "<cell_w> <cell_h> <pane_cols> <pane_rows>" and exit 0, or exit 1
      on any error. This is the GATE -- see fact 1.

  stream <sock> <pane_id> <token> <status_file>
      Read frame requests from stdin, one per line:
          <png_path> <grid_cols> <grid_rows> <viewport_cols>
      and keep the image on screen for as long as this process lives AND the
      filter's indicator line (identified by <token>) is actually visible in
      the pane. Writes "shown" / "hidden" / "blocked" to <status_file> so the
      filter can tell the user when it is waiting on another part's stream.

      Note the filter does NOT pass a row/column: the helper MEASURES where the
      indicator actually is (fact 6) and derives placement from that.

FACTS ESTABLISHED THE HARD WAY. Do not rediscover these.

1. pane.graphics.info IS THE ONLY HONEST GATE. pane.graphics.set returns
   {"result":{"type":"ok"}} even on a pane that cannot render anything -- it
   stores the image regardless of whether any client can composite it. info()
   is the only call that fails loudly (cell_size_unavailable).

2. USE THE STREAM, NOT set(). set() rejects image data over 512 KiB
   ("image_too_large"), and a full-pane page at exact cell resolution is over
   that, so set() cannot do this job at all. The stream has no such limit
   (verified: a 585,198-byte PNG that set() refuses transmits fine). The stream
   is also connection-bound -- when this process dies, including SIGKILL, herdr
   emits a kitty delete for the image.

3. AERC DOES NOT KILL THE FILTER ON A PART SWITCH. Measured: Ctrl+j/Ctrl+k
   switches the pane to another part, no delete is emitted, and both the filter
   and this helper stay alive. So fact 2's teardown never fires, and without the
   watcher below the page stays painted over whatever part you switched to.

4. ONLY THE STREAM OWNER CAN CLEAR A STREAM-OWNED IMAGE, AND THERE IS EXACTLY
   ONE STREAM PER PANE. pane.graphics.clear from another connection returns
   stream_conflict and does nothing. "Hide" is therefore implemented by closing
   our own stream (herdr turns that into a delete) and "restore" by reopening.

5. A MESSAGE WITH TWO PDF PARTS RUNS TWO FILTERS AT ONCE, COMPETING FOR THAT
   ONE STREAM. aerc starts a filter per part and keeps them all alive. The
   loser gets stream_conflict. It must NOT treat that as fatal: it has to keep
   retrying and take the stream over once the other part is hidden and releases
   it. That is why the stream is opened lazily in the watcher, not at startup,
   and why the token must be UNIQUE PER PROCESS -- with a shared marker each
   helper sees the other's identical indicator line, concludes it is still
   visible, never releases, and the two deadlock.

6. DO NOT COMPUTE THE VERTICAL OFFSET ARITHMETICALLY. aerc's parts list grows
   with the number of attachments, so the chrome below the viewer is not a
   fixed height: measured 4 rows for text+2 PDFs (parts list + status) versus 1
   for a lone PDF. The old `pane_rows - term_rows - 1` overshot by exactly the
   extra part lines and pushed the page down the pane. We locate the token's
   ACTUAL row in the pane text and place the image directly under it, which is
   correct for any layout.
"""
import json
import socket
import struct
import sys
import threading
import time

POLL_SECONDS = 0.4
INDENT = 2          # our indicator line starts with this many spaces


def connect(sock_path):
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(10)
    s.connect(sock_path)
    return s


def recv_line(s):
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(65536)
        if not chunk:
            raise EOFError("server closed connection")
        buf += chunk
    return buf.split(b"\n", 1)[0].decode()


def png_size(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    return struct.unpack(">II", data[16:24])


def rpc(sock_path, method, params):
    """One-shot request on its own connection. The streaming socket cannot be
    reused for this: once upgraded it only accepts frame headers."""
    s = connect(sock_path)
    try:
        s.sendall((json.dumps({"id": "r", "method": method, "params": params}) + "\n").encode())
        return json.loads(recv_line(s))
    finally:
        s.close()


def open_stream(sock_path, pane_id):
    s = connect(sock_path)
    s.sendall((json.dumps({"id": "s", "method": "pane.graphics.stream",
                           "params": {"pane_id": pane_id}}) + "\n").encode())
    reply = json.loads(recv_line(s))
    if "error" in reply:
        s.close()
        raise OSError(reply["error"].get("code", "stream_open_failed"))
    # Now a frame transport, not JSON-RPC: a header line then exactly
    # data_length raw bytes. It never acks, so errors are invisible here --
    # which is why info() gates first.
    s.settimeout(None)
    return s


def mode_info(sock_path, pane_id):
    reply = rpc(sock_path, "pane.graphics.info", {"pane_id": pane_id})
    if "error" in reply:
        sys.stderr.write("herdr graphics unavailable: %s\n"
                         % reply["error"].get("code", "unknown"))
        return 1
    r = reply["result"]
    cw, ch = int(r["cell_width_px"]), int(r["cell_height_px"])
    if cw <= 0 or ch <= 0:
        sys.stderr.write("herdr graphics unavailable: zero cell size\n")
        return 1

    reply = rpc(sock_path, "pane.layout", {})
    if "error" in reply:
        sys.stderr.write("pane layout unavailable: %s\n"
                         % reply["error"].get("code", "unknown"))
        return 1
    layout = reply["result"]["layout"]
    rect = None
    for p in layout.get("panes", []):
        if p.get("pane_id") == pane_id:
            rect = p["rect"]
    if rect is None:
        rect = layout.get("area")
    if not rect:
        sys.stderr.write("pane layout has no rect for %s\n" % pane_id)
        return 1
    print(cw, ch, int(rect["width"]), int(rect["height"]))
    return 0


def find_token(sock_path, pane_id, token):
    """Return (row, col) of our indicator line, or None if it is not on screen.

    col is the pane column our terminal's column 0 maps to, recovered from the
    indicator's leading whitespace.
    """
    reply = rpc(sock_path, "pane.read",
                {"pane_id": pane_id, "source": "visible", "format": "text"})
    text = reply.get("result", {}).get("read", {}).get("text")
    if not text:
        return None
    for row, line in enumerate(text.split("\n")):
        if token in line:
            return row, max(0, (len(line) - len(line.lstrip(" "))) - INDENT)
    return None


def mode_stream(sock_path, pane_id, token, status_file):
    conn = {"s": None}
    want = {"frame": None}      # (png_path, gc, gr, img_cols)
    sent = {"key": None}
    status = [None]

    def write_status(value):
        if status_file and value != status[0]:
            try:
                with open(status_file, "w") as fh:
                    fh.write(value + "\n")
            except OSError:
                pass
            status[0] = value

    def send_frame(path, gc, gr, col, row):
        with open(path, "rb") as fh:
            data = fh.read()
        w, h = png_size(data)
        header = {
            "format": "png", "image_width": w, "image_height": h,
            "data_length": len(data),
            "placement": {"grid_cols": int(gc), "grid_rows": int(gr),
                          "viewport_col": int(col), "viewport_row": int(row)},
        }
        conn["s"].sendall((json.dumps(header) + "\n").encode())
        conn["s"].sendall(data)

    def release():
        if conn["s"] is not None:
            try:
                conn["s"].close()
            except OSError:
                pass
            conn["s"] = None
            sent["key"] = None

    def watcher():
        while True:
            time.sleep(POLL_SECONDS)
            frame = want["frame"]
            if frame is None:
                continue
            try:
                pos = find_token(sock_path, pane_id, token)
            except Exception:
                continue

            if pos is None:                      # we are not the displayed part
                release()
                write_status("hidden")
                continue

            row, col = pos
            path, gc, gr, img_cols = frame
            place_col = col + max(0, (int(img_cols) - int(gc)) // 2)
            place_row = row + 1                  # directly under the indicator
            key = (path, gc, gr, place_col, place_row)

            if conn["s"] is None:
                try:
                    conn["s"] = open_stream(sock_path, pane_id)
                except OSError:
                    # Another part's filter holds the single per-pane stream.
                    # Keep retrying; it releases as soon as it is hidden.
                    write_status("blocked")
                    continue
                sent["key"] = None
            if key != sent["key"]:
                try:
                    send_frame(path, gc, gr, place_col, place_row)
                    sent["key"] = key
                except (OSError, ValueError, struct.error):
                    release()
                    write_status("blocked")
                    continue
            write_status("shown")

    threading.Thread(target=watcher, daemon=True).start()

    sys.stdout.write("ready\n")
    sys.stdout.flush()
    for line in sys.stdin:
        parts = line.split()
        if len(parts) != 4:
            continue
        want["frame"] = tuple(parts)
        sent["key"] = None                       # force a resend for the new page
    return 0


def main():
    if len(sys.argv) < 4:
        sys.stderr.write(
            "usage: herdr_graphics.py info <sock> <pane>\n"
            "       herdr_graphics.py stream <sock> <pane> <token> <status_file>\n")
        return 2
    mode, sock_path, pane_id = sys.argv[1], sys.argv[2], sys.argv[3]
    try:
        if mode == "info":
            return mode_info(sock_path, pane_id)
        if mode == "stream":
            token = sys.argv[4] if len(sys.argv) > 4 else None
            status_file = sys.argv[5] if len(sys.argv) > 5 else None
            if not token:
                sys.stderr.write("stream mode requires a token\n")
                return 2
            return mode_stream(sock_path, pane_id, token, status_file)
    except (OSError, EOFError, ValueError) as exc:
        sys.stderr.write("herdr graphics error: %s\n" % exc)
        return 1
    sys.stderr.write("unknown mode %r\n" % mode)
    return 2


if __name__ == "__main__":
    sys.exit(main())
  '';

  aercPdfPreview = pkgs.writeShellScript "aerc-pdf-preview" ''
    export PATH=${lib.makeBinPath [ pkgs.poppler-utils pkgs.python3 pkgs.coreutils pkgs.gawk pkgs.ncurses pkgs.libsixel ]}:$PATH
    export AERC_PDF_HELPER=${aercPdfHelper}
# aerc `!` filter: inline PDF page preview, rendered by herdr's pane-graphics
# API rather than by anything aerc can see.
#
# WHY THIS WORKS WHERE EVERY IN-BAND APPROACH FAILED
# --------------------------------------------------
# aerc's embedded terminal PARSES AND DISCARDS kitty graphics APC sequences, so
# a filter can never draw an image by writing escapes to its own stdout. This
# filter never tries: it asks herdr, over herdr's unix socket, to composite the
# image into the PANE. The bytes never pass through aerc. Placement is in grid
# cells relative to the pane, so none of the pixel geometry that killed the
# ueberzugpp attempt (pixels-per-cell, hosting window rect) is needed.
#
# NINE FACTS THAT COST A LOT OF TIME TO ESTABLISH -- do not rediscover them:
#
# 1. pane.graphics.info IS THE ONLY HONEST GATE. pane.graphics.set returns
#    {"result":{"type":"ok"}} even for a pane that cannot possibly render --
#    it stores the image regardless. info() is the only call that fails loudly
#    (cell_size_unavailable) when nothing can be composited.
#
# 2. THE GATE NEEDS A POST-FLAG herdr CLIENT. Cell size is probed from the host
#    terminal (CSI 16t) by each herdr CLIENT at client startup, and only when
#    experimental.kitty_graphics is already enabled. A client that started
#    before the flag was set reports cell_width_px=0 forever, and
#    `herdr server reload-config` does NOT fix it -- the client process itself
#    has to restart. Net effect: this filter degrades to the notice until the
#    user's own herdr client has been restarted at least once since the flag
#    went on. That is expected, and it is why the fallback has to be good.
#    (An earlier theory that the client's viewport had to match the layout's
#    was wrong; the real mechanism is the race in fact 9.)
#
# 3. herdr CROPS, IT DOES NOT SCALE. The placement's grid_cols/grid_rows set
#    kitty's SOURCE-CROP rect to grid_cols*cell_w x grid_rows*cell_h. Handing
#    it an image larger than that shows the top-left corner of the page; handing
#    it a smaller one leaves the rest of the rect stale. So the page MUST be
#    rendered at exactly grid_cols*cell_w x grid_rows*cell_h pixels. Rendering
#    small and expecting herdr to scale up does not work.
#
# 4. set() CAPS IMAGE DATA AT 512 KiB; THE STREAM DOES NOT. A full-pane page at
#    exact cell resolution exceeds the cap, so set() cannot do this job at all.
#    The stream also ties the image to the connection: when the streaming
#    process dies -- including SIGKILL -- herdr deletes the image by itself.
#    That is why the helper is held open for the filter's whole life instead of
#    firing one request and exiting. It makes q, :close and aerc exiting clean
#    with no signal from aerc.
#
# 5. AERC DOES NOT KILL THE FILTER ON A PART SWITCH, so fact 4 does not cover
#    the case that matters most. Measured: Ctrl+k moves the pane to another
#    part, no delete is emitted, and both this script and the helper stay
#    alive -- the page stays painted over whatever you switched to. aerc also
#    REUSES the same filter when you switch back. The only observable signal is
#    our own indicator line leaving the pane, so the helper polls pane.read for
#    TOKEN. Hiding must be done BY THE STREAM OWNER: pane.graphics.clear from
#    any other connection returns stream_conflict and does nothing.
#
# 6. TWO PDF ATTACHMENTS => TWO FILTERS COMPETING FOR ONE STREAM. aerc starts a
#    filter per part and keeps them all running, but herdr allows exactly one
#    graphics stream per pane. The loser must NOT give up: it retries until the
#    other part is hidden and releases. Hence TOKEN is unique per process (a
#    shared marker makes each helper see the other's identical indicator, never
#    release, and deadlock), and "cannot get the stream" shows the notice as a
#    WAITING state that clears itself, not a permanent failure.
#
# 7. THE VERTICAL OFFSET MUST BE MEASURED, NOT COMPUTED. aerc's parts list grows
#    with the attachment count, so the chrome under the viewer is not fixed:
#    4 rows for text+2 PDFs versus 1 for a lone PDF. The old
#    `pane_rows - term_rows - 1` overshot by exactly the extra part lines and
#    pushed the page down the pane. The helper now finds TOKEN's real row.
#
# 8. DO NOT TRY TO DEBUG THIS WITH herdr's TRACE LOGGING. The kitty compositor
#    has an inviting trace vocabulary (`clipped_placement: success|...`) and the
#    callsite symbols are in the nixpkgs binary, but the build is tracing's
#    release_max_level_debug, so those events can NEVER fire (HERDR_LOG=trace
#    yields 0 TRACE lines). To see whether an image reached the terminal, run
#    the herdr client under a pty relay and read the kitty APC on the wire
#    (a=t transmit / a=p place / a=d delete).
#
# 9. THE GATE IS RACY WHILE ANY PRE-FLAG CLIENT IS ATTACHED. herdr keeps ONE
#    global host cell size and every client rewrites it, so a client reporting
#    cell_width_px=0 re-reports it on every new client connect and can clobber
#    a good value. A non-zero but WRONG value is possible too, from a client
#    with a different cell size (e.g. an SSH client at 8x16 rather than the
#    local 16x36) -- and since herdr crops rather than scales, that renders at
#    the wrong scale rather than failing cleanly.
set -u

TMP=$(mktemp -d) || exit 0
HELPER_PID=""
# The key loop below reads single bytes from /dev/tty. Left in cooked mode the
# tty driver ECHOES each one, so paging with j/k types "jjkk" across the page
# you are looking at. Turn echo off (and canonical mode with it, so a keypress
# arrives without Enter) for the filter's life, and put the terminal back the
# way it was on every exit path -- aerc reuses this terminal.
STTY_SAVED=""
if [ -r /dev/tty ]; then
  STTY_SAVED=$(stty -g < /dev/tty 2>/dev/null || true)
  [ -n "$STTY_SAVED" ] && stty -echo -icanon min 1 time 0 < /dev/tty 2>/dev/null || true
fi
cleanup() {
  [ -n "$STTY_SAVED" ] && stty "$STTY_SAVED" < /dev/tty 2>/dev/null || true
  [ -n "$HELPER_PID" ] && kill "$HELPER_PID" 2>/dev/null
  exec 3>&- 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM HUP

cat > "$TMP/in.pdf"

# ---------------------------------------------------------------- notice path
# The accepted floor. Reached whenever the preview cannot be trusted -- never
# leave the pane blank, which is the failure mode already shipped once.
# Under the `!` filter form aerc closes the terminal as soon as we exit, so the
# notice has to be held on screen rather than printed and abandoned.
notice() {
  local pages size
  pages=$(pdfinfo "$TMP/in.pdf" 2>/dev/null | awk '/^Pages:/{print $2}')
  size=$(du -h "$TMP/in.pdf" 2>/dev/null | awk '{print $1}')
  if [ -z "''${pages:-}" ]; then
    printf '  Not a readable PDF. Press o to open it anyway, or | to pipe it.\n'
  else
    printf '  PDF — %s pages, %sB. Press o to open in hylo.\n' "''${pages:-?}" "''${size:-?}"
  fi
  [ -n "''${1:-}" ] && printf '  (inline preview unavailable: %s)\n' "$1"
  # Hold until aerc tears the viewer down (:close, q, or aerc exiting). Note
  # a part switch does NOT kill us -- see fact 5 -- but the notice is plain
  # text, so a stale one is harmless where a stale image would not be.
  # Keys come from /dev/tty, NOT stdin -- stdin is the PDF pipe and is at EOF,
  # so reading it here would return instantly and blank the pane.
  if [ -r /dev/tty ]; then
    while IFS= read -r -N1 _key < /dev/tty; do :; done
  fi
  exit 0
}

# ------------------------------------------------------------------- hc / sixel
# Inside a Herdr-app (hc) terminal there is no herdr TUI socket to composite
# through, so draw the page as SIXEL: aerc's embedded terminal decodes sixel and
# re-encodes it for the outer terminal (the same path the text/html filter
# uses). The pane-graphics path below stays for HERDR_PANE_ID.
#
# MEASURED 2026-11-05: the Herdr app does NOT render sixel (DA1 there is
# `62;22`, no `4`; a direct img2sixel dump in an hc terminal paints nothing),
# and aerc drops the kitty APC it does render. So this branch only paints when
# the outer terminal really takes sixel, opted into with AERC_PDF_SIXEL=1;
# otherwise the notice (page count, `o` to open) holds the pane instead of a
# silent blank.
if [ -z "''${HERDR_PANE_ID:-}" ] && [ -n "''${HC_TERMINAL_ID:-}" ]; then
  [ "''${AERC_PDF_SIXEL:-}" = 1 ] || notice "no inline graphics in Herdr-app terminals"
  command -v pdfinfo  >/dev/null 2>&1 || notice "pdfinfo missing"
  command -v pdftoppm >/dev/null 2>&1 || notice "pdftoppm missing"
  SIXELER=""
  if command -v img2sixel >/dev/null 2>&1; then SIXELER="img2sixel"
  elif command -v chafa >/dev/null 2>&1; then SIXELER="chafa"
  else notice "no sixel encoder"; fi
  INFO_PDF=$(pdfinfo "$TMP/in.pdf" 2>/dev/null) || notice "unreadable PDF"
  NPAGES=$(printf '%s\n' "$INFO_PDF" | awk '/^Pages:/{print $2}')
  [ -n "''${NPAGES:-}" ] || notice "unreadable PDF"
  ASPECT=$(printf '%s\n' "$INFO_PDF" | awk '/^Page size:/{if ($5>0) printf "%.6f", $3/$5}')
  [ -n "''${ASPECT:-}" ] || ASPECT=0.772727
  # No socket to ask for the cell size, and aerc's terminal reports no pixel
  # size (xpixel=0), so take it from AERC_CELL_PX ("WxH") or the 16x36 of this
  # host's ghostty.
  CW=16; CH=36
  case "''${AERC_CELL_PX:-}" in
    [0-9]*x[0-9]*) CW=''${AERC_CELL_PX%x*}; CH=''${AERC_CELL_PX#*x} ;;
  esac
  COLS=''${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}
  ROWS=''${LINES:-$(tput lines 2>/dev/null || echo 24)}
  # Row 0 is the page indicator; leave one spare row and column so the image
  # never scrolls the viewer.
  read -r PX_W PX_H <<< "$(awk -v c="$COLS" -v r="$ROWS" -v cw="$CW" -v ch="$CH" -v a="$ASPECT" 'BEGIN {
    aw = (c - 2) * cw; ah = (r - 3) * ch
    if (aw < 50 || ah < 50) { print 0, 0; exit }
    h = ah; w = h * a
    if (w > aw) { w = aw; h = w / a }
    printf "%d %d", w, h }')"
  [ "''${PX_W:-0}" -gt 0 ] || notice "pane too small"
  hc_page=1
  hc_show() {
    local n="$1" out="$TMP/pg-$1.png"
    if [ ! -f "$out" ]; then
      pdftoppm -png -f "$n" -l "$n" -scale-to-x "$PX_W" -scale-to-y "$PX_H" \
        "$TMP/in.pdf" "$TMP/raw-$n" 2>/dev/null || return 1
      mv "$TMP/raw-$n"*.png "$out" 2>/dev/null || return 1
    fi
    printf '\033[2J\033[H  page %s/%s\n' "$n" "$NPAGES"
    if [ "$SIXELER" = "img2sixel" ]; then img2sixel "$out" 2>/dev/null
    else chafa -f sixel -s "$((COLS - 2))x$((ROWS - 3))" "$out" 2>/dev/null; fi
  }
  hc_show "$hc_page" || printf '  page %s: render failed\n' "$hc_page"
  if [ -r /dev/tty ]; then
    while IFS= read -r -N1 key < /dev/tty; do
      case "$key" in
        j|n) [ "$hc_page" -lt "$NPAGES" ] && { hc_page=$((hc_page + 1)); hc_show "$hc_page"; } ;;
        k|p) [ "$hc_page" -gt 1 ] && { hc_page=$((hc_page - 1)); hc_show "$hc_page"; } ;;
        q) break ;;
      esac
    done
  fi
  exit 0
fi

# ---------------------------------------------------------------------- gate
HELPER="''${AERC_PDF_HELPER:-}"
[ -n "$HELPER" ] || HELPER="$(dirname "$0")/herdr_graphics.py"

command -v pdfinfo  >/dev/null 2>&1 || notice "pdfinfo missing"
command -v pdftoppm >/dev/null 2>&1 || notice "pdftoppm missing"
command -v python3  >/dev/null 2>&1 || notice "python3 missing"
[ -r "$HELPER" ]                    || notice "helper missing"
[ -n "''${HERDR_PANE_ID:-}" ]         || notice "not in a herdr pane"

SOCK="''${HERDR_SOCKET_PATH:-$HOME/.config/herdr/herdr.sock}"
[ -S "$SOCK" ] || notice "no herdr socket"

INFO=$(python3 "$HELPER" info "$SOCK" "$HERDR_PANE_ID" 2>/dev/null) || notice "graphics unavailable"
read -r CELL_W CELL_H PANE_COLS PANE_ROWS <<< "$INFO"
case "$CELL_W$CELL_H$PANE_COLS$PANE_ROWS" in '''|*[!0-9]*) notice "bad geometry" ;; esac

INFO_PDF=$(pdfinfo "$TMP/in.pdf" 2>/dev/null) || notice "unreadable PDF"
NPAGES=$(printf '%s\n' "$INFO_PDF" | awk '/^Pages:/{print $2}')
SIZE=$(du -h "$TMP/in.pdf" 2>/dev/null | awk '{print $1}')
[ -n "''${NPAGES:-}" ] || notice "unreadable PDF"
ASPECT=$(printf '%s\n' "$INFO_PDF" | awk '/^Page size:/{if ($5>0) printf "%.6f", $3/$5}')
[ -n "''${ASPECT:-}" ] || ASPECT=0.772727

# ------------------------------------------------------------------ geometry
# The filter's own terminal is aerc's message-viewer sub-rect, somewhere inside
# the herdr pane. Placement is pane-relative, so we need that offset. aerc puts
# the viewer flush to the right edge of the pane, with the status line below it.
TERM_COLS=''${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}
TERM_ROWS=''${LINES:-$(tput lines 2>/dev/null || echo 24)}


# Row 0 of our terminal keeps the page indicator; the image occupies the rest.
# We compute only the SIZE here. The POSITION is measured by the helper from
# where our indicator actually lands in the pane (fact 7).
PLACE=$(python3 -c '
import sys
cell_w, cell_h, term_cols, term_rows, aspect = (
    int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]),
    float(sys.argv[5]))

img_cols = term_cols
img_rows = term_rows - 1          # row 0 is the indicator line
if img_cols < 4 or img_rows < 4:
    raise SystemExit(1)

avail_w, avail_h = img_cols * cell_w, img_rows * cell_h
h = avail_h
w = h * aspect
if w > avail_w:
    w = avail_w
    h = w / aspect

# Snap to whole cells so the crop rect and the rendered image agree exactly.
gc = max(1, min(img_cols, int(w // cell_w)))
gr = max(1, min(img_rows, int(h // cell_h)))
print(gc, gr, img_cols, gc * cell_w, gr * cell_h)
' "$CELL_W" "$CELL_H" "$TERM_COLS" "$TERM_ROWS" "$ASPECT" 2>/dev/null) \
  || notice "pane too small"
read -r GC GR IMG_COLS PX_W PX_H <<< "$PLACE"

# -------------------------------------------------------------------- stream
FIFO="$TMP/ctl"
STATUS="$TMP/status"
mkfifo "$FIFO" || notice "no fifo"
# TOKEN must be UNIQUE PER PROCESS (fact 6): two PDF attachments mean two
# filters running at once, and with a shared marker each helper would see the
# other's identical indicator line, believe itself still visible, never release
# the single per-pane stream, and deadlock. $$ plus a clock read is enough.
# $$ is unique among the concurrently-live filters, which is all that matters;
# the brackets keep it from matching digits elsewhere in the pane text.
TOKEN="[$$]"
python3 "$HELPER" stream "$SOCK" "$HERDR_PANE_ID" "$TOKEN" "$STATUS" \
  < "$FIFO" > "$TMP/ready" 2>"''${AERC_PDF_DEBUG:-/dev/null}" &
HELPER_PID=$!
exec 3> "$FIFO"

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$TMP/ready" ] && break
  kill -0 "$HELPER_PID" 2>/dev/null || break
  sleep 0.1
done
[ -s "$TMP/ready" ] || notice "helper did not start"

# --------------------------------------------------------------------- pages
render_page() {
  local n="$1" out="$TMP/pg-$1.png"
  if [ ! -f "$out" ]; then
    # Exact pixel size: herdr crops to grid_cols*cell_w x grid_rows*cell_h, so
    # anything else shows a cropped edge (fact 3).
    pdftoppm -png -f "$n" -l "$n" -scale-to-x "$PX_W" -scale-to-y "$PX_H" \
      "$TMP/in.pdf" "$TMP/raw-$n" 2>/dev/null || return 1
    mv "$TMP/raw-$n"*.png "$out" 2>/dev/null || return 1
  fi
  printf '%s %s %s %s\n' "$out" "$GC" "$GR" "$IMG_COLS" >&3
}

page=1
last_state=""
draw() {
  local state="$1"
  # Page counter only. The j/k and q hints used to be spelled out here, but the
  # line sits above every page you look at and you already know the bindings.
  # The line itself is NOT decorative and must not be dropped: the helper finds
  # TOKEN's row to place the image (fact 7) and polls for it to notice a part
  # switch (fact 5). Keep the INDENT spaces and keep TOKEN greppable in the
  # pane's TEXT — it is dimmed for the eye, not removed from the buffer.
  printf '\033[2J\033[H  page %s/%s\033[2;90m %s\033[0m\n' \
    "$page" "$NPAGES" "$TOKEN"
  # Never a silent blank pane: while another part's filter holds the stream we
  # show the notice, and it clears itself the moment we get the image up.
  if [ "$state" != "shown" ]; then
    printf '\n  PDF — %s pages, %sB. Press o to open in hylo.\n' "$NPAGES" "$SIZE"
    [ "$state" = "blocked" ] && \
      printf '  (waiting for the other attachment'\'''s preview to release…)\n'
  fi
  last_state="$state"
}

show() {
  if ! render_page "$page"; then
    printf '\033[2J\033[H  page %s: render failed\n' "$page"; return
  fi
  draw "''${last_state:-pending}"
}
show

# Keys from /dev/tty: stdin is the PDF pipe (already drained), so reading it
# would spin at EOF and tear the preview down immediately. The 1s timeout also
# drives the status poll, so a waiting notice clears once the image appears.
if [ -r /dev/tty ]; then
  while true; do
    if IFS= read -r -N1 -t 1 key < /dev/tty; then
      case "$key" in
        j|n) [ "$page" -lt "$NPAGES" ] && { page=$((page + 1)); show; } ;;
        k|p) [ "$page" -gt 1 ] && { page=$((page - 1)); show; } ;;
        q) break ;;
      esac
    else
      kill -0 "$HELPER_PID" 2>/dev/null || break
      state=$(cat "$STATUS" 2>/dev/null)
      [ -n "$state" ] && [ "$state" != "$last_state" ] && draw "$state"
    fi
  done
else
  while kill -0 "$HELPER_PID" 2>/dev/null; do sleep 1; done
fi
exit 0
  '';

  # Brother DS-740D (retail name: DS-7400) sheet-fed scanner — USB 04f9:0469.
  # NONE of Brother's shipped backends support this model out of the box:
  #   - brscan5 (what the DS-740D download page offers) has no model-table entry
  #     for 0x0469, so it never even detects the scanner.
  #   - brscan4 detects it generically ("*DS-740D") but has no scan profile, so
  #     it starts the feed motor, fails the image read, and jams the feeder.
  #   - dsseries (1.0.5) is the older 0x60xx DSmobile generation.
  # Fix (verified on-device with a clean duplex-ADF scan): PATCH brscan5's model
  # table to map 0x0469 onto the ADS-1250W protocol profile (`315,1`) — the
  # compact-document-scanner engine drives the DS-740D correctly. `brscan5Patched`
  # is pkgs.brscan5 with that one row added to brscan5.ini + models/brscan5ext_2.ini.
  #
  # `brscan` = scanimage wrapped with the brother5 backend env. The backend reads
  # its model tables from the hard-coded /etc/opt/brother/scanner paths, symlinked
  # to this patched store copy by the one-time root step (see home.packages).
  # Named `brscan` (not `scanimage`) so it never shadows pacman's sane.
  #
  # ⚠️ The DS-740D is unstable/undriveable at USB 3 SuperSpeed (spontaneous
  # disconnects; "Error during device I/O" on read). It MUST run at USB 2.0 —
  # forced by disabling the SuperSpeed side of its root port; see the
  # ds740d-force-usb2 systemd service one-time install below.
  brscan5Patched = pkgs.brscan5.overrideAttrs (old: {
    postFixup = (old.postFixup or "") + ''
      cfg=$out/opt/brother/scanner/brscan5
      # Map the DS-740D (0x0469) onto the ADS-1250W (315) protocol profile.
      sed -i '/0x045a,315,1,"ADS-1250W"/a 0x0469,315,1,"DS-740D"' \
        "$cfg/models/brscan5ext_2.ini"
      sed -i '/^\[Support Model\]/a 0x0469,315,1,"DS-740D"' "$cfg/brscan5.ini"
    '';
  });
  brscanBackends =
    "${brscan5Patched}/lib/sane:${brscan5Patched}/opt/brother/scanner/brscan5:${pkgs.sane-backends}/lib/sane";
  brscanConfigDir = pkgs.writeTextDir "dll.conf" "brother5\n";
  brscan = pkgs.writeShellScriptBin "brscan" ''
    export LD_LIBRARY_PATH="${brscanBackends}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export SANE_CONFIG_DIR="${brscanConfigDir}"
    exec ${pkgs.sane-backends}/bin/scanimage "$@"
  '';
  # brscan-pdf: batch-scan the whole ADF into a single PDF (JPEG pages embedded
  # losslessly by img2pdf → small multi-page PDFs). The TUI's PDF engine — not on
  # PATH; driven via env: SCAN_DPI, SCAN_MODE, SCAN_DUPLEX=1. Usage: `brscan-pdf [out.pdf]`.
  # tel: link handler — opens the number in the Google Voice web app (see the
  # google-voice desktop entry below, which registers it for x-scheme-handler/tel).
  # Script lives in files/ rather than inline so its ${…} bash expansions don't
  # need nix escaping.
  telGvoice = pkgs.writeShellScriptBin "tel-gvoice" ''
    exec ${pkgs.bash}/bin/bash ${./files/tel-gvoice} "$@"
  '';
  # tel: link handler for the Google Fi number: opens Fi web calls and types the
  # number into its dialer over CDP (the page takes no number parameter). Never
  # presses Enter. Registered by the google-fi-calls desktop entry below.
  telFi = pkgs.writeShellScriptBin "tel-fi" ''
    exec ${pkgs.python3.withPackages (ps: [ ps.websocket-client ])}/bin/python3 -I ${./files/tel-fi.py} "$@"
  '';
  brscanPdf = pkgs.writeShellScriptBin "brscan-pdf" ''
    set -uo pipefail
    export LD_LIBRARY_PATH="${brscanBackends}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export SANE_CONFIG_DIR="${brscanConfigDir}"
    out="''${1:-scan-$(date +%Y%m%d-%H%M%S).pdf}"
    dev=$(${pkgs.sane-backends}/bin/scanimage -L 2>/dev/null \
      | ${pkgs.gnugrep}/bin/grep -oE 'brother5:[^ ]+' | head -1 | tr -d "\`'")
    if [ -z "$dev" ]; then echo "brscan-pdf: DS-740D not found (brscan -L)"; exit 1; fi
    src="Automatic Document Feeder(left aligned)"
    [ -n "''${SCAN_DUPLEX:-}" ] && src="Automatic Document Feeder(left aligned,Duplex)"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    # batch mode returns non-zero when the feeder empties — that's normal.
    ${pkgs.sane-backends}/bin/scanimage -d "$dev" --source "$src" \
      --mode "''${SCAN_MODE:-24bit Color[Fast]}" --resolution "''${SCAN_DPI:-300}" \
      --format=jpeg --batch="$tmp/p%04d.jpg" >/dev/null 2>&1 || true
    n=$(ls "$tmp"/p*.jpg 2>/dev/null | wc -l)
    if [ "$n" -eq 0 ]; then echo "brscan-pdf: no pages scanned (feeder empty / jam?)"; exit 1; fi
    ${pkgs.img2pdf}/bin/img2pdf "$tmp"/p*.jpg -o "$out"
    echo "brscan-pdf: wrote $out ($n page(s))"
  '';
  # brscan-tui: full-screen scan dashboard (charmbracelet/bubbletea), styled
  # after bluetui — rounded-border panel, selected-row highlight, keybind bar.
  # Colors use the ANSI 16-palette so they follow the terminal theme (Catppuccin)
  # automatically. Go source in files/brscan-tui/; shells out to the brscan +
  # brscan-pdf wrappers (put on PATH by wrapProgram below).
  brscanTui = pkgs.buildGoModule {
    pname = "brscan-tui";
    version = "0.1.0";
    src = ./files/brscan-tui;
    vendorHash = "sha256-bZBlez8lM1Z4OabsVtcGJIpM1wRsKXC6FGs8HBcSPrs=";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postInstall = ''
      wrapProgram $out/bin/brscan-tui \
        --prefix PATH : ${lib.makeBinPath [ brscan brscanPdf ]}
    '';
  };

  # brscan-skey: Brother's Scan Key daemon — watches the DS-740D's Start button
  # (over USB via libusb polling) and runs an action on press. Verified working
  # on the DS-740D. Not in nixpkgs; packaged from Brother's .deb, autopatchelf'd
  # (the daemon dlopens libusb at runtime → the LD_LIBRARY_PATH wrap; skey-scanimage
  # links libsane → sane-backends). The config is baked to run the scan-to-PDF
  # action below on every button function. Runs via the brscan-skey user service.
  #
  # Button action: scan the whole feeder (duplex) → ~/scans/scan-<ts>.pdf.
  brscanSkeyAction = pkgs.writeShellScript "brscan-skey-scan" ''
    mkdir -p "$HOME/scans"
    SCAN_DUPLEX=1 SCAN_DPI=300 SCAN_MODE='24bit Color[Fast]' \
      ${brscanPdf}/bin/brscan-pdf "$HOME/scans/scan-$(date +%Y%m%d-%H%M%S).pdf" >/dev/null 2>&1
  '';
  brscanSkey = pkgs.stdenv.mkDerivation {
    pname = "brscan-skey";
    version = "0.3.1-2";
    src = pkgs.fetchurl {
      url = "https://download.brother.com/pub/com/linux/linux/packages/brscan-skey-0.3.1-2.amd64.deb";
      hash = "sha256-ZsKPofdvgu0+c49VkrtlHw2YMyNj+3/Y23EsuMGJc4k=";
    };
    nativeBuildInputs = [ pkgs.dpkg pkgs.autoPatchelfHook pkgs.makeWrapper ];
    buildInputs = [ pkgs.libusb1 pkgs.sane-backends (lib.getLib pkgs.stdenv.cc.cc) ];
    unpackPhase = "dpkg-deb -x $src .";
    installPhase = ''
      mkdir -p $out/opt/brother/scanner
      cp -r opt/brother/scanner/brscan-skey $out/opt/brother/scanner/
      chmod -R u+w $out/opt/brother/scanner/brscan-skey
      # Point every button function at our scan-to-PDF action.
      printf '%s\n' 'password=' \
        'IMAGE=${brscanSkeyAction}' 'OCR=${brscanSkeyAction}' \
        'EMAIL=${brscanSkeyAction}' 'FILE=${brscanSkeyAction}' 'SEMID=b' \
        > $out/opt/brother/scanner/brscan-skey/brscan-skey.config
    '';
    postFixup = ''
      wrapProgram $out/opt/brother/scanner/brscan-skey/brscan-skey-exe \
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ pkgs.libusb1 ]}
    '';
  };

  # vimium-toggle: GLOBAL Vimium on/off, resting state ON (the per-app
  # exclusion rules in dotfiles' .config/vimium/ hand each keyboard-driven app
  # its own keys back, so vim mode no longer needs to be opt-in), bound to
  # SUPER+SHIFT+V in dotfiles' hypr bindings.conf (plain SUPER+V is
  # omarchy's Universal paste). Chrome exposes no
  # enable/disable shortcut and Vimium's only command is its popup, so an
  # external toggle drives this). It flips Vimium's OWN mechanism: a `{pattern:"*", passKeys:""}`
  # global absolute-exclusion rule in chrome.storage.sync (Vimium is deny-list
  # only, so per-page opt-in over a default-off isn't expressible) — reached over
  # CDP (:9222) through a Vimium content-script isolated world (the MV3 service
  # worker is usually dormant, so we never rely on it). It nudges the focused tab
  # (found via Hyprland's active window — Chrome on Wayland doesn't report
  # document.hasFocus() reliably) with a no-op history.replaceState so the change
  # is live (no reload) via Vimium's onHistoryStateUpdated re-check path. Only one
  # tab is touched, so it's fast regardless of tab count. python3 +
  # websocket-client + libnotify pinned here so it never needs system packages.
  vimiumToggle = pkgs.writeShellApplication {
    name = "vimium-toggle";
    runtimeInputs = [
      (pkgs.python3.withPackages (ps: [ ps.websocket-client ]))
      pkgs.libnotify  # notify-send: visible ON/OFF feedback (toggle is otherwise silent)
    ];
    text = ''exec python3 ${./files/vimium-toggle.py} "$@"'';
  };

  # See the message the way the RECIPIENT will: headless Chromium screenshots
  # the HTML part, chafa paints the PNG inline in the terminal. The existing
  # text renderers cannot do this job — chawan and w3m confirm the words
  # survived and say nothing about whether the styling did, which is the only
  # thing worth reviewing about mail that was composed for you.
  #
  # chromium is deliberately NOT a runtimeInput: /usr/bin/chromium (the Omarchy
  # system browser, already the CDP target) is inherited from PATH, and pulling
  # a second nixpkgs chromium in would be ~400MB for a screenshot. imagemagick
  # crops the render (a screenshot captures the WINDOW, not the page).
  # --text retains the network-isolated Chawan rendering as an explicit
  # text-only preview alongside the default Chromium/Kitty message view.
  #
  # bun, not python3: the render half now goes through the shared Bun.WebView
  # helper, which awaits its own screenshot instead of polling the output file
  # the way headless chromium's never-exiting --screenshot CLI forced.
  # BUN_WEBVIEW_LIB is how the script finds that helper in the store.
  checkWidows = pkgs.callPackage ../../../modules/shared/check-widows.nix { };
  checkTitleOverflow = pkgs.callPackage ../../../modules/shared/check-title-overflow.nix { };
  bunPinned = pkgs.callPackage ../../../modules/shared/bun-pinned.nix { };
  bunWebview = pkgs.callPackage ../../../modules/shared/bun-webview.nix { bun = bunPinned; };
  mailPreview = pkgs.writeShellApplication {
    name = "mail-preview";
    runtimeInputs = [ bunPinned pkgs.chafa pkgs.imagemagick pkgs.himalaya ];
    text = ''
      export CHA_HTML=${aercChawanHtml}
      export BUN_WEBVIEW_LIB=${bunWebview}/lib/bun-webview
      exec bun ${./files/mail-preview.ts} "$@"
    '';
  };

  # text/html filter: the chawan text dump, then the SAME message rendered and
  # emitted as sixel underneath it.
  #
  # SIXEL, NOT KITTY, AND THE DIFFERENCE IS THE WHOLE REASON THIS WORKS.
  # aerc's embedded terminal is vaxis v0.15.0's widgets/term (aerc 0.21.0's
  # pin). Its APC branch only does `postEvent(EventAPC)` -- a kitty image from
  # a child is parsed and dropped, which is why the Chromium/chafa path never
  # showed anything. Its DCS branch DECODES sixel to an image.Image, appends it
  # to vt.graphics, and the draw loop re-encodes it for the OUTER terminal via
  # vaxis.Image.Draw. On ghostty that re-encoding is kitty graphics.
  #
  # That conversion is why the earlier probe concluded "no filter can change
  # this" and was wrong: it counted the filter's own escapes in aerc's output,
  # and aerc never forwards them -- it re-encodes. A working sixel and a
  # dropped one both yield zero sixel bytes downstream. Verified instead by
  # running this filter inside the real widget under a pty that reports a pixel
  # size and answers the kitty capability query (ghostty does both; omit either
  # and vaxis silently falls back to half blocks and draws nothing): the widget
  # emitted f=100 PNG transmits followed by `a=p` -- a placement.
  #
  # THE `!` IS LOAD-BEARING; without it the sixel is printed as TEXT. A plain
  # filter's stdout goes into aerc's own pager widget, which is not a terminal
  # and has no VT parser -- the payload lands in the message view as literal
  # `q"1;1;900;327#0;2;91;91;91...`. Only the bang form runs the filter in the
  # embedded terminal, which is the thing that decodes sixel at all. Measured
  # both ways in a throwaway aerc against a maildir fixture: without `!` the
  # escape is visible as characters, with `!` it renders as a picture.
  #
  # "less -R passes a sixel through untouched" is TRUE and irrelevant -- it
  # measures the pager as a byte pipe, not the widget that displays the bytes.
  # Do not use it to argue the bang away again.
  #
  # The cost of the bang is real: aerc hands the filter the whole screen, so
  # scrolling a long message is this script's problem, not the pager's.
  #
  # stdin is consumed once and both halves need it, so the part is buffered and
  # replayed rather than piped twice.
  # text/html filter: chawan, interactive, with the images the mail carries
  # drawn INLINE at their natural positions.
  #
  # FOUR CONDITIONS, ALL REQUIRED. Miss any one and the pane shows [img], with
  # no error anywhere:
  #
  #   1. INTERACTIVE, not `-d`. Dump mode reserves the image's cells and paints
  #      nothing, whatever else is forced.
  #   2. SERVED OVER HTTP. chawan fetches a document's images only when the
  #      DOCUMENT is remote; on stdin or file:// it renders [img] forever.
  #      That is why this stands up a loopback server instead of piping.
  #   3. FORCED PIXEL GEOMETRY. aerc's terminal reports xpixel=0 and answers
  #      neither CSI 14t nor CSI 16t, so chawan cannot size a cell. herdr knows
  #      the cell size and its socket is already in the environment.
  #   4. FORCED SIXEL PALETTE. aerc's terminal reports no sixel color
  #      registers, so chawan has no palette and emits nothing. This is the one
  #      that made chawan work under a plain pty -- where nothing answers the
  #      query, so the forced settings stand -- and fail inside aerc, where the
  #      terminal does answer and its answer wins. Measured: identical command
  #      and page, `display.sixel-colors=256` the only difference between no
  #      image and an image.
  #
  # The images are also fetched here and rewritten same-origin: chawan will not
  # load an https image into the http document above (measured), and the local
  # copies need real file extensions or the server types them
  # application/octet-stream and chawan will not draw them.
  #
  # Sixel, not kitty, for the same reason as the filter it replaces: aerc's
  # embedded terminal drops a child's kitty APC and decodes its sixel.
  # text/html: a DUMP, not a browser.
  #
  # aerc's viewer filter is a pipe -- HTML on stdin, text on stdout -- and what
  # was here was INTERACTIVE chawan, registered with aerc's `!` prefix so it
  # took the terminal. A browser in that slot repaints, and its repaints land
  # in the message view as overdrawn text: "Maxmly," for "Max," over "Warmly,",
  # "Michael D. BlatchleyThanks so much." for two lines that are not adjacent.
  # Every colour, stylesheet and escape-stripping workaround that accumulated
  # here was aimed at damage the `!` was causing.
  #
  # w3m -dump, at the width aerc hands the filter in COLUMNS. It is the width
  # fix and the garbling fix at once, and it needs no stylesheet: chawan maps
  # CSS px to cells and so renders a 600px mail as a narrow column, while w3m
  # reflows to the pane. Measured on a real message at -cols 126: w3m wraps at
  # 125, `cha -d` at 80 (it ignores COLUMNS entirely), and both are clean --
  # the garbling is the interactive mode alone.

  # The UVA transport rule prepends an external-sender banner to the message
  # BODY -- there is no header to filter on -- and Outlook adds its own
  # first-contact tip. Both come out at render time or not at all.
  #
  # The color rule is NOT redundant with the text rules below: chawan
  # word-wraps the banner sentence, so a text match deletes the first line and
  # leaves "unless you recognize ... content is safe." behind. #fff4cf is the
  # box background and is painted on every line of it, wrap and padding row
  # included, so it is the only handle that survives the wrap.
  aercExternalBannerSed = pkgs.writeText "aerc-external-banner.sed" ''
    /\x1b\[48;2;255;244;207m/d
    /This message was sent from outside your organization/d
    /^Please do not click links or open attachments unless you recognize/d
    /know the content is safe\./d
    /^EXTERNAL EMAIL: Do not click links or open attachments/d
    /You don.t often get email from/d
    /^Learn why this is important/d
    /aka\.ms\/LearnAboutSenderIdentification/d
  '';

  aercStripExternalBanner = pkgs.writeShellScript "aerc-strip-external-banner" ''
    exec ${pkgs.gnused}/bin/sed -f ${aercExternalBannerSed}
  '';

  aercHtmlW3m = pkgs.writeShellScript "aerc-html-w3m" ''
    export PATH=${lib.makeBinPath [ pkgs.w3m pkgs.coreutils ]}:$PATH
    set -u
    # aerc exports COLUMNS for filters; the fallback is only for a hand-run.
    exec w3m -dump -T text/html -cols "${COLUMNS:-100}" \
         -o display_image=false -o auto_image=false
  '';

  aercHtmlChawanUnchecked = pkgs.writeShellScript "aerc-html-chawan-unchecked" ''
    export PATH=${lib.makeBinPath [ pkgs.chawan pkgs.python3 pkgs.ncurses pkgs.coreutils ]}:$PATH
    set -u

    # STOCK CHAWAN, plus ONE option. Everything else that used to be here --
    # a user stylesheet rewriting the mail's widths, an image override, a
    # forced COLUMNS, a colour palette, an ANSI post-processing pass -- was
    # layered on to work around a render fault whose real cause was a stray
    # `< /dev/tty`. That is fixed, so none of it is needed, and chawan renders
    # the mail's own CSS as authored.
    #
    # WIDTH IS THE ONE THING CHAWAN CANNOT GET RIGHT BY ITSELF, because it is
    # not a property of the document. chawan maps one terminal cell to
    # `pixels-per-column` CSS px. At the cell's true width (16px here) one CSS
    # px is one real px, so a mail authored at 640px occupies 640px of the
    # pane -- about 40 cells -- and reads as a narrow column with a wide empty
    # margin. A browser fits ~60 characters in that same 640px because
    # proportional glyphs average ~8px, and a terminal cell is not
    # proportional. Shrinking the ratio is what widens the layout.
    #
    # THE RATIO IS MEASURED, and the sweep has to run in a real pty, driving
    # the DEPLOYED filter the way aerc does -- message on a pipe at stdin, the
    # terminal separate. Three instruments lied before this one did not:
    #
    #   * `cha -d` lays out at a fixed 80 columns and IGNORES COLUMNS entirely
    #     (80, 126 and 200 give byte-identical output), so dump-mode widths
    #     describe a page the pager never draws -- and report this knob
    #     BACKWARDS, showing indent grow as the ratio falls when it shrinks.
    #   * Feeding the document INTO the pty makes the document and the keyboard
    #     share a channel, which measures a render nobody sees.
    #   * An unconsumed `ESC [ ? 25 h`, or an OSC title ended by ESC-backslash
    #     rather than BEL, lands in the grid AS TEXT -- and chawan's title is
    #     the file:// URL, a full-width row that inflates every median.
    #
    # A newsletter's FIRST screenful is also its masthead: nine rows of [img]
    # and a rule. The check pages down before sampling, or it measures the logo
    # and calls it the body.
    #
    # Measured that way, median text width / median left indent:
    #
    #                     docket        arcteryx
    #   ppc=5 ........  70 / 11        87 /  9
    #   ppc=4 ........ 106 /  8        77 /  9
    #   ppc=3 ........ 118 /  8        77 / 11
    #   ppc=2 ........ 126 / 10        77 / 15   indent regresses
    #   ppc=3 +cells . 118 /  8       108 /  3   CLIPS -- see below
    #   ppc=3 +cells
    #         +no-img  111 /  8       122 /  3   CLIPS -- see below
    #
    # ppc=4 ships. The two widest rows above are REJECTED, and the reason is
    # the reason `check-mail-width.sh` now measures clipping as well as width:
    # `td{display:block}` stacks the columns and the content then overflows the
    # viewport, so lines are cut off at the LEFT edge -- "Introducing System 0"
    # renders as "ugh System 0", "products" as "ducts". That damage RAISES
    # median width, so a width-only gate scores it as the best candidate on
    # offer. It was built and deployed on that score before a screenshot showed
    # the text was destroyed.
    #
    # `check-mail-width.sh` beside this file is that measurement, and it is the
    # gate: it runs whatever aerc.conf currently points at, so it cannot drift
    # from what is deployed.
    #
    # Two options that look like the right lever and are INERT: display.columns
    # and display.width are accepted by the parser (a bogus key errors) yet
    # change nothing.
    #
    # A FILE, NOT STDIN. Interactive cha needs stdin for the KEYBOARD, so the
    # document cannot also arrive there -- `cha -` would read the terminal as
    # the document. Hence the temp file and the filename argument.
    PART="$(cat)"
    DIR="$(mktemp -d)"
    trap 'rm -rf "$DIR"' EXIT INT TERM HUP
    printf '%s' "$PART" > "$DIR/index.html"

    # TEMPORARY instrumentation: what width does aerc actually give a filter?
    # WIDTH. aerc does NOT export COLUMNS to a filter -- measured: the filter
    # env carries LINES, AERC_SUBJECT, AERC_FROM and no width at all -- so
    # `''${COLUMNS:-100}` silently pinned every mail to 100 columns whatever the
    # pane was, which is the narrow render that kept coming back.
    #
    # herdr knows: HERDR_PANE_ID and HERDR_BIN_PATH ARE inherited, and the
    # widest line of the pane is its column count. Subtract aerc's sidebar
    # (default 20) plus a column of padding to get the message view.
    COLS=100
    if [ -n "''${HERDR_PANE_ID:-}" ] && [ -x "''${HERDR_BIN_PATH:-}" ]; then
      PANE=$("$HERDR_BIN_PATH" pane read "$HERDR_PANE_ID" 2>/dev/null \
             | awk '{ if (length > m) m = length } END { print m+0 }')
      [ "''${PANE:-0}" -gt 60 ] && COLS=$(( PANE - 21 ))
    elif [ -n "''${HC_TERMINAL_ID:-}" ] && command -v hc >/dev/null 2>&1; then
      # Herdr-app terminal: the same widest-line measure, via hc.
      PANE=$(hc read "$HC_TERMINAL_ID" --lines 200 2>/dev/null \
             | awk '{ if (length > m) m = length } END { print m+0 }')
      [ "''${PANE:-0}" -gt 60 ] && COLS=$(( PANE - 21 ))
    fi

    # LINEARISE THE COLUMNS. This is the one rule that is not styling: a
    # marketing mail lays its body out as a TABLE of fixed-width cells, and a
    # terminal cannot honour two 300px columns side by side in 126 cells. The
    # Arc'teryx mail is 21 containers at 600px and 12 columns at 300px, so its
    # text was pinned at a 77-column median no matter what the px-to-cell ratio
    # was -- 300px IS 75 cells at ppc=4, which is the number that kept showing
    # up. Making cells block-level stacks them instead, and the same mail
    # measures 108 columns with its left indent down from 11 to 3.
    #
    # It is what a phone does with the same markup, and it is why the mail
    # ships a mobile layout at all.

    # IMAGES OFF, AND THEIR BOXES WITH THEM. ~/.config/chawan/config.toml sets
    # images = true, which is right for chawan in a real terminal; here the
    # filter cannot draw them, so chawan reserves the layout box anyway and
    # aerc paints an EMPTY WHITE SLAB -- measured on the Arc'teryx mail, half
    # the pane, containing nothing -- with the prose crushed into what is left.
    # The `img` rule then removes the `[img]` alt-text stubs that replace the
    # box and hold cells open in its place.
    #
    # THE RATIO IS PER MESSAGE, because the thing it has to match is per
    # message. chawan maps one cell to `pixels-per-column` CSS px, and a mail
    # hardcodes its own container: Arc'teryx is 600px, the newsletters 640px,
    # a plain reply has none at all. One global ratio maps exactly ONE
    # container width onto this pane, so whatever suits Arc'teryx leaves the
    # Docket in a third of the screen and vice versa -- measured, Docket 106 /
    # Arc'teryx 77 at ppc=4, and Docket 56 / Arc'teryx 94 at ppc=5.
    #
    # STACK THE CELLS, which is safe ONLY once the ratio is per message. A
    # marketing mail lays its body out as a table of fixed-width cells and a
    # terminal cannot honour two 300px columns side by side, so Arc'teryx sat
    # at a 94-column median. Blocking the cells lifts it to 114.
    #
    # This same rule was tried under the old GLOBAL ratio and rejected: it cut
    # the left off every line ("Introducing System 0" as "ugh System 0"). That
    # was not the rule's fault -- the global ratio made the container wider
    # than the viewport, chawan centred the overflow, and the offset went
    # negative. With the container sized to fit, the measured clipping on that
    # same mail is 0.0%.
    #
    # So read the container out of the document and divide by the pane. Too
    # LOW and the container exceeds the viewport, chawan centres it, the left
    # offset goes NEGATIVE and the start of every line is cut off -- that is
    # what "Introducing System 0" rendering as "ugh System 0" was. Too HIGH and
    # the mail sits in a narrow centred column. Dividing hits the one value
    # where the mail's own width IS the pane's width.
    # ONE RATIO, AND FLUID CONTAINERS -- NOT A GUESS PER MESSAGE.
    #
    # This used to read each mail's markup, guess its container width, and
    # divide by the pane. That cannot be made to work: the guess is only ever
    # as good as the next newsletter's markup. It broke on the Dewey Data mail,
    # a 600px newsletter carrying two 1120px retina images -- the max() picked
    # 1120, the ratio came out 8, and a 600px body rendered in 75 of 126 cells.
    # Switching to the modal width fixed that one mail and would have broken on
    # the next percentage layout. There is no statistic over arbitrary email
    # markup that is right every time.
    #
    # So stop scaling to the document and let the document reflow to the pane:
    #
    #   * pixels-per-column=5, because 600 / 126 = 4.76 and the ratio must round
    #     UP: at 4 a 600px mail is 150 cells in a 126-cell pane, chawan centres
    #     the overflow, and the result reads as a narrow column with wide
    #     margins -- which is the complaint. At 5 it is 120 cells and FITS.
    #   * (the old note) pixels-per-column=4 makes the viewport ~504 CSS px, the
    #     ~600px viewport essentially all HTML mail is authored against. A mail
    #     that IS 600px therefore lands at full width with no parsing at all.
    #   * Everything else is made FLUID, so a mail that is 640px, 1120px or
    #     percentage-based reflows into the pane instead of being scaled to it:
    #     tables fill the viewport, cells stack (a terminal cannot honour two
    #     300px columns side by side), and nothing may exceed 100% -- which is
    #     what stops an over-wide container being centred into a negative
    #     offset and clipped at the left edge.
    #
    # The failure mode this replaces was per-mail and silent. This one is
    # uniform: every mail is laid out for the pane it is in.
    # br{display:none} REFLOWS HARD-WRAPPED MAIL. A plain-text reply arrives
    # as HTML with a literal <br> at the end of every ~68-character line -- the
    # wrapping is in the MARKUP, not the layout, so no width setting touches
    # it. Suppressing the breaks lets the paragraph reflow to the pane:
    # measured, that fixture goes 68 -> 122 columns, and the four newsletters
    # are unharmed (arcteryx 108 -> 116, nyt 113 -> 114, uva 111 -> 110).
    #
    # THE COST, and it is real: a <br> used deliberately -- a signature block,
    # a postal address, a list written as lines -- also collapses into a run.
    # That is a cosmetic loss on short blocks against a readability gain on
    # every hard-wrapped paragraph, which is most personal mail. If the
    # signature mangling ever grates more than the narrow columns did, this one
    # rule is what to remove.
    #
    # FORCE IS NOT OPTIONAL -- it is the whole fix. Without
    # display.force-pixels-per-column, chawan IGNORES pixels-per-column in
    # interactive mode and uses the cell size the terminal reports (16px in
    # ghostty), so a 600px mail becomes ~37 cells and renders as a narrow
    # column indented ~45 into the pane. Measured in a pty reporting realistic
    # cell pixels, on the Dewey newsletter:
    #
    #   ppc=5, no force ... median 76, indent 45   <- the bug, exactly
    #   ppc=5 + force  ... median 87, indent  6
    #
    # This flag was in the filter originally and was deleted in a "roll back
    # everything custom" pass. Every narrow render since traces to that one
    # removal, and no amount of user CSS compensates, because the ratio is
    # what decides how many cells a fixed-width mail occupies.
    # DUMP MODE, width set explicitly. Interactive chawan paints a TUI into
    # aerc's filter terminal -- alt screen, absolute cursor moves, 77 erase-line
    # escapes for one mail -- and aerc eats the first character of lines it
    # redraws: "Thanks" arrives as "?hanks", "Bridget" as "ridget". Dump mode
    # emits ZERO escapes, so there is nothing to overdraw.
    #
    # `-o display.columns` IS honoured (126 in, 126 out, measured). An earlier
    # note here called it inert and sent the whole width investigation down the
    # pixels-per-column path; it is wrong. `cha -d` ignores COLUMNS from the
    # ENVIRONMENT, which is what that note had actually observed.
    cha -d \
        -o display.columns="$COLS" \
        -o display.pixels-per-column=7 \
        -o display.color-mode=true-color \
        -o 'display.default-background-color="#1e1e2e"' \
        -o 'display.default-foreground-color="#cdd6f4"' \
        -o buffer.images=false \
        -c 'img{display:none!important}' \
        -I UTF-8 -O UTF-8 "$DIR/index.html"
    exit 0
  '';

  # BUILD-TIME GATE, because this failure mode is completely silent.
  #
  # An unescaped ''${NAME:-default} is not a shell expansion in a Nix '' string:
  # Nix reads it as the LAMBDA `NAME: -default`, which PARSES, so nothing fails
  # at eval, at build, or at run. It is stringified into the script as the bare
  # text `NAME:-default`; the width computation then throws, falls back to the
  # cell width, and every mail renders in a quarter of the pane. That shipped and
  # stayed live through several rounds of debugging. Assert on the BUILT script,
  # which is the only artefact where the damage is visible.
  aercHtmlChawan = pkgs.runCommand "aerc-html-chawan" { } ''
    if grep -nE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=[A-Za-z_][A-Za-z0-9_]*:-' \
         ${aercHtmlChawanUnchecked}; then
      echo "" >&2
      echo "aerc-html-chawan: the line(s) above assign a bare NAME:-default," >&2
      echo "which is what an unescaped dollar-brace collapses to inside a Nix" >&2
      echo "multiline string. The shell sees a literal, not an expansion." >&2
      exit 1
    fi
    # The positive half: the width lever must still BE THERE. A gate that only
    # forbids the broken spelling passes a script where the line is gone.
    #
    # That lever used to be `COLS=''${COLUMNS:-...}`, a shell expansion feeding
    # a width computation. It is not any more: the filter no longer serves
    # images, so there is no cell-size probe and no arithmetic, and width is set
    # by handing chawan a fixed pixels-per-column. Losing THAT line is the
    # failure this half now catches -- without it chawan falls back to its own
    # default mapping and every mail silently re-renders at a different text
    # density, which is precisely the class of damage the original gate existed
    # for.
    # THE WIDTH LEVER DEPENDS ON THE MODE, and the filter is now a DUMP.
    # Interactive chawan's lever was display.pixels-per-column, mapping CSS px
    # to cells. Dump mode's lever is display.columns, which chawan honours
    # exactly (126 in, 126 out, measured) -- while `cha -d` ignores COLUMNS
    # from the ENVIRONMENT, which is the observation an older comment here
    # mis-recorded as "display.columns is inert".
    #
    # Accept either, and refuse a script carrying NEITHER: without a width
    # lever chawan falls back to its own default and every mail silently
    # re-renders at a different width, which is what this gate has always
    # existed to catch.
    if ! grep -qE 'display\.(pixels-per-column=("\$PPC"|[0-9]+)|columns=)' ${aercHtmlChawanUnchecked}; then
      echo "aerc-html-chawan: no width lever is passed to cha -- neither" >&2
      echo "display.columns (dump mode) nor display.pixels-per-column" >&2
      echo "(interactive), so the width is whatever chawan defaults to." >&2
      exit 1
    fi
    # WIDTH IS SET WITH CHAWAN'S OWN TWO KNOBS, not by rewriting the document:
    # display.columns is the pane, display.pixels-per-column is how many CSS px
    # a cell is worth. A mail authored at 600px maps 1:1 to 600px of pane at
    # the true cell width and reads as a half-width column; shrinking the ratio
    # widens the layout without touching the mail's CSS.
    #
    # ppc=7, and the measurement that settles it is the PAGE and its MARGIN,
    # not the text alone. On the UVA Docket in a 105-column pane
    # (page width / gutter left over / median text line):
    #
    #   ppc=6  104 / 1  / 51    page runs edge to edge, no margin
    #   ppc=7   95 / 10 / 59    a real gutter AND the longest text lines
    #   ppc=8   90 / 15 / 52
    #   ppc=10  82 / 23 / 44    gutter grows by shrinking the words
    #
    # ppc=7 is not a compromise between margin and readability: it is the best
    # of both, because past it the gutter only grows by squeezing the text.
    #
    # ppc=6, NOT 5, and the reason is the PAGE rather than the text. The mail
    # paints a white container; if that container is wider than the pane the
    # text runs off the white and onto the terminal background. Measured on the
    # UVA Docket, widest painted white run against a 105-column pane:
    #
    #   ppc=4  105 cells   fits
    #   ppc=5  126 cells   OVERFLOWS -- this is the "text flowing off the
    #                      white page" and it shipped
    #   ppc=6  105 cells   fits
    #   ppc=7  105 cells   fits
    #
    # The sweep below chose 5 by scoring TEXT width and never looking at the
    # container, which is the same error as the old width-only gate: damage
    # that pushes text wider scores as an improvement.
    #
    # Swept on the Arc'teryx newsletter at columns=105 (median / max / lines
    # over the pane): default 77/91/0, ppc=3 86/115/1, ppc=4 88/104/0,
    # ppc=5 90/104/0, ppc=6 88/102/0, ppc=8 80/91/0, ppc=16 65/91/0. ppc=5 is
    # the widest that still fits -- ppc=3 pushes a line past the pane, and a
    # line past the pane is text cut off, which a width-only score rewards.
    #
    # (`cha -d` DOES honour pixels-per-column: 77 -> 90 median. A comment here
    # once said dump mode ignores it.)
    #
    # COLOUR IS THE OTHER HALF OF "render the mail's CSS". Dump mode defaults
    # to NO colour: the filter emitted 0 SGR sequences, so a docket authored on
    # #ffffff came out in the terminal's dark theme and nothing the mail said
    # about colour reached the screen. Measured on the UVA Docket:
    # none 0 SGR / 0 background, ansi 717 / 0, eight-bit 717 / 153,
    # true-color 744 / 153. ansi cannot express a background at all here, so
    # true-color ships.
    #
    # EVERY CHAWAN FEATURE THAT CHANGES THE RENDER IS ON, measured one at a
    # time on the UVA Docket (bytes / SGR / sixel / lines):
    #   baseline                     26656 / 744 / 0 / 152
    #   buffer.styling=false         7056 / 184 / 0 /  81   <- control: styling
    #                                                          was already on
    #   buffer.scripting=true       26656 / 744 / 0 / 152   <- byte-identical
    #   buffer.mark-links=true      42372 / 798 / 0 / 193   <- OFF: markers
    #                                                          land mid-sentence
    #   display.minimum-contrast=-1 22493 / 463 / 0 / 152
    #   buffer.images=true          42899 /1172 / 0 / 250
    #
    # minimum-contrast is left at chawan's default, NOT -1 (exact CSS colours):
    # mail that sets color:#000 on no background was black on this dark
    # terminal. The default background/foreground are set to the Mocha
    # terminal's so the contrast check measures against the real background;
    # boxes that paint their own background keep their colours.
    #
    # NO LINK MARKERS. mark-links inserts [4], [5] INLINE, mid-sentence --
    # "VIDEO: GET OUT OF JAIL [4]", "Episcopal Church) [5]MORE >" -- which is
    # clutter in a newsletter, and it added 41 lines. A real chawan feature,
    # and not one worth having here.
    #
    # NO JAVASCRIPT. buffer.scripting is off: it changed the render by zero
    # bytes on the Docket, so it buys nothing measurable, and it would run a
    # sender's code in the mail viewer -- a newsletter's script is the part
    # that phones home. A feature that costs exposure and returns nothing is
    # not a feature.
    #
    # SIXEL IMAGES IN THE VIEW WERE TRIED AND MEASURED, twice, and do not work:
    #
    #   * chawan CAN emit sixel, but only from a PTY: with a LOCAL <img> it
    #     emits 1 DCS interactive and 0 in dump mode, at image-mode=sixel,
    #     kitty and auto alike. Dump mode never draws an image, whatever the
    #     flags say.
    #   * So the interactive variant was deployed and photographed. aerc still
    #     showed NO image: saturated pixels 1.84% in the message view, against
    #     15.0% when an image is genuinely on screen. It also dragged in
    #     chawan's own status line ("Viewing <file:///tmp/.../index.html>") and
    #     dropped text fidelity to 13/17 on wrapping.
    #
    # IMAGES STAY OFF, and this is a limit of dump mode rather than a choice:
    # buffer.images=true emits ZERO sixel here (and at image-mode=sixel, and
    # with images on in interactive mode too). All it adds is 98 lines of
    # [img] placeholders that collide with the text. The picture comes from
    # `o` instead.
    #
    # ONE CSS RULE SURVIVES: img{display:none}. It is not a layout rewrite --
    # the table/width/max-width sheet that used to live here is gone and is
    # what made this "not chawan". With images merely OFF rather than hidden,
    # chawan lays out an [img] PLACEHOLDER per image and they collide with the
    # text: "WOMEN'S[imgMEN'[img]", "mfootwear", "garrivals". Hiding them is
    # the rule, and nothing else is asserted. A -c sheet forcing
    # table{width:100%}, td{display:block} and div,p,span,body{max-width:100%}
    # used to be pushed in here and gated on, and it is not chawan rendering
    # the mail -- it is this file overriding the mail's own CSS and chawan
    # laying out the result. Width comes from display.columns instead, which is
    # a property of the terminal rather than a rewrite of the document.
    ln -s ${aercHtmlChawanUnchecked} $out
  '';

  aercHtmlSixel = pkgs.writeShellScript "aerc-html-sixel" ''
    export PATH=${lib.makeBinPath [ pkgs.libsixel pkgs.imagemagick pkgs.python3 pkgs.coreutils ]}:$PATH
    set -u
    PART="$(cat)"

    # THE RENDER MUST BE SCALED AND CROPPED, OR IT IS A SLIVER. mail-preview
    # renders the WHOLE message: a real newsletter came back 900x5305, and a
    # 1:5.9 image shown whole in a 44-row pane collapses to a thumbnail about
    # 14% of the pane wide, drawn wherever the cursor happens to be -- which is
    # under the entire text dump, overlapping the status line.
    #
    # THE TERMINAL WILL NOT TELL THE FILTER ITS PIXEL SIZE. Measured all three
    # ways inside aerc: TIOCGWINSZ reports xpixel=0, CSI 14t returns nothing,
    # CSI 16t returns nothing. img2sixel's -w takes only pixels or a percent,
    # so there is nothing to hand it and `-w $unknown` silently no-ops.
    #
    # herdr knows the cell size and its socket is already in the environment,
    # so ask it instead: cell_w/cell_h from pane.graphics.info, columns/rows
    # from the filter's own terminal, and the message view's pixel rect falls
    # out. The 16x36 fallback is this host's ghostty, used only if herdr is
    # unreachable.
    CW=16; CH=36
    if [ -n "''${HERDR_PANE_ID:-}" ]; then
      INFO=$(python3 ${aercPdfHelper} info \
        "''${HERDR_SOCKET_PATH:-$HOME/.config/herdr/herdr.sock}" \
        "$HERDR_PANE_ID" 2>/dev/null) || INFO=""
      [ -n "$INFO" ] && read -r CW CH _ _ <<<"$INFO"
    elif [ -n "''${HC_TERMINAL_ID:-}" ]; then
      # Herdr-app terminal: no socket to ask; AERC_CELL_PX="WxH" overrides.
      case "''${AERC_CELL_PX:-}" in
        [0-9]*x[0-9]*) CW=''${AERC_CELL_PX%x*}; CH=''${AERC_CELL_PX#*x} ;;
      esac
    fi
    COLS=''${COLUMNS:-80}; ROWS=''${LINES:-24}
    # -4 rows: aerc draws the parts list and status line under the viewer.
    # -2 columns is a safety margin, not a measurement. It was added chasing a
    # right-edge clip that turned out to be the test harness resizing the pane
    # between the render and the screenshot; at full width the image fits.
    W=$(( (COLS - 2) * CW )); H=$(( (ROWS - 4) * CH ))

    # Image FIRST. Emitted after the text it lands below a full screen of
    # chawan output, which is what made the text look like the real preview.
    # Every step is best-effort: a render failure must never cost the reader
    # the text, so the script always exits 0.
    PNG="$(printf '%s' "$PART" | ${lib.getExe mailPreview} --html --render-only 2>/dev/null | tail -1)"
    if [ -n "''${PNG:-}" ] && [ -f "$PNG" ] && [ "$W" -gt 50 ] && [ "$H" -gt 50 ]; then
      magick "$PNG" -resize "''${W}x" -crop "''${W}x''${H}+0+0" +repage png:- 2>/dev/null \
        | img2sixel 2>/dev/null || true
      printf '\n'
    fi
    printf '%s' "$PART" | ${lib.getExe mailPreview} --html --text
    exit 0
  '';

  # Markdown is the ONLY hand-written form of a message body in this setup; HTML
  # is generated on the way out and destroyed on the way in. These two scripts
  # are that pair, and both are on PATH (not just referenced by store path)
  # because three unrelated callers need them: aerc's [multipart-converters],
  # aerc's reply/forward templates, and the nvim mail ftplugin.
  #
  # Plain gfm, NOT gfm-raw_html. `-raw_html` reads as "keep the Markdown clean",
  # but it is a silent-deletion switch: pandoc's gfm writer emits the literal
  # placeholder `[TABLE]` for any table it cannot express as a pipe table, and
  # with raw HTML disabled there is no fallback, so the content is dropped. A
  # 29KB table-layout message converted to 100 bytes reading `[TABLE]` and a
  # tracking pixel, and was forwarded that way. Raw-HTML passthrough is the
  # lesser evil: soup in the composer beats a body that isn't there.
  # For third-party HTML whose layout matters, don't convert at all — `:forward
  # -F` attaches the original as message/rfc822 (bound to F in binds.conf).
  #
  # $1 is a wrap width, and 0 (the default) means do not wrap: one paragraph
  # comes back as one line, matching the soft-wrap-only editor. The nvim
  # ftplugin passes its own textwidth, so the two agree by construction --
  # set textwidth there and the conversion follows it.
  #
  # Unwrapped output can exceed the 998-octet line limit of RFC 5322. That is
  # safe here only because aerc encodes the body quoted-printable, which soft-
  # breaks long lines on the wire.
  mailHtmlToMd = pkgs.writeShellApplication {
    name = "mail-html2md";
    runtimeInputs = [ pkgs.pandoc ];
    text = ''
        # gfm-raw_html, NOT plain gfm. GFM PERMITS raw HTML, so pandoc passes
        # every <div>/<span> through untouched -- a Gmail reply arrived in the
        # composer as `<div dir="ltr">` wrappers around each line with blank
        # lines between. Disabling the extension drops the tags, keeps the prose.
        #
        # An &nbsp;-only paragraph survives as a line holding one non-breaking
        # space, which [[:space:]] does not match -- strip it explicitly or a
        # quoted reply is half `> ` once `quote` has prefixed every line.
        #
        # Always unwrapped: one paragraph is one line, which is what the
        # soft-wrap-only editor and every recipient's reflowing client want.
        # aerc encodes the body quoted-printable, so long lines get soft
        # breaks on the wire and the 998-octet RFC 5322 limit is not at risk.
        exec pandoc -f html -t gfm-raw_html --wrap=none \
        | sed 's/\xc2\xa0//g; s/^[[:space:]]*$//' | cat -s
    '';
  };

  # Standalone documents, not fragments: Outlook and Gmail both accept a bare
  # fragment, but a <head> is the only place to put the CSS below, and mail
  # clients strip <style> far less often than they honour a stylesheet link.
  # The palette is GitHub's, chosen because the Markdown was written expecting
  # GitHub's rendering of it.
  #
  # --no-highlight: pandoc's syntax highlighter emits a <div class="sourceCode">
  # wrapper full of per-token <span>s and anchor links, which no mail client
  # styles and every mail client's quoting mangles. Plain <pre><code> survives.
  mailMdToHtmlTemplate = pkgs.writeText "mail-md2html.html" ''
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <style>
    body{font-family:-apple-system,"Segoe UI",Helvetica,Arial,sans-serif;font-size:14px;line-height:1.5;color:#1f2328}
    blockquote{margin:0 0 0 .8em;padding:0 0 0 .8em;border-left:3px solid #d0d7de;color:#57606a}
    pre,code{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:13px}
    pre{background:#f6f8fa;padding:.6em .8em;border-radius:6px;overflow-x:auto}
    code{background:#f6f8fa;padding:.1em .3em;border-radius:4px}
    pre code{background:none;padding:0}
    table{border-collapse:collapse}th,td{border:1px solid #d0d7de;padding:.3em .6em}
    img{max-width:100%}
    a{color:#0969da}
    </style>
    </head>
    <body>
    $body$
    </body>
    </html>
  '';

  mailMdToHtml = pkgs.writeShellApplication {
    name = "mail-md2html";
    runtimeInputs = [ pkgs.pandoc ];
    text = ''
      exec pandoc -f gfm -t html5 --standalone --no-highlight \
        --email-obfuscation=none --template=${mailMdToHtmlTemplate}
    '';
  };

  # Tab-completion for aerc's To/Cc/Bcc fields, ranked by frecency over mail you
  # have actually exchanged. aerc has no built-in address book at all: without an
  # address-book-cmd, <C-o> completes nothing, in compose AND in forward.
  aercAddressBook = pkgs.writeShellApplication {
    name = "aerc-addressbook";
    runtimeInputs = [ pkgs.himalaya pkgs.python3 ];
    text = ''exec python3 ${./files/aerc-addressbook.py} "$@"'';
  };

  # arc-kick: the Beam is silent -> find out why, fix what software can. On
  # demand only, never a timer: the failure is rare, not time-critical, and a
  # poller would be watching for something it cannot repair anyway. Keeps no
  # state — every fact is read live from the device that owns it.
  arcKick = pkgs.writeShellApplication {
    name = "arc-kick";
    runtimeInputs = [ pkgs.curl pkgs.libnotify ];  # pactl/systemctl come from the system
    text = ''exec bash ${./files/arc-kick.sh} "$@"'';
  };

  # aerc `b`: the selected message -> a calendar event, Superhuman-style.
  # Gemini reads the mail, a Textual form sits beside the message so the
  # extraction can be checked against it, and `morgen calendar create` runs
  # only on ctrl+s.
  #
  # The form MUST take the keyboard from /dev/tty: aerc's :pipe puts the
  # message on fd 0, so a TUI that inherits stdin reads mail headers as
  # keystrokes. Structured output is enforced by the API (responseSchema +
  # responseMimeType), not by asking the model for JSON in the prompt.
  # bubbletea + lipgloss, same idiom as brscan-tui above: rounded panels, ANSI
  # 16-palette so it follows the omarchy theme, keybind bar. Go source in
  # files/aerc-cal/; shells out to morgen (put on PATH by wrapProgram).
  aercCal = pkgs.buildGoModule {
    pname = "aerc-cal";
    version = "0.1.0";
    src = ./files/aerc-cal;
    vendorHash = "sha256-68yFB1u5DlLh6PTRCECCsmZNwcoGxXVrQDCO0FkTsL4=";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postInstall = ''
      wrapProgram $out/bin/aerc-cal \
        --prefix PATH : ${lib.makeBinPath [ pkgs.morgen-cli ]}
    '';
  };

  # aerc `i`: the selected message -> a Morgen booking link + a threaded reply
  # draft. The sibling of `b` (aerc-cal), same bubbletea idiom.
  #
  # A booking link is a 1:1 instrument. calendar-availability is explicit that
  # two or more attendees means a POLL, never a link or a hand-listed time, so
  # this REFUSES a thread with other humans on it rather than quietly offering
  # the wrong thing.
  #
  # The slot rules live in slots.go because `morgen calendar free` does not know
  # them: it returns UTC, applies no working hours, and cannot see that the hour
  # BEFORE a teaching commitment is also blocked.
  aercInvite = pkgs.buildGoModule {
    pname = "aerc-invite";
    version = "0.1.0";
    src = ./files/aerc-invite;
    vendorHash = "sha256-KbkCB5DA+r9mjqHRB67uFEm9mF1jJZivrdbC+Lo2JMk=";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postInstall = ''
      wrapProgram $out/bin/aerc-invite \
        --prefix PATH : ${lib.makeBinPath [ pkgs.morgen-cli pkgs.himalaya ]}
    '';
  };

  # Morgen ships no usable icon, so pull the real one from the web app's
  # apple-touch-icon (a real 180px PNG).
  morgenIcon = pkgs.fetchurl {
    url = "https://web.morgen.so/apple-touch-icon.png";
    hash = "sha256-MiLXn1LrP/9idaof4t2fAAADyh3+qw9bdqMva2h7LPE=";
  };

  # Claude scheduled routines — the Linux equivalent of the macOS launchd agents
  # in dotfiles/Library/LaunchAgents (which never ran here: Linux has no launchd
  # and no ~/Library). Each is a systemd user timer+oneshot that invokes a
  # /<skill> slash command through the `claude` CLI's Remote Control (--rc --bg),
  # so no scheduled-tasks/ dir is needed — the skill bodies live in ~/.claude/
  # skills. Adapted from the plists: `claude` not `claude-stable`, $HOME not the
  # Mac path, vault at ~/notes not ~/Documents/Notes/Vault. Logs -> the journal
  # (journalctl --user -u claude-<name>). See ~/nix/CLAUDE.md.
  claudeRoutineEnv = [
    # systemd user services get a bare env — no shell rc, no home.sessionVariables.
    # Include the bun/pixi global-bin dirs (qmd etc.). BUN_INSTALL keeps bun's
    # global dir on-PATH despite XDG_CACHE_HOME (see dotfiles/.shell_path).
    #
    # No CDP_PORT: the CLIs discover their endpoint themselves (the Electron
    # desktop app's port, then Chrome/Chromium), so the routines' morgen calls
    # find the browser-wide :9222 without being told — and stay correct if a
    # desktop app ever lands on this host.
    "PATH=%h/.local/bin:%h/.bun/bin:%h/.pixi/bin:%h/.nix-profile/bin:/usr/bin:/bin"
    "CLAUDE_CONFIG_DIR=%h/.claude"
    "BUN_INSTALL=%h/.bun"
  ];
  # Spawn a Claude session into a Herdr tab, so the routines' agents show up in
  # the workspace list the user is actually looking at. `claude --bg` is invisible
  # to `herdr agent list` — that visibility is the whole point of this helper.
  # Keeps `-n "$LABEL"` so `agent-msg`/`claude agents` still resolve the session
  # by name (the wrapup + shutdown routines below depend on that).
  # usage: claude-herdr-spawn <dir> <tab-label> <agent-name> [prompt] [claude-agent] [args-cmd]
  # args-cmd: run once the pane exists, with HERDR_PANE_ID exported; each stdout
  # line becomes an extra claude arg.
  claudeHerdrSpawn = pkgs.writeShellScript "claude-herdr-spawn" ''
    set -uo pipefail
    DIR="$1"; LABEL="$2"; AGENT_NAME="$3"; PROMPT="''${4:-}"; CLAUDE_AGENT="''${5:-}"; ARGS_CMD="''${6:-}"
    cd "$DIR" || exit 1

    # Herdr app path (herdr-core, `hc`): preferred whenever hc exists. The agent lands in ONE
    # dedicated "Routines" space, a tab per routine, so scheduled agents never accrete spaces.
    # --outlive-parent keeps it alive after this oneshot unit exits. `--remote-control` takes an
    # optional NAME, so `--rc "task"` would swallow the task: always pass the name.
    if command -v hc >/dev/null 2>&1 && { hc server status >/dev/null 2>&1 || hc server start >/dev/null 2>&1; }; then
      HC_NAME=$(printf '%s' "$AGENT_NAME" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-' | cut -c1-32)

      # Reclaim our own name from a finished agent; never kill a working or blocked one.
      if HC_OLD=$(hc get "$HC_NAME" 2>/dev/null) && [ "$(printf '%s' "$HC_OLD" | jq -r .state)" = live ]; then
        case "$(printf '%s' "$HC_OLD" | jq -r '.status.state // ""')" in
          idle|done)
            echo "reclaiming the name $HC_NAME from a finished agent $(printf '%s' "$HC_OLD" | jq -r .address)" >&2
            hc kill "$HC_NAME" >/dev/null 2>&1 || true
            for _ in $(seq 1 10); do
              [ "$(hc get "$HC_NAME" 2>/dev/null | jq -r '.state // "gone"')" = live ] || break
              sleep 0.5
            done ;;
        esac
      fi

      HC_SPACE=""; HC_NEW_SPACE=0
      if HC_LS=$(herdr-app ls 2>/dev/null) && [ -n "$HC_LS" ]; then
        HC_SPACE=$(printf '%s' "$HC_LS" | jq -r '[.spaces[] | select(.machine == null and .name == "Routines")][0].id // empty')
      fi
      [ -n "$HC_SPACE" ] || { HC_SPACE="sp$(openssl rand -hex 16)"; HC_NEW_SPACE=1; }
      HC_TAB="tb$(openssl rand -hex 16)"

      CLAUDE_AGENT_ARGS=()
      [ -n "$CLAUDE_AGENT" ] && CLAUDE_AGENT_ARGS=(--agent "$CLAUDE_AGENT")
      # No pane exists yet, so HERDR_PANE_ID is deliberately unset for args-cmd.
      EXTRA_ARGS=()
      [ -n "$ARGS_CMD" ] && mapfile -t EXTRA_ARGS < <(env -u HERDR_PANE_ID bash -c "$ARGS_CMD")
      ARGV=(claude --remote-control "$LABEL" --effort medium -n "$LABEL" ''${CLAUDE_AGENT_ARGS[@]+"''${CLAUDE_AGENT_ARGS[@]}"} ''${EXTRA_ARGS[@]+"''${EXTRA_ARGS[@]}"})
      [ -n "$PROMPT" ] && ARGV+=("$PROMPT")

      HC_ERR=$(mktemp "''${TMPDIR:-/tmp}/claude-herdr-spawn.XXXXXX")
      if ! HC_OUT=$(hc run --bg --json --name "$HC_NAME" --cwd "$DIR" --outlive-parent \
            --label "herdr.space=$HC_SPACE" --label "herdr.tab=$HC_TAB" \
            --label "routine=$AGENT_NAME" -- "''${ARGV[@]}" 2>"$HC_ERR"); then
        echo "hc run failed: $(cat "$HC_ERR")" >&2; rm -f "$HC_ERR"; exit 1
      fi
      rm -f "$HC_ERR"
      HC_T=$(printf '%s' "$HC_OUT" | jq -r .address)

      # The app adopts the labelled terminal asynchronously; name the tab/space once it has.
      if [ -n "''${HC_LS:-}" ]; then
        for _ in $(seq 1 20); do
          herdr-app do tab.rename --id "$HC_TAB" --name "$LABEL" >/dev/null 2>&1 && break
          sleep 0.5
        done
        [ "$HC_NEW_SPACE" = 1 ] && herdr-app do space.rename --id "$HC_SPACE" --name Routines >/dev/null 2>&1
      fi

      # Verify the prompt was taken up (turn advanced or working), not merely typed.
      if [ -n "$PROMPT" ]; then
        HC_OK=0
        for _ in $(seq 1 60); do
          HC_G=$(hc get "$HC_T" 2>/dev/null) || break
          [ "$(printf '%s' "$HC_G" | jq -r .state)" = live ] || break
          if [ "$(printf '%s' "$HC_G" | jq -r '.turn // 0')" -ge 1 ] \
             || [ "$(printf '%s' "$HC_G" | jq -r '.status.state // ""')" = working ]; then
            HC_OK=1; break
          fi
          sleep 1
        done
        [ "$HC_OK" = 1 ] || { echo "agent $HC_T did not start working on the prompt" >&2; exit 1; }
      fi
      echo "spawned '$LABEL' in herdr app (terminal=$HC_T space=$HC_SPACE tab=$HC_TAB)"
      exit 0
    fi

    command -v herdr >/dev/null 2>&1 || { echo "no herdr on this host" >&2; exit 1; }

    # `herdr server` runs headless in the FOREGROUND — detach and poll for the
    # socket rather than racing it. A stopped server is startable, not a reason
    # to fall back to --bg.
    if ! herdr status server >/dev/null 2>&1; then
      setsid herdr server >/dev/null 2>&1 &
      for _ in $(seq 1 20); do
        herdr status server >/dev/null 2>&1 && break
        sleep 0.5
      done
      herdr status server >/dev/null 2>&1 || { echo "herdr server would not start" >&2; exit 1; }
    fi

    # Land the agent in the workspace that already belongs to $DIR, so a project's
    # agents stay together instead of accreting a new workspace every run (a daily
    # timer would otherwise leave one per day). `workspace list` carries no path,
    # so resolve through panes — `pane list` reports each pane's cwd — and fall
    # back to a label match. Never borrow the FOCUSED workspace: focus is wherever
    # the user happens to be standing and is unrelated to this spawn.
    WORKSPACE=$(herdr pane list 2>/dev/null \
      | jq -r --arg d "$DIR" '[.result.panes[] | select(.cwd == $d) | .workspace_id][0] // empty')
    if [ -z "''${WORKSPACE:-}" ]; then
      WORKSPACE=$(herdr workspace list 2>/dev/null \
        | jq -r --arg l "$(basename "$DIR")" \
            '[.result.workspaces[] | select(.label == $l) | .workspace_id][0] // empty')
    fi

    if [ -n "''${WORKSPACE:-}" ]; then
      CREATED=$(herdr tab create --workspace "$WORKSPACE" --cwd "$DIR" --label "$LABEL" --no-focus) \
        || { echo "herdr tab create failed in workspace $WORKSPACE for $DIR" >&2; exit 1; }
      PANE=$(printf '%s' "$CREATED" | jq -r '.result.root_pane.pane_id')
      TAB=$(printf '%s' "$CREATED" | jq -r '.result.tab.tab_id')
    else
      # Nothing for this project yet. `workspace create` already yields a root pane
      # at --cwd; calling `tab create` after it would strand an empty shell tab.
      # Creation failed transiently at 03:00 on 2026-08-31, then succeeded unchanged
      # by hand. Retry, and keep stderr separate so the mise banner cannot corrupt
      # the JSON payload jq parses (the same constraint as `agent start` below).
      WS=""
      WS_ERR=""
      ERR_FILE=$(mktemp "''${TMPDIR:-/tmp}/claude-herdr-spawn.XXXXXX")
      for _ in $(seq 1 5); do
        if WS=$(herdr workspace create --label "$(basename "$DIR")" --cwd "$DIR" 2>"$ERR_FILE"); then
          break
        fi
        WS=""
        WS_ERR=$(cat "$ERR_FILE")
        sleep 1
      done
      rm -f "$ERR_FILE"
      if [ -z "''${WS:-}" ]; then
        echo "herdr workspace create failed for $DIR: ''${WS_ERR:-no error output}" >&2
        exit 1
      fi
      PANE=$(printf '%s' "$WS" | jq -r '.result.root_pane.pane_id')
      TAB=$(printf '%s' "$WS" | jq -r '.result.root_pane.tab_id')
      herdr tab rename "$TAB" "$LABEL" >/dev/null 2>&1 || true
    fi
    [ -n "''${PANE:-}" ] && [ "$PANE" != null ] || { echo "no pane for $DIR" >&2; exit 1; }

    # `agent start` launches + detects + waits for interactive readiness in ONE
    # call; pane run + agent wait races and returns agent_not_found.
    #
    # A freshly created workspace's root pane is not a live shell yet: starting
    # immediately fails with `agent_pane_busy: ... is not an available shell`
    # (reproduced 2026-08-13; the same call succeeded after ~3s). Retry rather
    # than sleeping a fixed amount, since the delay is load-dependent.
    #
    # stdout and stderr must stay SEPARATE. herdr prints the success payload on
    # stdout and its error JSON on stderr, but `herdr` here is a mise shim whose
    # activation banner ("mise ~/.config/mise/config.toml tools: herdr@0.8.0")
    # also goes to stderr. Merged with 2>&1 that banner prefixes the payload, jq
    # rejects the whole thing, and a spawn that actually SUCCEEDED is reported as
    # a failure and torn down by the tab close below.
    # RECLAIM OUR OWN NAME FIRST. `agent_name_taken` is PERSISTENT -- the retry loop below is
    # built for not-ready errors and cannot clear it, so a finished agent squatting the name
    # burns 15 tries and exits 1. Nothing else releases it: claude-assistant-shutdown closes
    # only `nightly-wrapup` (it /clears `assistant`), so vault-compile's own Done pane from the previous
    # night blocked every subsequent run (failed 2026-09-20 and -21, same cause).
    #
    # Only a NOT-WORKING agent is reclaimed. Killing a run still in progress to start another
    # would be worse than the collision: a nightly that overruns into the next night's slot
    # should be left alone, and the exit below reports the collision honestly.
    if STALE=$(herdr agent list 2>/dev/null) && printf '%s' "$STALE" | jq -e . >/dev/null 2>&1; then
      STALE_TAB=$(printf '%s' "$STALE" | jq -r --arg n "$AGENT_NAME" '
        .result.agents[]
        | select(.name == $n and (.agent_status == "idle" or .agent_status == "done"))
        | .tab_id' | head -1)
      if [ -n "''${STALE_TAB:-}" ] && [ "$STALE_TAB" != null ]; then
        echo "reclaiming the name $AGENT_NAME from a finished agent in tab $STALE_TAB" >&2
        herdr tab close "$STALE_TAB" >/dev/null 2>&1 || \
          echo "could not close $STALE_TAB; agent start will report the collision" >&2
      fi
    fi

    STARTED=""
    START_ERR=""
    ERR_FILE=$(mktemp "''${TMPDIR:-/tmp}/claude-herdr-spawn.XXXXXX")
    # --agent replaces claude's default system prompt, so a routine's MAIN
    # session runs the assistant persona instead of the coding one.
    CLAUDE_AGENT_ARGS=()
    [ -n "$CLAUDE_AGENT" ] && CLAUDE_AGENT_ARGS=(--agent "$CLAUDE_AGENT")
    EXTRA_ARGS=()
    [ -n "$ARGS_CMD" ] && mapfile -t EXTRA_ARGS < <(HERDR_PANE_ID="$PANE" eval "$ARGS_CMD")
    # --dangerously-load-development-channels stops on a confirm dialog that holds
    # `agent start` at Blocked until it times out. Option 1 is preselected: answer it.
    case " ''${EXTRA_ARGS[*]-} " in
      *' --dangerously-load-development-channels '*)
        ( for _ in $(seq 1 60); do
            herdr pane read "$PANE" 2>/dev/null | grep -q 'I am using this for local development' \
              && { herdr pane send-keys "$PANE" enter >/dev/null 2>&1; break; }
            sleep 1
          done ) >/dev/null 2>&1 &
        ;;
    esac
    # RETRY ON ANY ERROR, not just agent_pane_busy. `agent start` requires the pane to
    # already be at its interactive shell prompt and rejects synchronously if it is not --
    # but the rejection string is NOT always `agent_pane_busy`: on the cold/idle 03:00 box the
    # shell prompt is not up within the ~40ms after tab.create, and herdr returned a DIFFERENT
    # not-ready error that the old `*) break` treated as fatal, so the nightly vault-compile
    # spawn died four nights running (agent.start errored once, no retry). Every error here is
    # either transient (retrying is the fix) or persistent (15 tries then the exit below fires
    # the same way), so retry uniformly and record each reason -- the old path deleted the
    # stderr tempfile and left `outcome="error"` with no string in any log.
    for _ in $(seq 1 15); do
      if STARTED=$(herdr agent start "$AGENT_NAME" --kind claude --pane "$PANE" --timeout 60000 \
                     -- --rc --effort medium -n "$LABEL" ''${CLAUDE_AGENT_ARGS[@]+"''${CLAUDE_AGENT_ARGS[@]}"} \
                     ''${EXTRA_ARGS[@]+"''${EXTRA_ARGS[@]}"} 2>"$ERR_FILE"); then
        break
      fi
      STARTED=""
      START_ERR=$(cat "$ERR_FILE")
      echo "agent start not ready (retrying): ''${START_ERR:-no error output}" >&2
      sleep 1
    done
    rm -f "$ERR_FILE"
    if [ -z "''${STARTED:-}" ] || ! printf '%s' "$STARTED" | jq -e '.result.agent.interactive_ready == true' >/dev/null 2>&1; then
      herdr tab close "$TAB" >/dev/null 2>&1 || true
      echo "agent start failed: ''${START_ERR:-pane never became an available shell}" >&2; exit 1
    fi

    if [ -n "$PROMPT" ]; then
      # Exit 0 without --wait only means "text written to the pane": Claude's TUI
      # collapses a big paste and intermittently eats the trailing Enter. Verify
      # with --until working. `timeout` means it DID submit and is still working;
      # only agent_prompt_stalled means it did not. Never close the tab on a stall.
      POUT=$(herdr agent prompt "$PANE" "$PROMPT" --wait --until working --timeout 15000 2>&1) || {
        case "$POUT" in
          *agent_prompt_stalled*)
            herdr pane send-keys "$PANE" enter >/dev/null 2>&1
            sleep 2
            echo "note: prompt stalled in the input box; sent enter" >&2 ;;
          *'"code":"timeout"'*) : ;;
          *) echo "prompt delivery failed: $POUT" >&2 ;;
        esac
      }
    fi
    echo "spawned '$LABEL' in herdr (pane=$PANE tab=$TAB)"
  '';
  # Deliver a prompt to a LIVE herdr agent by name, verified. Empty text only
  # checks liveness. An exited claude drops out of `herdr agent list`, so
  # `agent get` failing means "no live agent".
  # usage: claude-herdr-deliver <agent-name> [text] [title]
  # title: if the name finds nothing, accept the one agent with this terminal title and cwd == $PWD
  # exit: 0 delivered (or alive), 3 no live agent, 1 delivery failed
  claudeHerdrDeliver = pkgs.writeShellScript "claude-herdr-deliver" ''
    set -uo pipefail
    NAME="$1"; TEXT="''${2:-}"; TITLE="''${3:-}"

    # Herdr app path (`hc`): preferred whenever hc exists. The terminal is found by hc name (same
    # derivation as claudeHerdrSpawn), else by Claude session name (TITLE) among live terminals in
    # $PWD -- so an assistant started by hand (`bridge-code --name Assistant`) is still the live one.
    # Nothing found falls through to the herdr TUI path. Never interrupts: only an idle terminal
    # is typed into.
    # HC-BEGIN
    if command -v hc >/dev/null 2>&1 && hc server status >/dev/null 2>&1; then
      HC_NAME=$(printf '%s' "$NAME" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-' | cut -c1-32)
      SESS_DIR="''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
      HC_T=""
      if HC_G=$(hc get "$HC_NAME" 2>/dev/null) && [ "$(printf '%s' "$HC_G" | jq -r '.state // ""')" = live ]; then
        HC_T=$(printf '%s' "$HC_G" | jq -r .address)
      elif [ -n "$TITLE" ]; then
        HC_CANDS=""
        for A in $(hc ls 2>/dev/null | jq -r --arg d "$PWD" '.terminals[]? | select(.state == "live" and .cwd == $d) | .address'); do
          PID=$(hc get "$A" 2>/dev/null | jq -r '.foreground.pid // empty')
          [ -n "$PID" ] && [ -r "$SESS_DIR/$PID.json" ] || continue
          [ "$(jq -r '.name // ""' "$SESS_DIR/$PID.json" 2>/dev/null)" = "$TITLE" ] && HC_CANDS="$HC_CANDS $A"
        done
        set -- $HC_CANDS
        [ "$#" -eq 1 ] && HC_T="$1"
      fi
      if [ -n "$HC_T" ]; then
        [ -n "$TEXT" ] || exit 0
        hc_get() { hc get "$HC_T" 2>/dev/null; }
        hc_session() {
          local pid; pid=$(hc_get | jq -r '.foreground.pid // empty')
          [ -n "$pid" ] && jq -r '.sessionId // empty' "$SESS_DIR/$pid.json" 2>/dev/null
        }
        HC_STATE=$(hc_get | jq -r '.status.state // ""')
        case "$HC_STATE" in
          idle|done) ;;
          *) echo "$NAME ($HC_T) is $HC_STATE; not sending $TEXT" >&2; exit 1 ;;
        esac
        if [ "$TEXT" = /clear ]; then
          BEFORE=$(hc_session)
          hc send --if idle "$HC_T" /clear >/dev/null 2>&1
          AFTER=""
          for _ in $(seq 1 20); do
            AFTER=$(hc_session)
            [ -n "$AFTER" ] && [ "$AFTER" != "$BEFORE" ] && break
            sleep 0.5
          done
          if [ -z "$AFTER" ] || [ "$AFTER" = "$BEFORE" ]; then
            hc keys "$HC_T" enter >/dev/null 2>&1
            echo "note: /clear did not take; sent enter" >&2
            sleep 3
            AFTER=$(hc_session)
          fi
          if [ -n "$AFTER" ] && [ "$AFTER" != "$BEFORE" ]; then
            echo "cleared $NAME ($HC_T): session $BEFORE -> $AFTER"; exit 0
          fi
          echo "/clear to $NAME ($HC_T) did not take (session still $BEFORE)" >&2; exit 1
        fi
        TURN0=$(hc_get | jq -r '.turn // 0')
        hc send --if idle "$HC_T" "$TEXT" >/dev/null 2>&1 || { echo "hc send to $NAME ($HC_T) failed" >&2; exit 1; }
        for _ in $(seq 1 30); do
          G=$(hc_get) || break
          if [ "$(printf '%s' "$G" | jq -r '.turn // 0')" -gt "$TURN0" ] \
             || [ "$(printf '%s' "$G" | jq -r '.status.state // ""')" = working ]; then
            echo "delivered $TEXT to $NAME ($HC_T)"; exit 0
          fi
          sleep 0.5
        done
        echo "delivery of $TEXT to $NAME ($HC_T) not confirmed" >&2; exit 1
      fi
    fi
    # HC-END

    command -v herdr >/dev/null 2>&1 && herdr status server >/dev/null 2>&1 || exit 3
    # stdout only: the mise banner goes to stderr and would break jq.
    if ! { AGENT=$(herdr agent get "$NAME" 2>/dev/null) \
        && printf '%s' "$AGENT" | jq -e '.result.agent.pane_id' >/dev/null 2>&1; }; then
      # A session relaunched without its name is still ours if title and cwd match.
      [ -n "$TITLE" ] || exit 3
      MATCHES=$(herdr agent list 2>/dev/null | jq -r --arg t "$TITLE" --arg d "$PWD" \
        '[.result.agents[] | select(.terminal_title_stripped == $t and .cwd == $d) | .pane_id] | .[]') || exit 3
      [ -n "$MATCHES" ] && [ "$(printf '%s\n' "$MATCHES" | wc -l)" -eq 1 ] || exit 3
      AGENT=$(herdr agent get "$MATCHES" 2>/dev/null) \
        && printf '%s' "$AGENT" | jq -e '.result.agent.pane_id' >/dev/null 2>&1 || exit 3
    fi
    [ -n "$TEXT" ] || exit 0
    PANE=$(printf '%s' "$AGENT" | jq -r '.result.agent.pane_id')
    STATUS=$(printf '%s' "$AGENT" | jq -r '.result.agent.agent_status')
    session() { herdr agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_session.value // empty'; }
    status() { herdr agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty'; }
    case "$STATUS" in
      # herdr rejects a prompt to a blocked agent before sending, and a bare
      # Enter would answer whatever dialog is blocking it. Report, don't force.
      blocked) echo "$NAME ($PANE) is blocked on a prompt; not sending $TEXT" >&2; exit 1 ;;
      # /clear is not queued behind a running turn: it runs at once and cuts
      # that turn short. Sent anyway; the log records what was interrupted.
      working) echo "$NAME ($PANE) is busy; sending $TEXT anyway" >&2 ;;
    esac

    if [ "$TEXT" = /clear ]; then
      # /clear never shows a working state, so `--wait` reports
      # agent_prompt_stalled even when it ran. The proof is a new session id.
      BEFORE=$(session)
      POUT=$(herdr agent prompt "$PANE" /clear --wait --until idle --until done --timeout 30000 2>&1)
      [ "$(session)" != "$BEFORE" ] || {
        herdr pane send-keys "$PANE" enter >/dev/null 2>&1
        echo "note: /clear did not take; sent enter" >&2
        sleep 3
      }
      AFTER=$(session)
      if [ -n "$AFTER" ] && [ "$AFTER" != "$BEFORE" ]; then
        echo "cleared $NAME ($PANE): session $BEFORE -> $AFTER, status $(status)"
        exit 0
      fi
      echo "/clear to $NAME ($PANE) did not take (session still $BEFORE): $POUT" >&2
      exit 1
    fi

    # Same stall rule as claudeHerdrSpawn: `timeout` means it submitted and is
    # still working; agent_prompt_stalled means Enter was eaten.
    if POUT=$(herdr agent prompt "$PANE" "$TEXT" --wait --until working --timeout 15000 2>&1); then
      echo "delivered $TEXT to $NAME ($PANE)"; exit 0
    fi
    case "$POUT" in
      *'"code":"timeout"'*) echo "delivered $TEXT to $NAME ($PANE)"; exit 0 ;;
      *agent_prompt_stalled*)
        herdr pane send-keys "$PANE" enter >/dev/null 2>&1
        echo "note: $TEXT stalled in the input box; sent enter" >&2
        if herdr agent wait "$PANE" --until working --until blocked --timeout 10000 >/dev/null 2>&1; then
          echo "delivered $TEXT to $NAME ($PANE)"; exit 0
        fi ;;
    esac
    echo "delivery of $TEXT to $NAME ($PANE) failed: $POUT" >&2
    exit 1
  '';
  claudeRoutines = {
    # The briefing, planning and wrapup prompts come from Claude Duet routines
    # messaging the live "Assistant"; this timer only keeps that session alive.
    # Silent: no prompt is sent.
    "claude-assistant-keepalive" = {
      desc = "Claude assistant keepalive — restart the Assistant with Claude Bridge if absent";
      cwd = "%h/areas/assistant";
      onCalendar = "*-*-* 06:45:00";
      # A boot after 06:45 still spawns: an outage across the timer otherwise
      # leaves no assistant until tomorrow.
      persistent = true;
      spawner = true;
      script = pkgs.writeShellScript "claude-assistant-keepalive" ''
        set -uo pipefail
        cd "$HOME/areas/assistant" || exit 1
        ${claudeHerdrDeliver} assistant "" Assistant
        rc=$?
        # Spawn ONLY when no agent exists (3). After a failed check the live
        # session may still hold the name, and the spawn's reclaim would close it.
        [ "$rc" -eq 3 ] || exit "$rc"
        echo "no live assistant session; spawning one"
        ${claudeHerdrSpawn} "$HOME/areas/assistant" "Assistant" assistant "" assistant \
          "$HOME/.local/bin/bridge-code --name 'Assistant' --print-args"
      '';
    };
    # Daily 03:00, in the Obsidian vault (~/notes on Linux).
    "claude-vault-compile" = {
      desc = "Claude vault compile — nightly notes reindex";
      cwd = "%h/notes";
      onCalendar = "*-*-* 03:00:00";
      spawner = true;
      script = pkgs.writeShellScript "claude-vault-compile" ''
        set -euo pipefail
        cd "$HOME/notes" || exit 1
        ${claudeHerdrSpawn} "$HOME/notes" vault-compile vault-compile "/vault-compile"
      '';
    };
    # Daily 03:30 — headless BACKSTOP snapshot of the vault's LOCAL-ONLY git repo
    # (no remote by design: consulting work product stays off third-party hosts).
    # Primary autosave is the Obsidian Git plugin (30-min commit-and-sync, push
    # disabled), but that only runs while Obsidian is open — this catches stretches
    # where it's closed while the 03:00 compile and other skills rewrite notes.
    # Runs after the compile so it sweeps up whatever that step didn't commit.
    # Plain script, no Claude session, so spawner = false.
    "vault-autocommit" = {
      desc = "Vault autocommit — daily backstop snapshot of ~/notes";
      cwd = "%h/notes";
      onCalendar = "*-*-* 03:30:00";
      spawner = false;
      script = pkgs.writeShellScript "vault-autocommit" ''
        set -uo pipefail
        cd "$HOME/notes" || exit 0
        # No-op on a host where the vault isn't a repo (Mac: Obsidian Sync only).
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
          echo "not a git repo — nothing to do"; exit 0; }
        git add -A
        if git diff --cached --quiet; then
          echo "no changes"
          exit 0
        fi
        git commit -qm "vault: backstop autosave $(date '+%Y-%m-%d %H:%M')"
        git --no-pager diff --shortstat HEAD~1 HEAD
      '';
    };
    # Daily 02:45 — reset the Assistant with /clear (fresh context, same
    # process, so the Duet-driven briefing lands in it) and close a standalone
    # nightly-wrapup. /clear does NOT pick up a new Claude Code version or
    # plugin; that needs a restart (agent-restart, or close its tab and let
    # the 06:45 keepalive spawn a new one).
    "claude-assistant-shutdown" = {
      desc = "Claude assistant reset — /clear the Assistant, close nightly-wrapup";
      cwd = "%h/areas/assistant";
      onCalendar = "*-*-* 02:45:00";
      spawner = false;
      script = pkgs.writeShellScript "claude-assistant-shutdown" ''
        set -uo pipefail
        cd "$HOME/areas/assistant" || exit 1
        stopped=0
        failed=0
        ${claudeHerdrDeliver} assistant /clear Assistant
        case $? in
          0) stopped=$((stopped + 1)) ;;
          3) echo "no live assistant session to clear" ;;
          *) echo "FAILED to /clear the assistant session" >&2; failed=$((failed + 1)) ;;
        esac
        # A standalone nightly-wrapup (spawned when no assistant was live) is
        # closed outright: closing the tab ends the `claude --rc` in the pane.
        # HC-SHUTDOWN-BEGIN
        if command -v hc >/dev/null 2>&1 && hc server status >/dev/null 2>&1; then
          # Herdr app: the routine's terminal is named by claudeHerdrSpawn. Only a live terminal
          # by that exact name is ended; kill, then remove the finished record.
          if hc_w=$(hc get nightly-wrapup 2>/dev/null) && [ "$(printf '%s' "$hc_w" | jq -r '.state // ""')" = live ]; then
            if hc kill nightly-wrapup >/dev/null 2>&1; then
              hc rm nightly-wrapup >/dev/null 2>&1 || true
              echo "closed hc terminal nightly-wrapup"; stopped=$((stopped + 1))
            else
              echo "FAILED to close hc terminal nightly-wrapup" >&2; failed=$((failed + 1))
            fi
          fi
        elif command -v herdr >/dev/null 2>&1 && herdr status server >/dev/null 2>&1; then
          # Match on .name -- the field `herdr agent start` checks for collisions --
          # NOT the terminal title. A herdr restart rewrites every title to
          # "omarchy:herdr-restart", so the old title regex matched nothing, this
          # reported "nothing to stop", and the briefing then died on
          # `agent_name_taken` (2026-09-14). Names come from claudeHerdrSpawn above.
          agents_list=$(herdr agent list 2>/dev/null)
          if printf '%s' "$agents_list" | jq -e . >/dev/null 2>&1; then
            tabs=$(printf '%s' "$agents_list" | jq -r '
              .result.agents[]
              | select(.name == "nightly-wrapup")
              | .tab_id')
          else
            tabs=""
            echo "could not read 'herdr agent list' -- not closing herdr tabs" >&2
            failed=$((failed + 1))
          fi
          for t in ''${tabs:-}; do
            if herdr tab close "$t" >/dev/null 2>&1; then
              echo "closed herdr tab $t"; stopped=$((stopped + 1))
            else
              echo "FAILED to close herdr tab $t" >&2; failed=$((failed + 1))
            fi
          done
        fi
        # Any lingering daemon sessions (adopted, or spawned before the move).
        # `claude` is a mise shim, and mise chatter can reach its STDOUT — which
        # `2>/dev/null` does not catch. Feeding that to jq produced
        # `jq: parse error: Invalid numeric literal at line 1, column 5` on
        # 2026-08-15, so `ids` came out empty and nothing was stopped, silently.
        # Validate first: unparseable means "could not tell", not "none".
        agents_json=$(claude agents --json 2>/dev/null)
        if printf '%s' "$agents_json" | jq -e . >/dev/null 2>&1; then
          ids=$(printf '%s' "$agents_json" \
            | jq -r '.[] | select(.name == "🦞 assistant" or .name == "Assistant" or .name == "morning-briefing" or .name == "nightly-wrapup") | .id')
        else
          ids=""
          echo "could not read 'claude agents --json' — not stopping daemon sessions" >&2
          failed=$((failed + 1))
        fi
        for id in ''${ids:-}; do
          [ "$id" = null ] && continue
          if claude stop "$id"; then
            echo "stopped $id"; stopped=$((stopped + 1))
          else
            echo "FAILED to stop $id" >&2; failed=$((failed + 1))
          fi
        done
        [ "$stopped" -gt 0 ] || echo "nothing to stop"
        # Every failure path above was an echo, and the final command evaluated
        # to 0 either way — so a night where NOTHING could be stopped reported
        # success and the sessions ran on until morning.
        [ "$failed" -eq 0 ] || { echo "$failed shutdown step(s) failed" >&2; exit 1; }
      '';
    };
  };
  mkRoutineService = r: {
    Unit.Description = r.desc;
    Service = {
      Type = "oneshot";
      WorkingDirectory = r.cwd;
      Environment = claudeRoutineEnv;
      ExecStart = "${r.script}";
    } // lib.optionalAttrs r.spawner {
      # Leave the backgrounded `claude --rc --bg` session (and the planning poke)
      # running after the oneshot exits — the launchd equivalent of the plist's
      # AbandonProcessGroup=true.
      KillMode = "process";
    };
  };
  mkRoutineTimer = r: {
    Unit.Description = "${r.desc} (timer)";
    # Persistent defaults to false: don't fire a stale routine on a late boot/wake —
    # a wrapup that missed 22:00 shouldn't run at noon. A routine that CREATES the
    # day's session opts in, because a missed spawn costs every routine that routes
    # into it, and systemd drops a missed firing silently.
    Timer = { OnCalendar = r.onCalendar; Persistent = r.persistent or false; };
    Install.WantedBy = [ "timers.target" ];
  };

in
{
  imports = [
    ../../../modules/shared/home-secrets.nix
    # chromium-flags.conf (CDP :9222, Google sign-in, Omarchy migration guards).
    # Shared with the alarm host; the /etc policies it needs are documented there.
    ../../../modules/linux/chromium.nix
    # yazi previewers: duckdb for tabular files, rich-preview for notebooks,
    # fazif for fd/ripgrep/rga searches through fzf.
    ../../../modules/shared/yazi.nix
    # chrome-cdp + readwise-reader-tools services. Cross-platform module: emits
    # systemd user services + a timer here (Linux) and launchd agents on macOS.
    ../../../modules/shared/reader-services.nix
    # Faithful docx->PDF via real Word in a QEMU Win11 x64 + KVM guest; also a
    # host for Windows-only tools (e.g. BenQ Display QuicKit). Enabled below.
    ../../../modules/shared/word-render.nix
    # services.mail-bridge.accounts: per-account live/archive mode selection,
    # plus the provider-free archive listeners and bounded cycle timers. See
    # services.mail-bridge below for this host's two accounts.
    ../../../modules/shared/mail-bridge-archive.nix
  ];

  # Which implementation answers on the one remaining mail port.
  #
  # THE ARCHIVE IS RETIRED, and so is the personal listener. `mail-bridge` owns
  # 1143 and is the ONLY listener: mbsync reads it for the work channel. Nothing
  # listens on 1144 any more — the personal channel's mbsync goes straight to
  # imap.gmail.com and aerc reads the Maildir, so the personal imapd had no
  # consumer left. Personal SENDING is untouched: it is the
  # `mail-bridge sendmail --provider gmail` CLI invocation in aerc's `outgoing`,
  # which spawns a process and never touches a listener. himalaya's
  # network-backed `personal` gmail-REST account is likewise unaffected.
  #
  # Why: the 48 GB archive.sqlite3 wrote ~609 MB per NO-OP five-minute cycle,
  # leaving ~1.6M extents on CoW btrfs and saturating IO badly enough to freeze
  # the desktop. The local store is now a Maildir under ~/areas/mail, filled by
  # mbsync (see ~/.mbsyncrc and the mbsync-pull service/timer below), so nothing
  # needs the SQLite archive to hold mail. With mode = "live" the archive
  # listener, cycle and retention units are not emitted at all — see
  # modules/shared/mail-bridge-archive.nix. The Graph webhook survives the mode
  # change; it is a provider trigger. The Gmail Pub/Sub subscriber goes with the
  # personal account block: it exists to poke that account's bridge, and there
  # is no longer a bridge to poke.
  #
  # A mode change is NOT invisible to Aerc: transport is identical in both modes
  # (127.0.0.1:1143 plus the `mail-bridge sendmail` shim), but the two
  # serve paths name mailboxes differently, so accounts.conf reads `work.mode`
  # to pick the vocabulary — see xdg.configFile."aerc/accounts.conf" below.
  # Sending is never archived.
  services.mail-bridge.accounts = {
    work = {
      mode = "live";
      # Belt and braces: nothing is emitted in live mode anyway.
      cycleEnabled = false;
      # Outbox restored: the msgraph provider read is canonical for this
      # account (0 rows of unknown read state out of 18,340), so `cycle`'s
      # drain reconciles against current flags. outboxEnabled defaults to true.
      address = "ehu@law.virginia.edu";
      provider = "msgraph";
      port = 1143;
      liveUnit = "mail-bridge";
      # Same broker and same grant as the live unit and as himalaya's msgraph
      # backend: ortie mints from the stored refresh token and refreshes itself.
      tokenEnvironmentVariable = "MAIL_BRIDGE_TOKEN_CMD";
      tokenCommand = "${lib.getExe pkgs.ortie} -a msgraph token show";
      staleAfterMs = 900000; # 15 minutes: three missed cycles
      keepGenerations = 2;
      # Sized for steady state, not for the seed: the initial acquisition is a
      # separate, explicitly bounded `archive account seed` run. maxElapsedMs is
      # well under the five-minute cadence so a slow cycle is cut off rather
      # than overlapping the next one.
      budgets = {
        maxRequests = 20000;
        maxPages = 2000;
        maxMessages = 50000;
        maxRawBytes = 2147483648;
        maxRetries = 4;
        maxElapsedMs = 240000; # 4 minutes
        maxOperations = 2000;
      };
      # Provider-driven trigger. Graph posts a notification to the tunnel and
      # the receiver runs the SAME bounded cycle the timer runs, so mail lands
      # in seconds rather than at the next five-minute tick. The timer is not
      # removed: it is the safety net for a notification that is missed,
      # refused, or arrives while the subscription has lapsed.
      #
      # The URL is PATH-based on the hostname the readwise tunnel already owns,
      # and its ingress rule must stay AHEAD of that catch-all
      # (modules/shared/reader-services.nix). Graph validates this URL
      # synchronously at subscription creation, so the route has to be live
      # before the unit can succeed.
      graphWebhookEnabled = true;
      # Hosted by the live `mail-bridge` unit (imapd --notification-url), not a
      # unit of its own: in a separate process the refresh's SELECT was
      # stale-served the pre-notification view, so no notification ever
      # delivered mail (2026-11-04).
      graphWebhookStandalone = false;
      graphWebhookUrl = "https://webhook.eddyhu.com/graph";
      # What a notification now runs. The archive is deleted, so there is no
      # in-process cycle left to trigger: the receiver spawns the same
      # guarded mbsync the timer runs, narrowed to the `work` channel's INBOX (the timer syncs every folder). The guard
      # locks per account, so a slow Gmail pull no longer drops this; `--wait`
      # queues it behind an in-flight Work pull instead of skipping. Spawned
      # directly, no shell. The guard also runs `notmuch new` under the lock the
      # taggers wait on -- without it this refresh left renames unindexed.
      # mbsyncPushRefresh.work, then a non-blocking start of neverest-mail-sync@work.
      refreshCommand = "${pushRefreshWithPimdir "work"}";
    };
    # Receiver-only: mbsync reads imap.gmail.com directly, so there is no bridge,
    # port or budget here -- just the Pub/Sub subscriber. It pulls (no public
    # endpoint), re-calls users.watch before the seven-day lapse, and runs the
    # same guarded pull as the timer, narrowed to the `personal` channel.
    personal = {
      address = "eddyhu@gmail.com";
      provider = "gmail";
      tokenEnvironmentVariable = "MAIL_BRIDGE_GMAIL_TOKEN_CMD";
      tokenCommand = "${lib.getExe pkgs.ortie} -a google token show";
      gmailPushEnabled = true;
      gmailPushSubscription = "projects/eddyhu-gws-cli/subscriptions/gmail-push-mail-bridge";
      gmailPushTopic = "projects/eddyhu-gws-cli/topics/gmail-push";
      # mbsyncPushRefresh.personal, then a non-blocking start of neverest-mail-sync@personal.
      refreshCommand = "${pushRefreshWithPimdir "personal"}";
    };
  };

  # Ships qemu + swtpm + xorriso + the VM provisioning kit (word-render-provision,
  # start-winvm.sh, ...). See modules/shared/word-render/README.md. (2026-07-11)
  programs.wordRender.enable = true;

  # This computer is the always-on primary: it runs BOTH the chrome-cdp browser
  # and the readwise webhook + sweep (the tunnel points here). See
  # modules/shared/reader-services.nix.
  readerServices = {
    enableChromeCdp = true;
    enableReadwise = true;
    enablePaperpile = true;
    # Only this host has an everyday chromium on CDP :9222 to borrow from.
    enableCrumbRefresh = true;
  };

  # Basic home-manager configuration
  home = {
    stateVersion = "25.05";

    # Cherry-picked packages not in Omarchy/pacman
    packages = (import ../../../modules/linux/omarchy-packages.nix {
      inherit pkgs;
      profile = userInfo.profile or "full";
    })
      # Brother DS-740D scanner: patched brscan5 + wrapped scanimage (`brscan`).
      # See the `brscan5Patched`/`brscan` let-bindings above. Three root-owned
      # deps home-manager (foreign distro, no NixOS hardware.sane module) can't
      # place — install once, like the chromium managed policy below:
      #
      #   # 1. USB access rule (grant the seat user the scanner node):
      #   sudo install -Dm644 \
      #     ~/nix/hosts/linux/omarchy/files/60-brother-ds740d.rules \
      #     /etc/udev/rules.d/60-brother-ds740d.rules
      #
      #   # 2. brother5 backend reads model tables from these hard-coded paths;
      #   #    point them at the patched store config (via the home symlink below):
      #   sudo mkdir -p /etc/opt/brother/scanner
      #   sudo ln -sfn ~/.local/state/brother/brscan5 /etc/opt/brother/scanner/brscan5
      #   sudo ln -sfn ~/.local/state/brother/brscan5/models /etc/opt/brother/scanner/models
      #
      #   # 3. Force the scanner's port to USB 2.0 (unstable at SuperSpeed) —
      #   #    event-driven udev rules that survive sleeps/drops/replugs:
      #   sudo install -Dm644 \
      #     ~/nix/hosts/linux/omarchy/files/99-ds740d-force-usb2.rules \
      #     /etc/udev/rules.d/99-ds740d-force-usb2.rules
      #   sudo udevadm control --reload && sudo udevadm trigger
      #
      #   # 4. Button watcher: the brscan-skey daemon hard-codes its /opt path.
      #   #    Symlink it to the store copy (the brscan-skey user service runs it):
      #   sudo mkdir -p /opt/brother/scanner
      #   sudo ln -sfn ~/.local/state/brother/brscan-skey /opt/brother/scanner/brscan-skey
      #   # Press the scanner's Start button → duplex scan lands in ~/scans/*.pdf.
      #
      # Scanning front-ends:
      #   brscan-tui   # interactive gum TUI (mode/dpi/sides/format incl. PDF → scan)
      #   brscan …     # raw scanimage (e.g. `brscan -L`, `--format=png -o x.png`)
      # (brscanPdf is the TUI's internal PDF engine — see runtimeInputs, not on PATH.)
      # ghostty: the default terminal here (see xdg-terminals.list below). Comes
      # from the Linux overlay's nixGLIntel-wrapped override, not pacman — the
      # wrapper is also where GDK_SCALE gets unset, which the distro build would
      # need a hand-maintained desktop-entry override to do.
      ++ [
        brscan brscanTui vimiumToggle mailPreview aercAddressBook aercCal aercInvite telGvoice
        checkWidows checkTitleOverflow
        arcKick
        mailHtmlToMd mailMdToHtml
      # zapp: flashes the ZSA keyboard from an Oryx layout URL. Host-only — the
      # keyboard is plugged in here, not into the headless `alarm` box. Nix
      # ships the binary only; the USB access rules are system-level on non-NixOS
      # and come from Arch's `zsa-udev` (extra).
        pkgs.ghostty pkgs.zapp
        # agenix CLI for editing ~/nix-secrets (`agenix -e x.age < value`).
        agenix.packages.${pkgs.stdenv.hostPlatform.system}.default
      ];

    # Install the AI CLIs idempotently on every build-switch, as mise stubs in
    # ~/.local/bin (mirrors the macOS installAITools). Same mechanism as
    # Omarchy's own install/user/mise.sh, so the two agree on any tool they
    # both name; this one additionally covers agy/qmd/readwise, which Omarchy
    # doesn't install. setup-ai-tools.sh lives in this flake, hence ${self}.
    activation.installAITools = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD env \
        PATH="$HOME/.local/bin:$HOME/.bun/bin:${pkgs.mise}/bin:${pkgs.curl}/bin:${pkgs.coreutils}/bin:/usr/bin:/bin" \
        AI_TOOLS_SKIP="${lib.concatStringsSep " " (userInfo.aiToolsSkip or [])}" \
        ${pkgs.bash}/bin/bash ${self}/scripts/setup-ai-tools.sh || true
    '';

    # Then link the dotfiles-tracked ~/.claude children (CLAUDE.md, settings.json,
    # hooks/, skills/, commands, …). `stow .` skips ~/.claude (it holds runtime
    # state — sessions/, plugins/cache/, credentials), so this bootstrap is what
    # deploys them; nothing ran it before, which is how the hooks/ link went
    # missing. Ordered AFTER installAITools so Claude Code is present first.
    # Idempotent and refuses to clobber real files. Script lives in dotfiles,
    # so reference it under $HOME/dotfiles (not ${self}).
    activation.setupClaudeSymlinks = lib.hm.dag.entryAfter [ "installAITools" ] ''
      $DRY_RUN_CMD env PATH="${pkgs.coreutils}/bin:/usr/bin:/bin" \
        ${pkgs.bash}/bin/bash "$HOME/dotfiles/scripts/setup-claude-symlinks.sh" || true
    '';

    # tel: -> Google Fi web calls (see the google-fi-calls desktop entry). mimeapps.list is
    # a plain file here, so this rewrites only this one association and leaves the
    # rest of the user's imperative choices alone. Idempotent.
    activation.telHandler = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD ${pkgs.xdg-utils}/bin/xdg-mime default google-fi-calls.desktop \
        x-scheme-handler/tel || true
    '';

    # superwhisper:// (website license activation) -> the superwhisper-url entry.
    activation.superwhisperHandler = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD ${pkgs.xdg-utils}/bin/xdg-mime default superwhisper-url.desktop \
        x-scheme-handler/superwhisper || true
    '';

    # Office documents -> LibreOffice. openai-codex-desktop (pacman, not nix)
    # ships /usr/share/applications/chatgpt.desktop declaring MimeType= for
    # xlsx/xls/xlsm/docx/pptx/csv/tsv, and with no explicit default set it won
    # the association order -- double-clicking a spreadsheet opened ChatGPT.
    # Re-run on every switch because a codex-desktop upgrade rewrites that
    # system .desktop; the user-level mimeapps.list entries these write always
    # outrank it. Same shape as telHandler above: mimeapps.list is a plain file
    # here, so only these associations are touched.
    activation.officeHandlers = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      for m in \
        application/vnd.openxmlformats-officedocument.spreadsheetml.sheet \
        application/vnd.ms-excel \
        application/vnd.ms-excel.sheet.macroEnabled.12 \
        text/csv \
        text/tab-separated-values; do
        $DRY_RUN_CMD ${pkgs.xdg-utils}/bin/xdg-mime default libreoffice-calc.desktop "$m" || true
      done
      $DRY_RUN_CMD ${pkgs.xdg-utils}/bin/xdg-mime default libreoffice-writer.desktop \
        application/vnd.openxmlformats-officedocument.wordprocessingml.document || true
      $DRY_RUN_CMD ${pkgs.xdg-utils}/bin/xdg-mime default libreoffice-impress.desktop \
        application/vnd.openxmlformats-officedocument.presentationml.presentation || true
    '';

    # Patched brscan5 model tables at a stable home path; /etc/opt/brother is
    # symlinked here by the one-time sudo step (see home.packages above). Stable
    # across brscan5 updates — the symlink target (home path) never changes.
    file.".local/state/brother/brscan5".source =
      "${brscan5Patched}/opt/brother/scanner/brscan5";

    # brscan-skey daemon + baked config at a stable home path; the binary
    # hard-codes /opt/brother/scanner/brscan-skey, symlinked here by the one-time
    # root step (see home.packages). Run by the brscan-skey user service below.
    file.".local/state/brother/brscan-skey".source =
      "${brscanSkey}/opt/brother/scanner/brscan-skey";

    # Scanner launcher entry, written to ~/.local/share/applications
    # (XDG_DATA_HOME) rather than via xdg.desktopEntries, so the Exec below can
    # name the wrapper script directly. TUI.float →
    # Hyprland floats the terminal (see files/.../system.conf). `scanner` is a
    # Papirus icon name.
    # HTML signatures, concatenated into the HTML body by the compose pipeline
    # in the email-handling skill. They have no upstream home: mml's `signature`
    # key is plain text with an RFC 3676 sig-dash, and the work signature is an
    # HTML <div> whose orange Web | SSRN | Bio anchors cannot survive that. So
    # they stay files, and the mml config below deliberately sets no `signature`
    # — otherwise every message would carry a plain-text one as well.
    # The work one was recovered verbatim from sent mail; do not paraphrase it.
    file.".local/share/himalaya/signatures/work.html".source =
      ./files/himalaya-signature-work.html;
    file.".local/share/himalaya/signatures/personal.html".source =
      ./files/himalaya-signature-personal.html;

    file.".local/share/applications/scanner.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=Scanner (DS-740D)
      Comment=Brother DS-740D document scanner
      Exec=xdg-terminal-exec --app-id=TUI.float -e ${brscanTui}/bin/brscan-tui
      Icon=scanner
      Terminal=false
      Categories=Utility;
      StartupNotify=true
    '';

    # Obsidian launcher override. MUST live here under ~/.local/share/applications
    # (XDG_DATA_HOME), NOT via xdg.desktopEntries: if the Arch obsidian package is
    # ever present it ships /usr/share/applications/obsidian.desktop, and on this
    # host /usr/share precedes the nix-profile share in XDG_DATA_DIRS — so a
    # profile entry loses. XDG_DATA_HOME wins over both.
    #
    # Exec is the nix-managed, nixGL-wrapped `obsidian` (flake overlay), NOT the
    # Arch `/usr/bin/obsidian`: the distro's electron39 blocks Obsidian's `app://`
    # PDF fetch with a CORS error, so in-app PDF preview renders blank. nixpkgs'
    # electron renders PDFs correctly. See the flake overlay comment for the full
    # diagnosis. (After switching, remove the pacman package: `sudo pacman -Rns
    # obsidian` — otherwise its /usr/bin/obsidian and /usr/share desktop entry
    # linger; harmless but stale.)
    #
    # --ozone-platform=wayland + --enable-wayland-ime keep NATIVE Wayland (the
    # nixpkgs wrapper only adds these when NIXOS_OZONE_WL is set, which this host
    # does not export), so GDK_SCALE=2 coords stay consistent with the hints
    # "obsidian" scale_factor=0.5 rule. --force-renderer-accessibility makes the
    # Electron renderer publish its web-content AT-SPI tree; without it `hints`
    # sees only the top-level frame (2 nodes) and can't hint anything (the
    # org.a11y toolkit-accessibility toggle alone is not enough for this Electron
    # build).
    file.".local/share/applications/obsidian.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=Obsidian
      Comment=Obsidian
      Exec=obsidian --ozone-platform=wayland --enable-wayland-ime --force-renderer-accessibility %U
      Icon=obsidian
      Terminal=false
      Categories=Office;
      MimeType=x-scheme-handler/obsidian;
      StartupWMClass=obsidian
    '';

    # Icon theme symlinks (Papirus installed via home-manager, needs symlinks)
    file.".local/share/icons/Papirus".source = "${pkgs.papirus-icon-theme}/share/icons/Papirus";
    file.".local/share/icons/Papirus-Dark".source = "${pkgs.papirus-icon-theme}/share/icons/Papirus-Dark";

    # Install desktop entry icons
    file.".local/share/applications/icons/OpenCode.svg".source = "${iconDir}/OpenCode.svg";
    file.".local/share/applications/icons/Docker.svg".source = "${iconDir}/Docker.svg";
    file.".local/share/applications/icons/Tailscale.svg".source = "${iconDir}/Tailscale.svg";
    file.".local/share/applications/icons/Tailscale Admin Console.png".source = "${iconDir}/Tailscale Admin Console.png";
    file.".local/share/applications/icons/YouTube Music.png".source = "${iconDir}/YouTube Music.png";
    file.".local/share/applications/icons/Readwise Reader.png".source = "${iconDir}/Readwise Reader.png";
    file.".local/share/applications/icons/Calculator.svg".source = "${iconDir}/Calculator.svg";
  };

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Enable fonts
  fonts.fontconfig.enable = true;

  # Enable home-manager
  programs.home-manager.enable = true;

  # No CDP_PORT on purpose. Both CLIs now discover their endpoint themselves —
  # the Electron desktop app's port first, then Chrome/Chromium — so pinning the
  # browser-wide :9222 globally is unnecessary here, and would be actively wrong
  # on a machine that has the desktop apps: an explicit CDP_PORT pins the
  # candidate list to one port, so the Electron probe never runs.
  #
  # Was: home.sessionVariables.CDP_PORT = "9222", whose own comment named the
  # bug — "morgen-cli defaults to 9253" — it was working around. Fixed properly
  # in morgen-cli v0.10.2.
  #
  # Per-invocation overrides remain: CDP_PORT pins one port and skips probing;
  # ELECTRON_CDP_PORT and CHROME_CDP_PORT move the candidates.

  # ydotool client -> ydotoold socket. The ydotoold user service (below) creates
  # the socket at %t/.ydotool_socket (= $XDG_RUNTIME_DIR); point the client at it
  # so `ydotool` works from any shell without a per-invocation --socket-path.
  # Enables the native Wayland "computer use" loop (grim = see, hyprctl + ydotool
  # = act) documented in the linux-computer-use skill.
  home.sessionVariables.YDOTOOL_SOCKET = "\${XDG_RUNTIME_DIR}/.ydotool_socket";

  # Shared Bun.WebView helper. The mail-preview wrapper exports this itself, but
  # unwrapped callers (~/.claude/skills/recipe-add/scripts/clip-recipe.ts, run as
  # a bare `bun <path>`) have no wrapper to inherit it from and die without it.
  home.sessionVariables.BUN_WEBVIEW_LIB = "${bunWebview}/lib/bun-webview";

  # hints (keyboard-driven GUI navigation). Config, accessibility toggle and the
  # hintsd daemon service mirror hosts/linux/alarm — see there for the rationale
  # behind the role/state allow-lists. hintsd needs the user in the `input` group
  # (host/OS config, not managed here).
  xdg.configFile."hints/config.json".text = builtins.toJSON {
    hints = {
      hint_height = 22;
      hint_font_size = 11;
      hint_font_face = "Sans";
      hint_upercase = true;
      hint_background_r = 1.0;
      hint_background_g = 0.86;
      hint_background_b = 0.24;
      hint_background_a = 0.95;
      hint_font_r = 0.18;
      hint_font_g = 0.13;
      hint_font_b = 0.02;
      hint_font_a = 1.0;
      hint_pressed_font_r = 0.72;
      hint_pressed_font_g = 0.6;
      hint_pressed_font_b = 0.25;
      hint_pressed_font_a = 1.0;
    };
    backends = {
      enable = [ "atspi" ];
      atspi.application_rules = {
        default = {
          # scale_factor converts AT-SPI element coords -> Hyprland LOGICAL
          # coords (hints adds them to `hyprctl activewindow` .at, which is
          # logical). The right factor depends on the coord space the toolkit
          # reports, which is set by the app's env, not hintsd's.
          #
          # On this host GDK_SCALE=2 is exported to every app (monitors.conf
          # `env = GDK_SCALE,2`), so GTK3/GTK4/Chromium apps report AT-SPI
          # extents already in LOGICAL pixels (measured: waybar/stremio report a
          # 1920-wide window on the 3840px 2x panel, matching hyprctl's logical
          # 1920). They therefore need scale_factor = 1. With the upstream/alarm
          # default of 0.5 these coords get halved, so every hint drifts toward
          # the top-left by half its in-window offset — the misalignment Edwin
          # saw. Hence default = 1 here.
          #
          # (alarm keeps default 0.5 because the apps hit there are Qt, which
          # reports PHYSICAL 2x extents needing the halving; its GTK apps carry
          # explicit scale_factor=1 overrides. Same code, different app/toolkit
          # mix. If a PHYSICAL-reporting Qt app ever needs hinting here, give it
          # a per-class `scale_factor = 0.5` override — the inverse of alarm.)
          scale_factor = 1;
          # Allow-list only genuinely-interactive roles (roles_match_type 2 =
          # Atspi.CollectionMatchType.ANY). Atspi.Role int values:
          #   43 push button   88 link          79 entry        7 check box
          #   44 radio button  11 combo box     62 toggle btn  35 menu item
          #    8 check menuitem 45 radio menuitem 37 page tab   32 list item
          #   51 slider        52 spin button
          roles_match_type = 2;
          roles = [ 43 88 79 7 44 11 62 35 8 45 37 32 51 52 ];
        };
        # These GTK apps report LOGICAL coords like everything else here, so
        # scale_factor=1 now just matches the default. Kept explicit for parity
        # with alarm (where they override alarm's 0.5 default).
        "doublecmd".scale_factor = 1;
        "org.gnome.Nautilus".scale_factor = 1;
        # Obsidian (Electron): unlike this host's GTK apps, Chromium WEB CONTENT
        # reports PHYSICAL 2x AT-SPI extents even with GDK_SCALE=2 (measured:
        # links at window-relative x up to ~2100 in a 1258-logical-wide window;
        # sizes/gaps exactly 2x). So it needs the halving that alarm's default
        # applies globally — the "PHYSICAL-reporting app" case the default-rule
        # comment above anticipated. Keyed on the Hyprland window class
        # ("obsidian"); roles inherit from default. Requires the app to publish
        # its a11y tree at all, which the obsidian desktop entry forces via
        # --force-renderer-accessibility (the org.a11y toggle alone is not
        # enough for this Electron build).
        #
        # States: the default gate (SENSITIVE 24 + SHOWING 25) tags ALL rendered
        # markdown — every in-content link and task line — so a normal note
        # produces dozens of hints. Add FOCUSABLE (11) so only genuinely tabbable
        # targets hint: real nav links, file-tree items, ribbon buttons, tab
        # headers, task checkboxes; non-focusable content spans / list bullets
        # drop out. Measured on a task-heavy note: 36 -> 15 hints. Same
        # SENSITIVE+SHOWING+FOCUSABLE / match-ALL pattern as Beeper and Stremio.
        "obsidian" = {
          scale_factor = 0.5;
          states = [ 24 25 11 ];
          states_match_type = 1;
        };
        # Beeper: hint only conversation threads (FOCUSABLE `section` role 85)
        # plus the composer (entry role 79); require FOCUSABLE (11) + SENSITIVE
        # (24) + SHOWING (25), states_match_type 1 = ALL. See alarm for details.
        "BeeperTexts" = {
          roles = [ 85 79 ];
          roles_match_type = 2;
          states = [ 24 25 11 ];
          states_match_type = 1;
        };
        # Stremio: web UI in a GTK4/WebKit shell. Its controls (back button,
        # nav, player controls, cards) are non-semantic focusable `section`
        # divs (role 85, empty accessible name), so the default allow-list
        # skips them — only its genre/cast links (88), search box (79) and one
        # real button (43) were hinted. Add 85 and gate on FOCUSABLE (11) +
        # SENSITIVE (24) + SHOWING (25), states_match_type 1 = ALL, so only the
        # tabbable controls tag, not every layout div. Same pattern as Beeper;
        # re-list 88/79/43 because roles replaces (not extends) the default.
        # scale_factor inherits 1 from default (measured logical coords). Keyed
        # on the Hyprland window class (hyprctl activewindow .class).
        "com.stremio.Stremio" = {
          roles = [ 85 88 79 43 ];
          roles_match_type = 2;
          states = [ 24 25 11 ];
          states_match_type = 1;
        };
      };
    };
  };

  # Global accessibility toggle. Chromium/Electron/Qt apps only publish their
  # AT-SPI accessibility tree when assistive tech is marked active on the a11y
  # bus (org.a11y.Status.IsEnabled). Without this, `hints` gets no real elements
  # for those apps and falls back to opencv edge-detection (misaligned dupes).
  dconf.settings = {
    "org/gnome/desktop/interface".toolkit-accessibility = true;
  };


  # Machine-specific Hyprland/audio config, managed here (not shared dotfiles)
  # because it's tied to THIS box's hardware — the DCN31 GPU + BenQ display and
  # the ALC623 audio codec — and would be wrong on the alarm host. force = true
  # overrides the Omarchy-seeded defaults. See each file for the rationale.
  #   - hypridle.conf: DEAD CONFIG since 2026-08-14. omarchy 4.0 (quattro) removed
  #     the hypridle package outright and replaced it with its own idle service
  #     (shell/plugins/services/idle). This file is still deployed but nothing
  #     reads it. The DCN31 dp_blank guard now lives in
  #     ~/dotfiles/.local/bin/omarchy-brightness-display-noblank, shadowed over
  #     /usr/share/omarchy/bin/omarchy-brightness-display (first in omarchy-shell's
  #     PATH) by install-omarchy-brightness-guard.sh. quattro's lock service calls
  #     `omarchy-brightness-display off` from an idleBlankTimer, which is the same
  #     dpms-disable that wedges the DP link. pacman restores the stock symlink on
  #     omarchy upgrade -- re-run the installer after `omarchy update`.
  #   - monitors.conf: DP-4 @ preferred(144), scale 2
  #   - 50-prefer-hdmi.conf: disable onboard analog out, prefer HDMI/DP audio
  xdg.configFile."hypr/hypridle.conf" = { source = ./files/hypridle.conf; force = true; };
  xdg.configFile."hypr/monitors.conf" = { source = ./files/monitors.conf; force = true; };
  xdg.configFile."wireplumber/wireplumber.conf.d/50-prefer-hdmi.conf" = {
    source = ./files/wireplumber-prefer-hdmi.conf;
    force = true;
  };

  # DJI Mic 3 TX (8C:58:23:B1:01:17) is an INPUT-ONLY device here. It advertises
  # no A2DP, so its only card profiles are HSP/HFP, and HFP's SCO link is
  # bidirectional by spec: BlueZ always creates an Audio/Sink beside the source.
  # Neither knob that would normally hide it works — bluez.lua (unlike alsa.lua)
  # ignores node.disabled, and the adapter re-derives media.class from the SPA
  # port direction, discarding any override. Destroying the node as it appears is
  # what is left, hence a Lua component rather than only a rule. The rule still
  # ships as a fallback: priority 0 keeps the sink last if the script ever fails
  # to load, and it carries the DJI-scoped bluez5.auto-connect = [ hfp_hf hsp_hs ]
  # (the global a2dp autoconnect rule lists roles this device does not have, which
  # is why it never reconnected on its own).
  #
  # ⚠️ dji-hide-sink.conf declares the script a `required` component. If
  # WirePlumber cannot resolve it at the XDG_DATA_HOME path below, it exits
  # 78/CONFIG, systemd hits the restart limit, and ALL audio on this box dies —
  # hit during setup by placing the script under ~/.config, which WirePlumber does
  # not search. `required` is deliberate: a silently skipped component would put
  # the sink back. Keep these two paths in sync, and check
  # `systemctl --user status wireplumber` first if audio ever vanishes.
  xdg.configFile."wireplumber/wireplumber.conf.d/dji-mic-input-only.conf" = {
    source = ./files/dji-mic-input-only.conf;
    force = true;
  };
  xdg.configFile."wireplumber/wireplumber.conf.d/dji-hide-sink.conf" = {
    source = ./files/dji-hide-sink.conf;
    force = true;
  };
  home.file.".local/share/wireplumber/scripts/dji-hide-sink.lua" = {
    source = ./files/dji-hide-sink.lua;
    force = true;
  };

  # AirPlay sinks for the KEF LSX II LT and the Sonos, so any app — cliamp,
  # mpv, a browser — can play to them as ordinary PipeWire sinks. Pair with
  # `kefctl source wifi`, which is the input the speaker receives AirPlay on.
  #
  # Arch keeps PipeWire's RAOP modules in the `pipewire-zeroconf` package, which
  # is not installed here and would need root. It doesn't have to be: nixpkgs'
  # pipewire module directory is a strict superset of /usr/lib/pipewire-0.3 — it
  # adds raop/roc/snapcast/zeroconf and drops nothing — so pointing the daemon's
  # module search at the nix build gains RAOP and loses no module Arch's own
  # pipewire.conf loads. Verified by diffing the two directories.
  #
  # ⚠️ VERSION-MATCHED ON PURPOSE. Modules are built against a specific
  # libpipewire, so pkgs.pipewire-raop comes from the nixpkgs-pipewire input,
  # pinned to the version Arch ships (1.6.8) rather than the main lock's 1.6.5.
  # Re-pin that input when `pacman -Q pipewire` moves. (1.6.5 modules were tested
  # in the 1.6.8 daemon and did load, so the skew is survivable — but matching
  # removes the question.) `flags = [ ifexists nofail ]` bounds the damage
  # anyway: without it a module that fails to load is FATAL and the daemon will
  # not start at all — i.e. no audio on this box, not merely no AirPlay. That
  # failure mode was hit and confirmed during setup. Fallback if this ever stops
  # being worth it: `pacman -S pipewire-zeroconf` and delete both files below.
  #
  # A store path can NOT be named directly in context.modules — PipeWire appends
  # ".so" to the module name and resolves it against the module dir, so an
  # absolute path is what produced that fatal-start failure. The search dir has
  # to move instead, hence the systemd drop-in.
  xdg.configFile."pipewire/pipewire.conf.d/60-raop.conf" = {
    force = true;
    text = ''
      context.modules = [
          { name = libpipewire-module-raop-discover
            args = {
                # The KEF will not hold a PCM session (raop-discover's default):
                # RTSP SETUP returns 500, the speaker drops the control
                # connection, and module-raop-sink calls
                # pw_impl_module_schedule_destroy on rtsp_disconnected, so the
                # sink deletes itself with nothing logged. Measured: PCM lasted
                # ~60s idle, ALAC lasted 41 minutes idle. ALAC is strictly
                # better here and the Sonos takes it too.
                #
                # NOT A FULL FIX. The KEF's sink still disappears ~30s after a
                # stream ENDS, and discover does not bring it back — it only
                # creates sinks on an mDNS add event, and the speaker never
                # stops advertising. Recovery is a pipewire restart. Tried and
                # rejected: static sinks (removes the discovery that keeps the
                # Sonos alive), raop.transport = tcp (died 4s after playback),
                # holding a silent keepalive stream (died mid-stream), and
                # disabling WirePlumber's idle-suspend hook (unrelated).
                # Only devices matched by a create-stream rule get a sink.
                # The KEF is deliberately absent: PipeWire only speaks AirPlay 1
                # and this speaker is an AirPlay 2 device that will not keep such
                # a session (see the owntone block below). The Sonos is happy on
                # AirPlay 1, so it stays here.
                stream.rules = [
                    {
                        matches = [ { raop.hostname = "~Sonos-.*" } ]
                        actions = {
                            create-stream = {
                                raop.audio.codec = "ALAC"
                            }
                        }
                    }
                ]
            }
            flags = [ ifexists nofail ] }
      ]
    '';
  };
  xdg.configFile."systemd/user/pipewire.service.d/10-raop-module-dir.conf" = {
    force = true;
    text = ''
      [Service]
      Environment=PIPEWIRE_MODULE_DIR=${pkgs.pipewire-raop}/lib/pipewire-0.3
    '';
  };

  # The KEF over AirPlay 2, via owntone.
  #
  # PipeWire's RAOP modules only speak AirPlay 1. The LSX II LT is an AirPlay 2
  # device and will not keep an AirPlay 1 session: RTSP SETUP is answered 500
  # (PCM) or simply dropped ~30s after a stream ENDS (ALAC), and since
  # module-raop-sink calls pw_impl_module_schedule_destroy on rtsp_disconnected
  # the sink then deletes itself with nothing logged. owntone speaks AirPlay 2
  # natively and holds the session.
  #
  # Audio reaches it through a FIFO: the `kef` null sink's monitor is piped into
  # owntone's library as a named pipe, which owntone streams (pipe_autostart).
  # The feeder never stops writing — silence included — so the stream never ends
  # and the session is never torn down. That is what removes the whole failure
  # mode rather than papering over it.
  #
  # ⚠️ REQUIRES A ufw RULE. ufw is root-owned system state and this is Arch, not
  # NixOS, so there is no networking.firewall option to declare it with — the
  # rule lives in files/ufw-rules.sh instead, which is version-controlled,
  # idempotent, and checkable without root:
  #
  #     hosts/linux/omarchy/files/ufw-rules.sh --check   # names what is missing
  #     sudo hosts/linux/omarchy/files/ufw-rules.sh      # apply
  #
  # The ufw-rules service below runs `--ensure` at login, which self-heals when
  # the YubiKey is in (sudo is passwordless only then) and logs a clear message
  # when it is not, rather than blocking on a password prompt it cannot answer.
  #
  # The speaker connects BACK to owntone's control/timing ports; without the
  # rule every SETUP times out and the device "fails to activate". Those two
  # ports are pinned below precisely so one narrow rule suffices — note that
  # AirPlay 1 ignores them and always picks random ports, so AirPlay 2 is the
  # only path that can work behind a firewall at all.
  xdg.configFile."owntone/owntone.conf" = {
    force = true;
    text = ''
      general {
        uid = "${user}"
        db_path = "${config.home.homeDirectory}/.local/state/owntone/songs3.db"
        cache_dir = "${config.home.homeDirectory}/.local/state/owntone"
        logfile = "${config.home.homeDirectory}/.local/state/owntone/owntone.log"
        loglevel = log
        websocket_port = 3688
      }
      library {
        name = "owntone on %h"
        port = 3689
        directories = { "${config.home.homeDirectory}/.local/share/owntone" }
        pipe_autostart = true
      }
      audio {
        nickname = "Local"
        type = "disabled"
      }
      airplay_shared {
        control_port = 6002
        timing_port = 6003
      }
      mpd {
        port = 0
      }
    '';
  };

  # The sink apps actually select. A null sink, because nothing local plays it —
  # its monitor is what gets shipped to the speaker.
  #
  # session.suspend-timeout-seconds = 0 is REQUIRED, not tidiness. WirePlumber
  # suspends an idle node after 5s; a suspended null sink stops producing on its
  # monitor, so the feeder starves, owntone logs "Source is not providing
  # sufficient data, temporarily suspending playback" and stops streaming — and
  # the speaker, no longer receiving audio, drops to standby on its own 30-minute
  # timer. Observed overnight: playback stalled at 07:36 and the KEF was in
  # standby by morning. Keeping the sink unsuspended keeps silence flowing, which
  # is the whole mechanism holding the AirPlay session open.
  xdg.configFile."pipewire/pipewire.conf.d/61-kef-null-sink.conf" = {
    force = true;
    text = ''
      context.objects = [
          { factory = adapter
            args = {
                factory.name = support.null-audio-sink
                node.name = "kef"
                node.description = "KEF LSX II LT"
                media.class = Audio/Sink
                audio.position = [ FL FR ]
                monitor.channel-volumes = true
                session.suspend-timeout-seconds = 0
            } }
      ]
    '';
  };

  # Autostart the CDP web apps on login (Hyprland sources this user autostart
  # slot; Omarchy's own defaults live in a separate file). Guarantees Morgen —
  # and thus the browser-wide :9222 endpoint morgen-cli attaches to — is up for
  # the 08:00 scheduled briefing even after a reboot.
  # launch-or-focus (not launch) won't duplicate the windows you keep open all day.
  xdg.configFile."hypr/autostart.conf" = {
    force = true;
    text = ''
      exec-once = omarchy-launch-or-focus-webapp morgen https://web.morgen.so
    '';
  };

  # Host-local ghostty override (included last by the shared ~/.config/ghostty/
  # config). The shared font-size 14 is tuned for macOS Retina and renders too
  # big on this 32" 4K @ scale-2 panel, so shrink it here only — macOS/alarm keep their own size.
  xdg.configFile."ghostty/local.conf".text = "font-size = 10\n";

  # Default terminal: Ghostty, not Omarchy's stock Alacritty. Everything that
  # opens a terminal here (SUPER+RETURN, SUPER ALT+RETURN, $TERMINAL, any app
  # spawning a terminal) goes through `xdg-terminal-exec`, which picks the first
  # valid entry in this list — so this one file is the whole switch.
  #
  # Ghostty comes from nix (home.packages above), nixGLIntel-wrapped in the Linux
  # overlay — unwrapped it dies with "Failed to create EGL display" on this
  # non-NixOS host. The overlay also repoints the desktop entry's Exec/TryExec at
  # the wrapper, which is what makes this list entry resolve to a working binary.
  # ~/.nix-profile/share is on the session XDG_DATA_DIRS, so the entry is found.
  #
  # No custom .desktop entry needed: Ghostty's com.mitchellh.ghostty.desktop has
  # no X-TerminalArg* keys, so xdg-terminal-exec honors omarchy's `--dir=` by
  # chdir'ing before exec instead of passing a flag (only alacritty/foot need the
  # custom entries Omarchy ships).
  #
  # force = true because `omarchy install terminal <x>` writes this file too;
  # nix owns it, so a rebuild restores Ghostty if that command ever rewrites it.
  xdg.configFile."xdg-terminals.list" = {
    force = true;
    text = ''
      # Terminal emulator preference order for xdg-terminal-exec
      # The first found and valid terminal will be used
      com.mitchellh.ghostty.desktop
      Alacritty.desktop
    '';
  };

  # ---------------------------------------------------------------------------
  # Mail: aerc (TUI) + himalaya (scriptable), two accounts each.
  #
  # READ is the LOCAL MAILDIR, not IMAP. mbsync (user timer, every 5 min) syncs
  # both accounts into ~/areas/mail/{work,personal}, written with
  # `SubFolders Verbatim` — plain nested maildirs, NOT Maildir++, so the scheme
  # is `maildir://` and never `maildirpp://`. aerc opens those directories
  # directly, so a folder switch costs no network round trip at all.
  #
  # SEND still goes through the mail-bridge sendmail(1) shim on both accounts —
  # a maildir cannot send. That is why `outgoing` below is unchanged.
  #
  # [Work] ehu@law.virginia.edu — the UVA tenant grants no IMAP/SMTP and gates
  # third-party OAuth consent behind an admin, so the send shim spends the Graph
  # access token the bridge gets from ortie.
  #
  # [Personal] eddyhu@gmail.com — the same shape, over the Gmail provider. NO
  # PASSWORD ANYWHERE ON THIS ACCOUNT: the send half spends ortie's brokered
  # `google` token, which carries gmail.modify — and gmail.modify is enough for
  # users.messages.send, so no scope widening and no re-consent was needed to
  # retire the app password.
  #
  # Neither account sets a copy-to / save-copy: Exchange files a MIME /sendmail
  # in Sent Items server-side and Gmail files its own Sent copy on
  # messages.send, so having the client append one would duplicate every
  # sent message.
  #
  # binds.conf is deliberately NOT declared here — it is owned by dotfiles
  # (~/dotfiles/.config/aerc/binds.conf) so it stays hand-editable.
  # THE SIDEBAR IS THE SPLIT INBOX, and nothing else.
  #
  # Every row is a slice of INBOX. No Archive/Sent/Drafts/Junk/Deleted, no
  # Bills/Work/Travel, no Unread/Today/Flagged/Attachments: the notmuch backend
  # takes an arbitrary query at `:cf`, so `:cf folder:"work/Sent Items"` or
  # `:cf tag:flagged` reaches any of them without either account carrying twenty
  # rows to scroll past every day.
  #
  # Personal has NO Archive row because it has no local Archive: Gmail archives
  # by removing the INBOX label, which files the message under All Mail, and
  # ~/.mbsyncrc excludes `[Gmail]/All Mail` from the pull -- mirroring it would
  # be a second copy of every message. So an archived personal message leaves
  # the local store entirely and is reachable only in Gmail. Work archives into
  # a real folder and gets a row.
  #
  # Drafts is a FOLDER row, not `tag:draft`: on Work that tag matches 108 where
  # the Drafts folder holds 4, because the maildir D flag lingers on messages
  # that were once drafts. It is here at all because `folders-exclude` hides the
  # maildir rows, so a postponed message would otherwise have no way back.
  #
  # Dropped as splits that rarely earn a row rather than as clutter: Invoice
  # (7), Pitch (4) and Marketing (10) on Work, and Forums, which matched exactly
  # one message. Add a line back if one starts being a reason to open the client.
  #
  # (Kept for the next reader: this was the sidebar of each account, as queries
  # rather than directories.)
  #
  # Order here is order on screen ONLY because both accounts set
  # `enable-folders-sort = false`; aerc sorts alphabetically by default. `folder:` is relative to the notmuch database
  # root (~/areas/mail), so the account name is the first path element.
  #
  # QUOTE THE WHOLE PATH, not the segment with the space in it:
  # `folder:"work/Sent Items"` matches 1009, `folder:work/"Sent Items"` matches
  # ZERO -- and notmuch reports no error either way, so a wrong spelling is an
  # empty row in the sidebar rather than a failure.
  #
  # Focused/Other and the Superhuman-ish labels ARE listed, and they are tags
  # rather than folders. The metadata never reaches the Maildir -- `rawMessage`
  # is a byte proxy -- but it does sit in mail-bridge's own UID map beside the
  # InternetMessageId, which is exactly notmuch's key. files/notmuch-tag-bridge.py
  # joins the two after every pull. No header injection, no second copy of any
  # message, and no change to what the bridge serves.
  #
  # Personal's split inbox is here too, and NOT via labels. Measured, because
  # the obvious readings are both wrong: `X-GM-LABELS` comes back EMPTY for a
  # message Gmail files under Promotions, and Gmail offers no category mailbox
  # over IMAP -- so neither isync nor any label fetch can see the tabs. They are
  # reachable as a SERVER-SIDE SEARCH: `X-GM-RAW category:updates` runs Gmail's
  # own query engine and returns the matching sequence numbers.
  #
  # That is six commands instead of 6,267. The REST API can also answer this,
  # but only one `messages.get` at a time, which exceeded the per-minute quota
  # the account shares with gws and the push receiver -- 403 on the first run.
  #
  # files/notmuch-tag-gmail.py does the searches. `Forums` matched exactly one
  # message and gets no row; starred and the user labels need nothing from it,
  # since Gmail sends starred as \Flagged and every user label as its own
  # folder.
  # Date bounds on the big views keep aerc's notmuch thread load fast (Sent was 16K msgs, ~3-6 s);
  # older mail is still reachable with :query.
  xdg.configFile."aerc/queries-work".text = ''
    Focused=folder:work/INBOX and tag:focused
    Other=folder:work/INBOX and tag:other and date:90d..
    Respond=folder:work/INBOX and tag:respond
    Waiting=folder:work/INBOX and tag:waiting
    Meeting=folder:work/INBOX and tag:meeting
    News=folder:work/INBOX and tag:news
    Drafts=folder:work/Drafts
    Sent=folder:"work/Sent Items"
    Archive=folder:work/Archive
  '';

  # Important's second clause shows mail Gmail has not categorised yet: only the 5-min timer runs the Gmail tagger.
  xdg.configFile."aerc/queries-personal".text = ''
    Important=folder:personal/INBOX and (tag:important or not (tag:primary or tag:updates or tag:promotions or tag:social or tag:forums or tag:important))
    Primary=folder:personal/INBOX and tag:primary
    Updates=folder:personal/INBOX and tag:updates and date:90d..
    Promotions=folder:personal/INBOX and tag:promotions and date:90d..
    Social=folder:personal/INBOX and tag:social
    Drafts=folder:"personal/[Gmail]/Drafts"
    Sent=folder:"personal/[Gmail]/Sent Mail" and date:1y..
  '';

  xdg.configFile."notmuch/default/config".text = ''
    [database]
    path=/home/eh/areas/mail
    hook_dir=/home/eh/.config/notmuch/default/hooks
    [user]
    name=Edwin Hu
    primary_email=ehu@law.virginia.edu
    other_email=eddyhu@gmail.com
    [new]
    tags=
    ignore=.uidvalidity;.mbsyncstate;.isyncuidmap.db
    [search]
    exclude_tags=deleted;spam
    [maildir]
    synchronize_flags=true
  '';
  # Drafts created through the Gmail API or Graph sync down with no Draft flag,
  # and aerc's notmuch backend only recalls a message tagged `draft` (else it
  # demands `:recall -f`, which leaves the original behind and sends twice).
  # post-new runs after every `notmuch new`, whichever pull triggered it.
  xdg.configFile."notmuch/default/hooks/post-new" = {
    executable = true;
    text = ''
      #!/bin/sh
      exec ${pkgs.notmuch}/bin/notmuch tag +draft -- \
        '(folder:"personal/[Gmail]/Drafts" or folder:"work/Drafts") and not tag:draft'
    '';
  };

  xdg.configFile."aerc/accounts.conf" =
  let
    # Maildir leaf names, exactly as mbsync writes them under
    # ~/areas/mail/{work,personal}. `folders` is an exact-match whitelist and
    # `default` an exact mailbox name, so a name that is not a real directory
    # filters the row out of the sidebar and opens onto nothing.
    #
    # The old IMAP vocabulary (Focused/Other/Respond/Waiting/... on Work,
    # Primary/Social/Promotions/... on Personal) was mail-bridge's own: those
    # were virtual folders it derived over INBOX's UID space. They do not exist
    # on disk, so none of them can appear here.
    #
    # `Conversation History` (Teams chat archive) is dropped for the same reason
    # it was under IMAP: it is never read.
    workFolderList = "INBOX,ToScreen,Drafts,Sent Items,Outbox,Archive,Junk Email,Deleted Items";
    # Nested maildirs are addressed by their path under the account root, which
    # is why the Gmail system folders keep their literal `[Gmail]/` prefix here:
    # mbsync ran with `SubFolders Verbatim`, so `[Gmail]` is a real directory
    # containing Drafts/Sent Mail/Spam/Trash.
    personalFolderList = "INBOX,Bills,Bills/Paid,Work,Work/Travel,Research Budget,[Gmail]/Drafts,[Gmail]/Sent Mail,[Gmail]/Spam,[Gmail]/Trash";
    # `:check-mail` (gm in binds.conf) runs the push receiver's own refresh for
    # the account: one mbsync channel plus `notmuch new`, a few seconds, where
    # mbsync-pull does both channels in 25-50 s. Two differences, both for a
    # human waiting on it: flock WAITS for a running timer pull instead of
    # returning 0 having synced nothing, and SASL_PATH comes from mbsync-pull
    # because aerc's environment has no XOAUTH2 plugin.
    checkMail = acct:
      "${pkgs.coreutils}/bin/env "
      + lib.escapeShellArgs config.systemd.user.services.mbsync-pull.Service.Environment + " "
      + lib.replaceStrings [ "flock -n -E 0 " ] [ "flock -w 60 " ] mbsyncPushRefresh.${acct};
    # Shared by each account's pimdir and notmuch sections.
    personalFrom = "Edwin Hu <eddyhu@gmail.com>";
    personalOutgoing = "${lib.getExe pkgs.mail-bridge} sendmail --provider gmail --account eddyhu@gmail.com";
    workFrom = "Edwin Hu <ehu@law.virginia.edu>";
    workOutgoing = "${lib.getExe pkgs.mail-bridge} sendmail --account ehu@law.virginia.edu";
    pimdirCheckMail = "/usr/bin/systemctl --user start neverest-mail-sync.service";
    # aerc has no per-account hide key, so the mbsync/notmuch fallback tabs are
    # left out of accounts.conf unless this is true. mbsync and notmuch keep
    # running either way.
    showNotmuch = false;
  in {
    force = true;
    text = ''
      # Tab order is file order (aerc has no ordering key): Personal, Work, then
      # the two notmuch fallbacks when showNotmuch is set.
      #
      # [Personal] and [Work] read the neverest mail store over IMAP, served by
      # mail-bridge-pimdir-{personal,work} on 1147/1146 with the views of the old
      # IMAP vocabulary (Important/Primary/..., Focused/Other/...). Seen, flagged,
      # move and expunge (as a move to Trash; in Drafts, a draft delete) are
      # queued in the store and pushed by neverest-mail-sync every 10 min;
      # check-mail-cmd runs it now. Postpone APPENDs into Drafts as a queued
      # draft, shown at once.
      # [Personal-notmuch] and [Work-notmuch] are the mbsync/notmuch setup they
      # replace, kept side by side as a fallback.
      [Personal]
      source            = imap+insecure://mail:x@127.0.0.1:1147
      from              = ${personalFrom}
      outgoing          = ${personalOutgoing}
      # Gmail and Graph file the sent copy themselves; pimdir takes APPEND only
      # into Drafts.
      copy-to           =
      postpone          = Drafts
      default           = Important
      # The sidebar of [Personal-notmuch], in its order. The store's raw
      # collections (DRAFT, SPAM, TRASH, labels) stay reachable by :cf.
      folders           = Important,Primary,Updates,Promotions,Social,Drafts,Sent,Archive
      folders-sort      = Important,Primary,Updates,Promotions,Social,Drafts,Sent,Archive
      check-mail        = 5m
      # Off: aerc serves a cached header as \Seen until a debounced FLAGS fetch
      # corrects it (worker/imap/cache.go), and a session where that fetch was
      # lost showed all of Work as read. Headers come from local disk anyway.
      cache-headers     = false
      check-mail-cmd    = ${pimdirCheckMail}
      check-mail-timeout = 90s

      [Work]
      source            = imap+insecure://mail:x@127.0.0.1:1146
      from              = ${workFrom}
      outgoing          = ${workOutgoing}
      # See [Personal].
      copy-to           =
      postpone          = Drafts
      default           = Focused
      # The sidebar of [Work-notmuch], in its order, plus the pimdir-only
      # Invoice/Marketing/Pitch views after News.
      folders           = Focused,Other,Respond,Waiting,Meeting,News,Invoice,Marketing,Pitch,Drafts,Sent,Archive
      folders-sort      = Focused,Other,Respond,Waiting,Meeting,News,Invoice,Marketing,Pitch,Drafts,Sent,Archive
      check-mail        = 5m
      cache-headers     = false
      check-mail-cmd    = ${pimdirCheckMail}
      check-mail-timeout = 90s
    '' + lib.optionalString showNotmuch ''

      [Personal-notmuch]
      from              = ${personalFrom}
      # Local maildir filled by the mbsync user timer (every 5 min). Plain
      # `maildir://`, not `maildirpp://`: mbsync wrote these with
      # `SubFolders Verbatim`, so the layout is nested directories rather than
      # Maildir++ dot-names. The path is the directory CONTAINING the maildirs,
      # not one maildir.
      # NOTMUCH, not maildir: the sidebar is a list of QUERIES, so a view can
      # exist without a directory existing. That is the whole point -- the old
      # Primary/Promotions/Updates vocabulary cannot come back as folders
      # (Gmail ships categories as X-GM-LABELS, which isync cannot fetch) but
      # it CAN come back as queries the moment something writes them as tags.
      #
      # BARE `notmuch://`, with no database path: aerc deprecated explicit
      # paths in the source URL and discovers the database from NOTMUCH_CONFIG
      # / NOTMUCH_DATABASE / NOTMUCH_PROFILE or XDG -- which is
      # xdg.configFile "notmuch/default/config" below. Naming the path here only
      # raises a warning dialog at startup. Same story for `maildir-store`,
      # replaced by `enable-maildir` (default true): the maildir root now comes
      # from the notmuch database too.
      source            = notmuch://
      query-map         = /home/eh/.config/aerc/queries-personal
      # HIDE the maildir rows, do not DISABLE maildir. `enable-maildir`
      # defaults to true and lists every directory under the notmuch root on
      # top of the query map -- and since both accounts share one database
      # rooted at ~/areas/mail, each tab drew the OTHER account's folders too.
      # But turning it off also takes `:delete`, `:archive` and the postpone
      # target with it (aerc-notmuch(5)), so the switch is too blunt.
      # `folders-exclude` hides the rows and keeps the commands. The `~` prefix
      # makes it a REGULAR EXPRESSION, and it is matched against EVERY sidebar
      # entry -- including the query-map rows, which under notmuch are what the
      # sidebar is made of. `~.` therefore excluded Focused and Important along
      # with the directories and left both accounts reading "connected, no
      # messages". Anchor it to the maildir paths instead: every real directory
      # under the notmuch root begins with the account name.
      folders-exclude   = ~^(work|personal)/
      # `enable-folders-sort` defaults to TRUE, which sorts the sidebar
      # ALPHABETICALLY and buries the split under Archive/Drafts. Off, so the
      # order of the query map is the order on screen -- splits first, then the
      # places mail goes.
      enable-folders-sort = false
      # SENDING still goes through the mail-bridge sendmail shim -- a maildir
      # cannot send. The composed bytes are base64url'd into
      # users.messages.send under ortie's brokered Google token. NO APP
      # PASSWORD, and no outgoing-cred-cmd -- gmail-rest defaults its broker to
      # `ortie -a google token show`.
      #
      # Gmail REWRITES the Message-ID on this path (it replaces any whose domain
      # the account does not own). Harmless -- Gmail files the Sent copy itself
      # and threads on its own id -- but it is why the send probe reports that
      # header rather than asserting it.
      outgoing          = ${personalOutgoing}
      # `default` must name a row in the QUERY MAP. There is no INBOX row any
      # more -- the category rows are slices of it -- and aerc opens onto
      # nothing if this names a view that does not exist.
      default           = Important
      # `:recall` refuses outright unless the selected message is in the
      # POSTPONE directory, so this has to be the real on-disk drafts maildir.
      postpone          = [Gmail]/Drafts
      # Manual only: push and the 5-min timer do the rest, so no `check-mail`
      # interval. Timeout covers a 60 s lock wait plus the pull itself.
      check-mail-cmd = ${checkMail "personal"}
      check-mail-timeout = 90s

      [Work-notmuch]
      from          = ${workFrom}
      # Same story as Personal-notmuch: read from the local maildir, send through the
      # bridge. The shim spends the Graph token ortie brokers; the UVA tenant
      # grants no SMTP.
      source        = notmuch://
      query-map     = /home/eh/.config/aerc/queries-work
      # See [Personal-notmuch]: hides the directory rows without disabling the maildir
      # commands.
      folders-exclude = ~^(work|personal)/
      # See [Personal-notmuch]: without this the sidebar is alphabetical.
      enable-folders-sort = false
      outgoing      = ${workOutgoing}
      # See [Personal-notmuch]: names a query-map row, not a folder.
      default       = Focused
      # Manual only: push and the 5-min timer do the rest, so no `check-mail`
      # interval. Timeout covers a 60 s lock wait plus the pull itself.
      check-mail-cmd = ${checkMail "work"}
      check-mail-timeout = 90s

    '';
  };

  # aerc styleset, Catppuccin Mocha. aerc ships a `catppuccin` styleset but it is
  # the *Frappé* flavour (#303446 base), and this machine runs Mocha — side by
  # side the shipped one reads as a washed-out grey against the terminal. Every
  # hex below is copied from ~/.config/omarchy/current/theme/ghostty.conf (the
  # same values appear in that directory's colors.toml), so aerc tracks whatever
  # `omarchy-theme-set` last selected only insofar as it stays Mocha — a theme
  # switch does NOT repaint aerc. That is the deliberate trade: aerc reads a
  # styleset from a fixed path with no include mechanism, so following the live
  # theme would need a generated file and an activation hook. Pinning is honest.
  #
  # Mocha names, for anyone editing: base #1e1e2e, surface1 #45475a, surface2
  # #585b70, subtext0 #a6adc8, subtext1 #bac2de, text #cdd6f4, blue #89b4fa,
  # red #f38ba8, green #a6e3a1, yellow #f9e2af, pink #f5c2e7, teal #94e2d5.
  #
  # The two leading lines matter: aerc pre-seeds every styleset with defaults
  # that hardcode palette indices 12/15 (border, title, selected, pill). Without
  # the reset those bleed through as terminal-blue blocks under the hex colors.
  xdg.configFile."aerc/stylesets/catppuccin-mocha" = {
    force=true;
    text=''
      *.default = true
      *.normal  = true

      default.fg=#cdd6f4

      error.fg=#f38ba8
      warning.fg=#f9e2af
      success.fg=#a6e3a1

      # Borders are drawn as real box-drawing chars (see border-char-* in
      # aerc.conf), so unlike most stylesets the fg is what's visible here.
      border.fg=#45475a
      title.fg=#1e1e2e
      title.bg=#89b4fa
      title.bold=true
      header.fg=#89b4fa
      header.bold=true

      tab.fg=#585b70
      tab.selected.fg=#89b4fa
      tab.selected.bold=true

      # msglist styles are layered (aerc-stylesets(7) "LAYERED STYLES"): later
      # entries win, and an unset fg/bg falls through to the layer below. So the
      # read/unread contrast is the base and the flag colors ride on top of it.
      msglist_default.fg=#cdd6f4
      msglist_read.fg=#a6adc8
      msglist_unread.fg=#cdd6f4
      msglist_unread.bold=true
      msglist_answered.fg=#94e2d5
      msglist_forwarded.fg=#94e2d5
      msglist_flagged.fg=#f9e2af
      msglist_flagged.bold=true
      msglist_deleted.fg=#585b70
      msglist_deleted.dim=true
      msglist_result.fg=#a6e3a1
      msglist_result.bold=true
      msglist_thread_folded.fg=#89b4fa
      msglist_thread_context.fg=#585b70
      msglist_thread_orphan.fg=#f38ba8
      msglist_gutter.fg=#45475a
      msglist_pill.fg=#1e1e2e
      msglist_pill.bg=#89b4fa

      # Marked messages are the one thing that must survive every other layer,
      # so they get a filled background rather than a foreground color.
      msglist_marked.fg=#1e1e2e
      msglist_marked.bg=#f5c2e7

      # The cursor row: surface1 fill, not the terminal's selection color
      # (#f5e0dc rosewater), which is far too loud for a row that moves on every
      # keypress. bg only — the per-flag fg colors above stay legible on it.
      msglist_*.selected.bg=#45475a
      msglist_*.selected.bold=true

      dirlist_default.fg=#a6adc8
      dirlist_unread.fg=#cdd6f4
      dirlist_unread.bold=true
      dirlist_recent.fg=#89b4fa
      dirlist_recent.bold=true
      dirlist_*.selected.bg=#45475a
      dirlist_*.selected.bold=true

      statusline_default.fg=#bac2de
      statusline_default.bg=#45475a
      statusline_default.dim=false
      statusline_error.fg=#f38ba8
      statusline_error.bold=true
      statusline_success.fg=#a6e3a1
      statusline_success.bold=true

      completion_default.fg=#cdd6f4
      completion_*.bg=#45475a
      completion_default.selected.bg=#585b70
      completion_description.fg=#a6adc8
      completion_description.dim=true
      completion_pill.bg=#89b4fa
      completion_gutter.bg=#585b70

      part_filename.fg=#cdd6f4
      part_mimetype.fg=#a6adc8
      part_switcher.selected.bg=#45475a
      part_*.selected.bg=#45475a

      selector_focused.fg=#1e1e2e
      selector_focused.bg=#89b4fa
      selector_focused.bold=true
      selector_chooser.bold=true

      spinner.fg=#89b4fa
      stack.fg=#cdd6f4

      # [viewer] styles the built-in colorize filter, which is what renders
      # text/plain here. It does NOT touch chawan's HTML output — chawan emits
      # its own escapes and aerc passes them through untouched.
      [viewer]
      url.fg=#89b4fa
      url.underline=true
      header.fg=#89b4fa
      header.bold=true
      signature.fg=#585b70
      signature.dim=true
      diff_meta.fg=#cdd6f4
      diff_meta.bold=true
      diff_chunk.fg=#f5c2e7
      diff_chunk_func.fg=#f5c2e7
      diff_chunk_func.dim=true
      diff_add.fg=#a6e3a1
      diff_del.fg=#f38ba8
      quote_1.fg=#94e2d5
      quote_2.fg=#89b4fa
      quote_3.fg=#f5c2e7
      quote_3.dim=true
      quote_4.fg=#585b70
      quote_x.fg=#585b70
      quote_x.dim=true
    '';
  };

  # unsafe-accounts-conf is REQUIRED, not a preference: a nix-managed
  # accounts.conf is a world-readable /nix/store symlink, and aerc refuses to
  # start on anything looser than 0600 without it. home-manager's own
  # programs.aerc module asserts exactly this. It costs nothing here — the file
  # holds cred *commands*, never a credential.
  #
  # HTML bodies render as a network-isolated chawan dump, text only. Images in
  # an HTML body cannot be shown by ANY filter -- see the text/html line below
  # for the measurement that settles it. `o` hands the part to Chromium, which
  # is where an HTML mail's images are meant to be looked at; that deliberately
  # leaves the isolation the dump provides, so remote images and fonts load and
  # the sender learns you opened it.
  #
  # Do NOT register an `image/*` filter. aerc renders image PARTS itself as real
  # terminal graphics (measured: a 32x32 image/png fixture produces a kitty
  # transmit + place, apc_chunks=2; inline multipart/related gives 4 with the
  # deletes on close). Adding `image/*=cat` suppresses that renderer completely
  # -- measured, apc_chunks=0. The absence of the entry IS the feature.
  #
  # Two host preconditions, both verified on this machine: the terminal must
  # answer aerc's kitty capability query (a herdr pane answers ESC_Gi=1;OK) and
  # must report NONZERO pixel winsize (a herdr pane reports 2880x1944 for
  # 180x54). With zero pixels Vaxis silently falls back to half-blocks, so a
  # bare pty is not a valid place to test this. `show-images` is not an aerc
  # 0.21 viewer option.
  xdg.configFile."aerc/aerc.conf" = {
    force = true;
    text = ''
      [general]
      unsafe-accounts-conf = true

      # Prefer HTML so the Kitty screenshot renderer applies even when a plain
      # alternative exists. The filter is interactive, so `q` returns to aerc.
      # Reverse this order to make the network-isolated plain part the default.
      [viewer]
      alternatives = text/html,text/plain

      # `sort` is LIVE as of mail-bridge 0.5.0, which advertises the IMAP SORT
      # extension both accounts run through. It was a no-op before that: aerc
      # needs SORT and does not sort client-side as a fallback -- it warns
      # "SORT is not supported but requested: list messages by UID" and issues a
      # plain UID SEARCH (worker/imap/open.go), leaving the list in UID order.
      #
      # `-r arrival`, not `-r date`. The two are different keys and the bridge
      # keeps both, but they are not the same price:
      #
      #   arrival = the archive's own internal/received date, a stored column.
      #             SORT REVERSE ARRIVAL over Gmail Primary: 33 ms.
      #   date    = the `Date:` header, which is protocol-correct and is what
      #             RFC 5256 says to sort on -- but reaching it means hydrating
      #             raw MIME per message. Over the 37,490-row account-complete
      #             Primary mailbox that is ~15.1 s, on every mailbox open.
      #
      # So this is a deliberate trade, not a correctness fix: DATE remains the
      # right key in principle and stays cheap on small mailboxes, but it does
      # not survive account-complete ones. Sender-set `Date:` headers and
      # receipt order disagree rarely enough that arrival is the better default
      # here. Do not put `date` back without re-measuring at this row count.
      [ui]
      sort = -r arrival
      styleset-name = catppuccin-mocha

      # Click and wheel-scroll in the ui. aerc then owns mouse events, so
      # terminal text selection needs the shift modifier.
      mouse-enabled = true

      # Fixed 22 for the sender rather than the default 20%: at this terminal
      # width 20% is ~26 columns, which is more than any real display name needs
      # and steals it from the subject, the only column whose content is
      # unbounded. subject takes the remaining space (* is the default width),
      # date is `=` (fit), so the date column is exactly as wide as the longest
      # format below and never pads.
      index-columns = flags>4,name<22,subject,date>=

      # Nerd Font flag icons. All of these are covered by Maple Mono NF (the
      # ghostty font-family) — checked with fc-match against a charset filter,
      # which falls through to another font for anything the NF patch lacks.
      # Deliberately confined to the BMP private-use block (U+E000..U+F8FF, the
      # Font Awesome 4 set) plus plain geometric shapes: the Material Design
      # icons at U+F0000+ are drawn double-width and would break the 4-column
      # flags field, since aerc measures them as one cell.
      #
      # read/unread stays geometric (● ○) rather than an envelope, because it is
      # the flag the eye scans down the whole column for and a filled disc reads
      # faster at 14px than any pictogram.
      icon-new        = ●
      icon-old        = ○
      icon-replied    = 
      icon-forwarded  = 
      icon-flagged    = 
      icon-attachment = 
      icon-draft      = 
      icon-marked     = ◆
      icon-deleted    = ✕

      # Folder icons, matched on name because the two accounts disagree about
      # everything: Exchange says "Deleted Items"/"Junk Email"/"Sent Items",
      # Gmail says "[Gmail]/Trash"/"[Gmail]/Spam"/"[Gmail]/Sent Mail". Focused
      # and Other (mail-bridge's virtual views over INBOX) share the inbox icon —
      # the name beside it is what distinguishes them.
      #
      # compactDir abbreviates parent components to their initial, so Gmail's
      # "[Superhuman]/AI/AutoArchived" fits the 22-column sidebar instead of
      # being truncated to "[Superhuman]/AI/A".
      dirlist-left = {{switch .Folder (case `^(INBOX|Focused|Other)$` "") (case `Drafts$` "") (case `Sent( Items| Mail)?$` "") (case `(Deleted Items|Trash)$` "") (case `(Junk|Spam)` "") (case `(Archive|All Mail)$` "") (case `(Important|Starred)$` "") (default "")}} {{compactDir .Folder}}

      # Real box-drawing borders. aerc's default border char is a space, so the
      # sidebar and the message view are separated by a blank column and the
      # styleset's border color has nothing to draw on.
      border-char-vertical = "│"
      border-char-horizontal = "─"

      # Date formats. The stock this-week format is "Jan 02", which is identical
      # to this-year and so tells you nothing extra about the last seven days —
      # the useful fact there is the weekday and the time. Older mail gets ISO
      # rather than "2006 Jan 02" because it sorts and scans as a fixed shape.
      timestamp-format     = 2006-01-02
      this-day-time-format = 15:04
      this-week-time-format = Mon 15:04
      this-year-time-format = Jan 02

      # Keep three rows of context below the cursor instead of letting it ride
      # the bottom edge of the list.
      msglist-scroll-offset = 3

      # Threading ON, client-side on both accounts. Neither backend advertises
      # the IMAP THREAD extension (mail-bridge: IMAP4rev1 LITERAL+ IDLE NAMESPACE
      # UNSELECT MOVE ID AUTH=PLAIN; Gmail answers `BAD Unknown command: UID
      # THREAD` even POST-auth, so this is not a pre-auth artifact), and aerc
      # builds threads itself when the server can't — lib/msgstore.go:138, no
      # key needed to force it.
      #
      # An earlier version of this comment claimed threading "would fall back to
      # client-side threading over a full header fetch" and left it off for that
      # reason. That was WRONG, and the mistake is worth recording: aerc fetches
      # BODY.PEEK[HEADER] for every visible msglist row whether threading is on
      # or off. worker/imap/fetch.go builds the fetch item list unconditionally
      # — there is no threading branch in it. So the header fetch is the price
      # of the message list, not of threading; threading adds only an in-memory
      # JWZ pass, measured at 0.23ms over 991 uids on Work and 6-8ms over 5474
      # on Personal, debounced by client-threads-delay (50ms). cache-headers is
      # off (see accounts.conf): the headers come from local disk over loopback.
      #
      # The real trade is that threads assemble PROGRESSIVELY: a message whose
      # header hasn't been fetched yet shows as its own row until it merges, so
      # the list re-orders slightly while scrolling. Mild here — 793 of 850
      # conversations in the Work inbox window are single messages. On Personal
      # aerc's Gmail middleware (worker/middleware/gmailworker.go) widens every
      # header fetch to the whole X-GM-THRID thread, so siblings arrive together.
      #
      # threading-by-subject stays off: subject-only grouping merges unrelated
      # "Re: Faculty lunch" threads. If the progressive reordering ever grates,
      # the real fix is server-side — mail-bridge already stores Outlook's
      # ConversationId for every row (backend.ts:16 -> uidmap.ts:106, 991/991
      # populated), so THREAD=REFERENCES is <100 lines in commands.ts with no
      # new I/O, and would match Outlook Web's own threading exactly.
      threading-enabled = true

      # Address completion on <C-o> in To/Cc/Bcc, in compose AND in forward.
      # aerc ships no address book, so without this key the completion popup is
      # empty everywhere. The backing cache is frecency over sent recipients and
      # inbox senders on both accounts; the command only ever READS the cache, so
      # it returns instantly and refreshes in the background when stale.
      #
      # Only works while edit-headers stays false (aerc's default): with headers
      # edited in the text editor, aerc documents address-book-cmd as unsupported
      # and hands completion to the editor.
      [compose]
      # Never address yourself on a reply-all. aerc defaults this to true, so
      # every reply-all put ehu@law.virginia.edu back in To/Cc alongside the
      # real recipients.
      #
      # Only the CURRENT account's address is stripped -- aerc has no notion of
      # the other account here, so replying as Work on a thread that copies
      # eddyhu@gmail.com still leaves the personal address in Cc, and vice
      # versa. `aliases` would teach it both, but aliases also feed the From:
      # picker, and offering a gmail From on the o365 account is a worse
      # failure than one stray Cc.
      reply-to-self = false
      address-book-cmd = ${aercAddressBook}/bin/aerc-addressbook %s

      # Bodies are written in Markdown and never hard-wrapped: nvim's
      # after/ftplugin/mail.lua sets textwidth 0 and soft-wraps to the window,
      # so one paragraph stays one line all the way out.
      #
      # The converted part is added by :multipart, which the `y` bind in
      # binds.conf runs immediately before :send. The text/plain part keeps the
      # Markdown source verbatim, so :postpone stores Markdown and :recall
      # reopens Markdown — aerc's recall picks the text/plain part
      # (lib.FindPlaintext), so the HTML alternative is never what lands in the
      # editor.
      [multipart-converters]
      text/html=mail-md2html

      [filters]
      text/plain=${aercStripExternalBanner} | colorize
      text/calendar=calendar
      message/delivery-status=colorize
      message/rfc822=colorize
      # getExe, not a bare ${mailPreview}: this one is a writeShellApplication,
      # so its store path is a DIRECTORY holding bin/mail-preview — unlike the
      # writeShellScript filters around it, whose path IS the executable.
      # Interpolating it like its neighbours gets "Is a directory" at runtime.
      #
      # --text, and NO `!`: --html is the Chromium/chafa pixel render, which
      # emits ~2.8MB of kitty APC for a two-line message. aerc's embedded
      # terminal parses that payload and then discards it, so the cost buys
      # nothing and the pane appears to hang. --text is the chawan dump: fast,
      # `unshare --net` so no beacons fire, and what the message view can
      # actually display.
      #
      # Images in an HTML body DO render, via sixel -- see aercHtmlSixel above
      # for why, and for the measurement that overturned the earlier "no filter
      # can change that" conclusion recorded here. Kitty graphics from a filter
      # are still dropped; only the sixel path survives aerc's terminal.
      #
      # Real image/* PARTS are a different code path again and render inline --
      # see the [filters] note above about not registering an image/* filter.
      # SIXEL, not kitty: aerc's terminal drops kitty graphics from a filter
      # and displays sixel, which is why terminal-browser can never paint in
      # aerc's own pane and this can. Renders the mail to a PNG, scales it to
      # the pane, emits sixel, then the w3m text underneath.
      # chawan renders the mail's own CSS. `!` runs it in a terminal, which
      # it needs -- and which is NOT what garbled the view: an interactive
      # renderer repainting is. The PICTURE is on `o`
      # (:exec-tty aerc-mail-tty), where aerc suspends and terminal-browser
      # paints straight to aerc's own terminal.
      text/html=${aercHtmlChawan} | ${aercStripExternalBanner}
      application/pdf=!${aercPdfPreview}
      .headers=colorize

      # `o` on a part already reached hylo, via xdg-open and the desktop mime
      # database (xdg-mime query default application/pdf => hylo.desktop).
      # Stating it here changes nothing today but makes it independent of
      # ~/.config/mimeapps.list. aerc extracts the part to a temp file and
      # appends the path.
      [openers]
      application/pdf=hylo

      # No [hooks] block: aerc's new-mail hook only fired while aerc was
      # running AND sitting in that folder. The carillon user service
      # replaces it — see the git history for the retired aercMailNotify script.
    '';
  };

  # Mechanical gate on the RENDERED aerc configs, not on the literal above:
  # every `sort =` key that survives into either file must be `arrival`. `date`
  # costs ~15.1 s per mailbox open at Gmail Primary's 37,490 rows (vs 33 ms) --
  # see the [ui] note. This reads config.xdg.configFile, so a per-account
  # `sort` added to accounts.conf is caught too, and it fails at eval: no
  # build, no switch, no activation.
  assertions =
    let
      badSort =
        name:
        let
          lines = map lib.trim (lib.splitString "\n" (config.xdg.configFile.${name}.text or ""));
          # `sort = ...` only -- `folders-sort = ...` is a different key and
          # fails hasPrefix, and `#`-comments fail it too.
          assigns = lib.filter (l: lib.hasPrefix "sort" l && lib.hasInfix "=" l) lines;
        in
        lib.filter (l: !(lib.hasInfix "arrival" l)) assigns;
      offenders = lib.concatMap badSort [
        "aerc/aerc.conf"
        "aerc/accounts.conf"
      ];
    in
    [
      {
        assertion = offenders == [ ];
        message =
          "aerc: sort key must be arrival, found: "
          + lib.concatStringsSep "; " offenders
          + ". DATE sorting hydrates raw MIME per message (~15.1s over 37,490 "
          + "Gmail Primary rows); arrival is the stored archive date (33ms).";
      }
      # The aerc this host installs must be the backported one. Stock nixpkgs
      # aerc 0.21.0 omits UIDVALIDITY from the CheckMail STATUS, so the zeroed
      # status replaces w.selected and every header cache entry is keyed
      # `header.<mailbox>.0.<uid>` from the first mail check onward. The
      # package-level gates (postPatch grep + fake-server go test) only fire if
      # the override is in the package set at all; this catches its removal at
      # eval, before any build. See modules/linux/aerc-uidvalidity.nix.
      {
        assertion = (pkgs.aerc.uidValidityBackport or false)
          || lib.versionAtLeast pkgs.aerc.version "0.22.0";
        message =
          "aerc ${pkgs.aerc.version} lacks the CheckMail UIDVALIDITY backport "
          + "(passthru.uidValidityBackport unset). The Linux overlay in "
          + "flake.nix must map `aerc` through "
          + "modules/linux/aerc-uidvalidity.nix; without it the IMAP header "
          + "cache is keyed header.<mailbox>.0.<uid> and never invalidates.";
      }
    ]
    # The inbound-only stance: an account listed here would run the inbound
    # half only, so a `cycle` could not drain the outbox against provider-read
    # flags that are not canonical.
    #
    # DEAD as of the archive's retirement (2026-09-09). The list is empty and
    # every clause is scoped to `mode = "archive"`, which no account is in: the
    # archive wrote ~609 MB per no-op cycle into a 48 GB SQLite file, ~1.6M
    # extents on CoW btrfs, and froze the desktop. The local store is a Maildir
    # filled by mbsync now. Kept, not deleted, because the stance is the thing
    # to restate if an account ever goes back on the archive — there is nothing
    # for it to assert until then.
    ++ (
      let
        inboundOnlyAccounts = [ ];
        execOf =
          acct:
          let
            svc = config.systemd.user.services."mail-bridge-archive-cycle-${acct}";
            raw = svc.Service.ExecStart or "";
          in
          if lib.isList raw then lib.concatStringsSep " " raw else raw;
        perAccount = acct:
          let exec = execOf acct; in
          lib.optionals (config.services.mail-bridge.accounts.${acct}.mode == "archive") [
            {
              assertion =
                lib.hasInfix "archive account sync " exec
                && !(lib.hasInfix "archive account cycle " exec)
                && !(lib.hasInfix "drain" exec);
              message =
                "mail-bridge-archive-cycle-${acct}: expected the inbound-only "
                + "`archive account sync` namespace and no drain while the "
                + "provider-read flags are not canonical; `cycle` would push "
                + "pending local mutations against stale state. "
                + "ExecStart = ${exec}";
            }
            {
              assertion = !config.services.mail-bridge.accounts.${acct}.outboxEnabled;
              message =
                "services.mail-bridge.accounts.${acct}.outboxEnabled must stay "
                + "false until the provider read is canonical. Re-enabling the "
                + "outbox means removing ${acct} from this host's "
                + "inboundOnlyAccounts list in the same change.";
            }
            {
              assertion =
                config.services.mail-bridge.accounts.${acct}.cycleEnabled
                && (config.systemd.user.timers."mail-bridge-archive-cycle-${acct}".Install.WantedBy or [ ])
                   == [ "timers.target" ];
              message =
                "mail-bridge-archive-cycle-${acct}.timer must be wired to "
                + "timers.target: inbound-only is a narrower COMMAND, not a "
                + "paused cadence.";
            }
          ];
      in
      lib.concatMap perAccount inboundOnlyAccounts
    );

  # Reply/forward templates. No template-dirs key is needed: aerc falls back
  # through ~/.config/aerc/templates before its own share dir, so dropping a
  # file with the stock name here shadows the stock one.
  #
  # Both differ from aerc's defaults in the same way — the quoted original is
  # converted to MARKDOWN rather than to the flat text `exec html` produces.
  # The stock quoted_reply already branches on OriginalMIMEType and calls the
  # shipped `html` filter (w3m), which returns a rendered PAGE: centred text,
  # [1]-style link footnotes, table rules drawn in dashes. That reads fine and
  # edits terribly, and none of it round-trips back through mail-md2html.
  # forward_as_body has no branch at all upstream, so a forwarded HTML message
  # arrives in the editor as raw tags; that is the bug this file fixes.
  #
  # trimSignature runs on the MARKDOWN, after conversion, because it matches on
  # a "-- " line that does not survive as its own line inside HTML.
  #
  # The gate sniffs the TEXT, not .OriginalMIMEType. `eq .OriginalMIMEType
  # "text/html"` is what upstream does and it does NOT fire on a
  # multipart/alternative message -- replying to one dropped raw
  # `<!DOCTYPE html><html ...>` straight into the editor, which was the whole
  # symptom. Matching a real tag catches it however the type is reported, and
  # leaves genuine plain text alone: running mail-html2md unconditionally is
  # DESTRUCTIVE on plain text -- pandoc collapses every paragraph break and
  # silently eats bare <https://...> autolinks (measured).
  xdg.configFile."aerc/templates/quoted_reply" = {
    force = true;
    text = ''
      X-Mailer: aerc {{version}}

      On {{dateFormat (.OriginalDate | toLocal) "Mon Jan 2, 2006 at 3:04 PM MST"}}, {{.OriginalFrom | names | join ", "}} wrote:
      {{ if match .OriginalText `(?is)<(!doctype|html|head|body|div|table|span|p|br)\b` -}}
      {{- exec `mail-html2md` .OriginalText | trimSignature | quote -}}
      {{- else -}}
      {{- trimSignature .OriginalText | quote -}}
      {{- end}}
      {{- with .Signature }}

      {{.}}
      {{- end }}
    '';
  };

  xdg.configFile."aerc/templates/forward_as_body" = {
    force = true;
    text = ''
      X-Mailer: aerc {{version}}

      Forwarded message from {{.OriginalFrom | names | join ", "}} on {{dateFormat (.OriginalDate | toLocal) "Mon Jan 2, 2006 at 3:04 PM MST"}}:
      {{ if match .OriginalText `(?is)<(!doctype|html|head|body|div|table|span|p|br)\b` -}}
      {{- exec `mail-html2md` .OriginalText -}}
      {{- else -}}
      {{- .OriginalText -}}
      {{- end}}
      {{- with .Signature }}

      {{.}}
      {{- end }}
    '';
  };

  # himalaya 2.0.0 config schema. v2 is a pure protocol client: `display-name`,
  # `signature`, `signature-delim`, the whole `message.*` tree and the
  # `backend.*` tree are all gone, replaced by `[imap]`/`[smtp]` blocks and
  # `[mailbox.alias]`. Composition lives in the mml config below. Written by
  # hand rather than through programs.himalaya, because that module derives
  # `accounts` from accounts.email.accounts and would overwrite everything here.
  xdg.configFile."himalaya/config.toml" = {
    force = true;
    text = ''
      # v1's `-s/--page-size` default of 10 became this key; the CLI flag wins.
      envelope.list.page-size = 25

      # WORK GOES DIRECT TO MICROSOFT GRAPH — no mail-bridge in this path.
      #
      # v2 ships a native msgraph backend, and the UVA tenant DOES issue a
      # Mail-scoped Graph token to the first-party Microsoft Office client via
      # the device-code grant (verified 2026-08-12: `Mail.ReadWrite` and
      # `Mail.Send` both granted, `GET /me/messages` → 200). That kills the
      # reason the bridge existed for himalaya. One earlier assumption turned
      # out wrong and is recorded so it is not re-litigated: "the tenant grants
      # no IMAP/SMTP/OAuth" — it refuses IMAP/SMTP, but not Graph.
      #
      # aerc still uses mail-bridge (it speaks IMAP, not Graph). The bridge is
      # therefore still installed and still a user service — it is just no
      # longer on himalaya's path. Both sit on the SAME credential: the bridge
      # calls the identical `ortie -a msgraph token show` broker below and
      # speaks Graph itself, so work mail has exactly one grant behind it.
      [accounts.work]
      default = true

      # Graph's well-known folder names. The entry named `inbox` is v2's
      # implicit default when `-m` is omitted.
      mailbox.alias.inbox = "inbox"
      mailbox.alias.sent = "sentitems"
      mailbox.alias.drafts = "drafts"
      mailbox.alias.trash = "deleteditems"

      # ortie mints the access token from the stored refresh token and
      # auto-refreshes (see the ortie config below). Array form: run the
      # program directly, no shell.
      msgraph.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "msgraph", "token", "show"]

      # No [imap] or [smtp] block. Graph both reads and sends, so `himalaya
      # msgraph message send` is the work send path — and note the shared
      # `message add` is NOT implemented for Graph; drafts go through
      # `himalaya msgraph message create`. See the email-handling skill.

      [accounts.personal]

      # Gmail LABEL IDS, not IMAP folder paths — the REST API rejects
      # `[Gmail]/Sent Mail` with `HTTP 400: Invalid label`.
      mailbox.alias.inbox = "INBOX"
      mailbox.alias.sent = "SENT"
      mailbox.alias.drafts = "DRAFT"
      mailbox.alias.trash = "TRASH"
      mailbox.alias.starred = "STARRED"
      mailbox.alias.important = "IMPORTANT"

      # THE ONLY BACKEND, since the IMAP and SMTP blocks that used to sit here
      # existed only to carry the Google app password. `--backend auto` (the
      # default) picks the first configured backend a shared command supports,
      # so with nothing else configured every `himalaya -a personal ...` now
      # goes over the REST API under the brokered token. Verified: `envelope
      # list` and `message read` both work through it.
      #
      # Same brokered-token idiom as the work account's msgraph above: ortie
      # holds the grant and refreshes it, himalaya just spends the access token.
      # Requires the gmail.modify scope on ortie's `google` account (consented
      # 2026-08-13); `gws` shares that grant.
      gmail.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "google", "token", "show"]

      # THE LOCAL MAILDIR MIRRORS. These are ADDITIONS, not replacements: the
      # `work` and `personal` accounts above keep the network backends and stay
      # the send path, because a Maildir cannot send. These two are read-only
      # views of what mbsync pulled down (see ~/.mbsyncrc below), and exist so
      # listing and reading do not cost a round trip to Graph or Gmail.
      #
      # `maildir.root` — the key is `root`, not `root-dir`; the backend walks
      # this directory recursively and (himalaya 3) names each folder by its
      # path relative to the root, so the INBOX subdirectory mbsync writes
      # shows up as "INBOX" and Gmail's as "[Gmail]/Sent Mail".
      # `mailbox.alias.*` — without at least `inbox`, every command that takes a
      # folder fails with "Mailbox is required" unless `-m` is passed. The
      # values are those relative paths; for work they are the top-level Graph
      # display names mbsync wrote verbatim.
      [accounts.work-local]
      maildir.root = "/home/eh/areas/mail/work"
      mailbox.alias.inbox = "INBOX"
      mailbox.alias.sent = "Sent Items"
      mailbox.alias.drafts = "Drafts"
      mailbox.alias.trash = "Deleted Items"

      # Gmail's folders sit under [Gmail]/ (SubFolders Verbatim), and himalaya 3
      # names them by that full relative path.
      [accounts.personal-local]
      maildir.root = "/home/eh/areas/mail/personal"
      mailbox.alias.inbox = "INBOX"
      mailbox.alias.sent = "[Gmail]/Sent Mail"
      mailbox.alias.drafts = "[Gmail]/Drafts"
      mailbox.alias.trash = "[Gmail]/Trash"

    '';
  };

  # mbsync (isync) pulls both mailboxes into Maildir under ~/areas/mail, which
  # the -local himalaya accounts above read. Two DIFFERENT far sides, for the
  # reason recorded at the top of this file:
  #
  #   Graph --> mail-bridge imapd 127.0.0.1:1143 --> mbsync --> work/
  #   imap.gmail.com ---------------------------> mbsync --> personal/
  #
  # Work has to go through mail-bridge because the UVA tenant refuses IMAP/SMTP
  # outright and Graph is the only door. Personal goes STRAIGHT to Google: it
  # runs a real IMAP server, and emulating one over the REST API cost quota and
  # bugs for nothing.
  #
  # ONE-WAY PULL, on both channels: `Sync Pull` / `Expunge None` /
  # `Remove None` / `Create Near`. Two-way is DISABLED because imapd cannot yet
  # prove an enumeration was complete — src/uidmap.ts syncSnapshot zeroes
  # `present` for a folder and re-marks only what the provider returned, so a
  # short enumeration (Exchange returning fewer rows than --top, --skip paging
  # shifting under new mail, a page cap) silently drops messages, EXISTS falls,
  # imapd emits EXPUNGE, and under `Remove Both` mbsync would propagate that
  # deletion back to Graph. Nothing may write upstream until a complete
  # enumeration is distinguishable from a partial one.
  #
  # FLAGS ARE THE EXCEPTION: `Sync Pull PushFlags`, so reading mail in aerc marks
  # it read upstream. A flag push adds nothing and removes nothing; the bridge
  # maps it to IsRead/Flag and holds \Deleted locally, and `Expunge None` never
  # redeems it. Every run goes through files/mbsync-guarded.py, which pulls
  # only when too many local copies of read mail have lost Seen (a tag write
  # racing an unindexed rename strips it, and that reads as "mark unread").
  #
  # CopyArrivalDate yes so a copied message keeps its internal date and the
  # date sort does not collapse to the copy time.
  #
  # SubFolders Verbatim, NOT Maildir++. himalaya 2.1.0's maildir backend walks
  # the account root recursively and lists plain nested directories, and skips
  # dot-prefixed ones — measured: a tree of INBOX/, `Sent Items/`, Archive/Old/
  # lists all three, while a Maildir++ `.Archive` is invisible to it. Maildir++
  # would therefore hide every folder but the inbox.
  #
  # `Inbox` points at a NAMED INBOX subdirectory rather than the account root,
  # so the root itself carries no cur/new/tmp and himalaya lists "INBOX"
  # alongside the other folders instead of a folder called after the root dir.
  #
  # No MaxMessages anywhere: mbsync refuses that option without ExpireUnread,
  # and capping a one-way archive mirror has no point. If one is ever added,
  # `ExpireUnread no` has to come with it.
  home.file.".mbsyncrc".text = ''
    # Generated by nix (hosts/linux/omarchy/default.nix) — do not edit by hand.

    ##############################################################
    # work — UVA mailbox, via the mail-bridge loopback IMAP server
    ##############################################################

    # Cleartext on loopback, and the User/Pass below are ignored: imapd accepts
    # ANY LOGIN because the real credential is the Graph token the bridge
    # process already holds (see the mail-bridge unit). Nothing secret here.
    # It advertises IMAP4rev1 LITERAL+ IDLE NAMESPACE UNSELECT MOVE ID SORT
    # AUTH=PLAIN. No UIDPLUS, and no CONDSTORE or QRESYNC either, which costs
    # the flag sync a full rescan per run.
    IMAPAccount work-bridge
    Host 127.0.0.1
    Port 1143
    TLSType None
    User mbsync
    Pass mbsync
    # The bridge answers a SELECT only after re-enumerating the folder when it
    # owes one (cold start, resync debt): ~2,100 INBOX messages over Graph took
    # longer than the 20 s default on 2026-11-04 and cost that sync run.
    Timeout 120

    IMAPStore work-remote
    Account work-bridge

    MaildirStore work-local
    Path /home/eh/areas/mail/work/
    Inbox /home/eh/areas/mail/work/INBOX
    SubFolders Verbatim

    Channel work
    Far :work-remote:
    Near :work-local:
    # EXCLUDE THE SYNTHESIZED VIEWS, the same way the personal channel excludes
    # Gmail's [Gmail]/All Mail. `Focused` and `Other` are the focused-inbox split
    # and the rest are keyword views; every message in them is ALSO in INBOX, so
    # syncing them writes each one to a second Maildir and doubles the store.
    # They exist only because imapd synthesized folders for aerc's benefit. The
    # thinned imapd stops serving them, at which point these exclusions match
    # nothing and are harmless — so this is correct before and after that lands.
    Patterns * "!Focused" "!Other" "!Invoice" "!Marketing" "!Meeting" "!News" "!Pitch" "!Respond" "!Waiting"
    # Pull everything; push only flag changes (see the note above).
    Sync Pull PushFlags
    Expunge None
    Remove None
    Create Near
    CopyArrivalDate yes
    SyncState *

    #########################################################
    # personal — Gmail, direct to Google's own IMAP server
    #########################################################

    IMAPAccount personal-gmail
    Host imap.gmail.com
    Port 993
    TLSType IMAPS
    User eddyhu@gmail.com
    AuthMechs XOAUTH2
    # Same broker and same grant as himalaya's gmail backend above — ortie holds
    # the refresh token and mints access tokens unattended. IMAP XOAUTH2 needs
    # the https://mail.google.com/ scope, which is BROADER than the gmail.modify
    # the REST path uses; it was added to the ortie google account, but Google
    # only issues it after a fresh consent, so this account fails to
    # authenticate until `ortie -a google auth get` is run once by hand.
    PassCmd "${lib.getExe pkgs.ortie} -a google token show"

    IMAPStore personal-remote
    Account personal-gmail

    MaildirStore personal-local
    Path /home/eh/areas/mail/personal/
    Inbox /home/eh/areas/mail/personal/INBOX
    SubFolders Verbatim

    Channel personal
    Far :personal-remote:
    Near :personal-local:
    # Gmail's All Mail is every message a second time under a label, and
    # Important/Starred are views over the same store; mirroring them multiplies
    # the pull for no local benefit.
    Patterns * "![Gmail]/All Mail" "![Gmail]/Important" "![Gmail]/Starred"
    # Pull everything; push only flag changes (see the note above).
    Sync Pull PushFlags
    # Expunge Near on personal only (2026-11-24): Gmail's own IMAP enumerates
    # completely, so a message gone from INBOX upstream (archived) is really
    # gone, and its local copy is deleted instead of lingering with the T flag,
    # which notmuch ignores and aerc kept showing. Work stays Expunge None (the
    # mail-bridge partial-enumeration risk above).
    Expunge Near
    Remove None
    Create Near
    CopyArrivalDate yes
    SyncState *

    # Both channels, for the timer's single invocation.
    Group mail
    Channel work
    Channel personal
  '';

  # mml owns everything composition-related that himalaya v2 gave up: the
  # From identity, the reply/forward quoting, and MML -> MIME compilation.
  #
  # No `signature` key, deliberately. mml's signature is plain text prefixed
  # with an RFC 3676 sig-dash, which cannot express the work signature's HTML
  # anchors; setting one would also append it to messages that already carry
  # the HTML signature from ~/.local/share/himalaya/signatures/. The skill
  # concatenates the right .html file into the body instead.
  # ortie: OAuth 2.0 broker for the work account's Graph token.
  #
  # The refresh token is NOT in agenix: agenix secrets are immutable store
  # artifacts, and a refresh token rotates on every use. It lives in a 0600
  # state file that ortie itself rewrites on each refresh.
  #
  # Bootstrap (one time, and again if the tenant ever revokes the grant):
  #   ortie -a msgraph auth get            # prints a user code + URL
  #   <sign in at the URL with ehu@law.virginia.edu, approve>
  #   ortie -a msgraph auth resume '<device-code from the line above>'
  # After that `ortie -a msgraph token show` mints access tokens unattended.
  #
  # client-id is Microsoft Office, a first-party public client the tenant
  # already pre-consents. Third-party client ids (Thunderbird etc.) initiate
  # fine but are the ones a tenant consent policy is most likely to refuse at
  # redemption — do not "simplify" this to a generic id without re-testing.
  xdg.configFile."ortie/config.toml" = {
    force = true;
    text = ''
      [accounts.msgraph]
      default = true
      grant = "device"
      client-id = "d3590ed6-52b3-4102-aeff-aad2292ab01c"
      endpoints.device-authorization = "https://login.microsoftonline.com/b8a81d5c-5169-4b0c-a890-c4ffc7cf0c85/oauth2/v2.0/devicecode"
      endpoints.token = "https://login.microsoftonline.com/b8a81d5c-5169-4b0c-a890-c4ffc7cf0c85/oauth2/v2.0/token"
      scopes = [
        "https://graph.microsoft.com/Mail.ReadWrite",
        "https://graph.microsoft.com/Mail.Send",
        "offline_access",
      ]
      # `token show` refreshes an expired access token by itself, so every
      # consumer (himalaya, a systemd timer) gets a valid one without a
      # separate refresh step.
      auto-refresh = true

      storage.read.command = "cat ${config.xdg.stateHome}/ortie/msgraph.token"
      storage.write.command = "install -D -m600 /dev/stdin ${config.xdg.stateHome}/ortie/msgraph.token"

      # Power Automate / Logic Apps, brokered for the `power-automate` skill:
      #   ortie -a flow token show
      #
      # SEPARATE ACCOUNT, not a scope added to msgraph: Entra issues one audience
      # per token, so one account cannot serve both Graph and Flow.
      #
      # THE CLIENT ID IS THE WHOLE TRICK, and the two obvious candidates both
      # fail (measured 2026-08-18) -- do not "simplify" this to either:
      #   6204c1d1 (the portal's own client) is CONFIDENTIAL: the device grant
      #     issues a code, then redemption fails AADSTS7000218 wanting a secret.
      #   d3590ed6 (Microsoft Office, what msgraph uses) is refused at consent,
      #     AADSTS65002 -- not preauthorized for Flow resource 7df0a125-....
      # The Azure CLI client below is a public client that IS preauthorized for
      # that resource: it redeems with no secret and returns a refresh token, so
      # the grant survives unattended.
      [accounts.flow]
      grant = "device"
      client-id = "04b07795-8ddb-461a-bbee-02f9e1bf7b46"
      endpoints.device-authorization = "https://login.microsoftonline.com/b8a81d5c-5169-4b0c-a890-c4ffc7cf0c85/oauth2/v2.0/devicecode"
      endpoints.token = "https://login.microsoftonline.com/b8a81d5c-5169-4b0c-a890-c4ffc7cf0c85/oauth2/v2.0/token"
      scopes = [
        "https://service.flow.microsoft.com/user_impersonation",
        "offline_access",
      ]
      auto-refresh = true

      storage.read.command = "cat ${config.xdg.stateHome}/ortie/flow.token"
      storage.write.command = "install -D -m600 /dev/stdin ${config.xdg.stateHome}/ortie/flow.token"

      # Google, brokered for `gws`, which reads GOOGLE_WORKSPACE_CLI_TOKEN as a
      # pre-obtained access token ahead of its own credential store:
      #   GOOGLE_WORKSPACE_CLI_TOKEN=$(ortie -a google token show) gws sheets ...
      #
      # WHY NOT JUST `gws auth login`. gws keeps its own encrypted credentials
      # under ~/.config/gws with a keyring backend, and that layer is what failed
      # on 2026-08-12 ("Bad Request" on a token it held). Brokering through ortie
      # removes it: one token store, the same one msgraph already uses, readable
      # by cron with no keyring in the path.
      #
      # THE 7-DAY TRAP, since this WILL look like ortie's fault when it recurs.
      # An OAuth app whose publishing status is "Testing" gets refresh tokens
      # that expire 7 days after consent — absolute, not an inactivity timer, so
      # no amount of refreshing keeps one alive. That is what killed the previous
      # grant. eddyhu-gws-cli was pushed to "In production" on 2026-08-12, after
      # which refresh tokens last until revoked or ~6 months unused. If
      # `invalid_grant` returns, check the publishing status FIRST.
      #
      # The client is gws's own installed/desktop client. Its secret stays in
      # ~/.config/gws/client_secret.json and is read by command — inlining it
      # here would put a live OAuth secret in the nix store, which is
      # world-readable.
      #
      # Bootstrap (one time):
      #   ortie -a google auth get      # prints a link (ortie 3 opens no browser); open it, approve as eddyhu@gmail.com
      [accounts.google]
      grant = "authorization-code"
      # client-id must be a literal — ortie accepts `.command` on the secret but
      # not on the id. It is not sensitive; the secret is, and stays in a command.
      client-id = "224133371325-9adlng070ui08l2jidjlsi2n545dj5kv.apps.googleusercontent.com"
      client-secret.command = "${lib.getExe pkgs.python3} -c \"import json;print(json.load(open('${config.xdg.configHome}/gws/client_secret.json'))['installed']['client_secret'])\""
      endpoints.authorization = "https://accounts.google.com/o/oauth2/auth"
      endpoints.token = "https://oauth2.googleapis.com/token"
      endpoints.redirection = "http://localhost:9871"
      # Sheets + Drive cover the review-queue workflow. Widen deliberately: every
      # added scope re-triggers consent and enlarges what a leaked token reaches.
      scopes = [
        "https://www.googleapis.com/auth/spreadsheets",
        "https://www.googleapis.com/auth/drive",
        # gmail.modify: mail-bridge's Gmail provider (io-gmail via himalaya).
        # Read, label add/remove (which is how Gmail expresses move/copy), and
        # messages.insert for IMAP APPEND. NOT gmail.send -- the send path is
        # unchanged and still goes out over SMTP.
        #
        # This deliberately widens the SAME client gws uses, chosen over a
        # separate ortie account: one consent and one token store, at the cost
        # that a leaked gws token now reaches the whole personal mailbox.
        "https://www.googleapis.com/auth/gmail.modify",
        # mail.google.com: IMAP/SMTP access for mbsync, which syncs the personal
        # mailbox into ~/areas/mail/personal. XOAUTH2 accepts ONLY this scope --
        # gmail.modify does not authenticate an IMAP session -- so reaching
        # Gmail's real IMAP server costs the full-mailbox scope.
        #
        # Worth it because the alternative is EMULATING IMAP over the REST API,
        # which is what mail-bridge's port 1144 did: per-message metadata gets
        # priced in quota units, a 403 "Units per minute per user" under any
        # bulk sync, and our own UID bugs standing in for a real server's.
        # Google runs a correct IMAP server; there is no reason to reimplement
        # one for an account that has it.
        "https://mail.google.com/",
        # youtube.readonly: cliamp's YouTube / YouTube Music provider. cliamp
        # stores only a refresh token and refreshes it with the client id and
        # secret from its own config, so brokering the grant here replaces its
        # interactive flow and its bundled fallback OAuth client.
        "https://www.googleapis.com/auth/youtube.readonly",
        # contacts.readonly: cardamum's gpeople backend, so mail can resolve a
        # recipient's address from the personal address book. Read-only on
        # purpose: nothing here writes contacts.
        "https://www.googleapis.com/auth/contacts.readonly",
        # calendar.readonly: neverest's gcal source, one-way, so carillon can
        # fire reminders for the personal calendar. Nothing here writes events.
        "https://www.googleapis.com/auth/calendar.readonly",
      ]
      auto-refresh = true

      storage.read.command = "cat ${config.xdg.stateHome}/ortie/google.token"
      storage.write.command = "install -D -m600 /dev/stdin ${config.xdg.stateHome}/ortie/google.token"
    '';
  };

  # cardamum: contacts lookup for mail, over the same ortie tokens as himalaya.
  # Work's saved Outlook contacts are empty; the useful work lookup is Graph's
  # /me/people through `cardamum -a work msgraph request get`.
  xdg.configFile."cardamum/config.toml" = {
    force = true;
    text = ''
      [accounts.personal]
      default = true
      gpeople.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "google", "token", "show"]
      addressbook.default = "myContacts"

      [accounts.work]
      msgraph.user-id = "me"
      msgraph.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "msgraph", "token", "show"]
      addressbook.default = "contacts"
    '';
  };

  # carillon: new-mail desktop notifications (service: systemd.user.services.carillon).
  xdg.configFile."carillon/config.toml" = {
    force = true;
    text = ''
      [accounts.personal]
      default = true
      gmail.mailbox = "INBOX"
      gmail.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "google", "token", "show"]
      gmail.watch.poll.interval = 60
      gmail.hooks.on-message-add.command = ["${lib.getExe carillonArrival}", "personal"]

      [accounts.work]
      msgraph.mailbox = "inbox"
      msgraph.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "msgraph", "token", "show"]
      msgraph.watch.poll.interval = 60
      msgraph.hooks.on-message-add.command = ["${lib.getExe carillonArrival}", "work"]

      # Meeting reminders: the work Outlook calendar as neverest-calendar syncs
      # it into the pimdir store (Graph has no alarm hook of its own).
      [accounts.calendar]
      pimdir.root = "${config.home.homeDirectory}/.local/state/neverest"
      pimdir.calendar = "work/msgraph-calendar/AQMkAGQ3YjA1Zjk1LWMxNjgtNGQ2ZS05ZjhmLTE1OWVjMTJkNGMwZQBGAAADPx_lOwz_O0i0dG3DRGlSnAcAXIqdBgk1EkKJ_kY4ZzlqaQAAAgEGAAAAXIqdBgk1EkKJ_kY4ZzlqaQAAAku2AAAA"
      pimdir.account = "work"
      pimdir.watch.poll.interval = 30
      pimdir.hooks.on-alarm-trigger.command = ["${lib.getExe carillonMeetingAlarm}"]

      [accounts.personal-calendar]
      pimdir.root = "${config.home.homeDirectory}/.local/state/neverest"
      pimdir.calendar = "personal/gcal/eddyhu@gmail.com"
      pimdir.account = "personal"
      pimdir.watch.poll.interval = 30
      pimdir.hooks.on-alarm-trigger.command = ["${lib.getExe carillonMeetingAlarm}"]
    '';
  };

  # neverest: calendar-only, one-way sync of the work Outlook calendar into the
  # pimdir store, so carillon can fire its reminders. one-way: the store never
  # writes back to Outlook. Mail has its own config and store
  # (neverest/mail.toml below), which aerc reads through mail-bridge-pimdir.
  xdg.configFile."neverest/config.toml" = {
    force = true;
    text = ''
      [accounts.work]
      one-way = true
      msgraph.user-id = "me"
      msgraph.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "msgraph", "token", "show"]
      msgraph.mail = false
      msgraph.contact = false
      msgraph.calendar = true

      # The Gmail calendar alone (Family, Natalie and rjj6 are left out).
      # calendar.readonly is enough for one-way. Most of its events carry no
      # reminder (Google's default list is empty); only ones Eddy sets fire.
      [accounts.personal]
      one-way = true
      gcal.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "google", "token", "show"]
      gcal.collection.filter.include = ["eddyhu@gmail.com"]
    '';
  };

  # neverest MAIL: both accounts TWO-WAY (no `one-way` key; it defaults to
  # false) into their own store, served to aerc by mail-bridge-pimdir-{work,
  # personal} on 1146/1147. Two-way is what pushes the bridge's queued writes
  # (seen, flagged, move, expunge-as-move) to Gmail and Graph. Synced by
  # neverest-mail-sync.timer with `-c` this file, so the calendar config above
  # and its store are untouched.
  xdg.configFile."neverest/mail.toml" = {
    force = true;
    text = ''
      [accounts.personal]
      mail.filter.since = "5y"
      store.root = "${neverestMailStore}"
      gmail.user-id = "me"
      gmail.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "google", "token", "show"]
      gmail.units-per-minute = 1000
      gmail.batch-size = 3

      [accounts.work]
      store.root = "${neverestMailStore}"
      msgraph.user-id = "me"
      msgraph.auth.token.command = ["${lib.getExe pkgs.ortie}", "-a", "msgraph", "token", "show"]
      msgraph.mail = true
      msgraph.contact = false
      msgraph.calendar = false
    '';
  };

  xdg.configFile."mml/config.toml" = {
    force = true;
    text = ''
      [accounts.work]
      default = true
      from = "ehu@law.virginia.edu"
      from-name = "Edwin Hu"

      [accounts.personal]
      from = "eddyhu@gmail.com"
      from-name = "Edwin Hu"
    '';
  };

  # Run the hints daemon as part of the graphical session (replaces the manual
  # `exec-once = hintsd` in ~/.config/hypr/autostart.conf). uwsm exports the
  # Wayland/D-Bus env into the systemd user manager, so graphical-session.target
  # services inherit WAYLAND_DISPLAY etc.
  # hintsd + the Claude scheduled routines. mkMerge so both can define
  # systemd.user.services (a plain attrset literal can't assign the same path
  # twice; mkMerge combines them into one definition).
  systemd.user.services = lib.mkMerge [
    # The o viewer silently falls back to the slow pty path and NOTHING reports it: herdr stops
    # advertising file_frame_transport and terminal-browser just starts writing VT (upstream
    # terminal-browser #97, "falling back is what working looks like"). Measured 2026-09-22 on this
    # machine: 24 full-surface transmits and 216 MB announced for one 2400px scroll on the fallback,
    # against zero on the direct path. It recurred within 15 minutes of being fixed, on a client
    # that never died, because a transfer that misses herdr's 3/5/9s deadline clears the client
    # capability and only the handshake ever sets it back (herdr #3785).
    #
    # So: watch for it, and say so ONCE per transition rather than every half hour.
    { direct-kitty-watch = {
      Unit = {
        Description = "Warn when the aerc o viewer falls back off herdr direct-kitty graphics";
        After = [ "graphical-session.target" ];
      };
      Service = {
        Type = "oneshot";
        Environment = [
          "PATH=${pkgs.libnotify}/bin:${pkgs.coreutils}/bin:${pkgs.python3}/bin:${pkgs.bash}/bin"
          "HOME=/home/eh"
        ];
        ExecStart = "${pkgs.writeShellScript "direct-kitty-watch" ''
          CHECK=/home/eh/nix/.claude/skills/aerc-scroll-gif/scripts/check-live-direct-kitty.sh
          # The check lives in the repo rather than the store on purpose: one copy, edited in
          # place, no second definition to drift. A missing repo is not an error worth waking for.
          [ -x "$CHECK" ] || exit 0
          STATE="$XDG_RUNTIME_DIR/direct-kitty-watch.state"
          bash "$CHECK" >/dev/null 2>&1
          rc=$?
          prev=$(cat "$STATE" 2>/dev/null || echo 0)
          printf %s "$rc" > "$STATE"
          # 3 is could-not-run (no session yet, socket down) -- not a regression, stay quiet.
          [ "$rc" = 1 ] || exit 0
          [ "$prev" = 1 ] && exit 0
          notify-send -u normal "Mail rendering degraded" \
            "The o viewer fell back to the slow pty path. Restart the herdr CLIENT: close and reopen the terminal window running herdr. Panes live in the server and survive it."
        ''}";
        Nice = 15;
      };
    }; }
    # Reap abandoned preview servers: `tinymist preview`, the preview skill's
    # http.server static servers, and its tailscale origin proxies. Nothing else
    # sweeps them -- typst-preview.nvim only cleans up on VimLeavePre, and the
    # preview skill's cleanup is an explicit `preview --stop` nothing calls, so
    # every abandoned server holds its port and RSS until the machine reboots.
    #
    # tinymist keeps its own criteria: parent-gone, or no-client AND no-CPU
    # twice running. No-client alone fires far too late -- closing a tab does
    # NOT drop the socket, chromium holds it open for hours (measured).
    #
    # Parent-gone does NOT transfer to the other two classes. They are spawned
    # through setsid, which exits right after forking, so they are reparented to
    # `systemd --user` at birth: a server two seconds old is indistinguishable
    # from a three-day-old orphan, and parent-gone would reap live previews
    # instantly. Their idle signal is the per-port request log instead --
    # http.server writes a line on every request, so its mtime is a true
    # last-used stamp. Reap when that mtime is older than 30 minutes AND the
    # process burned no CPU across two consecutive runs.
    { preview-reap = {
      Unit.Description = "Reap abandoned preview servers (tinymist, static, origin proxy)";
      Service = {
        Type = "oneshot";
        ExecStart = "${pkgs.python3}/bin/python3 ${./files/preview-reap.py}";
        Environment = [ "PATH=${lib.makeBinPath [ pkgs.libnotify ]}" ];
        Nice = 10;
      };
    }; }
    # Ages out ~/.tmp per ~/dotfiles/.config/user-tmpfiles.d/scratch.conf (7d).
    # Defined here rather than `systemctl --user enable
    # systemd-tmpfiles-clean.timer`: that enable is a wants/ symlink no repo
    # tracks, so the rule file would land on a new machine and never run.
    # One-time root step (home-manager owns no /etc):
    #   sudo install -Dm644 hosts/linux/omarchy/files/49-timezone-nopasswd.rules \
    #     /etc/polkit-1/rules.d/49-timezone-nopasswd.rules
    # Without it the timer runs but the set-timezone call fails on a polkit
    # prompt no one can answer, and the zone silently stays put.
    # Follow travel: geo-IP the current location and set the system timezone to
    # match, so `date` (and every agent that reads it) is right on both coasts.
    # --print-only needs no privileges; the set goes through timedatectl, which
    # polkit allows passwordless via the rule installed above. Distro binaries:
    # both must match the running systemd/polkit.
    { tzupdate = {
      Unit = {
        Description = "Set system timezone from IP geolocation";
        After = [ "network-online.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = toString (pkgs.writeShellScript "tzupdate-follow" ''
          tz=$(/usr/bin/tzupdate --print-only --timeout 20) || exit 0
          [ -n "$tz" ] || exit 0
          [ "$tz" = "$(/usr/bin/timedatectl show -p Timezone --value)" ] && exit 0
          exec /usr/bin/timedatectl set-timezone "$tz"
        '');
      };
    }; }
    # Omarchy's agents panel ships collectors for claude/codex/fireworks only,
    # and omarchy-agent-usage-update finds them by globbing $OMARCHY_PATH/bin —
    # root-owned and replaced on every omarchy update, so a user collector
    # cannot live there. The panel is looser and renders any record dropped in
    # ~/.local/state/omarchy/agents/usage, so this writes its own.
    { omarchy-agent-usage-antigravity = {
      Unit.Description = "Write the Antigravity usage record for Omarchy's agents panel";
      Service = {
        Type = "oneshot";
        ExecStart = "%h/.local/bin/omarchy-agent-usage-antigravity --write";
      };
    }; }
    { tmp-scratch-clean = {
      Unit.Description = "Age out stale files in ~/.tmp";
      Service = {
        Type = "oneshot";
        # Distro binary, to match the running systemd version.
        ExecStart = "/usr/bin/systemd-tmpfiles --user --clean";
      };
    }; }
    (lib.mapAttrs (_: mkRoutineService) claudeRoutines)
    { hintsd = {
    Unit = {
      Description = "Hints daemon (keyboard GUI navigation)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = "${pkgs.hints}/bin/hintsd";
      Restart = "on-failure";
      RestartSec = 1;
    };
    Install.WantedBy = [ "graphical-session.target" ];
    }; }
    # Keep aerc's completion cache warm out of band. The query path deliberately
    # never indexes inline (a full index is four IMAP fetches, ~75s), so without
    # this the first completion after a cold cache returns nothing.
    # cli-proxy-api: the local OpenAI-compatible front end for the
    # Claude/Codex/Antigravity accounts on :8317. It was started by hand in a
    # terminal, so it lived in a transient ghostty scope and died with that
    # window — precarious for something claude-code, codex and atuin-ai all
    # depend on.
    #
    # ExecStart is the mise SHIM, not the ~/.local/bin stub: the stub runs
    # `mise use -g` first and exits non-zero if that fails, so a boot with no
    # network yet would fail the unit. The shim just execs the installed
    # version. Binary comes from scripts/setup-ai-tools.sh.
    { cli-proxy-api = {
      Unit = {
        Description = "CLIProxyAPI (OpenAI-compatible front end for CLI agent accounts)";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        ExecStart = "%h/.local/share/mise/shims/cli-proxy-api --config %h/.config/cli-proxy-api/config.yaml";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # atuin-ai-server: the OSS backend `atuin ai` talks to, which translates
    # atuin's own /api/cli/chat SSE protocol onto cli-proxy-api's OpenAI API —
    # so history prompts never reach Atuin's hosted service. Model + endpoint
    # config is ~/.config/atuin-ai/config.toml (dotfiles).
    #
    # --network host so that config's endpoint is plain loopback to :8317; the
    # upstream docs' host.docker.internal is a Docker-Desktop-ism. Foreground
    # (no -d) so systemd owns the lifecycle, --rm so a restart is not blocked
    # by the old container's name.
    { atuin-ai = {
      Unit = {
        Description = "Atuin AI server (self-hosted, backed by cli-proxy-api)";
        # Wants, not Requires: if the proxy is down this should still start and
        # fail per-request rather than refuse to run.
        After = [ "docker.service" "cli-proxy-api.service" ];
        Wants = [ "cli-proxy-api.service" ];
        # Give up after 10 failures in 5 min. Without a limit a standing fault
        # (e.g. the user dropped out of the docker group) restarts silently
        # forever — this one logged 57k failures before anyone noticed.
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStart = ''/usr/bin/docker run --rm --name atuin-ai --network host -v %h/.config/atuin-ai/config.toml:/etc/atuin-ai/config.toml ghcr.io/atuinsh/atuin-ai-server:latest'';
        ExecStop = "/usr/bin/docker stop atuin-ai";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Home Assistant (container). --network host so it can reach LAN devices
    # (the Dyson's local MQTT, mDNS); UI on :8123. Config lives outside the
    # repo in ~/.local/share/home-assistant.
    { home-assistant = {
      Unit = {
        Description = "Home Assistant";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = "/usr/bin/mkdir -p %h/.local/share/home-assistant";
        ExecStart = ''/usr/bin/docker run --rm --name home-assistant --network host -e TZ=America/New_York -v %h/.local/share/home-assistant:/config -v /run/dbus:/run/dbus:ro ghcr.io/home-assistant/home-assistant:stable'';
        ExecStop = "/usr/bin/docker stop home-assistant";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Assist voice engines for Home Assistant, loopback only (HA is on the host network).
    { wyoming-whisper = {
      Unit = {
        Description = "Wyoming Whisper speech-to-text";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = [ "/usr/bin/mkdir -p %h/.local/share/wyoming/whisper" "-/usr/bin/docker rm -f wyoming-whisper" ];
        ExecStart = ''/usr/bin/docker run --rm --name wyoming-whisper --network host -v %h/.local/share/wyoming/whisper:/data rhasspy/wyoming-whisper --model base-int8 --language en --uri tcp://127.0.0.1:10300'';
        ExecStop = "/usr/bin/docker stop wyoming-whisper";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    { wyoming-piper = {
      Unit = {
        Description = "Wyoming Piper text-to-speech";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = [ "/usr/bin/mkdir -p %h/.local/share/wyoming/piper" "-/usr/bin/docker rm -f wyoming-piper" ];
        ExecStart = ''/usr/bin/docker run --rm --name wyoming-piper --network host -v %h/.local/share/wyoming/piper:/data rhasspy/wyoming-piper --voice en_US-lessac-medium --uri tcp://127.0.0.1:10200'';
        ExecStop = "/usr/bin/docker stop wyoming-piper";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Kokoro TTS behind a Wyoming proxy, and the bridge from HA conversation agents to the
    # coding CLIs. All loopback; login shell so the bridge finds claude and the wrappers.
    { kokoro = {
      Unit = {
        Description = "Kokoro TTS";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = "-/usr/bin/docker rm -f kokoro";
        ExecStart = ''/usr/bin/docker run --rm --name kokoro -p 127.0.0.1:8880:8880 ghcr.io/remsky/kokoro-fastapi-cpu:latest'';
        ExecStop = "/usr/bin/docker stop kokoro";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    { wyoming-kokoro = {
      Unit = {
        Description = "Wyoming proxy for Kokoro";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = "-/usr/bin/docker rm -f wyoming-kokoro";
        ExecStart = ''/usr/bin/docker run --rm --name wyoming-kokoro --network host -e WYOMING_URI=tcp://127.0.0.1:10210 -e TTS_OPENAI_URL=http://127.0.0.1:8880/v1 -e TTS_OPENAI_KEY=none -e TTS_MODELS=kokoro -e TTS_BACKEND=KOKORO_FASTAPI ghcr.io/roryeckel/wyoming_openai:latest'';
        ExecStop = "/usr/bin/docker stop wyoming-kokoro";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    { ha-agent-bridge = {
      Unit = {
        Description = "Home Assistant to coding-agent bridge";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStart = "/bin/bash -lc 'exec python3 %h/projects/ha-agent-bridge/bridge.py'";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Copies one-time codes from Beeper's desktop notifications to the clipboard.
    { beeper-code-copy = {
      Unit = {
        Description = "Copy one-time codes from Beeper notifications";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "/bin/bash -lc 'exec %h/.local/bin/beeper-code-copy'";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    }; }
    # Replies STOP to Google Messages campaign texts ending in "Stop2End".
    { beeper-stop2end = {
      Unit.Description = "Reply STOP to Stop2End campaign texts";
      Service = {
        Type = "oneshot";
        ExecStart = "/bin/bash -lc 'exec %h/.local/bin/beeper-stop2end'";
      };
    }; }
    # Mosquitto MQTT broker for Home Assistant (the Nuki lock publishes to it).
    # LAN-reachable on :1883 via the ufw rule in files/ufw-rules.sh; auth only.
    { mosquitto = {
      Unit = {
        Description = "Mosquitto MQTT broker";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStart = ''/usr/bin/docker run --rm --name mosquitto --network host -v %h/.local/share/mosquitto/config:/mosquitto/config -v %h/.local/share/mosquitto/data:/mosquitto/data eclipse-mosquitto:2'';
        ExecStop = "/usr/bin/docker stop mosquitto";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Typhur cloud → local MQTT bridge (oleost/typhurHA run.py, pinned) for the Sync One Pro.
    # options.json holds the Typhur and MQTT logins, so it is written from 1Password into
    # tmpfs at each start rather than kept on disk.
    { typhur-bridge = {
      Unit = {
        Description = "Typhur Sync to MQTT bridge";
        After = [ "docker.service" "network-online.target" "mosquitto.service" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = [
          "/usr/bin/docker build -q -t typhur-bridge:13240d9 %h/.local/share/typhur-bridge/build"
          "${pkgs.writeShellScript "typhur-bridge-options" ''
            set -euo pipefail
            export OP_SERVICE_ACCOUNT_TOKEN="$(tr -d '\n' < "$XDG_RUNTIME_DIR/agenix/op-service-account-token")"
            d="$XDG_RUNTIME_DIR/typhur-bridge"
            mkdir -p "$d"; chmod 700 "$d"; umask 077
            v="op://Shared with Agents"
            # MQTT item by id: op read rejects the parentheses in its title.
            e="$(/usr/bin/op read "$v/Typhur/username")"
            p="$(/usr/bin/op read "$v/Typhur/password")"
            mu="$(/usr/bin/op read "$v/et7l36ueorteqkz3uodvbem2xu/username")"
            mp="$(/usr/bin/op read "$v/et7l36ueorteqkz3uodvbem2xu/password")"
            /usr/bin/jq -n --arg e "$e" --arg p "$p" --arg mu "$mu" --arg mp "$mp" \
              '{typhur_email:$e, typhur_password:$p, typhur_token:"", typhur_region:"us", typhur_country:"US",
                mqtt_host:"127.0.0.1", mqtt_port:1883, mqtt_username:$mu, mqtt_password:$mp}' > "$d/options.json"
          ''}"
        ];
        ExecStart = ''/usr/bin/docker run --rm --name typhur-bridge --network host -v %t/typhur-bridge:/data typhur-bridge:13240d9'';
        ExecStop = "/usr/bin/docker stop typhur-bridge";
        Restart = "on-failure";
        RestartSec = 30;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # matter.js Matter server for Home Assistant (the Nest thermostats, shared
    # from Google Home). Host networking for mDNS and IPv6 link-local; HA's
    # Matter integration talks to it at ws://localhost:5580/ws. Inbound Matter
    # UDP is allowed by source prefix in files/ufw-rules.sh, not by port.
    { matter-server = {
      Unit = {
        Description = "Matter server (matter.js) for Home Assistant";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = "/usr/bin/mkdir -p %h/.local/share/matter-server";
        ExecStart = ''/usr/bin/docker run --rm --name matter-server --network host -e PRIMARY_INTERFACE=enp191s0 -v %h/.local/share/matter-server:/data ghcr.io/matter-js/matterjs-server:stable'';
        ExecStop = "/usr/bin/docker stop matter-server";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # AdGuard Home: the tailnet's DNS (Tailscale global nameserver, Override local
    # DNS), so every device with Tailscale up gets ad-domain blocking without a
    # second Android VPN. DNS binds only the tailnet IP (127.0.0.53/54 belong to
    # resolved); admin UI on localhost:3080, login in 1Password "AdGuard Home
    # (omarchy)". Needs the tailscale0:53 rules in files/ufw-rules.sh.
    { adguardhome = {
      Unit = {
        Description = "AdGuard Home (tailnet DNS)";
        After = [ "docker.service" "network-online.target" ];
        StartLimitIntervalSec = 300;
        StartLimitBurst = 10;
      };
      Service = {
        ExecStartPre = "/usr/bin/mkdir -p %h/.local/share/adguardhome/work %h/.local/share/adguardhome/conf";
        ExecStart = ''/usr/bin/docker run --rm --name adguardhome --network host -v %h/.local/share/adguardhome/work:/opt/adguardhome/work -v %h/.local/share/adguardhome/conf:/opt/adguardhome/conf adguard/adguardhome:latest'';
        ExecStop = "/usr/bin/docker stop adguardhome";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    { aerc-addressbook = {
      Unit.Description = "Rebuild the aerc frecency address book";
      Service = {
        Type = "oneshot";
        ExecStart = "${aercAddressBook}/bin/aerc-addressbook --index";
      };
    }; }
    { owntone = {
      Unit = {
        Description = "owntone (AirPlay 2 bridge to the KEF)";
        After = [ "network-online.target" "pipewire.service" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        ExecStartPre = "${pkgs.writeShellScript "owntone-pre" ''
          mkdir -p "$HOME/.local/state/owntone" "$HOME/.local/share/owntone"
          [ -p "$HOME/.local/share/owntone/kef.pipe" ] || \
            mkfifo "$HOME/.local/share/owntone/kef.pipe"
        ''}";
        ExecStart = "${pkgs.owntone}/bin/owntone -c %h/.config/owntone/owntone.conf -f";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Feeds the null sink's monitor into owntone's FIFO, forever. parec keeps
    # writing silence when nothing is playing, which is deliberate: it is what
    # keeps owntone's AirPlay session open between tracks.
    { kef-pipe = {
      Unit = {
        Description = "Feed the kef null sink into owntone's pipe";
        After = [ "owntone.service" "pipewire.service" ];
        BindsTo = [ "pipewire.service" ];
      };
      Service = {
        ExecStart = "${pkgs.writeShellScript "kef-pipe" ''
          set -u
          PIPE="$HOME/.local/share/owntone/kef.pipe"
          # Wait for the sink; pipewire may still be settling after a switch.
          for _ in $(seq 1 30); do
            pactl list sinks short 2>/dev/null | grep -qE '^[0-9]+[[:space:]]+kef[[:space:]]' && break
            sleep 1
          done
          # pw-record, not parec: `pactl set-default-sink` drags monitor-capture
          # streams onto the NEW default's monitor, so parec --device=kef.monitor
          # silently started feeding the KEF whatever went to the HDMI output.
          # target + stream.capture.sink pins the monitor; node.dont-reconnect
          # makes a forced move kill the stream instead (Restart=always reattaches).
          exec pw-record --target kef \
            -P '{ stream.capture.sink = true node.dont-reconnect = true }' \
            --format s16 --rate 44100 --channels 2 --raw - > "$PIPE"
        ''}";
        Restart = "always";
        RestartSec = 3;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # Reapplies the host's ufw rules if they have drifted (rebuilt box, `ufw
    # reset`). Best-effort: sudo is passwordless only while the YubiKey is
    # inserted, so without it this just logs what is missing. Failure is not
    # fatal - the only symptom of a missing rule is AirPlay not connecting.
    { ufw-rules = {
      Unit = {
        Description = "Ensure this host's ufw rules are present";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${config.home.homeDirectory}/nix/hosts/linux/omarchy/files/ufw-rules.sh --ensure";
        # A missing rule is a warning, not a failed boot.
        SuccessExitStatus = [ 0 1 ];
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # The KEF's standby timer counts SILENCE, not absence of a stream, and its
    # API refuses writes to settings:/kef/host/standbyMode ("Forbidden") — that
    # is a KEF Connect app setting. So the permanently-open AirPlay session does
    # NOT keep it awake: after ~30 min of quiet it sleeps and the next track
    # plays into a sleeping speaker. This wakes it when real audio appears,
    # rather than defeating standby with inaudible noise and keeping the speaker
    # powered 24/7. Set standby to Never in the app if you would rather it never
    # sleep; this service then simply never fires.
    { kef-wake = {
      Unit = {
        Description = "Wake the KEF when audio starts, and re-establish AirPlay";
        After = [ "owntone.service" "pipewire.service" ];
        BindsTo = [ "pipewire.service" ];
      };
      Service = {
        ExecStart = "${config.home.homeDirectory}/nix/hosts/linux/omarchy/files/kef-wake.sh";
        Restart = "always";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # claude-remote-control: keep this machine reachable as a Claude Code
    # "environment", so the phone and claude.ai can CREATE sessions here rather
    # than only driving ones already started at the terminal. Dispatch, via the
    # Desktop app, is the other route; this one needs no GUI.
    #
    # A long-running server: it holds one pre-created session and spawns more
    # on demand up to --capacity (32 by default).
    #
    # StandardOutput=null is NOT laziness: remote-control renders a live TUI and
    # repaints it about once a second even with no terminal attached (~1.2 MB of
    # ANSI escapes per hour, measured 2026-09-03). Journalling that buries every
    # other unit. Real failures still reach the journal via stderr.
    #
    # ExecStart is the mise SHIM for the same reason cli-proxy-api's is — the
    # ~/.local/bin stub runs `mise use -g` first and exits non-zero when the
    # network is not up yet, which would fail the unit on a cold boot.
    { claude-remote-control = {
      Unit = {
        Description = "Claude Code Remote Control server (this host as an environment)";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        ExecStart = "%h/.local/share/mise/shims/claude remote-control --name omarchy-rc";
        WorkingDirectory = "%h";
        Restart = "always";
        RestartSec = 10;
        StandardOutput = "null";
        StandardError = "journal";
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # brscan-skey: watch the DS-740D's Start button, scan-to-PDF on press. Runs
    # in the graphical session (as the user — the udev rule grants USB access) so
    # the action writes to ~/scans. The daemon reads /opt/brother/scanner/
    # brscan-skey (symlinked to the store — one-time root step in home.packages).
    { brscan-skey = {
      Unit = {
        Description = "Brother DS-740D scan-key button watcher";
        After = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "/opt/brother/scanner/brscan-skey/brscan-skey-exe";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    }; }
    # mail-bridge: loopback IMAP bridge for the UVA mailbox, so aerc (and
    # anything else that speaks IMAP) can read and write work mail. Native IMAP
    # against that tenant is foreclosed — third-party OAuth consent is
    # admin-gated, first-party client-id borrowing fails AADSTS65002 — so this
    # daemon translates IMAP to Microsoft Graph. Long-running, so no timer.
    #
    # Auth is brokered: the bridge shells out to ortie for a Graph access token,
    # which ortie mints from the stored refresh token and refreshes by itself
    # (same broker and same grant as himalaya's msgraph backend above). Nothing
    # here depends on a browser, a signed-in web tab, or a desktop session.
    #
    # Built from the mail-bridge-src flake input (modules/shared/mail-bridge.nix),
    # so this runs a lock-pinned store path, not the ~/projects working tree.
    # The send half is `mail-bridge sendmail`, invoked by aerc's `outgoing`, not
    # by this service.
    #
    # SECURITY: binds 127.0.0.1:1143 and accepts ANY LOGIN credentials — the
    # real credential is the Graph token the process holds. startImapd refuses
    # to bind anything but loopback, so this cannot accidentally be exposed.
    # It also hosts the Graph receiver on 127.0.0.1:8787, the one port the
    # tunnel reaches; every notification must carry the clientState secret.
    { mail-bridge = {
      Unit = {
        Description = "mail-bridge — loopback IMAP bridge for the UVA mailbox";
        # agenix.service for the clientState EnvironmentFile: systemd reads it
        # before ExecStartPre, so it must be on disk when the unit is spawned
        # (the receiver unit lost that race once, 2026-09-02). Deliberately not
        # tied to the graphical session: the bridge must serve mail on a
        # headless boot or over SSH too.
        After = [ "network-online.target" "agenix.service" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        Type = "simple";
        # ABSOLUTE store path, not a bare `ortie`: a systemd user unit gets no
        # useful PATH. The bridge spawns this command per token fetch and takes
        # stdout as the bearer; ortie's auto-refresh owns renewal.
        #
        # The surrounding double quotes are load-bearing. systemd splits an
        # unquoted Environment= on whitespace and treats each field as its own
        # assignment, so `-a msgraph token show` would be dropped with only an
        # "Invalid environment assignment" log line and the bridge would spawn
        # a bare `ortie` — verified with systemd-analyze verify.
        Environment = [
          ''"MAIL_BRIDGE_TOKEN_CMD=${lib.getExe pkgs.ortie} -a msgraph token show"''
        ];
        # The binary is self-contained (bun runtime embedded), so it needs no
        # PATH or working directory of its own.
        # The Graph change-notification receiver runs in-process (see
        # graphWebhookStandalone on the work account): a notification brings
        # INBOX up to date here, then runs the guarded `mbsync work`. The
        # clientState secret comes by EnvironmentFile, never argv.
        EnvironmentFile = "%h/.config/mail-bridge/graph-client-state.env";
        ExecStart =
          let w = config.services.mail-bridge.accounts.work; in
          "${pkgs.mail-bridge}/bin/mail-bridge imapd "
          + "--account ehu@law.virginia.edu "
          # Capped at the pre-0.11 window: full-mailbox serving shipped against
          # docs/investigations/2026-09-09_full-mailboxes.md's "do not deploy"
          # (open silent-miss findings in the sync seam), and expanding a folder
          # renumbers it, which mbsync cannot recover from. Narrowing keeps
          # UIDVALIDITY (checked 2026-11-04). Lift only after that review.
          + "--window 1000 "
          + "--notification-url ${w.graphWebhookUrl} "
          + "--webhook-port ${toString w.graphWebhookPort} "
          + ''--refresh-command "${w.refreshCommand}"'';
        # A revoked or unbootstrapped grant makes startup fail; back off rather
        # than spin, and give up for a while instead of hammering Graph.
        Restart = "on-failure";
        RestartSec = 30;
      };
      # Enabled only while Work is in live mode. Port 1143 has exactly one
      # owner: switching services.mail-bridge.accounts.work.mode to "archive"
      # disables this unit in the same generation that enables the archive
      # listener, so the two can never race for the bind.
      Install.WantedBy =
        lib.optionals (config.services.mail-bridge.accounts.work.mode == "live") [ "default.target" ];
    }; }
    # mbsync-pull: one-way pull of both mailboxes into ~/areas/mail. REPLACES
    # the mail-bridge-archive-cycle-{work,personal} timers, which are stopped
    # and disabled — the Maildir is the archive now, and himalaya's -local
    # accounts read it directly.
    #
    # Oneshot driven by mbsync-pull.timer; nothing about it is long-running.
    # The config it reads is ~/.mbsyncrc (home.file above), pull-only on both
    # channels, so this unit cannot alter anything on Graph or Gmail.
    # The Gmail Pub/Sub subscriber (services.mail-bridge.accounts.personal) runs
    # the personal mbsync channel, which authenticates with XOAUTH2 -- a plugin
    # cyrus-sasl finds only through SASL_PATH. Read from mbsync-pull rather than
    # restated; the module's token Environment merges with this list.
    { mail-bridge-gmail-push-personal.Service.Environment =
        config.systemd.user.services.mbsync-pull.Service.Environment; }
    { neverest-calendar = {
      Unit = {
        Description = "neverest — one-way sync of the work and Gmail calendars into the pimdir store (carillon reminders)";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pkgs.neverest} sync --init";
      };
    }; }
    # mail-bridge-pimdir-{work,personal}: the default aerc tabs. Loopback IMAP
    # over the neverest mail store, writes queued into the store for
    # neverest-mail-sync to push. No token: the provider touches only the
    # store and neverest does the network side. StateDirectory makes the
    # UID-map directory.
    (lib.mkMerge (lib.mapAttrsToList (acct: port: {
      "mail-bridge-pimdir-${acct}" = {
        Unit = {
          Description = "mail-bridge pimdir IMAP for ${acct} (127.0.0.1:${toString port})";
          After = [ "network-online.target" ];
          Wants = [ "network-online.target" ];
        };
        Service = {
          Type = "simple";
          StateDirectory = "mail-bridge-pimdir";
          ExecStart = "${pkgs.mail-bridge-pimdir}/bin/mail-bridge imapd --provider pimdir "
            + "--pimdir ${neverestMailStore} --account ${acct} --port ${toString port} "
            + "--db ${mailBridgePimdirDb acct} "
            + "--views ${pkgs.mail-bridge-pimdir}/share/mail-bridge/views/${acct}.json "
            + "--pimdir-writes seen,flagged,move,expunge,append";
          Restart = "on-failure";
          RestartSec = 10;
        };
        Install.WantedBy = [ "default.target" ];
      };
    }) { work = 1146; personal = 1147; }))
    { neverest-mail-sync = {
      Unit = {
        Description = "neverest — two-way mail sync into the store mail-bridge-pimdir serves";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${neverestMailSync}";
      };
    }; }
    # One account, started by that account's push path (pushRefreshWithPimdir).
    # Same script, so same lock: concurrent runs coalesce through its markers.
    { "neverest-mail-sync@" = {
      Unit = {
        Description = "neverest — two-way mail sync of %i into the store mail-bridge-pimdir serves (push)";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${neverestMailSync} %i";
      };
    }; }
    { mbsync-pull = {
      Unit = {
        Description = "mbsync — pull both mailboxes into ~/areas/mail, push flag changes";
        # Work goes through the loopback bridge, so that unit has to be up;
        # personal goes to Gmail, so the network does. `Wants` rather than
        # `Requires`: one channel being unreachable should not cancel the other.
        After = [ "network-online.target" "mail-bridge.service" ];
        Wants = [ "network-online.target" "mail-bridge.service" ];
        # A switch must not stop a pull mid-run or wait on it: sd-switch's
        # 120 s job wait is shorter than a pull, so a restart fails the
        # activation. The next timer tick runs the new unit.
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "oneshot";
        # cyrus-sasl only loads mechanism plugins from SASL_PATH, and the
        # library mbsync links against ships no XOAUTH2 — without this the
        # personal channel fails with "No worthy mechs found". The .so lives in
        # <pkg>/lib/sasl2.
        #
        # SASL_PATH REPLACES the built-in search path rather than extending it,
        # so the stock plugin directory has to be named too (colon-separated):
        # the work channel authenticates to mail-bridge's loopback IMAP with
        # PLAIN, and pointing SASL_PATH at xoauth2 alone breaks that channel
        # with the same "No worthy mechs found" the personal one had.
        Environment = [
          ("SASL_PATH=${pkgs.cyrus_sasl.out}/lib/sasl2"
            + ":${pkgs.cyrus-sasl-xoauth2}/lib/sasl2")
        ];
        # mbsync will not create a MaildirStore's Path for itself — it fails
        # with "No such file or directory" — so make both roots first. The
        # per-folder cur/new/tmp trees are `Create Near`'s job.
        ExecStartPre =
          "${pkgs.coreutils}/bin/mkdir -p /home/eh/areas/mail/work /home/eh/areas/mail/personal";
        # The guard locks each account on its own (`.mbsync-<account>.lock`), so
        # a slow Gmail pull no longer skips Work's tick; an account whose pull is
        # still running is skipped (exit 0) rather than queued behind the timer.
        # Each pull holds `.mbsync.lock` SHARED until it is indexed, which is
        # what the taggers below wait on exclusively.
        ExecStart =
          "${pkgs.python3}/bin/python3 ${./files/mbsync-guarded.py} "
          + "${pkgs.isync}/bin/mbsync %h/.mbsyncrc ${pkgs.notmuch}/bin/notmuch mail";
        # INDEX, then TAG, and in that order: the tagger addresses messages by
        # `id:`, so a message notmuch has not indexed yet cannot be tagged.
        #
        # Both are ExecStartPost rather than part of the guarded command, so a
        # skipped tick (the guard skips an account whose pull is still running) still
        # re-indexes and re-tags what the PREVIOUS run pulled. The taggers WAIT
        # for the lock: a tag write between an mbsync rename and its `notmuch
        # new` rewrites the file from a stale `unread` tag, stripping Seen.
        #
        # `-` prefix on the tagger: a failure there costs the sidebar's
        # Focused/Other rows until the next tick, and must not mark the pull
        # itself failed -- the mail is already on disk by then.
        ExecStartPost = [
          "${pkgs.notmuch}/bin/notmuch new --quiet"
          ("-${pkgs.util-linux}/bin/flock -w 120 /home/eh/areas/mail/.mbsync.lock "
            + "${pkgs.python3}/bin/python3 ${./files/notmuch-tag-bridge.py}")
          # Personal's half of the same idea, and a different source: Work's
          # verdicts come from mail-bridge's UID map, Gmail's from a server-side
          # search. Also `-`: a failed tagging costs the split-inbox rows until
          # the next tick and must not fail the pull.
          ("-${pkgs.util-linux}/bin/flock -w 120 /home/eh/areas/mail/.mbsync.lock "
            + "${pkgs.python3}/bin/python3 ${./files/notmuch-tag-gmail.py}")
        ];
        # A transient network fault or an unrefreshed token should retry on the
        # next tick, not immediately; the timer is the retry loop, so no
        # Restart= here (oneshot units driven by a timer must not respawn).
        TimeoutStartSec = "15min";
      };
      # No Install.WantedBy — the timer is what pulls this in, and per the
      # brief nothing is enabled or started in this generation.
    }; }
    # carillon: desktop notification on new mail. Replaces the retired
    # aercMailNotify hook; config is xdg.configFile."carillon/config.toml".
    { carillon = {
      Unit = {
        Description = "carillon — desktop notification on new mail (personal Gmail, work Graph)";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        # Debug for carillon's own target only: a failed Graph or Gmail round is
        # logged at debug and was otherwise invisible ("msgraph round failed,
        # reconnecting"). Dependencies stay at the default.
        Environment = [ "RUST_LOG=carillon=debug" ];
        ExecStart = "${lib.getExe pkgs.carillon} watch";
        Restart = "on-failure";
        RestartSec = 30;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # ydotoold: virtual uinput device daemon that `ydotool` talks to over
    # %t/.ydotool_socket. Runs as the user (not root) — /dev/uinput is reachable
    # because `eh` is in the `input` group (the same grant ydotoold relies on). This
    # is the input-synthesis half of the native Wayland "computer use" loop (see
    # the linux-computer-use skill): grim = screenshot (see), hyprctl = window /
    # system control, ydotool = keyboard + mouse (act). Client socket path is
    # exported via home.sessionVariables.YDOTOOL_SOCKET above.
    { ydotoold = {
      Unit = {
        Description = "ydotoold — uinput virtual device daemon for ydotool";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${pkgs.ydotool}/bin/ydotoold --socket-path=%t/.ydotool_socket";
        Restart = "on-failure";
        RestartSec = 2;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    }; }
    # obsidian-sync: Obsidian Sync for ~/notes via obsidian-headless, so the vault
    # syncs whether or not the Obsidian app is open (the app's Sync core plugin is
    # OFF here; never run both on one folder). Same client as the Android devices.
    # Installed with npm under a pinned Node 22 (better-sqlite3 is a native module,
    # so runtime and install Node must share an ABI):
    #   cd ~/.local/share/obsidian-headless && nix shell nixpkgs#nodejs_22 -c npm i obsidian-headless@0.0.14
    # Login and `sync-setup --path ~/notes` are one-time and stateful (~/.config/obsidian-headless).
    { obsidian-sync = {
      Unit = {
        Description = "Obsidian Sync (headless) for ~/notes";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        ExecStart = "${pkgs.nodejs_22}/bin/node %h/.local/share/obsidian-headless/node_modules/obsidian-headless/cli.js sync --continuous --path %h/notes";
        Restart = "always";
        RestartSec = 30;
      };
      Install.WantedBy = [ "default.target" ];
    }; }
    # joycon-pad: Bluetooth Joy-Con (L) as a macro pad — stick→pointer,
    # ZL→voxtype dictation, SL/SR→tab switch, Capture-hold→Alt-Tab. Reads the
    # hid-nintendo evdev node + drives ydotool/voxtype; `input` group grants
    # /dev/input + rumble. Config is stow-linked at ~/.config/joycon-pad/config.toml
    # (dotfiles), which the daemon prefers over its packaged default. --wait lets
    # the service start before the Joy-Con connects and bind it on (re)connect.
    # One-time pairing fix (ClassicBondedOnly=false) is manual — see the repo.
    { joycon-pad = {
      Unit = {
        Description = "joycon-pad — Joy-Con macro pad for voxtype";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" "bluetooth.target" ];
      };
      Service = {
        Type = "simple";
        # voxtype is shelled out to by bare name and is an Arch system package,
        # not a nix one — hence the literal /usr/bin on this PATH. ydotool is
        # also on the wrapper's PATH but listed here too. YDOTOOL_SOCKET matches
        # ydotoold. (limux used to be on this PATH for the SL/SR tab binds; the
        # daemon's own config decides what those keys send now — see the repo.)
        Environment = [
          "YDOTOOL_SOCKET=%t/.ydotool_socket"
          "PATH=${lib.makeBinPath [ pkgs.ydotool ]}:/usr/bin"
        ];
        ExecStart = "${pkgs.joycon-pad}/bin/joycon-pad --wait 3600";
        # Restart=always, NOT on-failure: on device loss (Joy-Con powers off or
        # drops) the daemon's read loop logs "device read error (ENODEV)" and
        # exits 0 — a clean exit, which on-failure ignores, leaving the pad dead
        # until a manual restart. --wait is a startup-only acquire loop, so the
        # restart is what re-enters it: systemd respawns after 3s and the daemon
        # polls once a second for up to an hour, binding the new event node when
        # the Joy-Con comes back. No busy-loop risk — --wait 3600 blocks for an
        # hour before giving up, so a dead device costs ~1 respawn/hour.
        Restart = "always";
        RestartSec = 3;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    }; }
    # Superwhisper dictation daemon (modules/linux/superwhisper.nix): the vendor
    # install.sh's unit, minus its 6-hourly superwhisper-update.timer, since the
    # version is pinned in nix. Binds live in its generated shortcuts.lua —
    # `superwhisper shortcuts show|set`. Its default hold-Right-Alt is a no-op
    # on Omarchy 4.0.x: the generator leaves Right Alt to Omarchy's dictation
    # routing, which this Omarchy lacks (no omarchy-default-dictation).
    # Conflicts= is the vendor's, against a dev install.
    { superwhisper = {
      Unit = {
        Description = "Superwhisper dictation";
        After = [ "graphical-session.target" "pipewire.service" ];
        PartOf = [ "graphical-session.target" ];
        Conflicts = [ "superwhisper-dev.service" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${pkgs.superwhisper}/bin/superwhisper daemon";
        # `shortcuts apply` writes ~/.config/superwhisper/shortcuts.lua (sourced
        # from hypr/bindings.lua) with this store path baked in; regenerate it
        # when the path moves, or the binds run a GC'd bridge. Not every start:
        # each apply reloads Hyprland.
        ExecStartPost = "-${pkgs.writeShellScript "superwhisper-shortcuts" ''
          grep -qF ${pkgs.superwhisper} "''${XDG_CONFIG_HOME:-$HOME/.config}/superwhisper/shortcuts.lua" 2>/dev/null \
            || ${pkgs.superwhisper}/bin/superwhisper shortcuts apply >/dev/null
        ''}";
        ExecStopPost = [
          "${pkgs.superwhisper}/bin/superwhisper playback-restore"
          "${pkgs.superwhisper}/bin/superwhisper desktop-release"
        ];
        Restart = "on-failure";
        RestartSec = 2;
        KillMode = "control-group";
        TimeoutStopSec = 15;
        UMask = "0077";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    }; }
  ];

  # Timers for the Claude scheduled routines (see claudeRoutines).
  systemd.user.timers = lib.mkMerge [
    # 5min: a meeting added or moved shows up in the store, and so in
    # carillon's alarm queue, within one tick.
    { neverest-calendar = {
      Unit.Description = "Sync the work calendar for meeting reminders (every 5min)";
      Timer = {
        OnStartupSec = "1min";
        OnUnitActiveSec = "5min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    { neverest-mail-sync = {
      Unit.Description = "Two-way neverest mail sync for the pimdir aerc tabs (every 10min)";
      Timer = {
        OnCalendar = "*:0/10";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    { beeper-stop2end = {
      Unit.Description = "Check for Stop2End campaign texts (every 5min)";
      Timer = {
        OnStartupSec = "5min";
        OnUnitActiveSec = "5min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    # 30min, matching preview-reap: often enough that a degraded session is caught within one
    # working stretch, rare enough that the check (one unix-socket round trip) costs nothing.
    { direct-kitty-watch = {
      Unit.Description = "direct-kitty fallback watch (every 30min)";
      Timer = {
        OnStartupSec = "8min";
        OnUnitActiveSec = "30min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    # 30min: two consecutive idle checks means an abandoned preview dies within
    # an hour, which is soon enough for 5.5 GiB and slow enough that a preview
    # left open over a coffee break survives.
    { preview-reap = {
      Unit.Description = "Reap abandoned preview servers (tinymist, static, origin proxy; every 30min)";
      Timer = {
        OnStartupSec = "10min";
        OnUnitActiveSec = "30min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    (lib.mapAttrs (_: mkRoutineTimer) claudeRoutines)
    { tzupdate = {
      Unit.Description = "Re-check the timezone against current location";
      Timer = {
        OnBootSec = "2min";        # after the network is up
        OnUnitActiveSec = "1h";    # one small HTTP call; timezone changes rarely
        Persistent = true;         # catch up after a flight with the lid shut
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    # Quota exists only while the Antigravity IDE is running (its language
    # server is the only source; `agy` has no usage subcommand and starts no
    # server). The collector no-ops rather than blanking a good record when the
    # server is down, so polling on a plain interval is safe.
    { omarchy-agent-usage-antigravity = {
      Unit.Description = "Refresh the Antigravity usage record";
      Timer = {
        OnBootSec = "1min";
        # The panel's own refresh runs omarchy-agent-usage-update, which only
        # globs collectors under $OMARCHY_PATH/bin — it never reaches this one.
        # So this interval IS the tab's freshness, and at 10min the tab still
        # read "language server not running" minutes after the IDE was opened.
        # The check is a pgrep plus one local RPC, so polling it is cheap.
        OnUnitActiveSec = "2min";
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    { tmp-scratch-clean = {
      Unit.Description = "Daily ~/.tmp cleanup";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;        # catch up after the laptop was asleep
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    # 5min, the cadence the retired mail-bridge-archive-cycle timers ran at.
    # Persistent=false: a missed tick is worthless — the next pull fetches
    # everything that accumulated anyway, and catching up after a suspend would
    # only fire a redundant run at resume.
    { mbsync-pull = {
      Unit.Description = "Pull both mailboxes into ~/areas/mail (mbsync, every 5min)";
      Timer = {
        OnBootSec = "2min";        # after the network and mail-bridge are up
        OnUnitActiveSec = "5min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
    { aerc-addressbook = {
      Unit.Description = "Rebuild the aerc address book a few times a day";
      Timer = {
        OnBootSec = "3min";       # after the network and mail-bridge are up
        OnUnitActiveSec = "6h";   # matches the query path's staleness window
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    }; }
  ];

  # Superwhisper's fcitx5 addon commits dictations as input-method text (no
  # clipboard, no paste keystroke). fcitx5 loads addons only at start, so a new
  # store path takes effect after `systemctl --user restart omarchy-fcitx5`.
  xdg.dataFile."fcitx5/addon/superwhisper.conf".source =
    "${pkgs.superwhisper}/share/superwhisper/fcitx5-addon.conf";

  # Desktop entries - only the custom ones not provided by Omarchy
  xdg.desktopEntries = {
    # aerc's upstream icon replaced with Breeze's flat mail-client envelope (SVG).
    # Same name as the package's aerc.desktop, so this copy in
    # ~/.local/share/applications wins and keeps the mailto association.
    aerc = {
      name = "aerc";
      genericName = "Mail Client";
      comment = "Launches the aerc email client";
      exec = "aerc %u";
      terminal = true;
      type = "Application";
      icon = "${iconDir}/Mail Client.svg";
      categories = [ "Office" "Network" "Email" "ConsoleOnly" ];
      mimeType = [ "x-scheme-handler/mailto" ];
      settings.Keywords = "Email;Mail;IMAP;SMTP;";
    };

    # linecast's six terminal dashboards, so they are findable in the apps menu
    # (SUPER+ALT+SPACE), which reads XDG entries through Quickshell's
    # DesktopEntries. The package ships none of its own.
    #
    # Declared here rather than in dotfiles because they name
    # omarchy-launch-or-focus-tui, which exists only on this host — a stowed
    # copy would follow onto the Mac and point at nothing.
    #
    # terminal = false, deliberately: `terminal = true` has the launcher spawn a
    # fresh terminal on every activation, and these run live, so a second
    # activation should raise the window that is already open.
    # omarchy-launch-or-focus-tui does that, and is what SUPER+SHIFT+L runs too.
    linecast-weather = {
      name = "Weather";
      genericName = "linecast weather";
      comment = "Current conditions, hourly curve, 7-day forecast, air quality and alerts";
      exec = "omarchy-launch-or-focus-tui weather";
      terminal = false;
      type = "Application";
      icon = "weather-few-clouds";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;weather;forecast;terminal;";
    };

    # `sunshine` on PATH is the Sunshine streaming server, so linecast's alias is
    # dropped in its derivation (modules/shared/linecast.nix) and the dispatcher
    # is the way in. The explicit --app-id keeps focus-or-launch matching working,
    # which would otherwise key on the basename `linecast` for every subcommand.
    linecast-sunshine = {
      name = "Sunshine";
      genericName = "linecast sunshine";
      comment = "The Sun across its daily arc, day length and moon phase";
      exec = "omarchy-launch-or-focus-tui --app-id=org.omarchy.linecast-sunshine linecast sunshine";
      terminal = false;
      type = "Application";
      icon = "weather-clear";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;sun;solar;terminal;";
    };

    linecast-moon = {
      name = "Moon";
      genericName = "linecast moon";
      comment = "Lunar disc, illumination, rise and set, next full and new moons";
      exec = "omarchy-launch-or-focus-tui moon";
      terminal = false;
      type = "Application";
      icon = "weather-clear-night";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;moon;lunar;terminal;";
    };

    linecast-tides = {
      name = "Tides";
      genericName = "linecast tides";
      comment = "Sunlight-shaded tide curve, water level, high and low times";
      exec = "omarchy-launch-or-focus-tui tides";
      terminal = false;
      type = "Application";
      icon = "weather-showers";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;tide;noaa;terminal;";
    };

    linecast-radar = {
      name = "Radar";
      genericName = "linecast radar";
      comment = "Animated worldwide radar and satellite, warnings, temperature and wind";
      exec = "omarchy-launch-or-focus-tui radar";
      terminal = false;
      type = "Application";
      icon = "weather-storm";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;radar;satellite;terminal;";
    };

    linecast-maps = {
      name = "Maps";
      genericName = "linecast maps";
      comment = "Vector streets, terrain and bathymetry, place search and directions";
      exec = "omarchy-launch-or-focus-tui maps";
      terminal = false;
      type = "Application";
      icon = "mark-location";
      categories = [ "Utility" "ConsoleOnly" ];
      settings.Keywords = "linecast;map;terrain;terminal;";
    };

    opencode = {
      name = "OpenCode";
      comment = "The open source AI coding agent";
      # TUI: needs a terminal like the docker/scanner entries below, or the
      # launcher spawns it with no tty and it exits instantly. Bare `opencode`
      # (not ${pkgs.opencode}) so the launcher gets the same mise-managed build
      # as the shell — see packages.nix.
      exec = "xdg-terminal-exec --app-id=TUI.tile -e opencode";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/OpenCode.svg";
      categories = [ "Development" "IDE" ];
      startupNotify = true;
    };

    docker = {
      name = "Docker";
      comment = "Docker container management";
      exec = "xdg-terminal-exec --app-id=TUI.tile -e lazydocker";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/Docker.svg";
      startupNotify = true;
    };

    # Morgen as a Chromium PWA (web.morgen.so) rather than the native tarball at
    # ~/.local/opt/Morgen — no per-machine binary to maintain. Trade-off: the PWA
    # can't register the morgen:// scheme or handle .ics files, so mimeType is
    # dropped (the native app was the only thing that could claim those).
    # launch-or-focus (not plain launch): these web apps have single-instance
    # behaviour on the shared profile — a second launch would open a duplicate
    # tab that Morgen shows as "inactive". Matching on the window class/title
    # ("morgen") focuses the existing window instead.
    morgen = {
      name = "Morgen";
      comment = "Calendar and Tasks";
      exec = "omarchy-launch-or-focus-webapp morgen https://web.morgen.so";
      terminal = false;
      type = "Application";
      icon = "${morgenIcon}";
      categories = [ "Utility" ];
    };

    # Superwhisper: the vendor installer's two entries. The id must be
    # reverse-DNS (GNOME refuses global shortcuts otherwise) and matches the
    # settings window's app_id. Exec opens Omarchy's settings window.
    "com.superwhisper.Superwhisper" = {
      name = "Superwhisper";
      comment = "Fast local and cloud dictation";
      exec = "superwhisper settings --window";
      icon = "superwhisper";
      terminal = false;
      categories = [ "Utility" "Accessibility" ];
      settings.StartupWMClass = "com.superwhisper.Superwhisper";
    };
    # Herdr desktop app: the vendor installer's entry.
    herdr-app = {
      name = "Herdr";
      comment = "Terminals and coding agents that keep running";
      exec = "herdr-app";
      icon = "herdr-app";
      terminal = false;
      categories = [ "Development" ];
      settings.StartupWMClass = "herdr-app";
    };
    superwhisper-url = {
      name = "Superwhisper License Activation";
      exec = "superwhisper open-url %u";
      icon = "superwhisper";
      terminal = false;
      noDisplay = true;
      mimeType = [ "x-scheme-handler/superwhisper" ];
    };

    beepertexts = {
      name = "Beeper";
      comment = "Beeper messaging app";
      exec = "beeper %U";
      terminal = false;
      type = "Application";
      icon = "beeper";
      categories = [ "Network" ];
      mimeType = [ "x-scheme-handler/beeper" ];
    };

    # hylo PDF reader (gh:edwinhu/hylo). Declared here rather than taken from
    # the AppImage's bundled .desktop so Exec points at the nixGL-wrapped `hylo`
    # on PATH and passes a local path with %f — the main process resolves the
    # opened file from argv via existsSync, so a file:// URI from %U would miss.
    # StartupWMClass=hylo matches the Electron window's app_id for Hyprland
    # window association. Made the default application/pdf handler by the
    # `xdg-mime default` line (mimeapps.list is a plain file here, not
    # home-managed, so this only rewrites the one association).
    hylo = {
      name = "hylo";
      genericName = "PDF Reader";
      comment = "PDF reader with persistent highlights and Readwise sync";
      exec = "hylo %f";
      terminal = false;
      type = "Application";
      icon = "hylo";
      categories = [ "Office" "Viewer" ];
      mimeType = [ "application/pdf" ];
      startupNotify = true;
      settings.StartupWMClass = "hylo";
    };

    # LSEG Workspace as a Chromium app on the shared Default profile, same shape
    # as morgen above: one browser process, so the browser-wide :9222 from
    # chromium-flags.conf already covers it and lseg tooling can drive the live
    # session with no per-app profile and no re-login.
    #
    # Window pattern is "refinitiv", NOT "lseg". omarchy-launch-or-focus matches
    # \bPATTERN\b case-insensitively against the Hyprland class or title, and the
    # class Chromium gives this window is
    #   chrome-workspace.refinitiv.com__web-Default
    # which contains no "lseg" at all — the obvious pattern silently never
    # matches, so every launch would open a duplicate instead of focusing.
    # Verified by launching it and reading hyprctl clients. "workspace" also
    # matches but is too generic (it would catch unrelated window titles).
    #
    # The unsupported-browser banner is hidden by a Tampermonkey userscript:
    #   https://gist.github.com/edwinhu/14c99c2fba85dc519b837c6281506332
    #
    # Deliberately NOT tracked here. nix installs Tampermonkey (forcelist policy
    # below) but cannot install a *script* into it — Tampermonkey keeps those in
    # its own extension LevelDB, with no symlink or declarative path in. A
    # .user.js in this repo would be the one file nix stores but never applies,
    # and would still need a manual import. The gist carries @updateURL, so it
    # installs once per machine and self-updates thereafter — the same pattern as
    # the VitalSource->Readwise script, which survived a machine migration
    # untouched precisely because it lived in a gist rather than a config repo.
    lseg-workspace = {
      name = "LSEG Workspace";
      comment = "LSEG Workspace Web (Refinitiv Eikon)";
      exec = "omarchy-launch-or-focus-webapp refinitiv https://workspace.refinitiv.com/web";
      terminal = false;
      type = "Application";
      icon = "${iconDir}/LSEG Workspace.png";
      categories = [ "Office" "Finance" ];
      startupNotify = true;
    };

    # Makes tel: links open Google Voice instead of Zoom. `exec` must be the
    # STORE PATH, not a bare `tel-gvoice`: GLib treats a desktop entry whose Exec
    # binary it cannot resolve as NOT INSTALLED and silently ignores the handler
    # (`gio mime x-scheme-handler/tel` then reports no default at all, and the
    # click falls through to a plain browser window).
    #
    # tel-gvoice pins --profile-directory. Chromium here has three profiles
    # (Default=Personal, Profile 1=UVA, Profile 2=NYU); launched without it the
    # profile picker appears AND the --app request is discarded, so you pick a
    # profile and get an empty window.
    #
    # The association itself is set by the `xdg-mime default` activation below —
    # ~/.config/mimeapps.list is a plain file here, not home-managed, so only
    # that one line is rewritten (same approach as hylo/application-pdf).
    google-voice = {
      name = "Google Voice";
      comment = "Place calls via Google Voice";
      exec = "${telGvoice}/bin/tel-gvoice %u";
      terminal = false;
      type = "Application";
      icon = "${iconDir}/Google Voice.svg";
      categories = [ "Network" "Telephony" ];
      mimeType = [ "x-scheme-handler/tel" ];
      startupNotify = true;
    };

    # Google Fi calling in the browser (Messages for web), and the tel: handler
    # since 2026-11-24 (tel-fi fills the dialer; Enter places the call). Launched
    # with no argument it just opens the dialer. Google Voice above stays
    # installed as an alternative handler.
    google-fi-calls = {
      name = "Google Fi Calls";
      comment = "Place calls on the Google Fi number via Messages for web";
      exec = "${telFi}/bin/tel-fi %u";
      terminal = false;
      type = "Application";
      icon = "${iconDir}/Google Fi.svg";
      categories = [ "Network" "Telephony" ];
      mimeType = [ "x-scheme-handler/tel" ];
      startupNotify = true;
    };

    # tsui (Tailscale TUI) in a floating terminal. Full store path because sudo
    # resets PATH and won't find the user nix-profile bin. Packaged from the
    # neuralink/tsui release (modules/shared/tsui.nix); needs passwordless sudo
    # for tsui or it'll prompt in the terminal.
    tailscale = {
      name = "Tailscale";
      comment = "Tailscale VPN";
      exec = "xdg-terminal-exec --app-id=TUI.float -e sudo ${pkgs.tsui}/bin/tsui";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/Tailscale.svg";
      startupNotify = true;
    };

    tailscale-admin = {
      name = "Tailscale Admin Console";
      comment = "Tailscale Admin Console";
      exec = "omarchy-launch-webapp https://login.tailscale.com/admin/machines";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/Tailscale Admin Console.png";
      startupNotify = true;
    };

    youtube-music = {
      name = "YouTube Music";
      comment = "YouTube Music";
      exec = "omarchy-launch-webapp https://music.youtube.com";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/YouTube Music.png";
      startupNotify = true;
    };

    readwise-reader = {
      name = "Readwise Reader";
      comment = "Readwise Reader";
      exec = "omarchy-launch-webapp https://read.readwise.io/";
      terminal = false;
      type = "Application";
      # Absolute path to the staged PNG (deployed above at line ~403). The bare
      # name "readwise-reader" resolved to nothing — no such themed icon exists,
      # and the file is "Readwise Reader.png" (with a space) under applications/
      # icons, not an icon-theme dir. Match the other web-apps (YouTube Music, etc).
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/Readwise Reader.png";
      startupNotify = true;
    };

    calculator = {
      name = "Calculator (Numr)";
      comment = "Numr - vim-style calculator";
      exec = "xdg-terminal-exec --app-id=TUI.float -e ${pkgs.numr}/bin/numr";
      terminal = false;
      type = "Application";
      icon = "${config.home.homeDirectory}/.local/share/applications/icons/Calculator.svg";
      startupNotify = true;
    };

  };
}
