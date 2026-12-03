# swift-acp Agent Guide

Read `README.md` first for repository purpose and entry points.

## Task Route

- Before changing versions, dependencies, packaging or release workflows, read
  the organization `VERSIONING.md` (`swift-library/.github/VERSIONING.md`) and
  `Documentation/Reference/Release.md`.
- Before refreshing upstream ACP schemas or generator outputs, read
  `Vendor/ACPProtocolSchema/README.md` and run `scripts/check-spec` and
  `scripts/check-generation`.
- Read `Documentation/README.md` before placing documentation and
  `Documentation/Architecture/README.md` before changing package structure.

## Code Review Rules

### Public claims

- Flag README, DocC or release-note statements that the code, tests and CI do
  not support: missing capabilities, existing behavior described as new, or
  platforms CI does not build. Flag public prose that compares the package
  with other projects or describes internal process. Safe path: state only
  this package's verified behavior.

### Public documentation

- Flag a new public symbol without a documentation comment. Safe path:
  document what the symbol does and how it fails.

### Behavior and compatibility

- Flag a change to public API or observable behavior, including serialized
  output, products, traits and raised minimum platform, Swift tools or
  toolchain versions, that lacks a test failing before the change or a
  `CHANGELOG.md` entry under `## Unreleased` as VERSIONING requires. Safe
  path: add the test, record the change, mark breaking changes **Breaking**
  with the new minimums or upgrade path, and leave the version bump to release
  preparation.

### Domain-agnostic purity & dependency boundaries

- Keep `swift-acp` strictly domain-agnostic and independent of any downstream
  application, gateway, UI, or vendor-specific agent preset.
- Keep all runtime library targets (`ACPRuntime`, `ACPProtocol`, `ACPClient`,
  `ACPAgent`, `_ACPProcess`, `ACPStdio`, `ACPTestingSupport`) free of
  third-party dependencies (Swift standard library and `Foundation` only).
- Keep `ACPTestingSupport` free of `XCTest` and `Testing` imports.
- Never hand-edit vendored schema files under `Vendor/ACPProtocolSchema/stable/`
  or `Vendor/ACPProtocolSchema/experimental/`.
