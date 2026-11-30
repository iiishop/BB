#!/usr/bin/env bash
set -euo pipefail

zip="$(realpath "${1:?expected a packaged macOS ZIP}")"
packaged_app="$(realpath "${2:?expected extracted bb_client.app}")"
work="$(mktemp -d "${RUNNER_TEMP:?}/bb-macos-update.XXXXXX")"
install_dir="$work/隔离安装 BB"
installed_app="$install_dir/BB Renamed.app"
user_data="$work/Application Support/BB/session.json"
mkdir -p "$install_dir" "$(dirname "$user_data")"
printf 'isolated data\n' > "$user_data"
cp "$user_data" "$work/expected-data"

xcrun swiftc -target "$(uname -m)-apple-macos12.0" \
  client/macos/Runner/MacosUpdate.swift scripts/ci/macos_update_fixture.swift \
  -o "$work/test-updater"
ditto "$packaged_app" "$installed_app"
installed_info="$installed_app/Contents/Info.plist"
version() { plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }
new_version="$(version "$packaged_app")"
old_version="0.0.0"
plutil -replace CFBundleShortVersionString -string "$old_version" "$installed_info"
codesign --force --sign - --entitlements client/macos/Runner/Release.entitlements "$installed_app"
codesign --verify --deep --strict "$installed_app"
size="$(stat -f %z "$zip")"
digest="$(shasum -a 256 "$zip" | cut -d ' ' -f 1)"

(
  cd client
  BB_MACOS_UPDATE_FIXTURE="$work/test-updater" BB_MACOS_UPDATE_CACHE_BASE="$work/Caches" \
    BB_MACOS_UPDATE_ZIP="$zip" BB_MACOS_UPDATE_VERSION="$new_version" \
    flutter test --no-pub tool/macos_update_download_test.dart
)

reject() {
  local reason="$1"
  shift
  if "$work/test-updater" "$@" "$installed_app" "$old_version" > "$work/rejection" 2>&1; then
    echo "Unexpectedly installed an invalid archive"
    exit 1
  fi
  cat "$work/rejection"
  grep -F "$reason" "$work/rejection"
  test "$(version "$installed_app")" = "$old_version"
  test -z "$(find "$install_dir" -maxdepth 1 -name '.bb-update-*' -print)"
  cmp "$work/expected-data" "$user_data"
}
reject '在校验后发生变化' "$zip" "$size" "$(printf '%064d' 0)" "$new_version"
reject '版本或 CPU 架构' "$zip" "$size" "$digest" '999.0.0'

# Keep the release version intact but invalidate the sealed Info.plist.
changed_app="$work/bb_client.app"
ditto "$packaged_app" "$changed_app"
plutil -insert BBChangedByFixture -bool YES "$changed_app/Contents/Info.plist"
changed_zip="$work/changed.zip"
ditto -c -k --sequesterRsrc --keepParent "$changed_app" "$changed_zip"
reject '代码签名未通过校验' "$changed_zip" "$(stat -f %z "$changed_zip")" \
  "$(shasum -a 256 "$changed_zip" | cut -d ' ' -f 1)" "$new_version"

"$work/test-updater" "$zip" "$size" "$digest" "$new_version" "$installed_app" "$old_version"
test "$(version "$installed_app")" = "$new_version"
codesign --verify --deep --strict "$installed_app"
backups=("$install_dir"/.bb-update-*/"BB Renamed.app")
test "${#backups[@]}" = 1
test "$(version "${backups[0]}")" = "$old_version"
cmp "$work/expected-data" "$user_data"
printf 'Native bundle replacement passed (%s -> %s), old bundle and sibling data retained.\n' \
  "$old_version" "$new_version"
