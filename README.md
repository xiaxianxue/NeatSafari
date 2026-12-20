# NeatSafari

**An open-source, local-first download manager for Safari on macOS.**

NeatSafari is a clean-room Safari rebuild inspired by the workflow of NeatDownloadManager:
links clicked in Safari can be handed to a native downloader instead of Safari's own
download list. It is not a repackaging of NeatDownloadManager, is not affiliated with
its author, and does not read NeatDownloadManager's database or settings.

> **Status: v0.1.0 developer preview.** The source compiles and its unit tests pass.
> A team-signed Safari end-to-end run is still the manual acceptance test; see
> [Validation status](#validation-status).

## Languages

The macOS app and Safari extension UI are localised in:

- English (en)
- 繁體中文 (zh-Hant)
- 简体中文 (zh-Hans)
- 日本語 (ja)

The app strings live in App/Resources/*.lproj/Localizable.strings; extension strings
live in extension/_locales/{en,ja,zh_CN,zh_TW}/messages.json. Run
python3 scripts/check_localizations.py to catch missing keys, broken printf
placeholders, and localisation keys referenced by Swift, JavaScript, or the manifest
but missing in one of the four languages. Internal daemon console messages and some
low-level OS errors are English only.

## What it does

- **Click interception** - a Safari content script sees ordinary left-clicks on
  download-looking links (ZIP, DMG, PKG, media, PDF, and several other extensions)
  or links with a download attribute. It cancels Safari's navigation and asks the
  native app to download the URL with the current cookies, referrer, and user agent.
- **Right-click menu** - "Download link with NeatSafari" and "Download page with
  NeatSafari" are added to the page context menu.
- **Toolbar popup** - see whether the native app is running and Enhanced mode is on,
  enqueue the current page URL, or paste a URL.
- **Optional Enhanced HTTPS mode** - after explicit admin approval, NeatSafari asks
  Safari to revisit a just-clicked link through a short-lived, exact-host HTTPS
  lease. The response headers decide whether it is a download (for example a
  download served with Content-Disposition: attachment and an arbitrary URL). If it
  is, Safari's download is cancelled and the native downloader fetches it. All
  other HTTPS traffic stays a blind CONNECT tunnel.
- **No Pipe, Surge, Network Extension, or Apple App Store involvement.** Everything
  in this repository is self-contained: a SwiftUI app, a Safari Web Extension
  appex, and a local loopback HTTP CONNECT proxy in Swift.
- **Four-language UI**, an in-app log and lease view, a Downloads window, and manual
  start/stop of Enhanced mode.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the request flow and threat
model, and [docs/RELEASE.md](docs/RELEASE.md) for signing and release details.

## Requirements

- macOS 14 or later with Safari.
- Xcode 27.3 / Swift 6.4.4 (the version tested here; newer Xcode versions may also work).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): brew install xcodegen.
- An Apple Developer team for a *functional* Safari install. Safari Web Extensions
  must be signed, and this extension and the main app share data through an App
  Group whose identifier starts with the team ID. An unsigned build is useful as a
  compile check only; the sandboxed extension cannot read the app's fallback data
  directory.

## Build and install (signed development build)

1. Generate the Xcode project from project.yml:

   ~~~sh
   xcodegen generate
   open NeatSafari.xcodeproj
   ~~~

2. In Xcode, select the **NeatSafari** target and then **Signing & Capabilities**.
   Set **Team** to your developer team. Repeat for the **NeatSafari Extension**
   target. The project derives both bundle IDs under com.neatsafari and the App
   Group from $(DEVELOPMENT_TEAM).com.neatsafari.shared. If that identifier is
   already claimed, change the bundle IDs in project.yml (for example to
   com.yourname.neatsafari) and regenerate; keep your own team and App Group.
   Automatic signing may need the App Groups capability enabled for both
   identifiers in your developer account.

3. Build and install:

   ~~~sh
   xcodebuild -project NeatSafari.xcodeproj -scheme NeatSafari -configuration Debug -destination 'platform=macOS' -derivedDataPath .build/xcode DEVELOPMENT_TEAM=YOUR_TEAM_ID build
   ditto .build/xcode/Build/Products/Debug/NeatSafari.app /Applications/NeatSafari.app
   open /Applications/NeatSafari.app
   ~~~

   You can also press Run in Xcode. The app must be somewhere Safari's plug-in
   registry sees; /Applications is the simplest choice.

4. In Safari, open **Safari > Settings > Extensions**, enable **NeatSafari Download
   Manager**, then choose **Always Allow on Every Website** (or allow only the sites
   you want). The extension appears in the toolbar after enabling it.

5. **Basic mode** is now usable: click a download-looking link or use the context
   menu. For arbitrary download links whose URL has no telltale extension:

   - Open the NeatSafari app, go to **Enhanced HTTPS**, and switch it on.
   - macOS asks for an administrator password to install the local CA certificate
     (System keychain) and to set the system HTTP/HTTPS proxy for each enabled
     network service.
   - Click a normal link. NeatSafari acquires an 8-second lease for exactly that
     hostname, inspects the navigation response headers, and takes the download if
     the response looks like a download. Otherwise it lets the page through.
   - Turn Enhanced HTTPS off when you are finished. That restores the saved proxy
     state and revokes outstanding leases. The local CA stays trusted until you use
     **Remove certificate trust** in the app (Enhanced mode must be off first).

### Troubleshooting

- **Extension not listed:** confirm you built a signed app with a valid team and
  installed the product containing Contents/PlugIns/NeatSafari Extension.appex;
  quit and reopen Safari; run
  pluginkit -m -A -D -i com.neatsafari.app.Extension to check registration.
- **Extension opens but the app is reported unavailable:** the app is not running,
  or the extension cannot read the App Group control descriptor. During development
  install the signed build into /Applications and verify that the app and extension
  are signed by the same team. The app reports its ports and state in the in-app
  Activity Log.
- **A page fails after starting a lease:** download the page normally again after
  the 8-second lease expires. Sites with certificate pinning, client certificates,
  or non-HTTP/1.1-only behaviour can fail during the brief intercept window; this is
  a documented v1 limitation.
- **System proxy left on after a crash:** launch NeatSafari again; on startup it
  restores a leftover proxy snapshot. The detached watchdog also tries to restore
  it after the app exits, but needs an administrator prompt and is best effort. You
  can always open System Settings > Network > Details > Proxies and turn HTTP and
  HTTPS proxies off manually.

## Security and privacy

NeatSafari has no analytics, telemetry, accounts, update service, or remote backend.
URLs, cookies, and download records stay on the Mac. Downloads go directly from the
native app to the origin site; from Safari, the extension sends its messages to the
contained Safari Web Extension appex, which talks only to the app's loopback control
server using a random per-process bearer token stored in a 0600 control descriptor.

Enhanced mode is powerful and deliberately explicit:

- The app creates a local RSA-2048 CA, **NeatSafari Local HTTPS CA**. Its private key
  is local and is never installed in the system trust store; only its certificate
  is added to the System keychain after admin approval. Per-host leaf certificates
  last seven days and are cached in memory.
- The CA and admin helper scripts persist in the app data directory until removed.
  Use **Remove certificate trust** after you stop using Enhanced mode.
- An 8-second lease decrypts fresh TLS connections to that exact hostname during
  the window. That includes subresources and other apps that use the system proxy,
  not just the clicked request. All non-leased CONNECT hostnames are blind tunnels.
- The system proxy is applied to every enabled network service reported by
  networksetup. Existing manual proxy settings are snapshotted and restored. PAC /
  auto-proxy settings, SOCKS proxies and proxy authentication credentials are not
  preserved; do not use Enhanced mode on networks that require them. Bypass
  domains are left unchanged.
- v1 supports HTTP/1.1 only for its TLS inspection path (it advertises ALPN
  http/1.1). Certificate-pinned, mTLS-only, QUIC-only, and other non-http/1.1 flows
  can fail or bypass inspection.
- The app itself is not sandboxed (it needs networksetup/osascript and System
  keychain installation). The Safari Web Extension appex is sandboxed. Releasing
  requires Developer ID signing and notarization; never publish a private key or
  local development identity.

## Known limitations (v1)

- This is not Chrome's blocking webRequest. Safari does not provide a blocking
  webRequest API. NeatSafari captures predictable links itself and uses the
  one-shot MITM lease only for links that Safari is about to navigate to.
- Not intercepted: form submissions, programmatic window.location/window.open,
  meta refresh, blob:/data: links, Service Worker downloads, downloads triggered
  without a user click, and background downloads. It also ignores modified and
  middle clicks, target=_blank, and Enhanced-mode anchors with an inline onclick.
- One URLSession download per request. There is no multipart acceleration, resume
  after relaunch, download scheduler, video/HLS sniffing, or browser integration
  beyond the APIs described above. Interrupted downloads from a previous session
  are marked failed.
- The basic extension interception covers common download file suffixes plus the
  download attribute. Use Enhanced mode for Content-Disposition-only downloads.
- The app is a developer preview and is not distributed through the Mac App Store.
  Unsigned archive artifacts from CI are compile smoke tests, not Safari-installable
  releases.

## Validation status

Performed locally in the build environment:

- swift test: 11 tests, 0 failures (URL classification, filename rules, lease expiry
  and bounds, network proxy parsing, bypass parsing, snapshot round-trip).
- python3 scripts/check_localizations.py: app 67 keys x 4 locales; extension 20 keys
  x 4 locales; no missing keys or broken placeholders.
- Unsigned macOS build: **BUILD SUCCEEDED** with Xcode 27.3.

Not yet verified in this repository state:

- Installing a team-signed build in Safari and completing the click, native-message,
  lease, MITM, and native-download round trip end to end. This is the manual
  acceptance test described in docs/ARCHITECTURE.md.
- Developer ID archive/notarization with an actual distribution identity.

## Development

~~~sh
swift test
python3 scripts/check_localizations.py
xcodegen generate
xcodebuild -project NeatSafari.xcodeproj -scheme NeatSafari -configuration Debug -destination 'generic/platform=macOS' -derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
~~~

GitHub Actions runs the tests, localization check, a regenerated-project check, and
an unsigned build (see .github/workflows/ci.yml). The release workflow attaches an
unsigned build and checksum; team-signed releases are described in
[docs/RELEASE.md](docs/RELEASE.md).

## Project layout

- App/Sources: SwiftUI UI, AppModel, ControlServer, DownloadManager, certificate
  authority, local HTTPS proxy, and system proxy controller.
- Sources/NeatSafariCore: shared pure logic and shared constants.
- extension: Safari Web Extension resources, four locales, background/content/popup
  scripts, and SafariWebExtensionHandler.swift.
- Tests/NeatSafariCoreTests: XCTest coverage.
- scripts/check_localizations.py: localization completeness check.
- docs: architecture and release notes.
- design: icon source and generator.

## License

MIT. See [LICENSE](LICENSE).
