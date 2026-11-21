#!/usr/bin/env bash
# Use a private, space-bounded build tree on a disposable Actions VM.
set -euo pipefail
umask 077
export LC_ALL=C LANG=C GIT_TERMINAL_PROMPT=0

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
[[ ${GITHUB_EVENT_NAME:-} == push && ${GITHUB_REF:-} == refs/heads/build/uke-recovery-image ]]
[[ $(uname -m) == x86_64 && -d ${RUNNER_TEMP:?} && -d ${GITHUB_WORKSPACE:?} ]]
df -hT "$RUNNER_TEMP" /mnt

# The hosted image preinstalls unrelated toolchains. Reclaim their space once
# before creating the build filesystem. Node used by Actions is runner-owned.
sudo rm -rf -- /usr/local/lib/android /usr/share/dotnet /usr/local/share/boost \
    /opt/ghc /usr/local/.ghcup /opt/microsoft /usr/local/share/chromium /usr/share/swift \
    /opt/hostedtoolcache
df -hT "$RUNNER_TEMP" /mnt

work=$(mktemp -d -p "$RUNNER_TEMP" uke-recovery.XXXXXXXX)
mkdir "$work/workspace"
loops=()
backing=()
mounted=false
cleanup() {
    local status=$? log
    cd "$RUNNER_TEMP"
    if (( status != 0 )); then
        shopt -s nullglob
        for log in "$work/workspace"/build/android-builds/job-*/build.log; do
            tail -n 110 -- "$log"
        done
        df -hT "$RUNNER_TEMP" /mnt "$work/workspace" || true
    fi
    if $mounted; then sudo umount "$work/workspace" || return; fi
    for loop in "${loops[@]}"; do sudo losetup -d "$loop" || true; done
    for file in "${backing[@]}"; do sudo rm -f -- "$file"; done
}
trap cleanup EXIT

