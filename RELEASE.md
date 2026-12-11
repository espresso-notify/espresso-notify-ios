# Releasing the EspressoNotify Swift packages

Two Swift packages ship from one development repository, each to its own public repository, through Swift Package Manager only (no
CocoaPods trunk, no XCFramework):

| Package | Folder in the development repository | Repository (root = the folder) | Products |
| --- | --- | --- | --- |
| `EspressoNotify` | `sdk-ios/` | `espresso-notify/espresso-notify-ios` | `EspressoNotify`, `EspressoNotifyServiceExtension` (no Firebase) |
| `EspressoNotifyFCM` | `sdk-ios-fcm/` | `espresso-notify/espresso-notify-ios-fcm` | `EspressoNotifyFCM` (depends on the core package and on Firebase) |

SPM has **no version field**: the version of a release is the git tag of the public repository, and it is a bare `X.Y.Z` (no `v`
prefix). The two packages have their own versions and their own tags. Release the core package first; the Firebase package then
depends on it with a lower bound (`from: "A.B.C"`) that must be a version that already exists.

Nothing in this procedure is automatic. The mirror sync copies the folders and does not tag; the tag, the push and the GitHub
Release are done by a person, and only after the owner's go-ahead for that release (a pushed tag cannot be taken back: consumers
cache it).

---

## 1. Check the release commit (in the development repository)

On the commit that is going to be released, from the repository root:

```bash
cd sdk-ios
swift build --disable-automatic-resolution
swift build --disable-automatic-resolution --triple arm64-apple-ios15.0-simulator --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
swift test --disable-automatic-resolution
python3 scripts/check-privacy-manifest.py        # each manifest declares exactly what the code uses
scripts/api-digester.sh check                    # the public API equals api/EspressoNotify.json
xcodebuild docbuild -scheme EspressoNotify -destination 'generic/platform=iOS Simulator'
python3 scripts/check-release-version.py         # the version is the same everywhere (see section 2)
```

The CI workflow of the package runs the same checks on a macOS runner (Actions > Run workflow); run it on the release
commit and wait for green.

The API digester fails on any difference: a removed or changed symbol **and a new one**. A change you meant to make is reviewed,
then the baseline is rewritten in the same commit with `scripts/api-digester.sh update`. The baseline decides the version bump:

| Change in the public API | Bump (from 1.0.0) | Bump while the version is 0.x |
| --- | --- | --- |
| A symbol removed or its signature changed | MAJOR | MINOR |
| A symbol added | MINOR | PATCH or MINOR |
| No change in the API (a fix) | PATCH | PATCH |

## 2. Set the version

The version of `EspressoNotify` is stated in two places, and `scripts/check-release-version.py` fails when they differ:

- `public static let version = "X.Y.Z"` in `Sources/EspressoNotify/core/EspressoNotify.swift`; the SDK sends it on every request as
  `X-Espresso-SDK: ios/X.Y.Z`;
- `s.version = 'X.Y.Z'` in `EspressoNotify.podspec` (kept only for git-sourced CocoaPods installs).

Then move the entries of the `## [Unreleased]` section of `CHANGELOG.md` under a new `## [X.Y.Z] - YYYY-MM-DD` heading and open an
empty `## [Unreleased]` above it. Entries say what an integrator sees; a breaking change is marked and says what to do.

