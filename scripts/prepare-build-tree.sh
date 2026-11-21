#!/usr/bin/env bash
# Prepare the ignored OrangeFox checkout from a verified stock firmware profile.
set -euo pipefail
for tool_name in rg jq git sha256sum tar gzip sed awk cmp cp mkdir; do
    command -v "$tool_name" >/dev/null || {
        printf 'Required host tool is unavailable: %s\n' "$tool_name" >&2
        exit 127
    }
done

component=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
profile=${1:?Usage: prepare-build-tree.sh PROFILE_ID [--stock-kernel PATH]}
shift
kernel_input=
case $# in
  0) ;;
  2)
    [[ $1 == --stock-kernel && $profile == global-os3.0.303.0 && -n $2 ]] || exit 2
    kernel_input=$2
    ;;
  *) exit 2 ;;
esac
tree="$component/src/upstream/orangefox-android16"
device_source="$component/src/device/xiaomi/uke"
device_target="$tree/device/xiaomi/uke"
firmware_manifest="$component/manifests/firmware.lock.json"
build_make="$tree/build/make"
vendor_directory_patch="$component/patches/0001-preserve-recovery-vendor-directory.patch"
copy_changed() { cmp -s -- "$1" "$2" || cp -- "$1" "$2"; }

entry=$(jq -ce --arg id "$profile" '.profiles[] | select(.id==$id and .download_status=="verified")' "$firmware_manifest") || {
  echo 'Unknown or unverified firmware profile' >&2
  exit 2
}
[[ -d $tree/.repo && -f $tree/build/envsetup.sh ]] || { echo 'OrangeFox source sync is incomplete' >&2; exit 1; }
[[ -d $device_source && ! -L $device_source ]] || { echo 'Project device source is unavailable' >&2; exit 1; }
soong_source="$tree/build/soong"
bash "$component/scripts/prepare-reviewed-patches.sh" "$soong_source" apply soong
bash "$component/scripts/prepare-reviewed-patches.sh" "$tree/build/blueprint" apply blueprint
bash "$component/scripts/prepare-reviewed-patches.sh" "$tree/system/vold" apply vold
bash "$component/scripts/prepare-android-text-layout.sh"
bash "$component/scripts/prepare-reviewed-patches.sh" "$tree/external/freetype" apply freetype
[[ -f $vendor_directory_patch ]] || { echo 'Recovery vendor directory patch is missing' >&2; exit 1; }
if git -C "$build_make" apply --unidiff-zero --reverse --check "$vendor_directory_patch" 2>/dev/null; then
  : # Already applied.
elif git -C "$build_make" apply --unidiff-zero --check "$vendor_directory_patch"; then
  git -C "$build_make" apply --unidiff-zero "$vendor_directory_patch"
else
  echo 'Unexpected build/make source; refusing to stage an unverified patch' >&2
  exit 1
fi

# Allow only the project recovery package to use the existing pinned Zstd codec.
codec_patch="$component/patches/0009-native-boot-audit-codecs.patch"
if git -C "$tree/external/zstd" apply --reverse --check "$codec_patch" 2>/dev/null; then
  :
elif git -C "$tree/external/zstd" apply --check "$codec_patch"; then
  git -C "$tree/external/zstd" apply "$codec_patch"
else
  echo 'Unexpected Zstd source visibility; refusing an unverified codec adapter' >&2; exit 1
fi

# Extract an immutable source snapshot into the active build tree. Do not run
# reference scripts. Only the project-owned Android adapter is staged with it.
wim_reference="$component/referances/upstream/wimlib"
wim_pin=cd5e231c348c255ae5088873b5a66ee0eb96fa07
wim_target="$tree/external/ure-wimlib"
[[ $(git -C "$wim_reference" rev-parse HEAD) == "$wim_pin" && -z $(git -C "$wim_reference" status --porcelain --untracked-files=no) ]]
if [[ ! -d $wim_target ]]; then
  mkdir -p "$wim_target"
  git -C "$wim_reference" archive "$wim_pin" | tar -xf - -C "$wim_target"
  printf '%s\n' "$wim_pin" > "$wim_target/.uke-linux-owned"
fi
[[ $(cat "$wim_target/.uke-linux-owned") == "$wim_pin" ]]
copy_changed "$component/configs/ure/wimlib-Android.bp" "$wim_target/Android.bp"
copy_changed "$component/configs/ure/wimlib-config.h" "$wim_target/config.h"

