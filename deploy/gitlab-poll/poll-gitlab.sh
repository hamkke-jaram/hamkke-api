#!/usr/bin/env bash
# Fetch and build changed GitLab releases on the existing Linux EC2 host.
set -Eeuo pipefail
umask 077

check_only=false
case $#:${1-} in
    0:) ;;
    1:--check) check_only=true ;;
    *) echo 'Usage: hamkke-gitlab-poll [--check]' >&2; exit 2 ;;
esac
[[ $EUID == 0 ]] || { echo 'Run the installed worker as root.' >&2; exit 2; }

deploy=/opt/hamkke/hamkke-api/deploy
publisher=/usr/local/libexec/hamkke-gitlab-publish
state=/var/lib/hamkke-gitlab-poll
upload_root=/home/ubuntu/hamkke-upload
keys=/etc/hamkke-gitlab
known_hosts=$keys/known_hosts
web_key=$keys/web_ed25519
api_key=$keys/api_ed25519
web_url=git@gitlab.com:hamkke-jaram/hamkke-web.git
api_url=git@gitlab.com:hamkke-jaram/hamkke-api.git
web_image=${HAMKKE_WEB_BUILD_IMAGE:-docker.io/library/node:22-bookworm}
api_image=${HAMKKE_API_BUILD_IMAGE:-docker.io/library/eclipse-temurin:21-jdk-jammy}
web_memory=${HAMKKE_WEB_MEMORY_MIB:-320}
api_memory=${HAMKKE_API_MEMORY_MIB:-344}
web_swap=${HAMKKE_WEB_SWAP_MIB:-0}
api_swap=${HAMKKE_API_SWAP_MIB:-0}
web_node_heap=${HAMKKE_WEB_NODE_HEAP_MIB:-220}
build_uid=65534
ref=refs/heads/main
work=
stage=
build_container=
phase='checking deployment configuration'

