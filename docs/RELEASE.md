# Release and signing

NeatSafari is a macOS app bundle that contains a sandboxed Safari Web Extension
appex. There are three kinds of build, and they have very different status:

| Build | Purpose | Safari extension works? |
| --- | --- | --- |
| Unsigned CI build | Compile and unit-test check | **No** |
| Team-signed development build | Local acceptance test | Yes, after signing and enabling in Safari |
| Developer ID signed and notarized build | Public distribution outside the App Store | Yes |

Nothing in this repository has been tested end to end with a signed Safari build
yet. See the acceptance checklist and [ARCHITECTURE.md](ARCHITECTURE.md).

## Why the default CI artifact cannot be installed in Safari

The extension appex is sandboxed. It reads the app's control descriptor (port, bearer
token) from the App Group container shared by both targets. Both entitlements and
the app's Info.plist value must point to the same App Group, prefixed with the team
ID: **TEAMID.com.neatsafari.shared**.

The identifiers are derived in project.yml from DEVELOPMENT_TEAM:

- App/NeatSafari.entitlements and extension/NeatSafariExtension.entitlements:
  com.apple.security.application-groups = $(DEVELOPMENT_TEAM).com.neatsafari.shared.
- App/Info.plist: NeatSafariAppGroup = $(DEVELOPMENT_TEAM).com.neatsafari.shared.

An unsigned build leaves DEVELOPMENT_TEAM empty, so the value becomes the invalid
identifier ".com.neatsafari.shared". NeatSafariShared rejects it, the app uses the
fallback ~/Library/Application Support/NeatSafari directory, and the sandboxed
extension cannot read the descriptor. The extension then reports
native_unavailable. This is expected, not a bug to work around by changing a path.

Useful verification commands after signing:

~~~sh
codesign -dv --verbose=4 /Applications/NeatSafari.app
codesign -d --entitlements :- /Applications/NeatSafari.app
codesign -d --entitlements :- "/Applications/NeatSafari.app/Contents/PlugIns/NeatSafari Extension.appex"
pluginkit -m -A -D -i com.neatsafari.app.Extension
~~~

Both outputs should show the same TeamIdentifier and the same TEAMID.com.neatsafari.shared
application group.

## Local team-signed development build

1. In Xcode, set the same Team for **NeatSafari** and **NeatSafari Extension**
   (Signing & Capabilities). Enable App Groups on both App IDs if automatic signing
   asks for it. Choose unique bundle identifiers in project.yml if the default ones
   are already taken, then run xcodegen generate.
2. Build and install:

~~~sh
xcodebuild -project NeatSafari.xcodeproj -scheme NeatSafari -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/xcode \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=YOUR_TEAM_ID build
ditto .build/xcode/Build/Products/Debug/NeatSafari.app /Applications/NeatSafari.app
open /Applications/NeatSafari.app
~~~

3. In Safari > Settings > Extensions enable **NeatSafari Download Manager** and give
   it the website access it needs. Then run the checklist below.

## Required manual acceptance checklist

- [ ] Safari lists the extension and enables it; the toolbar popup reports the app
      as running (not native_unavailable).
- [ ] Basic mode: a left-click on a .zip link produces a file in Downloads, and the
      Safari download list does not get a second copy. Check the file size and hash.
- [ ] Context menu: Download link with NeatSafari and Download page with NeatSafari.
- [ ] Enhanced mode: turning it on installs the CA and records the system proxy
      snapshot; turning it off restores every service's previous proxy state.
- [ ] Enhanced lease: a URL with no telltale extension but Content-Disposition:
      attachment is handed to the app, and a normal HTML page falls through to Safari.
- [ ] Enhanced failure path: a certificate-pinned site, client certificate, HTTP/2-only
      or QUIC-only flow may fail; the 8-second lease expires on its own and normal
      browsing recovers.
- [ ] While Enhanced mode is on, quit the app, confirm the watchdog or the next launch
      restores the proxy snapshot. Remove certificate trust afterwards.
