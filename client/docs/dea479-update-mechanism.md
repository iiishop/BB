# DEA-479 update mechanism and integration contract

Scope: issue revision 3 (same product body as scope v1), baseline
`e5ee59d3c9dcdb8dd64987c1ad5e6c76943b8d2d`. Forge owns this mechanism;
Muse owns Flutter UI and Android adapter. No server, DSH, deployment, tag or
release changes. This document is an implementation handoff, not device PASS.

## Flutter / Android wiring

`updates/update_contract.dart` is the shared protocol. Construct one
`ReleaseUpdateController(installer: ..., cacheDirectory: ...)` in the process
root, outside authentication/server-address stacks. Call `checkOnce()` without
awaiting it on startup. Subscribe to `snapshot` via the controller's
`ChangeNotifier`; settings calls `check()`. Download and installation are
separate explicit user actions (`download()`, then `install()`).

Windows adapter: `WindowsUpdateInstaller()`. Android implements `UpdateInstaller`
in `android_update_installer.dart`. `platformInfo()` returns the actual installed
version/build and precise ABI; no synthetic version. `install(VerifiedUpdate)`
revalidates the file and calls the system installer, returning
`permissionRequired` or `installerOpened`. Permission retry is explicit, after
returning from settings. The shared controller rehashes before every retry.

Use `InstallSafetyGate.instance` for all UI draft/media owners. Set a stable
owner's blocker while unsaved text, pending attachments, or retryable content
exists. Clear only on durable save, confirmed send, or explicit user discard.
Do not clear solely because a widget is disposed. Disable edits/navigation
that could create new drafts while `installing` is true; the gate provides
`addListener/removeListener` without importing Flutter into the standalone
service. `blockers` explains why installation is refused. UI must include profile
edits and media preparation as well as composer text. The service gate wraps
body/attachment/composed sends and avatar loading/upload/profile saves across
all awaits. Existing ledger recovery/idempotency is unchanged.

`snapshot.release.body` is the original text. Render safely without active HTML,
scripts or automatic link opening. Empty body fallback is UI-only. Failed
checks are visible in settings without repeated startup notifications. Unsupported
hosts should not construct an updater at the root.

## Selection and trust

Fetch up to 20 pages of 100 releases; an incomplete larger history fails closed.
Ignore draft, prerelease and invalid-version tags. Select the highest SemVer
greater than the installed version, regardless of listing order. Build metadata
does not change precedence. Test artifacts retain the real pubspec version:
they do not cause an equal-version update. Historical 0.2.0 will not offer
0.0.1; it needs a later formal release greater than 0.2.0. Do not reset versions
or change Android signing keys to work around this.

Asset names match the existing Release convention exactly, including ABI;
missing/duplicate assets refuse installation. Only the Release `SHA256SUMS`
asset is accepted; `SHA256SUMS.txt` in a test artifact is not a Release alias.
The selected asset IDs are frozen. Downloads use GitHub's repository-scoped
`/releases/assets/{id}` endpoint, rather than a mutable tag download URL.
HTTPS redirects only reach the explicit GitHub release CDN hosts. Byte lengths
must match metadata; SHA-256 must match the unique entry in SHA256SUMS. The
controller also rehashes the finished file at the install boundary. A checksum
is integrity evidence, not an independent signature or protection against a
compromised repository/release account.

