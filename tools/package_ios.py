"""Link libsims2_ios.a with ANGLE (Metal) and package clean The_Sims_2_iOS_Lite_v1.0.0.ipa for iPadOS."""
import os, plistlib, shutil, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/ios-arm64"
ANGLE_DIR = ROOT / "ios/third_party/angle/prebuilt/angle-ios"

def xcrun_path(tool, sdk="iphoneos"):
    return Path(subprocess.check_output(["xcrun", "--sdk", sdk, "--find", tool], text=True).strip())

def xcrun_sdk(sdk="iphoneos"):
    return Path(subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip())

def main():
    os.chdir(ROOT)
    sdk_path = xcrun_sdk("iphoneos")
    clangxx = xcrun_path("clang++", "iphoneos")

    app_dir = OUT / "Payload/Sims2.app"
    if app_dir.exists():
        shutil.rmtree(app_dir)
    (app_dir / "Frameworks").mkdir(parents=True)

    shutil.copytree(ANGLE_DIR / "libEGL.xcframework/ios-arm64/libEGL.framework", app_dir / "Frameworks/libEGL.framework")
    shutil.copytree(ANGLE_DIR / "libGLESv2.xcframework/ios-arm64/libGLESv2.framework", app_dir / "Frameworks/libGLESv2.framework")

    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "Sims2",
        "CFBundleIdentifier": "www.vrkutak.com.ts2",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "The Sims 2",
        "CFBundleDisplayName": "The Sims 2",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.5.0",
        "CFBundleVersion": "1",
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": "15.0",
        "UIDeviceFamily": list([1, 2]),
        "UILaunchScreen": {},
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
        "UISupportedInterfaceOrientations~ipad": ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
        "UIRequiresFullScreen": True,
        "UIStatusBarHidden": True,
        "LSApplicationCategoryType": "public.app-category.games",
        "GCSupportsGameMode": True,
        "CADisableMinimumFrameDurationOnPhone": True,
        "CFBundleIcons": {
            "CFBundlePrimaryIcon": {
                "CFBundleIconFiles": ["AppIcon60x60"],
                "UIPrerenderedIcon": True,
            }
        },
        "CFBundleIcons~ipad": {
            "CFBundlePrimaryIcon": {
                "CFBundleIconFiles": ["AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5"],
                "UIPrerenderedIcon": True,
            }
        },
        "UIFileSharingEnabled": True,
        "LSSupportsOpeningDocumentsInPlace": True,
        "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {
                "UIWindowSceneSessionRoleApplication": [
                    {"UISceneConfigurationName": "Default Configuration", "UISceneDelegateClassName": "Sims2SceneDelegate"}
                ]
            },
        },
    }
    xcassets = ROOT / "ios/Assets.xcassets"
    icon_src = ROOT / "ios/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
    if not icon_src.is_file():
        icon_src = ROOT / "icon.png"

    actool_ok = False
    if xcassets.is_dir():
        partial_plist = OUT / "assetcatalog_generated_info.plist"
        if partial_plist.exists():
            partial_plist.unlink()
        actool_cmd = [
            "xcrun", "actool", str(xcassets),
            "--compile", str(app_dir),
            "--platform", "iphoneos",
            "--minimum-deployment-target", "15.0",
            "--target-device", "ipad",
            "--target-device", "iphone",
            "--app-icon", "AppIcon",
            "--output-partial-info-plist", str(partial_plist),
        ]
        ac_res = subprocess.run(actool_cmd, capture_output=True, text=True)
        if ac_res.returncode == 0 and partial_plist.is_file():
            with open(partial_plist, "rb") as pf:
                partial_info = plistlib.load(pf)
            info.update(partial_info)
            actool_ok = True
            print("Compiled ios/Assets.xcassets (AppIcon) into Assets.car", flush=True)
        else:
            print(f"Warning: actool failed ({ac_res.returncode}), falling back to sips: {ac_res.stderr[:400]}", flush=True)

    if not actool_ok and icon_src.is_file():
        for name, px in [
            ("AppIcon60x60@2x.png", 120),
            ("AppIcon60x60@3x.png", 180),
            ("AppIcon76x76@2x~ipad.png", 152),
            ("AppIcon83.5x83.5@2x~ipad.png", 167),
        ]:
            subprocess.run(["sips", "-z", str(px), str(px), str(icon_src), "--out", str(app_dir / name)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    with open(app_dir / "Info.plist", "wb") as f:
        plistlib.dump(info, f)

    lto_cache = OUT / "lto_cache"
    exe = app_dir / "Sims2"
    base_link_cmd = [
        str(clangxx), "-target", "arm64-apple-ios15.0", "-isysroot", str(sdk_path),
        "-flto=thin", "-Wl,-cache_path_lto," + str(lto_cache),
        "-Wl,-dead_strip", "-Wl,-force_load", str(OUT / "libsims2_ios.a"),
        "-F" + str(app_dir / "Frameworks"), "-framework", "libEGL", "-framework", "libGLESv2",
        "-framework", "UIKit", "-framework", "Foundation", "-framework", "QuartzCore",
        "-framework", "Metal", "-framework", "IOSurface", "-weak_framework", "MetalFX",
        "-framework", "AVFoundation", "-framework", "AudioToolbox", "-framework", "CoreGraphics",
        "-Wl,-rpath,@executable_path/Frameworks", "-lz", "-lm", "-lpthread", "-o", str(exe),
    ]
    link_attempts = [
        ("default (ld-prime ThinLTO)", []),
        ("ld_classic ThinLTO fallback", ["-Wl,-ld_classic"]),
        ("ld-prime no_deduplicate fallback", ["-Wl,-no_deduplicate"]),
    ]
    last_stderr = ""
    linked = False
    for idx, (label, extra_flags) in enumerate(link_attempts):
        if idx > 0 and lto_cache.exists():
            shutil.rmtree(lto_cache, ignore_errors=True)
        lto_cache.mkdir(parents=True, exist_ok=True)
        cmd = base_link_cmd[:1] + extra_flags + base_link_cmd[1:]
        print(f"Linking Sims2 ({label})...", flush=True)
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode == 0:
            linked = True
            break
        last_stderr = res.stderr
        print(f"Link attempt '{label}' failed (rc={res.returncode}):\n{res.stderr[-2500:]}", flush=True)
    if not linked:
        print(last_stderr[-6000:], flush=True)
        sys.exit(1)

    strip_tool = xcrun_path("strip", "iphoneos")
    strip_res = subprocess.run([str(strip_tool), "-x", str(exe)], capture_output=True, text=True)
    if strip_res.returncode != 0:
        print(f"Warning: strip -x failed ({strip_res.returncode}): {strip_res.stderr[:200]}", flush=True)

    for item in [app_dir / "Frameworks/libEGL.framework", app_dir / "Frameworks/libGLESv2.framework", app_dir]:
        subprocess.run(["codesign", "--force", "--sign", "-", str(item)], check=False)

    ipa = OUT / "The_Sims_2_iOS_Lite_v1.0.0.ipa"
    if ipa.exists():
        ipa.unlink()
    subprocess.run(["zip", "-qry", str(ipa), "Payload"], cwd=OUT, check=True)
    print(f"Created clean {ipa} ({ipa.stat().st_size / 1e6:.1f} MB)", flush=True)

if __name__ == "__main__":
    main()
