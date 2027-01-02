#!/usr/bin/env python3
"""AirCue 发布更新清单 (latest-mac.json) 生成器。

仅读取已签名的 AirCue.app 与对应的发布 .zip，校验包结构、Info.plist、
原生代码签名及叶证书 DER 指纹，输出确定性 latest-mac.json。
零第三方依赖，不访问任何签名私钥。
"""
from __future__ import annotations
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


SCHEMA_VERSION = 1
DEFAULT_BUNDLE_ID = "com.aircue.mac"
EXPECTED_EXECUTABLE = "AirCue"
EXPECTED_PACKAGE_TYPE = "APPL"
EXPECTED_APP_NAME = "AirCue.app"
MAX_MANIFEST_BYTES = 64 * 1024
MAX_ARCHIVE_BYTES = 250 * 1024 * 1024
VALID_CHANNELS = ("stable", "beta")
VALID_ARCHS = ("arm64", "x86_64", "universal")
VALID_SLICES = ("arm64", "x86_64")

SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?"
    r"(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)
OS_VERSION_RE = re.compile(r"^(0|[1-9]\d*)(?:\.(0|[1-9]\d*)){0,2}$")
HEX_RE = re.compile(r"^[0-9a-f]+$")
CERT_LEAF_SHA1_RE = re.compile(r'certificate\s+leaf\s*=\s*H"([0-9a-fA-F]{40})"')


def invoke(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        args,
        check=True,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"},
    )


def validate_https_url(raw: str, label: str) -> str:
    url = raw.strip()
    if not url or any(ch.isspace() for ch in url):
        raise ValueError(f"{label} 不能为空或包含空白字符：{raw!r}")
    parsed = urlsplit(url)
    if parsed.scheme.lower() != "https" or not parsed.netloc or not parsed.hostname:
        raise ValueError(f"{label} 必须为有效的 HTTPS 地址：{raw!r}")
    return url


