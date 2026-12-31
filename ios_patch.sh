#!/bin/bash
# iOS 工程补丁：部署目标 16.0 + 注册原生 Swift 源文件到 Xcode Compile Sources
set -e
cd "$(dirname "$0")"
python3 - <<'PY'
import re
p = "ios/Runner.xcodeproj/project.pbxproj"
s = open(p).read()
s = re.sub(r'IPHONEOS_DEPLOYMENT_TARGET = [0-9]+\.[0-9]+', 'IPHONEOS_DEPLOYMENT_TARGET = 16.0', s)
if "PhotonNativeEngine.swift" in s:
    print("Swift sources already registered")
    raise SystemExit(0)

F1, F2 = "A10000000000000000000001", "A10000000000000000000002"
B1, B2 = "A10000000000000000000003", "A10000000000000000000004"

def insert_after(text, anchor, addition):
    assert anchor in text, "anchor missing: " + anchor
    return text.replace(anchor, anchor + addition, 1)

s = insert_after(s, "/* Begin PBXBuildFile section */\n",
    f"\t\t{B1} /* PhotonNativeEngine.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F1} /* PhotonNativeEngine.swift */; }};\n"
    f"\t\t{B2} /* PhotonMetalShader.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F2} /* PhotonMetalShader.swift */; }};\n")

s = insert_after(s, "/* Begin PBXFileReference section */\n",
    f"\t\t{F1} /* PhotonNativeEngine.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = PhotonNativeEngine.swift; sourceTree = \"<group>\"; }};\n"
    f"\t\t{F2} /* PhotonMetalShader.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = PhotonMetalShader.swift; sourceTree = \"<group>\"; }};\n")

s = insert_after(s, "\t\t\t\t74858FAE1ED2DC5600515810 /* AppDelegate.swift */,\n",
    f"\t\t\t\t{F1} /* PhotonNativeEngine.swift */,\n"
    f"\t\t\t\t{F2} /* PhotonMetalShader.swift */,\n")

s = insert_after(s, "\t\t\t\t74858FAF1ED2DC5600515810 /* AppDelegate.swift in Sources */,\n",
    f"\t\t\t\t{B1} /* PhotonNativeEngine.swift in Sources */,\n"
    f"\t\t\t\t{B2} /* PhotonMetalShader.swift in Sources */,\n")

open(p, "w").write(s)
print("Registered PhotonNativeEngine.swift and PhotonMetalShader.swift")
PY
