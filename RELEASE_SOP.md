# Standard Operating Procedure (SOP): AeroFiles Release & Security Management

## 1. Overview & Versioning Standard

AeroFiles follows strict Semantic Versioning (`MAJOR.MINOR.PATCH+BUILD`, plus optional `-beta.N` for `dev` pre-releases):
* **Major Bump (`X.0.0`):** Core architectural redesign or platform overhaul.
* **Minor Bump (`2.X.0` - Second Digit):** New feature introduction (e.g. USB Drive / OTG storage, AeroLink Mesh, Safe Vault).
* **Patch Bump (`2.3.X` - Third Digit):** Bug fixes, UI corrections, security hotfixes.
* **Beta Pre-release (`2.X.0-beta.N+BUILD`):** Test builds cut from the `dev` branch and published with `--prerelease`. Only devices enrolled in **Settings → Beta Program (Dev Builds)** see these updates.
* **Build Number (`+NN`):** Must strictly increment by 1 on every release (both Beta and Production) so Android `PackageManager` installs updates cleanly in place.

---

## 2. Branching & Release Channels (`main` vs `dev`)

| Branch | Channel | GitHub Release Type | Who Receives OTA Updates |
| :--- | :--- | :--- | :--- |
| **`main`** | **Production (Stable)** | Normal Release (`--latest`) | All users (default `Beta Program = OFF`) + Beta devices once promoted |
| **`dev`** | **Beta Testing** | Pre-release (`--prerelease`) | **Only** devices enrolled in **Settings → Beta Program (Dev Builds)** |

* **Rule:** Never build or push untested features directly to `main`. Develop on `dev`, publish a `--prerelease` beta for OTA tablet testing, and merge `dev → main` only after testing passes.
* **Opting Out / Returning to Stable:** Turning off **Settings → Beta Program (Dev Builds)** switches the device back to `/releases/latest` so the next forward Stable release overrides the Beta build cleanly in place. Returning to an *older* Stable build requires manually uninstalling the Beta app first (export any Safe Vault files beforehand) and installing the Stable APK.

### GitHub Security Rules & Branch Protection

The repository is protected by enterprise-grade GitHub security policies:

| Security Feature | Status | What It Enforces | Admin Bypass Behavior |
| :--- | :---: | :--- | :--- |
| **Branch Protection (`main`)** | **Active** | Blocks force pushes (`git push --force`) and prevents accidental branch deletion. Non-collaborators MUST submit PRs. | `enforce_admins: false` — Repository owner (`ASHISDEY1998`) can push directly without a PR blocking release scripts. |
| **Secret Scanning Push Protection** | **Active** | Pre-push scanner checks all commits for private keys, keystores, or tokens. Push is rejected if secrets are detected. | Zero bypass — Secrets must never be committed. |
| **Dependabot Security Updates** | **Active** | Automated vulnerability alerts on third-party dependencies. | Continuous automated PRs. |

---

## 3. Production Build Pipeline

> [!IMPORTANT]
> **Never run Gradle AGP version checks (`--scan` or interactive tasks)** — they cause terminal timeouts. Always use direct build commands.

### Step 1: Pre-build Verification
```bash
flutter analyze --no-fatal-infos
flutter test
```

### Step 2: Build All 5 Release Packages
```bash
# 1. Architecture-Specific APKs (arm64, armv7, x86_64)
flutter build apk --split-per-abi

# 2. Universal Standalone APK (Fat APK)
flutter build apk

# 3. Google Play Production Bundle (.aab)
cd android && ./gradlew bundleRelease && cd ..
```

### Step 3: Stage Binaries into `release_binaries/`
```bash
mkdir -p release_binaries
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk release_binaries/AeroFiles-arm64-v8a.apk
cp build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk release_binaries/AeroFiles-armv7.apk
cp build/app/outputs/flutter-apk/app-x86_64-release.apk release_binaries/AeroFiles-x86_64.apk
cp build/app/outputs/flutter-apk/app-release.apk release_binaries/AeroFiles.apk
cp build/app/outputs/bundle/release/app-release.aab release_binaries/AeroFiles.aab
```

---

## 4. Release Publishing & Resilient Upload SOP

When publishing large release binaries (~290 MB total), network timeouts or transient GitHub API disconnects can occur. Follow this recovery SOP so builds never get stuck:

### A. Initial Publication (Draft Mode)
```bash
gh release create <TAG> \
  release_binaries/AeroFiles-arm64-v8a.apk \
  release_binaries/AeroFiles-armv7.apk \
  release_binaries/AeroFiles-x86_64.apk \
  --title "AeroFiles <VERSION> (Build <BUILD>)" \
  --notes "<RELEASE_NOTES>" \
  --draft
```

### B. Resuming Partial or Failed Uploads (Never Delete & Re-create!)
If a large binary (like `AeroFiles.apk` or `AeroFiles.aab`) times out:
1. Check what has already uploaded:
   ```bash
   gh release view <TAG>
   ```
2. Upload only the missing binary with `--clobber` (resumes without re-uploading completed files):
   ```bash
   gh release upload <TAG> release_binaries/AeroFiles.apk --clobber
   gh release upload <TAG> release_binaries/AeroFiles.aab --clobber
   ```

### C. Final Publish
* **For `dev` Beta Pre-releases** *(must use `--prerelease`; NEVER pass `--latest` so Production stays untouched!)*:
  ```bash
  gh release edit <BETA_TAG> --draft=false --prerelease
  ```
* **For `main` Production Releases** *(after merging verified `dev` changes into `main`)*:
  ```bash
  gh release edit <STABLE_TAG> --draft=false --latest
  ```

---

## 5. Promoting `dev` → `main` (After Tablet Verification)
1. Ensure all tests pass and tablet verification on the latest `vX.Y.Z-beta.N` build succeeded.
2. Merge `dev` into `main`, bump `pubspec.yaml` + `README.md` + `test/unit_test.dart` to clean `X.Y.Z+NEXT_BUILD` (dropping `-beta.N`), rebuild all 5 packages, commit, tag `vX.Y.Z`, push `main`, and publish with `--draft=false --latest`.

---

## 6. In-App Update Verification

1. **Production devices** (`Beta Program = OFF`) query `/releases/latest` and only ever receive `main` releases.
2. **Enrolled Beta devices** (`Beta Program = ON`) query `/releases?per_page=15` and receive `dev` `--prerelease` builds with an explicit **BETA** alert.
3. Verification link: `https://github.com/ASHISDEY1998/aerofiles/releases`
