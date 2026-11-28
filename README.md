<img src="docs/icon.png" alt="" width="96" height="96">

# Sentlu for macOS

Sentlu connects to your mailbox at [workspace.sentlu.com](https://workspace.sentlu.com). Choose **Sentlu Workspace** and enter the email address you use to sign in to Workspace, even if your mailbox has a different domain. Use your Workspace password or generate an app password in Workspace settings. If your account requires two-factor authentication, the app will ask for your code.

The app keeps recent mail on your Mac. You can search saved messages and write drafts offline. Queued changes sync when the server is available again. Mail is stored in `~/Library/Application Support/Sentlu`. Account credentials are stored in the macOS Keychain.

## Install

Download [Sentlu.dmg](https://github.com/burakereno/sentlu-macos/releases/latest/download/Sentlu.dmg), open it and drag Sentlu into Applications. Sentlu runs on Apple silicon and Intel Macs with macOS 15.3 or later.

The app checks GitHub Releases for updates. To check manually, open **Settings → Version → Check for Updates**.

## Run locally

You need macOS 15.3 or later, Xcode 16 or later and stable Rust with Cargo. From the root of this repository, run:

```sh
./script/build_and_run.sh
```

The script applies Sentlu's patches to the pinned mail engine, builds it for this Mac and opens Sentlu Dev. This copy uses its own Keychain entries and keeps mail in `~/Library/Application Support/Sentlu Dev`. Pass `--build` to build the app or `--test-core` to run the engine tests. The app is in `DerivedData/Build/Products/Debug/`. After the first build you can also open `Mailflare.xcodeproj` and run the `Mailflare` scheme in Xcode.

To test sending and receiving on this Mac, run `./script/build_and_run.sh --test-mail`. It uses two temporary accounts, a local SMTP server and the Workspace checkout at `../sentlu-workspace`. Install that checkout’s Node dependencies first. Set `SENTLU_WORKSPACE_DIR` if it lives elsewhere.

For a self-hosted or local Workspace, choose **Other mail server**, select **JMAP** and enter its URL. Use HTTPS for a remote server.

## Upstream projects

The Mac app is adapted from [Mailflare for macOS](https://github.com/hieunc229/mailflare-macos). Its license is [GNU AGPL v3](LICENSE). The shared [mailflare-core](https://github.com/hieunc229/mailflare-core) engine is pinned as a Git submodule in `vendor/mailflare-core`. That revision carries no license file.

While Sentlu is open, a Workspace server with live updates tells the app when new mail arrives. After your Mac wakes or reconnects, Sentlu checks for changes it missed. For accounts without live updates, it checks periodically. The app loads older mail as you scroll and downloads message bodies as you open them.

Outlook browser sign-in requires a Microsoft Entra app registration for Sentlu. Set `MAILFLARE_OAUTH_MICROSOFT_CLIENT_ID` at build time and register the redirect URI `msauth.com.sentlu.macos://auth`.
