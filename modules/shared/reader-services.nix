# Cross-platform reader services: chrome-cdp + readwise-reader-tools (+ its
# cloudflared tunnel) + the paperpile→readwise sync + the crumb session refresh
# timer (Linux only — it borrows from the everyday browser on CDP :9222) + the
# saver's egress (Linux only): cdp-gate and the Proton wireproxy tunnel behind it.
#
# ONE module, TWO backends. On Linux (home-manager on omarchy/alarm) it emits
# systemd *user* services + a timer (and, where readwise is enabled, the
# cloudflared tunnel that fronts the webhook + its agenix creds); on macOS
# (home-manager inside nix-darwin) it emits launchd *agents*. The service bodies are thin wrappers around the
# platform-aware CLIs/scripts that already live in the repos
# (~/projects/chrome-cdp, ~/projects/readwise-reader-tools): those handle the
# chromium-vs-Chrome binary, headless mode, XDG isolation, and the agenix
# secrets dir, so this module only has to invoke them per-platform.
#
# CRITICAL EVAL PATTERN: `systemd.*` exists only on Linux home-manager and
# `launchd.*` only on Darwin. Referencing the missing one — even under
# `lib.mkIf` — is an "option does not exist" error. So we gate at the ATTRSET
# level with `lib.optionalAttrs`: the whole `systemd`/`launchd` key is absent on
# the wrong platform, so its option is never touched there.
{ config, pkgs, lib, userInfo, nix-secrets, ... }:

