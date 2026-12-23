# Trident Port assessment

`tp-pre.sh` is a read-only inventory of a Kubernetes or OpenShift cluster. It is
the first step of planning a move of persistent volumes to NetApp Trident. It
produces a report, which you send to the person who asked you to run it.
Nothing is installed.

Version: v1.3.10-20261223

## What it does

- Lists the storage in the cluster: StorageClasses, claims (PVCs), volumes,
  which workloads use them, how big they are, and which database or platform
  operators are involved.
- Checks what the cluster would need to run a migration (snapshots, node
  settings, Trident if present).
- Writes a few files in the directory where you run it, and one archive.

## What it does NOT do

- It does not change, create, patch, scale or delete anything in the cluster.
- It does not read Secrets, ConfigMap contents or anything inside your volumes.
  The values of env, command and args are searched for claim names and never
  written. Only the shape: names, sizes, classes, counts.
- It does not send anything anywhere. You decide what to return.
- If you interrupt it, it deletes what it had read.
- It never writes to a storage array. If you give it array credentials it
  makes GET requests only; without them that part is skipped.

Two reads go through running pods, and change nothing: `kubectl exec` runs
`tridentctl get` on the Trident controller and reads kernel-module state
through the Trident node plugin.

Options that do more are **off unless you ask**:

| Option | What it adds |
|---|---|
| `--probe-pull` | Creates one throwaway pod, `tp-pull-probe`, to test an image pull, then deletes it. |
| `--probe-image IMAGE` | Used with `--probe-pull`. The throwaway pod runs `IMAGE` (`<registry>/<image>:<tag>`) instead of the default `alpine:3.19`, so the test uses an image your own registry serves. It can also be set with `TP_PROBE_IMAGE`. On its own it adds nothing. |
| `--count-files` | Counts files per claim with a bounded read-only `find`, run with `kubectl exec` in the pod that already mounts the claim. It needs `create` on `pods/exec`. |
| `--bench` | Measures copy speed and adds the migration-time tables to the summary. **It creates things**: a temporary namespace `tp-bench` with small volumes in your source classes and in the destination class, and runs a few pods in it. It deletes all of it by name when it ends, also when you interrupt it. Needs `--dest-sc <class>`. Read `BENCH.md` first. |
| `--node-debug` | OpenShift only: reads a node through a temporary `oc debug node` pod, which `oc` removes on exit. |

## Measuring copy speed (optional, creates things)

`bash tp-pre.sh --bench --dest-sc <your Trident class>` also measures how fast a
copy runs on your cluster, and adds tables of how long the migration would take
to the summary. For that it runs `tp-bench.sh`, which creates a namespace called
`tp-bench` with small test volumes, and `tp-estimate`, which reads the two
result files. Both files must sit beside `tp-pre.sh`. The namespace is deleted
when it ends. Nothing is created unless you pass `--bench`.
Read `BENCH.md` before you run it. It lists what is created, what is deleted
and what permissions it needs.

## Requirements

- `bash`, `python3`, and `kubectl` (or `oc`) already logged in to the cluster.
- `jq` is optional; some sections are shorter without it.
- An administrator account, or the role under Permissions. A section the account
  cannot read says `unknown: forbidden (...)` instead of failing.

## Permissions

There are two ways to run it.

**With an administrator account.** Nothing to prepare.

**With a limited account.** An administrator prints the read-only role for your
cluster, reviews it and creates it. Printing it needs only to list the custom
resource definitions.

```sh
bash tp-pre.sh --print-clusterrole > clusterrole.yaml
kubectl apply -f clusterrole.yaml
kubectl create clusterrolebinding trident-port-assessment --clusterrole=trident-port-assessment --user=<user>
```

It grants `get` and `list`, and `get` on `nodes/proxy`: nothing that writes, and
no Secret or ConfigMap. To remove it:

```sh
kubectl delete clusterrolebinding trident-port-assessment
kubectl delete -f clusterrole.yaml
```

**`cluster-reader` is not enough.** It does not reach the types of many operators,
so claims come out without their owner, and it gives no `nodes/proxy`, so no used
size is read.

Some reads go further than reading and need `create` on `pods/exec`: by default,
reading Trident and the kernel modules of the nodes from pods that are already
running, and `--count-files`, which runs a `find` in the pod that mounts each
claim. Without it those parts say `unknown`. To grant it too:

```sh
kubectl create clusterrole trident-port-assessment-exec --verb=create --resource=pods/exec
kubectl create clusterrolebinding trident-port-assessment-exec --clusterrole=trident-port-assessment-exec --user=<user>
```

and to remove it:

```sh
kubectl delete clusterrolebinding trident-port-assessment-exec
kubectl delete clusterrole trident-port-assessment-exec
```

## Run it

