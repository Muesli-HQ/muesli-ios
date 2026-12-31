# iOS continuous integration

The required GitHub Actions check is still `build`. Unlabelled pull requests,
forks, other actors and pushes to main use GitHub-hosted macOS. To opt in,
pHequals7 adds the `self-host` label to their own same-repository PR into main.
Removing it starts a hosted build. New commits need a new run.

Both providers run `bash scripts/ios-ci.sh` after recursive submodule checkout
and XcodeGen installation. The script selects an existing iPhone, disables
parallel simulator clones, builds the app and runs the unit and UI suites with
coverage. Only the existing Dynamic Island test is excluded. Set
`IOS_CI_SIMULATOR_UDID` to reuse a specific device locally.

## Manual M5 dispatch

On a trusted checkout with GitHub CLI authenticated as pHequals7 and jq installed,
run the following within eight minutes of the Linux build starting. Use the
**public** CI run ID, not the PR number. Keep the process running until it exits.

```sh
bash scripts/dispatch-ios-m5.sh PUBLIC_CI_RUN_ID
```

The private workflow `Muesli-HQ/muesli-private-ci/pr-ios.yml` verifies the
label, author, repository, current head and merge ref. It uses an isolated
checkout on the M5 with `/Applications/Xcode.app`. Complete first launch and
install the iOS simulator runtime, watchOS SDK and Metal Toolchain for that
Xcode before running CI. Verify with the same user that runs the agent.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -checkFirstLaunchStatus
xcrun simctl list devices available
xcrun --sdk watchsimulator --show-sdk-version
xcrun metal --version
```

The M5 receives no dispatch token. Test results stay in the private run.
The public job only waits for the status on its exact merge SHA, keyed by
run ID and attempt. The dispatcher checks the private test step and rechecks
the live merge before reporting success. If the merge changes, update the PR
or remove and reapply the label. A rerun needs a new dispatch.

## Optional automatic dispatch after merge

The workflow_run dispatcher runs only from the default branch. Before enabling
it, restrict the `m5-dispatch` environment to main and set the environment
secret `M5_DISPATCH_TOKEN` to a fine-grained maintainer token scoped to
Actions read/write on the private CI repository. Never add it as a public
repository secret. Set the repository variable `M5_CI_ENABLED=true` last.
Leave it unset for manual operation. Do not run the manual relay concurrently
with the automatic one.

Test routing and failure handling with `python3 scripts/test-ios-m5.py`.
