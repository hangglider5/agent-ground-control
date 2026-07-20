# Final-package SMAppService smoke — 2026-07-20

## Scope

- Implementation code commit: `4dfac4469492690381183a1e269f270f7c431ffd`
- Installed app:
  `/Applications/Agent Ground Control.app`
- App executable SHA-256:
  `6743a70cad5e557288f992b9b79643612c0cd5e195d12afc21107c8e29803847`
- Daemon SHA-256:
  `017c99da55f9f2b597c21efc63afa5ceb892f4ce67512b4c2a2f4d233b667313`
- LaunchAgent label:
  `io.github.hangglider5.agent-ground-control.agentd`

This Mac had Background Task Management history from earlier development builds, so this is an
installed final-package upgrade smoke, not the still-pending clean-install smoke.

## Upgrade-state recovery

The first registration attempt reused an earlier BTM UUID and did not start the updated helper.
System logs reported that `launchd` could not update the lightweight code requirement, followed
by `Invalid or missing Program/ProgramArguments`. No daemon process or socket was present, so the
registration label alone was not accepted as success.

The user selected **Disable automatic daemon startup**. Verification then found no launchd job,
daemon process, or socket. This follows Apple's recommendation to unregister before
re-registering when a bundled LaunchAgent executable changes.

## Fresh registration proof

The user selected **Enable automatic daemon startup** again. The new registration received a
fresh BTM UUID and passed all of the following checks:

- `launchctl` reported both `state = running` and `job state = running`, with `runs = 1` and no
  prior exit.
- The launchd PID executable vnode resolved exactly to
  `/Applications/Agent Ground Control.app/Contents/Resources/agentd`.
- The Unix socket was owned by the current user, had mode `0600`, and had socket file type.
- The shipped `agentctl status --json` returned schema version 1 and `connected: true`.
- The running daemon SHA-256 matched the second release-gate artifact.

To exclude a packaging-permission false positive, the installed bundle directories were restored
to the DMG's original `0700` modes and the registered helper was restarted. It launched with a
new PID from the same verified executable path, and the CLI remained connected.

## Final unregister proof

The user selected **Disable automatic daemon startup** once more. Final verification found:

- no launchd job for the label;
- no installed `agentd` process;
- no daemon Unix socket;
- shipped CLI exit code 3 (`daemon unavailable`);
- installed executable hashes and original `0700` bundle mode unchanged.

Result: final-package `SMAppService` register, run, controlled restart, and unregister **PASS**.
Developer ID signing/notarization and a no-prior-state clean-install smoke remain separate
release items.
