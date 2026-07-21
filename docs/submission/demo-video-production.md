# Three-minute demo video production sheet

Final master: **2:35.200**, 16:9, 1920×1080, 30 fps, English narration, burned-in English captions, no
music, and no third-party logos. The product demonstration is real macOS capture. Generated
footage is limited to the opening systems metaphor and, only if useful after review, a short
closing bridge.

## Editorial rule

Never use generated footage to depict the app, its findings, performance, or cleanup result.
Product behavior must come from a real capture of the submitted evaluation build. CLI evidence
cards may be deterministically rendered only from actual, redacted output produced by that
build; label them as rendered evidence rather than Terminal capture. Crop or cover unrelated
desktop content, account names, hostnames, local paths, task IDs, notifications, and menu-bar
apps before export.

## Master timeline and shots

| Time | Picture | Capture notes |
|---|---|---|
| 0:00.000–0:13.267 | Systems-metaphor opening | Restrained 2D nodes only; no simulated app UI. Hard-cut into the real macOS menu bar. |
| 0:13.267–0:30.867 | Real menu-bar popover | Window-only capture. Show the attention count, runtime list, and **Open Inspector** without exposing neighboring menu-bar items. |
| 0:30.867–0:44.500 | Real Demo Lab | Select **Start simulated suite**. Keep the pointer still while scenarios populate. |
| 0:44.500–0:56.567 | Real orphan-browser Inspector | Show classification, process/port ownership evidence, confidence, and provenance. Avoid lingering on generated UUIDs. |
| 0:56.567–0:59.400 | Real Dirty-worktree finding | Show the real Inspector state and the `Dirty` worktree label. |
| 0:59.400–1:03.900 | Rendered refusal evidence | Show whitelisted fields from the installed CLI's blocked dry-run: `dirty_worktree`, no token, and no mutation. |
| 1:03.900–1:08.233 | Real degraded adapter state | Show Adapter timeout as Unknown/degraded, never a guessed orphan. |
| 1:08.233–1:18.200 | Rendered shipped-CLI preview | Transparently show a deterministic card sourced from redacted output of the installed `agentctl … --dry-run --json`; the raw token expired without confirmation. |
| 1:18.200–1:30.400 | Rendered prior-cleanup evidence | Show a card sourced from the existing receipt and the recorded CLI reuse result of the one explicitly authorized Demo Lab cleanup. |
| 1:30.400–1:39.900 | Real post-state + receipt | Show the immutable successful receipt and post-action snapshot. |
| 1:39.900–1:46.167 | Recorded stale-token result | Return to the labeled evidence card for `stale_confirmation` / exit 5. |
| 1:46.167–2:08.767 | English architecture graphic | Show App/CLI → private socket → unprivileged daemon → native evidence → graph/rules → safety gate. |
| 2:08.767–2:26.200 | Codex build process | Show the truthful research, implementation, independent-review, and verification summary card. |
| 2:26.200–2:35.200 | Product end card | Product name, promise, repository URL, “Built with Codex + GPT-5.6”, and “No runtime LLM”. |

## Approved English narration

> Agent interfaces are great at showing tasks and logs. But when several coding agents share one
> Mac, what did those runs leave behind?
>
> Agent Ground Control is a native menu-bar app and CLI for heavy Codex, OpenClaw, and Hermes
> users. It observes same-user processes, loopback ports, LaunchAgents, browser helpers, and Git
> worktrees—without reading conversations.
>
> The built-in Demo Lab needs no agent account or API key. It creates inert but real scenarios.
> An orphan browser, a shared-port conflict, a dirty worktree, and an adapter timeout.
>
> Here, the browser outlived its run. The Inspector shows its process identity, loopback
> listener, ownership edges, provenance, and confidence. Classification comes from versioned
> deterministic rules, not generated prose.
>
> Safety is intentionally asymmetric. A dirty worktree blocks cleanup and receives no confirmation
> token. Missing adapter evidence becomes Unknown, never a guessed orphan.
>
> For an eligible finding, every action starts with a fresh preview. The shipped agentctl CLI
> exposes the canonical daemon plan used by the app. Confirmation uses a thirty-second,
> single-use token. The daemon revalidates process identity, ownership, port state, run state,
> and worktree state before graceful SIGTERM.
>
> A post-action scan proves the resource is gone. An immutable receipt records the precondition
> outcome, operation result, and post-action snapshot. Reusing the token fails.
> Ground Control never uses SIGKILL and never deletes files or worktrees.
>
> Underneath, an unprivileged daemon serves the app and CLI over a private Unix socket. Native
> observers and identity-only adapters feed a provenance-bearing ownership graph, deterministic
> rules, and one safety gate. Ground Control uses no root helper, cloud backend, analytics upload,
> runtime LLM, or non-loopback network connection.
>
> Codex with GPT-5.6 helped research the supported agent interfaces, refine this architecture,
> implement it test-first with subagents, run independent reviews, profile the daemon, and turn
> packaging failures into release tests. The shipped tool stays classical: native, deterministic,
> local-first, and just 3.7 megabytes.

