# DeckShell

I never found an SSH client for the Mac that I was happy with, so I wrote DeckShell. If you feel the same and happen to come across this repository, give it a try.

I only use SSH and SFTP myself, so the FTP and RDP features may well have problems. If you would like to make the app look nicer or do more, contributions are very welcome: open an issue or send a pull request.

A lightweight, native macOS workbench for remote work: an SSH terminal, SFTP / FTP file transfer and RDP desktops, in one window with tabs.

- **SSH**: one login; the terminal and an SFTP browser can be open at the same time. Password and private-key sign-in.
- **SFTP / FTP**: remote files next to a local folder in a window of their own. Drag between the two to upload and download, or drag from the Finder. New folder, rename, permissions and delete, with a transfer queue that shows progress and speed.
- **RDP**: remote desktop through FreeRDP 3, with the Command key mapped to Ctrl or Win.

## Requirements

- macOS 14 or later
- Xcode or the Command Line Tools (Swift 5.9 or later)

No Homebrew and no Xcode project are needed.

## Build

```bash
./build.sh
```

The first run downloads and builds the dependencies into the project's `Vendor/` folder (CMake, OpenSSL, FreeRDP, SwiftTerm, Citadel). Later runs reuse them. It produces:

- `build/DeckShell.app`: ready to run
- `build/DeckShell.dmg`: a disk image

By default both Apple silicon and Intel are built. To build one of them:

```bash
./build.sh arm64
```

```bash
./build.sh x86_64
```

The app is signed locally and not notarized. If macOS refuses to open it, right-click the app in the Finder and choose Open.

The key is kept in the Keychain, which recognizes an app by its signature. So that it does not ask for the Keychain password after every rebuild, create a self-signed code-signing certificate once per Mac: in Keychain Access choose Certificate Assistant → Create a Certificate, name it `DeckShell Signing`, make it a self-signed root certificate of type Code Signing, then set its Code Signing trust to Always Trust. `build.sh` picks it up automatically. Without it the app still works, and macOS asks once after each rebuild.

## Clean up

```bash
./cleanup.sh
```

This removes the build output and caches and keeps the dependencies. `./cleanup.sh --all` also removes the dependencies in `Vendor/`, so the next build starts from scratch. `--dry-run` only shows what would be removed.

## License

DeckShell is released under the [Apache License 2.0](LICENSE). The licenses of its third-party dependencies are listed in [ThirdPartyNotices.md](ThirdPartyNotices.md).
