#!/usr/bin/env bash
# Fuseji の公開中の開発版を Apple Silicon Mac に入れる。Git・gh・npm・Xcode は不要。
set -euo pipefail

repo="FUNBREW/fuseji-releases"
signer="Developer ID Application: FUNBREW, K.K (9P746S83TZ)"
team="9P746S83TZ"
mode="install"
data_dir=""
work=""
mounted=false
new_moved=false
old_moved=false
committed=false
stage=""
backup=""
target=""
marker_tmp=""

fail() {
  echo "入れません: $*" >&2
  exit 1
}

cleanup() {
  local status=$?
  if [ "$mounted" = true ]; then hdiutil detach "$work/mnt" -quiet >/dev/null 2>&1 || true; fi
  if [ "$new_moved" = true ] && [ "$committed" = false ] && [ -e "$target" ]; then
    mv "$target" "$work/rolled-back.app" 2>/dev/null || echo "元に戻す対象を移動できません: $target" >&2
  fi
  if [ "$old_moved" = true ] && [ "$committed" = false ] && [ -e "$backup" ]; then
    if [ ! -e "$target" ]; then
      mv "$backup" "$target" 2>/dev/null || echo "元のアプリは $backup に残っています" >&2
    else
      echo "新しいアプリが残っているため上書きせず、元のアプリは $backup に保持しました" >&2
    fi
  fi
  if [ -n "$marker_tmp" ]; then rm -f "$marker_tmp" 2>/dev/null || true; fi
  if [ -n "$stage" ] && [ -e "$stage" ]; then rm -rf "$stage" 2>/dev/null || true; fi
  if [ -n "$work" ] && [ -d "$work" ]; then rm -rf "$work" 2>/dev/null || true; fi
  return "$status"
}
trap cleanup EXIT

write_channel() {
  local dir="$1" value="$2" tmp
  mkdir -p "$dir"
  tmp="$dir/.update-channel.$$"
  printf '%s\n' "$value" > "$tmp"
  mv -f "$tmp" "$dir/update-channel"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --disable)
      [ "$mode" = install ] || fail "重複したオプションです"
      mode="disable"
      shift
      ;;
    --data-dir)
      [ -z "$data_dir" ] || fail "--data-dir が重複しています"
      [ "$#" -ge 2 ] || fail "--data-dir には場所が必要です"
      data_dir="$2"
      shift 2
      ;;
    *)
      fail "不明な引数です: $1"
      ;;
  esac
done
if [ "$data_dir" != "" ] && [ "$mode" != disable ]; then fail "--data-dir は --disable と一緒にだけ使えます"; fi
if [ "$mode" = disable ]; then
  write_channel "${data_dir:-${FUSEJI_INSTALL_USER_DATA_DIR:-$HOME/Library/Application Support/Fuseji}}" stable
  echo "開発版の受け取りを解除しました。次の起動から反映されます。アプリはそのままです"
  exit 0
fi

[ "$(uname -s)" = Darwin ] || fail "macOS 以外では使えません"
[ "$(uname -m)" = arm64 ] || fail "Apple Silicon (arm64) の Mac でだけ使えます"
for command_name in curl plutil hdiutil ditto pgrep; do
  command -v "$command_name" >/dev/null 2>&1 || fail "$command_name が見つかりません"
done
[ -x /usr/bin/codesign ] || fail "/usr/bin/codesign が見つかりません"
[ -x /usr/sbin/spctl ] || fail "/usr/sbin/spctl が見つかりません"

applications_dir="${FUSEJI_INSTALL_APPLICATIONS_DIR:-/Applications}"
user_data_dir="${FUSEJI_INSTALL_USER_DATA_DIR:-$HOME/Library/Application Support/Fuseji}"
[ -n "$applications_dir" ] && [ -n "$user_data_dir" ] || fail "保存先が空です"
target="$applications_dir/Fuseji.app"
work="$(mktemp -d "${TMPDIR:-/tmp}/fuseji-install.XXXXXX")"