## Real-capture checklist

- Use `scripts/video/preflight.sh` and the fail-closed harness in `scripts/video/README.md`.
  LaunchAgent enablement remains a truthful manual action. The menu-bar popover automation is
  restricted to the installed App's exact bundle ID, executable path, AX menu-extra role, and
  top-menu-bar bounds; window-only capture separately verifies owner PID before recording.
- Before every clip, run `scripts/video/review-region.sh` for the exact capture region. The local
  Vision OCR scan must pass and the resulting PNG must also pass visual privacy review.
- Use the submitted DMG's exact App and shipped `agentctl`, not `.build` products.
- Set display scaling so the Inspector text remains readable after 1080p export.
- Hide the Dock and unrelated menu-bar items; use a neutral wallpaper.
- Turn off notifications, messaging apps, password managers, and browser account chrome.
- Use a fresh terminal profile with no prior command history, username, hostname, or local path in
  the visible frame.
- Start with the LaunchAgent enabled and connected; end by stopping Demo Lab and disabling it.
- Capture each action with two seconds of handle before and after for editing.
- Verify the final video is public on YouTube, has audible English narration, captions, and a
  runtime below three minutes.

## Generated auxiliary footage

### VideoZero

Prompt/project ID: `9d6bf93c-efa4-405c-80e7-5dba7b01cd8d`

The requested 14-second opening uses only restrained vector nodes and the sequence “task ended →
resources remained → evidence graph → safety gate → product promise.” It intentionally contains
no fake UI, terminal output, metrics, logos, or generated audio.

### HeyGen narration asset

The approved narration was synthesized as a voice-only WAV with the understated **Smooth Dev**
English voice. No avatar or generated product UI is used.

- Edit master: `artifacts/video/agent-ground-control-voiceover-master-normalized.wav`
- Timed captions: `artifacts/video/agent-ground-control-en.srt`
- Duration: 155.088979 seconds
- Loudness: -16.0 LUFS integrated; -4.4 dBFS true peak
- SHA-256: `ede9a94c8f2a9269213b644ea5773eff236eb85344eed4f0b0ce9a4e731ab4e8`

The duration fits the 2:35–2:40 edit when narration begins over the VideoZero opening and the
final title card holds after the last spoken line. If the voice sounds less credible than a clean
human read in the rough cut, replace it; do not mix two narrator identities. A stock presenter is
not required and should not be added.

### English video graphics

- Architecture: `assets/design/agent-ground-control/architecture-en-video.png` (1600×900)
- Editable architecture source: `assets/design/agent-ground-control/architecture-en-video.html`
- End card: `assets/submission/video-end-card.png` (1600×900)
- Editable end-card source: `assets/submission/video-end-card.html`
- Codex build-process card: `assets/submission/video-codex-build.png` (1600×900)

## Final master and verification

- Video: `artifacts/video/agent-ground-control-demo-captioned-v7.mp4`
- Format: H.264 High, 1920×1080, 30 fps, AAC 48 kHz stereo
- Exact length: 4,656 frames / 155.200 seconds
- File size: 8,153,314 bytes
- SHA-256: `b770d26d995c4cfea46aa9901b4a8abc54ac9c5814c7dc2b48411b1fdf059f75`
- Integrated loudness: -16.0 LUFS; true peak: -3.8 dBTP; LRA: 2.6 LU
- Privacy: the final contact sheet passed local Vision OCR (`65` recognized lines) and visual review
- Review sheet: `artifacts/video/review/final-v7-contact-sheet.png`

## Export acceptance

- H.264 MP4, 1920×1080, 30 or 60 fps, stereo AAC.
- Peak audio below 0 dBFS; narration consistently intelligible on laptop speakers.
- No frame reveals private paths, email addresses, usernames, hostnames, notifications, secrets,
  unrelated repository content, or third-party copyrighted material.
- Product name, repository URL, and final call to test the GitHub Release remain on screen for at
  least two seconds.
