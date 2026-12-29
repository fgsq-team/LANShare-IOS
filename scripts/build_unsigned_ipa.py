#!/usr/bin/env python3
"""Build an unsigned .ipa for LANShare (device build, code signing disabled).

版本号逻辑与 Android 版 app/build.gradle / GITHUB_RELEASE.md 保持一致：

    versionCode = 100000000 + YYMMDD*100 + 当日构建序号
    versionName = <major>.<minor>.<patch>[_dev]
    Release 产物名 = LANShare_<versionName>_<versionCode>.ipa
    tag = v<versionName>，标题 = LANShare <versionName>
    版本名含 _dev 时发布到 prerelease（dev 通道），否则正式版

改版本号请只改下面 VERSION_* 常量；脚本会把 MARKETING_VERSION /
CURRENT_PROJECT_VERSION 传给 xcodebuild，并在打包后校验 Info.plist，
保证「tag 与包内版本一致」。
"""

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# --- 版本号（对齐 app/build.gradle 顶部的 versionMajor/Minor/Patch/Date/Build）---
VERSION_MAJOR = 1
VERSION_MINOR = 0
VERSION_PATCH = 1
VERSION_DATE = "261229"   # YYMMDD
VERSION_BUILD = 1         # 当日构建序号，同日二次发布 +1
DEV_CHANNEL = True        # 对应 build.gradle versionName 的 _dev 后缀

VERSION_CODE = 100000000 + int(VERSION_DATE) * 100 + VERSION_BUILD
VERSION_NAME = f"{VERSION_MAJOR}.{VERSION_MINOR}.{VERSION_PATCH}" + ("_dev" if DEV_CHANNEL else "")
DEFAULT_OUTPUT = f"build/LANShare_{VERSION_NAME}_{VERSION_CODE}.ipa"
RELEASE_TAG = f"v{VERSION_NAME}"
RELEASE_TITLE = f"LANShare {VERSION_NAME}"
PRERELEASE = DEV_CHANNEL


def run(cmd, **kwargs):
    print("$", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True, **kwargs)


def plist_raw(plist: Path, key: str) -> str:
    return subprocess.check_output(
        ["/usr/bin/plutil", "-extract", key, "raw", "-o", "-", str(plist)],
        text=True,
    ).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", default="LANShare.xcodeproj")
    parser.add_argument("--scheme", default="LANShare")
    parser.add_argument("--configuration", default="Release")
    parser.add_argument("--archs", default="arm64")
    parser.add_argument("--derived-data", default="build/DerivedData")
    parser.add_argument("--output", default=DEFAULT_OUTPUT)
    parser.add_argument("--clean", action="store_true", help="remove derived data before building")
    parser.add_argument("--print-release-meta", action="store_true",
                        help="only print tag/title/prerelease/asset name for the release step")
    args = parser.parse_args()

    asset = Path(args.output).name
    if args.print_release_meta:
        print(f"tag={RELEASE_TAG}")
        print(f"title={RELEASE_TITLE}")
        print(f"prerelease={'yes' if PRERELEASE else 'no'}")
        print(f"asset={asset}")
        print(f"versionName={VERSION_NAME} versionCode={VERSION_CODE}")
        return

    print(f"versionName={VERSION_NAME} versionCode={VERSION_CODE} tag={RELEASE_TAG} "
          f"prerelease={'yes' if PRERELEASE else 'no'}", flush=True)

    derived_data = ROOT / args.derived_data
    output = ROOT / args.output
    staging = derived_data.parent / "Payload"

    if args.clean and derived_data.exists():
        shutil.rmtree(derived_data)

    run(
        [
            "xcodebuild",
            "-project", str(ROOT / args.project),
            "-scheme", args.scheme,
            "-configuration", args.configuration,
            "-sdk", "iphoneos",
            "-destination", "generic/platform=iOS",
            "-derivedDataPath", str(derived_data),
            f"ARCHS={args.archs}",
            "ONLY_ACTIVE_ARCH=NO",
            f"MARKETING_VERSION={VERSION_NAME}",
            f"CURRENT_PROJECT_VERSION={VERSION_CODE}",
            "CODE_SIGN_IDENTITY=",
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGN_ENTITLEMENTS=",
            "build",
        ],
        cwd=ROOT,
    )

    app = derived_data / "Build" / "Products" / f"{args.configuration}-iphoneos" / f"{args.scheme}.app"
    if not app.is_dir():
        sys.exit(f"app bundle not found: {app}")
    for leftover in ("_CodeSignature", "embedded.mobileprovision"):
        if (app / leftover).exists():
            sys.exit(f"unexpected signing artifact in bundle: {leftover}")

    plist = app / "Info.plist"
    short = plist_raw(plist, "CFBundleShortVersionString")
    build = plist_raw(plist, "CFBundleVersion")
    if short != VERSION_NAME or build != str(VERSION_CODE):
        sys.exit(f"version mismatch: Info.plist has {short}({build}), expected {VERSION_NAME}({VERSION_CODE})")

    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)
    shutil.copytree(app, staging / app.name, symlinks=True)

    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        output.unlink()
    run(["zip", "-r", "-y", "-q", str(output), "Payload"], cwd=staging.parent)
    shutil.rmtree(staging)

    print(f"\n{output} ({output.stat().st_size / 1024 / 1024:.1f} MB)")
    print(f"release: tag={RELEASE_TAG} title={RELEASE_TITLE} "
          f"prerelease={'yes' if PRERELEASE else 'no'} asset={asset}")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as e:
        sys.exit(f"command failed with exit code {e.returncode}")
