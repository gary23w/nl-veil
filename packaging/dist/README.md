# Desktop distribution

These sources package Agent Garrett 1.1.51. The Microsoft Store package has its own version and identity. Keep its existing Store identity when publishing an update. The workflows here run on demand, have read-only repository permissions and do not submit Store releases.

## What to update

1. Verify the desktop tag, Neuron revision and licenses. Update the native build workflow and the version, archive and payload digests in `inputs.json` and `linux.json`. The original portable Linux ZIP targets a newer glibc than the distro builds.
2. Use the native build workflow for Linux x86-64 and ARM64 and Windows ARM64. Build each architecture with the matching helper. For managed distributions, omit the portable updater marker and all local data. Keep the Windows Setup AppId unchanged.
3. Stage only verified public ZIP components with `stage.py`. The Windows and Mac installer workflow exercises Inno Setup, both Mac architectures and the universal launcher. Sign and notarize externally before describing any build as verified by Apple. The standalone Windows builds use a different layout from the Store product.
4. Build Linux formats with `python3 packaging/dist/linux.py ARCH ARCHIVE RUNTIME OUTPUT`. Pass the native bundle, matching AppImage Type 2 runtime and a new output directory. The builder uses dpkg-deb, rpmbuild, bsdtar, readelf, zstd and mksquashfs. It checks architecture, ABI and input hashes. Use the Flatpak workflow once the tarballs have been published.
5. Update URLs, versions and hashes in the package templates, the Scoop manifest and the Homebrew formula and cask. Keep the corresponding public tap and bucket in sync after the install tests pass. Nix uses a filesystem environment to preserve the original ELF layout. Arch metadata comes from `makepkg --printsrcinfo`.
6. Add new files to a release without replacing a previously published digest. Verify the server-side SHA-256 values before linking to the files in the release notes and download page. Keep the desktop and script checksum files in sync.
7. Run the package-specific jobs and **Verify published downloads**. The migration job uses a disposable profile initialized by the pinned 1.1.43 executable on Windows x64, Linux x64 and both Mac architectures. It checks explicit profile selection, the portable default location, a subsequent restart and database integrity. The Linux tests check all five native formats on each CPU and try concurrent DEB and AppImage launches. UI, store certification, real accounts and live user histories require separate checks.
8. Update the pinned Linux tarball hashes in `scripts/install.sh` with the desktop tag. Keep those builds free of the portable updater marker. Run **Test user installers** on both Linux CPUs with glibc 2.35 and 2.39. Test the staged installers before promotion. The website redirects to `install.sh` and `install.ps1` on the latest release. Include both in the signed checksum list. After publishing, select `live` to fetch and compare the public scripts with the reviewed source and exercise the original installer upgrade path, application launchers, Windows registration and profile retention.

## Signed Linux updates

RPM revision 2 uses the libraries provided by Fedora and openSUSE. To stage an RPM metadata update from verified public tarballs, run **Test distribution packages** with **rebuild_rpms** selected. The output is unsigned. Sign it outside CI, verify both architectures and publish new filenames and signed checksums. Keep earlier release assets intact. Refresh the download URLs, verification file digests, RPM release numbers and test inputs together.

The [Linux repositories](https://github.com/gary23w/agent-garrett-linux) publish signed APT, RPM, pacman and Flatpak indexes. The Linux signing key fingerprint is `E6A2 1C1C F0EB AA4E 35ED 1F69 12B6 DBA0 30A6 9177`. Never put the private key in a repository, package or workflow.

Run **Test distribution packages** with **repositories_only** selected to exercise installation by name on Ubuntu, Debian, Fedora, openSUSE and Arch. Run **Build and test Flatpak** with **published** selected to switch the standalone bundle to the signed repository and test update checks, removal and reinstallation. Keep the signed Flatpak commits, public reference and tested release inputs in sync.

## Test switching installers

Flatpak builds include AppStream metadata and two icon sizes. Update the version and date in the MetaInfo file at release time. Keep the app ID and data directory stable. Check that both signed repository commits descend from the previous release. Verify each CPU’s catalog in Flatpak search before announcing the update. The public Flatpak test uses an isolated catalog client so that a previously installed copy cannot hide missing metadata.

After publishing, run **Package manager tests** with the **published** input selected. The job checks the live tap and bucket against the reviewed manifests, verifies the companion download and tests each pair on fresh x64 and ARM64 runners.

* Homebrew shares the default profile with the Mac app or Linux AppImage. The desktop cask must reinstall and remove cleanly while the formula and profile survive. Each copy must decline to start a second server on that profile while the other remains healthy. Both must be able to reopen the saved database once the other closes.
* Windows Setup and Scoop each use their own profile and can run on separate test ports. The job also points both at one synthetic profile to check writer exclusion, repairs and removes Setup, then reinstalls Scoop and checks for saved data.

All server tests bind to loopback and use temporary data. The tests only check local startup, state and database integrity. They do not sign in or make billable AI calls.

## AM catalog tests

The AM tests fetch each published AppImage recipe and verify the recipe and selected download before execution in an empty container. Review upstream changes before updating the recipe digests. The tests cover the catalog script, launcher, update check and removal. They do not run the interactive package manager.

## Snap Store candidates

Run **Build Snap Store candidates** to create native amd64 and arm64 snaps. Supply the successful build run ID to **Test Snap Store candidates** to verify strict confinement, the app version, loopback health, isolated state and removal on fresh Ubuntu runners. The tests use `snap try` on the extracted package and leave the user’s machine untouched. Neither job uploads to a store. Publish the verified binaries from a registered publisher account.

## Local verification

From the repository root, check the release links and hashes with a read-only GitHub CLI request.

```sh
gh api repos/gary23w/agent-garrett/releases/tags/v1.1.51 | python3 packaging/dist/check-links.py
```

Use only disposable runners for jobs that install or remove system packages. Keep real profiles and signing credentials out of build archives, reports and test fixtures.
