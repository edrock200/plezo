---
name: android-preview-release
description: Build, publish and verify Plezilo's Android preview APKs (the Silo-capable Plezy fork's pre-releases; formerly "Plezy with Silo"). Use when the user asks for an APK, a test build, a release, or to put a build in GitHub Releases; when the preview workflow fails; or when installing the Android SDK in a cloud session to check an APK.
---

# Android preview builds

## How a preview is published
- Workflow: `.github/workflows/silo-preview-apk.yml`. It runs on a push to a `ccr-**` or `silo/**`
  branch **only when the head commit's first line contains `[release-apk]`** (markers in the body are
  ignored since a body mentioning `[release-apk]` once published an unintended 2.22.4). The upstream
  `build.yml` cannot be used: it only runs from `main` and needs the upstream signing secrets.
- It builds `flutter build apk --release --split-per-abi` (Java 21, the Flutter version upstream's
  `build.yml` pins in `FLUTTER_VERSION`, read by `scripts/silo_flutter_version.sh`, which also
  checks `setup-flutter-git` names the same one) in about 13 minutes and publishes a GitHub
  **pre-release** whose version **adds 0.1** to the last one (the user's decision, 2026-11-12):
  `<major>.<minor + 1>.0` of the highest existing `silo-preview-*` **tag** (tags of deleted releases
  count, so a number is never reused), or pubspec's `<major>.<minor>.0` when upstream is ahead.
  2.26.6 was followed by 2.27.0, then 2.28.0. (Until 2.26.6 it was `<pubspec major.minor>.N`.) Tagged `silo-preview-<version>`, titled "Plezilo <version> (Silo preview)".
- Build number (Android versionCode) = max(pubspec build + 1, last preview's build + 1), so a
  preview always installs as an update, even when an upstream merge moves pubspec's version (2.22.5
  was build 157; pubspec 2.25.0+157 makes 2.25.1 build 158). Each release records its build in a
  `silo-preview-build.txt` asset (`build=<n>`) that the next preview and the desktop builds read
  back; releases from before that are derived from their scheme (2.22.N → 152+N). All of this is
  `scripts/silo_preview_version.sh` (`next`, `latest`, `build-of`); test it locally with a fake
  `gh` on `PATH`. The workflow refuses to publish if the tag already exists or this commit already
  has a preview. `SUPPORTER_MODE` is left unset (perks off), like upstream's GitHub APK.
- Tags are pure versions because GitHub lists releases by the version in the tag (short-sha tags
  sorted by their letters and put older builds first). Assets: `plezilo-<version>-<sha>-{arm64-v8a,armeabi-v7a,x86_64}.apk` (`plezy-silo-…` before the rename),
  `SHA256SUMS.txt` and `silo-preview-build.txt`.
- Signing: the repository's `ANDROID_KEYSTORE_BASE64`/`ANDROID_STORE_PASSWORD`/`ANDROID_KEY_PASSWORD`/
  `ANDROID_KEY_ALIAS` secrets when set; otherwise a keystore generated once and kept in the Actions
  cache, so later previews install as updates while the cache lives. With a
  `PREVIEW_KEYSTORE_PASSPHRASE` secret the cached keystore and password are encrypted
  (`openssl enc -aes-256-cbc -pbkdf2`, cache key `silo-preview-keystore-enc-v1`); a plaintext key
  cached earlier (`silo-preview-keystore-v1`) is restored as a fallback, keeps signing, and is saved
  encrypted under the new key, after which the job deletes the branch's plaintext entry. Without the
  secret the key stays plaintext and the run summary shows a large warning naming the secrets to add.
  The keystore cache is restored and saved (`actions/cache/restore` + `actions/cache/save`) only by
  push runs; never add a `pull_request` trigger to this workflow or restore `.preview-keystore` elsewhere.
  Caches are branch-scoped and evicted after 7 days unused: a new branch, or a gap of a week,
  generates a new key and the next preview will not install over the last one. Recommend that the
  user add the `ANDROID_*` secrets for a stable key; never promise updates without them. Without `key.properties` a release
  build would be **unsigned** and uninstallable — never remove the signing step.
- Package id is `com.edrock200.plezilo` (Kotlin namespace stays `com.edde746.plezy`, internal).
  Plezilo installs beside Plezy and beside the old "Plezy with Silo" previews (`com.edde746.plezy`),
  which it cannot update: users sign in again and uninstall the old app. The provider authorities
  (`AndroidManifest.xml`, `ExternalPlayerChannel.kt`, `SystemShelfArtworkProvider.AUTHORITY` and its
  tests) are hard-coded to `com.edrock200.plezilo.*`; change them with `applicationId`.
- Fixed links: the workflow's last step (`scripts/silo_android_latest.sh`) copies the APKs to the
  rolling `plezilo-android-latest` release as `plezilo-<abi>.apk`. The old `silo-android-latest`
  release (`plezy-silo-<abi>.apk`, Downloader codes 7329550 / 4196538) is frozen; never update it.
  Plezilo's Downloader codes are 5985619 (armeabi-v7a) and 8032572 (arm64-v8a), in `DOWNLOADER_CODES`
  in `scripts/silo_announce_discord.py`. The script uploads the new APKs as `next-plezilo-<abi>.apk`
  (with retries), then deletes each old asset and renames its replacement, and edits the notes last,
  so the links never 404 for the length of an upload. A failed run leaves `next-*` assets behind; the
  next run replaces them. The 32-bit code cannot update a 64-bit install (split version codes are
  `abi*1000 + build`): the notes tell users to keep the code they installed with.

## Windows and macOS builds
- Workflow: `.github/workflows/silo-preview-desktop.yml`. A `gate` job reads the release marker from
  the commit's first line; `resolve` picks the code and version; then:
  - Windows (`SUPPORTER_MODE=unlocked`; msstore would sell the Plezy project's own Store product): x64 on `windows-latest`, arm64 on
    `windows-11-arm` (Flutter from `setup-flutter-git`), bundle checked like upstream's (required
    files present (`plezilo.exe`); no `*.pdb`, `plezilo.lib`, `plezilo.exp`, `simdutf.lib`), packaged with
    `windows/build-installer.ps1` into `plezilo-<v>-windows-installer.exe` and
    `…-windows-{x64,arm64}-portable.7z` + `SHA256SUMS-windows.txt`.
  - macOS (`SUPPORTER_MODE=unlocked`, as upstream): universal app on `macos-26`, signed **ad hoc** (no Developer ID), checked with
    `codesign --verify --deep --strict` and its `CFBundleShortVersionString`, packaged as
    `plezilo-<v>-macos.dmg` (`Plezilo.app`) + `SHA256SUMS-macos.txt`. Users must allow it once in
    System Settings › Privacy & Security › Open Anyway (or `xattr -dr com.apple.quarantine`).
    With an Apple Developer account, port upstream `build.yml`'s import/sign/notarize steps.
- **macOS is on request only** (the user's decision, 2026-11-05, after GitHub's macOS runners kept going
  unassigned): `[release-apk]` and `[release-desktop]` build Windows only; push `[release-macos]` only when
  the user asks, and never retry a failed Mac build on your own.
- `[release-apk]` builds Windows with the same version and build number, and
  waits for the Android release to attach; it stops at once if the APK run for that commit failed
  or was cancelled, and checks the release's commit and recorded build before uploading.
  `[release-desktop]`, `[release-windows]` or `[release-macos]` builds from the commit of the
  highest-versioned preview release and attaches to it.
- Never pass `ENABLE_UPDATE_CHECK=true` (the updater reads upstream Plezy's feed) or
  `ENABLE_SENTRY=true` (crash reports are off: Plezy's Sentry). Both apps have Plezilo's own ids
  (`com.edrock200.plezilo`, Windows installer AppId), so they install beside Plezy.
- Each build takes 10–25 minutes; verify the attached files and checksums. Running the apps is the
  user's step.
- Concurrency: `gate` (one job per Windows architecture), `resolve` and `build` are in per-architecture
  cancelling groups (`silo-preview-desktop-build-<ref>-<arch>`), so any later push cancels a Windows build
  still running. `package` (attach), `announce` and `macos` are in groups that never cancel.
- Discord: the `announce` job (needs gate, resolve, build, package; `if: always()`) waits for the Android
  release of the commit, then posts with `WINDOWS_STATUS` attached/failed/cancelled (the post says when the
  Windows files are missing) and uploads `silo-preview-announced.txt` to the release. Both the job and the
  script skip a release that has the marker, so a re-run never posts twice (`--force` reposts on purpose).
  The script reads the release with `GH_TOKEN` and retries briefly.

## Lessons from past previews
- **2.22.5:** the cached preview keystore had been evicted (no build for 18 days), so the APK got
  a new signing key and cannot update 2.22.4. The build now does the comparison itself (step "Compare
  the signer with the previous preview", `scripts/silo_apk_signer.py <apk>` prints the same SHA-256 as
  `apksigner verify --print-certs`): when it differs, the release notes start with an "uninstall the
  previous preview first" quote and the run summary shows both fingerprints. The notes workflow keeps
  that quote when it rewrites the page. Only the `ANDROID_*` secrets prevent a new key.
- **2.22.5:** in a `set -euo pipefail` step, `curl/gh … | base64 -d | grep -m1 …` fails at
  random with "base64: Broken pipe" (grep exits early, base64 gets SIGPIPE). Decode into a
  variable first, then search it.
- **2.25.0 merge:** numbering by "count of releases + 1" reused a deleted release's tag, and
  "pubspec build + N" would have restarted below the last preview's build after an upstream merge.
  Number from the highest existing tag and keep the build above the last recorded one.
- **2.77.0 (first build):** an `ANDROID_KEY_ALIAS` *secret* holding `preview` made GitHub drop the
  build job's `tag` output ("Skip output 'tag' since it may contain secret"), so publishing failed with
  "GitHub Releases requires a tag". Never put a common word in a secret a job reads; the alias now comes
  from `vars.ANDROID_KEY_ALIAS || 'preview'`. Search a failed build's log for `Skip output`.
- **2.78.0:** the change log's intro sentence mentions `` `## Next preview` ``, so a text replace of
  `## Next preview` put 2.77.0's heading into the intro and 2.78.0 shipped 2.77.0's notes (also on Discord).
  Rename the section by matching the heading line exactly (`^## Next preview$`), then check with
  `grep -n '^## ' docs/silo-preview-changelog.md | head -3` before a `[release-apk]` push.
- **2.77.0 (first build):** GitHub's Windows runners moved the workspace from `C:` to `D:`; the restored
  native-deps cache (CMake FetchContent sub-builds) failed with "CMakeCache.txt directory ... is different".
  The cache key now carries the drive. Job logs are readable with `gh api repos/<o>/<r>/actions/jobs/<id>/logs`.

- **2.87.0:** the Kotlin unit tests run in a cloud session: install `platforms;android-36`,
  `build-tools;36.1.0` and the NDK, write `android/local.properties`, then
  `./gradlew :app:testDebugUnitTest --tests '*Name*' -x :app:compileFlutterBuildDebug -x :app:prepareMpvFfmpegDevelopment`
  (the FFmpeg headers download is blocked and only native code needs it). When Maven Central answers 429,
  point it at `https://maven-central.storage-download.googleapis.com/maven2` with a local `-I` init script.
- **2.88.0:** Robolectric downloads its Android jars itself, so it needs the mirror too: set the system property
  `robolectric.dependency.repo.url` on every `Test` task in an init script. A `classMethod FAILED` with "Failed to
  fetch maven artifact" is that download, not the code. After an ExoPlayer change run
  `--tests 'com.edde746.plezy.exoplayer.*'`.

## Release notes (change log)
- Every release page carries a plain-language change log from `docs/silo-preview-changelog.md`
  (written for users, not developers: what they will notice, no class names or API routes).
- Before a `[release-apk]` push, write the notes under `## Next preview`. The build puts that
  section (plus the "Which APK" and install notes from `scripts/silo_release_notes.py`) on the new
  release.
- Upstream merges bring upstream's release notes; strip anything that does not apply to Plezilo
  before it goes in the change log: purchases or the Supporter/"Theme & Icon Pack" product (Plezilo
  sells nothing), alternate app icons or the icon picker (Plezilo has only its own icon), and features
  that use Plezy's services (Trakt/MAL/AniList/Simkl/MDBList, Discord presence, log upload, crash
  reports, the update check), which stay off.
- After the release is published, rename `## Next preview` to `## <tag>` and add a fresh empty
  `## Next preview`. Pushing the file runs `.github/workflows/silo-release-notes.yml`, which
  rewrites every listed release's page with its section (`gh release edit` with the workflow's
  token), keeping the page's "Built from" line and anything above "### What's new" (the new-key
  warning), and skipping pages whose text would not change (`--keep-from`). Fix an old release's notes
  the same way: edit its section and push.