def check_bundle_hygiene(app: Path, expected_bundle_id: str) -> dict:
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"需要真实应用包目录：{app}")
    frameworks_dir = app / "Contents/Frameworks"
    for path in app.rglob("*"):
        attrs = path.lstat()
        if stat.S_ISLNK(attrs.st_mode):
            rel_fw = None
            if frameworks_dir.is_dir() and not frameworks_dir.is_symlink():
                for fw in frameworks_dir.glob("*.framework"):
                    if fw.is_dir() and not fw.is_symlink() and path.is_relative_to(fw):
                        rel_fw = fw
                        break
            if rel_fw is None:
                raise ValueError(f"应用包在 Frameworks 外包含符号链接：{path}")
            link_target = os.readlink(path)
            if Path(link_target).is_absolute():
                raise ValueError(f"框架内禁止绝对路径符号链接：{path}")
            rel_depth = len(path.parent.relative_to(rel_fw).parts)
            for comp in Path(link_target).parts:
                if comp == ".":
                    continue
                if comp == "..":
                    rel_depth -= 1
                    if rel_depth < 0:
                        raise ValueError(f"框架内符号链接中间路径越界：{path}")
                else:
                    rel_depth += 1
            resolved = (path.parent / link_target).resolve()
            if not resolved.exists() or not resolved.is_relative_to(rel_fw.resolve()):
                raise ValueError(f"框架内符号链接越界或失效：{path}")
            continue
        if stat.S_ISDIR(attrs.st_mode):
            continue
        if stat.S_ISREG(attrs.st_mode):
            if attrs.st_nlink != 1:
                raise ValueError(f"应用包内禁止硬链接文件：{path}")
            if attrs.st_mode & (stat.S_ISUID | stat.S_ISGID):
                raise ValueError(f"应用包内禁止特权位文件：{path}")
            continue
        raise ValueError(f"应用包内包含非法特殊文件节点：{path}")

    info_plist_path = app / "Contents/Info.plist"
    if info_plist_path.is_symlink() or not info_plist_path.is_file():
        raise ValueError(f"应用包缺少合法的 Contents/Info.plist：{app}")

    info = plistlib.loads(info_plist_path.read_bytes())
    if not isinstance(info, dict):
        raise ValueError("Info.plist 根节点必须为字典")

    bundle_id = info.get("CFBundleIdentifier")
    executable = info.get("CFBundleExecutable")
    pkg_type = info.get("CFBundlePackageType")
    if bundle_id != expected_bundle_id:
        raise ValueError(f"CFBundleIdentifier 不匹配：期望 {expected_bundle_id!r}，实际 {bundle_id!r}")
    if executable != EXPECTED_EXECUTABLE:
        raise ValueError(f"CFBundleExecutable 不匹配：期望 {EXPECTED_EXECUTABLE!r}，实际 {executable!r}")
    if pkg_type != EXPECTED_PACKAGE_TYPE:
        raise ValueError(f"CFBundlePackageType 不匹配：期望 {EXPECTED_PACKAGE_TYPE!r}，实际 {pkg_type!r}")

    binary = app / "Contents/MacOS" / EXPECTED_EXECUTABLE
    if binary.is_symlink() or not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"主可执行文件缺失或不可执行：{binary}")

    short_version = str(info.get("CFBundleShortVersionString", "")).strip()
    if not SEMVER_RE.fullmatch(short_version):
        raise ValueError(f"CFBundleShortVersionString 不是合法的 SemVer 2.0.0：{short_version!r}")

    raw_build = str(info.get("CFBundleVersion", "")).strip()
    if not (raw_build.isascii() and raw_build.isdigit()):
        raise ValueError(f"CFBundleVersion 必须为 ASCII 正整数：{raw_build!r}")
    build_number = int(raw_build)
    if build_number <= 0 or build_number >= (1 << 64):
        raise ValueError(f"CFBundleVersion 超出有效范围：{build_number}")

    min_os = str(info.get("LSMinimumSystemVersion", "")).strip()
    if not OS_VERSION_RE.fullmatch(min_os):
        raise ValueError(f"LSMinimumSystemVersion 格式无效：{min_os!r}")

    return {
        "bundleIdentifier": bundle_id,
        "version": short_version,
        "build": build_number,
        "minOS": min_os,
    }


def detect_arch_and_slices(app: Path) -> tuple[str, list[str]]:
    binary = app / "Contents/MacOS" / EXPECTED_EXECUTABLE
    out = invoke("/usr/bin/lipo", "-archs", str(binary)).stdout.strip()
    archs = set(out.split())
    if archs == {"arm64"}:
        return "arm64", ["arm64"]
    if archs == {"x86_64"}:
        return "x86_64", ["x86_64"]
    if archs == {"arm64", "x86_64"}:
        return "universal", ["arm64", "x86_64"]
    raise ValueError(f"无法识别的二进制架构集合：{sorted(archs)}")


