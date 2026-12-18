# GitHub publication readiness

AGPL-3.0-or-later was explicitly selected by the project owner. The root license is GNU's verbatim version 3 text with the or-later grant declared in NOTICE.md. The owner requested attribution to Birendra Prasad for original code. The connected GitHub account was read-only verified as birendra-nic. Existing third-party terms remain separate.

Prepare a source-only repository first. The generated local preview has no user PDFs, screenshots, recovery data, signed runtime, DMG or historical project reports. Its manifest records exact source bytes. The source checks workflow uses read-only permissions and a commit-pinned checkout. [Run results](https://github.com/birendra-nic/SecurePDF-Mac/actions/workflows/source-checks.yml).

## Gates before first publication

| Gate | State |
| --- | --- |
| Project license choice | Accepted AGPL-3.0-or-later |
| Named original-code copyright holder | Birendra Prasad, provided by the owner |
| GitHub account | birendra-nic, verified through the connected account |
| Public source repository | https://github.com/birendra-nic/SecurePDF-Mac, created and uploaded with owner authorization |
| Local source scan, ZIP and build tests | See local qualification report |
| External pdfengine ownership and source/license set for full binary release | Unresolved, external code is excluded from the source preview |
| Complete bundled native/model/font source and notice review for binary release | Unresolved, runtime binaries are excluded from the source preview |
| Public DMG signing, notarization, fresh Mac | Pending, separate from source-only publication |

The preparation tools perform no remote changes. The owner separately authorized and completed publication of the reviewed tree. Before publishing, review the exact generated tree and its manifest, confirm the scope of the license, then authorize the destination. Keep the working project private because it includes personal documents and historical evidence.

The existing source-review ZIP is an internal aid. The reviewed source preview is now published with owner authorization. Source CI is not full PDF acceptance. No complete corresponding-source offer is claimed.

## GitHub settings to apply after authorization

The repository was created from the reviewed tree without importing private workspace history. Enable private vulnerability reporting and verify its route. Require review and successful source checks for the default branch. Keep workflow permissions read-only by default and enable secret scanning where the account supports it. Do not store signing credentials or notarization secrets until a separate release workflow is designed. Supply contribution and security guidance included in this preview.

For a binary release, use a release tag, exact source and runtime source sets, reviewed notices, final build manifest, signed/notarized artifact and checksum. Amend the release gates only from actual evidence.

## Primary references

- [GNU AGPL text](https://www.gnu.org/licenses/agpl-3.0.html)
- [PyMuPDF license and copyright](https://pymupdf.readthedocs.io/en/latest/about.html#license-and-copyright)
- [LibreOffice version-specific license guidance](https://www.libreoffice.org/licenses/)
- [GitHub repository licensing](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/licensing-a-repository)
- [GitHub Actions security](https://docs.github.com/en/actions/reference/security/secure-use)