- The session cannot edit releases itself (the GitHub MCP tools have no release edit and `gh` has
  no valid token); always go through the change log file.

## Steps
1. Make sure `flutter analyze lib test` and `scripts/run_tests.sh` pass; CI does not run tests in
   this workflow.
2. Write the `## Next preview` notes in the change log. Commit with `[release-apk]` in the message (a real change, not an empty commit) and push.
   The workflows cancel an in-progress APK or Windows build on **any** later push to the same
   branch (even one without `[release-apk]`, whose own jobs are skipped); publishing, attaching and
   the announcement are never cancelled. Commit follow-up docs locally and push them only after the
   desktop run's `announce` job has finished (or at least after the release is published, accepting
   that a still-running Windows build is cancelled and the post says so).
3. Watch it with the GitHub MCP tools: `actions_list` (`list_workflow_runs`, branch filter) →
   `list_workflow_jobs`; on failure `get_job_logs` with `failed_only`. `gh` is installed but has no
   valid token, so it cannot be used.
4. Confirm with `list_releases` (fields `tag_name`, `html_url`, `prerelease`). A background
   `curl` loop on `releases/download/<tag>/SHA256SUMS.txt` (HTTP 200 when published) is a cheap
   way to wait without polling the API.
5. Verify the artifacts (below) before telling the user it is ready.
6. Rename the change log section to the tag and push (no `[release-apk]`); check the notes run
   with `list_workflow_runs` and the page with `get_release_by_tag`.

