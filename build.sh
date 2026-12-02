#!/bin/zsh
set -euo pipefail

source_dir="${0:A:h}"
app="${1:-${source_dir:h}/取证截图.app}"
build_python="${EVIDENCE_BUILD_PYTHON:-python3}"
chip="$("$build_python" -c 'import platform; print(platform.machine())')"
stage="$(mktemp -d "${TMPDIR:-/tmp}/evidence-build.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
resources="$app/Contents/Resources"
helpers="$app/Contents/Helpers"
swift_cache="${TMPDIR:-/tmp}/evidence-swift-cache"
mkdir -p "$app/Contents/MacOS" "$resources" "$helpers" "$swift_cache"

swiftc -parse-as-library -module-cache-path "$swift_cache" \
  -target "$chip-apple-macosx14.0" "$source_dir/LinkWord.swift" "$source_dir/Chrome.swift" \
  "$source_dir/Progress.swift" "$source_dir/WeChatCapture.swift" "$source_dir/WeChatAutomation.swift" "$source_dir/AppUpdate.swift" \
  -o "$app/Contents/MacOS/LinkWord"
swiftc -parse-as-library -module-cache-path "$swift_cache" \
  -target "$chip-apple-macosx14.0" "$source_dir/UpdateInstaller.swift" -o "$helpers/UpdateInstaller"
codesign --force --sign - "$helpers/UpdateInstaller"
cp "$source_dir/Info.plist" "$app/Contents/"
cp "$source_dir/版式.docx" "$source_dir/keyword.js" "$resources/"

"$build_python" - "$source_dir/Assets/AppIcon.png" "$resources/AppIcon.icns" <<'PY'
from PIL import Image
from sys import argv

with Image.open(argv[1]) as artwork:
    artwork.resize((1024, 1024), Image.Resampling.LANCZOS).save(argv[2])
PY

PYINSTALLER_CONFIG_DIR="$stage/pyinstaller-cache" "$build_python" -m PyInstaller --noconfirm --clean --onedir --name evidence-office \
  --target-arch "$chip" --collect-data tzdata --distpath "$stage/dist" --workpath "$stage/work" \
  --specpath "$stage" "$source_dir/office.py"
ditto "$stage/dist/evidence-office" "$resources/Office"
"$build_python" "$source_dir/dependency_notices.py" "$resources/ThirdPartyNotices"
ditto "$source_dir/ThirdParty" "$resources/ThirdPartyNotices"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
