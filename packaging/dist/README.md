# Desktop distribution

These sources package Agent Garrett 1.1.51. The Microsoft Store package has its own version and identity. Keep its existing Store identity when publishing an update. The workflows here run on demand, have read-only repository permissions and do not submit Store releases.

## What to update

1. Verify the desktop tag, Neuron revision and licenses. Update the native build workflow and the version, archive and payload digests in `inputs.json` and `linux.json`. The original portable Linux ZIP targets a newer glibc than the distro builds.
2. Use the native build workflow for Linux x86-64 and ARM64 and Windows ARM64. Build each architecture with the matching helper. For managed distributions, omit the portable updater marker and all local data. Keep the Windows Setup AppId unchanged.
3. Stage only verified public ZIP components with `stage.py`. The Windows and Mac installer workflow exercises Inno Setup, both Mac architectures and the universal launcher. Sign and notarize externally before describing any build as verified by Apple. The standalone Windows builds use a different layout from the Store product.
4. Build Linux formats with `python3 packaging/dist/linux.py ARCH ARCHIVE RUNTIME OUTPUT`. Pass the native bundle, matching AppImage Type 2 runtime and a new output directory. The builder uses dpkg-deb, rpmbuild, bsdtar, readelf, zstd and mksquashfs. It checks architecture, ABI and input hashes. Use the Flatpak workflow once the tarballs have been published.
5. Update URLs, versions and hashes in the package templates, the Scoop manifest and the Homebrew formula. Keep the corresponding public tap and bucket in sync after the install tests pass. Nix uses a filesystem environment to preserve the original ELF layout. Arch metadata comes from `makepkg --printsrcinfo`.
6. Add new files to a release without replacing a previously published digest. Verify the server-side SHA-256 values before linking to the files in the release notes and download page. Keep the desktop and script checksum files in sync.
7. Run the package-specific jobs and **Verify published downloads**. The migration job uses an empty profile initialized by the pinned 1.1.43 executable. The Linux tests check all five native formats on each CPU. UI, store certification, real accounts and live user histories require separate checks.

## Snap Store candidates

Run **Build Snap Store candidates** to create native amd64 and arm64 snaps. Supply the successful build run ID to **Test Snap Store candidates** to verify strict confinement, the app version, loopback health, isolated state and removal on fresh Ubuntu runners. The tests use `snap try` on the extracted package and leave the user’s machine untouched. Neither job uploads to a store. Publish the verified binaries from a registered publisher account.

## Local verification

From the repository root, check the release links and hashes with a read-only GitHub CLI request.

```sh
gh api repos/gary23w/agent-garrett/releases/tags/v1.1.51 | python3 packaging/dist/check-links.py
```

Use only disposable runners for jobs that install or remove system packages. Keep real profiles and signing credentials out of build archives, reports and test fixtures.
