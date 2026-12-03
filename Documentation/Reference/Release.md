# Release and verification

Run the package checks from the repository root before preparing a candidate.
Record the candidate SHA and the results with the delivery.

```sh
swift format lint --strict --recursive Package.swift Sources Tests Plugins
swift build --build-system native --disable-automatic-resolution --disable-index-store -c release
swift test --build-system native --disable-automatic-resolution --disable-index-store
scripts/check-spec
scripts/check-generation
```

Set `ACP_SWIFT_EXTRA_FLAGS=--disable-sandbox` for the generation check when
the execution environment cannot start SwiftPM's nested sandbox.

Build the documentation for each public library target with Swift-DocC.

```sh
mkdir -p .build/docc
for target in ACPRuntime ACPProtocol ACPClient ACPAgent ACPStdio ACPTestingSupport; do
  swift package --build-system native --disable-automatic-resolution --disable-index-store \
    generate-documentation --target "$target" --warnings-as-errors \
    --output-path ".build/docc/$target"
done
```

Xcode CI can pass `-skipPackagePluginValidation` for trusted repository builds
that execute the code generation plugin. The [package CI configuration](../../.github/swift-package.json)
owns the platform matrix.

The repository records its version in [VERSION](../../VERSION) and its release
history in [CHANGELOG.md](../../CHANGELOG.md). Prepare version and changelog
changes for the approved release point. Verify the default-branch candidate
before creating its approved release tag.
