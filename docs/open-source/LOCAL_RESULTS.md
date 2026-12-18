# Local publication qualification

The source-only preview includes original Swift and adapter source, pypdf with its retained license, build and packaging scripts, 21 script tests, one native smoke test, GitHub templates, a read-only CI workflow and curated documentation. Full development tests and PDFs are excluded, and Package.swift is retained unchanged. The app/engine source bytes are copied unchanged. AGPL-3.0-or-later was chosen by the owner, who requested attribution to Birendra Prasad. Public GitHub username birendra-nic was verified through the connected account. No private account email is included.

## Executed checks

- PASS 21 script tests, zero failures, with a second run from the exported source tree.
- PASS Swift build from the initial source preview, and 1 native smoke test, zero failures. The final source has identical Swift files and package manifest. Documentation, provenance and exporter safety improvements followed that build.
- PASS exact file-hash and archive integrity verification, with no PDFs, test outputs, runtime binaries or personal data detected by the implemented scanner. The scanner uses conservative patterns for known secret and path forms. It cannot prove absence of every possible secret.
- PASS the Task 28 binary inventory was read and rehashed for 510 native files, 20 Python distributions, 129 fonts, 3 OCR models and 55 resource notice hashes. The PDFium asset matched the installed external checkout, and its wrapper/PDFium notices are retained. The external checkout has no root license declaration. It is excluded from the source preview.
- PASS the earlier source-review scanner's missing alternation between volume paths and private-key markers was repaired. Tests now verify a private key is caught without any directory prefix.
- NOT RUN full processing/conversion/GUI regression and complete binary corresponding-source qualification. [Hosted source checks](https://github.com/birendra-nic/SecurePDF-Mac/actions/workflows/source-checks.yml) report separately. This task changes packaging/publication tooling and documentation only.

## Remaining review

The runtime ledger lists unresolved matching-source and licensing work for the shipped binary, including third-party native/model/font inputs and the optional external workspace. No root license choice automatically resolves those obligations. Source preview and binary publication are distinct decisions.

After local qualification, the owner authorized birendra-nic/SecurePDF-Mac as a public source repository. A separate upload tree was initialized, committed and pushed. The private development workspace was not imported. The generated workflow has no release upload or signing secrets.

## Reproduce

```sh
PYTHONPATH=scripts python3 -B -m unittest discover -s scripts/tests -v
python3 -B scripts/prepare-github.py --output build/publication/new-review
swift test --package-path build/publication/new-review/native/macos --filter PublicationSmokeTests
```

Use an unused output name. Private development evidence and the actual local test logs remain outside the exported tree.