- [ ] Four language UI renders: English, 繁體中文, 简体中文, 日本語.

## Developer ID archive and notarization

Prerequisites: a Developer ID Application certificate in the login keychain,
a Developer ID provisioning profile/App ID that includes the App Group, and a
notarytool keychain profile (app-specific password or API key). Never commit any of
these.

~~~sh
xcodebuild archive -project NeatSafari.xcodeproj -scheme NeatSafari \
  -configuration Release -destination 'generic/platform=macOS' \
  -archivePath .build/NeatSafari.xcarchive -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID
~~~

Use Xcode Organizer > Distribute App > Developer ID, or xcodebuild
-exportArchive with an ExportOptions.plist. A minimal ExportOptions.plist is:

~~~xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>destination</key><string>export</string>
</dict></plist>
~~~

~~~sh
xcodebuild -exportArchive -archivePath .build/NeatSafari.xcarchive \
  -exportPath .build/export -exportOptionsPlist ExportOptions.plist \
  -allowProvisioningUpdates
ditto -c -k --keepParent .build/export/NeatSafari.app dist/NeatSafari-0.1.0.zip
xcrun notarytool submit dist/NeatSafari-0.1.0.zip --keychain-profile YOUR_PROFILE --wait
xcrun stapler staple .build/export/NeatSafari.app
ditto -c -k --keepParent .build/export/NeatSafari.app dist/NeatSafari-0.1.0.zip
spctl -a -vv --type execute .build/export/NeatSafari.app
~~~

Staple the app before creating the final distributable zip. Check the notarytool log
and test the zipped download on a clean Mac. A Developer ID signed build must also
carry Hardened Runtime and the correct App Group provisioning; the Xcode project sets
ENABLE_HARDENED_RUNTIME = YES for both targets. A team-signed Debug build should not
be presented as a public release.

## GitHub Actions

- **.github/workflows/ci.yml** runs on pushes to main, pull requests, and manual
  dispatch: localization check, swift test, xcodegen generate, an unsigned Debug
  xcodebuild, and a seven-day artifact named NeatSafari-unsigned.
- **.github/workflows/release.yml** runs for version tags (v*) and manual dispatch:
  the same checks, an unsigned Release build, dist/NeatSafari-unsigned.zip,
  SHA256SUMS.txt, a README-UNSIGNED.txt warning, and an artifact. On a v* tag it
  creates or updates a GitHub Release with those files.

A GitHub-hosted macOS runner has no Developer ID identity. Its unsigned artifact is
a compile-check only and **cannot load the Safari extension**. This is intentional:
the default workflow needs no repository secrets and cannot leak a signing key.

For a publicly usable signed release, either build it locally on a Mac that holds a
Developer ID certificate (recommended), or add a protected release job with GitHub
Environment approval and secrets for a Developer ID .p12, its password, a temporary
keychain password, and notarization credentials. That signing automation is not
checked in. If you add it, keep the environment approval requirement and rotate the
certificate if a secret is ever exposed.

## Version and release checklist

1. Update MARKETING_VERSION in project.yml; keep the extension manifest version,
   and the app/extension Info.plist version variables, in step. Run xcodegen generate.
2. Run python3 scripts/check_localizations.py and swift test locally.
3. Complete the acceptance checklist above with a team-signed build.
4. For a developer release: tag main (git tag v0.1.0 && git push origin v0.1.0) and
   confirm the CI and Build release artifacts workflows pass. The release workflow
   creates the GitHub Release for that tag.
5. Do not attach an unsigned artifact with a statement that it works in Safari.
6. Record any untested combinations (macOS, Safari, Xcode versions) in the release
   notes.

## NeatSafari is not NeatDownloadManager

NeatSafari is a clean-room open-source project. It is not affiliated with the
NeatDownloadManager author, does not read that app's database or settings, and does
not ship its code or icons. Do not imply endorsement by it.