The implementation follows the [GitHub release asset API](https://docs.github.com/en/rest/releases/assets).
No request includes credentials. Network errors/timeouts/rate limits can be
retried manually; there is no automatic download. Cancellation waits for I/O
and owned staging cleanup before admitting a retry. One action owns the state.

## Windows state and irreversible write order

The CMake-built `bb_updater.exe` uses Windows .NET Framework; it is copied outside
the installed payload before execution. It uses argument arrays and native
process APIs, not command strings, PATH tools or PowerShell on the user's machine.
`bb-build.json` is generated from Flutter build metadata, never inferred from a
filename. Packaging creates `bb-payload.sha256` identifying every owned file.

1. Acquire an exclusive sibling lock. Recover an unfinished previous transaction
   before starting a new one; completed transactions are archived as `.saved-*`.
2. Verify ZIP SHA-256 and current payload inventory. Reject an installation with
   no inventory or modified owned files, keeping it intact for manual upgrade.
3. Extract into sibling transaction `new`. Reject traversal, ADS, reserved names,
   duplicate case-insensitive names, symlinks/reparse points, unmanifested files,
   truncated entries and oversized archives. Verify every new payload file.
4. Write durable `prepared`, open the old process handle and signal `READY`.
   Only then may the gated Dart host exit. Wait on that exact process, with a
   90-second deadline. Never overwrite its running EXE.
5. After exit, copy unknown user files and empty directories to the staged tree.
   Conflicts refuse installation; no user file is deleted. Write `replacing`.
6. Rename installed directory to transaction `old`; rename `new` to the original
   application path, so shortcuts and relative FFmpeg/DLL/data paths remain valid.
7. Start the new app and wait up to 30 seconds for its native first-frame event.
   Commit only after that event. Failure stops the new process and restores `old`.

The old complete directory is retained, including user files. It is not deleted
automatically. Disk/permission/locked-file/preparation failures leave the old
directory intact or restore it. Account/config/ledger files are never rewritten
by the updater. A Windows permission failure that also prevents rollback is
reported with a retained backup and recovery helper; it is not called success.

Directory renames are individually atomic, not one atomic swap. Power loss in
between can leave the original path absent. The sibling
`.APPLICATION-NAME.bb-update/Recover BB.exe` and `root.txt` survive outside both
payloads: double-click the helper to restore the old directory after a cold
start. `state` and `update.log` record the transaction. The same recovery runs
before the next update attempt. Keep this directory until recovery completes.
No destructive cleanup of retained old/failed payloads is automatic.

## macOS (DEA-560)

The runner reports the actual bundle version, build, and executing architecture.
The shared policy selects the existing universal `bb-<version>-macos.zip` for
Intel and Apple Silicon. The download and checksum use the existing GitHub
asset IDs and release manifest. The application bundle identifier remains
`ai.bb.bbClient`.

The macOS runner provides the app-specific update cache directory to Flutter
and checks staged ZIP paths against the same directory before showing the
folder picker.

After the user selects Install, the App Sandbox folder picker grants access to
the directory containing the running bundle. The updater rehashes a private
copy, extracts into the app's temporary directory, and stages the complete new
bundle beside the current one. It checks the release version, the bundle
identifier, both CPU architectures, and the nested code signatures before an
atomic directory swap. An installation signed with a certificate also requires
the replacement to satisfy the installed app's designated requirement. The
existing ad-hoc package format uses the repository's Release asset and checksum
as its source of authenticity.

The swap leaves a complete recovery copy in a hidden sibling directory. Any
failure before the swap leaves the original app path intact. After a successful
swap the old process exits and the user can reopen BB at the original path.
The updater accesses only its own staging files and app bundles. macOS can
request access again when the app's signing requirement changes across versions.

The existing macOS package job exercises the native transaction with its ZIP
and an isolated, older bundle fixture. The test covers incorrect hashes,
version mismatches, invalid signatures, and preservation of sibling data
and the older bundle. It also serves the ZIP over loopback to the actual
Flutter downloader and passes the resulting path to the native staging check,
which accepts it and rejects outside paths and symlink escapes.
Dialog authorization and app container access across
the first launch of the replacement are macOS device checks.

## Verification and outstanding integration

Default Flutter tests include `test/release_update_test.dart`: actual loopback
HTTP with production URL validation, semantic ordering, original body, rate
limit/offline, exact assets, corrupt/short/redirected downloads, cancellation,
retry, tampering and the installation gate. Socket routing is the only transport
substitution; it does not claim real GitHub service or device validation.

The existing Windows package and Release jobs run `test_windows_updater.py`
using the actual built helper and isolated old/new installs. The GUI executable
is a fixture which acknowledges the real Windows named event. Cases cover
success, Chinese/spaced paths, no PATH FFmpeg, three exception boundaries,
crash→cold recovery→retry, hash/path/link rejection, locked payload and user-file
collisions. This proves native helper behavior, not Flutter GUI device behavior.
Linux reports these native tests as NOT RUN. Native logs remain in CI; no new
CI job or dependency installation is added for this suite.

Muse's wiring is integrated at `88c8b7d`. The root constructs one controller,
settings consume it, and Android reconciles pending installation on startup.
The same `chat_drafts.dart` source now keeps drafts and retryable sends by
service/account, including after route disposal. Server switching refuses
unsaved work; service teardown cannot clear it. Failed send content has an
explicit confirmation before local discard (it never claims to retract a
possibly committed server message). Media preparation is admitted through the
same safety gate. Android keeps admission locked until its native terminal
result, including when the installer is backgrounded. `finishPlatformInstall`
is the concrete controller's native completion seam; recovery remains in the
Android adapter. Recovery cleanup accepts only canonical APKs below its own
staging root and removes only empty staging directories.

Windows CI also launches the actual packaged Flutter payload in an isolated
old/new install, checks its first-frame event and retained user file, and stops
only the recorded fixture process. Failure-boundary cases retain their small
GUI fixture for determinism. The build invokes the Framework compiler from the
source directory, avoiding its handling of forward-slash absolute source paths.
Native UI/device operation beyond this CI test remains separately reported.