def inspect_signing(app: Path, expected_bundle_id: str, slices: list[str]) -> dict:
    frameworks_dir = app / "Contents/Frameworks"
    if frameworks_dir.is_dir() and not frameworks_dir.is_symlink():
        for fw in sorted(frameworks_dir.glob("*.framework")):
            if fw.is_dir() and not fw.is_symlink():
                invoke("/usr/bin/codesign", "--verify", "--strict", "--verbose=2", str(fw))

    invoke("/usr/bin/codesign", "--verify", "--strict", "--deep", "--verbose=2", str(app))

    designated_requirement: str | None = None
    cert_sha1: str | None = None
    cert_sha256: str | None = None
    cdhashes: dict[str, str] = {}

    with tempfile.TemporaryDirectory(prefix="aircue-cert-extract.") as tmpdir:
        for arch_slice in slices:
            display = invoke(
                "/usr/bin/codesign",
                "--display",
                "--verbose=3",
                "-r-",
                "--arch",
                arch_slice,
                str(app),
            )
            metadata = display.stderr.splitlines()

            if f"Identifier={expected_bundle_id}" not in metadata:
                raise ValueError(f"切片 {arch_slice} 签名 Identifier 与 {expected_bundle_id} 不符")
            if "Signature=adhoc" in metadata:
                raise ValueError(f"拒绝为临时签名（ad-hoc）切片 {arch_slice} 生成更新清单")

            found_cdhashes = [line.removeprefix("CDHash=") for line in metadata if line.startswith("CDHash=")]
            if len(found_cdhashes) != 1:
                raise ValueError(f"切片 {arch_slice} 无法提取唯一 CDHash（实际数量：{len(found_cdhashes)}）")
            slice_cdhash = found_cdhashes[0].strip().lower()
            if len(slice_cdhash) < 40 or len(slice_cdhash) % 2 != 0 or not HEX_RE.fullmatch(slice_cdhash):
                raise ValueError(f"切片 {arch_slice} CDHash 格式无效：{slice_cdhash!r}")

            dr_match = re.fullmatch(r"(?:# )?designated => (.+)", display.stdout.strip())
            if not dr_match:
                raise ValueError(f"切片 {arch_slice} 无法提取指定要求（designated requirement）")
            slice_dr = dr_match.group(1).strip()
            if not slice_dr or slice_dr.startswith("cdhash "):
                raise ValueError(f"切片 {arch_slice} 拒绝包含临时签名指定要求")

            prefix = str(Path(tmpdir) / f"{arch_slice}_cert")
            invoke(
                "/usr/bin/codesign",
                "--display",
                "--arch",
                arch_slice,
                f"--extract-certificates={prefix}",
                str(app),
            )
            leaf_path = Path(prefix + "0")
            if not leaf_path.is_file():
                raise ValueError(f"切片 {arch_slice} 应用签名未包含叶证书（可能为未签名或临时签名）")
            leaf_der = leaf_path.read_bytes()
            if not leaf_der:
                raise ValueError(f"切片 {arch_slice} 提取的签名叶证书 DER 为空")
            slice_sha1 = hashlib.sha1(leaf_der).hexdigest()
            slice_sha256 = hashlib.sha256(leaf_der).hexdigest()

            dr_leaf_match = CERT_LEAF_SHA1_RE.search(slice_dr)
            if dr_leaf_match and dr_leaf_match.group(1).lower() != slice_sha1:
                raise ValueError(
                    f"切片 {arch_slice} 指定要求中的叶证书 SHA-1（{dr_leaf_match.group(1)}）"
                    f"与实际提取证书（{slice_sha1}）不一致"
                )

            if designated_requirement is None:
                designated_requirement = slice_dr
                cert_sha1 = slice_sha1
                cert_sha256 = slice_sha256
            else:
                if slice_dr != designated_requirement:
                    raise ValueError(f"多架构切片 {arch_slice} 的 designatedRequirement 与主切片不一致")
                if slice_sha1 != cert_sha1 or slice_sha256 != cert_sha256:
                    raise ValueError(f"多架构切片 {arch_slice} 的签名叶证书与主切片不一致")

            cdhashes[arch_slice] = slice_cdhash

    assert designated_requirement is not None and cert_sha1 is not None and cert_sha256 is not None

    # Re-verify bundle against its own extracted designated requirement.
    invoke(
        "/usr/bin/codesign",
        "--verify",
        "--strict",
        "--deep",
        "--verbose=2",
        "-R",
        "=" + designated_requirement,
        str(app),
    )

    primary_slice = "arm64" if "arm64" in cdhashes else slices[0]
    return {
        "designatedRequirement": designated_requirement,
        "certSHA1": cert_sha1,
        "certSHA256": cert_sha256,
        "cdhash": cdhashes[primary_slice],
        "cdhashes": cdhashes,
    }


