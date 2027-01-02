#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

DEFAULT_BASE_URL="https://github.com/YuyanYYt/AirCue/releases/download"
EXPECTED_BUNDLE_ID="com.aircue.mac"

OUT_DIR=""
APP_INPUT=""
NOTES_FILE=""
NOTES_TEXT=""
HAS_NOTES_FILE=0
HAS_NOTES_TEXT=0
CHANNEL="stable"
BASE_URL="$DEFAULT_BASE_URL"
WORK_DIR=""
PUBLISH_TMP_FILES=()

usage() {
    cat <<'EOF'
用法: Scripts/package-release.sh [选项]

选项:
  --out-dir <dir>         输出目录（默认: .build/release-artifacts/v<VERSION>）
  --app <path>            已签名的 AirCue.app 路径（省略时自动调用 build.sh 干净构建）
  --notes-file <path>     UTF-8 发布说明文件路径（转发给 generate-update-manifest.py）
  --notes <text>          内联发布说明文本（转发给 generate-update-manifest.py）
  --channel <stable|beta> 发布通道（默认: stable）
  --base-url <url>        发布下载基础 URL（默认: https://github.com/YuyanYYt/AirCue/releases/download）
  -h, --help              显示此帮助信息
EOF
}

die() {
    echo "错误：$*" >&2
    exit 1
}

