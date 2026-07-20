# Final-package SMAppService smoke — 2026-07-20

## Scope

- Final distribution commit: `db33b8056bd740ada9c15dd06548ae3c00d09dd0`
- Runtime implementation commit: `4dfac4469492690381183a1e269f270f7c431ffd`
- Installed app:
  `/Applications/Agent Ground Control.app`
- App executable SHA-256:
  `7ba8d6fb74eb9cf0ed5e834e25461a16efd08aaba59f62a64098d841e2e23dc7`
- Daemon SHA-256:
  `30d00fa6e47f19b9b2a19052c65592378b915c9153f74c607fbc25f50bd33ce8`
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

## Root-cause isolation

The user selected **Enable automatic daemon startup** again. The new registration received a
fresh BTM UUID and passed all of the following checks:

- `launchctl` reported both `state = running` and `job state = running`, with `runs = 1` and no
  prior exit.
- The launchd PID executable vnode resolved exactly to
  `/Applications/Agent Ground Control.app/Contents/Resources/agentd`.
- The Unix socket was owned by the current user, had mode `0600`, and had socket file type.
- The shipped `agentctl status --json` returned schema version 1 and `connected: true`.
- The running daemon SHA-256 matched the second release-gate artifact.

To exclude a packaging-permission false positive, the then-current bundle directories were set to
`0700` and the registered helper was restarted. It launched with a new PID from the same verified
executable path, and the CLI remained connected. This proved that stale BTM/LWCR state—not mode—
caused the launch failure.

An independent distribution review then identified `0700` as a separate multi-user packaging
defect. Commit `db33b80` fixed public artifact modes to `0755` for directories/executables and
`0644` for ordinary files. Two complete release gates verified both the raw App and mounted DMG.

## Exact final-distribution proof

The `db33b80` package was installed with its emitted public modes and the user selected
**Enable automatic daemon startup**. A new BTM UUID was created and:

- `launchctl` reported `state = running`, `job state = running`, `runs = 1`, and no prior exit;
- the helper executable vnode resolved exactly to the installed `/Applications` path;
- the Unix socket was current-user owned with mode `0600`;
- shipped `agentctl status --json` returned schema version 1 and `connected: true`;
- the installed App and daemon hashes matched the second `db33b80` release-gate artifact;
- the App directory, Info plist, and daemon modes were `0755`, `0644`, and `0755`.

## Final unregister proof

The user selected **Disable automatic daemon startup** once more. Final verification found:

- no launchd job for the label;
- no installed `agentd` process;
- no daemon Unix socket;
- shipped CLI exit code 3 (`daemon unavailable`);
- installed executable hashes and final public distribution modes unchanged.

Result: exact-final-package `SMAppService` register, run, and unregister **PASS**. Developer ID
signing/notarization and a no-prior-state clean-install smoke remain separate release items.