# Platform gate uses `userInfo.system` (a plain string from specialArgs), NOT
# `pkgs.stdenv.is*`. Whether the top-level `systemd`/`launchd` key exists decides
# the module's freeform type; if that decision reads `pkgs`, the module system
# must resolve `_module.args.pkgs` (→ config → options) before it can compute the
# option set → infinite recursion. `userInfo.system` is available in the module
# fixpoint without forcing config, so it breaks that cycle.
let
  isLinux = lib.hasSuffix "linux" userInfo.system;
  isDarwin = lib.hasSuffix "darwin" userInfo.system;

  # WHICH services run is decided per-computer in the host config files, via the
  # options.readerServices toggles defined below — NOT hardcoded here. omarchy
  # sets enableReadwise + enableChromeCdp; the Mac sets enableChromeCdp only
  # (readwise webhook+sweep run on the always-on primary ONLY, else a second
  # sweep double-saves and its webhook fights the Cloudflare tunnel). Defaults
  # are false, so a host that imports this module but toggles nothing gets nothing.
  cfg = config.readerServices;

  home = config.home.homeDirectory;

  # ---- shared constants (mirror the local systemd units + the repo plists) ----
  cdpPort = "9250";
  cdpUrl = "http://localhost:${cdpPort}";
  webhookPort = "8000";
  sweepInterval = 3 * 60 * 60; # 3h == 10800s (matches launchd StartInterval)

  chromeCdpBin = "${home}/.local/bin/chrome-cdp"; # symlink -> repo bin/chrome-cdp
  cdpGateBin = "${home}/projects/chrome-cdp/bin/cdp-gate";

  # ---- Proton egress for the saver (Linux): cdp-gate :9251 -> wireproxy SOCKS5 :1082 ----
  # The agenix secret is the whole Proton wg-quick .conf; wireproxy pulls it in with WGConfig,
  # so the store-side config holds a path only. wireproxy does not expand ${XDG_RUNTIME_DIR},
  # so the secret gets an absolute path; agenix's default symlink=true keeps the decrypted key
  # on tmpfs and puts only a link here. Declared only when the .age exists (one missing file
  # fails every agenix secret); without it wireproxy cannot start and walled hosts get 502.
  hasWgSecret = builtins.pathExists "${nix-secrets}/proton-wg-cdp-saver.age";
  wgSecretPath = "${config.xdg.configHome}/wireproxy/proton-wg-cdp-saver.conf";
  wireproxyConf = "${config.xdg.configHome}/wireproxy/proton.conf";
  readwiseDir = "${home}/projects/readwise-reader-tools";
  sweepScript = "${readwiseDir}/scripts/sweep.sh";
  envFile = "${readwiseDir}/.env"; # 0600, agenix-sourced, gitignored — never committed
  logDir = "${home}/.local/log";
  readwiseLogDir = "${readwiseDir}/logs";

  # chrome-cdp watchdog (Linux). The service's Restart=on-failure only catches
  # process EXIT, not "process alive but CDP socket wedged" (chromium came up
  # without --remote-debugging-port, or the tab host hung). This probes the HTTP
  # endpoint and restarts the service when it can't be reached — the Linux
  # analogue of the repo's launchd-only bin/chrome-cdp-watchdog. `systemctl`
  # resolves from /usr/bin via the unit's PATH (linuxPath).
  cdpWatchdogScript = pkgs.writeShellScript "chrome-cdp-watchdog" ''
    set -u
    # No desktop session -> chrome-cdp is intentionally down; don't fight it.
    systemctl --user is-active --quiet graphical-session.target || exit 0
    if ${pkgs.curl}/bin/curl -sf --max-time 5 "${cdpUrl}/json/version" >/dev/null 2>&1; then
      exit 0  # healthy — silent, so the log stays quiet
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) chrome-cdp-watchdog: CDP probe failed (${cdpUrl}/json/version); restarting chrome-cdp.service" >&2
    # NOT `|| true`: the restart IS this watchdog's purpose. If chrome-cdp is
    # wedged or has tripped its StartLimitBurst, masking the failure means the
    # watchdog logs "restarting", exits 0, and records success every 2 minutes
    # while CDP stays down.
    if ! systemctl --user restart chrome-cdp.service; then
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) chrome-cdp-watchdog: restart of chrome-cdp.service FAILED" >&2
      exit 1
    fi
  '';

  # chrome-cdp clean stop (Linux). The browser process self-registers into its own
  # app-org.chromium.Chromium-*.scope and so leaves the service cgroup, while every
  # helper (zygotes, gpu-process, network service, renderers) stays in it. systemd's
  # cgroup kill therefore reaches the children but NOT the browser, which then fails
  # to respawn the GPU process through the dead zygote and CHECK-crashes ("FATAL …
  # GPU process isn't usable. Goodbye.", SIGTRAP + a 21MB core) on every single stop.
  # KillMode/KillSignal can't help — systemd has no handle on that PID. TERM the
  # browser first and wait for it; the helpers then exit as its children, and the
  # daemon wrapper's `wait` returns 0.
  cdpStopScript = pkgs.writeShellScript "chrome-cdp-stop" ''
    set -u
    profile="${home}/.config/chrome-cdp"
    for pid in $(${pkgs.procps}/bin/pgrep -f -- "--user-data-dir=$profile" 2>/dev/null); do
      # Every helper carries --type=; the browser is the one process that doesn't.
      ${pkgs.coreutils}/bin/tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -q -- '--type=' && continue
      kill -TERM "$pid" 2>/dev/null || true
      for _ in {1..100}; do
        kill -0 "$pid" 2>/dev/null || break
        ${pkgs.coreutils}/bin/sleep 0.1
      done
    done
    exit 0
  '';

  # crumb session refresh (Linux). Google rotates __Secure-*PSIDTS only for a real
  # browser session, so the jar goes stale on its own; `crumb refresh --all` copies
  # each app's scoped cookies out of the everyday chromium on CDP :9222 — the
  # page-state built-ins plus every app registered with `crumb add` — and exits
  # with the worst code. A 77 means that browser is itself signed out of some app —
  # no retry can fix it, so notify per app and let the unit fail. `crumb`,
  # `systemctl` and `notify-send` all resolve from the unit's PATH (linuxPath +
  # libnotify).
  crumbRefreshScript = pkgs.writeShellScript "crumb-refresh" ''
    set -u
    # No desktop session -> no everyday browser on :9222 to borrow from.
    systemctl --user is-active --quiet graphical-session.target || exit 0

    err=$(mktemp)
    trap 'rm -f "$err"' EXIT
    # stdout is one state JSON per app, which carries cookie names; only the exit
    # code is wanted here, and nothing cookie-shaped may reach the log. stderr is
    # one labelled line per failing app (never a value), kept for the log.
    crumb refresh --all >/dev/null 2>"$err"
    code=$?
    cat "$err" >&2
    if [ "$code" -eq 77 ]; then
      # A signed-out app's line is "crumb refresh <app>: Not signed in to <app>: …".
      sed -n 's/^crumb refresh \([a-z0-9_]*\): Not signed in to .*/\1/p' "$err" | while read -r app; do
        notify-send -u critical "crumb: $app signed out" \
          "crumb refresh could not borrow a live session from the browser on :9222 — run 'crumb login $app'"
      done
    fi
    exit "$code"
  '';

  # pixi (nix-profile) + user local bin + system dirs. curl/python3 live in /usr/bin.
  linuxPath = "${home}/.nix-profile/bin:${home}/.local/bin:/usr/local/bin:/usr/bin:/bin";
  darwinPath = "${home}/.nix-profile/bin:${home}/.local/bin:${home}/.pixi/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";

  pixiBin = "${home}/.nix-profile/bin/pixi";

  # ---- paperpile → readwise highlight sync (vendored single-file uv script) ----
  # Pull-based: rclone copies only PDFs modified since last run, PyMuPDF extracts
  # embedded highlights, POST to Readwise (dedup on their end). sync.py is vendored
  # under ./paperpile-readwise/ so nix is the source of truth (no Drive-hosted code).
  paperpileSync = ./paperpile-readwise/sync.py;
  # Shared runner: ensure a Readwise token is resolved, then `uv run` the store-path
  # script. Linux sets READWISE_TOKEN_FILE explicitly (agenix runtime dir); macOS
  # falls back to locating the agenix-decrypted token under /var/folders. uv + rclone
  # come from the service's PATH (linuxPath/darwinPath).
  paperpileRunner = pkgs.writeShellScript "paperpile-readwise-run" ''
    set -eu
    if [ -z "''${READWISE_TOKEN:-}" ] && [ ! -r "''${READWISE_TOKEN_FILE:-/nonexistent}" ]; then
      tf=$(find /run/user /var/folders -maxdepth 6 -name readwise-token -type f 2>/dev/null | head -1)
      [ -n "$tf" ] && export READWISE_TOKEN_FILE="$tf"
    fi
    exec uv run ${paperpileSync} "$@"
  '';
  # Both timer-driven jobs below fire at boot (paperpile's Persistent=true
  # catch-up, sweep's OnStartupSec=2min) and both died with "Temporary failure
  # in name resolution" on 2026-08-11 — the user manager reaches timers.target
  # long before DNS answers.
  #
  # `After/Wants = network-online.target` does NOT prevent this: that target is
  # a SYSTEM unit, and in the user manager it resolves to not-found, so the
  # ordering is silently inert (`systemctl --user list-units --all
  # network-online.target` shows it). This waiter is what those two lines were
  # always meant to be.
  awaitOnline = pkgs.writeShellScript "await-online" ''
    for ((i = 0; i < 60; i++)); do
      ${pkgs.curl}/bin/curl -sS --max-time 5 --head https://readwise.io/ >/dev/null 2>&1 && exit 0
      ${pkgs.coreutils}/bin/sleep 5
    done
    echo "await-online: no DNS/HTTPS after 5 minutes" >&2
    exit 1
  '';

  # webhook server: uvicorn under pixi, bound to all interfaces on :8000.
  uvicornArgs = [ "run" "uvicorn" "src.webhook:app" "--host" "0.0.0.0" "--port" webhookPort ];

  # ---- cloudflared (Cloudflare Tunnel fronting the webhook) ----
  # The named tunnel + its DNS route (webhook.eddyhu.com) already exist in the
  # Cloudflare dashboard; this host just runs it. Creds JSON is agenix-decrypted
  # to credsPath; the config is generated into the nix store so nothing loose
  # lives in ~/.cloudflared any more.
  tunnelId = "292cc54f-6568-47ed-a605-a428d892dcb1";
  cfCredsPath = "${home}/.cloudflared/${tunnelId}.json";
  cfCertPath = "${home}/.cloudflared/cert.pem";
  cloudflaredBin = "${pkgs.cloudflared}/bin/cloudflared";
  # mail-bridge's Graph change-notification receiver shares this hostname by PATH.
  # It is not a reader service; it lives here because the tunnel does, and a
  # second tunnel would need its own replica, hostname and credentials to carry
  # one route. Keep in step with GRAPH_WEBHOOK_DEFAULT_PORT in mail-bridge's
  # src/cli.ts; the unit passes --port explicitly so the two cannot drift apart
  # silently.
  graphWebhookPort = "8787";
  cloudflaredConfig = pkgs.writeText "cloudflared-config.yml" ''
    tunnel: ${tunnelId}
    credentials-file: ${cfCredsPath}

    ingress:
      # ORDER IS LOAD-BEARING. cloudflared matches top to bottom, first match
      # wins, so the path rule MUST precede the bare-hostname rule below —
      # placed after it, that rule matches every path and /graph would be
      # delivered to the readwise webhook, which answers 404 and drops the
      # notification silently.
      - hostname: webhook.eddyhu.com
        path: ^/graph(/.*)?$
        service: http://localhost:${graphWebhookPort}
      - hostname: webhook.eddyhu.com
        service: http://localhost:${webhookPort}
      - service: http_status:404
  '';
