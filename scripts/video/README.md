# Automated real-capture harness

The shipped app is an `LSUIElement` menu-bar app and intentionally exposes no automation-only
control API. Recording therefore keeps one truthful manual action: enable the daemon, then open
the Agent Ground Control popover once. After the Inspector is visible, the capture session can use
its normal accessibility labels while `screencapture` records fixed, reviewed regions.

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
desktop icons without obscuring normal App windows or reading any desktop content:

```bash
scripts/video/show-backdrop.sh
scripts/video/hide-backdrop.sh
```

The source SVG and rendered PNG live in `assets/submission/`. The backdrop is defense in depth;
recording must still use a tightly cropped, reviewed region rather than the full display.

## Review and record one region

Coordinates use macOS points. Retina output is normally twice the point dimensions. Example for
the centered 1120×720 Inspector on this 1280×800-point display:

```bash
scripts/video/review-region.sh 60 20 1160 760 dist/video/review/inspector.png
scripts/video/record-region.sh --ack-reviewed-region \
  60 20 1160 760 20 dist/video/captures/inspector.mov
```

Do not run the recording command until the matching PNG has been visually approved. Menu-bar
popover capture needs its own tightly cropped, reviewed region; never include neighboring status
items. UI and CLI are captured separately and combined side by side during the Remotion edit.