cleanup() {
    local f
    for f in ${PUBLISH_TMP_FILES[@]+"${PUBLISH_TMP_FILES[@]}"}; do
        rm -f "$f"
    done
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

strip_trailing_slashes() {
    local value="$1"
    while [ "$value" != "/" ] && [[ "$value" == */ ]]; do
        value="${value%/}"
    done
    printf '%s' "$value"
}

check_no_symlink_ancestors() {
    local raw_path="$1"
    local label="$2"

    python3 - "$raw_path" "$label" <<'PY'
import os
import sys
from pathlib import Path

raw_path = sys.argv[1]
label = sys.argv[2]

if not raw_path:
    sys.exit(f"{label} 路径不能为空")

# Allow macOS built-in top-level root aliases only (/tmp -> /private/tmp, /var -> /private/var, /etc -> /private/etc).
MACOS_ROOT_ALIASES = {
    "/tmp": "/private/tmp",
    "/var": "/private/var",
    "/etc": "/private/etc",
}

def is_allowed_macos_alias(path_str: str) -> bool:
    expected = MACOS_ROOT_ALIASES.get(path_str)
    if expected is None:
        return False
    try:
        return os.path.realpath(path_str) == expected
    except OSError:
        return False

def check_prefix_chain(abs_path: str) -> None:
    p = Path(abs_path)
    current = Path(p.anchor)
    for part in p.parts[1:]:
        current = current / part
        c_str = str(current)
        if not os.path.lexists(c_str):
            break
        if os.path.islink(c_str):
            if is_allowed_macos_alias(c_str):
                continue
            sys.exit(f"拒绝使用符号链接路径或符号链接祖先目录（{label}）：{c_str}")

# Walk raw components first so `<symlink>/..` traversal cannot bypass ancestor symlink checks.
raw_p = Path(raw_path)
if raw_p.is_absolute():
    walk = Path(raw_p.anchor)
    raw_parts = raw_p.parts[1:]
else:
    walk = Path(os.getcwd())
    check_prefix_chain(str(walk))
    raw_parts = raw_p.parts

for part in raw_parts:
    if part in ("", "."):
        continue
    walk = walk / part
    w_str = str(walk)
    if os.path.lexists(w_str) and os.path.islink(w_str) and not is_allowed_macos_alias(w_str):
        sys.exit(f"拒绝使用符号链接路径或符号链接祖先目录（{label}）：{w_str}")

check_prefix_chain(os.path.abspath(raw_path))
PY
}

check_safe_out_dir() {
    local raw_out="$1"
    local root_dir="$2"

    python3 - "$raw_out" "$root_dir" <<'PY'
import os
import sys
from pathlib import Path

raw_out = sys.argv[1]
root_dir = sys.argv[2]

def resolve_deepest(path_str: str) -> Path:
    p = Path(os.path.abspath(path_str))
    trailing = []
    cur = p
    while True:
        if os.path.lexists(str(cur)):
            base = Path(os.path.realpath(str(cur)))
            for comp in reversed(trailing):
                base = base / comp
            return base
        parent = cur.parent
        if parent == cur:
            return p
        trailing.append(cur.name)
        cur = parent

resolved = resolve_deepest(raw_out)
dist_resolved = resolve_deepest(os.path.join(root_dir, "dist"))
apps_resolved = resolve_deepest("/Applications")

if resolved == apps_resolved or apps_resolved in resolved.parents:
    sys.exit(f"禁止将输出目录指向应用程序目录：{raw_out}")
if resolved == dist_resolved or dist_resolved in resolved.parents:
    sys.exit(f"禁止将输出目录指向仓库 dist 目录：{raw_out}")
if any(part.lower().endswith(".app") for part in resolved.parts):
    sys.exit(f"禁止将输出目录指向 .app 应用包内部：{raw_out}")
PY
}

check_no_secrets_in_text() {
    local text="$1"
    local label="$2"
    if printf '%s' "$text" | grep -iF -- "PRIVATE KEY-----" >/dev/null; then
        die "${label} 包含禁止出现的私钥标记（PRIVATE KEY-----）"
    fi
    if printf '%s' "$text" | grep -iF -- ".env.aircue-signing" >/dev/null; then
        die "${label} 包含禁止出现的签名凭据目录引用（.env.aircue-signing）"
    fi
}

check_no_secrets_in_file() {
    local file_path="$1"
    local label="$2"
    if grep -qiF -- "PRIVATE KEY-----" "$file_path"; then
        die "${label} 包含禁止出现的私钥标记（PRIVATE KEY-----）"
    fi
    if grep -qiF -- ".env.aircue-signing" "$file_path"; then
        die "${label} 包含禁止出现的签名凭据目录引用（.env.aircue-signing）"
    fi
}

check_not_adhoc() {
    local target="$1"
    local label="$2"
    local slice="${3:-}"
    local cs_display
    if [ -n "$slice" ]; then
        cs_display="$(/usr/bin/codesign --display --verbose=3 --arch "$slice" "$target" 2>&1)"
    else
        cs_display="$(/usr/bin/codesign --display --verbose=3 "$target" 2>&1)"
    fi
    if printf '%s\n' "$cs_display" | grep '^Signature=adhoc$' >/dev/null; then
        die "拒绝为临时签名（ad-hoc）组件生成发布产物：${label}"
    fi
}

check_framework_not_adhoc() {
    local fw="$1"
    local fw_name
    fw_name="$(basename "$fw" .framework)"
    check_not_adhoc "$fw" "框架 $(basename "$fw")"

    local fw_bin=""
    if [ -f "$fw/Versions/Current/$fw_name" ]; then
        fw_bin="$fw/Versions/Current/$fw_name"
    elif [ -f "$fw/Versions/A/$fw_name" ]; then
        fw_bin="$fw/Versions/A/$fw_name"
    elif [ -f "$fw/$fw_name" ]; then
        fw_bin="$fw/$fw_name"
    fi

    if [ -n "$fw_bin" ]; then
        local fw_archs fw_slice
        fw_archs="$(/usr/bin/lipo -archs "$fw_bin" 2>/dev/null | tr ' ' '\n' | awk 'NF' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//' || true)"
        for fw_slice in $fw_archs; do
            check_not_adhoc "$fw" "框架 $(basename "$fw") (${fw_slice})" "$fw_slice"
        done
    fi
}

read_and_validate_plist() {
    local plist_path="$1"
    local expected_bundle_id="$2"

    [ ! -L "$plist_path" ] || die "拒绝读取符号链接 Info.plist：$plist_path"
    [ -f "$plist_path" ] || die "找不到 Info.plist：$plist_path"
    /usr/bin/plutil -lint "$plist_path" >/dev/null

    python3 - "$plist_path" "$expected_bundle_id" <<'PY'
import plistlib
import re
import sys
from pathlib import Path

plist_path = Path(sys.argv[1])
expected_bundle_id = sys.argv[2]

semver_re = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?"
    r"(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)

info = plistlib.loads(plist_path.read_bytes())
if not isinstance(info, dict):
    sys.exit("Info.plist 根节点必须为字典")

bundle_id = str(info.get("CFBundleIdentifier", "")).strip()
executable = str(info.get("CFBundleExecutable", "")).strip()
pkg_type = str(info.get("CFBundlePackageType", "")).strip()
version = str(info.get("CFBundleShortVersionString", "")).strip()
raw_build = str(info.get("CFBundleVersion", "")).strip()

if bundle_id != expected_bundle_id:
    sys.exit(f"CFBundleIdentifier 不匹配：期望 {expected_bundle_id!r}，实际 {bundle_id!r}")
if executable != "AirCue":
    sys.exit(f"CFBundleExecutable 不匹配：期望 'AirCue'，实际 {executable!r}")
if pkg_type != "APPL":
    sys.exit(f"CFBundlePackageType 不匹配：期望 'APPL'，实际 {pkg_type!r}")
if not semver_re.fullmatch(version):
    sys.exit(f"CFBundleShortVersionString 不是合法的 SemVer 2.0.0：{version!r}")
if not (raw_build.isascii() and raw_build.isdigit()):
    sys.exit(f"CFBundleVersion 必须为 ASCII 正整数：{raw_build!r}")
build_num = int(raw_build)
if build_num <= 0 or build_num >= (1 << 64):
    sys.exit(f"CFBundleVersion 超出有效范围：{build_num}")

print(f"{bundle_id}\t{version}\t{build_num}")
PY
}

format_size() {
    local bytes="$1"
    python3 - "$bytes" <<'PY'
import sys
n = int(sys.argv[1])
if n >= 1024 * 1024:
    print(f"{n / (1024 * 1024):.2f} MiB ({n} bytes)")
elif n >= 1024:
    print(f"{n / 1024:.2f} KiB ({n} bytes)")
else:
    print(f"{n} bytes")
PY
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --out-dir)
            [ "$#" -ge 2 ] || die "--out-dir 需要参数"
            OUT_DIR="$2"
            shift 2
            ;;
        --app)
            [ "$#" -ge 2 ] || die "--app 需要参数"
            APP_INPUT="$2"
            shift 2
            ;;
        --notes-file)
            [ "$#" -ge 2 ] || die "--notes-file 需要参数"
            NOTES_FILE="$2"
            HAS_NOTES_FILE=1
            shift 2
            ;;
        --notes)
            [ "$#" -ge 2 ] || die "--notes 需要参数"
            NOTES_TEXT="$2"
            HAS_NOTES_TEXT=1
            shift 2
            ;;
        --channel)
            [ "$#" -ge 2 ] || die "--channel 需要参数"
            CHANNEL="$2"
            shift 2
            ;;
        --base-url)
            [ "$#" -ge 2 ] || die "--base-url 需要参数"
            BASE_URL="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "未知参数：$1（使用 --help 查看用法）"
            ;;
    esac
