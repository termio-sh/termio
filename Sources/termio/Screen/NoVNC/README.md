# Vendored noVNC

The Screen tab draws a VNC screen with [noVNC](https://github.com/novnc/noVNC)
`1.7.0` (`@novnc/novnc` on npm), inside a `WKWebView` (`../ScreenTabView.swift`).
The RFB client is bundled once into `../../Resources/assets/novnc.min.js`, which
ships inside `termio_termio.bundle` and is read through `Bundle.termioResources`.
The page's side of the bridge is `../../Resources/assets/screen.js`.

The bundle is an ES module, not an IIFE: noVNC 1.7 probes for H.264 decoding
with a top-level `await`. The page inlines it in a `<script type="module">`, and
the entry sets `window.RFB`. Its one runtime dependency, pako (noVNC's
`vendor/pako`), is inlined. Nothing is fetched at runtime.

## Rebuild

```sh
mkdir /tmp/novnc && cd /tmp/novnc
npm pack @novnc/novnc@1.7.0 && tar xzf novnc-novnc-1.7.0.tgz
echo "import RFB from './package/core/rfb.js'; window.RFB = RFB;" > entry.js
npx esbuild@0.24.0 entry.js --bundle --format=esm --minify --target=safari17 \
  --legal-comments=none --outfile=novnc.min.js
```

That output has sha256
`959836604bf8a362c1255b2466510be72379fb152eeb4c574b4e96eaa53b51da`. The bundle
in the repo is that output, unchanged.

## Licenses

- noVNC core: MPL-2.0, `LICENSE.txt` in this folder. The files are unmodified,
  so MPL's source obligation is met by the upstream release named above.
- pako: MIT and zlib, `PAKO-LICENSE` in this folder.
