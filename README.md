# File Sorter

Native macOS utility for sorting files by extension and an optional filename keyword. Each source folder has its own rules. A matching keyword rule takes precedence over an extension-only rule. If several keyword rules match, File Sorter uses the first one in the list.

Click **Run** for a preview of matching files in the selected source. Confirm **Move Files** to sort the previewed files. The automatic sorter handles new or changed files while File Sorter is running, including after its window is closed. **Recent Moves** shows destinations and can undo a move if the original filename is still available and the moved file is intact.

## Build

On macOS with the Xcode command-line tools installed:

```sh
bash build.sh
```

This builds for the host architecture, signs locally, and runs the file sorting, Undo, preview, rules backup, and update tests. The app is at `build/File Sorter.app`. The app requires macOS 14 or later. Move it to Applications to use it as an installed app and enable **Settings → Open at login** if desired.

## Publish a GitHub release

Build with this repository embedded so new installations check its release feed automatically:

```sh
FILE_SORTER_GITHUB_REPOSITORY=vimalnaugain/file-sorter \
FILE_SORTER_VERSION=1.2.0 FILE_SORTER_BUILD_NUMBER=3 bash build.sh
ditto -c -k --keepParent "build/File Sorter.app" File-Sorter-macOS.zip
```

Publish a regular GitHub release tagged `v1.2.0` and attach `File-Sorter-macOS.zip` as a release asset. Increase the version and build number for subsequent releases. For public distribution, use a Developer ID Application identity through `FILE_SORTER_SIGN_IDENTITY` and notarize the app before creating the release archive.

People using a copy built without an embedded repository can configure it in **Settings → GitHub release repository**. File Sorter checks at startup and every six hours while running. The update button uses the published GitHub asset and its SHA-256 digest, verifies the downloaded bundle and version, swaps it into place, and reopens the app. Drafts, prereleases, and GitHub’s automatically generated source archives are excluded.

## Move rules to another Mac

Use **Settings → Export Rules…** and import the JSON on the new Mac. Paths inside the exporting user’s home folder are mapped to the new home folder. File Sorter asks for replacements when a folder is missing. Import replaces existing sources and rules after confirmation.