done

case "$CHANNEL" in
    stable|beta) ;;
    *) die "--channel 仅支持 stable 或 beta，实际为：$CHANNEL" ;;
esac

if [ "$HAS_NOTES_FILE" -eq 1 ] && [ "$HAS_NOTES_TEXT" -eq 1 ]; then
    die "--notes-file 与 --notes 不能同时指定"
fi

if [ "$HAS_NOTES_FILE" -eq 1 ]; then
    NOTES_FILE="$(strip_trailing_slashes "$NOTES_FILE")"
    check_no_symlink_ancestors "$NOTES_FILE" "--notes-file"
    [ -f "$NOTES_FILE" ] || die "找不到发布说明文件：$NOTES_FILE"
    check_no_secrets_in_file "$NOTES_FILE" "--notes-file"
elif [ "$HAS_NOTES_TEXT" -eq 1 ]; then
    check_no_secrets_in_text "$NOTES_TEXT" "--notes"
fi

if [ -n "$OUT_DIR" ]; then
    OUT_DIR="$(strip_trailing_slashes "$OUT_DIR")"
    check_no_symlink_ancestors "$OUT_DIR" "--out-dir"
    check_safe_out_dir "$OUT_DIR" "$ROOT"
fi

BASE_URL="$(strip_trailing_slashes "$BASE_URL")"
if [[ "$BASE_URL" != https://* ]] || [[ "$BASE_URL" =~ [[:space:]] ]] || [ "$BASE_URL" = "https://" ]; then
    die "--base-url 必须为有效的 HTTPS 地址且不能包含空白字符：$BASE_URL"
fi

TRIMMED_SIGN_IDENTITY="$(printf '%s' "${AIRCUE_SIGN_IDENTITY:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
if [ "$TRIMMED_SIGN_IDENTITY" = "-" ]; then
    die "拒绝使用临时签名身份（AIRCUE_SIGN_IDENTITY=-）进行发布打包"
fi

if [ -n "$APP_INPUT" ]; then
    SOURCE_APP="$(strip_trailing_slashes "$APP_INPUT")"
    check_no_symlink_ancestors "$SOURCE_APP" "--app"
    [ -d "$SOURCE_APP" ] || die "找不到应用包目录：$SOURCE_APP"
    [ "$(basename "$SOURCE_APP")" = "AirCue.app" ] || die "--app 目录名必须为 AirCue.app，实际为：$(basename "$SOURCE_APP")"
else
    PREBUILD_META="$(read_and_validate_plist "$ROOT/Resources/Info.plist" "$EXPECTED_BUNDLE_ID")"
    IFS=$'\t' read -r _ PREBUILD_VERSION _ <<< "$PREBUILD_META"
    STAGE_BUILD_DIR="$ROOT/.build/release-v${PREBUILD_VERSION}"
    check_no_symlink_ancestors "$STAGE_BUILD_DIR" "STAGE_BUILD_DIR"
    rm -rf "$STAGE_BUILD_DIR"
    mkdir -p "$STAGE_BUILD_DIR"

    echo "==> 正在构建正式签名应用包（目标：${STAGE_BUILD_DIR}）..."
    APP_DIR="$STAGE_BUILD_DIR" bash "$ROOT/build.sh"

    SOURCE_APP="$STAGE_BUILD_DIR/AirCue.app"
    check_no_symlink_ancestors "$SOURCE_APP" "STAGE_BUILD_DIR/AirCue.app"
    [ -d "$SOURCE_APP" ] || die "构建完成但未找到应用包：$SOURCE_APP"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aircue-release-stage.XXXXXXXX")"
ZIP_STAGE="$WORK_DIR/zip-stage"
DMG_STAGE="$WORK_DIR/dmg-stage"
OUT_STAGE="$WORK_DIR/out-stage"
mkdir -p "$ZIP_STAGE" "$DMG_STAGE" "$OUT_STAGE"
chmod 0700 "$WORK_DIR" "$ZIP_STAGE" "$DMG_STAGE" "$OUT_STAGE"

STAGED_APP="$ZIP_STAGE/AirCue.app"
/usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$SOURCE_APP" "$STAGED_APP"
[ ! -L "$STAGED_APP" ] && [ -d "$STAGED_APP" ] || die "隔离复制后的应用包无效：$STAGED_APP"

PLIST_META="$(read_and_validate_plist "$STAGED_APP/Contents/Info.plist" "$EXPECTED_BUNDLE_ID")"
IFS=$'\t' read -r BUNDLE_ID VERSION BUILD <<< "$PLIST_META"
[ "$BUNDLE_ID" = "$EXPECTED_BUNDLE_ID" ] || die "CFBundleIdentifier 校验失败：$BUNDLE_ID"

APP_BINARY="$STAGED_APP/Contents/MacOS/AirCue"
[ ! -L "$APP_BINARY" ] || die "主可执行文件不能为符号链接：$APP_BINARY"
[ -f "$APP_BINARY" ] && [ -x "$APP_BINARY" ] || die "主可执行文件缺失或不可执行：$APP_BINARY"

RAW_ARCHS="$(/usr/bin/lipo -archs "$APP_BINARY" | tr ' ' '\n' | awk 'NF' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
case "$RAW_ARCHS" in
    "arm64") ARCH="arm64" ;;
    "x86_64") ARCH="x86_64" ;;
    "arm64 x86_64") ARCH="universal" ;;
    *) die "不支持的二进制架构集合：$RAW_ARCHS" ;;
