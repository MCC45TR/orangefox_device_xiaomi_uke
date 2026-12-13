#!/usr/bin/env bash
# Disposable regular 4 KiB GPT image only. The Builder is a separate source input.
set -euo pipefail
umask 077
component=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
build=$(realpath -e -- "${1:?Recovery host build directory is required}")
builder=$(realpath -e -- "${2:?Fedora Builder staging script is required}")
ctl=$build/uke-recoveryctl
fixture=$build/uke-partition-job-tests
work=$(mktemp -d)
writer=
cleanup() {
    if [[ -n ${writer:-} ]] && kill -0 "$writer" 2>/dev/null; then
        kill -KILL "$writer" 2>/dev/null || :
        wait "$writer" 2>/dev/null || :
    fi
    find "$work" -xdev -depth -delete
}
trap cleanup EXIT
cd "$work"
expect_error() {
    local code=$1
    shift
    if "$ctl" "$@" > error.json; then
        printf 'Expected %s\n' "$code" >&2
        return 1
    fi
    jq -e --arg code "$code" '.error.code == $code' error.json >/dev/null
}
"$fixture" --fixture disk.img
"$fixture" --request | jq '.mode="advanced" | .placement="after_userdata" | .userdata_policy="recreate" |
    .rows |= map(if .role == "linux" then .size="64" elif .role == "userdata" then .filesystem="f2fs" else .size="0" end)' > request.json
image=(--image "$PWD/disk.img" --sector-size 4096)
"$ctl" gpt inspect "${image[@]}" > original-gpt.json
userdata_offset=$(jq -er '.data.partitions[] | select(.label == "userdata") | .start_lba * 4096' original-gpt.json)
userdata_bytes=$(jq -er '.data.partitions[] | select(.label == "userdata") | .bytes' original-gpt.json)
mkdir -p tree/etc tree/home/test
printf 'PARTLABEL=userdata / ext4 defaults,noatime,x-systemd.growfs 0 0\n' > tree/etc/fstab
printf 'preserved Fedora file\n' > tree/home/test/kept
truncate -s "$userdata_bytes" backup.ext4
mkfs.ext4 -q -F -b 4096 -L UKE_LINUX -d tree backup.ext4
[[ -f disk.img && ! -L disk.img ]]
dd if=backup.ext4 of=disk.img oflag=seek_bytes seek="$userdata_offset" bs=4M conv=notrunc,fsync status=none
sha256sum disk.img backup.ext4 > original.sha256
bash "$builder" --bundle backup.ext4 "$((64 * 1024 * 1024))" bundle
[[ $(stat -c %a -- bundle) == 700 && $(stat -c %a -- bundle/receipt.json) == 600 ]]

# The plan must bind the producer's receipt to the actual old disk bytes.
cp -p -- bundle/receipt.json saved-receipt.json
jq '.source_sha256 = ("0" * 64)' saved-receipt.json > bundle/receipt.json
plan_args=(partition job-plan request.json "${image[@]}" --profile fixture --fedora-bundle bundle)
expect_error fedora-backup-mismatch "${plan_args[@]}" --output rejected.json
[[ ! -e rejected.json ]]
cp -- saved-receipt.json bundle/receipt.json
expect_error invalid-options partition job-plan request.json --object sysfs:sentinel --profile fixture --fedora-bundle bundle --output rejected.json
expect_error invalid-options partition job-plan request.json "${image[@]}" --profile fixture --fedora-bundle "" --output rejected.json
"$ctl" "${plan_args[@]}" --output plan.json > planned.json
plan=$(jq -er .plan_sha256 plan.json)
linux_offset=$(jq -er '.gpt.layout.rows[] | select(.role == "linux") | .offset' plan.json)
linux_bytes=$(jq -er '.fedora_stage.receipt.image_bytes' plan.json)
sha256sum -c original.sha256