root_device=$(stat -c %d "$work")
paths=("$work")
if [[ $(stat -c %d /mnt) != "$root_device" ]]; then paths+=(/mnt); fi
# Sparse loop images cap writes on every backing filesystem. One compressed
# workspace holds the checked-out tree, packed objects, compiler scratch and out.
if sudo modprobe btrfs; then
    for path in "${paths[@]}"; do
        read -r available < <(df -PB1 "$path" | awk 'NR==2 {print $4}')
        limit=$((available-8*1024*1024*1024))
        if (( limit < 1024*1024*1024 )); then continue; fi
        file=$(sudo mktemp -p "$path" uke-recovery-volume.XXXXXXXX)
        backing+=("$file")
        sudo truncate --size "$limit" "$file"
        loops+=("$(sudo losetup --find --show "$file")")
    done
    (( ${#loops[@]} > 0 ))
    sudo mkfs.btrfs --quiet --data single --metadata single "${loops[@]}"
    sudo mount -o compress=zstd:1,noatime "${loops[0]}" "$work/workspace"
    mounted=true
    sudo chown "$(id -u):$(id -g)" "$work/workspace"
fi

component="$work/workspace"
cp -a "$GITHUB_WORKSPACE/." "$component/"
cd "$component"
[[ $(git rev-parse HEAD) == "$GITHUB_SHA" ]]
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
sudo systemctl start "user@$(id -u).service"
systemd-run --user --quiet --wait --pipe -p MemoryMax=128M /usr/bin/true
bwrap --ro-bind / / --proc /proc -- /usr/bin/true
bash scripts/host-budget-policy.sh arm64
df -hT .
df -i .

repo_pin=d27d6829a84f488b7253ea693dcc429076c33914
repo_hash=1211b57b57e4122a9c546295a59b37d24068f1164d0e87bef096d5323c413e4f
repo_launcher="$work/repo"
curl --fail --silent --show-error --retry 3 --location \
    "https://gerrit.googlesource.com/git-repo/+/$repo_pin/repo?format=TEXT" | base64 -d > "$repo_launcher"
printf '%s  %s\n' "$repo_hash" "$repo_launcher" | sha256sum -c -
tree="$component/src/upstream/orangefox-android16"
lock_repo="$component/build/actions-manifest"
mkdir -p "$tree" "$lock_repo"
cp manifests/orangefox-android16-uke.lock.xml "$lock_repo/default.xml"
git init -q -b uke-pinned "$lock_repo"
git -C "$lock_repo" add default.xml
export GIT_AUTHOR_NAME='Uke Recovery CI' GIT_COMMITTER_NAME='Uke Recovery CI'
export GIT_AUTHOR_EMAIL='75160848+MCC45TR@users.noreply.github.com'
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
git -C "$lock_repo" commit -qm 'Record the exact Android recovery manifest'
(
    cd "$tree"
    # repo is the pinned upstream host-only manifest client.
    python3 "$repo_launcher" init --repo-url https://gerrit.googlesource.com/git-repo \
        --repo-rev refs/tags/v2.67 --no-clone-bundle --no-use-superproject \
        --depth=1 -u "file://$lock_repo" -b uke-pinned </dev/null
    [[ $(git -C .repo/repo rev-parse HEAD) == "$repo_pin" ]]
    python3 "$repo_launcher" sync --current-branch --no-tags --no-clone-bundle \
        --optimized-fetch --retry-fetches=3 --fail-fast -j4
    [[ $(wc -l < .repo/project.list) == 399 ]]
)
df -hT .

fetch_pin() {
    local path=$1 url=$2 pin=$3
    git init -q "$path"
    git -C "$path" fetch --quiet --depth=1 --no-tags "$url" "$pin"
    git -C "$path" checkout --quiet --detach FETCH_HEAD
    [[ $(git -C "$path" rev-parse HEAD) == "$pin" ]]
}
fetch_pin referances/upstream/wimlib https://github.com/ebiggers/wimlib.git \
    cd5e231c348c255ae5088873b5a66ee0eb96fa07
fetch_pin referances/upstream/dropbear https://github.com/mkj/dropbear.git \
    179de98f7b9584a309ffc48e39c61da940760740
for library in harfbuzz fribidi; do
    entry=$(jq -ce --arg name "$library" '.libraries[]|select(.name==$name)' manifests/text-layout.lock.json)
    fetch_pin "referances/upstream/$library" "$(jq -er .repository <<<"$entry")" "$(jq -er .commit <<<"$entry")"
done
fribidi=$(jq -ce '.libraries[]|select(.name=="fribidi")' manifests/text-layout.lock.json)
mkdir -p referances/upstream/fribidi-release
archive="referances/upstream/fribidi-release/fribidi-$(jq -er .version <<<"$fribidi").tar.xz"
curl -fsSL --retry 3 "$(jq -er .release_url <<<"$fribidi")" -o "$archive"
printf '%s  %s\n' "$(jq -er .release_sha256 <<<"$fribidi")" "$archive" | sha256sum -c -

stock_kernel="$component/referances/global-stock-kernel"
curl -fsSL --retry 3 --max-filesize 35432960 \
    'https://raw.githubusercontent.com/vember31/android_device_xiaomi_uke-kernel/107d12e8919b535ec5c29a5964f5f9d5ad987514/kernel' \
    -o "$stock_kernel"
printf '%s  %s\n' "$(jq -er .kernel_sha256 manifests/stock-kernel-source.json)" "$stock_kernel" |
    sha256sum -c -
bash scripts/prepare-build-tree.sh global-os3.0.303.0 --stock-kernel "$stock_kernel"
bash scripts/build-public.sh 4

image="$tree/out-public/target/product/uke/recovery.img"
artifact="$RUNNER_TEMP/uke-recovery-artifact"
mkdir "$artifact"
[[ $(stat -c %s "$image") == 104857600 ]]
bash scripts/audit-recovery-image.sh "$image" "$artifact/IMAGE-AUDIT.json"
cp -- "$image" "$artifact/recovery.img"
(cd "$artifact"; sha256sum recovery.img | tee SHA256SUMS)