fail() { printf '%s\n' "$*" >&2; exit 1; }
sha() { sha256sum -- "$1" | cut -d' ' -f1; }
is_commit() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }
root_file() {
    local mode
    [[ -f $1 && ! -L $1 && $(stat -c %u -- "$1") == 0 ]] || return 1
    mode=$(stat -c %a -- "$1")
    (( (8#$mode & 0022) == 0 ))
}
private_key() { root_file "$1" && [[ $(stat -c %a -- "$1") == 600 || $(stat -c %a -- "$1") == 400 ]]; }
compose() { docker compose --project-directory "$deploy" -f "$deploy/docker-compose.yml" -f "$deploy/compose.ec2-pc.yml" "$@"; }

finish() {
    local result=$?
    trap - EXIT
    if [[ -n $build_container ]]; then docker rm -f "$build_container" >/dev/null 2>&1 || true; fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
    if (( result != 0 )); then printf 'GitLab poll stopped during %s (exit %s).\n' "$phase" "$result" >&2; fi
    exit "$result"
}
trap finish EXIT
trap 'exit 143' TERM

[[ -d $keys && ! -L $keys && $(stat -c %u -- "$keys") == 0 && $(stat -c %a -- "$keys") == 700 ]] ||
    fail 'Install the root-only /etc/hamkke-gitlab directory first.'
private_key "$web_key" && private_key "$api_key" && ! cmp -s -- "$web_key" "$api_key" || fail 'Install both distinct read-only GitLab keys (0400 or 0600).'
root_file "$known_hosts" || fail 'Install a root-owned pinned GitLab known_hosts file first.'
ssh-keygen -F gitlab.com -f "$known_hosts" >/dev/null || fail 'No pinned gitlab.com host key.'
root_file "$deploy/docker-compose.yml" && root_file "$deploy/compose.ec2-pc.yml" || fail 'The root-owned application Compose files are missing.'

exec 9>/run/lock/hamkke-gitlab-build.lock
if ! flock -n 9; then echo 'Another GitLab poll is running.'; exit 0; fi

gitlab() {
    local identity=$1; shift
    local ssh_command="ssh -F /dev/null -i $identity -o IdentityAgent=none -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o UserKnownHostsFile=$known_hosts -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=2"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$ssh_command" \
        timeout --kill-after=5s 90s git -c core.hooksPath=/dev/null "$@"
}

published_revision() {
    local result revision
    result=$(gitlab "$1" ls-remote --exit-code "$2" "$ref") || return 1
    revision=${result%%$'\t'*}
    is_commit "$revision" && [[ $result == "$revision"$'\t'"$ref" ]] || return 1
    printf '%s\n' "$revision"
}

export_revision() {
    local name=$1 identity=$2 url=$3 revision=$4
    local bare=$work/$name.git source=$work/$name
    mkdir -m 0755 -- "$source"
    git -c core.hooksPath=/dev/null init --bare --quiet "$bare"
    gitlab "$identity" --git-dir="$bare" fetch --quiet --depth=1 --no-tags "$url" "$ref"
    [[ $(git --git-dir="$bare" rev-parse --verify FETCH_HEAD) == "$revision" ]] || fail "$name main moved after polling."
    git --git-dir="$bare" archive --format=tar "$revision" | tar -xf - --no-same-owner -C "$source"
    # Container processes receive only their own exported tree, never these Git objects or the SSH credentials.
    chown -hR "$build_uid:$build_uid" -- "$source"
}

running_revision() {
    local cid=$1 image revision
    image=$(docker inspect --format '{{.Image}}' "$cid") || return 1
    revision=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image") || return 1
    is_commit "$revision" || return 1
    printf '%s\n' "$revision"
}

require_memory() {
    local component=$1 memory=$2 swap=$3 available swap_free required_ram required_swap
    local -r web_memory_limit_mib=768 api_memory_limit_mib=1280
    local memory_limit_mib spill_ram_floor_mib=380
    case $component in
        web) memory_limit_mib=$web_memory_limit_mib ;;
        api) memory_limit_mib=$api_memory_limit_mib ;;
        *) fail 'Unknown build component.' ;;
    esac
    [[ $memory =~ ^[1-9][0-9]{2,3}$ && $swap =~ ^(0|[1-9][0-9]{0,3})$ ]] &&
        (( memory >= 240 && memory <= memory_limit_mib && swap <= 2048 )) ||
        fail "$component build memory must be 240–$memory_limit_mib MiB and extra swap 0–2048 MiB."
    if [[ $component == api ]] && (( memory > web_memory_limit_mib )); then spill_ram_floor_mib=700; fi
    read -r available swap_free < <(awk '/^MemAvailable:/{ram=$2} /^SwapFree:/{swap=$2} END{print ram,swap}' /proc/meminfo)
    [[ $available =~ ^[0-9]+$ && $swap_free =~ ^[0-9]+$ ]] || fail 'Cannot measure build headroom.'
    required_ram=$(( (memory + 55) * 1024 ))
    required_swap=$(( (swap + 64) * 1024 ))
    if (( swap > 0 && required_ram > spill_ram_floor_mib * 1024 && available < required_ram )); then
        # Reserve spill space for existing inactive pages before admitting the build.
        required_swap=$(( required_swap + required_ram - available ))
        required_ram=$((spill_ram_floor_mib * 1024))
    fi
    (( available >= required_ram )) || fail "Insufficient RAM for the capped $phase. Existing services stay active."
    (( swap == 0 || swap_free >= required_swap )) || fail "Insufficient configured swap for the capped $phase. Existing services stay active."
}

run_build() {
    local name=$1 image=$2 memory=$3 swap=$4; shift 4
    local pid_limit=128
    if [[ $name == api ]]; then pid_limit=384; fi
    require_memory "$name" "$memory" "$swap"
    build_container=hamkke-gitlab-build-$upload_id-$name
    timeout --kill-after=20s 18m docker run --rm --pull=missing --name "$build_container" --init \
        --user "$build_uid:$build_uid" --read-only --network bridge --cap-drop ALL --security-opt no-new-privileges \
        --cpus 0.65 --memory "${memory}m" --memory-swap "$((memory+swap))m" --pids-limit "$pid_limit" --log-driver none --ulimit core=0:0 \
        --tmpfs /tmp:rw,nosuid,nodev,size=32m,mode=1777 \
        --mount "type=bind,source=$work/$name,target=/work" --workdir /work "$image" "$@"
    build_container=
}

