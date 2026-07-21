# Release checklist

## Distribution

- [x] Release package is assembled transactionally and ad-hoc signatures verify locally.
- [ ] Final app and DMG are signed with Developer ID.
- [ ] Final app and DMG are notarized, stapled, and pass Gatekeeper assessment.
- [ ] Clean-install packaged-app system smoke completed.
- [x] Login Items approval and `SMAppService` register/unregister verified on the final package.

## Product acceptance

- [x] Full warning-as-error release gate passes against the final evaluation distribution snapshot.
- [x] Codex, OpenClaw, and Hermes capability/fallback labels are visible and truthful.
- [x] Demo Lab complete-suite teardown leaves no fixture process, port, socket, or temp root.
- [x] Privacy persistence acceptance and sanitized runtime network evidence pass.
- [x] Initial scan, material-change, popover proxy, idle CPU/RSS, and DMG limits are recorded.
- [x] DMG is below 25 MiB and contains exactly the app plus `/Applications` symlink.

Fresh final-artifact packaged-idle evidence on 2026-07-21 used 300 one-second samples:

- agentd average CPU 0.327000%, combined peak RSS 95,895,552 bytes,
  DMG 3,717,702 bytes (`f523cc65…fe9c`).

## Submission

- [x] English UI and demo captions are prepared.
- [x] Public repository URL is accessible to judges.
- [x] Public YouTube demo URL is final and embedded on the Devpost project page.
- [x] Devpost submission fields are final and the project is marked Submitted.
- [x] `/feedback` returned the Codex Session ID for the core implementation task.

Unchecked Developer ID, notarization, and clean-install items are production-distribution
follow-ups, not claims made for the ad-hoc signed Build Week evaluation build. The public
155.2-second demo is available at <https://youtu.be/-nUVI6abenU>, and Devpost recorded the
OpenAI Build Week submission as Submitted at `2026-07-21T16:54:39Z`. The packaged service
lifecycle completed an installed `SMAppService` register/run/unregister smoke on 2026-07-20; the
detailed evidence is in
[smappservice-smoke-2026-07-20.md](smappservice-smoke-2026-07-20.md). A clean install on a Mac
without prior Background Task Management history remains unchecked.
