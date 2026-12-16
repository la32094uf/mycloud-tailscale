#!/bin/sh
# Test api.php's host check (DNS-rebinding guard) with the PHP CLI.
# Runs api.php with a fake POST for a mutating action and checks whether the
# request is refused as "not this NAS". Run twice in CI: with a normal
# environment and with an empty one (php-fpm on some firmware has no PATH).
set -u
cd "$(dirname "$0")/.."
API="$PWD/tailscale/web/api.php"
# Absolute path, so 'env -i' (empty PATH) still finds php outside /usr/bin (e.g. Homebrew).
PHP="$(command -v php)" || { echo "php not found"; exit 1; }
HOST_NAME="$("$PHP" -r 'echo strtolower(gethostname());')"
SEARCH="$(sed -n 's/^search[[:space:]]*\([^[:space:]]*\).*/\1/p' /etc/resolv.conf | head -1)"
fail=0
# OS5 dashboard names (device-local-<device id>.remotewd.com). DNS is stubbed below:
# WD_OK points at this "NAS" (SERVER_ADDR 192.0.2.61, one of api.php's own addresses),
# WD_ELSEWHERE at an address that is not ours, WD_LOOPBACK at 127.0.0.1 (also in
# own_names(), but never a WD registration). Unknown names fall through to real DNS.
WD_OK=device-local-0b5c3a52-1e1b-4c8e-9a7d-2f6e5d4c3b2a.remotewd.com
WD_ELSEWHERE=device-local-9f8e7d6c-5b4a-4c3d-8e2f-1a0b9c8d7e6f.remotewd.com
WD_LOOPBACK=device-local-7a6b5c4d-3e2f-4a1b-9c8d-7e6f5a4b3c2d.remotewd.com
WD_UNREGISTERED=device-local-00000000-0000-0000-0000-000000000000.remotewd.com
# The name the NAS's own firmware announces (api.php asks nasAdmin on loopback; stubbed
# here). It has no DNS record at all, as behind a router with DNS-rebind protection.
WD_ANNOUNCED=device-local-5e4d3c2b-1a0f-4e9d-8c7b-6a5f4e3d2c1b.remotewd.com

check() { # check HOST expect(allow|deny)
    out="$(env ${ENVMODE:-} "$PHP" -r '
        function resolve_ipv4($h) {
            $a = $GLOBALS["argv"];
            $fake = [$a[3] => ["192.0.2.61"], $a[3] . ".evil.example" => ["192.0.2.61"],
                     $a[4] => ["203.0.113.7"], $a[5] => ["127.0.0.1"]];
            return $fake[$h] ?? (@gethostbynamel($h) ?: []);
        }
        function nas_redirect_host() { return $GLOBALS["argv"][6]; }
        $_SERVER = ["REQUEST_METHOD"=>"POST","HTTP_X_REQUESTED_WITH"=>"XMLHttpRequest",
                    "HTTP_HOST"=>$argv[1],"HTTP_ORIGIN"=>"http://".$argv[1],"SERVER_ADDR"=>"192.0.2.61"];
        $_GET["action"] = "notify_status_probe";
        include $argv[2];' "$1" "$API" "$WD_OK" "$WD_ELSEWHERE" "$WD_LOOPBACK" "$WD_ANNOUNCED" 2>&1)"
    # An accepted request falls through to the action switch ("unknown action"); anything
    # else means php did not run the check at all, which must not count as "allow".
    case "$out" in *"does not recognise"*) got=deny ;; *"unknown action"*) got=allow ;; *) got=error ;; esac
    if [ "$got" = "$2" ]; then echo "ok    $2  $1"; else echo "FAIL  expected $2, got $got: $1"; echo "      $out" | head -c 300; echo; fail=1; fi
}

for ENVMODE in "" "-i"; do
    echo "== environment: ${ENVMODE:-normal}"
    check 192.168.1.50 allow
    check 10.0.0.7 allow
    check "[fe80::1]" allow
    check MyCloudPR4100 allow
    check nas allow
    # "<hostname>.<suffix>" cases need a single-label hostname, as on the NAS
    # (macOS, for one, reports "name.local").
    case "$HOST_NAME" in
        *.*) echo "skip  <hostname>.<suffix> cases: hostname '$HOST_NAME' is not a single label" ;;
        *)  check "$HOST_NAME.lan" allow
            check "$HOST_NAME.local" allow
            [ -n "$SEARCH" ] && check "$HOST_NAME.$SEARCH" allow ;;
    esac
    check "$WD_OK" allow
    check "$WD_OK:8543" allow
    check "$WD_ANNOUNCED:8543" allow       # announced by the firmware, no DNS needed
    check "$HOST_NAME.box" deny            # .box is a public TLD
    check evil.example deny
    check "$HOST_NAME.evil.example" deny
    check "nas.attacker.example" deny
    check "$WD_ELSEWHERE" deny             # registered, but not pointing at this NAS
    check "$WD_LOOPBACK" deny              # loopback is not this NAS for the visitor
    check "$WD_UNREGISTERED" deny          # does not resolve
    check "$WD_OK.evil.example" deny       # look-alike, even though it resolves to us
done
exit $fail
