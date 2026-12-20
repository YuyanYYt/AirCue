#!/usr/bin/env python3
"""Native macOS signing smoke test. No real app, production keys or GUI."""
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import sys
import tempfile


PROJECT = Path(__file__).resolve().parents[1]
BUILD = PROJECT / ".build"
SCRIPT = PROJECT / "Scripts/sign-local.py"


def sample(parent, version, identifier="com.cptdive.mac"):
    app = parent / "CptDive.app"
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    (contents / "Resources/sample.txt").write_text(f"version {version}\n")
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleName": "CptDive",
        "CFBundleExecutable": "CptDive", "CFBundlePackageType": "APPL",
        "CFBundleVersion": str(version),
    }))
    subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", contents / "MacOS/CptDive"],
                   input=f"int main(void) {{ return {version}; }}\n", text=True, check=True)
    return app


def main():
    # Reuse only the pinned, pre-verified signing tool. Both test identities
    # live under this newly created 0700 directory.
    source = runpy.run_path(str(SCRIPT))
    source["check_digest"](source["TOOL"], source["TOOL_SHA256"])
    root = Path(tempfile.mkdtemp(prefix="signing-tests.", dir=BUILD))
    print(f"测试目录 {root}", flush=True)
    build = root / ".build"
    build.mkdir()
    (build / "signing-tools").symlink_to(source["TOOLS"], target_is_directory=True)
    script = root / "Scripts/sign-local.py"
    script.parent.mkdir()
    shutil.copy2(SCRIPT, script)
    signer = runpy.run_path(str(script))
    verify = signer["verify"]
    identity = signer["IDENTITY"]

    def cli(*args, reject=False):
        env = dict(os.environ)
        env.pop("CPTDIVE_SIGN_IDENTITY", None)
        result = subprocess.run([sys.executable, script, *args], env=env, capture_output=True, text=True)
        if (result.returncode == 0) == reject:
            raise AssertionError(f"{args!r}\n{result.stdout}\n{result.stderr}")
        return result.stderr if reject else result.stdout

    def release(number):
        return sample(Path(tempfile.mkdtemp(prefix="release.", dir=build)), number)

    first = release(1)
    assert "缺少本机签名身份" in cli("build", first, "--destination", root / "one", reject=True)
    assert not identity.exists()
    req = cli("init").strip()
    cli("init", reject=True)
    assert signer["local_requirement"](identity) == req
    cert = identity / "certificate.pem"
    cert.chmod(0o644)
    assert "权限异常" in cli("build", first, "--destination", root / "one", reject=True)
    cert.chmod(0o600)
    print("通过  缺失身份、重复初始化、权限错误均被拒绝")

    second = release(2)
    cli("build", first, "--destination", root / "one")
    cli("build", second, "--destination", root / "two")
    one = root / "one/CptDive.app"
    two = root / "two/CptDive.app"
    old = verify(one, req)
    new = verify(two, req)
    assert old.cdhash != new.cdhash and old.requirement == new.requirement == req
    assert "均满足" in cli("compare", one, two)
    print(f"通过  两个不同程序满足相同本机要求并通过双向校验\n{old.cdhash}\n{new.cdhash}\n{req}")

    destination = root / "installed"
    target = sample(destination, 0)
    signer["run"]("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", target)
    original = verify(target)
    assert original.adhoc
    assert "--migrate-adhoc" in cli("install", one, "--destination", destination, reject=True)
    assert verify(target) == original
    cli("install", one, "--destination", destination, "--migrate-adhoc")
    assert verify(one, req) == verify(target, req) == old
    cli("install", two, "--destination", destination)
    assert verify(two, req) == verify(target, req) == new
    for pattern in ("backup.*/CptDive.app", "install.*/CptDive.app"):
        copies = [verify(p) for p in build.glob(pattern)]
        assert len(copies) == 2 and set(copies) == {original, old}
    print("通过  首次显式迁移、再次更新、备份和交换后原件校验")

    other = root / "other-identity"
    signer["create_identity"](other)
    foreign = sample(root / "foreign", 3)
    other_req = signer["sign"](foreign, other)
    assert other_req != req and verify(foreign, other_req)
    cli("compare", two, foreign, reject=True)
    cli("install", foreign, "--destination", destination, "--migrate-adhoc", reject=True)
    cli("install", two, "--destination", foreign.parent, "--migrate-adhoc", reject=True)
    assert verify(foreign, other_req) and verify(target, req) == new
    wrong_id = sample(root / "wrong-id", 4, "invalid.example.CptDive")
    assert "应用标识" in cli("install", wrong_id, "--destination", destination, reject=True)
    (one / "Contents/Resources/sample.txt").write_text("changed\n")
    cli("install", one, "--destination", destination, reject=True)
    cli("install", two, "--destination", two.parent, reject=True)
    assert verify(target, req) == new and len(list(build.glob("backup.*"))) == 2
    print("通过  拒绝其他证书、不同标识、资源篡改和目标重叠，现有安装保持不变")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("请关闭 Python 优化模式后执行签名测试。")
    main()