dropbear_reference="$component/referances/upstream/dropbear"
dropbear_pin=179de98f7b9584a309ffc48e39c61da940760740
dropbear_target="$tree/external/ure-dropbear"
[[ $(git -C "$dropbear_reference" rev-parse HEAD) == "$dropbear_pin" && -z $(git -C "$dropbear_reference" status --porcelain --untracked-files=no) ]]
if [[ ! -d $dropbear_target ]]; then
  mkdir -p "$dropbear_target"
  git -C "$dropbear_reference" archive "$dropbear_pin" | tar -xf - -C "$dropbear_target"
  printf '%s\n' "$dropbear_pin" > "$dropbear_target/.uke-linux-owned"
fi
[[ $(cat "$dropbear_target/.uke-linux-owned") == "$dropbear_pin" ]]
copy_changed "$component/configs/ure/dropbear-Android.bp" "$dropbear_target/Android.bp"
copy_changed "$component/configs/ure/dropbear-config.h" "$dropbear_target/config.h"
copy_changed "$component/configs/ure/dropbear-localoptions.h" "$dropbear_target/localoptions.h"
# The pinned defaults contain no multiline macro definitions. Match upstream's
# documented guard transform without executing the reference wrapper script.
if grep -E '^ *#define .*\\$' "$dropbear_target/src/default_options.h" >/dev/null; then
  echo 'Unexpected multiline Dropbear default macro' >&2; exit 1
fi
awk '/^ *#define / { print "#ifndef " $2; print; print "#endif"; next } { print }' \
  "$dropbear_target/src/default_options.h" > "$component/build/dropbear-options-guard.h"
copy_changed "$component/build/dropbear-options-guard.h" "$dropbear_target/default_options_guard.h"

