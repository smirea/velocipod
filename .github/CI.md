# Continuous integration

`workflows/ci.yml` runs on pull requests, default-branch pushes, and manual dispatches. Every check is its own job and the jobs run in parallel, so a run takes as long as its slowest check. A newer push to the same branch or pull request cancels the run in progress. All CI helpers run with Bun, pinned by `.bun-version`.

Actions are pinned to commit SHAs. Dependabot checks for action updates weekly.

Bun jobs run the root `lint:ci`, `typecheck`, `test`, and `build` scripts, one job each. Keep CI checks read-only. `test` passes until tests are added. `.bun-version` and `packageManager` pin Bun to the version used during scaffolding; update them together. Commit `bun.lock` after changing dependencies. CI caches package downloads, then always installs with `--frozen-lockfile`.

The pre-commit hook already ran lint, typecheck, and the tests before the commit existed. CI repeats them for what a hook can't see: a merge, a machine without the hooks, and the build. A CI failure the hook could have caught is a hook bug, so fix the hook. Tests follow the `tests` skill: logic only, in-process, never in a browser or a simulator. A new check is a package script first. Add it to the hook if it finishes in seconds, and to the `task` matrix as its own job.

Apps using env-manager never install or run it in CI: it is a global tool on the developer's machine. The committed readers (`env.ts`) validate the environment wherever the code runs. Bun loads the tracked `.env` defaults for scripts run from the repository root. Where targets live in subdirectories, the workflow's top-level `env:` repeats the required defaults, because subdirectory scripts read the process environment. Push deploy credentials to the repository's secrets with `env-manager sync github <env> --only <NAMES>`. Keep defaults harmless and complete enough for CI. If a test needs a credential, supply it explicitly through GitHub Actions secrets. Never commit `.env.local` or native local secrets, and never cache environment outputs.

No CI check needs a Mac. The pre-commit hook runs the `Core` tests, `lint:ci` runs the Swift lint, and the TestFlight workflow, the only job on an `xcode-27` runner, compiles the app after a merge to `master`. Build the app before you push a change to it.

<!-- Recorded by claude-code/claude-opus-5-6 (unknown) at the user's request, for tests and checks in CI. The Mac jobs repeated the hook's tests and the TestFlight compile, and pull requests waited on GitHub's Mac runners. -->

Configure branch protection to require the generated job names you need. After renaming the default branch, update the workflow's push branch.

The Worker deploys from a `master` push once every check passes. `workflows/testflight.yml` uploads a TestFlight build on `master` pushes that touch `app-ios/`, `scripts/ios-env.ts`, or the workflow itself.