esac

echo "==> 正在校验代码签名（AirCue v${VERSION} Build ${BUILD}, ${ARCH}）..."
if [ -d "$STAGED_APP/Contents/Frameworks" ]; then
    [ ! -L "$STAGED_APP/Contents/Frameworks" ] || die "Contents/Frameworks 不能为符号链接"
    shopt -s nullglob
    for fw in "$STAGED_APP/Contents/Frameworks"/*.framework; do
        [ ! -L "$fw" ] && [ -d "$fw" ] || die "嵌入式框架必须为真实目录：$fw"
        /usr/bin/codesign --verify --strict --verbose=2 "$fw"
        check_framework_not_adhoc "$fw"
    done
    shopt -u nullglob
fi
/usr/bin/codesign --verify --strict --deep --verbose=2 "$STAGED_APP"
for app_slice in $RAW_ARCHS; do
    check_not_adhoc "$STAGED_APP" "AirCue.app (${app_slice})" "$app_slice"
done

if [ -z "$OUT_DIR" ]; then
    OUT_DIR="$ROOT/.build/release-artifacts/v${VERSION}"
fi
check_no_symlink_ancestors "$OUT_DIR" "--out-dir"
check_safe_out_dir "$OUT_DIR" "$ROOT"

ZIP_NAME="AirCue-v${VERSION}-macos-${ARCH}.zip"
DMG_NAME="AirCue-v${VERSION}-macos-${ARCH}.dmg"

STAGE_ZIP="$OUT_STAGE/$ZIP_NAME"
STAGE_DMG="$OUT_STAGE/$DMG_NAME"
STAGE_MANIFEST="$OUT_STAGE/latest-mac.json"
STAGE_SUMS="$OUT_STAGE/SHA256SUMS.txt"

echo "==> 正在临时隔离区生成发布 ZIP：$STAGE_ZIP"
/usr/bin/ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent "$STAGED_APP" "$STAGE_ZIP"

echo "==> 正在执行 ZIP 条目洁净度检查..."
ZIP_ENTRIES="$(/usr/bin/zipinfo -1 "$STAGE_ZIP")"
[ -n "$ZIP_ENTRIES" ] || die "生成的发布 ZIP 为空：$STAGE_ZIP"

BAD_ROOT_ENTRIES="$(printf '%s\n' "$ZIP_ENTRIES" | grep -v '^AirCue\.app/' || true)"
if [ -n "$BAD_ROOT_ENTRIES" ]; then
    echo "错误：发布 ZIP 包含非 AirCue.app/ 前缀条目：" >&2
    printf '%s\n' "$BAD_ROOT_ENTRIES" | head -n 20 >&2
    exit 1
fi

FORBIDDEN_ZIP_ENTRIES="$(printf '%s\n' "$ZIP_ENTRIES" | grep -iE '\.env|\.pem|\.key|\.p12|\.git|\.DS_Store|__MACOSX' || true)"
if [ -n "$FORBIDDEN_ZIP_ENTRIES" ]; then
    echo "错误：发布 ZIP 包含禁止出现的敏感或元数据条目：" >&2
    printf '%s\n' "$FORBIDDEN_ZIP_ENTRIES" | head -n 20 >&2
    exit 1
fi

echo "==> 正在临时隔离区生成发布 DMG：$STAGE_DMG"
/usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$STAGED_APP" "$DMG_STAGE/AirCue.app"
ln -s /Applications "$DMG_STAGE/Applications"
/usr/bin/hdiutil create \
    -volname "AirCue ${VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$STAGE_DMG"

echo "==> 正在临时隔离区生成并校验更新清单：$STAGE_MANIFEST"
MANIFEST_ARGS=(
    --app "$STAGED_APP"
    --zip "$STAGE_ZIP"
    --url "${BASE_URL}/v${VERSION}/${ZIP_NAME}"
    --channel "$CHANNEL"
    --out "$STAGE_MANIFEST"
)
if [ "$HAS_NOTES_FILE" -eq 1 ]; then
    MANIFEST_ARGS+=(--notes-file "$NOTES_FILE")
elif [ "$HAS_NOTES_TEXT" -eq 1 ]; then
    MANIFEST_ARGS+=(--notes "$NOTES_TEXT")
fi
python3 "$ROOT/Scripts/generate-update-manifest.py" "${MANIFEST_ARGS[@]}"

# Clean-room and secret check on staged manifest before any file is published to OUT_DIR.
FORBIDDEN_BRAND="$(printf '\163\141\171\150\141\156\144')"
if grep -qi "$FORBIDDEN_BRAND" "$STAGE_MANIFEST"; then
    die "clean-room 校验失败：更新清单包含禁止出现的第三方项目名称"
fi
check_no_secrets_in_file "$STAGE_MANIFEST" "latest-mac.json"

echo "==> 正在临时隔离区生成校验和清单：$STAGE_SUMS"
(
    cd "$OUT_STAGE"
    /usr/bin/shasum -a 256 "$DMG_NAME" "$ZIP_NAME" "latest-mac.json" > SHA256SUMS.txt
)
chmod 0644 "$STAGE_DMG" "$STAGE_ZIP" "$STAGE_MANIFEST" "$STAGE_SUMS"

# All gates passed: atomically publish verified artifacts into OUT_DIR.
check_no_symlink_ancestors "$OUT_DIR" "--out-dir"
check_safe_out_dir "$OUT_DIR" "$ROOT"
mkdir -p "$OUT_DIR"
check_no_symlink_ancestors "$OUT_DIR" "--out-dir"
check_safe_out_dir "$OUT_DIR" "$ROOT"

OUT_ZIP="$OUT_DIR/$ZIP_NAME"
OUT_DMG="$OUT_DIR/$DMG_NAME"
OUT_MANIFEST="$OUT_DIR/latest-mac.json"
OUT_SUMS="$OUT_DIR/SHA256SUMS.txt"

for out_path in "$OUT_ZIP" "$OUT_DMG" "$OUT_MANIFEST" "$OUT_SUMS"; do
    [ ! -L "$out_path" ] || die "输出路径不能为符号链接：$out_path"
done

echo "==> 所有安全校验通过，正在发布产物至：$OUT_DIR"
STAGE_FILES=("$STAGE_DMG" "$STAGE_ZIP" "$STAGE_MANIFEST" "$STAGE_SUMS")
OUT_FILES=("$OUT_DMG" "$OUT_ZIP" "$OUT_MANIFEST" "$OUT_SUMS")
TMP_OUT_FILES=()

i=0
while [ "$i" -lt "${#STAGE_FILES[@]}" ]; do
    src="${STAGE_FILES[$i]}"
    dst="${OUT_FILES[$i]}"
    tmp_dst="${OUT_DIR}/.$(basename "$dst").tmp.$$"
    [ ! -L "$tmp_dst" ] || die "临时发布路径不能为符号链接：$tmp_dst"
    rm -f "$tmp_dst"
    PUBLISH_TMP_FILES+=("$tmp_dst")
    cp "$src" "$tmp_dst"
    chmod 0644 "$tmp_dst"
    TMP_OUT_FILES+=("$tmp_dst")
    i=$((i + 1))
done

i=0
while [ "$i" -lt "${#TMP_OUT_FILES[@]}" ]; do
    mv -f "${TMP_OUT_FILES[$i]}" "${OUT_FILES[$i]}"
    i=$((i + 1))
done
PUBLISH_TMP_FILES=()

DMG_BYTES="$(/usr/bin/stat -f%z "$OUT_DMG")"
ZIP_BYTES="$(/usr/bin/stat -f%z "$OUT_ZIP")"
MANIFEST_BYTES="$(/usr/bin/stat -f%z "$OUT_MANIFEST")"
SUMS_BYTES="$(/usr/bin/stat -f%z "$OUT_SUMS")"

echo ""
echo "AirCue 发布产物打包完成："
echo "  版本:    v${VERSION} (Build ${BUILD})"
echo "  架构:    ${ARCH}"
echo "  通道:    ${CHANNEL}"
echo "  输出目录: ${OUT_DIR}"
echo "  DMG:     ${OUT_DMG}  [$(format_size "$DMG_BYTES")]"
echo "  ZIP:     ${OUT_ZIP}  [$(format_size "$ZIP_BYTES")]"
echo "  清单:    ${OUT_MANIFEST}  [$(format_size "$MANIFEST_BYTES")]"
echo "  校验和:  ${OUT_SUMS}  [$(format_size "$SUMS_BYTES")]"
echo ""
cat "$OUT_SUMS"
