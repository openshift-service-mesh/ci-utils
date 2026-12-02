# xKS cluster provisioning tool

A modular Bash tool to **deploy** and **undeploy** a managed Kubernetes cluster ready for installing Istio
(sidecar or ambient). It currently implements **Amazon EKS**.

The tool provisions the **cluster and its load-balancing prerequisites** — it does **not** install Istio
itself. On EKS that means: an EKS cluster with the VPC CNI, an IAM OIDC provider, the AWS Load Balancer
Controller (so Istio gateways get an NLB instead of a legacy Classic ELB), prefix delegation for pod-IP
density, and sensible node sizing.

## Layout

```
xks/
├── xks.sh                  # entrypoint: ./xks.sh <deploy|undeploy> --platform <p> [opts]
├── lib/
│   ├── common.sh           # logging, run/dry-run, require_cmd, probe, confirm (no platform logic)
│   └── eks.sh              # EKS module: eks_preflight / eks_deploy / eks_undeploy
├── config/
│   └── eks.env.example     # example config (copy, edit, pass with --config)
└── README.md
```

## Prerequisites

The EKS module needs these CLIs on `PATH`: `aws`, `eksctl`, `kubectl`, `helm`, `jq`, `curl`, plus valid AWS
credentials (`aws configure` or environment variables). **Preflight checks all of this and exits early** — it
verifies the tools, confirms authentication (`aws sts get-caller-identity`), and runs read-only permission
probes (`eks:ListClusters`, `iam:ListPolicies`, `ec2:DescribeVpcs`, `ec2:DescribeAvailabilityZones`,
`cloudformation:ListStacks`). If any fail, nothing is created.

> The probes are capability proxies, not a full IAM simulation: actually creating a cluster also needs
> create/update/delete on EKS, EC2, IAM, and CloudFormation. If a probe for a service fails you certainly
> lack access; passing all probes is necessary but not a guarantee.

## Usage

```bash
cd xks

# Deploy (flags)
./xks.sh deploy --platform eks --cluster cluster-name --region us-west-1

# Deploy (config file)
cp config/eks.env.example config/eks.env    # edit values
./xks.sh deploy --platform eks --config config/eks.env

# Preview everything without making changes
./xks.sh deploy --platform eks --cluster cluster-name --region us-west-1 --dry-run

# Undeploy (interactive confirm; use --yes for CI/non-interactive)
./xks.sh undeploy --platform eks --cluster cluster-name --region us-west-1 --yes
```

Run `./xks.sh --help` for the full option list. Precedence is **defaults < `--config` file < CLI flags**.

## Deploy flow (EKS)

```
preflight  ──►  create cluster (eksctl ClusterConfig: OIDC + LB-controller IRSA + managed nodegroup)
           ──►  update kubeconfig
           ──►  enable VPC CNI prefix delegation        (unless --skip)
           ──►  ensure LB-controller IRSA + install controller via Helm   (unless --skip-lb-controller)
           ──►  check strict Pod-SG mode (read-only; fix only with --fix-pod-sg-strict)
           ──►  verify (nodes Ready, controller Available)
```

Idempotent: if the cluster already exists it is reused; if the LB-controller IRSA already exists it is not
recreated. The generated `ClusterConfig` is printed before use.

### About the strict Pod-SG check

The deploy flow always runs a **read-only** check for the AWS VPC CNI's *strict* Pod-Security-Group enforcing
mode. This matters only for Istio **ambient**: in strict mode the VPC CNI misroutes the link-local SNAT
address Istio uses to tag kubelet health probes, so ambient probes fail. **Sidecar is unaffected.** It is a
known AWS VPC CNI limitation, not an Istio bug.

The check is harmless and needs no configuration:
- A cluster created by this tool does **not** enable pod security groups, so the check normally finds nothing;
  it is a safeguard for pre-existing clusters.
- Sidecar deployments can ignore any warning it prints.
- The *fix* (`POD_SECURITY_GROUP_ENFORCING_MODE=standard`) changes a security setting (per-pod SG
  enforcement), so it is applied **only** when you pass `--fix-pod-sg-strict`; otherwise the tool just warns.

## Undeploy flow (EKS)

Ordered to avoid **orphaned NLBs / security groups** (deleting the cluster while gateway `Service`s exist
strands their load balancers and can hang teardown):

