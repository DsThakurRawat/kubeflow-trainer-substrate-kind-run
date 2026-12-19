# kubeflow-trainer-substrate-kind-run

A throwaway experiment repo. It answers one question from
[kubeflow/trainer#4475](https://github.com/kubeflow/trainer/issues/4475):

> Does the RL trajectory URI hand-off work when the rollout phase is executed by a
> real [Agent Substrate](https://github.com/agent-substrate/substrate) actor, instead of
> placeholder pods that pass files through a shared host directory?

Everything runs in one GitHub Actions job on a free `ubuntu-latest` runner: a
single-node kind cluster (Kubernetes 1.37), Agent Substrate installed on it, and
Kubeflow Trainer v2.4.0 on the same cluster.

## What the loop does

For each of 3 iterations:

1. **Rollout (Substrate actor).** A new `ActorTemplate` and actor are created. The
   actor runs `rollout/harness.py` inside a gVisor sandbox. It reads
   `KUBEFLOW_TRAINER_RL_POLICY_URI`, calls a policy server over HTTP for 4
   rollouts, writes `trajectories.jsonl`, `rewards.json` and a `_DONE` marker to
   `KUBEFLOW_TRAINER_RL_TRAJECTORY_URI`, then answers its wakeup probe. A request
   through the Substrate router returns only when that probe passes, so the
   rollout phase has an observable completion signal.
2. **Training (TrainJob).** A new `TrainJob` is applied for the iteration, with
   the trajectory URI in `spec.trainer.env`. Its pod reads the trajectories from
   the same URI, computes advantages, and writes the next policy descriptor to
   `policy-<n+1>.json`.
3. **Verification.** The sha256 the actor recorded for the trajectories must
   equal the sha256 the trainer recorded after reading them.

## What this proves, and what it does not

It tests the plumbing and the storage boundary between the two phases: whether a
sandboxed Substrate actor can write to the URI at all, what it takes to let it,
whether the bytes reach the trainer unchanged, and what has to be recreated each
iteration.

It does **not** train anything. There is no GPU on the runner, so the policy
server is a stub that always answers `4`; the reward signal is a fixed property
of that stub. Nothing here is evidence about model quality or learning.

## Reproduce

Push to `main` or run the workflow manually; no inputs, no secrets. Artifacts
land in `run-logs` for 7 days.

Stages, in order: `scripts/00-env.sh`, `10-cluster.sh`, `20-image.sh`,
`30-rollout.sh`, `40-train.sh`, `50-verify.sh`, `99-summary.sh`. Each writes
`_out/<stage>.log` and a `stage|PASS|FAIL|note` line to `_out/status.txt`.

## Credentials

The only credentials in here are the throwaway in-cluster object-store
credentials that Agent Substrate's own kind profile creates (`rustfsadmin`), used
to reach the snapshot bucket from the test pods. They are not secrets of anyone's
and they exist only inside the ephemeral kind cluster of one job run.

## Run 1 result (kept for the record)

Run 1 (commit fd9f9c2) had both sides pointed at Agent Substrate's own snapshot
store (`rustfs` in `ate-system`). Both were refused:

- the TrainJob pod's TCP connect to the rustfs ClusterIP timed out;
- the actor's request through the egress gateway returned `503`
  `upstream_reset_before_response_started{connection_timeout}`, so the harness
  never finished, its wakeup probe never passed, and the actor crashed with
  `resume failed: ... wakeup probe for "rollout" never returned 200 within 5m0s`.

The snapshot store is walled off to the components that own it, so it cannot
double as the trajectory store. Later runs add a trajectory store of their own
in namespace `rl` that both security domains can reach: a second `rustfs`
instance running the same pinned image Agent Substrate's own install already
pulls and runs.

## Pinned versions

Everything that is fetched is pinned, and the resolved versions are written to
`_out/versions.txt` on every run:

| What | Pin |
| --- | --- |
| Agent Substrate | commit `e64c81dd0af0c754200a255daa5b87f73cd3600f` |
| Kubeflow Trainer | `v2.4.0`, commit `a7b05c24ff0f145368529b5d180c223baf965ef5` |
| kind node image | `kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5` |
| harness base image | `python:3.12-slim@sha256:83a3d520b9b3bb2e3e81f8fec33f263e4f51c64f08673e16aba0830a2d4a5a4b` |
| trajectory store | `rustfs/rustfs:1.0.3@sha256:9ca9559533b537d10482fe923288b676ad08f92a7069d9a17327fbae3cab688b` |
| boto3 | `1.35.99` |

A `preflight` job resolves every external image before the expensive job starts,
so an unavailable image fails in seconds instead of after a 10-minute timeout.
