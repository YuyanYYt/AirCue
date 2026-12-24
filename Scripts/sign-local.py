#!/usr/bin/env python3
"""AirCue 本机签名和安装。身份只在显式 init 时生成，安装前用系统工具验证。"""
import argparse
import ctypes
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from typing import NamedTuple


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
IDENTITY = ROOT / ".env.aircue-signing"
APP_ID = "com.aircue.mac"
PACKAGE = "apple-codesign-0.29.0-macos-universal"
TOOLS = BUILD / "signing-tools"
TOOL = TOOLS / PACKAGE / "rcodesign"
ARCHIVE_SHA256 = "d98372d5524226ccf9dc0eda03d4e4f5826182dabb2fc3f2bd303ed9113a748d"
TOOL_SHA256 = "75ef370d4de9fc99d8b26a168bed9c256da8364d8b9fdb2be762ab42fc6a9978"


def invoke(*args):
    # Ignore personal rcodesign settings, signing credentials and remote signing
    # endpoints. Pass only local paths to the tools, never key material.
    return subprocess.run(args, check=True, capture_output=True, text=True,
                          stdin=subprocess.DEVNULL, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})


def run(*args):
    return invoke(*args).stdout.strip()


def check_digest(path, expected):
    if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise ValueError(f"签名工具 SHA-256 不匹配，已停止使用 {path}")


def prepare_tool():
    if not TOOL.exists():
        TOOLS.mkdir(parents=True, exist_ok=True)
        archive = TOOLS / (PACKAGE + ".tar.gz")
        if not archive.exists():
            url = "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F0.29.0/"
            part = Path(tempfile.mkdtemp(dir=TOOLS)) / archive.name
            run("/usr/bin/curl", "-q", "-fsSL", "--proto", "=https", "--retry", "2",
                "--max-time", "180", "-o", part, url + archive.name)
            check_digest(part, ARCHIVE_SHA256)
            part.rename(archive)
        check_digest(archive, ARCHIVE_SHA256)
        run("/usr/bin/tar", "-xzf", archive, "-C", TOOLS)
    check_digest(TOOL, TOOL_SHA256)


def create_identity(folder):
    # mkdir is exclusive. Even partial credentials must never be overwritten.
    folder.mkdir(mode=0o700)
    old_mask = os.umask(0o077)
    try:
        run("/usr/bin/openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt",
            "rsa_keygen_bits:3072", "-out", folder / "key.pem")
        run("/usr/bin/openssl", "req", "-new", "-batch", "-x509", "-sha256", "-days", "7300",
            "-key", folder / "key.pem", "-out", folder / "certificate.pem",
            "-subj", "/CN=AirCue Local Code Signing",
            "-addext", "basicConstraints=critical,CA:FALSE",
            "-addext", "keyUsage=critical,digitalSignature",
            "-addext", "extendedKeyUsage=critical,codeSigning")
    finally:
        os.umask(old_mask)


def local_requirement(folder):
    if not folder.exists():
        raise ValueError("缺少本机签名身份。旧项目请先恢复 .env.aircue-signing/，"
                         "全新安装才执行 python3 Scripts/sign-local.py init。")
    cert = folder / "certificate.pem"
    for path in (folder, cert, folder / "key.pem"):
        attrs = path.lstat()
        expected = stat.S_IFDIR | 0o700 if path == folder else stat.S_IFREG | 0o600
        if (attrs.st_mode != expected or attrs.st_uid != os.getuid()
                or (path != folder and attrs.st_nlink != 1)):
            raise ValueError(f"身份文件的类型、所有者或权限异常，已停止使用 {path}")
    run("/usr/bin/openssl", "x509", "-in", cert, "-noout", "-checkend", "0")
    if run("/usr/bin/openssl", "x509", "-in", cert, "-noout", "-pubkey") != run(
            "/usr/bin/openssl", "pkey", "-in", folder / "key.pem", "-pubout"):
        raise ValueError("本机私钥与证书不匹配，请从同一份备份恢复。")
    # Apple's requirement language represents a certificate by its SHA-1
    # fingerprint. Both the X.509 signature and the code digest use SHA-256.
    fp = run("/usr/bin/openssl", "x509", "-in", cert, "-noout", "-sha1", "-fingerprint")
    digest = bytes.fromhex(fp.split("=")[-1].replace(":", "")).hex()
    if len(digest) != 40:
        raise ValueError("无法确定本机证书指纹")
    return f'identifier "{APP_ID}" and certificate leaf = H"{digest}"'