in
{
  # Per-computer toggles — SET THESE IN THE HOST CONFIG FILES, not here.
  #   omarchy:     readerServices = { enableChromeCdp = true; enableReadwise = true; };
  #   macbook-pro: readerServices.enableChromeCdp = true;   # readwise off (primary = omarchy)
  #   alarm:       (leave both false — the module is imported but emits nothing)
  options.readerServices = {
    enableChromeCdp = lib.mkEnableOption
      "the chrome-cdp authenticated headless browser daemon (CDP on :9250)";
    enableReadwise = lib.mkEnableOption
      "the readwise-reader-tools webhook + sweep (enable on exactly ONE always-on host — a second sweep double-saves)";
    enablePaperpile = lib.mkEnableOption
      "the Paperpile → Readwise highlight sync (enable on exactly ONE always-on host — both machines syncing is redundant)";
    enableCrumbRefresh = lib.mkEnableOption
      "the 6-hourly crumb session refresh (Linux only — it borrows from the everyday browser on CDP :9222, which the Mac does not run)";
  };

  config = lib.mkMerge [

  # ===================== Linux: systemd user services =====================
  (lib.optionalAttrs isLinux {
    systemd.user.services.chrome-cdp = lib.mkIf cfg.enableChromeCdp {
      Unit = {
        Description = "chrome-cdp — persistent headless chromium bound to CDP port ${cdpPort}";
        # uwsm exports WAYLAND_DISPLAY / DBUS into graphical-session.target user
        # services, which chromium needs even headless.
        PartOf = [ "graphical-session.target" ];
        # The saver's only route out is the gate's --proxy-server; no gate, no browser.
        Requires = [ "cdp-gate.service" ];
        After = [ "graphical-session.target" "cdp-gate.service" ];
        # Rate limiting belongs in [Unit]; systemd ignores these under [Service]
        # ("Unknown key … in section [Service]") and the limit silently vanishes.
        StartLimitIntervalSec = 120;
        StartLimitBurst = 5;
      };
      Service = {
        Type = "simple";
        WorkingDirectory = "%h";
        # Force the dedicated port explicitly: the omarchy login session exports
        # CDP_PORT=9222 (the Morgen browser); without this the daemon
        # would inherit 9222 and collide with that instance.
        Environment = [ "CDP_PORT=${cdpPort}" ];
        ExecStart = "${chromeCdpBin} daemon";
        # See cdpStopScript above: without this the browser CHECK-crashes on every
        # stop. Timeout outlives the script's 10s drain so systemd doesn't SIGKILL
        # mid-shutdown.
        ExecStop = "${cdpStopScript}";
        TimeoutStopSec = 15;
        Restart = "on-failure";
        RestartSec = 5;
        Nice = 5;
        StandardOutput = "append:${logDir}/chrome-cdp.log";
        StandardError = "append:${logDir}/chrome-cdp.err";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    # See hasWgSecret / wgSecretPath above.
    age.secrets.proton-wg-cdp-saver = lib.mkIf (cfg.enableChromeCdp && hasWgSecret) {
      file = "${nix-secrets}/proton-wg-cdp-saver.age";
      path = wgSecretPath;
      mode = "400";
    };

    xdg.configFile."wireproxy/proton.conf" = lib.mkIf cfg.enableChromeCdp {
      text = ''
        WGConfig = ${wgSecretPath}

        [Socks5]
        BindAddress = 127.0.0.1:1082
      '';
    };

    systemd.user.services.proton-wireproxy = lib.mkIf cfg.enableChromeCdp {
      Unit = {
        Description = "wireproxy — Proton WireGuard egress as SOCKS5 on 127.0.0.1:1082 (cdp-gate upstream)";
        # agenix.service decrypts the WireGuard conf this reads.
        Wants = [ "agenix.service" ];
        After = [ "agenix.service" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${pkgs.wireproxy}/bin/wireproxy -c ${wireproxyConf}";
        Restart = "on-failure";
        RestartSec = 5;
        StandardOutput = "append:${logDir}/proton-wireproxy.log";
        StandardError = "append:${logDir}/proton-wireproxy.err";
      };
    };

    systemd.user.services.cdp-gate = lib.mkIf cfg.enableChromeCdp {
      Unit = {
        Description = "cdp-gate — CONNECT proxy on 127.0.0.1:9251; walled hosts egress via proton-wireproxy, except walled.toml [egress].direct";
        # Wants, never Requires: Requires would stop the gate (and with it the saver) whenever
        # the tunnel stops, where the gate must stay up and refuse walled CONNECTs with 502.
        Wants = [ "proton-wireproxy.service" ];
        After = [ "proton-wireproxy.service" ];
        StartLimitIntervalSec = 120;
        StartLimitBurst = 5;
      };
      Service = {
        Type = "simple";
        # bin/cdp-gate runs bash and python3 from PATH. The gate dials :1082 for walled hosts only
        # while its listener is owned by this exact wireproxy binary, so a squatter gets 502.
        Environment = [
          "PATH=${linuxPath}"
          "HOME=${home}"
          "CDP_GATE_UPSTREAM_EXE=${pkgs.wireproxy}/bin/wireproxy"
        ];
        ExecStart = "${cdpGateBin} serve";
        Restart = "on-failure";
        RestartSec = 5;
        StandardOutput = "append:${logDir}/cdp-gate.log";
        StandardError = "append:${logDir}/cdp-gate.err";
      };
    };

    # Detects a wedged (alive-but-unresponsive) CDP port and restarts the daemon;
    # see cdpWatchdogScript above. Timer fires every 2min (mirrors the macOS
    # com.chrome-cdp-watchdog StartInterval=120).
    systemd.user.services.chrome-cdp-watchdog = lib.mkIf cfg.enableChromeCdp {
      Unit = {
        Description = "chrome-cdp watchdog — restart chrome-cdp.service if CDP :${cdpPort} is unresponsive";
        After = [ "chrome-cdp.service" ];
      };
      Service = {
        Type = "oneshot";
        Environment = [ "PATH=${linuxPath}" ];
        ExecStart = "${cdpWatchdogScript}";
        Nice = 10;
        StandardOutput = "append:${logDir}/chrome-cdp-watchdog.log";
        StandardError = "append:${logDir}/chrome-cdp-watchdog.log";
      };
    };

    systemd.user.timers.chrome-cdp-watchdog = lib.mkIf cfg.enableChromeCdp {
      Unit.Description = "chrome-cdp watchdog timer (probe CDP :${cdpPort} every 2min)";
      Timer = {
        # First probe ~2min after login (chrome-cdp needs time to come up), then
        # every 2min thereafter.
        OnStartupSec = "2min";
        OnUnitActiveSec = "2min";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    # Keeps the crumb jar's Google session alive; see crumbRefreshScript above.
    systemd.user.services.crumb-refresh = lib.mkIf cfg.enableCrumbRefresh {
      Unit = {
        Description = "crumb refresh — borrow the everyday browser's Google session (CDP :9222) into the crumb jar";
        After = [ "graphical-session.target" ];
      };
      Service = {
        Type = "oneshot";
        # libnotify on PATH for notify-send; the script calls it by name.
        Environment = [ "PATH=${linuxPath}:${pkgs.libnotify}/bin" "HOME=${home}" ];
        ExecStart = "${crumbRefreshScript}";
        Nice = 10;
        StandardOutput = "append:${logDir}/crumb-refresh.log";
        StandardError = "append:${logDir}/crumb-refresh.log";
      };
    };

    systemd.user.timers.crumb-refresh = lib.mkIf cfg.enableCrumbRefresh {
      Unit.Description = "crumb refresh timer (re-borrow the browser's Google session every 6h)";
      Timer = {
        # PSIDTS rotates on the order of hours; 6h keeps the jar ahead of it
        # without hammering the browser. Persistent=false — a refresh missed
        # while the machine was off is worthless, the next one supersedes it.
        OnStartupSec = "5min";
        OnUnitActiveSec = "6h";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.readwise-webhook = lib.mkIf cfg.enableReadwise {
      Unit = {
        Description = "readwise-reader-tools webhook server (uvicorn on :${webhookPort})";
        # Needs the chrome-cdp browser (:${cdpPort}) to fetch paywalled articles.
        Requires = [ "chrome-cdp.service" ];
        After = [ "chrome-cdp.service" "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
        # [Unit], not [Service] — systemd ignores them there.
        StartLimitIntervalSec = 120;
        StartLimitBurst = 5;
      };
      Service = {
        Type = "simple";
        WorkingDirectory = readwiseDir;
        Environment = [ "PATH=${linuxPath}" "HOME=${home}" ];
        # Tokens + CDP config come from the 0600 .env (agenix-sourced, gitignored).
        EnvironmentFile = envFile;
        ExecStart = "${pixiBin} ${lib.concatStringsSep " " uvicornArgs}";
        Restart = "on-failure";
        RestartSec = 10;
        Nice = 5;
        StandardOutput = "append:${readwiseLogDir}/webhook.log";
        StandardError = "append:${readwiseLogDir}/webhook.err";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    systemd.user.services.readwise-sweep = lib.mkIf cfg.enableReadwise {
      Unit = {
        Description = "readwise-reader-tools sweep — resave articles that missed the webhook";
        # Needs the chrome-cdp browser (:${cdpPort}). sweep.sh no-ops if CDP is down.
        Requires = [ "chrome-cdp.service" ];
        After = [ "chrome-cdp.service" "graphical-session.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStartPre = "${awaitOnline}";
        WorkingDirectory = readwiseDir;
        Environment = [ "PATH=${linuxPath}" "HOME=${home}" ];
        EnvironmentFile = envFile;
        ExecStart = sweepScript;
        Nice = 10;
        StandardOutput = "append:${readwiseLogDir}/sweep.log";
        StandardError = "append:${readwiseLogDir}/sweep.log";
      };
    };

    systemd.user.timers.readwise-sweep = lib.mkIf cfg.enableReadwise {
      Unit.Description = "readwise-reader-tools sweep timer (every 3h + shortly after login)";
      Timer = {
        # Mirror the launchd plist: StartInterval=10800 (3h) + RunAtLoad.
        # OnStartupSec fires ~2min after the user manager starts (login/boot);
        # OnUnitActiveSec repeats every 3h thereafter.
        OnStartupSec = "2min";
        OnUnitActiveSec = "3h";
        Persistent = false;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.paperpile-readwise-sync = lib.mkIf cfg.enablePaperpile {
      Unit = {
        Description = "Paperpile → Readwise highlight sync (incremental, rclone + PyMuPDF)";
      };
      Service = {
        Type = "oneshot";
        ExecStartPre = "${awaitOnline}";
        WorkingDirectory = "%h";
        # %t = XDG_RUNTIME_DIR; agenix drops the decrypted token at %t/agenix/.
        Environment = [ "PATH=${linuxPath}" "HOME=${home}" "READWISE_TOKEN_FILE=%t/agenix/readwise-token" ];
        ExecStart = "${paperpileRunner}";
        Nice = 10;
        StandardOutput = "append:${logDir}/paperpile-readwise.log";
        StandardError = "append:${logDir}/paperpile-readwise.log";
      };
    };

    systemd.user.timers.paperpile-readwise-sync = lib.mkIf cfg.enablePaperpile {
      Unit.Description = "Paperpile → Readwise sync timer (once daily ~8am)";
      Timer = {
        # Highlights aren't time-sensitive and Edwin annotates occasionally, so
        # once a day is plenty. Persistent=true runs a missed occurrence at the
        # next boot (machine was off at 08:00).
        OnCalendar = "*-*-* 08:00:00";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    # cloudflared CLI (management + the version the service runs), from nixpkgs
    # rather than the pacman /usr/bin/cloudflared — shadows it via PATH order.
    home.packages = lib.mkIf cfg.enableReadwise [ pkgs.cloudflared ];

    # Tunnel creds + account cert, agenix-decrypted into ~/.cloudflared as real
    # 0600 files (symlink=false so cloudflared/StrictModes accept them and they
    # persist across reboots). agenix mkdir -p's ~/.cloudflared itself.
    age.secrets.cloudflared-webhook-creds = lib.mkIf cfg.enableReadwise {
      file = "${nix-secrets}/cloudflared-webhook-creds.age";
      path = cfCredsPath;
      mode = "600";
      symlink = false;
    };
    age.secrets.cloudflared-cert = lib.mkIf cfg.enableReadwise {
      file = "${nix-secrets}/cloudflared-cert.age";
      path = cfCertPath;
      mode = "600";
      symlink = false;
    };

    systemd.user.services.cloudflared = lib.mkIf cfg.enableReadwise {
      Unit = {
        Description = "cloudflared tunnel (webhook.eddyhu.com -> readwise webhook :${webhookPort})";
        # Lifecycle with the webhook it fronts; needs the network up first.
        After = [ "network-online.target" "readwise-webhook.service" "graphical-session.target" ];
        Wants = [ "network-online.target" ];
        PartOf = [ "graphical-session.target" ];
        # [Unit], not [Service] — systemd ignores them there.
        StartLimitIntervalSec = 120;
        StartLimitBurst = 5;
      };
      Service = {
        Type = "simple";
        # Config is a store file (tunnel id + creds path + ingress); no loose
        # ~/.cloudflared/config.yml. --no-autoupdate: nix owns the binary version.
        ExecStart = "${cloudflaredBin} tunnel --no-autoupdate --config ${cloudflaredConfig} run";
        Restart = "on-failure";
        RestartSec = 5;
        StandardOutput = "append:${logDir}/cloudflared.log";
        StandardError = "append:${logDir}/cloudflared.err";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  })

  # ===================== macOS: launchd user agents =====================
  (lib.optionalAttrs isDarwin {
    # Mirrors chrome-cdp/LaunchAgents/com.chrome-cdp.plist.
    launchd.agents.chrome-cdp = lib.mkIf cfg.enableChromeCdp {
      enable = true;
      config = {
        Label = "com.chrome-cdp";
        ProgramArguments = [ chromeCdpBin "daemon" ];
        WorkingDirectory = home;
        RunAtLoad = true;
        KeepAlive = { SuccessfulExit = false; };
        ThrottleInterval = 30;
        StandardOutPath = "${logDir}/chrome-cdp.log";
        StandardErrorPath = "${logDir}/chrome-cdp.err";
        EnvironmentVariables = {
          PATH = darwinPath;
          HOME = home;
          CDP_PORT = cdpPort;
        };
        Nice = 5;
      };
    };

    # Mirrors readwise-reader-tools/com.user.readwise-webhook.plist. Tokens are
    # NOT baked here — webhook_server.sh sources the agenix dir + .env itself.
    launchd.agents.readwise-webhook = lib.mkIf cfg.enableReadwise {
      enable = true;
      config = {
        Label = "com.user.readwise-webhook";
        ProgramArguments = [ pixiBin ] ++ uvicornArgs;
        WorkingDirectory = readwiseDir;
        RunAtLoad = true;
        KeepAlive = { SuccessfulExit = false; };
        ThrottleInterval = 10;
        StandardOutPath = "${readwiseLogDir}/webhook.log";
        StandardErrorPath = "${readwiseLogDir}/webhook.err";
        EnvironmentVariables = {
          PATH = darwinPath;
          HOME = home;
          CDP_PORT = cdpPort;
          CDP_URL = cdpUrl;
        };
        ProcessType = "Interactive";
        Nice = 5;
      };
    };

    # Mirrors readwise-reader-tools/com.readwise.sweep.plist (StartInterval=10800).
    launchd.agents.readwise-sweep = lib.mkIf cfg.enableReadwise {
      enable = true;
      config = {
        Label = "com.readwise.sweep";
        ProgramArguments = [ sweepScript ];
        WorkingDirectory = readwiseDir;
        StartInterval = sweepInterval;
        RunAtLoad = true;
        StandardOutPath = "${readwiseLogDir}/sweep.log";
        StandardErrorPath = "${readwiseLogDir}/sweep.log";
        EnvironmentVariables = {
          PATH = darwinPath;
          HOME = home;
          CDP_PORT = cdpPort;
          CDP_URL = cdpUrl;
        };
        Nice = 10;
      };
    };

    # Paperpile → Readwise sync (paperpileRunner locates the agenix token itself).
    # Inert unless a host sets readerServices.enablePaperpile — omarchy is primary,
    # so on the Mac this stays off (both machines syncing is redundant).
    launchd.agents.paperpile-readwise-sync = lib.mkIf cfg.enablePaperpile {
      enable = true;
      config = {
        Label = "com.paperpile.readwise-sync";
        ProgramArguments = [ "${paperpileRunner}" ];
        WorkingDirectory = home;
        # Once daily ~8am (matches the Linux OnCalendar); RunAtLoad covers login.
        StartCalendarInterval = [ { Hour = 8; Minute = 0; } ];
        RunAtLoad = true;
        StandardOutPath = "${logDir}/paperpile-readwise.log";
        StandardErrorPath = "${logDir}/paperpile-readwise.log";
        EnvironmentVariables = {
          PATH = darwinPath;
          HOME = home;
        };
        Nice = 10;
      };
    };
  })
  ];
}
