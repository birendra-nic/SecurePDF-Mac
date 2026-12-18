# Source and build inputs

The native preview builds with Swift Package Manager. The source preview retains the original Package.swift and includes a small publication smoke test in its test target. Development tests and PDFs are excluded from this export. No application, engine algorithm or vendored parser is rewritten during export.

For the editor, run the README build commands. For full offline packaging, provide validated local inputs before starting. The packaging script does not install dependencies.

| Input | Current local qualification | Source and rights work |
| --- | --- | --- |
| CPython | 3.14 runtime with selected stdlib extensions | Match exact source, native library versions and build flags |
| Artifex environment | 20 installed distributions with package metadata and shipped licenses | Retain matching package source distributions and hashes, not only version pins |
| LibreOffice | Local vendor DMG, arm64, SHA-256 9f24fe83ab1ed5c95eb3df580119f32932f713e577feeac02bf619fb00749b55 | Match vendor source, modifications and embedded components including fonts |
| qpdf, Tesseract, Node and linked libraries | Included in native and runtime inventory | Collect notices and exact corresponding source where required |
| English/Hindi OCR data | Model checksums in runtime inventory | Verify upstream model identity and license against exact bytes |
| Optional pdfengine DOCX/WASM | Included in the tested development input | Owner authorization for workspace code and matching JS/PDFium notices/source |

The current developer tooling expects a local base runtime under build/runtime-bundled and an explicit Artifex Python interpreter. Review scripts/runtime-poc.py before use. It was developed for a locally provisioned Mac and references an external web source for OCR assets. It is not a clean-machine bootstrap script. No reproducible full binary build is claimed yet.

```sh
export SECUREPDF_PDF2DOCX_PYTHON="$PWD/build/pdf2docx-trial/bin/python"
export SECUREPDF_PDFENGINE_SOURCE="/path/to/authorized/pdfengine"
python3 scripts/build-dev.py --release --verification-name SourcePreview
python3 scripts/package-offline.py --source-app build/SecurePDF-Verification-SourcePreview.app \
  --libreoffice "/path/to/verified/LibreOffice.app" --output build/new/SecurePDF.app
```

The optional paths must refer to existing qualified inputs. Sources, license text, signing and artifact qualification must be associated with the same release version. Do not use the historical development DMG as the binary for this new source preview. Its source manifest predates the new license and publication tooling.

The bundled Python version list is in runtime-versions.txt. It records installed package versions only. COMPONENT_SOURCE_LEDGER.json binds the binary inventory, model/font hashes, 55 notice hashes and external source observations to the Task 28 DMG. Package wheels and their hashes have not been reconstructed or downloaded. The PDFium notices are preserved under LICENSES/third-party because its local source asset matched the packaged WASM exactly.