def check_bundle(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"需要真实应用目录 {app}")
    frameworks_dir = app / "Contents/Frameworks"
    for path in app.rglob("*"):
        attrs = path.lstat()
        if stat.S_ISLNK(attrs.st_mode):
            # Allow standard macOS versioned framework internal relative symlinks only.
            rel_fw = None
            if frameworks_dir.is_dir():
                for fw in frameworks_dir.glob("*.framework"):
                    if fw.is_dir() and not fw.is_symlink() and path.is_relative_to(fw):
                        rel_fw = fw
                        break
            if rel_fw is None:
                raise ValueError(f"应用包内含链接或特殊文件 {path}")
            link_target = os.readlink(path)
            if Path(link_target).is_absolute():
                raise ValueError(f"框架内禁止绝对路径符号链接 {path}")
            resolved = (path.parent / link_target).resolve()
            if not resolved.exists() or not resolved.is_relative_to(rel_fw.resolve()):
                raise ValueError(f"框架内符号链接越界或失效 {path}")
            continue
        if not (stat.S_ISDIR(attrs.st_mode) or (stat.S_ISREG(attrs.st_mode) and attrs.st_nlink == 1)):
            raise ValueError(f"应用包内含链接或特殊文件 {path}")
    binary = app / "Contents/MacOS/AirCue"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (not isinstance(info, dict) or info.get("CFBundleIdentifier") != APP_ID
            or info.get("CFBundleExecutable") != "AirCue" or info.get("CFBundlePackageType") != "APPL"
            or not binary.is_file() or not os.access(binary, os.X_OK)):
        raise ValueError(f"应用标识或可执行文件名称不匹配 {app}")


def sign(app, folder):
    check_bundle(app)
    req = local_requirement(folder)
    prepare_tool()
    binary_req = app.parent / "designated.req"
    run("/usr/bin/csreq", "-r", "=" + req, "-b", binary_req)
    run(TOOL, "-C", "/dev/null", "sign", "--timestamp-url", "none", "--digest", "sha256",
        "--code-requirements-file", binary_req, "--pem-file", folder / "certificate.pem",
        "--pem-file", folder / "key.pem", app)
    return req


class Signature(NamedTuple):
    requirement: str
    cdhash: str
    adhoc: bool


def verify(app, expected=None):
    check_bundle(app)
    frameworks_dir = app / "Contents/Frameworks"
    if frameworks_dir.is_dir():
        for fw in sorted(frameworks_dir.glob("*.framework")):
            run("/usr/bin/codesign", "--verify", "--strict", "--verbose=2", fw)
    # Check the actual signing certificate against an independently supplied
    # requirement. A matching string embedded in a bundle is insufficient.
    extra = ("-R", "=" + expected) if expected is not None else ()
    run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--verbose=2", *extra, app)
    result = invoke("/usr/bin/codesign", "--display", "--verbose=3", "-r-", app)
    metadata = result.stderr.splitlines()
    hashes = [s.removeprefix("CDHash=") for s in metadata if s.startswith("CDHash=")]
    if f"Identifier={APP_ID}" not in metadata or len(hashes) != 1:
        raise ValueError(f"签名标识或代码哈希不匹配 {app}")
    match = re.fullmatch(r"(?:# )?designated => (.+)", result.stdout.strip())
    if not match:
        raise ValueError(f"无法提取应用的指定要求 {app}")
    dr = match.group(1)
    adhoc = "Signature=adhoc" in metadata
    if adhoc != dr.startswith("cdhash ") or (adhoc and dr != f'cdhash H"{hashes[0]}"'):
        raise ValueError(f"不支持此临时签名或指定要求 {app}")
    if expected is not None and dr != expected:
        raise ValueError(f"候选包的指定要求与本项目本机证书不符 {app}")
    return Signature(dr, hashes[0], adhoc)


def compare(current, candidate, old, new):
    if old.adhoc or new.adhoc:
        raise ValueError("临时签名不支持稳定的双向校验。")
    for app, req in ((candidate, old), (current, new)):
        run("/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R", "=" + req.requirement, app)
    print("两个版本均满足对方的指定要求。")


