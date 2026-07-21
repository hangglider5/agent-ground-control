# Automated real-capture harness

The shipped app is an `LSUIElement` menu-bar app and intentionally exposes no automation-only
control API. LaunchAgent enablement remains one truthful manual action. The capture session uses
the App's normal accessibility labels while `screencapture` records only reviewed App windows.

## Safety boundary

- Never record the full display.
- Never fall back to a different region when a snapshot does not match expectations.
- Before every clip, create a PNG of the exact region, run the local OCR privacy scan, and inspect
  it for unrelated windows, notifications, usernames, hostnames, paths, emails, credentials, and
  other menu-bar items. OCR passing is necessary but not sufficient.
- Use only the submitted app in `/Applications` and its shipped `agentctl`.
- Keep microphone and system audio disabled. Narration and captions are added in post.
- Outputs are created with directory mode `0700` and file mode `0600`.
- Captures are written as `.partial.mov`, checked with `ffprobe`, and renamed atomically.

## Preflight

```bash
scripts/video/preflight.sh
```

The preflight fails until automatic daemon startup is enabled and the shipped CLI connects.

## Cover the desktop

The recording backdrop is a local, non-interactive desktop-layer window. It covers wallpaper and
desktop icons without reading their content. Hide unrelated regular Apps before capture so the
backdrop remains directly behind Agent Ground Control:

```bash
scripts/video/show-backdrop.sh
scripts/video/hide-backdrop.sh
```

```bash
scripts/video/swift-tool.sh scripts/video/hide-other-apps.swift \
  artifacts/video/hidden-apps.json
scripts/video/swift-tool.sh scripts/video/restore-hidden-apps.swift \
  artifacts/video/hidden-apps.json
```

If the accessory App's existing Inspector does not come forward with `open`, activate only the
installed build by its exact executable path:

```bash
scripts/video/swift-tool.sh scripts/video/activate-installed-app.swift
```

The source SVG and rendered PNG live in `assets/submission/`. The backdrop is defense in depth;
recording must still use a tightly cropped, reviewed region rather than the full display.

## Review and record one region

Coordinates use macOS points. Retina output is normally twice the point dimensions. Example for
the centered 1120×720 Inspector on this 1280×800-point display:

```bash
scripts/video/review-region.sh 60 20 1160 760 artifacts/video/review/inspector.png
scripts/video/record-region.sh --ack-reviewed-region \
  60 20 1160 760 20 artifacts/video/captures/inspector.mov
```

Do not run the recording command until the matching PNG has been visually approved. Menu-bar
popover capture needs its own tightly cropped, reviewed region; never include neighboring status
items. UI and CLI are captured separately and combined side by side during the Remotion edit.

When the installed App exposes a stable CGWindow ID, prefer window-only capture because pixels
outside that window never enter the file. `record-window.sh` fails closed unless the requested ID
belongs to the exact installed bundle ID, executable path, and current process:

```bash
scripts/video/record-window.sh --ack-reviewed-window \
  <window-id> 20 artifacts/video/captures/inspector.mov
```

For the menu-bar popover, first identify and visually review its App-owned window ID, then use the
popover wrapper. It presses only the exact installed App's `AXMenuExtra` element within top-menu-
bar bounds; there is no coordinate or neighboring-status-item fallback:

```bash
scripts/video/record-popover.sh \
  <popover-window-id> 18 artifacts/video/captures/01-menu-popover.mov
```

## Authorized cleanup evidence

`run-cleanup-demo.sh --ack-authorized-demo-orphan-cleanup …` is a destructive, Demo-Lab-only
evidence helper. Run it only after the user
has explicitly authorized that individual cleanup. It fails closed unless the fresh plan contains
exactly one `demo:orphanBrowser:` run, exactly one terminate operation for the installed
`agent-browser`, no blockers, and the current user identity. It confirms once, requires token reuse
to fail with exit code 5, and writes only redacted JSON into a new private directory.

Do not use this helper for ordinary recording, non-Demo findings, or after the authorization has
been consumed. Prefer rendering the already redacted evidence with `render-cli-evidence.swift`.