plain_tree() {
    [[ -d $1 && ! -L $1 && -z $(find "$1" -xdev ! -type d ! -type f -print -quit) ]] || fail 'Build output contains a non-regular file.'
}

phase='reading deployed revisions'
api=$(compose ps -q api)
web=$(compose ps -q web)
db=$(compose ps -q mysql)
if [[ -z $api || -z $web || -z $db ]]; then
    echo 'The application is stopped. GitLab poll will not start it.'
    exit 0
fi
running_web=$(running_revision "$web") || fail 'The running web image has no valid OCI revision.'
running_api=$(running_revision "$api") || fail 'The running API image has no valid OCI revision.'

phase='polling GitLab main'
web_target=$(published_revision "$web_key" "$web_url") || echo 'Unable to read hamkke-web main with its deploy key.' >&2
api_target=$(published_revision "$api_key" "$api_url") || echo 'Unable to read hamkke-api main with its deploy key.' >&2
printf 'GitLab heads: web=%s api=%s. Running: web=%s api=%s.\n' "${web_target:-unavailable}" "${api_target:-unavailable}" "$running_web" "$running_api"
result=0
if [[ -z $web_target || -z $api_target ]]; then result=1; fi
if $check_only || [[ ${web_target:-$running_web} == "$running_web" && ${api_target:-$running_api} == "$running_api" ]]; then exit "$result"; fi

phase='preparing isolated build'
root_file "$publisher" && [[ -x $publisher ]] || fail 'Install the fixed root-owned publisher first.'
[[ -d $state && ! -L $state && $(stat -c %u -- "$state") == 0 && $(stat -c %a -- "$state") == 700 ]] || fail 'Build state directory is missing or insecure.'
[[ -d $upload_root && ! -L $upload_root ]] || fail 'Existing release upload directory is missing.'
[[ $web_image =~ ^(docker\.io/library/)?node[:@][A-Za-z0-9._:@-]+$ && $api_image =~ ^(docker\.io/library/)?eclipse-temurin[:@][A-Za-z0-9._:@-]+$ ]] ||
    fail 'Build images must use the official Node and Temurin repositories.'
build_web() {
    phase='exporting web source'
    require_memory web "$web_memory" "$web_swap"
    [[ $web_node_heap =~ ^[1-9][0-9]{2,3}$ ]] && (( web_node_heap >= 220 && web_node_heap <= web_memory + web_swap - 100 )) ||
        fail 'The Node heap must be at least 220 MiB and leave 100 MiB for native allocations and other build processes.'
    export_revision web "$web_key" "$web_url" "$target"
    phase='web build and tests'
    run_build web "$web_image" "$web_memory" "$web_swap" env "NODE_OPTIONS=--max-old-space-size=$web_node_heap" sh -ec '
        export CI=true VITE_API_ORIGIN= VITE_AI_ORIGIN= npm_config_cache=/work/.npm-cache
        npm ci --no-audit --no-fund
        npm run test -- --maxWorkers 1
        npm run check:expressions
        npm run build
    '
    phase='staging web artifacts'
    plain_tree "$work/web/dist"
    [[ -f $work/web/dist/index.html && -f $work/web/nginx.conf && ! -L $work/web/nginx.conf ]]
    tar -czf "$stage/web.tgz" -C "$work/web/dist" .
    install -m 0600 "$work/web/nginx.conf" "$stage/nginx.conf"
    web_hash=$(sha "$stage/web.tgz")
    nginx_hash=$(sha "$stage/nginx.conf")
    entry_hash=$(sha "$work/web/dist/index.html")
}

