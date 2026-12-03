#!/usr/bin/env bash
# Local synthetic transport fixtures, including a mocked remote POSIX shell.
set -euo pipefail
component=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
binary=${UKE_RECOVERYCTL_BINARY:-"$component/build/ure-host/uke-recoveryctl"}
host_cli=$binary
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
source_root="$work/root quote ' dollar "'$(touch NEVER)'
mkdir -p "$source_root" "$work/mock-bin"
dd if=/dev/zero of="$source_root/large-file" bs=65536 count=35 status=none
printf 'last chunk\n' >> "$source_root/large-file"
dd if=/dev/zero bs=65536 count=2 status=none >> "$source_root/large-file"
"$binary" backup plan large-file --root "$source_root" --profile fixture --chunk-size 1048576 --output "$work/plan" > "$work/plan-result"
jq -e '.data.source_identity.bytes>1048576 and (.data.chunks|length)==3 and .data.firmware_identity_validated==false' "$work/plan-result" >/dev/null
"$binary" backup export "$work/plan" --root "$source_root" --chunk 0 > "$work/chunk"
expected=$(jq -r '.chunks[0].sha256' "$work/plan")
[[ $(sha256sum "$work/chunk" | cut -d' ' -f1) == "$expected" ]]
if "$binary" backup export "$work/plan" --root "$source_root" --chunk 9 > "$work/binary-error" 2> "$work/json-error"; then exit 1; fi
[[ ! -s $work/binary-error ]]
jq -e '.error.code=="invalid-chunk"' "$work/json-error" >/dev/null
"$binary" backup capture "$work/plan" --root "$source_root" --journal "$work/native-store" | jq -e '.data.state=="COMPLETE" and .data.verified==true' >/dev/null
[[ $(stat -c '%s %b' "$work/native-store/chunk-00000.bin") == '1048576 0' ]]
unlink "$work/native-store/chunk-00001.bin"
unlink "$work/native-store/chunk-00002.bin"
"$binary" backup verify "$work/native-store" | jq -e '.data.state=="PARTIAL" and .data.next_chunk==1' >/dev/null
"$binary" backup resume "$work/native-store" --root "$source_root" | jq -e '.data.state=="COMPLETE"' >/dev/null
cat "$work/native-store"/chunk-*.bin | cmp "$source_root/large-file" -
bash "$component/scripts/receive-backup.sh" --manifest "$work/plan" --output "$work/local-receiver" \
    --source-root "$source_root" --source-plan "$work/plan" --source-cli "$binary" --host-cli "$host_cli" --local > "$work/local-result"
jq -e '.data.verified==true and .data.state=="COMPLETE"' "$work/local-result" >/dev/null
unlink "$work/local-receiver/chunk-00002.bin"
bash "$component/scripts/receive-backup.sh" --manifest "$work/plan" --output "$work/local-receiver" \
    --source-root "$source_root" --source-plan "$work/plan" --source-cli "$binary" --host-cli "$host_cli" --local > "$work/resume-result"
jq -e '.data.verified==true' "$work/resume-result" >/dev/null
cat > "$work/mock-bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -T && $2 == -o && $3 == BatchMode=yes && $4 == -o && $5 == StrictHostKeyChecking=yes && $6 == -- && $7 == mock-host ]]
[[ $# == 8 ]]
exec /bin/sh -c "$8"
SH
chmod 755 "$work/mock-bin/ssh"
# No real SSH or ADB connection is made. The mock exercises the remote argument
# quoting with spaces, apostrophes and literal command-substitution syntax.
PATH="$work/mock-bin:$PATH" bash "$component/scripts/receive-backup.sh" --manifest "$work/plan" --output "$work/mock-remote-receiver" \
    --source-root "$source_root" --source-plan "$work/plan" --source-cli "$binary" --host-cli "$host_cli" --ssh mock-host > "$work/mock-result"
jq -e '.data.verified==true' "$work/mock-result" >/dev/null
# Keep the exporter exit status even when every expected byte arrived.
cat > "$work/mock-bin/failing-export" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
"$backup_fixture_cli" "$@"
exit 77
SH
chmod 755 "$work/mock-bin/failing-export"
receive_local=(bash "$component/scripts/receive-backup.sh" --manifest "$work/plan"
    --source-root "$source_root" --source-plan "$work/plan" --host-cli "$host_cli" --local)
if backup_fixture_cli="$binary" "${receive_local[@]}" --source-cli "$work/mock-bin/failing-export" \
    --output "$work/export-refused" > "$work/refused-result"; then exit 1; fi
"$host_cli" backup verify "$work/export-refused" | jq -e '
    .data.state=="PARTIAL" and .data.next_chunk==0 and .data.incomplete_temporary_files==1' >/dev/null

# A destination write failure still lets the native exporter release its lease.
cat > "$work/mock-bin/dd" <<'SH'
#!/usr/bin/env bash
printf 'Destination fixture: No space left on device\n' >&2
exit 1
SH
cat > "$work/mock-bin/completing-export" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
"$backup_fixture_cli" "$@"
touch -- "$backup_fixture_export_done"
SH
chmod 755 "$work/mock-bin/dd" "$work/mock-bin/completing-export"
if PATH="$work/mock-bin:$PATH" backup_fixture_cli="$binary" backup_fixture_export_done="$work/export-done" \
    "${receive_local[@]}" --source-cli "$work/mock-bin/completing-export" \
    --output "$work/destination-refused" > "$work/refused-result" 2>"$work/destination-error"; then exit 1; fi
test -f "$work/export-done"
grep -F 'No space left on device' "$work/destination-error" >/dev/null
"$host_cli" backup verify "$work/destination-refused" | jq -e '
    .data.state=="PARTIAL" and .data.next_chunk==0 and .data.incomplete_temporary_files==1' >/dev/null

# The first chunk fits exactly above the reserve. The next is refused
# before a capture starts, leaving a complete first chunk for resume.
mkdir "$work/reserve-bin"
cat > "$work/reserve-bin/df" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
destination=${*: -1}
printf 'Avail\n'
if [[ -e $destination/chunk-00000.bin ]]; then printf '1049575\n'; else printf '1049576\n'; fi
SH
chmod 755 "$work/reserve-bin/df"
if PATH="$work/reserve-bin:$PATH" "${receive_local[@]}" --source-cli "$binary" \
    --reserve-free-bytes 1000 --output "$work/reserved" > "$work/reserve-result" 2> "$work/reserve-error"; then exit 1; fi
grep -F 'Backup paused before chunk 1.' "$work/reserve-error" >/dev/null
"$host_cli" backup verify "$work/reserved" | jq -e '
    .data.state=="PARTIAL" and .data.next_chunk==1 and .data.incomplete_temporary_files==0' >/dev/null
"${receive_local[@]}" --source-cli "$binary" --reserve-free-bytes 1000 --output "$work/reserved" > "$work/reserve-resume"
jq -e '.data.state=="COMPLETE" and .data.verified==true' "$work/reserve-resume" >/dev/null
[[ ! -e NEVER ]]
printf 'Backup CLI: exact chunks, resume, local/mocked SSH, exporter refusal, destination failure and free-space reserve passed.\n'