region=$(jq -r .region <<<"$entry" | tr '[:upper:]' '[:lower:]')
archive_name=$(jq -r .url <<<"$entry")
archive_name=${archive_name##*/}
archive="$component/referances/firmware/$region/raw/$archive_name"
expected_sha=$(jq -r .sha256 <<<"$entry")
verified_archive_sha=
if [[ -n $kernel_input ]]; then
  kernel_pin="$component/manifests/stock-kernel-source.json"
  expected_kernel_sha=$(jq -er --arg profile "$profile" 'select(.firmware_profile==$profile) | .kernel_sha256' "$kernel_pin")
  expected_kernel_bytes=$(jq -er .kernel_bytes "$kernel_pin")
  [[ -f $kernel_input && $(stat -Lc %s -- "$kernel_input") == "$expected_kernel_bytes" ]] || {
    echo 'Stock kernel input does not match the locked size' >&2
    exit 1
  }
else
  [[ -f $archive && $(sha256sum "$archive" | cut -d' ' -f1) == "$expected_sha" ]] || {
    echo 'Firmware archive checksum does not match the lock' >&2
    exit 1
  }
  derived="$component/referances/firmware/$region/derived"
  boot=$(find "$derived" -type f -path '*/images/boot.img' -print -quit)
  [[ -n $boot ]] || { echo 'Run extract-boot-reference.sh first' >&2; exit 1; }
  verified_archive_sha=$expected_sha
fi

if [[ -e $device_target && ! -f $device_target/.uke-linux-owned ]]; then
  echo 'Refusing to replace an unmanaged Android device tree' >&2
  exit 1
fi
mkdir -p "$device_target"
cp -a "$device_source/." "$device_target/"
: > "$device_target/.uke-linux-owned"

# Apply the reviewed adapter patch only to the active, pinned source checkout.
# The reference archive remains unmodified and is never used as executable code.
recovery_source="$tree/bootable/recovery"
bash "$component/scripts/prepare-recovery-patches.sh" "$recovery_source"
copy_changed "$device_source/ure-gui.cpp" "$recovery_source/gui/ure.cpp"
for file in display-mirror.hpp display-mirror.cpp display-mirror-layout.cpp; do
  copy_changed "$device_source/$file" "$recovery_source/minuitwrp/$file"
done
for file in ure-text-layout.hpp ure-text-layout.cpp; do
  copy_changed "$device_source/$file" "$recovery_source/minuitwrp/$file"
done
copy_changed "$device_source/ure-write-gate.hpp" "$recovery_source/ure-write-gate.hpp"
copy_changed "$device_source/ure-lifecycle.hpp" "$recovery_source/ure-lifecycle.hpp"
copy_changed "$device_source/ure-readonly-fstab-import.hpp" "$recovery_source/ure-readonly-fstab-import.hpp"
copy_changed "$device_source/ure-telemetry.hpp" "$recovery_source/ure-telemetry.hpp"
copy_changed "$device_source/ure-clock.hpp" "$recovery_source/ure-clock.hpp"
copy_changed "$device_source/ure-theme.hpp" "$recovery_source/ure-theme.hpp"
copy_changed "$device_source/ure-device-identity.hpp" "$recovery_source/ure-device-identity.hpp"
copy_changed "$device_source/ure-touch.hpp" "$recovery_source/ure-touch.hpp"
mkdir -p "$recovery_source/touch" "$recovery_source/gui/touch"
for file in touch-policy.hpp touch-gui-session.hpp touch-gui-session.cpp; do
  copy_changed "$device_source/touch/$file" "$recovery_source/touch/$file"
  copy_changed "$device_source/touch/$file" "$recovery_source/gui/touch/$file"
done
for file in ure-localization.hpp ure-locale-keys.hpp; do
  copy_changed "$device_source/$file" "$recovery_source/$file"
done
# The native fastbootd policy must come from the same pinned source and exact
# patch bytes as recovery. An OEM command or a new handler is denied before
# dispatch; alternate direct calls also encounter the guarded handlers/open.
fastboot_source="$tree/system/core"
[[ $(git -C "$fastboot_source" rev-parse HEAD) == 1efa79514b2f520c20a837c9216ff6b6e7e0dda3 ]]
bash "$component/scripts/prepare-fastboot-patches.sh" "$fastboot_source"
bash "$component/scripts/prepare-reviewed-patches.sh" "$tree/hardware/interfaces" apply boot-control
ntfs_source="$tree/external/ntfs-3g"
ntfs_patch="$component/patches/0003-build-ntfsresize.patch"
if git -C "$ntfs_source" apply --reverse --check "$ntfs_patch" 2>/dev/null; then
  :
elif git -C "$ntfs_source" apply --check "$ntfs_patch"; then
  git -C "$ntfs_source" apply "$ntfs_patch"
else
  echo 'Unexpected NTFS source; refusing an unverified build patch' >&2
  exit 1
fi

vendor_source="$tree/vendor/recovery"
callback_patch="$component/patches/0005-propagate-callback-failure.patch"
if git -C "$vendor_source" apply --unidiff-zero --reverse --check "$callback_patch" 2>/dev/null; then
  :
elif git -C "$vendor_source" apply --unidiff-zero --check "$callback_patch"; then
  git -C "$vendor_source" apply --unidiff-zero "$callback_patch"
else
  echo 'Unexpected OrangeFox packaging source; refusing callback patch' >&2
  exit 1
fi

mkdir -p "$device_target/prebuilt" "$component/reports/private"
if [[ -z $kernel_input ]]; then
  stage="$component/build/stock-$region/boot"
  mkdir -p "$stage"
  unpack_bootimg --boot_img "$boot" --out "$stage" >/dev/null
  [[ -s $stage/kernel ]] || { echo 'Stock boot image did not yield a kernel' >&2; exit 1; }
  kernel_input="$stage/kernel"
fi
staged_kernel=$(mktemp "$device_target/prebuilt/.verified-kernel-XXXXXX")
trap 'rm -f -- "$staged_kernel"' EXIT
cp --reflink=auto -- "$kernel_input" "$staged_kernel"
kernel_sha=$(sha256sum "$staged_kernel" | cut -d' ' -f1)
if [[ -z $verified_archive_sha && $kernel_sha != "$expected_kernel_sha" ]]; then
  echo 'Stock kernel input does not match the locked checksum' >&2
  exit 1
fi
chmod 0644 "$staged_kernel"
mv -fT -- "$staged_kernel" "$device_target/prebuilt/kernel"
trap - EXIT
jq -n --arg profile "$profile" --arg archive "$verified_archive_sha" --arg reference "$expected_sha" --arg kernel "$kernel_sha" \
  '{profile:$profile,source_archive_sha256:($archive | if .=="" then null else . end),reference_archive_sha256:$reference,stock_kernel_sha256:$kernel,device_tree:"src/device/xiaomi/uke",target:"device/xiaomi/uke"}' \
  > "$component/reports/private/$profile-build-inputs.json"

printf '%s prepared from verified profile %s; stock kernel sha256 %s\n' "$device_target" "$profile" "$kernel_sha"
