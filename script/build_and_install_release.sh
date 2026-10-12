#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Niratan"
EXPECTED_BUNDLE_ID="moe.shishamo.hoshi"
PROJECT_NAME="Niratan.xcodeproj"
SCHEME_NAME="Niratan"
CONFIGURATION="Release"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA_PATH="${HOSHI_RELEASE_DERIVED_DATA_PATH:-$ROOT_DIR/release/DerivedData}"
SOURCE_PACKAGES_PATH="${HOSHI_SOURCE_PACKAGES_PATH:-$ROOT_DIR/.build/xcode-source-packages}"
SIGNING_IDENTITY="${HOSHI_RELEASE_SIGNING_IDENTITY:--}"
APPLICATIONS_APP="/Applications/$APP_NAME.app"
APP_BUNDLE="$DERIVED_DATA_PATH/Build/Products/$CONFIGURATION/$APP_NAME.app"
APP_EXECUTABLE="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
INSTALL_STAGE=""

cleanup() {
  if [[ -n "$INSTALL_STAGE" && -d "$INSTALL_STAGE" ]]; then
    rm -rf "$INSTALL_STAGE"
  fi
}
trap cleanup EXIT

cd "$ROOT_DIR"

video_dependencies_ready() {
  local svt_architectures
  [[ -f "$ROOT_DIR/Vendor/libmpv/lib/libmpv.2.dylib" ]] || return 1
  [[ -f "$ROOT_DIR/Vendor/libmpv/lib/libSvtAv1Enc.4.dylib" ]] || return 1
  [[ -f "$ROOT_DIR/Vendor/libmpv/include/mpv/svt-av1/EbSvtAv1.h" ]] || return 1
  [[ -f "$ROOT_DIR/Vendor/libmpv/include/mpv/svt-av1/EbSvtAv1Enc.h" ]] || return 1
  svt_architectures="$(lipo -archs "$ROOT_DIR/Vendor/libmpv/lib/libSvtAv1Enc.4.dylib" 2>/dev/null || true)"
  [[ "$svt_architectures" == *arm64* && "$svt_architectures" == *x86_64* ]]
}

build_app() {
  if ! video_dependencies_ready; then
    bash script/bootstrap_video_dependencies.sh
  fi

  xcodebuild \
    -quiet \
    -project "$PROJECT_NAME" \
    -scheme "$SCHEME_NAME" \
    -configuration "$CONFIGURATION" \
    -sdk macosx \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_PATH" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    build
}