## Verifying an APK in a cloud session
The Android SDK is not preinstalled and `dl.google.com` must be allowed in the environment's
network settings (ask the user; you cannot change it). Then:
```bash
export ANDROID_HOME=/opt/android-sdk
mkdir -p $ANDROID_HOME/cmdline-tools && cd /tmp
curl -sSL -o cmdtools.zip https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip
unzip -q -o cmdtools.zip -d $ANDROID_HOME/cmdline-tools && mv $ANDROID_HOME/cmdline-tools/cmdline-tools $ANDROID_HOME/cmdline-tools/latest
yes | $ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager --licenses >/dev/null
$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager "build-tools;35.0.0"
```
Download the release assets from `https://github.com/<owner>/<repo>/releases/download/<tag>/<file>`, then:
- `sha256sum -c SHA256SUMS.txt`
- `build-tools/35.0.0/apksigner verify --verbose <apk>` → `Verifies` (v2/v3 only; no v1 `META-INF`
  signature is expected) and `--print-certs` for the signer.
- `build-tools/35.0.0/aapt2 dump badging <apk>` → package, `leanback-launchable-activity` (Android
  TV launcher entry) and `native-code`.
- Feature presence: `unzip -l` for assets (e.g. `assets/flutter_assets/assets/brand/silo/silo-project-icon.png`) and
  `unzip -p <apk> lib/arm64-v8a/libapp.so | strings | grep <route>` for compiled Dart code.