```sh
curl -fsSLO https://raw.githubusercontent.com/trident-port/assessment/main/tp-pre.sh
curl -fsSLO https://raw.githubusercontent.com/trident-port/assessment/main/tp-bench.sh
curl -fsSLO https://raw.githubusercontent.com/trident-port/assessment/main/tp-estimate
curl -fsSLO https://raw.githubusercontent.com/trident-port/assessment/main/BENCH.md
curl -fsSLO https://raw.githubusercontent.com/trident-port/assessment/main/SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
bash tp-pre.sh
```

The script is a plain text file: read it before you run it. To limit it to some
namespaces, use `-n prod-a,prod-b`.

To include the array, set its address and account:
`ONTAP_MGMT_LIF=<address> ONTAP_USER=<user> bash tp-pre.sh`
The script asks for the password on the terminal and does not show it. It is
never placed on the command line.

## What to send back

When it ends, send them to the person who asked you to run it: the archive
`tp-pre-<context>-<date>.tgz` in the current directory. It holds
the report (`.txt`), the planning table (`.csv`), and the machine-readable
inventory (`.json`) with its summary (`.md`), and the list of every command the
run sent to the cluster (`*-requests.log`). With `--bench` it also holds the
measurement and the estimate.

## What the file you send contains

**In it:**

- names of namespaces, claims, volumes, workloads, pods, services and nodes
- names of StorageClasses, backends, SVMs, custom resources and operators
- the names of the Secrets a backend or an image pull points to (never their content)
- data LIFs, NFS and SMB server addresses and export paths
- image registry hosts, image names, mirror rules and proxy addresses (without `user:password@`)
- Git server URLs and repository paths, Argo CD and Flux objects, and Helm values under storage keys
- the cluster UID, the OpenShift cluster ID and the kubeconfig context name, which is also part of the file names
- label and annotation keys, with a value only for a short list of known keys
- values of tolerations, selectors and affinity terms under those known keys, `kubernetes.io/hostname` (node names) among them
- StorageClass parameters and mount options from a known list
- sizes, counts, schedules, replica and status fields
- the list of commands the run sent to the cluster (`*-requests.log`)
- versions of Kubernetes, OpenShift, the kubelet, Trident and the operators
- capacity, usage and disk space of the nodes
- mount paths, ServiceAccount names, SCC names and `securityContext` fields of the workloads
- names of snapshots, boot images and the sources they come from
- the permissions of the account that ran the script
- the name of the component that raised a claim event, which is the provisioner, and of the tools that created or changed a claim (`kubectl`, `helm`, an operator)

**Never in it:**

- the content of a Secret or of a ConfigMap
- the values of environment variables, and container commands and arguments (their values are searched for claim names and never written to the report; while the run lasts they sit in its temporary files, which are removed at the end and on Ctrl-C)
- any data stored in a volume
- the management address of the array, which is written as `array-1`, `array-2`
- passwords or tokens in a URL, a mount option or a backend configuration
- the value of any other label or annotation, `last-applied-configuration` included

Read the files before you send them: the names above are yours. Send the `.tgz`,
not a copy of the screen: the screen shows the management address of the array.

## How many requests it makes

It grows with the resource types installed and with the nodes, not with the
namespaces, claims or pods.

| What | How many |
|---|---|
| lists | one per resource type, custom ones included, in pages of 500 |
| `stats/summary` | one per node that mounts a claim, 100 at most (`--all-nodes`: all) |
| `exec` in the Trident node plugin | one per node looked at, 8 at a time, 30 s each, plus one when the image has no shell. All nodes up to 100. Above that, up to 3 of each node model (`--all-nodes`: all) |
| `exec` in the Trident controller | 2 |
| `exec` for `--count-files` | one per claim counted, 200 claims at most |
| `auth can-i` | about 25 |

Every command sent is written to `*-requests.log`, which travels with the report.

## Options

```text
-n, --namespaces a,b   only these namespaces (default: every namespace with a claim)
--count-files          also count files per claim
--probe-pull           also test an image pull (creates and deletes one pod)
--probe-image IMAGE    with --probe-pull, test with this image (default alpine:3.19)
--read-timeout N       seconds allowed to each batch read (default 300)
--node-debug           oc only: read nodes through a temporary debug pod
--all-nodes            look at every node (default above 100 nodes: up to 3 of
                       each node model)
--bench                also measure copy speed and estimate times (CREATES a
                       namespace tp-bench, deleted at the end; read BENCH.md)
--dest-sc CLASS        the destination class for --bench
--source-sc A,B        source classes for --bench (default: every class with a claim)
--bench-size SIZE      small, medium (default) or large, or a number of GiB of
                       test data per source class, for --bench
--yes                  do not ask for confirmation before --bench starts
--bench-image IMAGE    image with rsync for --bench
-h, --help             show the header of the script
```

## License

License: see `LICENSE` (all rights reserved).