verify_bundle() {
  [[ -d "$APP_BUNDLE" ]] || {
    echo "Release app bundle not found: $APP_BUNDLE" >&2
    exit 1
  }
  [[ -x "$APP_EXECUTABLE" ]] || {
    echo "Release app executable not found: $APP_EXECUTABLE" >&2
    exit 1
  }

  local bundle_identifier
  bundle_identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist")"
  [[ "$bundle_identifier" == "$EXPECTED_BUNDLE_ID" ]] || {
    echo "Bundle identifier mismatch: expected $EXPECTED_BUNDLE_ID, got $bundle_identifier." >&2
    exit 1
  }

  local frameworks="$APP_BUNDLE/Contents/Frameworks"
  [[ -f "$frameworks/libmpv.2.dylib" ]] || {
    echo "Release app is missing libmpv." >&2
    exit 1
  }
  [[ -f "$frameworks/libSvtAv1Enc.4.dylib" ]] || {
    echo "Release app is missing the SVT-AV1 encoder." >&2
    exit 1
  }
  [[ -d "$APP_BUNDLE/Contents/Resources/YouTubeKit_YouTubeKit.bundle" ]] || {
    echo "Release app is missing YouTubeKit resources." >&2
    exit 1
  }

  local library architectures dependency
  while IFS= read -r library; do
    architectures="$(lipo -archs "$library")"
    [[ "$architectures" == *arm64* && "$architectures" == *x86_64* ]] || {
      echo "Bundled video dependency is not universal: $library ($architectures)" >&2
      exit 1
    }
    if otool -L "$library" | grep -E -q '/opt/homebrew|/usr/local'; then
      echo "Bundled video dependency contains a package-manager path: $library" >&2
      exit 1
    fi
    while IFS= read -r dependency; do
      case "$dependency" in
        @rpath/*|@loader_path/*|/usr/lib/*|/System/Library/*) ;;
        *)
          echo "Bundled video dependency contains a non-portable load path: $library -> $dependency" >&2
          exit 1
          ;;
      esac
    done < <(otool -L -arch arm64 "$library" | tail -n +2 | awk '{print $1}')
  done < <(find "$frameworks" -maxdepth 1 -name '*.dylib' -type f | sort)
}

sign_bundle() {
  local item
  while IFS= read -r item; do
    chmod u+w "$item" 2>/dev/null || true
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none "$item" >/dev/null
  done < <(
    find \
      "$APP_BUNDLE/Contents/MacOS" \
      "$APP_BUNDLE/Contents/Frameworks" \
      -type f -name '*.dylib' \
      2>/dev/null \
      | sort -u
  )
  while IFS= read -r item; do
    chmod u+w "$item" 2>/dev/null || true
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none "$item" >/dev/null
  done < <(
    find \
      "$APP_BUNDLE/Contents/MacOS" \
      "$APP_BUNDLE/Contents/Frameworks" \
      -type f ! -name '*.dylib' -perm -111 \
      2>/dev/null \
      | sort -u
  )
  codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none "$APP_BUNDLE" >/dev/null
  codesign --verify --deep --strict "$APP_BUNDLE"
}

running_installed_app() {
  local installed_executable="$APPLICATIONS_APP/Contents/MacOS/$APP_NAME"
  ps -Ao pid=,command= 2>/dev/null \
    | awk -v target="$installed_executable" '$2 == target { print $1; exit }'
}

install_bundle() {
  local backup_root=""
  local old_app_moved=0

  if [[ -n "$(running_installed_app)" ]]; then
    echo "Quit the running /Applications/$APP_NAME.app before installing." >&2
    exit 1
  fi
  if [[ -L "$APPLICATIONS_APP" ]]; then
    echo "Refusing to replace symlink: $APPLICATIONS_APP" >&2
    exit 1
  fi

  mkdir -p "$ROOT_DIR/.build"
  INSTALL_STAGE="$(mktemp -d "$ROOT_DIR/.build/niratan-install.XXXXXX")"
  ditto "$APP_BUNDLE" "$INSTALL_STAGE/$APP_NAME.app"

  if [[ -e "$APPLICATIONS_APP" ]]; then
    backup_root="$(mktemp -d "${TMPDIR:-/tmp}/Niratan.app.previous.XXXXXX")"
    mv "$APPLICATIONS_APP" "$backup_root/$APP_NAME.app"
    old_app_moved=1
  fi

  if ! mv "$INSTALL_STAGE/$APP_NAME.app" "$APPLICATIONS_APP"; then
    if [[ "$old_app_moved" -eq 1 ]]; then
      mv "$backup_root/$APP_NAME.app" "$APPLICATIONS_APP"
    fi
    echo "Failed to install $APPLICATIONS_APP" >&2
    exit 1
  fi

  codesign --verify --deep --strict "$APPLICATIONS_APP"
  echo "Installed: $APPLICATIONS_APP"
  if [[ "$old_app_moved" -eq 1 ]]; then
    echo "Backup: $backup_root/$APP_NAME.app"
  fi
}

echo "Building $SCHEME_NAME ($CONFIGURATION)..."
build_app
verify_bundle
sign_bundle
install_bundle

INFO_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APPLICATIONS_APP/Contents/Info.plist")"
echo "Release version: $INFO_VERSION"
echo "Build artifact: $APP_BUNDLE"
