# SecurePDF for macOS

SecurePDF is a native SwiftUI, AppKit and PDFKit PDF editor with local worker processes. It uses a private working copy and separate exports. PDF processing runs locally without a cloud API or localhost HTTP server.

This source preview includes the application, Python adapters and build tools. Supported workflows include page management, annotations, OCR, compression, document protection and Office conversions when the corresponding local engines are configured. Existing-text editing has font and layout limits. Visual signatures are separate from cryptographic signing.

## Development

Use Xcode with a macOS SDK and Swift 5.9 or newer. The package declares macOS 13. The current offline candidate declares macOS 14 and is qualified only on Apple Silicon. Intel runtime distribution is incomplete.

```sh
swift build --package-path native/macos
swift test --package-path native/macos --filter PublicationSmokeTests
PYTHONPATH=scripts python3 -B -m unittest discover -s scripts/tests -v
```

The native editor builds without downloading Python or Office engines. Processing features require the local runtime. No full runtime archive, user PDFs or development corpus are included here. The publication smoke test runs without engines. Full application regression results require the private development test setup and separately reviewed synthetic fixtures.

For the current packaging recipe, read [build requirements](docs/open-source/BUILD.md). Runtimes must be prepared and verified before invoking the packaging tools. A source build alone does not establish all feature capabilities.

## License and release status

SecurePDF original code uses [AGPL-3.0-or-later](LICENSE). See [scope](NOTICE.md), [third-party notices](THIRD_PARTY_NOTICES.md) and [release readiness](docs/open-source/READINESS.md). Dependencies keep their licenses. Complete runtime sources and binary artifact correspondence remain release gates. Original-code copyright is attributed to Birendra Prasad. No public binary release or notarized installer is certified by this preview.

Use [contribution guidance](CONTRIBUTING.md) and [security reporting guidance](SECURITY.md). Do not upload private documents to issues.

## CI activation

The source-checks workflow is included under .github/workflow-templates because the publishing credential cannot write active workflows. It has not run on GitHub. A maintainer with workflow permission can review it and move it to .github/workflows/source-checks.yml. Local script and native smoke tests were run during preparation.
