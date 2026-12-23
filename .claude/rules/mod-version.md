# Mod version

Builds of this fork use the version of the newest upstream release they contain, plus `-mod`: after merging
upstream's `v0.88.2`, set `MARKETING_VERSION=0.88.2-mod` in `version.env`.

Every merge from upstream updates it. Take the number from the newest release tag in the merge
(`git tag --merged HEAD --sort=-v:refname`), not from upstream's `version.env`, which already names the next,
unreleased version. `BUILD_NUMBER` follows upstream's `version.env`.

An older number makes the app offer the official release as an update, and installing that replaces the mod. For a
Homebrew install the app compares only this version with the cask and ignores the `-mod` ending.
