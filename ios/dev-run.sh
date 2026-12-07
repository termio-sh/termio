#!/bin/zsh
# Build TermioMobile, install it on the first connected iPhone, and launch it
# pointed at a device (a Mac or a Linux box running termiod).
#
# Usage: ./dev-run.sh [termio://device?…]
#
# With no argument the invite comes from `termio pair` on this Mac, the same
# link the Mac's Settings ▸ Mobile QR encodes. Set TERMIO_CLI=termio-dev to
# pair with the dev channel's server instead of the released one.
set -euo pipefail
cd "$(dirname "$0")"

# xctrace lists physical devices as "Name (OS) (UDID)"; the UDID works for
# both xcodebuild's `id=` destination and devicectl's `--device`.
DEVICE=$(xcrun xctrace list devices 2>/dev/null \
    | sed -n '/Simulators/q;p' \
    | grep -m1 'iPhone' \
    | sed -E 's/.*\(([0-9A-Fa-f-]+)\)[[:space:]]*$/\1/')
if [[ -z "${DEVICE}" ]]; then
    echo "No iPhone found. Plug it in (or pair over Wi-Fi) and trust this Mac." >&2
    echo "Devices xctrace can see:" >&2
    xcrun xctrace list devices >&2 || true
    exit 1
fi
echo "Device: ${DEVICE}"

# `termio pair` prints the token, then the invite when this Mac has an address
# a phone can reach. The invite carries the token, so it is never echoed.
INVITE="${1:-}"
if [[ -z "${INVITE}" ]]; then
    INVITE=$("${TERMIO_CLI:-termio}" pair | grep -m1 '^termio://device' || true)
fi
# On Wi-Fi alone the server knows no address of its own: the door is the Mac
# app's, on the channel's port, so name it the way Settings ▸ Mobile does.
if [[ -z "${INVITE}" ]]; then
    ADDRESS=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)
    PORT=8795
    # Inside a dev session plain `termio` already answers for the dev channel.
    if [[ "${TERMIO_CLI:-termio}" == *termio-dev || "${TERMIO_SESSION_CHANNEL:-}" == dev ]]; then
        PORT=8796
    fi
    if [[ -n "${ADDRESS}" ]]; then
        INVITE=$("${TERMIO_CLI:-termio}" pair --url "http://${ADDRESS}:${PORT}" \
            | grep -m1 '^termio://device' || true)
    fi
fi
if [[ "${INVITE}" != termio://device\?* ]]; then
    echo "No termio://device invite. Pass one as the first argument, or make this" >&2
    echo "Mac reachable (Settings ▸ Mobile, or \`termio server tailscale on\`) so" >&2
    echo "\`${TERMIO_CLI:-termio} pair\` can print one." >&2
    exit 1
fi

xcodebuild \
    -project TermioMobile.xcodeproj \
    -scheme TermioMobile \
    -configuration Debug \
    -destination "id=${DEVICE}" \
    -derivedDataPath build \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    build

APP="build/Build/Products/Debug-iphoneos/TermioMobile.app"
xcrun devicectl device install app --device "${DEVICE}" "${APP}"
xcrun devicectl device process launch --terminate-existing --device "${DEVICE}" \
    sh.termio.mobile -- -device-invite "${INVITE}"