`sdk-ios-fcm/Package.swift` depends on the core by its URL, `https://github.com/espresso-notify/espresso-notify-ios` with
`from: "A.B.C"`, wherever it is built, so what a consumer compiles never depends on a folder next to the package. A build
of the development repository that sets `ESPRESSO_MONOREPO=1` (the CI job of the package does, and so does a developer's `swift test`)
uses the sibling folder `../sdk-ios` by path instead, so a change to the core is tested against the Firebase package before
it is released. The release check fails a manifest that asks the filesystem which core to use. Firebase is
`11.0.0..<13.0.0` in both. `Package.resolved` is not committed.

For `EspressoNotifyFCM` (in `sdk-ios-fcm/`), set the lower bound on the core package in `Package.swift`
(`.package(url: "https://github.com/espresso-notify/espresso-notify-ios", from: "A.B.C")`) to a version of the core package that
exists, and write its own `CHANGELOG.md` section.

With the tag you are about to push, the script also checks the tag and the changelog:

```bash
python3 scripts/check-release-version.py --tag X.Y.Z                                  # core package, from sdk-ios/
python3 scripts/check-release-version.py --package fcm --core-version A.B.C --tag X.Y.Z   # Firebase package, from sdk-ios-fcm/
```

Commit the version bump, the changelog and the baseline together and merge it to `main`.

## 3. Sync the mirror

In the development repository run the job of the package in the mirror-sync workflow (Actions > "Sync the SDK mirror" > Run workflow on
`main`): `sync-ios` for the core package, `sync-ios-fcm` for the Firebase package. A job runs only when its repository variable
(`SDK_MIRROR_IOS_ENABLED`, `SDK_MIRROR_IOS_FCM_ENABLED`) is `true` and its token secret exists. The mirror gets one commit that
replaces its files, whose message ends in `Monorepo-Commit: <hash>`.

Check that the mirror's `main` carries the release commit: the hash in that line is the commit you released, or a later one that
touched the same folder.

## 4. Tag the mirror (needs the owner's go-ahead)

Work in a clone of the **mirror**, not of the development repository. The scripts of the package sit at its root there:

```bash
git clone https://github.com/espresso-notify/espresso-notify-ios.git && cd espresso-notify-ios
python3 scripts/check-release-version.py --tag X.Y.Z      # must pass in the mirror too
git tag -a X.Y.Z -m "EspressoNotify X.Y.Z"
git push origin X.Y.Z
git ls-remote --tags origin                               # the tag is there
```

For the Firebase package clone `espresso-notify-ios-fcm` and use `--package fcm --core-version A.B.C`.

Never move or delete a tag after it is pushed, and never reuse a version number.

## 5. Publish the GitHub Release

1. Open the mirror repository on GitHub, **Releases**, **Draft a new release**.
2. Choose the tag you pushed. Title: `EspressoNotify X.Y.Z` (or `EspressoNotifyFCM X.Y.Z`).
3. The notes are the `## [X.Y.Z]` section of the changelog.
4. **Publish release**.

GitHub serves the tagged commit as the SPM package source. There is no binary to attach.

## 6. Prove it from a clean project

In a new Xcode project, **File > Add Package Dependencies…**, paste the repository URL, pick **Up to Next Major Version** from
the new version, add the products you need and build for an iOS Simulator. For the Firebase package, add
`https://github.com/espresso-notify/espresso-notify-ios-fcm`; it brings the core package in. A CocoaPods project installs from the
tag: `pod 'EspressoNotify', :git => 'https://github.com/espresso-notify/espresso-notify-ios.git', :tag => 'X.Y.Z'`.

Recommended rule for consumers: `.upToNextMajor(from: "X.Y.Z")`, which takes patch and minor updates and stops before a major
release. In `Package.swift`:

```swift
.package(url: "https://github.com/espresso-notify/espresso-notify-ios", .upToNextMajor(from: "0.1.0")),

.target(name: "YourTarget", dependencies: [
    .product(name: "EspressoNotify", package: "espresso-notify-ios"),
    .product(name: "EspressoNotifyServiceExtension", package: "espresso-notify-ios"), // optional
]),
```

## 7. Withdrawing a bad release

SPM has no "yank". Mark the GitHub Release as deprecated in its notes, cut a patch release with the fix right away and record the
issue in `CHANGELOG.md`. Do not delete the tag: projects that resolved it would break.

## 8. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Xcode shows "no releases" | The tag is not on the remote | `git push origin X.Y.Z` in the mirror |
| `check-release-version.py` says the versions differ | The constant and the podspec were bumped separately | Set both to the new version |
| `check-release-version.py` says the tag is not a bare X.Y.Z | The tag has a `v` prefix or a suffix | Use `X.Y.Z` |
| `api-digester.sh check` fails | The public API changed | Review it, then `scripts/api-digester.sh update` in the same commit |
| SPM resolves the wrong version | Stale package cache | **File > Packages > Reset Package Caches** |
| The mirror has no commit for the release | The sync job is off or the token is missing | Check the repository variable and the secret of the job |
