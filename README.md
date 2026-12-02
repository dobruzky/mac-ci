# mac-ci

Run the self-hosted GitHub Actions jobs of several repositories on one Mac,
with one CPU and memory budget for all of them, and see everything in the
menu bar.

- **One agent for all repositories.** A launchd agent asks GitHub every few
  seconds which jobs are queued for your runner labels and starts one
  disposable runner per job: a fresh Linux container (OrbStack or any Docker
  context), registered with a one-job JIT config, no host folders, no Docker
  socket, removed after the job.
- **A shared budget.** Each pool declares how many CPUs and how much memory
  one runner gets. Runners start only while the sum fits the budget; higher
  priority repositories go first, equal ones take turns, and jobs that do not
  fit wait in GitHub's queue instead of slowing everything down.
- **Pause per repository** from the menu or the command line.
- **Heartbeat (optional).** The agent writes the current time to a repository
  variable, so a workflow can send jobs to the Mac only while it is awake and
  fall back to GitHub-hosted runners otherwise.
- **Menu bar app "Mac CI".** Real CPU use (not the load average), memory
  coloured by the kernel's memory pressure and swapping, the runner budget,
  every pool with its runners that run a job and those waiting for one, every
  running container with its CPU and memory (and a warning when a job has
  used almost no CPU for 10 minutes), and recent pushes of all configured
  repositories (also ones whose CI runs elsewhere).

Nothing in this repository names your projects: repositories, labels,
limits and image recipes live in a config file you keep elsewhere (for
example in a private repository).

## Requirements

macOS 13+, [OrbStack](https://orbstack.dev) (or another Docker context),
[`gh`](https://cli.github.com) signed in with access to the repositories,
`jq` (macOS 15 ships it; otherwise `brew install jq`), and the Command Line
Tools for the menu bar app.

## Install

```sh
git clone https://github.com/dobruzky/mac-ci.git && cd mac-ci
bin/mac-ci install path/to/config.json   # copies config + recipes, builds images, loads the agent
bash menubar/install.sh                  # the menu bar app
bin/mac-ci status
```

Run `install` again after changing the config or a recipe: the agent only
uses the copies taken at install, never a checked-out branch.

| Command | |
| --- | --- |
| `mac-ci install CONFIG` | install or update |
| `mac-ci status` | agent state, budget, pools, recent log |
| `mac-ci pause OWNER/REPO` / `resume` | stop or restart runners for one repository |
| `mac-ci uninstall` | unload the agent (heartbeats go to 0; logs stay) |
| `mac-ci check CONFIG` | validate a config |

Files: state in `~/Library/Application Support/mac-ci`, logs in
`~/Library/Logs/mac-ci` (`agent.log` and image logs rotate at 1 MB, runner
logs are deleted after 7 days).

## Config

See [examples/config.example.json](examples/config.example.json).

| Field | Default | |
| --- | --- | --- |
| `dockerContext` | `orbstack` | Docker context for runners |
| `tickSeconds` | 15 | how often the agent runs |
| `budget.cpus`, `budget.memoryGb` | 1.5 × Docker's CPUs, Docker's memory | sum of runner limits allowed at once |
| `repos[].repo` | | `owner/name` |
| `repos[].priority` | 10 | lower runs first |
| `repos[].heartbeatVariable` | | repository variable to write the heartbeat to |
| `repos[].imageSource` | | files to copy at install: `files` from `repo` (default: this repo) at `ref` (default `main`) on GitHub, or from a local `dir` (relative to the config) |
| `repos[].pools[].name` | | unique per repository |
| `pools[].labels` | | runner labels; a job is counted when the pool has all of its labels |
| `pools[].platform` | `linux/arm64` | container platform (`linux/amd64` runs through Rosetta) |
| `pools[].cpus`, `memoryGb` | 2, 4 | limits of one runner container, counted against the budget |
| `pools[].max` | 1 | runners of this pool at once |
| `spareIdleMinutes` | 90 | spare runners are kept only this long after the repository's last job (queued or running); the first job after a quiet period starts them again |
| `pools[].spare` | 0 | idle runners kept ready, if the budget allows, while the repository had a job in the last `spareIdleMinutes` |
| `pools[].spareIdleMinutes` | `spareIdleMinutes` | the same, for one pool |
| `pools[].dockerArgs` | | extra `docker run` arguments |
| `pools[].image.command`, `args` | | recipe script (path inside `imageSource.files`) that builds the image and prints its tag on the last line |
| `pools[].image.fallback`, `fallbackDockerArgs` | | image to use when the recipe fails |
| `menu.watch` | | more repositories shown in the menu |
| `menu.workflowAliases` | | short names for workflows in the menu |

A pool is "ready" when it has an image. The heartbeat is written only while
Docker runs, the repository is not paused and all its pools are ready.

### Routing jobs with the heartbeat

```yaml
jobs:
  route:
    runs-on: ubuntu-latest
    outputs:
      runs-on: ${{ steps.pick.outputs.runs-on }}
    steps:
      - id: pick
        env:
          HEARTBEAT: ${{ vars.MAC_RUNNER_HEARTBEAT }}
        run: |
          if (( $(date +%s) - ${HEARTBEAT:-0} < 120 )); then
            echo 'runs-on=["self-hosted","Linux","ARM64","web-app-local"]' >> "$GITHUB_OUTPUT"
          else
            echo 'runs-on=["ubuntu-latest"]' >> "$GITHUB_OUTPUT"
          fi
  build:
    needs: route
    runs-on: ${{ fromJSON(needs.route.outputs.runs-on) }}
```

## Security

- Use self-hosted runners only for private repositories (or ones where only
  you can trigger workflows). This repository's own CI runs on GitHub-hosted
  runners.
- Runner containers drop all capabilities, get no host folders and no Docker
  socket, and are removed after one job. The image recipe scripts run on the
  host with your `gh` credentials, so only point `imageSource` at code you
  trust.

## Tests

```sh
test/plan.test.sh    # budget planner
test/agent.test.sh   # install, tick, pause, run-runner with fake gh/docker/launchctl
```