def activate(candidate, target, expected, migrate=False, keep_source=False):
    new = verify(candidate, expected)
    if new.adhoc:
        raise ValueError("拒绝安装临时签名候选包。")
    if target.is_symlink() or target.resolve() == candidate.resolve():
        raise ValueError("安装目标不能是符号链接或候选包本身")
    target.parent.mkdir(parents=True, exist_ok=True)
    exists = target.exists()
    if exists:
        old = verify(target)
        if old.adhoc:
            if not migrate or expected is None:
                raise ValueError("旧包使用临时签名。迁移可能要重新确认一次系统权限，"
                                 f"确认后仅首次安装使用 --migrate-adhoc。已签名候选包为 {candidate}")
            print("首次迁移临时签名，旧版授权可能需在系统中重新确认一次。", file=sys.stderr)
        else:
            compare(target, candidate, old, new)
            if expected is not None and old.requirement != expected:
                raise ValueError("已安装应用的指定要求与本机证书不一致。")

    if keep_source:
        BUILD.mkdir(exist_ok=True)
        copy = Path(tempfile.mkdtemp(prefix="install.", dir=BUILD)) / "AirCue.app"
        run("/usr/bin/ditto", candidate, copy)
        if verify(copy, expected) != new:
            raise ValueError("安装副本与原候选包不一致。")
        candidate = copy

    if exists:
        # Preserve a verified copy as well as the original left by RENAME_SWAP.
        backup = Path(tempfile.mkdtemp(prefix="backup.", dir=BUILD)) / "AirCue.app"
        run("/usr/bin/ditto", target, backup)
        if verify(backup) != old or verify(target) != old:
            raise ValueError("备份验证失败，或备份期间原应用已发生变化。")
        print(f"已验证旧包备份 {backup}", flush=True)

    # Darwin renamex_np(2) either atomically exchanges two directories or
    # creates a new destination exclusively. Never remove the previous app.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    flag = 0x00000002 if exists else 0x00000004  # RENAME_SWAP / RENAME_EXCL
    if rename(os.fsencode(candidate), os.fsencode(target), flag) != 0:
        raise OSError(ctypes.get_errno(), "未能原子安装，请检查目标目录和磁盘是否支持原子交换")
    if exists:
        print(f"原包已保留在 {candidate}")
    print(target)


def main():
    global APP_ID
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    commands.add_parser("init", help="全新项目仅执行一次，绝不替换现有身份")
    pair = commands.add_parser("compare", help="对两个包执行双向原生校验")
    pair.add_argument("current", type=Path)
    pair.add_argument("candidate", type=Path)
    for name in ("install", "build"):
        command = commands.add_parser(name, help="安装已签名候选" if name == "install" else "供 build.sh 调用")
        command.add_argument("candidate", type=Path)
        if name == "build":
            command.add_argument("--isolated", action="store_true",
                                 help="仅签发独立测试应用，目标固定在当前项目 dist")
        command.add_argument("--destination", type=Path, default=ROOT / "dist")
        command.add_argument("--migrate-adhoc", action="store_true")
    args = cli.parse_args()
    if args.action == "init":
        prepare_tool()
        create_identity(IDENTITY)
        print(local_requirement(IDENTITY))
        return
    candidate = args.candidate.absolute()
    if args.action == "compare":
        expected = local_requirement(IDENTITY)
        compare(args.current, candidate, verify(args.current, expected), verify(candidate, expected))
        return
    if args.action == "build" and args.isolated:
        APP_ID = "com.aircue.mac.dev"
        target = ROOT / "dist" / "AirCue Dev.app"
        if target.parent.is_symlink() or target.parent.resolve().parent != ROOT:
            raise ValueError("测试版只能放在本项目的 dist 目录。")
    else:
        target = args.destination.absolute() / "AirCue.app"
    if (candidate.resolve() == target.resolve() or candidate.resolve() in target.resolve().parents
            or target.resolve() in candidate.resolve().parents):
        raise ValueError("候选包与安装目标不能重叠。")
    if args.action == "install":
        expected = local_requirement(IDENTITY)
    else:
        if (candidate.name != "AirCue.app" or candidate.parent.is_symlink()
                or candidate.resolve().parent.parent != BUILD.resolve()
                or not candidate.parent.name.startswith("release.")):
            raise ValueError("只能给 build.sh 在 .build/release.* 中创建的候选签名")
        identity = os.environ.get("AIRCUE_SIGN_IDENTITY")
        if identity:
            if identity == "-":
                raise ValueError("临时签名不能稳定复用权限，请使用本机签名或已配置的签名身份")
            check_bundle(candidate)
            frameworks_dir = candidate / "Contents/Frameworks"
            if frameworks_dir.is_dir():
                for fw in sorted(frameworks_dir.glob("*.framework")):
                    run("/usr/bin/codesign", "--force", "--timestamp=none", "--sign", identity, fw)
            run("/usr/bin/codesign", "--force", "--timestamp=none", "--sign", identity, candidate)
            expected = None
        else:
            expected = sign(candidate, IDENTITY)
    activate(candidate, target, expected, args.migrate_adhoc, keep_source=args.action == "install")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"签名或安装中止，未更换当前应用。{error}\n{error.stderr.strip()}")
    except (ValueError, OSError, plistlib.InvalidFileException) as error:
        sys.exit(f"签名或安装中止，未更换当前应用。{error}")
