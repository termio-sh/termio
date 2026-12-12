#!/usr/bin/env bash
# Assemble termio.app — a real macOS application bundle with a Dock icon and the
# embedded Sparkle.framework that powers in-app auto-update.
#
# termio is a plain SwiftPM executable; `swift run` produces a bare binary with
# no bundle, so macOS shows a generic Dock icon. This script builds the release
# binary and wraps it in a `.app` bundle whose Info.plist + AppIcon-<hash>.icns give it
# a proper name and Dock icon, then embeds Sparkle (which SwiftPM links but does
# NOT bundle on its own) under Contents/Frameworks. It also builds the `termiod`
# session daemon (Rust + a Zig-built VT engine) into Contents/Helpers, so a
# shipped app carries the session host it starts. The release bundle is universal
# (arm64 + x86_64) so one DMG runs on Apple silicon and Intel Macs alike.
#
# Requires: full Xcode (xcstringstool), and — for the daemon — Rust and Zig. A
# release build fails without them; a dev build says so and ships without one.
#
# Usage:
#   ./scripts/build-app.sh            # ad-hoc-signed release build into ./termio.app
#   open ./termio.app                 # launch it
#
# Environment overrides (used by the release workflow; all optional):
#   TERMIO_CHANNEL   which identity to build; only two values exist. Unset (or
#                    "release") builds ./termio.app. "dev" builds a side-by-side
#                    termio-dev.app (bundle id ….dev, its own ~/.termio-dev state +
#                    companion port 8788, Sparkle's update feed removed) so it runs
#                    beside an installed release build. Any other value is rejected —
#                    see the channel check below for why.
#   TERMIO_VERSION   CFBundleShortVersionString to stamp (default: keep Info.plist's)
#   TERMIO_BUILD     CFBundleVersion to stamp; must increase across shipped builds
#                    because Sparkle compares it (default: keep Info.plist's)
#   SIGN_IDENTITY    codesign identity, e.g. "Developer ID Application: …" for a
#                    notarizable build (default: "-", ad-hoc, for local use)
#
# `AppIcon.png` is the shipped icon. `AppIcon-dev.png` is the inverted icon for
# local dev builds, so the two app bundles remain distinct in the Dock.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

configuration="release"
# The SPM product / CFBundleExecutable name is always "termio"; only the bundle
# wrapper and identity change per channel.
product_name="termio"
# TERMIO_CHANNEL=dev builds a side-by-side dev app (termio-dev.app, id ….dev, its
# own state dir + port, no Sparkle update feed) so it can run beside an installed release.
# Unset or "release" builds the shipped identity. Lower-cased the way AppChannel
# lower-cases it at runtime, so the two agree on what a channel name is.
channel="$(printf '%s' "${TERMIO_CHANNEL:-release}" | tr '[:upper:]' '[:lower:]')"
# Anything else must NOT fall through to the release branch below. Arbitrary
# channel names are a *runtime* feature — AppChannel.suffix turns any plain name
# into its own state dir, socket and companion port — but no bundle identity has
# ever been built for a third channel, so a typo (or session control's advice to
# take a channel of your own, read as build advice) used to hand back a bundle
# stamped sh.termio.app with a CLI stamped
# SUPPORT_DIR_NAME="termio": a build that silently drives the app you use daily,
# down to `sessions send` typing into a live session. Refuse instead.
if [[ "$channel" != "release" && "$channel" != "dev" ]]; then
    cat >&2 <<EOF
error: TERMIO_CHANNEL="${TERMIO_CHANNEL:-}" is not a channel this script can build.
       Supported values:
         unset (or "release")  ->  ./termio.app      (sh.termio.app,     CLI "termio")
         dev                   ->  ./termio-dev.app  (sh.termio.app.dev, CLI "termio-dev")
       A name of your own works when *running* termio (it picks a state directory,
       control socket and companion port), but there is no bundle to build for it —
       so this build would have taken the RELEASE identity and driven your daily app.
       Re-run with TERMIO_CHANNEL=dev, or leave TERMIO_CHANNEL unset for a release build.
