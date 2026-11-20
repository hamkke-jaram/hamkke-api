#!/usr/bin/env bash
# Exercise the worker control flow with synthetic Git, Docker and publisher functions.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HAMKKE_POLL_TEST_DIR=$tmp
export WEB_OLD=1111111111111111111111111111111111111111 WEB_NEW=2222222222222222222222222222222222222222
export API_OLD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa API_NEW=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
export API_CONCURRENT=cccccccccccccccccccccccccccccccccccccccc

cat > "$tmp/mocks.sh" <<'MOCKS'
state=$HAMKKE_POLL_TEST_DIR/state
upload_root=$HAMKKE_POLL_TEST_DIR/upload
publisher=$HAMKKE_POLL_TEST_DIR/publisher
web_url=web
api_url=api
root_file() { return 0; }
stat() {
    if [[ $2 == %a ]]; then printf '700\n'; else printf '0\n'; fi
}
compose() { printf '%s\n' "${@: -1}"; }
published_revision() {
    if [[ $2 == api && ${SCENARIO:-} == fetch_api_fails ]]; then return 1; fi
    cat "$HAMKKE_POLL_TEST_DIR/$2-target"
}
running_revision() { cat "$HAMKKE_POLL_TEST_DIR/$1-running"; }
require_memory() { return 0; }
export_revision() { mkdir -p -- "$work/$1"; }
run_build() {
    printf 'build %s\n' "$1" >> "$HAMKKE_POLL_TEST_DIR/events"
    if [[ $1 == api && ${SCENARIO:-} == api_fails ]]; then return 21; fi
    if [[ $1 == web ]]; then
        mkdir -p -- "$work/web/dist"
        printf '<title>Synthetic release</title>\n' > "$work/web/dist/index.html"
        printf 'synthetic configuration\n' > "$work/web/nginx.conf"
        if [[ ${SCENARIO:-} == companion_moved ]]; then
            printf '%s\n' "$API_CONCURRENT" > "$HAMKKE_POLL_TEST_DIR/api-running"
        fi
        if [[ ${SCENARIO:-} == moved_main ]]; then
            printf '%s\n' "$WEB_OLD" > "$HAMKKE_POLL_TEST_DIR/web-target"
        fi
    else
        mkdir -p -- "$work/api/build/libs"
        printf 'synthetic artifact\n' > "$work/api/build/libs/hamkke-jaram-api-1.jar"
    fi
}
MOCKS

cat > "$tmp/publisher" <<'PUBLISHER'
#!/usr/bin/env bash
set -euo pipefail
current_web=$(cat "$HAMKKE_POLL_TEST_DIR/web-running")
current_api=$(cat "$HAMKKE_POLL_TEST_DIR/api-running")
if [[ $4 == - ]]; then [[ $2 == "$current_web" && $6 == - && $7 == - ]]; else [[ $2 != "$current_web" && $6 != - && $7 != - ]]; fi
if [[ $5 == - ]]; then [[ $3 == "$current_api" ]]; else [[ $3 != "$current_api" ]]; fi
[[ $4 == - || $5 == - ]]
printf 'publish %s %s\n' "$2" "$3" >> "$HAMKKE_POLL_TEST_DIR/events"
printf '%s\n' "$2" > "$HAMKKE_POLL_TEST_DIR/web-running"
printf '%s\n' "$3" > "$HAMKKE_POLL_TEST_DIR/api-running"
PUBLISHER
chmod 700 "$tmp/publisher"
mkdir -p -- "$tmp/state" "$tmp/upload"
printf '11111111-2222-3333-4444-555555555555\n' > "$tmp/uuid"

# Redirect every fixed operating location before running any assignment or command.
awk '
    /^\[\[ \$EUID == 0/ { next }
    /^\[\[ -d \$keys/ { omit=1 }
    /^exec 9>\/run\/lock\// { omit=1 }
    /^gitlab\(\)/ { omit=0 }
    /^phase=.*reading deployed revisions/ { print "source \"$HAMKKE_POLL_TEST_DIR/mocks.sh\"" }
    { if (!omit) { gsub(/\/proc\/sys\/kernel\/random\/uuid/, "\"$HAMKKE_POLL_TEST_DIR/uuid\""); print } }
' "$root/poll-gitlab.sh" > "$tmp/worker.sh"

prepare() {
    export SCENARIO=$1
    printf '%s\n' "$WEB_OLD" > "$tmp/web-running"
    printf '%s\n' "$API_OLD" > "$tmp/api-running"
    printf '%s\n' "$2" > "$tmp/web-target"
    printf '%s\n' "$3" > "$tmp/api-target"
    : > "$tmp/events"
}
run() {
    local expected=$1 code=0
    shift
    bash "$tmp/worker.sh" "$@" > "$tmp/result" 2>&1 || code=$?
    if [[ $code != "$expected" ]]; then cat "$tmp/result"; exit 1; fi
}

prepare check "$WEB_NEW" "$API_NEW"
run 0 --check
[[ ! -s $tmp/events ]]

prepare unchanged "$WEB_OLD" "$API_OLD"
run 0
[[ ! -s $tmp/events ]]

prepare api_only "$WEB_OLD" "$API_NEW"
run 0
[[ $(cat "$tmp/events") == $'build api\n'"publish $WEB_OLD $API_NEW" ]]

prepare both_changed "$WEB_NEW" "$API_NEW"
run 0
[[ $(cat "$tmp/events") == "$(printf 'build api\npublish %s %s\nbuild web\npublish %s %s' "$WEB_OLD" "$API_NEW" "$WEB_NEW" "$API_NEW")" ]]

prepare api_fails "$WEB_NEW" "$API_NEW"
run 1
[[ $(cat "$tmp/events") == $'build api\nbuild web\n'"publish $WEB_NEW $API_OLD" ]]

prepare fetch_api_fails "$WEB_NEW" "$API_OLD"
run 1
[[ $(cat "$tmp/events") == $'build web\n'"publish $WEB_NEW $API_OLD" ]]

prepare companion_moved "$WEB_NEW" "$API_OLD"
run 0
[[ $(cat "$tmp/events") == $'build web\n'"publish $WEB_NEW $API_CONCURRENT" ]]

prepare moved_main "$WEB_NEW" "$API_OLD"
run 1
[[ $(cat "$tmp/events") == 'build web' ]]

{
    echo 'set -euo pipefail'
    echo 'phase=guard-test'
    echo 'fail() { echo "$*" >&2; exit 1; }'
    awk '
        /^require_memory\(\)/ { copy=1 }
        copy { gsub(/\/proc\/meminfo/, "\"$HAMKKE_POLL_TEST_DIR/meminfo\""); print }
        copy && /^}/ { exit }
    ' "$root/poll-gitlab.sh"
    echo 'require_memory "$@"'
} > "$tmp/guard.sh"

guard() {
    local wanted=$1 component=$2 memory=$3 swap=$4 available=$5 swap_free=$6 status=0
    printf 'MemAvailable: %s kB\nSwapFree: %s kB\n' "$((available*1024))" "$((swap_free*1024))" > "$tmp/meminfo"
    bash "$tmp/guard.sh" "$component" "$memory" "$swap" > "$tmp/result" 2>&1 || status=$?
    if [[ $status != "$wanted" ]]; then cat "$tmp/result"; exit 1; fi
}

guard 0 api 1280 320 700 1019
guard 1 api 1280 320 699 2048
guard 1 api 1280 320 700 1018
guard 1 api 1280 0 700 2048
guard 1 web 1280 320 1400 2048
guard 0 web 768 768 380 1275

echo 'GitLab poll passed eight isolated flow checks and six memory guard checks.'
