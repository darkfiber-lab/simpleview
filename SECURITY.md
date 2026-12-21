# Security Policy

## Supported Versions

Only the latest release receives security fixes. Please update to the latest version from the [releases page](https://github.com/darkfiber-lab/simpleview/releases) before reporting.

## Reporting a Vulnerability

**Please do not report security issues in public issues, pull requests or discussions.**

Report them privately through GitHub instead:

1. Open the repository's **Security** tab.
2. Click **Report a vulnerability**.
3. Describe the issue: version, macOS version, steps to reproduce (a sample file if a specific image or video triggers it), and the impact you expect.

Only the maintainer can see the report. You will get an acknowledgement when the report has been reviewed. Fixes are released as a new version; please give users time to update before disclosing details publicly.

## Scope

SimpleView decodes images with Apple's ImageIO and plays video with AVFoundation; bugs inside those system frameworks should be reported to Apple. Issues in how SimpleView uses them (file handling, the optional ffmpeg conversion, moving files to the Trash) are in scope.

## Verifying Releases

Every release includes `SHA256SUMS.txt` and a signed build provenance attestation. See "Download" in the [README](README.md).
