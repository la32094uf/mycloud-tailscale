#!/bin/sh
# Functional tests for tailscale/bin/tailscale-ctl.sh and the apkg lifecycle scripts.
#
# Runs as root inside a throw-away Alpine container (busybox ash, like the NAS):
#   docker run --rm --init -v "$PWD":/src:ro alpine:3.20 sh /src/tools/test-ctl.sh
#
# Everything the scripts talk to is faked: curl (serves fixtures), tailscale and
# tailscaled, WD's fireAlert and upload_apkg. The sleeps of the background loop
# are shortened in the installed copy so a whole "6 hour" round takes seconds.
set -u
[ -f /.dockerenv ] || { echo "run this inside the test container (see the header)"; exit 1; }
command -v python3 >/dev/null 2>&1 || apk add -q --no-progress python3 || { echo "could not install python3"; exit 1; }

SRC=/src; NP=/mnt/HD/HD_a2/Nas_Prog; APP=$NP/tailscale; CONF=$NP/tailscale_conf; FX=/fx; FAKE=/fake; FS=/fakesrc
CTL="sh $APP/bin/tailscale-ctl.sh"
case "$(uname -m)" in x86_64|amd64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;; *) ARCH=arm ;; esac
# Dummy auth keys for the fake tailscale. Assembled at run time so that secret
# scanners do not mistake these test values for real Tailscale keys.
KP=tskey; GOODKEY="$KP-auth-good-0123456789"; BADKEY="$KP-auth-bad-0123456789"
pass=0; failed=0
ok()  { pass=$((pass+1)); echo "ok    $1"; }
bad() { failed=$((failed+1)); echo "FAIL  $1"; [ -n "${2:-}" ] && printf '      %s\n' "$(printf '%s' "$2" | head -c 500)"; return 0; }
check() { d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "'$3' not in: $2" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1" "'$3' found in: $2" ;; *) ok "$1" ;; esac; }
isjson() { printf '%s' "$1" | python3 -c 'import sys,json; json.load(sys.stdin)' 2>/dev/null; }
jsonok() { if isjson "$2"; then ok "$1"; else bad "$1" "not JSON: $2"; fi; }

# ---------------------------------------------------------------- fakes
mkdir -p "$NP" /var/www/apps /var/run /usr/local/apps_upload /usr/local/bin "$FX" "$FAKE" "$FS"
printf 'modelName="MyCloudEX2Ultra"\n' > /etc/system.conf

cat > /usr/local/bin/curl <<'EOF'
#!/bin/sh
dest=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) dest="$2"; shift ;;
        --proto|--proto-redir|--retry|--connect-timeout|--max-time|--max-filesize) shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
echo "$url" >> /fake/curl.log
[ -f /fx/offline ] && exit 6
case "$url" in
    "https://pkgs.tailscale.com/"*"/?mode=json") c="${url#https://pkgs.tailscale.com/}"; f="/fx/pkgs/${c%%/*}/latest.json" ;;
    "https://pkgs.tailscale.com/"*) f="/fx/pkgs/${url#https://pkgs.tailscale.com/}" ;;
    "https://tailscale.com/security-bulletins/index.xml") f=/fx/bulletins.xml ;;
    "https://api.github.com/repos/"*"/releases/latest") f=/fx/gh/latest.json ;;
    "https://github.com/"*"/releases/download/"*) f="/fx/gh/${url##*/releases/download/}" ;;
    *) exit 3 ;;
esac
[ -f "$f" ] || exit 22
cp "$f" "$dest"
EOF

cat > /usr/local/bin/fireAlert <<'EOF'
#!/bin/sh
case " $* " in
    *" -x "*) echo "CLEAR" >> /fake/alerts.log ;;
    *) t=""; while [ $# -gt 0 ]; do [ "$1" = -p ] && t="$2"; shift; done; echo "ALERT|$t" >> /fake/alerts.log ;;
esac
EOF

cat > /usr/local/bin/upload_apkg <<'EOF'
#!/bin/sh
echo "$PWD $*" >> /fake/upload.log
f=""; while [ $# -gt 0 ]; do [ "$1" = -r ] && f="$2"; shift; done
[ -f /fake/upload_silent ] && exit 0            # crashes without reporting anything
if [ ! -f "$f" ]; then echo 101 > /tmp/upload_apkg_status; exit 0; fi
if [ -f /fake/upload_rc ]; then cat /fake/upload_rc > /tmp/upload_apkg_status; exit 0; fi
v="${f#tailscale_}"; v="${v%%_*}"
sed -i "s/^Version:.*/Version:            $v/" /mnt/HD/HD_a2/Nas_Prog/tailscale/apkg.rc
echo 1 > /tmp/upload_apkg_status
EOF
chmod 755 /usr/local/bin/curl /usr/local/bin/fireAlert /usr/local/bin/upload_apkg

cat > "$FS/tailscaled" <<'EOF'
#!/usr/bin/python3
import os, signal, socket, sys, time
VERSION = "@V@"
sock = next((a.split("=", 1)[1] for a in sys.argv[1:] if a.startswith("--socket=")), "/var/run/tailscale/tailscaled.sock")
open("/fake/daemon.args", "w").write(" ".join(sys.argv[1:]))
open("/fake/daemon.version", "w").write(VERSION)
if not os.path.exists("/fake/backend"):
    open("/fake/backend", "w").write("NeedsLogin")
try:
    os.unlink(sock)
except OSError:
    pass
s = socket.socket(socket.AF_UNIX)
s.bind(sock)
s.listen(1)
def bye(*_):
    try:
        os.unlink(sock)
    except OSError:
        pass
    sys.exit(0)
signal.signal(signal.SIGTERM, bye)
while True:
    time.sleep(1)
EOF

cat > "$FS/tailscale" <<'EOF'
#!/bin/sh
VERSION=@V@
S=/var/run/tailscale/tailscaled.sock
case "${1:-}" in --socket=*) S="${1#--socket=}"; shift ;; esac
echo "$*" >> /fake/calls.log
if [ "${1:-}" = version ]; then echo "$VERSION"; echo "  tailscale commit: fake"; exit 0; fi
[ -S "$S" ] || { echo "failed to connect to local tailscaled; it doesn't appear to be running" >&2; exit 1; }
st="$(cat /fake/backend 2>/dev/null)"
case "${1:-}" in
status)
    if [ "${2:-}" = --json ]; then
        ke=""; [ -s /fake/keyexpiry ] && ke="    \"KeyExpiry\": \"$(cat /fake/keyexpiry)\","
        ips=null; [ "$st" = Running ] && ips='["100.64.0.7"]'
        cat <<JSON
{
  "Version": "$VERSION-tfake",
  "TUN": true,
  "BackendState": "$st",
  "TailscaleIPs": $ips,
  "Self": {
    "ID": "n1",
    "UserID": 4242,
    "HostName": "MyCloudEX2Ultra",
    "DNSName": "mycloudex2ultra.tail0000.ts.net.",
$ke
    "Online": true
  },
  "Health": [],
  "MagicDNSSuffix": "tail0000.ts.net",
  "User": {
    "4242": {
      "ID": 4242,
      "LoginName": "someone@example.com"
    }
  }
}
JSON
    elif [ "$st" = Running ]; then echo "100.64.0.7  mycloudex2ultra  someone@  linux  -"
    else echo "Logged out."; exit 1
    fi ;;
