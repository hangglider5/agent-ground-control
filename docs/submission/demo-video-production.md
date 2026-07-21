# Three-minute demo video production sheet

Target: **2:45–2:55**, 16:9, 1920×1080, English narration, burned-in English captions, no
music, and no third-party logos. The product demonstration is real macOS capture. Generated
footage is limited to the opening systems metaphor and, only if useful after review, a short
closing bridge.

## Editorial rule

Never use generated footage to depict the app, its findings, terminal output, performance, or
cleanup result. Every product claim must be shown in a real capture from the submitted evaluation
build. Crop or cover unrelated desktop content, account names, hostnames, local paths, task IDs,
notifications, and menu-bar apps before export.

## Master timeline and shots

| Time | Picture | Capture notes |
|---|---|---|
| 0:00–0:14 | VideoZero auxiliary opening | Use generated 2D nodes only; no simulated app UI. Hard-cut from the held title card into the real macOS menu bar. |
| 0:14–0:30 | Real menu-bar popover | Clean desktop background. Show the attention count, runtime list, and **Open Inspector**. |
| 0:30–0:50 | Real Demo Lab | Select **Start simulated suite**. Keep the pointer still while scenarios populate. |
| 0:50–1:18 | Real orphan-browser Inspector | Show classification, process/port ownership evidence, confidence, and provenance. Avoid lingering on generated UUIDs. |
| 1:18–1:40 | Real refusal states | Preview the dirty-worktree cleanup and show that no token is issued; then show Adapter timeout as Unknown/degraded. |
| 1:40–2:12 | Real UI + CLI parity | Place Inspector and Terminal side by side. Run the shipped `agentctl … --dry-run --json`, compare the shared snapshot, resources, blockers, and ordered operations, then confirm once. Do not claim the current UI exposes IDs that are only visible in CLI/Receipts. |
| 2:12–2:30 | Real post-state + receipt | Show the resource gone after post-scan, open the immutable receipt, and briefly show token reuse failing. |
| 2:30–2:45 | English architecture graphic | Animate or pan across App/CLI → private socket → unprivileged daemon → native evidence → graph/rules → safety gate. |
| 2:45–2:55 | Real product end card | Product name, promise, repository URL, “Built with Codex + GPT-5.6”, and “No runtime LLM”. |

## Approved English narration

> Agent interfaces are great at showing tasks and logs. But when several coding agents share one
> Mac, they do not answer the machine-level question: what did those runs leave behind?
>
> Agent Ground Control is a native menu-bar app and CLI for heavy Codex, OpenClaw, and Hermes
> users. It observes same-user processes, loopback ports, LaunchAgents, browser helpers, and Git
> worktrees—without reading conversations.
>
> The built-in Demo Lab needs no agent account or API key. It creates inert but real scenarios for
> an orphan browser, a shared-port conflict, a dirty worktree, and an adapter timeout.
>
> Here, the browser outlived its run. The Inspector shows the actual process identity, loopback
> listener, ownership edges, provenance, and confidence. Classification comes from versioned
> deterministic rules, not generated prose.
>
> Safety is intentionally asymmetric. A dirty worktree blocks cleanup and receives no confirmation
> token. Missing adapter evidence becomes Unknown, never a guessed orphan.
>
> For an eligible finding, every action starts with a fresh preview. The menu-bar app and the
> shipped agentctl CLI display the same canonical plan. Confirmation uses a thirty-second,
> single-use token. The daemon then revalidates process identity, ownership, port state, run state,
> and worktree state before sending graceful SIGTERM.
>
> A post-action scan proves the resource is gone, and an immutable receipt records every
> precondition and result. Reusing the token fails. Ground Control never uses SIGKILL and never
> deletes files or worktrees.
>
> Underneath, an unprivileged daemon serves the app and CLI over a private Unix socket. Native
> observers and identity-only adapters feed a provenance-bearing ownership graph, deterministic
> rules, and one safety gate. There is no root helper, cloud backend, analytics upload, runtime LLM,
> or non-loopback traffic.
>
> Codex with GPT-5.6 helped research the supported agent interfaces, refine this architecture,
> implement it test-first with subagents, run independent reviews, profile the daemon, and turn
> packaging failures into release tests. The shipped tool stays classical: native, deterministic,
> local-first, and just 3.7 megabytes.

## Real-capture checklist

- Use `scripts/video/preflight.sh` and the fail-closed harness in `scripts/video/README.md`.
  Automatic capture keeps one truthful manual action: enable the daemon, then open the menu-bar
  popover once. Codex can drive the visible Inspector after that.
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

- Edit master: `dist/video/agent-ground-control-voiceover-master-normalized.wav`
- Timed captions: `dist/video/agent-ground-control-en.srt`
- Duration: 155.193479 seconds
- Loudness: -16.0 LUFS integrated; -3.2 dBFS true peak
- SHA-256: `e33e1bc1137793a81b860978a3dd940f50a0bb5546fb1dcf20f6dfb16c98b669`

The duration fits the 2:45–2:55 edit when narration begins over the VideoZero opening and the
final title card holds after the last spoken line. If the voice sounds less credible than a clean
human read in the rough cut, replace it; do not mix two narrator identities. A stock presenter is
not required and should not be added.

### English video graphics

- Architecture: `assets/design/agent-ground-control/architecture-en-video.png` (1600×900)
- Editable architecture source: `assets/design/agent-ground-control/architecture-en-video.html`
- End card: `assets/submission/video-end-card.png` (1600×900)
- Editable end-card source: `assets/submission/video-end-card.html`

## Export acceptance

- H.264 MP4, 1920×1080, 30 or 60 fps, stereo AAC.
- Peak audio below 0 dBFS; narration consistently intelligible on laptop speakers.
- No frame reveals private paths, email addresses, usernames, hostnames, notifications, secrets,
  unrelated repository content, or third-party copyrighted material.
- Product name, repository URL, and final call to test the GitHub Release remain on screen for at
  least two seconds.
