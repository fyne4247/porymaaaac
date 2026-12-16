#!/bin/bash
# Finder runs this file in Terminal. Use only features in macOS's Bash 3.2.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/Applications/CMake.app/Contents/bin:${PATH:-}"
export GIT_TERMINAL_PROMPT=0

fail() {
    printf '\n%s\n' "$*" >&2
    exit 1
}

work=
stage=
backup=
finish() {
    local status=$?
    trap - EXIT INT TERM HUP
    set +e
    # The previous bundle is outside the plug-in scan path. Never discard it.
    if [[ -n "$backup" && -d "$backup" && ! -e "$installed" ]]; then
        if mv "$backup" "$installed"; then
            echo "Restored the previous Audio Unit."
        else
            echo "Previous Audio Unit saved at $backup" >&2
        fi
    fi
    [[ -z "$stage" ]] || rm -rf -- "$stage"
    [[ -z "$work" ]] || rm -rf -- "$work"
    if (( status != 0 )); then
        echo "Poryaaaa setup stopped. See the message above." >&2
    fi
    if [[ -t 0 && -t 1 && $status -lt 128 ]]; then
        read -r -p "Press Return to close this installer. " _
    fi
    exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

echo "Poryaaaa for Logic Pro | Build and install for this Mac account"
[[ $(uname -s) == Darwin ]] || fail "This installer requires macOS."
[[ $EUID != 0 ]] || fail "Run as your regular Mac account, without sudo."
[[ ${HOME:-} == /* && $HOME != / ]] || fail "Could not locate your home folder."
cd -P -- "$(dirname -- "$0")"
[[ -f plugin/au/AudioUnit.cmake && -f CMakeLists.txt ]] ||
    fail "Keep this file in the complete Poryaaaa folder. Unzip the download first."

components="$HOME/Library/Audio/Plug-Ins/Components"
installed="$components/poryaaaa.component"
backups="$HOME/Library/Application Support/Poryaaaa/Backups"
check_destination() {
    local old_id
    if [[ -L "$installed" || ( -e "$installed" && ! -d "$installed" ) ]]; then
        fail "A file or link already exists at $installed. It was left alone."
    fi
    if [[ -d "$installed" ]]; then
        old_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$installed/Contents/Info.plist" 2>/dev/null || true)
        [[ "$old_id" == com.github.fyne4247.porymaaaac.au ]] ||
            fail "An unrecognized bundle is already at $installed. It was left alone."
    fi
}
check_destination

echo "1/4  Checking the Mac build tools..."
if ! xcrun --sdk macosx --find clang++ >/dev/null 2>&1 ||
   ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    fail "Run xcode-select --install in Terminal. Finish installing Apple's Command Line Tools, then try again."
fi
command -v cmake >/dev/null ||
    fail "Install CMake 3.27 or newer from https://cmake.org/download/ in Applications, then try again."
version=$(cmake --version | awk 'NR == 1 {print $3}')
if ! [[ "$version" =~ ^([0-9]+)\.([0-9]+) ]] ||
   (( BASH_REMATCH[1] < 3 || (BASH_REMATCH[1] == 3 && BASH_REMATCH[2] < 27) )); then
    fail "Found CMake $version. Please update to CMake 3.27 or newer."
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/poryaaaa-au.XXXXXXXX")
source_dir=$PWD
echo "2/4  Preparing the build dependencies..."
if [[ -e .git ]]; then
    git submodule update --init --recursive --depth 1 -- clap-sdk clap-wrapper imgui ||
        fail "Could not prepare the Git libraries. Check the messages above and your internet connection."
else
    # GitHub ZIPs omit submodules. Fetch the same commits into a temporary
    # tree without adding files to the user's extracted copy.
    source_dir="$work/source"
    mkdir "$source_dir"
    for item in CMakeLists.txt LICENSE THIRD_PARTY_LICENSES.md licenses cmd plugin test third_party; do
        ln -s "$PWD/$item" "$source_dir/$item"
    done
    fetch_dependency() {
        local path="$source_dir/$1"
        echo "Fetching $1..."
        git init -q "$path"
        git -C "$path" fetch --quiet --no-tags --depth 1 "https://github.com/$2.git" "$3" ||
            fail "Could not download $1. Check your internet connection and try again."
        git -C "$path" checkout --quiet --detach "$3"
    }
    # Keep aligned with git ls-tree HEAD clap-sdk clap-wrapper imgui.
    fetch_dependency clap-sdk     free-audio/clap         29ffcc273be7c7c651f6c9953b99e69700e2387a
    fetch_dependency clap-wrapper free-audio/clap-wrapper 62bf4f193d8dac354a946c1e0cffda9174317042
    fetch_dependency imgui        ocornut/imgui           6ded5230d043aa32c755e65c910c2af5002fb9f9
fi

echo "3/4  Downloading Apple's AudioUnitSDK and preparing the build..."
if ! cmake -S "$source_dir" -B "$work/build" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release -DPORYAAAA_BUILD_AU=ON -DPORYAAAA_BUILD_STANDALONE=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
    >"$work/configure.log" 2>&1; then
    cat "$work/configure.log" >&2
    fail "CMake could not prepare the build. Check the tools and internet connection."
fi
echo "Building and testing for Apple silicon and Intel. This may take a few minutes."
# Keep compiler warnings out of the setup instructions on a successful build.
if ! cmake --build "$work/build" --target check-au --parallel 4 >"$work/build.log" 2>&1; then
    cat "$work/build.log" >&2
    fail "Build or Audio Unit tests failed. The installed plug-in has not been changed."
fi
echo "Build, signature, MIDI, audio and project recall checks passed."

echo "4/4  Installing and validating the Audio Unit..."
mkdir -p "$components"
stage=$(mktemp -d "$components/.poryaaaa.XXXXXXXX")
ditto "$work/build/poryaaaa.component" "$stage/new"
codesign --verify --strict --all-architectures "$stage/new"
for arch in arm64 x86_64; do
    lipo "$stage/new/Contents/MacOS/poryaaaa" -verify_arch "$arch" ||
        fail "The component is missing the $arch build."
done

check_destination
if [[ -d "$installed" ]] && diff -qr "$stage/new" "$installed" >/dev/null; then
    echo "This version is already installed."
else
    if [[ -d "$installed" ]]; then
        mkdir -p "$backups"
        backup=$(mktemp -d "$backups/$(date +%Y%m%d-%H%M%S).XXXXXXXX")/poryaaaa.component
        mv "$installed" "$backup"
        echo "Previous version saved at $backup"
    fi
    mv "$stage/new" "$installed"
fi
echo "Installed at $installed"

# Allow time for macOS to notice a new component without restarting any apps.
if ! auval -v aumu Pory Fyne -strict >"$work/auval.log" 2>&1; then
    echo "Waiting for macOS to register the plug-in, then trying once more..."
    sleep 3
    if ! auval -v aumu Pory Fyne -strict >"$work/auval.log" 2>&1; then
        cat "$work/auval.log" >&2
        if [[ -n "$backup" ]]; then
            # Move our failed replacement aside so finish restores the original.
            mv "$installed" "$stage/failed"
            fail "Apple validation failed. Rolling back the update."
        fi
        fail "The component is installed, but Apple validation did not pass. See the README troubleshooting steps."
    fi
fi
echo "Apple Audio Unit validation passed."
echo "Poryaaaa is ready. Open Logic Pro and create a Software Instrument track."
echo "In the Instrument slot, choose AU Instruments > Fyne > Poryaaaa > Stereo."
