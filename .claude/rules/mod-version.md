# Mod version

Builds of this fork always use the version `0.88.0-mod`: keep `MARKETING_VERSION=0.88.0-mod` in `version.env`.

When a merge from upstream changes `MARKETING_VERSION`, set it back to `0.88.0-mod`. Do not follow upstream's
number unless the user asks for a different version. `BUILD_NUMBER` still follows upstream, because the updater
compares it with published releases.