```
confirm  ──►  delete all type=LoadBalancer Services   (controller still running, releases their NLBs)
         ──►  uninstall the LB controller
         ──►  delete the LB-controller IRSA service account (removes IAM role + its CFN stack)
         ──►  delete the cluster (eksctl: nodegroups, control plane, eksctl-created VPC)
         ──►  delete the orphaned IAM OIDC provider     (default; --keep-oidc to skip)
         ──►  verify no orphaned load balancers / CloudFormation stacks remain
```

## Configuration reference

| Generic flag / var | EKS var | Default | Meaning |
|---|---|---|---|
| `--cluster` / `CLUSTER_NAME` | `EKS_CLUSTER_NAME` | `xks-eks` | Cluster name |
| `--region` / `REGION` / `AWS_REGION` | `EKS_REGION` | — (required) | Region |
| `--node-type` / `NODE_TYPE` | `EKS_NODE_TYPE` | `m5.xlarge` | Worker instance type |
| `--node-count` / `NODE_COUNT` | `EKS_NODE_COUNT` | `3` | Worker node count |
| `--k8s-version` | `EKS_K8S_VERSION` | latest EKS-supported | Kubernetes version (auto-selects the newest version EKS supports when unset; set to pin, e.g. `1.30`) |
| `--skip-lb-controller` | `EKS_INSTALL_LB_CONTROLLER` | `1` | Install AWS Load Balancer Controller |
| — | `EKS_ENABLE_PREFIX_DELEGATION` | `1` | VPC CNI prefix delegation |
| `--fix-pod-sg-strict` | `EKS_FIX_POD_SG_STRICT` | `0` | Apply standard Pod-SG mode if strict is detected (ambient-only) |
| `--keep-oidc` | `EKS_DELETE_OIDC_ON_UNDEPLOY` | `1` | Delete the orphaned IAM OIDC provider on undeploy; pass `--keep-oidc` to retain it |
| `--dry-run` | `DRY_RUN` | `0` | Print mutating commands only |
| `--yes` | `ASSUME_YES` | `0` | Skip confirmation prompts |

## Adding a new platform

Each platform is one file, `lib/<platform>.sh`, exposing exactly three functions (the entrypoint checks they
exist and calls preflight first):

```bash
<platform>_preflight()   # verify tooling, auth, permissions; return non-zero to abort (no changes)
<platform>_deploy()      # create the cluster + prerequisites; use run() for mutating commands
<platform>_undeploy()    # tear down in a safe order; start with confirm "..."
```

Guidelines, following `lib/eks.sh`:
- Read generic vars (`CLUSTER_NAME`, `REGION`, `NODE_TYPE`, `NODE_COUNT`) with `<PLATFORM>_*` overrides.
- Wrap every state-changing command in `run` so `--dry-run` works.
- Use `require_cmd`, `probe`, `log_*`, `die`, and `confirm` from `common.sh`.
- Make deploy idempotent and undeploy defensive (tolerate partially-created state).

Then add the platform name to `SUPPORTED_PLATFORMS` in `xks.sh`.

## Testing

The tool is covered by golden-file tests that run it **end-to-end without provisioning a real cluster** — no
AWS account, credentials, or network required. They drive the real `xks.sh` in `--dry-run` mode with fake
cloud CLIs on `PATH` and compare its full output (the generated `ClusterConfig`, the commands it would run,
their ordering, and the exit code) against recorded snapshots:

```bash
./tests/run.sh            # run all cases
UPDATE=1 ./tests/run.sh   # regenerate the golden snapshots after an intentional change
```

See [tests/TESTING.md](tests/TESTING.md) for how the mocks work and how to add a case. Shell linting is
handled by the repo-wide `shellcheck` workflow.

## Notes

- `--dry-run` still runs preflight (read-only) so you can validate tooling/permissions safely, then prints the
  generated `ClusterConfig` and the mutating commands it would run.
- The tool provisions the cluster and its load-balancing prerequisites only; install Istio and run mesh checks
  separately.
- When no Kubernetes version is pinned (via `--k8s-version` / `EKS_K8S_VERSION`), deploy auto-selects the newest
  version EKS supports by calling `aws eks describe-cluster-versions` (needs the `eks:DescribeClusterVersions`
  permission). This read-only lookup runs under `--dry-run` too, so the printed `ClusterConfig` shows the version
  that would actually be used. Pin a version if you need a reproducible target.
