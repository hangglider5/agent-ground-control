# Release checklist

## Distribution

- [x] Release package is assembled transactionally and ad-hoc signatures verify locally.
- [ ] Final app and DMG are signed with Developer ID.
- [ ] Final app and DMG are notarized, stapled, and pass Gatekeeper assessment.
- [ ] Clean-install packaged-app system smoke completed.
- [x] Login Items approval and `SMAppService` register/unregister verified on the final package.

## Product acceptance

- [x] Full warning-as-error release gate passes twice against the final evaluation distribution snapshot.
- [x] Codex, OpenClaw, and Hermes capability/fallback labels are visible and truthful.
- [x] Demo Lab complete-suite teardown leaves no fixture process, port, socket, or temp root.
- [x] Privacy persistence acceptance and sanitized runtime network evidence pass.
- [x] Initial scan, material-change, popover proxy, idle CPU/RSS, and DMG limits are recorded.
- [x] DMG is below 25 MiB and contains exactly the app plus `/Applications` symlink.

Fresh packaged-idle evidence on 2026-07-20 used 300 one-second samples per run:

- Pass 1: agentd average CPU 0.374333%, combined peak RSS 96,796,672 bytes,
  DMG 3,708,912 bytes (`b49de38a…87019`).
- Pass 2: agentd average CPU 0.385667%, combined peak RSS 99,811,328 bytes,
  DMG 3,708,923 bytes (`83d621ce…14d0b`).

## Submission

- [x] English UI and demo captions are prepared.
- [ ] Public repository URL is accessible to judges.
- [ ] Devpost submission links, screenshots, and video URL are final.
- [ ] `/feedback` has returned the Codex Session ID for the core implementation task.

Unchecked Developer ID, notarization, and clean-install items are production-distribution
follow-ups, not claims made for the ad-hoc signed Build Week evaluation build. The public
repository, Devpost assets, and `/feedback` Session ID remain submission blockers. The final
package completed an installed `SMAppService` register/run/unregister smoke on 2026-07-20; the
detailed evidence is in
[smappservice-smoke-2026-07-20.md](smappservice-smoke-2026-07-20.md). A clean install on a Mac
without prior Background Task Management history remains unchecked.