up)
    key=""
    for a in "$@"; do
        case "$a" in
            --auth-key=file:*) key="$(cat "${a#--auth-key=file:}" 2>/dev/null)" ;;
            --auth-key=*) echo "KEY-ON-ARGV" >> /fake/calls.log ;;
        esac
    done
    if [ -z "$key" ]; then printf '\nTo authenticate, visit:\n\n\thttps://login.tailscale.com/a/abc123def\n\n'; sleep 3; exit 0; fi
    case "$key" in
        *-auth-good*) echo Running > /fake/backend; echo "Warning: netfilter=off; configure iptables yourself."; exit 0 ;;
        *) echo "backend error: invalid key: unable to validate API key"; exit 1 ;;
    esac ;;
logout) echo NeedsLogin > /fake/backend; rm -f /fake/serve ;;
set) exit 0 ;;
serve)
    case " $* " in
        *" status "*) if [ -f /fake/serve ]; then printf 'http://x (tailnet only)\n|-- / proxy http://127.0.0.1:80\n'; else echo "No serve config"; fi ;;
        *" off "*) rm -f /fake/serve ;;
        *) : > /fake/serve; echo "Serve started and running in the background." ;;
    esac ;;
esac
EOF

# ---------------------------------------------------------------- fixtures
mk_ts_release() { # mk_ts_release CHANNEL VERSION
    d="$FX/pkgs/$1"; n="tailscale_$2_$ARCH"; mkdir -p "$d"; rm -rf /tmp/mk; mkdir -p "/tmp/mk/$n"
    sed "s/@V@/$2/" "$FS/tailscale" > "/tmp/mk/$n/tailscale"; sed "s/@V@/$2/" "$FS/tailscaled" > "/tmp/mk/$n/tailscaled"
    chmod 755 "/tmp/mk/$n/tailscale" "/tmp/mk/$n/tailscaled"
    ( cd /tmp/mk && tar czf "$d/$n.tgz" "$n" )
    sha256sum "$d/$n.tgz" | cut -d' ' -f1 > "$d/$n.tgz.sha256"
}
mk_bad_release() { # a release whose tailscaled exits at once
    mk_ts_release "$1" "$2"; d="$FX/pkgs/$1"; n="tailscale_$2_$ARCH"; rm -rf /tmp/mk; mkdir -p "/tmp/mk/$n"
    sed "s/@V@/$2/" "$FS/tailscale" > "/tmp/mk/$n/tailscale"; printf '#!/bin/sh\nexit 1\n' > "/tmp/mk/$n/tailscaled"
    chmod 755 "/tmp/mk/$n/tailscale" "/tmp/mk/$n/tailscaled"
    ( cd /tmp/mk && tar czf "$d/$n.tgz" "$n" )
    sha256sum "$d/$n.tgz" | cut -d' ' -f1 > "$d/$n.tgz.sha256"
}
set_latest() { mkdir -p "$FX/pkgs/$1"; printf '{\n\t"Tarballs": {},\n\t"TarballsVersion": "%s",\n\t"Version": "%s"\n}\n' "$2" "$2" > "$FX/pkgs/$1/latest.json"; }
set_bulletin() { printf '<rss>\n<channel>\n<title>Security Bulletins on Tailscale</title>\n<item>\n<title>%s</title>\n</item>\n<item>\n<title>TS-2020-001</title>\n</item>\n</channel>\n</rss>\n' "$1" > "$FX/bulletins.xml"; }
mk_app_release() { # mk_app_release VERSION  (package for EX2Ultra + SHA256SUMS, like build.sh)
    d="$FX/gh/v$1"; mkdir -p "$d"; echo "fake apkg $1" > "$d/tailscale_$1_EX2Ultra.bin"; echo "other" > "$d/tailscale_$1_PR4100.bin"
    ( cd "$d" && sha256sum ./*.bin > SHA256SUMS )
}
set_app_latest() { mkdir -p "$FX/gh"; printf '{\n  "url": "x",\n  "tag_name": "v%s",\n  "name": "v%s"\n}\n' "$1" "$1" > "$FX/gh/latest.json"; }

V1=1.80.1; V2=1.82.0; V3=1.82.5; VU=1.83.7; VBAD=1.90.0
mk_ts_release stable "$V1"; mk_ts_release stable "$V2"; mk_ts_release stable "$V3"; mk_ts_release unstable "$VU"
mk_bad_release stable "$VBAD"
APPV="$(sed -n 's/^Version:[[:space:]]*\([0-9.]*\).*/\1/p' "$SRC/tailscale/apkg.rc")"
mk_app_release 9.9.9

# ---------------------------------------------------------------- helpers
install_app() { # copy the app into place with a short-sleep background loop
    rm -rf "$1"; cp -r "$SRC/tailscale" "$1"; chmod +x "$1"/*.sh "$1"/bin/*
    sed -i 's/sleep 180 /sleep 2 /; s/sleep 21600 /sleep 4 /; s/sleep 600;/sleep 3;/; s/sleep 30;/sleep 1;/' "$1/bin/tailscale-ctl.sh"
}
# The loop forks short-lived subshells with the same command line while it checks,
# so sample a few times and take the lowest count.
loops() {
    m=99; for _ in 1 2 3 4; do c="$(pgrep -f "tailscale-ctl.sh notify-loop" | wc -l | tr -d ' ')"; [ "$c" -lt "$m" ] && m="$c"; sleep 0.4; done; echo "$m"
}
quiet_loop() { pkill -f "tailscale-ctl.sh notify-loop" 2>/dev/null; rm -f /var/run/tailscale-app-notify.pid; sleep 0.5; }
daemons() { pgrep -f "tailscale_conf/bin/tailscaled" | wc -l | tr -d ' '; }
reset() { # back to "app installed, never started"
    $CTL stop >/dev/null 2>&1
    pkill -f "tailscale-ctl.sh" 2>/dev/null; pkill -f "tailscale_conf/bin/tailscaled" 2>/dev/null; sleep 1
    rm -rf "$CONF" "$FX/offline" /var/run/tailscale /var/run/tailscale-app*.pid /tmp/upload_apkg_status /tmp/tailscale_apkg_upgrade /var/run/tailscale_apkg_upgrade
    rm -rf "$FAKE"; mkdir -p "$FAKE"; : > "$FAKE/alerts.log"; : > "$FAKE/calls.log"
    install_app "$APP"
    set_latest stable "$V1"; set_latest unstable "$VU"; set_bulletin TS-2026-001; set_app_latest "$APPV"
}
wait_update() { n=0; while [ $n -lt 60 ]; do u="$($CTL update-status)"; case "$u" in running*) sleep 1; n=$((n+1)) ;; *) break ;; esac; done; echo "$u"; }
wait_app_update() { n=0; while [ $n -lt 30 ]; do u="$($CTL app-update-status)"; case "$u" in running*) sleep 1; n=$((n+1)) ;; *) break ;; esac; done; echo "$u"; }
up_and_running() { # installed V1, daemon up, logged in
    reset; $CTL start >/dev/null 2>&1; wait_update >/dev/null
    TS_AUTHKEY="$GOODKEY" $CTL login >/dev/null 2>&1
}
setting() { # setting KEY VALUE
    f="$CONF/settings.conf"; grep -v "^$1=" "$f" > "$f.t" 2>/dev/null; echo "$1=$2" >> "$f.t"; mv "$f.t" "$f"; chmod 600 "$f"
}
alert_count() { grep -c "^ALERT|.*$1" "$FAKE/alerts.log"; }
smoke() { # every read-only command must work in this state
    for c in status serve-status notify-status check-update check-app-update; do
        o="$($CTL $c 2>&1)"; rc=$?
        if [ $rc -eq 0 ] && isjson "$o"; then ok "[$1] $c gives JSON"; else bad "[$1] $c gives JSON" "rc=$rc: $o"; fi
    done
    for c in update-status app-update-status "log 5" paths; do
        o="$($CTL $c 2>&1)"; rc=$?
        if [ $rc -eq 0 ]; then ok "[$1] $c works"; else bad "[$1] $c works" "rc=$rc: $o"; fi
    done
}

# ================================================================ tests
echo "== 1. fresh install: first start downloads Tailscale in the background"
reset
smoke "no binaries"
out="$($CTL start 2>&1)"; has "start says it is downloading" "$out" "downloading"
has "first download finishes" "$(wait_update)" "done|"
eq "installed version" "$($CTL version 2>/dev/null)" "$V1"
check "binaries are not nested in bin/" test ! -e "$CONF/bin/bin.new"
eq "one daemon" "$(daemons)" 1
eq "one notify loop" "$(loops)" 1
check "dashboard links exist" test -e /var/www/apps/tailscale/index.php
check "conf dir is root-only" sh -c "[ \"\$(stat -c %a $CONF)\" = 700 ]"
smoke "running, logged out"

echo "== 2. login"
out="$(TS_AUTHKEY="$BADKEY" $CTL login 2>&1)"; rc=$?
check "bad key fails" test $rc -ne 0
out="$(TS_AUTHKEY='not a key' $CTL login 2>&1)"; rc=$?
check "garbage key refused" test $rc -ne 0
out="$($CTL login-url 2>&1)"; has "browser login link is returned" "$out" "https://login.tailscale.com/a/abc123def"
out="$(TS_AUTHKEY="$GOODKEY" $CTL login 2>&1)"; rc=$?
eq "good key logs in" "$rc" 0
has "backend is Running" "$($CTL status)" '"BackendState": "Running"'
check "key file removed" sh -c "! ls $CONF/state/authkey.* 2>/dev/null | grep -q ."
hasnt "key never on argv" "$(cat $FAKE/calls.log)" "tskey-"
hasnt "key never as plain --auth-key" "$(cat $FAKE/calls.log)" "KEY-ON-ARGV"
out="$(TS_AUTHKEY="$GOODKEY" $CTL login 2>&1)"; rc=$?
check "login while connected is refused" test $rc -ne 0
has "login-url while connected says so" "$($CTL login-url 2>&1)" "already connected"
smoke "running, logged in"

echo "== 3. settings and dashboard over the tailnet"
setting TS_HOSTNAME nas-1; setting TS_SERVE_DASHBOARD 1
out="$($CTL apply 2>&1)"; eq "apply works" "$?" 0
has "hostname passed to tailscale set" "$(cat $FAKE/calls.log)" "--hostname=nas-1"
o="$($CTL serve-status)"; has "serve enabled and active" "$o" '"enabled":true,"active":true'
has "serve url is the short MagicDNS name" "$o" '"url":"http://mycloudex2ultra/"'
$CTL logout >/dev/null 2>&1
has "logout drops the serve config" "$($CTL serve-status)" '"enabled":true,"active":false'
TS_AUTHKEY="$GOODKEY" $CTL login >/dev/null 2>&1
has "serve is back after logging in again" "$($CTL serve-status)" '"enabled":true,"active":true'
$CTL logout >/dev/null 2>&1; $CTL login-url >/dev/null 2>&1; echo Running > "$FAKE/backend"
has "browser login is noticed" "$($CTL login-url-poll)" "connected"
has "serve is back after a browser login" "$($CTL serve-status)" '"enabled":true,"active":true'
setting TS_SERVE_DASHBOARD 0; $CTL apply >/dev/null 2>&1
has "serve switched off" "$($CTL serve-status)" '"enabled":false,"active":false'
printf 'TS_HOSTNAME=evil;rm -rf /x\r\nTS_CHANNEL=weird\r\nTS_EXTRA_UP_ARGS=--foo=$(id) `id`\r\nBOGUS\r\n' > "$CONF/settings.conf"
out="$($CTL apply 2>&1)"; eq "apply survives hostile settings file" "$?" 0
hasnt "no shell metacharacters reach tailscale" "$(tail -1 $FAKE/calls.log)" ';'
jsonok "check-update with a bad channel falls back" "$($CTL check-update)"
cp "$APP/settings.conf.default" "$CONF/settings.conf"

echo "== 4. update, concurrency, rollback"
set_latest stable "$V2"
has "update is offered" "$($CTL check-update)" '"update_available":true'
$CTL update-bg >/dev/null 2>&1; sleep 0.5
has "status reports updating" "$($CTL status)" '"updating":true'
has "second updater is refused" "$($CTL update 2>&1)" "already running"
hasnt "rollback during update is refused" "$($CTL rollback 2>&1)" "rolled back"
has "update finishes" "$(wait_update)" "done|Updated $V1"
eq "new version installed" "$($CTL version)" "$V2"
eq "previous version kept" "$("$CONF/bin.prev/tailscale" version | head -1)" "$V1"
eq "running daemon is the new one" "$(cat $FAKE/daemon.version)" "$V2"
eq "still one daemon" "$(daemons)" 1
eq "still one notify loop" "$(loops)" 1
has "still logged in" "$($CTL status)" '"BackendState": "Running"'
out="$($CTL rollback 2>&1)"; has "rollback works" "$out" "rolled back to $V1"
eq "rolled-back daemon runs" "$(cat $FAKE/daemon.version)" "$V1"
eq "one notify loop after rollback" "$(loops)" 1

set_latest stable "$V2"; $CTL update-bg >/dev/null 2>&1; sleep 0.3
$CTL stop >/dev/null 2>&1
has "Stop during an update lets the update finish" "$($CTL update-status)" "done|Updated $V1"
eq "and then really stops the daemon" "$(daemons)" 0
eq "and the scheduler" "$(loops)" 0
$CTL start >/dev/null 2>&1; eq "start afterwards runs the new version" "$(cat $FAKE/daemon.version)" "$V2"
$CTL rollback >/dev/null 2>&1

echo "== 5. failed downloads leave everything usable"
set_latest stable "$V3"; cp "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256" /tmp/good.sha
echo 0000000000000000000000000000000000000000000000000000000000000000 > "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256"
$CTL update >/dev/null 2>&1
has "checksum mismatch is reported" "$($CTL update-status)" "failed|checksum mismatch"
eq "version unchanged" "$($CTL version)" "$V1"
eq "daemon still running" "$(daemons)" 1
check "lock released" test ! -d "$CONF/tmp/update.lock"
check "no leftovers in tmp" sh -c "! ls $CONF/tmp | grep -q '^tailscale_'"
touch "$FX/offline"
o="$($CTL check-update)"; has "offline check says so" "$o" "could not reach"
hasnt "offline check does not claim up to date" "$o" '"update_available":true'
$CTL update "$V3" >/dev/null 2>&1; has "offline update fails cleanly" "$($CTL update-status)" "failed|download failed"
rm -f "$FX/offline"; cp /tmp/good.sha "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256"
$CTL update >/dev/null 2>&1; eq "update works again afterwards" "$($CTL version)" "$V3"
set_latest stable "$VBAD"; $CTL update >/dev/null 2>&1
has "a release that does not start is reported" "$($CTL update-status)" "failed|Tailscale $VBAD did not start on this NAS; went back to $V3"
eq "the working version is back" "$($CTL version)" "$V3"
eq "and running" "$(daemons)" 1
check "lock released after the failed start" test ! -d "$CONF/tmp/update.lock"
set_latest stable "$V3"
echo "running|Downloading…|99999|$(( $(date +%s) - 120 ))" > "$CONF/tmp/update.status"
has "a dead updater is detected" "$($CTL update-status)" "failed|updater stopped unexpectedly"

echo "== 6. stop / start"
out="$($CTL stop 2>&1)"; has "stop" "$out" "stopped"
eq "no daemon after stop" "$(daemons)" 0
eq "no notify loop after stop" "$(loops)" 0
smoke "stopped"
has "status says stopped" "$($CTL status)" '"daemon_running":false'
$CTL start >/dev/null 2>&1; eq "daemon back after start" "$(daemons)" 1
has "second start is a no-op" "$($CTL start 2>&1)" "already running"
eq "restart keeps one loop" "$($CTL restart >/dev/null 2>&1; loops)" 1

sleep 300 & other=$!
$CTL stop >/dev/null 2>&1; echo "$other" > /var/run/tailscale-app-notify.pid
$CTL start >/dev/null 2>&1; eq "a stale pid file does not stop the scheduler from starting" "$(loops)" 1
echo "$other" > /var/run/tailscale-app-notify.pid; $CTL stop >/dev/null 2>&1
check "stop does not kill an unrelated process" kill -0 "$other"
kill "$other" 2>/dev/null; pkill -f "tailscale-ctl.sh notify-loop" 2>/dev/null; $CTL start >/dev/null 2>&1

echo "== 7. notifications (single check)"
up_and_running; quiet_loop; set_latest stable "$V2"
out="$($CTL notify-check 2>&1)"; has "update reminder is sent" "$out" "notified: Tailscale $V2 is out"
eq "exactly one tailscale alert" "$(alert_count "Tailscale $V2 is out")" 1
longest="$(grep '^ALERT|' $FAKE/alerts.log | awk '{ if (length($0) > m) m = length($0) } END { print m+0 }')"
check "alert text fits the firmware limit (<=124)" test "$longest" -le 131
out="$($CTL notify-check 2>&1)"; has "no repeat within the interval" "$out" "not due yet"
eq "still one alert" "$(alert_count "Tailscale $V2 is out")" 1
set_bulletin TS-2026-002
out="$($CTL notify-check 2>&1)"; has "new security bulletin alerts at once" "$out" "Security bulletin TS-2026-002"
out="$($CTL notify-check 2>&1)"; has "bulletin alert is not repeated" "$out" "not due yet"
: > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"; set_app_latest 9.9.9
$CTL notify-check >/dev/null 2>&1
eq "two things due: only one alert in a round" "$(grep -c '^ALERT' $FAKE/alerts.log)" 1
eq "Tailscale goes first" "$(alert_count "Tailscale $V2 is out")" 1
$CTL notify-check >/dev/null 2>&1
eq "the app alert follows in the next round" "$(alert_count 'Tailscale app 9.9.9 is out')" 1
$CTL notify-check >/dev/null 2>&1
eq "and nothing is repeated after that" "$(grep -c '^ALERT' $FAKE/alerts.log)" 2
set_app_latest "$APPV"
setting TS_NOTIFY off; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
out="$($CTL notify-check 2>&1)"; eq "reminders off: no alert at all" "$(grep -c '^ALERT' $FAKE/alerts.log)" 0
setting TS_NOTIFY monthly

echo "== 8. app update and login alerts"
up_and_running; quiet_loop; set_app_latest 9.9.9
$CTL notify-check >/dev/null 2>&1; eq "app update alert" "$(alert_count 'Tailscale app 9.9.9 is out')" 1
$CTL notify-check >/dev/null 2>&1; eq "app update alert only once" "$(alert_count 'Tailscale app 9.9.9 is out')" 1
set_app_latest "$APPV"; : > "$FAKE/alerts.log"
date -u -d "@$(( $(date +%s) + 3*86400 + 600 ))" +%Y-%m-%dT%H:%M:%SZ > "$FAKE/keyexpiry"
has "notify-status shows days left" "$($CTL notify-status)" '"key_days_left":"3"'
$CTL notify-check >/dev/null 2>&1; eq "key-expiry warning" "$(alert_count 'expires in 3 day')" 1
$CTL notify-check >/dev/null 2>&1; eq "key-expiry warning once a day" "$(alert_count 'expires in')" 1
date -u -d "@$(( $(date +%s) + 90*86400 ))" +%Y-%m-%dT%H:%M:%SZ > "$FAKE/keyexpiry"; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; eq "no warning when expiry is far away" "$(alert_count 'expires in')" 0
rm -f "$FAKE/keyexpiry"; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; eq "no warning when key expiry is disabled" "$(alert_count 'expires in')" 0
echo "0001-01-01T00:00:00Z" > "$FAKE/keyexpiry"; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; eq "no warning for a zero expiry date" "$(alert_count 'expires in')" 0
jsonok "notify-status with a zero expiry date" "$($CTL notify-status)"
rm -f "$FAKE/keyexpiry"
echo NeedsLogin > "$FAKE/backend"; : > "$FAKE/alerts.log"
$CTL notify-check >/dev/null 2>&1; eq "logged-out alert after having been connected" "$(alert_count 'is logged out')" 1
$CTL notify-check >/dev/null 2>&1; eq "logged-out alert once a day" "$(alert_count 'is logged out')" 1
echo NeedsMachineAuth > "$FAKE/backend"; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"; echo "LAST_CONNECTED=1" > "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; eq "waiting for approval is called that" "$(alert_count 'waits for approval')" 1
echo Running > "$FAKE/backend"; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; $CTL logout >/dev/null 2>&1
$CTL notify-check >/dev/null 2>&1; eq "a deliberate logout does not raise the logged-out alert" "$(alert_count 'is logged out')" 0
reset; $CTL start >/dev/null 2>&1; wait_update >/dev/null
$CTL notify-check >/dev/null 2>&1; eq "never logged in: no logged-out alert" "$(alert_count 'is logged out')" 0

echo "== 9. automatic Tailscale updates (single check)"
up_and_running; quiet_loop; setting TS_AUTO_UPDATE 1; set_latest stable "$V2"
out="$($CTL notify-check 2>&1)"; has "auto-update installs the new version" "$out" "auto-updated $V1 -> $V2"
eq "version after auto-update" "$($CTL version)" "$V2"
eq "alert about the automatic update" "$(alert_count "updated automatically from $V1 to $V2")" 1
eq "one daemon after auto-update" "$(daemons)" 1
eq "one loop after auto-update" "$(loops)" 1
setting TS_CHANNEL unstable; $CTL update >/dev/null 2>&1; eq "on unstable now" "$($CTL version)" "$VU"
setting TS_CHANNEL stable; : > "$FAKE/alerts.log"
quiet_loop; : > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"
$CTL notify-check >/dev/null 2>&1; eq "auto-update never downgrades" "$($CTL version)" "$VU"
eq "no reminder to 'update' to an older version" "$(alert_count 'is out')" 0
o="$($CTL check-update)"
hasnt "check-update does not call a downgrade an update" "$o" '"update_available":true'
has "but says the channel's version can be installed" "$o" '"downgrade_available":true'
$CTL update "$V2" >/dev/null 2>&1; eq "an explicit install of the older version works" "$($CTL version)" "$V2"
# a version the user rolled back from is not installed again automatically
up_and_running; quiet_loop; setting TS_AUTO_UPDATE 1; set_latest stable "$V2"
$CTL update >/dev/null 2>&1; $CTL rollback >/dev/null 2>&1; quiet_loop; : > "$FAKE/alerts.log"
out="$($CTL notify-check 2>&1)"; has "auto-update respects a rollback" "$out" "skipped"
eq "version stays rolled back" "$($CTL version)" "$V1"
set_latest stable "$V3"; out="$($CTL notify-check 2>&1)"; quiet_loop
has "a later release is installed again" "$out" "auto-updated $V1 -> $V3"
# a release that does not start: undone, reported once, not retried
set_latest stable "$VBAD"; : > "$FAKE/alerts.log"
out="$($CTL notify-check 2>&1)"; quiet_loop
has "auto-update of a broken release fails" "$out" "auto-update failed"
eq "the working version keeps running" "$(cat $FAKE/daemon.version)" "$V3"
eq "the failure is reported" "$(alert_count 'automatic update')" 1
out="$($CTL notify-check 2>&1)"; has "the broken release is not tried again" "$out" "skipped"
# from the page: the update runs in the background
set_latest stable "$V3"; $CTL update "$V2" >/dev/null 2>&1; quiet_loop
out="$($CTL notify-check ui 2>&1)"; has "Check now starts the automatic update in the background" "$out" "automatic update started"
has "which then completes" "$(wait_update)" "done|Updated $V2"

echo "== 10. automatic update from inside the background loop"
up_and_running; setting TS_AUTO_UPDATE 1; : > "$FAKE/alerts.log"
looppid="$(cat /var/run/tailscale-app-notify.pid)"
set_latest stable "$V2"; sleep 12
eq "loop installed the update" "$($CTL version)" "$V2"
eq "daemon runs the new version" "$(cat $FAKE/daemon.version 2>/dev/null)" "$V2"
eq "exactly one daemon" "$(daemons)" 1
eq "exactly one loop" "$(loops)" 1
check "it is the same loop process (it did not kill itself)" kill -0 "$looppid"
eq "alert about the automatic update" "$(alert_count "updated automatically from $V1 to $V2")" 1
has "update status is done" "$($CTL update-status)" "done|"
check "lock released" test ! -d "$CONF/tmp/update.lock"
has "status not stuck on updating" "$($CTL status)" '"updating":false'
# now a failing auto-update: the loop must survive it and must not block anything
cp "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256" /tmp/good.sha
echo 0000000000000000000000000000000000000000000000000000000000000000 > "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256"
: > "$FAKE/alerts.log"; set_latest stable "$V3"; sleep 14
eq "failed auto-update keeps the old version" "$($CTL version)" "$V2"
eq "daemon still running" "$(daemons)" 1
eq "loop still running" "$(loops)" 1
has "status not stuck on updating after a failure" "$($CTL status)" '"updating":false'
n="$(alert_count 'automatic update')"; check "failure alert is sent, but not every round (got $n)" test "$n" -eq 1
$CTL stop >/dev/null 2>&1; out="$($CTL start 2>&1)"
has "Start still works after a failed auto-update" "$out" "started"
out="$($CTL rollback 2>&1)"; has "manual rollback still works after a failed auto-update" "$out" "rolled back"
cp /tmp/good.sha "$FX/pkgs/stable/tailscale_${V3}_$ARCH.tgz.sha256"

echo "== 11. app self-update"
up_and_running; set_app_latest 9.9.9
has "app update is offered" "$($CTL check-app-update)" '"update_available":true'
out="$($CTL app-update-bg 2>&1)"; has "app update starts" "$out" "started"
has "app update finishes" "$(wait_app_update)" "done|Updated the app from $APPV to 9.9.9"
has "WD installer was called the right way" "$(cat $FAKE/upload.log)" "/usr/local/apps_upload -r tailscale_9.9.9_EX2Ultra.bin -f 1 -g tailscale -m"
check "package removed from the upload folder" sh -c "! ls /usr/local/apps_upload | grep -q ."
check "helper script removed" test ! -e "$CONF/app_update_run.sh"
eq "the installed app version changed" "$(sed -n 's/^Version:[[:space:]]*//p' $APP/apkg.rc)" 9.9.9
sed -i "s/^Version:.*/Version:            $APPV/" "$APP/apkg.rc"
echo 101 > "$FAKE/upload_rc"; $CTL app-update-bg >/dev/null 2>&1
has "installer failure is reported" "$(wait_app_update)" "failed|WD installer reported status 101"
rm -f "$FAKE/upload_rc"
echo 1 > /tmp/upload_apkg_status; touch "$FAKE/upload_silent"; $CTL app-update-bg >/dev/null 2>&1
has "a stale result of an earlier install is not trusted" "$(wait_app_update)" "failed|WD installer reported status none"
rm -f "$FAKE/upload_silent"
echo "tampered" > "$FX/gh/v9.9.9/tailscale_9.9.9_EX2Ultra.bin"; $CTL app-update-bg >/dev/null 2>&1
has "tampered package is refused" "$(wait_app_update)" "failed|checksum mismatch"
check "nothing left in the upload folder" sh -c "! ls /usr/local/apps_upload | grep -q ."
mk_app_release 9.9.9
printf 'modelName="MyCloudFooBar"\n' > /etc/system.conf; $CTL app-update-bg >/dev/null 2>&1
has "model without a package fails cleanly" "$(wait_app_update)" "failed|download failed"
printf 'modelName="MyCloudEX2Ultra"\n' > /etc/system.conf
# while a Tailscale update holds the lock, the app must not be replaced
printf '#!/bin/sh\nsleep 300\n' > /tmp/tailscale-ctl-holder.sh; sh /tmp/tailscale-ctl-holder.sh & other=$!
mkdir -p "$CONF/tmp/update.lock"; echo "$other" > "$CONF/tmp/update.lock/pid"
$CTL app-update-bg >/dev/null 2>&1; u="$(wait_app_update)"
has "no app update while a Tailscale update runs" "$u" "failed|a Tailscale update is running"
pkill -P "$other" 2>/dev/null; kill "$other" 2>/dev/null; sleep 0.5
check "a lock of a dead updater is cleaned up" sh -c "$CTL status | grep -q '\"updating\":false'"
set_app_latest "$APPV"; $CTL app-update-bg >/dev/null 2>&1
has "already on the latest app version" "$(wait_app_update)" "done|Already"
touch "$FX/offline"; $CTL app-update-bg >/dev/null 2>&1
has "offline app update fails cleanly" "$(wait_app_update)" "failed|could not reach GitHub"
jsonok "offline app check is still JSON" "$($CTL check-app-update)"
rm -f "$FX/offline"

echo "== 12. lifecycle: upgrade keeps everything, uninstall removes everything"
up_and_running; setting TS_HOSTNAME keepme
mkdir -p "$NP/_install"; install_app "$NP/_install/tailscale"
sh "$NP/_install/tailscale/before_apkg.sh" >/dev/null 2>&1
sh "$APP/stop.sh" "$APP" >/dev/null 2>&1; sh "$APP/clean.sh" "$APP" >/dev/null 2>&1
sh "$APP/preinst.sh" "$APP" >/dev/null 2>&1; sh "$APP/remove.sh" "$APP" >/dev/null 2>&1
check "old app folder removed during upgrade" test ! -e "$APP"
check "persistent data kept during upgrade" test -x "$CONF/bin/tailscaled"
sh "$NP/_install/tailscale/install.sh" "$NP/_install/tailscale" "$NP" >/dev/null 2>&1
sh "$APP/init.sh" "$APP" >/dev/null 2>&1; sh "$APP/start.sh" "$APP" >/dev/null 2>&1
check "app folder in place after upgrade" test -x "$APP/bin/tailscale-ctl.sh"
has "settings kept" "$(cat $CONF/settings.conf)" "TS_HOSTNAME=keepme"
has "still logged in after upgrade" "$($CTL status)" '"BackendState": "Running"'
eq "one daemon after upgrade" "$(daemons)" 1
eq "one loop after upgrade" "$(loops)" 1
check "dashboard links restored" test -e /var/www/apps/tailscale/api.php
check "upgrade markers cleaned up" sh -c "[ ! -e /tmp/tailscale_apkg_upgrade ] && [ ! -e /var/run/tailscale_apkg_upgrade ]"
hasnt "no logout during upgrade" "$(cat $FAKE/calls.log)" "logout"
sh "$APP/stop.sh" "$APP" >/dev/null 2>&1; sh "$APP/clean.sh" "$APP" >/dev/null 2>&1; sh "$APP/remove.sh" "$APP" >/dev/null 2>&1
has "uninstall logs the node out" "$(cat $FAKE/calls.log)" "logout"
check "uninstall removes the app" test ! -e "$APP"
check "uninstall removes the persistent data" test ! -e "$CONF"
check "uninstall removes the dashboard links" test ! -e /var/www/apps/tailscale
eq "no daemon after uninstall" "$(daemons)" 0
eq "no loop after uninstall" "$(loops)" 0

echo "== 13. alerts are taken away once they no longer apply"
up_and_running; quiet_loop; set_latest stable "$V2"
$CTL notify-check >/dev/null 2>&1
has "the kind of the open alert is remembered" "$(cat $CONF/notify.state)" "ALERT_OPEN=tailscale"
$CTL update >/dev/null 2>&1; quiet_loop
eq "installing the update takes its reminder away" "$(tail -1 $FAKE/alerts.log)" "CLEAR"
hasnt "and it is forgotten" "$(cat $CONF/notify.state)" "ALERT_OPEN=tailscale"
set_app_latest 9.9.9; $CTL notify-check >/dev/null 2>&1
has "an app alert is showing" "$(tail -1 $FAKE/alerts.log)" "ALERT| Tailscale app 9.9.9 is out"
sed -i "s/^Version:.*/Version:            9.9.9/" "$APP/apkg.rc"; $CTL start >/dev/null 2>&1; quiet_loop
eq "the first start of the updated app takes its alert away" "$(tail -1 $FAKE/alerts.log)" "CLEAR"
sed -i "s/^Version:.*/Version:            $APPV/" "$APP/apkg.rc"; set_app_latest "$APPV"
echo NeedsLogin > "$FAKE/backend"; $CTL notify-check >/dev/null 2>&1
has "a logged-out alert is showing" "$(tail -1 $FAKE/alerts.log)" "is logged out"
TS_AUTHKEY="$GOODKEY" $CTL login >/dev/null 2>&1
eq "logging in takes the logged-out alert away" "$(tail -1 $FAKE/alerts.log)" "CLEAR"
date -u -d "@$(( $(date +%s) + 3*86400 + 600 ))" +%Y-%m-%dT%H:%M:%SZ > "$FAKE/keyexpiry"; $CTL notify-check >/dev/null 2>&1
has "a key-expiry alert is showing" "$(tail -1 $FAKE/alerts.log)" "expires in 3 day"
rm -f "$FAKE/keyexpiry"; $CTL notify-check >/dev/null 2>&1
eq "disabling key expiry takes that alert away" "$(tail -1 $FAKE/alerts.log)" "CLEAR"
setting TS_AUTO_UPDATE 1; set_latest stable "$V3"; $CTL notify-check >/dev/null 2>&1; quiet_loop
has "the result of an automatic update is reported" "$(tail -1 $FAKE/alerts.log)" "updated automatically"
$CTL notify-check >/dev/null 2>&1; quiet_loop
has "and stays until it is read" "$(tail -1 $FAKE/alerts.log)" "updated automatically"
: > "$FAKE/alerts.log"; rm -f "$CONF/notify.state"; $CTL notify-check >/dev/null 2>&1; $CTL start >/dev/null 2>&1; quiet_loop
eq "nothing is cleared when no alert of ours is open" "$(grep -c CLEAR $FAKE/alerts.log)" 0
# The user dismissed our alert by hand; the bell list now only holds one of the firmware itself.
echo NeedsLogin > "$FAKE/backend"; $CTL notify-check >/dev/null 2>&1
mkdir -p /usr/local/config; echo "<config><item><alertCode>1501</alertCode><parameter>Plex 2.0</parameter></item></config>" > /usr/local/config/alert.xml
: > "$FAKE/alerts.log"; TS_AUTHKEY="$GOODKEY" $CTL login >/dev/null 2>&1
eq "an alert the user already dismissed is not cleared again" "$(grep -c CLEAR $FAKE/alerts.log)" 0
hasnt "but it is forgotten" "$(cat $CONF/notify.state)" "ALERT_OPEN=login"
echo NeedsLogin > "$FAKE/backend"; rm -f "$CONF/notify.state"; echo "LAST_CONNECTED=1" > "$CONF/notify.state"; $CTL notify-check >/dev/null 2>&1
echo "<config><item><alertCode>1501</alertCode><parameter>Tailscale on this NAS is logged out.</parameter></item></config>" > /usr/local/config/alert.xml
: > "$FAKE/alerts.log"; TS_AUTHKEY="$GOODKEY" $CTL login >/dev/null 2>&1
eq "an alert of ours that is still in the list is cleared" "$(grep -c CLEAR $FAKE/alerts.log)" 1
# Coming from a version that did not record its alerts (up to 1.0.22).
quiet_loop; printf 'LAST_CONNECTED=1\nLAST_APP_NOTIFIED=1\nLAST_APP_NOTIFIED_VERSION=%s\n' "$APPV" > "$CONF/notify.state"
echo "<config><item><alertCode>1501</alertCode><parameter>Tailscale app $APPV is out (you have 1.0.0). Open Apps</parameter></item></config>" > /usr/local/config/alert.xml
: > "$FAKE/alerts.log"; $CTL start >/dev/null 2>&1; quiet_loop
eq "an alert left by an older version is cleared after the update" "$(grep -c CLEAR $FAKE/alerts.log)" 1
printf 'LAST_CONNECTED=1\nLAST_APP_NOTIFIED=1\nLAST_APP_NOTIFIED_VERSION=%s\n' "$APPV" > "$CONF/notify.state"
echo "<config><item><alertCode>1501</alertCode><parameter>Plex 2.0</parameter></item></config>" > /usr/local/config/alert.xml
: > "$FAKE/alerts.log"; $CTL start >/dev/null 2>&1; quiet_loop
eq "but nothing is cleared when that alert is not in the list" "$(grep -c CLEAR $FAKE/alerts.log)" 0
rm -f /usr/local/config/alert.xml

echo
echo "== $pass passed, $failed failed"
[ "$failed" -eq 0 ]
