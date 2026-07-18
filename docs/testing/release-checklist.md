# Release checklist

## Distribution

- [x] Release package is assembled transactionally and ad-hoc signatures verify locally.
- [ ] Final app and DMG are signed with Developer ID.
- [ ] Final app and DMG are notarized, stapled, and pass Gatekeeper assessment.
- [ ] Clean-install packaged-app system smoke completed.
- [ ] Login Items approval and `SMAppService` register/unregister verified on the final package.

## Product acceptance

- [x] Full warning-as-error release gate passes twice from the final Task 12 source state.
- [x] Codex, OpenClaw, and Hermes capability/fallback labels are visible and truthful.
- [x] Demo Lab complete-suite teardown leaves no fixture process, port, socket, or temp root.
- [x] Privacy persistence acceptance and sanitized runtime network evidence pass.
- [x] Initial scan, material-change, popover proxy, idle CPU/RSS, and DMG limits are recorded.
- [x] DMG is below 25 MiB and contains exactly the app plus `/Applications` symlink.

## Submission

- [x] English UI and demo captions are prepared.
- [ ] Public repository URL is accessible to judges.
- [ ] Devpost submission links, screenshots, and video URL are final.
- [ ] `/feedback` has returned the Codex Session ID for the core implementation task.

Unchecked items are release blockers. In particular, the interrupted local UI automation did not
prove `SMAppService` registration and is not counted as a pass.