curl --fail --silent --show-error --location \
  --header 'Accept: application/vnd.github+json' \
  --output "$work/releases.json" \
  "https://api.github.com/repos/$repo/releases?per_page=100" \
  || fail "公開リリースの一覧を取得できません"

tag=""
release="$work/release.json"
index=0
while plutil -extract "$index" json -o - "$work/releases.json" > "$release" 2>/dev/null; do
  draft="$(plutil -extract draft raw -o - "$release" 2>/dev/null)" || fail "リリース情報を読めません"
  prerelease="$(plutil -extract prerelease raw -o - "$release" 2>/dev/null)" || fail "リリース情報を読めません"
  published="$(plutil -extract published_at raw -o - "$release" 2>/dev/null)" || fail "公開日時を読めません"
  candidate_tag="$(plutil -extract tag_name raw -o - "$release" 2>/dev/null)" || fail "タグを読めません"
  if [ "$draft" = false ] && [ "$prerelease" = true ] && [ -n "$published" ] && [ "$published" != null ]; then
    tag="$candidate_tag"
    break
  fi
  index=$((index + 1))
done
[ -n "$tag" ] || fail "公開中の開発版がありません"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-alpha\.[0-9]+$ ]] || fail "開発版のタグの形式が不正です: $tag"
version="${tag#v}"
asset="Fuseji-$version-arm64.dmg"
asset_found=false
asset_index=0
while asset_name="$(plutil -extract "assets.$asset_index.name" raw -o - "$release" 2>/dev/null)"; do
  if [ "$asset_name" = "$asset" ]; then asset_found=true; break; fi
  asset_index=$((asset_index + 1))
done
[ "$asset_found" = true ] || fail "$tag に $asset がありません"

version_parts() {
  local value="$1"
  if [[ "$value" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-alpha\.([0-9]+))?$ ]]; then
    printf '%s %s %s %s\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))" "${BASH_REMATCH[5]:-}"
  else
    return 1
  fi
}

compare_versions() {
  local left right
  left="$(version_parts "$1")" || return 1
  right="$(version_parts "$2")" || return 1
  read -r lmaj lmin lpat lpre <<< "$left"
  read -r rmaj rmin rpat rpre <<< "$right"
  if [ "$lmaj" -lt "$rmaj" ]; then echo -1; return 0; fi
  if [ "$lmaj" -gt "$rmaj" ]; then echo 1; return 0; fi
  if [ "$lmin" -lt "$rmin" ]; then echo -1; return 0; fi
  if [ "$lmin" -gt "$rmin" ]; then echo 1; return 0; fi
  if [ "$lpat" -lt "$rpat" ]; then echo -1; return 0; fi
  if [ "$lpat" -gt "$rpat" ]; then echo 1; return 0; fi
  if [ -z "$lpre" ] && [ -n "$rpre" ]; then echo 1; return 0; fi
  if [ -n "$lpre" ] && [ -z "$rpre" ]; then echo -1; return 0; fi
  if [ -z "$lpre" ] && [ -z "$rpre" ]; then echo 0; return 0; fi
  if [ "$lpre" -lt "$rpre" ]; then echo -1; else if [ "$lpre" -gt "$rpre" ]; then echo 1; else echo 0; fi; fi
}

if [ -e "$target" ]; then
  [ -f "$target/Contents/Info.plist" ] || fail "既存の Fuseji.app の情報を読めません"
  current="$(plutil -extract CFBundleShortVersionString raw -o - "$target/Contents/Info.plist" 2>/dev/null)" \
    || fail "既存の Fuseji の版を読めません"
  comparison="$(compare_versions "$version" "$current")" || fail "版を比較できません: $current → $version"
  [ "$comparison" -ge 0 ] || fail "既存の $current より古い $version への置き換えはしません"
fi

if pgrep -f '/Fuseji\.app/Contents/MacOS/' >/dev/null 2>&1; then
  fail "Fuseji が起動中です。自分で終了してからもう一度実行してください（終了は要求しません）"
fi

