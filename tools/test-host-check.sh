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

check() { # check HOST expect(allow|deny)
    out="$(env ${ENVMODE:-} "$PHP" -r '
        $_SERVER = ["REQUEST_METHOD"=>"POST","HTTP_X_REQUESTED_WITH"=>"XMLHttpRequest",
                    "HTTP_HOST"=>$argv[1],"HTTP_ORIGIN"=>"http://".$argv[1],"SERVER_ADDR"=>"127.0.0.1"];
        $_GET["action"] = "notify_status_probe";
        include $argv[2];' "$1" "$API" 2>&1)"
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
    check evil.example deny
    check "$HOST_NAME.evil.example" deny
    check "nas.attacker.example" deny
done
exit $fail