There is no `/dev/kvm`, so an emulator cannot run; on-device testing is the user's step — say so.

## Which APK to recommend
- `arm64-v8a`: most phones, tablets, Nvidia Shield, recent Fire TV and Google TV devices.
- `armeabi-v7a`: 32-bit devices, including Chromecast with Google TV and many TV sticks.
- `x86_64`: emulators and x86 devices.

## Workflow notes (2.25.15)
- Publishing and the fixed-link refresh run in the non-cancelling `publish-android` job (concurrency group
  `silo-preview-apk-publish-<ref>`); a push during the build still cancels the build, a push during publishing waits.
- `scripts/silo_announce_discord.py --self-test` checks the webhook URL handling.
- Kotlin compile in cloud sessions: `ANDROID_HOME=/opt/android-sdk ./gradlew -q :app:compileDebugKotlin -x
  :app:prepareMpvFfmpegDevelopment -x :app:downloadLibdovi -Pkotlin.compiler.execution.strategy=in-process`, then
  `rm -rf android/build`.
- FFmpeg source for the Media3 JNI headers: ffmpeg.org intermittently refuses GitHub runners (2.25.15 and 2.25.16 failed at `prepareMpvFfmpegDevelopment`). The Gradle task now retries with pauses and keeps a checksum-verified copy in `~/.cache/plezilo-ffmpeg`, which the `Cache FFmpeg source` step in silo-preview-apk.yml restores. There is no independent mirror (www.ffmpeg.org is the same host; Debian has no 8.0.1 orig).