# An inode replacement and a changed GPT refuse before creating a journal.
cp --reflink=auto -- disk.img replaced.img
expect_error stale-device partition job-execute plan.json --image "$PWD/replaced.img" --sector-size 4096 --journal foreign --confirm "$plan"
[[ ! -e foreign ]]
printf '\001' | dd of=disk.img seek=16 bs=1 conv=notrunc,fsync status=none
expect_error stale-device partition job-execute plan.json "${image[@]}" --journal bad-gpt --confirm "$plan"
[[ ! -e bad-gpt ]]
printf '\000' | dd of=disk.img seek=16 bs=1 conv=notrunc,fsync status=none
sha256sum -c original.sha256
mv -- plan.json stale-plan.json
"$ctl" "${plan_args[@]}" --output plan.json > planned.json
plan=$(jq -er .plan_sha256 plan.json)

# A changed seed is detected on our journal copy before any target writes.
printf '\001' | dd of=bundle/linux.ext4 bs=1 conv=notrunc,fsync status=none
expect_error fedora-image-mismatch partition job-execute plan.json "${image[@]}" --journal stale-seed --confirm "$plan"
[[ ! -e stale-seed/application.json ]]
"$ctl" partition job-inspect stale-seed "${image[@]}" | jq -e '.data.classification == "ORIGINAL"' >/dev/null
"$ctl" partition job-cancel stale-seed "${image[@]}" --confirm "$plan" | jq -e '.data.state == "CANCELLED_SAFE"' >/dev/null
printf '\000' | dd of=bundle/linux.ext4 bs=1 conv=notrunc,fsync status=none
sha256sum -c original.sha256

# Stop the real regular-image apply after at least three synchronized writes.
"$ctl" partition job-execute plan.json "${image[@]}" --journal active --confirm "$plan" > expected-interruption.json 2>&1 &
writer=$!
observed=0
for (( attempt=0; attempt<3000; attempt++ )); do
    if [[ -r active/state.json ]] && jq -e '.state == "APPLYING" and (.last_verified_chunk // 0) > 2' active/state.json >/dev/null 2>&1; then
        kill -STOP "$writer"
        observed=1
        break
    fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.02
done
[[ $observed == 1 ]]
kill -KILL "$writer"
status=0
wait "$writer" 2>/dev/null || status=$?
writer=
[[ $status == 137 ]]
[[ $(sha256sum < active/stage-linux/working.img | cut -d' ' -f 1) == $(jq -r .image_sha256 bundle/receipt.json) ]]
mv -- bundle retained-bundle
"$ctl" partition job-inspect active "${image[@]}" | jq -e '.data.classification == "PARTIAL_EXPECTED_WRITE" and .data.protected_ranges_verified' >/dev/null
"$ctl" partition job-resume active "${image[@]}" --confirm "$plan" | jq -e '.data.state == "COMMITTED" and .data.protected_ranges_verified' >/dev/null
"$ctl" gpt inspect "${image[@]}" | jq -e '.data.healthy and any(.data.partitions[]; .label == "linux")' >/dev/null
dd if=disk.img of=readback.ext4 iflag=skip_bytes,count_bytes skip="$linux_offset" count="$linux_bytes" bs=4M conv=sparse status=none
cmp retained-bundle/linux.ext4 readback.ext4
debugfs -R 'cat /home/test/kept' readback.ext4 | cmp - tree/home/test/kept
printf 'PARTLABEL=linux / ext4 defaults,noatime 0 0\n' | cmp - <(debugfs -R 'cat /etc/fstab' readback.ext4)

# Recovery independently checks the full Fedora mirror against the plan.
printf '\001' | dd of=active/stage-linux/working.img bs=1 conv=notrunc,fsync status=none
expect_error fedora-image-mismatch partition job-inspect active "${image[@]}"
printf '\000' | dd of=active/stage-linux/working.img bs=1 conv=notrunc,fsync status=none
printf '\001' | dd of=active/userdata-before.img bs=1 conv=notrunc,fsync status=none
expect_error backup-corrupt partition job-inspect active "${image[@]}"
printf '\000' | dd of=active/userdata-before.img bs=1 conv=notrunc,fsync status=none
"$ctl" partition job-rollback active "${image[@]}" --confirm "$plan" | jq -e '.data.state == "ROLLED_BACK" and .data.protected_ranges_verified' >/dev/null
sha256sum -c original.sha256
printf 'Dedicated Fedora regular-image layout: seed, backup and GPT identity, prewrite refusal, interrupted resume and full rollback passed.\n'
