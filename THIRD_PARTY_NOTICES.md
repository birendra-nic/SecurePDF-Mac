# Third-party software

This source preview preserves vendored pypdf's BSD-3-Clause license at engine/vendor/pypdf/LICENSE. Its vendoring manifest records version 6.10.0 and per-file hashes. The remaining original SecurePDF code is subject to the scope in NOTICE.md.

The offline app additionally contains Python, native libraries, Office, OCR models and fonts. Its first-party AGPL declaration does not change their terms. The exact runtime component inventory and notice-hash list must travel with the binary release. A package metadata license label alone does not establish compliance.

| Component | Observed terms or source | Preparation status |
| --- | --- | --- |
| pdf2docx 0.5.13 | MIT declared in shipped metadata | Notice retained in installed runtime |
| PyMuPDF 2.1 and MuPDF | AGPL/commercial dual licensing declared | Open-source route selected, matching sources still needed |
| pymupdf4llm/layout 2.1 | Companion package metadata has no license field | Review the shipped distribution and its relationship to PyMuPDF |
| LibreOffice and embedded fonts/components | MPL-2.0 plus version-specific third-party terms | Vendor LICENSE/NOTICE preserved, corresponding-source review open |
| CPython and 19 base dylibs | Python and component-specific licenses | Exact source and notice mapping open |
| Node, qpdf and Tesseract | Component and transitive dependency terms | Native inventory present, matching notices/source review open |
| English/Hindi/OSD models | Exact model checksums recorded | Upstream provenance and terms need confirmation |
| pdfengine workspace, JS and PDFium WASM | Separate workspace code and packaged third-party code | Rights, matching source and complete notices need review |

Do not redistribute system or locally installed Microsoft fonts based solely on their availability on the build Mac. Bundled LibreOffice fonts and generated branding require their own attribution/rights record. No third-party component is relicensed by this document.

The local PDFium WASM exactly matches the external checkout asset. Its installed @embedpdf/pdfium 2.15.0 wrapper LICENSE and LICENSE.pdfium have been retained under LICENSES/third-party for review alongside the pypdf license. This evidence does not establish the complete WASM build provenance or the full JavaScript dependency closure.

The component ledger under docs/open-source records every shipped native binary, package, model and font hash for the Task 28 local candidate, together with unresolved source obligations. It also hashes 217 external workspace source files and the package lock without copying their source into this repository. The full vendor LibreOffice LICENSE and NOTICE remain inside the candidate. The source-only preview does not contain LibreOffice or other runtime binaries.