def hash_and_validate_zip(
    zip_path: Path,
    expected_bundle_id: str,
    expected_plist_meta: dict,
    expected_arch: str,
    expected_signing: dict,
) -> tuple[str, int]:
    if zip_path.is_symlink() or not zip_path.is_file():
        raise ValueError(f"发布压缩包必须为真实普通文件：{zip_path}")
    attrs = zip_path.lstat()
    size = attrs.st_size
    if size <= 0:
        raise ValueError(f"发布压缩包为空：{zip_path}")
    if size > MAX_ARCHIVE_BYTES:
        raise ValueError(f"发布压缩包超出 {MAX_ARCHIVE_BYTES} 字节安全上限：{size}")

    hasher = hashlib.sha256()
    header = b""
    total = 0
    with zip_path.open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            if len(header) < 4:
                header += chunk[: 4 - len(header)]
            hasher.update(chunk)
            total += len(chunk)

    if total != size:
        raise ValueError(f"读取发布压缩包字节数不一致：{total} != {size}")
    if header[:2] != b"PK":
        raise ValueError(f"发布文件缺少有效 ZIP 文件头：{zip_path}")

    # Unpack zip into isolated temp dir and verify exact parity with --app.
    with tempfile.TemporaryDirectory(prefix="aircue-zip-verify.") as tmpdir:
        extract_dir = Path(tmpdir)
        invoke("/usr/bin/ditto", "-x", "-k", "--norsrc", "--noacl", str(zip_path), str(extract_dir))
        top_level = sorted(
            p.name for p in extract_dir.iterdir()
            if p.name not in ("__MACOSX", ".DS_Store")
        )
        if top_level != [EXPECTED_APP_NAME]:
            raise ValueError(
                f"发布压缩包顶层仅允许包含 {EXPECTED_APP_NAME}，实际为：{top_level}"
            )
        unpacked_app = extract_dir / EXPECTED_APP_NAME
        unpacked_plist = check_bundle_hygiene(unpacked_app, expected_bundle_id)
        unpacked_arch, unpacked_slices = detect_arch_and_slices(unpacked_app)
        unpacked_signing = inspect_signing(unpacked_app, expected_bundle_id, unpacked_slices)

        if unpacked_plist != expected_plist_meta:
            raise ValueError(
                f"压缩包内 Info.plist 元数据（{unpacked_plist}）与 --app（{expected_plist_meta}）不一致"
            )
        if unpacked_arch != expected_arch:
            raise ValueError(
                f"压缩包内二进制架构（{unpacked_arch}）与 --app（{expected_arch}）不一致"
            )
        if unpacked_signing != expected_signing:
            raise ValueError("压缩包内应用签名或 CDHash 与 --app 不一致")

    return hasher.hexdigest(), size


def parse_published_at(raw: str | None) -> str:
    if raw is None:
        return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    value = raw.strip()
    if not value:
        raise ValueError("--published-at 不能为空")
    try:
        normalized = value[:-1] + "+00:00" if value.endswith("Z") else value
        parsed = datetime.fromisoformat(normalized)
    except ValueError as exc:
        raise ValueError(f"--published-at 不是合法的 ISO-8601 时间：{value!r}") from exc
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_release_notes(notes_file: Path | None, inline_notes: str | None) -> str:
    if notes_file is not None and inline_notes is not None:
        raise ValueError("--notes-file 与 --notes 不能同时指定")
    if notes_file is not None:
        if notes_file.is_symlink():
            raise ValueError(f"拒绝读取符号链接发布说明文件：{notes_file}")
        try:
            attrs = notes_file.lstat()
        except OSError as exc:
            raise ValueError(f"找不到发布说明文件：{notes_file}") from exc
        if not stat.S_ISREG(attrs.st_mode):
            raise ValueError(f"发布说明路径必须为普通文件：{notes_file}")
        if attrs.st_size > MAX_MANIFEST_BYTES:
            raise ValueError(
                f"发布说明文件体积（{attrs.st_size} 字节）超出 {MAX_MANIFEST_BYTES} 字节安全上限"
            )
        return notes_file.read_text(encoding="utf-8").strip()
    if inline_notes is not None:
        return inline_notes.strip()
    return ""


