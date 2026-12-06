# File Sorter

Automatically organize your Downloads, Desktop, or any folder on your Mac. Choose which file extensions to look for and where those files should go. For example, send JPGs and PNGs to Pictures and PDFs with “invoice” in the filename to an Invoices folder.

**[Download File Sorter](https://github.com/vimalnaugain/file-sorter/releases/latest)** · macOS 14 or later · Apple silicon

File sorting runs locally on your Mac with no limits on rules, source folders, or files processed.

## Install and sort your first files

1. Open the latest release and download **File-Sorter-macOS.zip** under **Assets**.
2. Unzip it, move **File Sorter.app** to **Applications**, and open it. Allow folder access if macOS asks.
3. Click **Add Folder…** and select **Downloads**.
4. Click **Add Rule…**, enter `jpg, png` in the extensions field, leave the filename field blank, and choose your **Pictures** folder.
5. Click **Run** to review the files already in Downloads. Click **Move Files** to confirm.

With **Sort new files automatically** enabled, new matching files move while the app is running. Close the main window and File Sorter stays in the menu bar. Turn on **Settings → Open at login** to start it when you sign in.

The current download is locally signed and has not been notarized by Apple.

## Make rules work for you

| If you want to… | Do this |
| --- | --- |
| Send several file types to the same folder | Enter comma-separated extensions, such as `jpg, png`, in one rule. |
| Send invoices somewhere special | Enter `pdf` and set **Filename contains** to `invoice`. A matching filename rule takes priority over a rule for all PDFs. |
| Sort the Desktop too | Click **Add Folder…** again. Each source folder has its own rules. |
| Find a file that moved | Open **Recent Moves** to see its destination. You can undo the move if the file is unchanged and the original filename is available. |
| Keep both files with the same name | File Sorter adds a number to the incoming file when the destination already has that name. |

File Sorter processes files directly inside the selected source folder. It leaves files in subfolders where they are.

## Back up rules and check for updates

- **Move rules to another Mac.** Use **Settings → Export Rules…**, then **Import Rules…** on the new Mac. File Sorter maps paths inside your old home folder to the new one and asks you to choose a replacement when a folder is missing. Import replaces the current rules and source folders after confirmation.
- **Keep File Sorter up to date.** Use **Settings → Update App** to check manually. The app also checks at launch and every six hours while running. If your copy asks for a GitHub release repository, enter `vimalnaugain/file-sorter` and click **Save**.

Found a bug or have an idea? [Open an issue](https://github.com/vimalnaugain/file-sorter/issues/new). For a sorting problem, include your macOS version, your rule, and what you expected to happen.

## Build from source

With the Xcode command-line tools installed on macOS, run:

```sh
bash build.sh
```

The script builds for your Mac’s architecture, signs the app locally, and runs the automated checks. The app is saved at `build/File Sorter.app`.

<details>
<summary>Publish a release</summary>

Use the latest version and build number for the release you’re preparing:

```sh
FILE_SORTER_GITHUB_REPOSITORY=vimalnaugain/file-sorter \
FILE_SORTER_VERSION=1.2.0 FILE_SORTER_BUILD_NUMBER=3 bash build.sh
ditto -c -k --keepParent "build/File Sorter.app" File-Sorter-macOS.zip
```

Publish a regular GitHub release tagged with the matching version, such as `v1.2.0`, and attach `File-Sorter-macOS.zip` as an asset. For a signed public build, set `FILE_SORTER_SIGN_IDENTITY` to your Developer ID Application identity and notarize the app before creating the ZIP. The updater uses the published ZIP and its SHA-256 digest.

</details>
