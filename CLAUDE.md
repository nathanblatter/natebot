# CI/CD

- **Org:** github.com/nathanblatter
- **Runner:** Native macOS GitHub Actions runner on Mac Mini (launchd service at ~/actions-runner)
- **Deploy trigger:** Push to `main` branch
- **Deploy workflow:** `.github/workflows/deploy.yml` — checks out into the runner workspace (`~/actions-runner/_work`), builds with `swift build -c release --scratch-path ~/.natebot-scratch`, copies binary to `~/.local/bin/natebot`, restarts launchd daemon. Never build or clone under `~/Desktop`/`~/Documents` — iCloud Drive evicts files and git/swiftc fail with "Resource deadlock avoided" (EDEADLK on mmap of dataless files).
- **Secrets:** `~/.config/natebot/natebot.json` on host (natebot.json gitignored) — contains Claude API key, passphrase
- **Infrastructure:** Native Swift daemon (not Docker), runs as launchd agent `com.natebot.daemon`
- **Messages in:** `natebot-inbox` (launchd agent `com.natebot.inbox`, log `/tmp/natebot-inbox.log`) holds the Full Disk Access grant; the daemon itself needs none. A change under `natebot-inbox/` or `InboxCore/` makes the deploy replace it, and Nathan must then turn on Full Disk Access for it again: avoid touching them without need.
- **Tests:** `swift test` runs in CI on a hosted Mac before the deploy. On the Mini (Command Line Tools only) add `-Xswiftc -F$F -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L` with `D=/Library/Developer/CommandLineTools/Library/Developer; F=$D/Frameworks; L=$D/usr/lib`.
- **Web API:** every route but `/` needs the token (`chat_token`, or the passphrase without one), checked in one place at the top of `WebRouter.handle` (`WebAccess.allows`). `GET /api/config` blanks the settings in `WebAccess.secrets`; add any new credential there. It listens on 127.0.0.1 and `webui_host` (the Tailscale address), never 0.0.0.0.
