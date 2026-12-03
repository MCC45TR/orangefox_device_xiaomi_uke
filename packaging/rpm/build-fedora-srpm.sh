#!/usr/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail
export LC_ALL=C
umask 077

if [[ $# != 2 || -e ${2:-} || -L ${2:-} ]]; then
    echo "Usage: ${0##*/} PINNED_JSONCPP_CHECKOUT NEW_OUTPUT_DIRECTORY" >&2
    exit 2
fi
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(git -C "$here" rev-parse --show-toplevel)
revision=$(git -C "$repo" rev-parse HEAD)
jsoncpp=$(realpath -e -- "$1")
jsoncpp_revision=8f65e4b14b9946910e1519231097870b5953b00f
[[ $(git -C "$jsoncpp" rev-parse --show-toplevel) == "$jsoncpp" &&
   $(git -C "$jsoncpp" rev-parse HEAD) == "$jsoncpp_revision" ]]
output=$(realpath -m -- "$2")
spec=packaging/rpm/uke-recoveryctl.spec
control=src/device/xiaomi/uke
version=$(git -C "$repo" show "$revision:$spec" | awk '$1=="Version:" {print $2}')
[[ $version =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]
export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH=$(git -C "$repo" show -s --format=%ct "$revision")
release=uke-recoveryctl-$version

work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
source=$work/$release
rpm_dir=$work/rpm
mkdir -p -- "$source/vendor/jsoncpp" "$rpm_dir/"{SOURCES,SPECS,BUILD,BUILDROOT,RPMS,SRPMS} "$work/result"
git -C "$repo" archive "$revision" -- "$control/recoveryctl" "$control/ure-device-identity.hpp" \
    "$control/ure-telemetry.hpp" "$control/clock-sync/clock-mount-policy.hpp" \
    scripts/receive-backup.sh tests/check-backup.sh | tar -xf - -C "$source"
git -C "$jsoncpp" archive "$jsoncpp_revision" -- LICENSE include/json src/lib_json |
    tar -xf - -C "$source/vendor/jsoncpp"
printf 'recoveryctl %s\njsoncpp %s\n' "$revision" "$jsoncpp_revision" > "$source/SOURCE-REVISIONS"
(
    cd -- "$source"
    find . -type f ! -name SOURCE-FILES.sha256 -print0 | sort -z |
        xargs -0 -- sha256sum > SOURCE-FILES.sha256
)
tar -C "$work" --format=gnu --sort=name --mtime="@${SOURCE_DATE_EPOCH}" \
    --owner=0 --group=0 --numeric-owner -cf - "$release" |
    xz -T1 -c > "$rpm_dir/SOURCES/$release.tar.xz"
git -C "$repo" show "$revision:$spec" > "$rpm_dir/SPECS/uke-recoveryctl.spec"
# RPM includes the expanded spec in the source package. Keep its paths
# relative to the staged directory so the random workspace stays out.
(
    cd -- "$work"
    rpmbuild -bs --target aarch64 --define '_topdir rpm' --define '_buildhost reproducible' \
        --define 'use_source_date_epoch_as_buildtime 1' rpm/SPECS/uke-recoveryctl.spec
)
shopt -s nullglob
packages=("$rpm_dir/SRPMS/"*.src.rpm)
[[ ${#packages[@]} == 1 ]]
install -m0644 -- "${packages[0]}" "$work/result/"
(
    cd -- "$work/result"
    sha256sum -- ./*.src.rpm > SHA256SUMS
)
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]]
