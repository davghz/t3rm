#!/usr/bin/env python3
import argparse
import hashlib
import pathlib
import plistlib
import subprocess
import tempfile

parser = argparse.ArgumentParser(description="Check identity and contents of a completed t3rm Debian package")
parser.add_argument("deb", type=pathlib.Path)
parser.add_argument("variant", choices=["production", "review"])
args = parser.parse_args()
deb = args.deb.resolve()
bundle = "com.davghz.t3rm" + (".review" if args.variant == "review" else "")
url_scheme = "t3rm-review-ssh" if args.variant == "review" else "t3rm-ssh"
app_name = bundle if args.variant == "review" else "t3rm"

def require(condition, message):
    if not condition:
        raise SystemExit(message)

def output(*command):
    return subprocess.check_output(command).decode().strip()

digest = hashlib.sha256(deb.read_bytes()).hexdigest()
require(deb.with_name(deb.name + ".sha256").read_text().split() == [digest, deb.name], "Bad package checksum")
version_file = pathlib.Path(__file__).resolve().parents[1] / "packaging/Version.xcconfig"
versions = dict(line.split(" = ", 1) for line in version_file.read_text().splitlines() if line.strip())
for field, value in {"Package": bundle, "Architecture": "iphoneos-arm64", "Version": versions["T3_DEBIAN_VERSION"]}.items():
    require(output("dpkg-deb", "-f", str(deb), field) == value, f"Wrong Debian {field}")
with tempfile.TemporaryDirectory() as scratch:
    root = pathlib.Path(scratch)
    subprocess.run(["dpkg-deb", "-x", str(deb), scratch], check=True)
    app = root / "var" / "jb" / "Applications" / (app_name + ".app")
    module = app / "ClaudeCode/compact-welcome.cjs"
    require(module.is_file(), "Missing Claude terminal layout")
    for folder, extension in [("etc/profile.d", "sh"), ("usr/share/fish/vendor_conf.d", "fish")]:
        profile = root / "var/jb" / folder / f"{bundle}-claude.{extension}"
        require("/" + module.relative_to(root).as_posix() in profile.read_text(), "Wrong Claude profile path")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == bundle, "Bundle identifier mismatch")
    require(info["MinimumOSVersion"] == "15.1.1", "Deployment target mismatch")
    require(info["CFBundleVersion"] == versions["CURRENT_PROJECT_VERSION"] and
            info["CFBundleShortVersionString"] == versions["MARKETING_VERSION"], "Build version mismatch")
    require(set(info["UIDeviceFamily"]) == {1,2}, "Missing iPhone/iPad support")
    voice = args.variant == "production"
    expected_schemes = [url_scheme] + (["t3rm-codex-voice"] if voice else [])
    schemes = [scheme for entry in info["CFBundleURLTypes"] for scheme in entry["CFBundleURLSchemes"]]
    require(schemes == expected_schemes, "Unexpected terminal URL schemes")
    require(info.get("NSMicrophoneUsageDescription"), "Missing microphone usage description")
    require(info.get("NSSpeechRecognitionUsageDescription"), "Missing speech recognition usage description")
    executable = (app / "t3rm").read_bytes()
    for flag in [b"toggleDictation", b"TerminalDictation", b"SFSpeechRecognizer"]:
        require(flag in executable, "Missing terminal dictation controls")
    if voice:
        for flag in [b"CodexVoicePresent", b"T3RM_CODEX_VOICE_SCHEME", expected_schemes[-1].encode()]:
            require(flag in executable, "Missing Codex Voice handler in the packaged app")
    for name in ["t3rm", "T3ShellLauncher"]:
        path = app / name
        require(output("lipo", "-archs", str(path)) == "arm64", f"Wrong architecture for {name}")
        build = output("xcrun", "vtool", "-show-build", str(path)).split()
        require("IOS" in build and "15.1.1" in build, f"Wrong platform for {name}")
        libraries = output("otool", "-L", str(path))
        require(all(word not in libraries for word in ["SwiftTerm","SwiftUIX","NewTerm"]), f"Legacy linkage in {name}")
    require((app / "Assets.car").is_file() and (app / "RIGHTS.txt").is_file(), "Artwork or rights notice missing")
    require(all("newterm" not in p.name.lower() for p in root.rglob("*")), "Legacy file in independent package")
    for name in ["t3rm", "T3ShellLauncher"]:
        require((app / name).stat().st_mode & 0o005 == 0o005, f"Mobile user cannot read and execute {name}")
    entitlements = plistlib.loads(subprocess.check_output(["ldid", "-e", str(app / "t3rm")]))
    expected_entitlements = {
        "com.apple.private.security.no-container": True,
        "com.apple.security.iokit-user-client-class": ["AGXDeviceUserClient", "IOSurfaceRootUserClient"],
    }
    require(entitlements == expected_entitlements, "Unexpected app entitlements")
    require(not output("ldid", "-e", str(app / "T3ShellLauncher")), "Unexpected shell launcher entitlements")
print(f"{bundle} {digest} verified")