def validate_manifest_schema(manifest: dict, expected_bundle_id: str) -> str:
    if manifest["schemaVersion"] != SCHEMA_VERSION:
        raise ValueError("schemaVersion 必须为 1")
    if manifest["channel"] not in VALID_CHANNELS:
        raise ValueError(f"channel 必须属于 {VALID_CHANNELS}")
    if manifest["bundleIdentifier"] != expected_bundle_id:
        raise ValueError("bundleIdentifier 不匹配")
    if not SEMVER_RE.fullmatch(manifest["version"]):
        raise ValueError("version 不是合法的 SemVer 2.0.0")
    if not isinstance(manifest["build"], int) or manifest["build"] <= 0:
        raise ValueError("build 必须为正整数")
    if not OS_VERSION_RE.fullmatch(manifest["minOS"]):
        raise ValueError("minOS 格式无效")
    if manifest["arch"] not in VALID_ARCHS:
        raise ValueError(f"arch 必须属于 {VALID_ARCHS}")

    artifact = manifest["artifact"]
    if artifact["format"] != "zip":
        raise ValueError("artifact.format 必须为 zip")
    validate_https_url(artifact["url"], "artifact.url")
    if not isinstance(artifact["mirrorUrls"], list):
        raise ValueError("artifact.mirrorUrls 必须为数组")
    for mirror in artifact["mirrorUrls"]:
        validate_https_url(mirror, "artifact.mirrorUrls")
    if len(artifact["sha256"]) != 64 or not HEX_RE.fullmatch(artifact["sha256"]):
        raise ValueError("artifact.sha256 格式无效")
    if not (0 < artifact["size"] <= MAX_ARCHIVE_BYTES):
        raise ValueError("artifact.size 超出范围")

    signing = manifest["signing"]
    dr = signing.get("designatedRequirement", "").strip()
    if not dr or dr.startswith("cdhash "):
        raise ValueError("signing.designatedRequirement 无效或为临时签名")
    if len(signing["certSHA1"]) != 40 or not HEX_RE.fullmatch(signing["certSHA1"]):
        raise ValueError("signing.certSHA1 格式无效")
    if len(signing["certSHA256"]) != 64 or not HEX_RE.fullmatch(signing["certSHA256"]):
        raise ValueError("signing.certSHA256 格式无效")
    if len(signing["cdhash"]) < 40 or len(signing["cdhash"]) % 2 != 0 or not HEX_RE.fullmatch(signing["cdhash"]):
        raise ValueError("signing.cdhash 格式无效")
    slice_hashes = signing.get("cdhashes")
    if slice_hashes is not None:
        if not isinstance(slice_hashes, dict) or not slice_hashes:
            raise ValueError("signing.cdhashes 必须为非空对象")
        for slice_name, slice_hash in slice_hashes.items():
            if slice_name not in VALID_SLICES:
                raise ValueError(f"signing.cdhashes 包含非法架构切片：{slice_name!r}")
            if (
                not isinstance(slice_hash, str)
                or len(slice_hash) < 40
                or len(slice_hash) % 2 != 0
                or not HEX_RE.fullmatch(slice_hash)
            ):
                raise ValueError(f"signing.cdhashes[{slice_name!r}] 格式无效")
        if manifest["arch"] == "universal":
            if "arm64" not in slice_hashes or "x86_64" not in slice_hashes:
                raise ValueError("universal 清单的 signing.cdhashes 必须同时包含 arm64 与 x86_64")
        elif manifest["arch"] not in slice_hashes:
            raise ValueError(f"signing.cdhashes 缺少目标架构 {manifest['arch']!r}")

    rendered = json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"
    encoded_bytes = rendered.encode("utf-8")
    if len(encoded_bytes) > MAX_MANIFEST_BYTES:
        raise ValueError(
            f"生成的更新清单体积（{len(encoded_bytes)} 字节）超出 {MAX_MANIFEST_BYTES} 字节安全上限，"
            "请精简发布说明。"
        )
    return rendered


def atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise ValueError(f"拒绝写入符号链接输出路径：{path}")
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="校验已签名 AirCue.app 与发布压缩包，生成符合 AirCue 原生更新器规范的 latest-mac.json。"
    )
    parser.add_argument("--app", type=Path, required=True, help="已签名的 AirCue.app 路径")
    parser.add_argument("--zip", dest="zip_path", type=Path, required=True, help="发布压缩包 AirCue.zip 路径")
    parser.add_argument("--url", required=True, help="主 HTTPS 下载地址")
    parser.add_argument(
        "--mirror",
        dest="mirrors",
        action="append",
        default=[],
        help="可选 HTTPS 镜像下载地址（可重复传入多次）",
    )
    parser.add_argument(
        "--channel",
        choices=VALID_CHANNELS,
        default="stable",
        help="发布通道（默认：stable）",
    )
    parser.add_argument("--notes-file", type=Path, default=None, help="UTF-8 发布说明文件路径")
    parser.add_argument("--notes", default=None, help="内联发布说明文本")
    parser.add_argument(
        "--published-at",
        default=None,
        help="发布时间（ISO-8601 UTC，默认当前 UTC 时间）",
    )
    parser.add_argument(
        "--expected-bundle-id",
        default=DEFAULT_BUNDLE_ID,
        help=f"预期 CFBundleIdentifier（默认：{DEFAULT_BUNDLE_ID}）",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=None,
        help="输出 latest-mac.json 路径（省略或传 '-' 时输出到标准输出）",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    # Reject symlinks BEFORE .resolve() so symlinked --app / --zip inputs are never silently followed.
    if args.app.is_symlink():
        raise ValueError(f"拒绝使用符号链接作为 --app：{args.app}")
    if args.zip_path.is_symlink():
        raise ValueError(f"拒绝使用符号链接作为 --zip：{args.zip_path}")

    app_path = args.app.resolve()
    zip_path = args.zip_path.resolve()

    if app_path.name != EXPECTED_APP_NAME:
        raise ValueError(f"--app 目录名必须为 {EXPECTED_APP_NAME}，实际为：{app_path.name!r}")

    primary_url = validate_https_url(args.url, "--url")
    mirror_urls: list[str] = []
    seen_urls = {primary_url}
    for mirror in args.mirrors:
        validated = validate_https_url(mirror, "--mirror")
        if validated not in seen_urls:
            seen_urls.add(validated)
            mirror_urls.append(validated)

    plist_meta = check_bundle_hygiene(app_path, args.expected_bundle_id)
    arch, slices = detect_arch_and_slices(app_path)
    signing_meta = inspect_signing(app_path, args.expected_bundle_id, slices)
    zip_sha256, zip_size = hash_and_validate_zip(
        zip_path,
        expected_bundle_id=args.expected_bundle_id,
        expected_plist_meta=plist_meta,
        expected_arch=arch,
        expected_signing=signing_meta,
    )
    published_at = parse_published_at(args.published_at)
    release_notes = read_release_notes(args.notes_file, args.notes)

    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "channel": args.channel,
        "bundleIdentifier": plist_meta["bundleIdentifier"],
        "version": plist_meta["version"],
        "build": plist_meta["build"],
        "minOS": plist_meta["minOS"],
        "arch": arch,
        "publishedAt": published_at,
        "releaseNotes": release_notes,
        "artifact": {
            "format": "zip",
            "url": primary_url,
            "mirrorUrls": mirror_urls,
            "sha256": zip_sha256,
            "size": zip_size,
        },
        "signing": signing_meta,
    }

    rendered = validate_manifest_schema(manifest, args.expected_bundle_id)

    if args.out is None or str(args.out) == "-":
        sys.stdout.write(rendered)
    else:
        atomic_write_text(args.out, rendered)
        sys.stderr.write(f"已生成更新清单：{args.out}\n")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as error:
        stderr = (error.stderr or "").strip()
        sys.exit(f"生成更新清单失败：{error}\n{stderr}")
    except (ValueError, OSError, plistlib.InvalidFileException) as error:
        sys.exit(f"生成更新清单失败：{error}")