dmg="$work/$asset"
curl --fail --silent --show-error --location \
  --output "$dmg" \
  "https://github.com/$repo/releases/download/$tag/$asset" \
  || fail "開発版の DMG を取得できません"

dmg_sig="$(/usr/bin/codesign -dvv "$dmg" 2>&1)" || fail "DMG の署名を読めません"
/usr/bin/grep -qF "Authority=$signer" <<< "$dmg_sig" || fail "DMG の署名者が FUNBREW (9P746S83TZ) ではありません"
/usr/bin/grep -qF "TeamIdentifier=$team" <<< "$dmg_sig" || fail "DMG の Team ID が違います"
/usr/bin/codesign --verify --strict --verbose=2 "$dmg" >/dev/null 2>&1 || fail "DMG のコード署名の検証に失敗しました"
dmg_gatekeeper="$(/usr/sbin/spctl -a -vv -t open --context context:primary-signature "$dmg" 2>&1)" \
  || fail "Gatekeeper が DMG を認めません"
/usr/bin/grep -qF 'source=Notarized Developer ID' <<< "$dmg_gatekeeper" || fail "DMG は公証済み Developer ID ではありません"

mkdir "$work/mnt"
hdiutil attach "$dmg" -nobrowse -readonly -quiet -mountpoint "$work/mnt" || fail "DMG を開けません"
mounted=true
mounted_app="$work/mnt/Fuseji.app"
[ -d "$mounted_app" ] || fail "DMG に Fuseji.app がありません"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$mounted_app/Contents/Info.plist" 2>/dev/null)" = ltd.funbrew.fuseji ] \
  || fail "アプリの識別子が違います"
[ "$(plutil -extract CFBundleShortVersionString raw -o - "$mounted_app/Contents/Info.plist" 2>/dev/null)" = "$version" ] \
  || fail "DMG の版とアプリの版が一致しません"
app_sig="$(/usr/bin/codesign -dvv "$mounted_app" 2>&1)" || fail "アプリの署名を読めません"
/usr/bin/grep -qF "Authority=$signer" <<< "$app_sig" || fail "アプリの署名者が FUNBREW (9P746S83TZ) ではありません"
/usr/bin/grep -qF "TeamIdentifier=$team" <<< "$app_sig" || fail "アプリの Team ID が違います"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$mounted_app" >/dev/null 2>&1 || fail "アプリのコード署名の検証に失敗しました"
app_gatekeeper="$(/usr/sbin/spctl -a -vv -t exec "$mounted_app" 2>&1)" || fail "Gatekeeper がアプリを認めません"
/usr/bin/grep -qF 'source=Notarized Developer ID' <<< "$app_gatekeeper" || fail "アプリは公証済み Developer ID ではありません"

mkdir -p "$applications_dir" "$user_data_dir"
stage="$applications_dir/.Fuseji.app.new.$$"
backup="$applications_dir/.Fuseji.app.backup.$$"
ditto "$mounted_app" "$stage" || fail "アプリを導入先へ準備できません"
/usr/bin/codesign --verify --deep --strict "$stage" >/dev/null 2>&1 || fail "導入先へ写したアプリの検証に失敗しました"
marker_tmp="$user_data_dir/.update-channel.install.$$"
printf 'development\n' > "$marker_tmp" || fail "開発版の印を準備できません"

if [ -e "$target" ]; then
  mv "$target" "$backup" || fail "既存のアプリを待避できません"
  old_moved=true
fi
mv "$stage" "$target" || fail "新しいアプリを配置できません"
new_moved=true
mv -f "$marker_tmp" "$user_data_dir/update-channel" || fail "開発版の印を保存できません"
marker_tmp=""
committed=true

if [ "$old_moved" = true ]; then
  rm -rf "$backup" || echo "以前のアプリは $backup に残っています" >&2
fi
hdiutil detach "$work/mnt" -quiet >/dev/null 2>&1 || true
mounted=false
echo "入れました: ${tag}（${target}）"
echo "起動するときは次を実行してください: open \"${target}\""
