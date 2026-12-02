# Testing the xKS tool

These tests exercise `xks.sh` and the EKS module **end-to-end without provisioning a real
cluster** — no AWS account, credentials, or network are required. They use the **golden-file**
(snapshot) approach: run the tool in `--dry-run` mode and compare its full output against a
recorded expected output.

## Quick start

```bash
cd xks   # (or run from the repo root)
./tests/run.sh
```

The runner needs only `bash` and a real `jq` (preinstalled on dev machines and GitHub
`ubuntu-latest` runners). It prints a PASS/FAIL line per case and exits non-zero if any differ.

## Layout

```
xks/tests/
├── run.sh            # the test runner (diffs each case against its golden)
├── mocks/
│   └── mock          # one fake CLI, installed as aws/eksctl/kubectl/helm/curl on PATH
└── cases/
    ├── <name>.args       # CLI arguments for the scenario (required)
    ├── <name>.env        # environment overrides for the run (optional)
    └── <name>.golden     # expected normalized output + a trailing "[exit N]" line
```

## How it works

1. `run.sh` copies `mocks/mock` into a `mktemp -d` directory under the names `aws`, `eksctl`,
   `kubectl`, `helm`, and `curl`, and prepends it to `PATH`. The mock dispatches on the name it
   was invoked as and returns canned output (fake account id, empty permission-probe results, a
   `1.28/1.29/1.30` version list, a GitHub `tag_name`, etc.). `jq` is **not** mocked — it runs for
   real against the JSON the mock emits.
2. For each `cases/*.args`, the runner executes `xks.sh <args>` (sourcing `cases/<name>.env` first
   if present), captures combined stdout+stderr plus the exit code, **normalizes** it (strips ANSI
   colors and collapses `mktemp` paths to `<TMP>`), and `diff`s it against `cases/<name>.golden`.

Because the tool wraps every *mutating* command in `run()`, `--dry-run` prints those commands
instead of executing them — so the golden captures the entire plan: the generated eksctl
`ClusterConfig`, every `[DRY]` command, their ordering, the resolved Kubernetes version, and the
exit code.

### Driving branches

Set variables via a `cases/<name>.env` file (one `KEY=VALUE` per line). The main knob is
`MOCK_EKSCTL_GET_CLUSTER_RC`, which controls the `eksctl get cluster` existence probe: `1`
(default) means "does not exist" so deploy creates a cluster; `0` means "exists" so undeploy runs
the full teardown.

## Adding or changing a case

1. Create `cases/<name>.args` (and an optional `cases/<name>.env`).
2. Generate its golden and review it:
   ```bash
   UPDATE=1 ./tests/run.sh
   ```
3. Inspect the resulting `cases/<name>.golden` (and `git diff` for any others that changed) to
   confirm the recorded behavior is correct, then commit.

When an intentional change to the tool alters its output, regenerate with `UPDATE=1` and **review
the diff** before committing — the diff is the review surface, so don't rubber-stamp it.

Linting of these scripts is handled by the repo-wide `shellcheck` workflow.