EOF
    exit 1
fi
if [[ "$channel" == "dev" ]]; then
    app_name="termio-dev"
    source_icon="$repo_root/packaging/AppIcon-dev.png"
else
    app_name="termio"
    source_icon="$repo_root/packaging/AppIcon.png"
fi
app_dir="$repo_root/${app_name}.app"
contents_dir="$app_dir/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"
frameworks_dir="$contents_dir/Frameworks"
# The server runs out of a helper app of its own, the way Rex ships "Rex
# Server". macOS names a process by its bundle, so Privacy & Security lists the
# server as "Termio Server" under an identity of its own, never by its file name.
server_name="Termio Server"
[[ "$channel" == "dev" ]] && server_name="Termio Dev Server"
server_dir="$contents_dir/Helpers/$server_name.app"
server_macos_dir="$server_dir/Contents/MacOS"
# Signing identity resolution:
#   - Explicit SIGN_IDENTITY always wins (the release runbook sets it).
#   - Otherwise a dev build tries to auto-pick a real identity from the keychain,
#     because local notifications (UNUserNotificationCenter) are rejected outright
#     for an ad-hoc-signed app — dev builds can only banner when properly signed.
#   - If no identity is present (e.g. a contributor without a signing cert), fall
#     back to ad-hoc so the build STILL succeeds — you just don't get notifications.
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    sign_identity="$SIGN_IDENTITY"
elif [[ "$channel" == "dev" ]]; then
    # Prefer a Developer ID cert: it is self-sufficient for notification
    # authorization. An "Apple Development" cert needs a matching provisioning
    # profile or usernoted answers "Notifications are not allowed", so it is only
    # a last resort.
    ids="$(security find-identity -v -p codesigning 2>/dev/null)"
    sign_identity="$(printf '%s\n' "$ids" | grep -oE '"Developer ID Application:[^"]*"' | head -1 | tr -d '"')"
    [[ -z "$sign_identity" ]] && sign_identity="$(printf '%s\n' "$ids" | grep -oE '"Apple Development:[^"]*"' | head -1 | tr -d '"')"
    sign_identity="${sign_identity:--}"
    [[ "$sign_identity" == "-" ]] \
        && echo "==> No signing identity found — ad-hoc (notifications will not work in this dev build)"
else
    sign_identity="-"
fi

# Regenerate the compiled .lproj resources from the String Catalog so a shipped
# build can never carry strings that lag an edited Localizable.xcstrings.
echo "==> Compiling localized strings"
"$repo_root/scripts/compile-strings.sh"

# Build one slice per Mac architecture, then lipo them together, so the shipped app
# runs on Apple silicon and Intel from one bundle. SwiftPM's own multi-arch mode
# (`swift build --arch arm64 --arch x86_64`) is NOT usable here: it routes the build
# through the Xcode build system, whose eager-linking step links libghostty's static
# xcframework with `-lghostty` but no matching `-L`, so it fails with "library not
# found for -lghostty". One `--arch` at a time keeps the normal build system, which
# resolves the xcframework correctly.
#
# Each slice lands in its own `.build/<arch>-apple-macosx/<config>` directory. Only
# the executable differs between them — Sparkle.framework already ships universal
# from its xcframework, and the SwiftPM resource bundles are arch-independent — so
# everything else is copied out of the first slice's directory.
#
# A dev build only ever runs on the machine that produced it, so it builds the host
# slice alone and keeps the rebuild loop at one compile.
architectures=(arm64 x86_64)
[[ "$channel" == "dev" ]] && architectures=("$(uname -m)")
slice_binaries=()
for arch in "${architectures[@]}"; do
    echo "==> Building $app_name ($configuration, $arch)"
    swift build -c "$configuration" --arch "$arch"

    slice_bin_path="$(swift build -c "$configuration" --arch "$arch" --show-bin-path)"
    slice_binary="$slice_bin_path/$product_name"
    if [[ ! -x "$slice_binary" ]]; then
        echo "error: built $arch binary not found at $slice_binary" >&2
        exit 1
    fi
    slice_binaries+=("$slice_binary")
    [[ -n "${bin_path:-}" ]] || bin_path="$slice_bin_path"
done

sparkle_src="$bin_path/Sparkle.framework"
if [[ ! -d "$sparkle_src" ]]; then
    echo "error: Sparkle.framework not found at $sparkle_src — did the SPM build run?" >&2
    exit 1
fi

echo "==> Assembling bundle at $app_dir"
rm -rf "$app_dir"
mkdir -p "$macos_dir" "$resources_dir" "$frameworks_dir"
lipo -create "${slice_binaries[@]}" -output "$macos_dir/$product_name"
chmod +x "$macos_dir/$product_name"

# macOS picks the style of every system control from the SDK version stamped in
# the binary. Some local toolchains stamp the deployment target there instead
# (Xcode 27.1's `swift build` writes 14.0), and such a build draws the pre-26
# pop-ups, switches and toolbar while the CI-built release draws the current
# ones. Restamp with the SDK that built it, so a local build looks like the
# release. A binary already stamped at or above the SDK is left alone.
sdk_version="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
build_version="$(xcrun vtool -show-build "$macos_dir/$product_name" 2>/dev/null || true)"
stamped_sdk="$(awk '$1 == "sdk" { print $2; exit }' <<<"$build_version")"
stamped_minos="$(awk '$1 == "minos" { print $2; exit }' <<<"$build_version")"
if [[ -n "$sdk_version" && -n "$stamped_sdk" && -n "$stamped_minos" && "$stamped_sdk" != "$sdk_version" ]] \
    && [[ "$(printf '%s\n%s\n' "$stamped_sdk" "$sdk_version" | sort -V | head -1)" == "$stamped_sdk" ]]; then
    echo "==> Restamping SDK version $stamped_sdk -> $sdk_version"
    # vtool crashes on the lipo output while it carries the linker's ad-hoc
    # signature. The whole bundle is signed further down, so drop this one.
    codesign --remove-signature "$macos_dir/$product_name"
    xcrun vtool -set-build-version macos "$stamped_minos" "$sdk_version" -replace \
        -output "$macos_dir/$product_name.restamped" "$macos_dir/$product_name"
    mv "$macos_dir/$product_name.restamped" "$macos_dir/$product_name"
    chmod +x "$macos_dir/$product_name"
fi
cp "$repo_root/packaging/Info.plist" "$contents_dir/Info.plist"

# Fail loudly rather than shipping a DMG that Intel Macs refuse to open: a build
# that silently drops a slice is invisible until a user on the other arch tries it.
bundled_archs="$(lipo -archs "$macos_dir/$product_name")"
for required_arch in "${architectures[@]}"; do
    if [[ " $bundled_archs " != *" $required_arch "* ]]; then
        echo "error: bundled binary is missing the $required_arch slice — has [$bundled_archs]" >&2
        exit 1
    fi
done
echo "==> Bundled binary architectures: $bundled_archs"

# Ship every SwiftPM resource bundle into the app's Resources. NOTE: this alone is
# NOT enough for a dependency that reads its own `Bundle.module` — `swift build`
# bakes that accessor with only the .app ROOT + a hardcoded build-machine path, so
# it never looks in Contents/Resources and a CI-built release crashes (the v0.2.4
# Highlightr editor crash; Highlightr is vendored now for exactly this reason).
# termio's own lookups go through `Bundle.termioResources`, which resolves here.
echo "==> Bundling SwiftPM resource bundles"
shopt -s nullglob
for resource_bundle in "$bin_path"/*.bundle; do
    cp -R "$resource_bundle" "$resources_dir/"
done
shopt -u nullglob

# Ship the command-line tool inside the bundle. The app installs it onto the user's
# PATH by symlinking to this copy, so it version-updates with the app. A dev build
# ships it as `termio-dev`: the Rust client reads its channel off its own program
# name, so one binary drives the dev app without clobbering the release `termio`.
# Bundled after the daemon build below, from the same cargo slices — `cargo build`
# compiles every bin in the crate, so the client costs no second build. A dev
# build without the Rust toolchain falls back to the shell client, rebound by sed
# the way every build used to be.
cli_name="termio"
[[ "$channel" == "dev" ]] && cli_name="termio-dev"

bundle_shell_client() {
    echo "==> Bundling $cli_name command-line tool (shell fallback)"
    cp "$repo_root/scripts/termio" "$resources_dir/$cli_name"
    if [[ "$channel" == "dev" ]]; then
        /usr/bin/sed -i '' \
            -e 's/^SUPPORT_DIR_NAME="termio"/SUPPORT_DIR_NAME="termio-dev"/' \
            -e 's/^BUNDLE_ID="sh.termio.app"/BUNDLE_ID="sh.termio.app.dev"/' \
            "$resources_dir/$cli_name"
    fi
    if [[ -n "${TERMIO_VERSION:-}" ]]; then
        /usr/bin/sed -i '' -e "s/^VERSION=\"dev\"/VERSION=\"$TERMIO_VERSION\"/" \
            "$resources_dir/$cli_name"
    fi
    chmod +x "$resources_dir/$cli_name"
}

# The Rust `termio` is one binary: the CLI, and the session server under
# `termio server run`, which the app resolves out of its Termio Server helper
# (`Termiod.daemonBinaryPath`) and starts by absolute path. Built one slice per
# architecture and lipo'd exactly like the app binary — the release DMG is
# universal, and an arm64-only server inside it is one an Intel Mac cannot run.
#
# `daemon_name` survives for the Linux slices below: a box keeps a `termiod`
# file, the same bytes as `termio`, for the builds and units that only know
# that name.
daemon_name="termiod"

# The VT engine is built by Zig from our libghostty fork, and `libghostty-vt-sys`
# invokes `zig` by name and honours no env override — so it has to be found on
# PATH. Homebrew leaves it unlinked whenever a second `zig@N` formula holds the
# link, so check its prefix before concluding it is absent.
zig_bin=""
if command -v zig >/dev/null 2>&1; then
    zig_bin="$(dirname "$(command -v zig)")"
else
    brew_zig="$(brew --prefix zig 2>/dev/null || true)"
    [[ -n "$brew_zig" && -x "$brew_zig/bin/zig" ]] && zig_bin="$brew_zig/bin"
fi

daemon_toolchain_missing=""
command -v cargo >/dev/null 2>&1 || daemon_toolchain_missing="cargo"
[[ -n "$zig_bin" ]] || daemon_toolchain_missing="${daemon_toolchain_missing:+$daemon_toolchain_missing and }zig"

if [[ -n "$daemon_toolchain_missing" ]]; then
    # A release without a daemon is a release with no session backend, so it
    # fails. A dev build degrades instead — it still builds, launches, and can
    # open no session — so a contributor with no Rust/Zig toolchain can work on
    # the Swift side without the build hard-failing on them.
    if [[ "$channel" != "dev" ]]; then
        echo "error: cannot build termio — $daemon_toolchain_missing not found." >&2
        echo "       Rust: https://rustup.rs — Zig: brew install zig (termiod/README.md)." >&2
        exit 1
    fi
    echo "==> Skipping the Rust termio: $daemon_toolchain_missing not found — this dev build cannot start a server"
    bundle_shell_client
else
    # Xcode 26's libSystem.tbd advertises arm64e only and Zig cannot link against
    # it (the build dies in a wall of "undefined symbol: _malloc"); the Command
    # Line Tools SDK is the fix, same as .github/workflows/termiod.yml. Scoped to
    # the cargo build alone — the Swift build above needs full Xcode, whose
    # xcstringstool compiles the String Catalog.
    daemon_developer_dir="${DEVELOPER_DIR:-}"
    if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ]]; then
        daemon_developer_dir=/Library/Developer/CommandLineTools
    fi

    for arch in "${architectures[@]}"; do
        # Rust spells Apple silicon `aarch64`; lipo and uname spell it `arm64`.
        rust_target="$arch-apple-darwin"
        [[ "$arch" == "arm64" ]] && rust_target="aarch64-apple-darwin"
        echo "==> Building termio ($rust_target)"
        (
            cd "$repo_root/termiod"
            export PATH="$zig_bin:$PATH"
            [[ -n "$daemon_developer_dir" ]] && export DEVELOPER_DIR="$daemon_developer_dir"
            # The cross slice's std is not installed by default on a fresh
            # machine or a CI runner; a non-rustup cargo just skips this.
            rustup target add "$rust_target" >/dev/null 2>&1 || true
            cargo build --release --target "$rust_target"
        )
    done

    # The Rust termio, from the slices just built.
    # Its name is load-bearing twice: the support copy and PATH symlink keep
    # the exact per-channel paths installed hooks already reference, and
    # argv[0] is what binds the binary to this bundle id, support directory,
    # and daemon socket.
    echo "==> Bundling $cli_name command-line tool (Rust client)"
    cli_slices=()
    for arch in "${architectures[@]}"; do
        rust_target="$arch-apple-darwin"
        [[ "$arch" == "arm64" ]] && rust_target="aarch64-apple-darwin"
        cli_slices+=("$repo_root/termiod/target/$rust_target/release/termio")
    done
    lipo -create "${cli_slices[@]}" -output "$resources_dir/$cli_name"
    chmod +x "$resources_dir/$cli_name"
    # Two copies of one binary. The helper's runs the server, signed as its
    # bundle's main executable. That signature binds the helper's Info.plist,
    # so a copy taken out of the bundle fails verification: the support copy
    # and a deploy to another Mac take the Resources one, signed on its own.
    mkdir -p "$server_macos_dir"
    cp "$resources_dir/$cli_name" "$server_macos_dir/$cli_name"
    cli_archs="$(lipo -archs "$resources_dir/$cli_name")"
    for required_arch in "${architectures[@]}"; do
        if [[ " $cli_archs " != *" $required_arch "* ]]; then
            echo "error: bundled $cli_name is missing the $required_arch slice — has [$cli_archs]" >&2
            exit 1
        fi
    done
    echo "==> Bundled $cli_name architectures: $cli_archs"

    # The daemons that ship *to* a Linux box. `termio --host … server deploy` used to
    # cross-compile one on demand, which needs cargo, the musl target, and this
    # crate's source at the path baked into the binary — so remote sessions
    # worked for contributors and for nobody who installed the DMG. Shipping
    # both slices makes the first connection to a new VPS a copy: scp into
    # ~/.local/bin, chmod, done. No root, no package manager, no toolchain.
    #
    # Statically linked musl, cross-linked by the bundled rust-lld (see
    # termiod/.cargo/config.toml) — the same build .github/workflows/termiod.yml
    # already proves on every termiod change, so this adds no new toolchain.
    #
    # Dev builds skip it unless asked: each target rebuilds the Zig VT engine
    # from scratch, which is minutes and gigabytes per slice, and a contributor
    # deploying from a checkout still has `cross_compile` to fall back on.
    if [[ "$channel" == "dev" && "${TERMIO_REMOTE_SLICES:-}" != "1" ]]; then
        echo "==> Skipping the Linux $daemon_name slices (dev build; TERMIO_REMOTE_SLICES=1 to build them)"
    else
        for linux_target in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
            echo "==> Building $daemon_name ($linux_target)"
            (
                cd "$repo_root/termiod"
                export PATH="$zig_bin:$PATH"
                [[ -n "$daemon_developer_dir" ]] && export DEVELOPER_DIR="$daemon_developer_dir"
                rustup target add "$linux_target" >/dev/null 2>&1 || true
                cargo build --release --target "$linux_target"
            )
            # One binary, shipped under both names: the deploy loop still puts
            # a `termiod` and a `termio` on a box, and a box's older units and
            # apps start the server as `termiod serve`.
            built="$repo_root/termiod/target/$linux_target/release/termio"
            # A binary that links is not a binary that runs on the VPS. Asserted
            # here as well as in CI, because this is the copy users receive.
            if ! file "$built" | grep -q "ELF 64-bit"; then
                echo "error: $built is not a Linux ELF binary — $(file "$built")" >&2
                exit 1
            fi
            for shipped_name in "$daemon_name" termio; do
                cp "$built" "$resources_dir/$shipped_name-$linux_target"
                chmod +x "$resources_dir/$shipped_name-$linux_target"
            done
        done
        echo "==> Bundled the Linux termio slices (also as $daemon_name): x86_64 + aarch64"
    fi
fi

# Built-in Tailscale (termiod/tailnet): a Go helper on Tailscale's tsnet that
# termiod runs beside itself, so it is built for every platform termiod ships
# to. Pure Go with cgo off, so a cross build needs nothing but the Go toolchain.
# A release needs it; a dev build without Go ships without built-in Tailscale,
# and `termio server tailscale on` says so.
tailnet_name="termio-tailnet"
if ! command -v go >/dev/null 2>&1; then
    if [[ "$channel" != "dev" ]]; then
        echo "error: cannot build $tailnet_name — go not found (https://go.dev/dl)." >&2
        exit 1
    fi
    echo "==> Skipping $tailnet_name: go not found — this dev build has no built-in Tailscale"
else
    tailnet_build() {
        (
            cd "$repo_root/termiod/tailnet"
            CGO_ENABLED=0 GOOS="$1" GOARCH="$2" go build -trimpath -ldflags='-s -w' -o "$3" .
        )
    }
    tailnet_slices=()
    for arch in "${architectures[@]}"; do
        case "$arch" in
            arm64) go_arch=arm64 ;;
            x86_64) go_arch=amd64 ;;
            *) echo "error: no Go architecture for $arch" >&2; exit 1 ;;
        esac
        echo "==> Building $tailnet_name (darwin/$go_arch)"
        slice="$(mktemp -d)/$tailnet_name-$arch"
        tailnet_build darwin "$go_arch" "$slice"
        tailnet_slices+=("$slice")
    done
    # Beside the server, which runs it, so it belongs to Termio Server too. A
    # server from an earlier version still looks beside itself in Resources.
    mkdir -p "$server_macos_dir"
    lipo -create "${tailnet_slices[@]}" -output "$server_macos_dir/$tailnet_name"
    chmod +x "$server_macos_dir/$tailnet_name"
    ln -s "../Helpers/$server_name.app/Contents/MacOS/$tailnet_name" "$resources_dir/$tailnet_name"
    if [[ "$channel" == "dev" && "${TERMIO_REMOTE_SLICES:-}" != "1" ]]; then
        echo "==> Skipping the Linux $tailnet_name slices (dev build; TERMIO_REMOTE_SLICES=1 to build them)"
    else
        for linux_target in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
            case "$linux_target" in
                x86_64-*) go_arch=amd64 ;;
                aarch64-*) go_arch=arm64 ;;
            esac
            echo "==> Building $tailnet_name ($linux_target)"
            tailnet_build linux "$go_arch" "$resources_dir/$tailnet_name-$linux_target"
            if ! file "$resources_dir/$tailnet_name-$linux_target" | grep -q "ELF 64-bit"; then
                echo "error: $tailnet_name-$linux_target is not a Linux ELF binary" >&2
                exit 1
            fi
        done
    fi
fi

# The Simulator pane's helper (simulator-helper/), which links idb's simulator
# libraries and so builds arm64-only, for macOS 15+, with XcodeGen. Like the
# daemon, a release needs it and a dev build without the prerequisites ships
# without the pane; the app hides the pane wherever the helper is absent.
simulator_status=0
simulator-helper/build.sh "$resources_dir" || simulator_status=$?
if [[ "$simulator_status" -eq 3 && "$channel" != "dev" ]]; then
    echo "error: a release must ship the simulator helper (see the reason above)." >&2
    exit 1
elif [[ "$simulator_status" -ne 0 && "$simulator_status" -ne 3 ]]; then
    exit "$simulator_status"
fi

# Stamp version / build number when the release workflow supplies them. The
# binary's rpath already resolves @rpath/Sparkle.framework via @executable_path
# below, so embedding is purely a copy + one rpath entry.
plist="$contents_dir/Info.plist"
if [[ -n "${TERMIO_VERSION:-}" ]]; then
    echo "==> Stamping CFBundleShortVersionString=$TERMIO_VERSION"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TERMIO_VERSION" "$plist"
fi
if [[ -n "${TERMIO_BUILD:-}" ]]; then
    echo "==> Stamping CFBundleVersion=$TERMIO_BUILD"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TERMIO_BUILD" "$plist"
fi

# Dev channel: suffix the bundle id (so LaunchServices, UserDefaults, and
# AppChannel's paths/port all diverge from the release build), rename it, and delete
# Sparkle's update feed so the dev app can never auto-update itself onto the release
# channel. The framework itself still ships: the binary links it on both channels, so
# a bundle without it fails to launch. What changes is that there is no feed to check.
if [[ "$channel" == "dev" ]]; then
    base_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
    echo "==> Dev channel: bundle id ${base_id}.dev, Sparkle update feed removed"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${base_id}.dev" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName termio dev" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName termio dev" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 termio-dev" "$plist"
    /usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Set :SUEnableAutomaticChecks false" "$plist" 2>/dev/null || true
fi

# A helper with no server in it is a dev build without Rust, whose tailnet
# helper has nothing to run it.
if [[ -d "$server_dir" && ! -x "$server_macos_dir/$cli_name" ]]; then
    rm -rf "$contents_dir/Helpers" "$resources_dir/$tailnet_name"
fi
if [[ -d "$server_dir" ]]; then
    echo "==> Writing the $server_name helper's Info.plist"
    outer_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist"; }
    cat > "$server_dir/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>$server_name</string>
	<key>CFBundleExecutable</key>
	<string>$cli_name</string>
	<key>CFBundleIdentifier</key>
	<string>$(outer_value CFBundleIdentifier).server</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$server_name</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$(outer_value CFBundleShortVersionString)</string>
	<key>CFBundleVersion</key>
	<string>$(outer_value CFBundleVersion)</string>
	<key>LSMinimumSystemVersion</key>
	<string>$(outer_value LSMinimumSystemVersion)</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>$(outer_value NSMicrophoneUsageDescription)</string>
</dict>
</plist>
EOF
    plutil -lint -s "$server_dir/Contents/Info.plist"
fi

echo "==> Embedding Sparkle.framework"
cp -R "$sparkle_src" "$frameworks_dir/"
# SwiftPM links @rpath/Sparkle.framework with only an @loader_path rpath, which
# would look beside the binary. Point @rpath at Contents/Frameworks so the
# embedded copy is found at runtime. (Harmless if the entry already exists.)
install_name_tool -add_rpath "@executable_path/../Frameworks" "$macos_dir/$product_name" 2>/dev/null || true

if [[ -f "$source_icon" ]]; then
    echo "==> Generating the app icon from ${source_icon#$repo_root/}"
    iconset_dir="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$iconset_dir"
    # macOS expects these exact names/sizes inside the .iconset directory.
    for spec in "16:16x16" "32:16x16@2x" "32:32x32" "64:32x32@2x" \
                "128:128x128" "256:128x128@2x" "256:256x256" "512:256x256@2x" \
                "512:512x512" "1024:512x512@2x"; do
        px="${spec%%:*}"
        label="${spec##*:}"
        sips -z "$px" "$px" "$source_icon" --out "$iconset_dir/icon_${label}.png" >/dev/null
    done
    # The icon file is named after its content. The Dock caches an app's icon
    # under the bundle and the icon's file name, and keeps serving the old
    # picture after an in-place Sparkle update that reuses the name, until the
    # user clears its cache by hand. A new name per icon makes that cache miss.
    icon_hash="$(shasum -a 256 "$source_icon" | cut -c1-8)"
    icon_name="AppIcon-$icon_hash"
    iconutil -c icns "$iconset_dir" -o "$resources_dir/$icon_name.icns"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile $icon_name" "$contents_dir/Info.plist"
    if [[ -d "$server_dir" ]]; then
        mkdir -p "$server_dir/Contents/Resources"
        cp "$resources_dir/$icon_name.icns" "$server_dir/Contents/Resources/"
        /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string $icon_name" "$server_dir/Contents/Info.plist"
    fi
    rm -rf "$(dirname "$iconset_dir")"
else
    echo "==> No icon found at ${source_icon#$repo_root/} — building without a Dock icon."
fi

# Sign inside-out. A Developer ID identity (with the hardened runtime) makes the
# bundle notarizable; the default "-" ad-hoc identity is enough for local runs.
# Either way Sparkle's nested helpers must be sealed before the framework, and
# the framework before the outer app, or codesign rejects the bundle.
sign_args=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
    sign_args+=(--options runtime)
    # A secure timestamp needs the network and only matters for notarized
    # distribution; skip it for local dev builds so a rebuild works offline/fast.
    [[ "$channel" == "dev" ]] || sign_args+=(--timestamp)
fi

echo "==> Signing with identity: $sign_identity"
sparkle="$frameworks_dir/Sparkle.framework"
sparkle_version="$(readlink "$sparkle/Versions/Current" || echo B)"
sparkle_v="$sparkle/Versions/$sparkle_version"
for component in \
    "$sparkle_v/XPCServices/Installer.xpc" \
    "$sparkle_v/XPCServices/Downloader.xpc" \
    "$sparkle_v/Autoupdate" \
    "$sparkle_v/Updater.app"; do
    [[ -e "$component" ]] && codesign "${sign_args[@]}" "$component"
done
codesign "${sign_args[@]}" "$sparkle"
# The simulator helper and its in-simulator guest are nested Mach-Os too, and
# notarization wants the hardened runtime on both. idb says to ship the guest as
# built, but re-signed with the runtime it dies on launch inside the simulator
# (SIGABRT before it binds its socket) unless it may take the DYLD_* variables
# the simulator's launchd hands it — hence its own entitlement.
[[ -e "$resources_dir/termio-sim" ]] && codesign "${sign_args[@]}" "$resources_dir/termio-sim"
simulator_guest="$resources_dir/Simulator/SimulatorFrameworkBridge-iOS"
[[ -e "$simulator_guest" ]] && codesign "${sign_args[@]}" \
    --entitlements "$repo_root/simulator-helper/bridge.entitlements" "$simulator_guest"
# The server helper: the tailnet helper inside it first, then the bundle, which
# signs the server as its main executable. The Resources copy is signed on its
# own; a shell-script fallback is covered by the outer seal like any other
# resource file.
# Under the hardened runtime, macOS denies the microphone without a prompt to a
# process that lacks the audio-input entitlement. Shells and agents run under
# the server, and the app is the process macOS holds responsible for them, so
# both carry it (#934).
entitlements="$repo_root/packaging/termio.entitlements"
if [[ -e "$resources_dir/$cli_name" ]] && file "$resources_dir/$cli_name" | grep -q "Mach-O"; then
    codesign "${sign_args[@]}" --entitlements "$entitlements" "$resources_dir/$cli_name"
fi
if [[ -d "$server_dir" ]]; then
    [[ -e "$server_macos_dir/termio-tailnet" ]] && codesign "${sign_args[@]}" "$server_macos_dir/termio-tailnet"
    codesign "${sign_args[@]}" --entitlements "$entitlements" "$server_dir"
fi
# Seal the outer app last so CodeResources covers the embedded framework. NOT
# --deep: the framework's components are already individually signed above.
codesign "${sign_args[@]}" --entitlements "$entitlements" "$app_dir"
# Not --deep here either: Apple deprecated it for verification, and it does not
# check nested code the way the name suggests. --strict is what does.
codesign --verify --strict --verbose=2 "$app_dir"

echo "==> Done: $app_dir"
echo "    Launch with:  open \"$app_dir\""