build_api() {
    phase='exporting API source'
    require_memory api "$api_memory" "$api_swap"
    export_revision api "$api_key" "$api_url" "$target"
    phase='API build and tests'
    run_build api "$api_image" "$api_memory" "$api_swap" sh -ec '
        export GRADLE_USER_HOME=/work/.gradle-run JAVA_TOOL_OPTIONS="-XX:ActiveProcessorCount=1 -XX:+UseSerialGC"
        cat > /tmp/hamkke-capped-test.gradle <<"GRADLE"
allprojects {
    tasks.withType(Test).configureEach {
        maxParallelForks = 1
        maxHeapSize = "224m"
        jvmArgs "-XX:MaxMetaspaceSize=180m", "-XX:ReservedCodeCacheSize=32m"
    }
}
GRADLE
        sh ./gradlew --no-daemon --no-watch-fs --max-workers=1 --console=plain \
          "-Dorg.gradle.jvmargs=-Xms32m -Xmx224m -XX:MaxMetaspaceSize=176m -XX:ReservedCodeCacheSize=32m" \
          --init-script /tmp/hamkke-capped-test.gradle test bootJar
    '
    phase='staging API artifacts'
    [[ -d $work/api/build/libs && ! -L $work/api/build && ! -L $work/api/build/libs ]]
    shopt -s nullglob
    jars=("$work/api"/build/libs/hamkke-jaram-api-*.jar)
    [[ ${#jars[@]} == 1 && -f ${jars[0]} && ! -L ${jars[0]} ]]
    install -m 0600 "${jars[0]}" "$stage/app.jar"
    api_hash=$(sha "$stage/app.jar")
}

refresh_component() {
    local name=$1 target=$2 identity=$3 url=$4
    local upload_id web_hash=- api_hash=- nginx_hash=- entry_hash=- web_revision api_revision status
    local active_web active_api active_target
    phase="checking $name is still eligible for a build"
    active_target=$(compose ps -q "$name")
    if [[ -z $active_target || -z $(compose ps -q mysql) ]]; then
        echo 'Application stopped before the build. It remains stopped.'
        return 0
    fi
    if [[ $(running_revision "$active_target") == "$target" ]]; then
        printf 'GitLab %s=%s is already running.\n' "$name" "$target"
        return 0
    fi
    phase="preparing $name build"
    work=$(mktemp -d "$state/build.XXXXXXXX")
    upload_id=$(tr -d '-' < /proc/sys/kernel/random/uuid)
    [[ $upload_id =~ ^[0-9a-f]{32}$ ]] || fail 'Could not assign a release upload ID.'
    mkdir -m 0700 -- "$upload_root/gitlab-$upload_id"
    stage=$upload_root/gitlab-$upload_id
    if [[ $name == api ]]; then build_api; else build_web; fi

    phase="confirming $name GitLab revision and running services"
    [[ $(published_revision "$identity" "$url") == "$target" ]] || fail "$name main moved during build. The next poll will retry."
    active_web=$(compose ps -q web)
    active_api=$(compose ps -q api)
    if [[ -z $active_web || -z $active_api || -z $(compose ps -q mysql) ]]; then
        echo 'Application stopped during the build. It remains stopped.'
        return 0
    fi
    web_revision=$(running_revision "$active_web") || fail 'The current web revision is unknown.'
    api_revision=$(running_revision "$active_api") || fail 'The current API revision is unknown.'
    if [[ $name == api ]]; then api_revision=$target; else web_revision=$target; fi

    # The publisher acquires the shared release lock and validates current OCI
    # labels again. A concurrent change to the companion component would require
    # an artifact we deliberately did not build, so it cannot be rolled back here.
    phase="publishing and verifying $name release"
    if "$publisher" "$upload_id" "$web_revision" "$api_revision" "$web_hash" "$api_hash" "$nginx_hash" "$entry_hash" refresh; then
        printf 'GitLab verified %s=%s.\n' "$name" "$target"
    else
        status=$?
        if (( status == 3 )); then echo 'Application stopped during the build. It remains stopped.'; return 0; fi
        return "$status"
    fi
}

# Wait for each independent, capped build. Launching it as an asynchronous
# subshell preserves errexit while this process collects both outcomes.
if [[ -n $api_target && $api_target != "$running_api" ]]; then
    ( trap finish EXIT; refresh_component api "$api_target" "$api_key" "$api_url" ) &
    if ! wait "$!"; then result=1; fi
fi
if [[ -n $web_target && $web_target != "$running_web" ]]; then
    ( trap finish EXIT; refresh_component web "$web_target" "$web_key" "$web_url" ) &
    if ! wait "$!"; then result=1; fi
fi
phase='one or more independent updates'
exit "$result"
